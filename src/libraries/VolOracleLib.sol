// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICLFactory, ICLPool} from "../interfaces/IAeroCL.sol";
import {ICLGauge, ICLPoolTape} from "../interfaces/IAeroGaugeAndTape.sol";
import {ActiveYieldState, FeedConfig, ICoreVault, PositionState, StrategyParams} from "../interfaces/IAeroALM.sol";
import {OracleGuardLib} from "./OracleGuardLib.sol";
import {StrategyMathLib} from "./StrategyMathLib.sol";
import {TapeAnalyticsLib} from "./TapeAnalyticsLib.sol";

/// @title VolOracleLib
/// @notice Stateless external library for gas-optimized on-chain EWMA realized-variance tracking (with 6x4h `CLPoolTape`
///         backfill when pokes lapse >= 4h) and exact Milionis et al. concentrated-LP LVR deduction.
library VolOracleLib {
    uint32 internal constant MIN_VOL_UPDATE_INTERVAL = 3_600; // 1h minimum spacing (blocks EWMA spam)
    uint32 internal constant BACKFILL_STEP_SEC = 14_400; // 4h checkpoint spacing
    uint8 internal constant MAX_BACKFILL_STEPS = 6; // Up to 6x4h = 24h backfill (~250k gas)
    int24 internal constant MAX_VOL_TICK_STEP = 800; // +/- 8.0% 1h Winsorization cap (scales with sqrt(dt/1h))
    int24 internal constant MAX_VOL_CL_DEV_TICKS = 100; // 1.0% max 5m-TWAP vs Chainlink divergence
    uint64 internal constant MAX_EWMA_VAR_BPS = 40_000; // 200% annualized vol cap (4.00)
    uint256 internal constant EWMA_MAX_ALPHA_BPS = 5_000; // Cap single-step alpha at 50%

    uint256 public constant EWMA24_ALPHA_1H_BPS = 285; // 1 - 0.5^(1/24) = 2.847% (24h half-life for ETH/USD, BTC/USD)
    uint256 public constant EWMA48_ALPHA_1H_BPS = 143; // 1 - 0.5^(1/48) = 1.434% (48h half-life for ETH/BTC)
    uint64 public constant MIN_USD_PAIR_VAR_BPS = 400; // 20% annualized vol floor for ETH/USD, BTC/USD
    uint64 public constant MIN_ETHBTC_VAR_BPS = 225; // 15% annualized vol floor for ETH/BTC

    struct AssetVolState {
        uint64 ewmaAnnVarBps; // Annualized variance * 10_000 (e.g., 60% vol => 0.36 => 3_600)
        int24 lastTick; // Last recorded 5m-TWAP tick on canonical bridge pool
        uint40 lastUpdatedAt; // Timestamp of last EWMA update
    }

    /// @notice Exact concentrated-LP LVR APR in bps: `sigma^2 * (1 / (4 * halfWidth) + 1 / 16)`.
    /// @dev Matches exact Milionis et al. `(sigma^2 / 8) / (1 - e^{-w/2})` to 0.00% on tight ranges (+/-1.5%..+/-3%)
    ///      and within 0.30% on wide bunkers (+/-25%..+/-40%), fixing the prior 2x-understated `sigma^2 / (8w)`.
    function computeLvrBps(uint64 ewmaAnnVarBps, int24 halfWidthTicks) public pure returns (uint256) {
        if (halfWidthTicks <= 0) return 0;
        return Math.mulDiv(uint256(ewmaAnnVarBps), 10_000, 4 * uint256(uint24(halfWidthTicks)))
            + uint256(ewmaAnnVarBps) / 16;
    }

    /// @notice Pure/view next-state calculation for an asset/pair 1-slot EWMA realized-variance oracle.
    /// @dev - Enforces >= 1h spacing, SequencerUp, and <= 1% 5m-TWAP vs Chainlink divergence on the terminal point.
    ///      - If `dt < 4h`: executes fast 1-step EWMA (0 extra gas).
    ///      - If `dt >= 4h`: backfills up to 6x4h (24h) historical checkpoints from `CLPoolTape` with strict monotonic
    ///        timestamp/spacing guards (`dh >= 1h`, skipping clamped duplicates) and Winsorization on every step,
    ///        finishing on Chainlink-validated `twap5m` (falls back to 1-step if tape unavailable).
    function computeUpdatedVolState(
        AssetVolState memory prev,
        address clFactory,
        address bridgePool,
        address sequencerFeed,
        FeedConfig memory feedA,
        FeedConfig memory feedB,
        address tokenA,
        uint256 alpha1hBps,
        uint64 minVarBps
    ) public view returns (AssetVolState memory next, bool updated) {
        next = prev;
        if (bridgePool == address(0) || block.timestamp < uint256(prev.lastUpdatedAt) + MIN_VOL_UPDATE_INTERVAL) {
            return (prev, false);
        }
        if (!OracleGuardLib.tryVerifySequencerUp(sequencerFeed)) return (prev, false);
        (bool okA, uint256 pA) = OracleGuardLib.tryReadChainlinkPriceX18(feedA);
        (bool okB, uint256 pB) = OracleGuardLib.tryReadChainlinkPriceX18(feedB);
        if (!okA || !okB) return (prev, false);

        (bool ok5m, int24 twap5m) = OracleGuardLib.tryConsultTwapTick(bridgePool, 300);
        if (!ok5m) return (prev, false);

        // Build Chainlink reference tick in bridgePool's exact (token0, token1) ordering
        bool aIsToken0 = ICLPool(bridgePool).token0() == tokenA;
        uint256 num =
            aIsToken0 ? pA * (10 ** uint256(feedB.tokenDecimals)) : pB * (10 ** uint256(feedA.tokenDecimals));
        uint256 den =
            aIsToken0 ? pB * (10 ** uint256(feedA.tokenDecimals)) : pA * (10 ** uint256(feedB.tokenDecimals));
        int24 clTick = StrategyMathLib.getTickAtSqrtRatio(OracleGuardLib.computeNormalizedSqrtPriceX96(num, den));
        if (OracleGuardLib.absTickDiff(twap5m, clTick) > MAX_VOL_CL_DEV_TICKS) {
            return (prev, false);
        }

        uint256 dt = block.timestamp - uint256(prev.lastUpdatedAt);
        uint256 newVar;

        if (dt >= BACKFILL_STEP_SEC && clFactory != address(0)) {
            address poolTape = ICLFactory(clFactory).clPoolTape();
            if (poolTape != address(0)) {
                (bool okBackfill, uint256 backfilledVar) = _tryBackfillEwma(
                    poolTape, bridgePool, prev, twap5m, dt, alpha1hBps, minVarBps
                );
                if (okBackfill) {
                    newVar = backfilledVar;
                }
            }
        }
        if (newVar == 0) {
            newVar = _applyEwmaStep(prev.ewmaAnnVarBps, prev.lastTick, twap5m, dt, alpha1hBps, minVarBps);
        }

        next = AssetVolState({
            ewmaAnnVarBps: uint64(newVar),
            lastTick: twap5m,
            lastUpdatedAt: uint40(block.timestamp)
        });
        updated = true;
    }

    function _tryBackfillEwma(
        address poolTape,
        address bridgePool,
        AssetVolState memory prev,
        int24 terminalTwap5m,
        uint256 dt,
        uint256 alpha1hBps,
        uint64 minVarBps
    ) internal view returns (bool ok, uint256 curVar) {
        uint256 nBack = dt / BACKFILL_STEP_SEC;
        if (nBack > MAX_BACKFILL_STEPS) nBack = MAX_BACKFILL_STEPS;
        if (nBack == 0) return (false, 0);

        uint48[] memory secsAgo = new uint48[](nBack);
        for (uint256 j = 0; j < nBack; ++j) {
            secsAgo[j] = uint48((nBack - j) * BACKFILL_STEP_SEC);
        }
        ICLPoolTape.ObservationSlots memory noExtra =
            ICLPoolTape.ObservationSlots({slot2: false, slot3: false, slot4: false, slot5: false, slot6: false});

        try ICLPoolTape(poolTape).observe(bridgePool, secsAgo, noExtra) returns (ICLPoolTape.Observation[] memory obs) {
            curVar = prev.ewmaAnnVarBps;
            uint256 curTs = uint256(prev.lastUpdatedAt);
            int24 curTick = prev.lastTick;

            for (uint256 j = 0; j < obs.length; ++j) {
                uint256 obsTs = uint256(obs[j].blockTimestamp);
                // Red-team guard: skip clamped duplicates (dh == 0), stale points <= curTs, sub-1h slivers,
                // and points too close (< 30m) to block.timestamp so variance denominators stay well-conditioned.
                if (obsTs < curTs + MIN_VOL_UPDATE_INTERVAL || obsTs + 1_800 > block.timestamp) {
                    continue;
                }
                uint256 dh = obsTs - curTs;
                curVar = _applyEwmaStep(curVar, curTick, obs[j].closeTick, dh, alpha1hBps, minVarBps);
                curTs = obsTs;
                curTick = obs[j].closeTick;
            }

            uint256 finalDh = block.timestamp - curTs;
            curVar = _applyEwmaStep(curVar, curTick, terminalTwap5m, finalDh, alpha1hBps, minVarBps);
            return (true, curVar);
        } catch {
            return (false, 0);
        }
    }

    function _applyEwmaStep(
        uint256 prevVar,
        int24 fromTick,
        int24 toTick,
        uint256 dh,
        uint256 alpha1hBps,
        uint64 minVarBps
    ) internal pure returns (uint256 newVar) {
        if (dh == 0) return prevVar;
        int256 rawDiff = int256(toTick) - int256(fromTick);
        uint256 absDtick = rawDiff < 0 ? uint256(-rawDiff) : uint256(rawDiff);

        // Scale Winsorization cap by sqrt(max(1, dh / 1h)), capped at 4000 ticks
        uint256 hoursSqrt = Math.sqrt(dh / 3_600);
        if (hoursSqrt == 0) hoursSqrt = 1;
        uint256 maxStep = uint256(uint24(MAX_VOL_TICK_STEP)) * hoursSqrt;
        if (maxStep > 4_000) maxStep = 4_000;
        if (absDtick > maxStep) absDtick = maxStep;

        // Annualized variance in bps: (dtick * 1e-4)^2 * (365d / dh) * 1e4 = (dtick^2 * 31_536_000) / (dh * 10_000)
        uint256 sampleAnnVarBps = Math.mulDiv(absDtick * absDtick, 365 days, dh * 10_000);
        uint256 alphaBps = Math.mulDiv(alpha1hBps, dh, 3_600);
        if (alphaBps > EWMA_MAX_ALPHA_BPS) alphaBps = EWMA_MAX_ALPHA_BPS;

        newVar = (prevVar * (10_000 - alphaBps) + sampleAnnVarBps * alphaBps) / 10_000;
        if (newVar < minVarBps) newVar = minVarBps;
        if (newVar > MAX_EWMA_VAR_BPS) newVar = MAX_EWMA_VAR_BPS;
    }

    struct CandidateScoreReq {
        address clFactory;
        address gaugeFactory;
        address aeroWethPool;
        address weth;
        address cbbtc;
        address usdc;
        address aero;
        FeedConfig feedEth;
        FeedConfig feedBtc;
        FeedConfig feedUsdc;
        FeedConfig feedAero;
        address cvAddr;
        uint256 evalUsdX18;
        bool isCurrent;
        uint256 curCoreBal;
        uint128 excludePoolLiq;
        uint128 excludeStakedLiq;
        uint128 excludePoolLiq24h;
        uint128 excludeStakedLiq24h;
    }

    /// @notice Simulates a candidate CoreVault's centered range at `evalUsdX18` and computes its live gross APR (bps)
    ///         plus explicit target-health flag (`healthy == false` when OOR, unstaked, or tape/price unavailable).
    function scoreCandidate(CandidateScoreReq memory r) public view returns (bool healthy, uint256 liveAprBps) {
        (, uint256 pEth) = OracleGuardLib.tryReadChainlinkPriceX18(r.feedEth);
        (, uint256 pBtc) = OracleGuardLib.tryReadChainlinkPriceX18(r.feedBtc);
        (, uint256 pUsdc) = OracleGuardLib.tryReadChainlinkPriceX18(r.feedUsdc);
        if (pEth == 0 || pBtc == 0 || pUsdc == 0) return (false, 0);

        TapeAnalyticsLib.ShortAprParams memory sp;
        sp.clFactory = r.clFactory;
        sp.gaugeFactory = r.gaugeFactory;
        sp.pAero = OracleGuardLib.tryReadAeroPriceWithFallback(r.feedAero, r.aero, r.aeroWethPool, pEth);
        sp.isCurrent = r.isCurrent;
        sp.excludePoolLiq = r.excludePoolLiq;
        sp.excludeStakedLiq = r.excludeStakedLiq;
        sp.excludePoolLiq24h = r.excludePoolLiq24h;
        sp.excludeStakedLiq24h = r.excludeStakedLiq24h;

        ICoreVault cv = ICoreVault(r.cvAddr);
        sp.pool = cv.POOL();
        sp.gauge = cv.GAUGE();
        address t0 = cv.TOKEN0();
        address t1 = cv.TOKEN1();
        sp.p0 = t0 == r.weth ? pEth : (t0 == r.cbbtc ? pBtc : (t0 == r.usdc ? pUsdc : 0));
        sp.p1 = t1 == r.weth ? pEth : (t1 == r.cbbtc ? pBtc : (t1 == r.usdc ? pUsdc : 0));
        if (sp.p0 == 0 || sp.p1 == 0) return (false, 0);
        sp.d0 = IERC20Metadata(t0).decimals();
        sp.d1 = IERC20Metadata(t1).decimals();

        // P11-H01 Fix: use 5m TWAP (not raw slot0) so atomic flash-swaps on rival pools can NEVER suppress
        // a superior candidate and deflect rotate() into a 24h Wide Bunker lockout!
        (bool ok5m, int24 twap5m) = OracleGuardLib.tryConsultTwapTick(sp.pool, 300);
        if (!ok5m) return (false, 0);
        uint160 sqrtP = StrategyMathLib.getSqrtRatioAtTick(twap5m);
        StrategyParams memory params = cv.strategyParams();
        (int24 lo, int24 hi) =
            StrategyMathLib.computeTargetRange(twap5m, twap5m, cv.TICK_SPACING(), params.halfWidthTicks, params.skewK);

        // P25-B1 Fix: probe at >= $1,000 for 8-dec cbBTC precision in (probeLiq / probeUsd), then scale to
        // true r.evalUsdX18 for BOTH pool self-dilution (when >= 1,000 liq) AND dead-gauge liqMain entry dilution!
        uint256 probeUsd = r.evalUsdX18 > 1_000e18 ? r.evalUsdX18 : 1_000e18;
        uint256 halfUsd = probeUsd / 2;
        uint128 probeLiq = StrategyMathLib.getLiquidityForAmounts(
            sqrtP,
            lo,
            hi,
            Math.mulDiv(halfUsd, 10 ** uint256(sp.d0), sp.p0),
            Math.mulDiv(halfUsd, 10 ** uint256(sp.d1), sp.p1)
        );
        if (probeLiq == 0) return (false, 0);

        (uint256 r0, uint256 r1) = StrategyMathLib.getAmountsForLiquidity(sqrtP, lo, hi, probeLiq, false);
        uint256 probeUsdActual =
            Math.mulDiv(r0, sp.p0, 10 ** uint256(sp.d0)) + Math.mulDiv(r1, sp.p1, 10 ** uint256(sp.d1));
        if (probeUsdActual == 0) return (false, 0);

        uint256 entryLiq = Math.mulDiv(probeLiq, r.evalUsdX18, probeUsdActual);
        if (entryLiq >= 1_000 && entryLiq <= type(uint128).max) {
            sp.simLiq = uint128(entryLiq);
            sp.simUsd = r.evalUsdX18;
        } else {
            sp.simLiq = probeLiq;
            sp.simUsd = probeUsdActual;
        }
        if (sp.simUsd == 0) return (false, 0);

        (bool liqOk, uint256 feeAprBps, uint256 aeroAprBps) = TapeAnalyticsLib.computeShortWindowFeeAndAeroAprBps(sp);
        if (!liqOk) return (false, 0);

        PositionState memory pos = cv.getPositionState();
        bool gaugeDead = TapeAnalyticsLib.isGaugeZeroCapOrInactive(sp.gauge, r.gaugeFactory);
        if (cv.activeSupply() > 0) {
            if (!r.isCurrent && (twap5m < pos.baseLower || twap5m >= pos.baseUpper)) {
                return (false, 0);
            }
            bool earningAero = pos.yieldState == ActiveYieldState.AERO_EARNING;
            if (earningAero && pos.mainTokenId != 0 && sp.gauge != address(0)) {
                bool staked = ICLGauge(sp.gauge).stakedContains(r.cvAddr, pos.mainTokenId);
                if (staked) {
                    // P11-H03, P20-B2 & P25-B1 Fix: continuous, flash-deposit-immune dead-gauge fee scoring using
                    // true scaled `entryLiq` (not floored probe liquidity!) against invariant `liqMain`.
                    if (gaugeDead) {
                        (uint128 liqBase,, uint128 liqMain, uint128 liqStaging,,) = cv.totalBuckets();
                        if (!r.isCurrent) {
                            uint256 denom = uint256(liqMain) + entryLiq;
                            return (true, denom > 0 ? Math.mulDiv(feeAprBps, entryLiq, denom) : 0);
                        }
                        uint128 effStg = cv.effectiveSettledStagingLiq();
                        uint256 sup = cv.totalSupply();
                        uint256 ourBase = sup > 0 ? Math.mulDiv(liqBase, r.curCoreBal, sup) : 0;
                        uint256 ownUnstaked = ourBase > liqMain ? ourBase - liqMain : 0;
                        if (ownUnstaked > liqStaging) ownUnstaked = liqStaging;
                        uint256 creditedStg = ownUnstaked > effStg ? ownUnstaked : uint256(effStg);
                        uint256 totBase = uint256(liqMain) + creditedStg;
                        return (true, totBase > 0 ? Math.mulDiv(feeAprBps, creditedStg, totBase) : 0);
                    }
                } else if (gaugeDead) {
                    // Unstaked with dead gauge -> healthy FEE_EARNING (never false-rejected!)
                    earningAero = false;
                } else {
                    // P21-B2 & P22-B1 Fix: NEVER read raw slot0() on rival pools (blocks P11-H01 flash-swap deflection!),
                    // and ONLY exclude/downgrade long (>300-block) zero-emission early-grace windows — NEVER disqualify
                    // healthy live-gauge rivals inside a normal <=300-block post-unlock consolidation grace!
                    if (!r.isCurrent && pos.restakeGraceUntilBlock > block.number + 300) {
                        return (false, 0);
                    }
                    // P21-A1 defense-in-depth: if active vault is unstaked under a >300-block grace, score feeAprBps
                    earningAero = !(r.isCurrent && pos.restakeGraceUntilBlock > block.number + 300);
                }
            }
            uint256 rawApr = earningAero ? aeroAprBps : feeAprBps;
            // P22-A1 Fix: scale active vault APR by true active-LP share `baseVal1 / (baseVal1 + limVal1 + idleVal1)`
            // (non-current rivals score full post-rebalance APR since rotate() auto-heals excess idle on entry,
            // preventing cheap idle-poisoning rival deflection!).
            if (r.isCurrent && rawApr > 0) {
                (uint128 lb, uint128 ll,,, uint128 id0, uint128 id1) = cv.totalBuckets();
                if (ll > 0 || id0 > 0 || id1 > 0) {
                    (uint256 baseV1, uint256 limV1, uint256 idleV1) = StrategyMathLib.computeBucketValues1(
                        sqrtP, pos.baseLower, pos.baseUpper, lb, pos.limitLower, pos.limitUpper, ll, id0, id1
                    );
                    uint256 totV1 = baseV1 + limV1 + idleV1;
                    if (totV1 > 0) rawApr = Math.mulDiv(rawApr, baseV1, totV1);
                }
            }
            return (true, rawApr);
        } else {
            // P9-H01 Fix: respect pos.yieldState on emptied/unseeded vaults too — if a slot is in FEE_EARNING,
            // _initialSeed leaves it unstaked earning swap fees (prevents 15m ping-pong churn into FEE_EARNING slots!)
            bool earningAero = pos.yieldState == ActiveYieldState.AERO_EARNING && !gaugeDead;
            return (true, earningAero ? aeroAprBps : feeAprBps);
        }
    }
}
