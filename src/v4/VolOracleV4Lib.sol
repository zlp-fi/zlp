// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICLFactory, ICLPool} from "../interfaces/IAeroCL.sol";
import {ICLGauge, ICLPoolTape} from "../interfaces/IAeroGaugeAndTape.sol";
import {
    ActiveYieldState,
    FeedConfig,
    ICoreVault,
    OracleTier,
    PositionState,
    StrategyParams,
    YieldModeConfig
} from "../interfaces/IAeroALM.sol";
import {OracleGuardLib} from "../libraries/OracleGuardLib.sol";
import {StrategyMathLib} from "../libraries/StrategyMathLib.sol";
import {TapeAnalyticsLib} from "../libraries/TapeAnalyticsLib.sol";
import {VolOracleLib} from "../libraries/VolOracleLib.sol";
import {CoreVaultLogicV4Lib} from "./CoreVaultLogicV4Lib.sol";

interface ICoreVaultV4Meta {
    function v4Config() external view returns (CoreVaultLogicV4Lib.V4Config memory);
    function driftState() external view returns (CoreVaultLogicV4Lib.DriftState memory);
}

/// @title VolOracleV4Lib
/// @notice Stateless external library for Freevert v4 Dual-Speed EWMA Realized-Variance tracking (1 storage slot:
///         fast crash detector + slow anti-whipsaw baseline) and optimal `max(Staked AERO, Unstaked Fee)` candidate scoring.
library VolOracleV4Lib {
    uint32 internal constant MIN_VOL_UPDATE_INTERVAL = 3_600;
    uint32 internal constant BACKFILL_STEP_SEC = 14_400;
    uint8 internal constant MAX_BACKFILL_STEPS = 6;
    int24 internal constant MAX_VOL_TICK_STEP = 800;
    int24 internal constant MAX_VOL_CL_DEV_TICKS = 100;
    uint64 internal constant MAX_EWMA_VAR_BPS = 40_000;
    uint256 internal constant EWMA_MAX_ALPHA_BPS = 5_000;

    // Dual-speed EWMA half-lives:
    //   ETH/BTC : Fast = 12h (561 bps/h), Slow = 24h (285 bps/h), Floor = 225 bps (15% vol)
    //   USD     : Fast =  6h (1091 bps/h), Slow = 24h (285 bps/h), Floor = 400 bps (20% vol)
    uint256 public constant EWMA12_ALPHA_1H_BPS = 561; // 1 - 0.5^(1/12)
    uint256 public constant EWMA6_ALPHA_1H_BPS = 1_091; // 1 - 0.5^(1/6)
    uint256 public constant EWMA24_ALPHA_1H_BPS = 285; // 1 - 0.5^(1/24)

    uint64 public constant MIN_ETHBTC_VAR_BPS = 225; // 15% annualized vol floor
    uint64 public constant MIN_USD_PAIR_VAR_BPS = 400; // 20% annualized vol floor

    /// @dev Packs cleanly into a single 32-byte storage slot (64 + 64 + 24 + 40 = 192 bits).
    struct DualVolState {
        uint64 fastEwmaVarBps;
        uint64 slowEwmaVarBps;
        int24 lastTick;
        uint40 lastUpdatedAt;
    }

    function effectiveVarBps(DualVolState memory v) public pure returns (uint64) {
        return v.fastEwmaVarBps >= v.slowEwmaVarBps ? v.fastEwmaVarBps : v.slowEwmaVarBps;
    }

    function computeLvrBps(uint64 varBps, int24 halfWidthTicks) public pure returns (uint256) {
        return VolOracleLib.computeLvrBps(varBps, halfWidthTicks);
    }

    /// @notice Updates both fast & slow EWMA variances from 5m TWAP (with 6x4h CLPoolTape backfill when lapsed >= 4h).
    function computeUpdatedDualVol(
        DualVolState memory prev,
        address clFactory,
        address bridgePool,
        address sequencerFeed,
        FeedConfig memory feedA,
        FeedConfig memory feedB,
        address tokenA,
        uint256 fastAlpha1hBps,
        uint256 slowAlpha1hBps,
        uint64 minVarBps
    ) public view returns (DualVolState memory next, bool updated) {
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
        uint256 newFast;
        uint256 newSlow;

        if (dt >= BACKFILL_STEP_SEC && clFactory != address(0)) {
            address poolTape = ICLFactory(clFactory).clPoolTape();
            if (poolTape != address(0)) {
                (bool okBf, uint256 bfFast, uint256 bfSlow) = _tryBackfillDual(
                    poolTape, bridgePool, prev, twap5m, dt, fastAlpha1hBps, slowAlpha1hBps, minVarBps
                );
                if (okBf) {
                    newFast = bfFast;
                    newSlow = bfSlow;
                }
            }
        }
        if (newFast == 0) {
            newFast = _applyStep(prev.fastEwmaVarBps, prev.lastTick, twap5m, dt, fastAlpha1hBps, minVarBps);
            newSlow = _applyStep(prev.slowEwmaVarBps, prev.lastTick, twap5m, dt, slowAlpha1hBps, minVarBps);
        }

        next = DualVolState({
            fastEwmaVarBps: uint64(newFast),
            slowEwmaVarBps: uint64(newSlow),
            lastTick: twap5m,
            lastUpdatedAt: uint40(block.timestamp)
        });
        updated = true;
    }

    function _tryBackfillDual(
        address poolTape,
        address bridgePool,
        DualVolState memory prev,
        int24 terminalTwap5m,
        uint256 dt,
        uint256 fastAlpha1hBps,
        uint256 slowAlpha1hBps,
        uint64 minVarBps
    ) internal view returns (bool ok, uint256 curFast, uint256 curSlow) {
        uint256 nBack = dt / BACKFILL_STEP_SEC;
        if (nBack > MAX_BACKFILL_STEPS) nBack = MAX_BACKFILL_STEPS;
        if (nBack == 0) return (false, 0, 0);

        uint48[] memory secsAgo = new uint48[](nBack);
        for (uint256 j = 0; j < nBack; ++j) {
            secsAgo[j] = uint48((nBack - j) * BACKFILL_STEP_SEC);
        }
        ICLPoolTape.ObservationSlots memory noExtra =
            ICLPoolTape.ObservationSlots({slot2: false, slot3: false, slot4: false, slot5: false, slot6: false});

        try ICLPoolTape(poolTape).observe(bridgePool, secsAgo, noExtra) returns (ICLPoolTape.Observation[] memory obs) {
            curFast = prev.fastEwmaVarBps;
            curSlow = prev.slowEwmaVarBps;
            uint256 curTs = uint256(prev.lastUpdatedAt);
            int24 curTick = prev.lastTick;

            for (uint256 j = 0; j < obs.length; ++j) {
                uint256 obsTs = uint256(obs[j].blockTimestamp);
                if (obsTs < curTs + MIN_VOL_UPDATE_INTERVAL || obsTs + 1_800 > block.timestamp) continue;
                uint256 dh = obsTs - curTs;
                curFast = _applyStep(curFast, curTick, obs[j].closeTick, dh, fastAlpha1hBps, minVarBps);
                curSlow = _applyStep(curSlow, curTick, obs[j].closeTick, dh, slowAlpha1hBps, minVarBps);
                curTs = obsTs;
                curTick = obs[j].closeTick;
            }
            uint256 finalDh = block.timestamp - curTs;
            curFast = _applyStep(curFast, curTick, terminalTwap5m, finalDh, fastAlpha1hBps, minVarBps);
            curSlow = _applyStep(curSlow, curTick, terminalTwap5m, finalDh, slowAlpha1hBps, minVarBps);
            return (true, curFast, curSlow);
        } catch {
            return (false, 0, 0);
        }
    }

    function _applyStep(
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
        uint256 hoursSqrt = Math.sqrt(dh / 3_600);
        if (hoursSqrt == 0) hoursSqrt = 1;
        uint256 maxStep = uint256(uint24(MAX_VOL_TICK_STEP)) * hoursSqrt;
        if (maxStep > 4_000) maxStep = 4_000;
        if (absDtick > maxStep) absDtick = maxStep;

        uint256 sampleAnnVarBps = Math.mulDiv(absDtick * absDtick, 365 days, dh * 10_000);
        uint256 alphaBps = Math.mulDiv(alpha1hBps, dh, 3_600);
        if (alphaBps > EWMA_MAX_ALPHA_BPS) alphaBps = EWMA_MAX_ALPHA_BPS;

        newVar = (prevVar * (10_000 - alphaBps) + sampleAnnVarBps * alphaBps) / 10_000;
        if (newVar < minVarBps) newVar = minVarBps;
        if (newVar > MAX_EWMA_VAR_BPS) newVar = MAX_EWMA_VAR_BPS;
    }

    struct CandidateScoreV4 {
        bool healthy;
        uint256 bestGrossAprBps;
        uint256 aeroAprBps;
        uint256 feeAprBps;
        ActiveYieldState optimalYieldState;
    }

    /// @notice Scores a v4 candidate CoreVault:
    ///         - Evaluates BOTH Staked AERO APR and Unstaked Swap-Fee APR (self-dilution-adjusted!).
    ///         - When `params.yieldMode == YieldModeConfig.AUTO`, scores `max(aeroAprBps, feeAprBps)` so MetaVaultV4
    ///           automatically captures Aerodrome's dynamic volatility-surge swap fees!
    ///         - Relaxes the out-of-range rejection for single-sided v4 vaults sitting within `deadband + ts + 50t` of spot.
    function scoreCandidateV4(VolOracleLib.CandidateScoreReq memory r)
        public
        view
        returns (CandidateScoreV4 memory out)
    {
        (, uint256 pEth) = OracleGuardLib.tryReadChainlinkPriceX18(r.feedEth);
        (, uint256 pBtc) = OracleGuardLib.tryReadChainlinkPriceX18(r.feedBtc);
        (, uint256 pUsdc) = OracleGuardLib.tryReadChainlinkPriceX18(r.feedUsdc);
        if (pEth == 0 || pBtc == 0 || pUsdc == 0) return out;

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
        if (sp.p0 == 0 || sp.p1 == 0) return out;
        sp.d0 = IERC20Metadata(t0).decimals();
        sp.d1 = IERC20Metadata(t1).decimals();

        (bool ok5m, int24 twap5m) = OracleGuardLib.tryConsultTwapTick(sp.pool, 300);
        if (!ok5m) return out;
        uint160 sqrtP = StrategyMathLib.getSqrtRatioAtTick(twap5m);
        StrategyParams memory params = cv.strategyParams();
        int24 ts = cv.TICK_SPACING();
        (int24 lo, int24 hi) = StrategyMathLib.computeTargetRange(twap5m, twap5m, ts, params.halfWidthTicks, params.skewK);

        uint256 probeUsd = r.evalUsdX18 > 1_000e18 ? r.evalUsdX18 : 1_000e18;
        uint256 halfUsd = probeUsd / 2;
        uint128 probeLiq = StrategyMathLib.getLiquidityForAmounts(
            sqrtP,
            lo,
            hi,
            Math.mulDiv(halfUsd, 10 ** uint256(sp.d0), sp.p0),
            Math.mulDiv(halfUsd, 10 ** uint256(sp.d1), sp.p1)
        );
        if (probeLiq == 0) return out;

        (uint256 r0, uint256 r1) = StrategyMathLib.getAmountsForLiquidity(sqrtP, lo, hi, probeLiq, false);
        uint256 probeUsdActual =
            Math.mulDiv(r0, sp.p0, 10 ** uint256(sp.d0)) + Math.mulDiv(r1, sp.p1, 10 ** uint256(sp.d1));
        if (probeUsdActual == 0) return out;

        uint256 entryLiq = Math.mulDiv(probeLiq, r.evalUsdX18, probeUsdActual);
        if (entryLiq >= 1_000 && entryLiq <= type(uint128).max) {
            sp.simLiq = uint128(entryLiq);
            sp.simUsd = r.evalUsdX18;
        } else {
            sp.simLiq = probeLiq;
            sp.simUsd = probeUsdActual;
        }
        if (sp.simUsd == 0) return out;

        (bool liqOk, uint256 feeAprBps, uint256 aeroAprBps) = TapeAnalyticsLib.computeShortWindowFeeAndAeroAprBps(sp);
        if (!liqOk) return out;

        PositionState memory pos = cv.getPositionState();
        bool gaugeDead = TapeAnalyticsLib.isGaugeZeroCapOrInactive(sp.gauge, r.gaugeFactory);
        uint256 effAero = gaugeDead ? 0 : aeroAprBps;

        // P10-1 Fix: recognize Drift-Cap's 460-block auction grace as normal (NOT a dead-emission early-exit grace!)
        uint256 maxNormalGrace = block.number + 300;
        if (cv.activeSupply() > 0) {
            // Hostile Reviewer Fix #6: allow single-sided v4 rivals sitting within deadband + ts + 50t of spot!
            int24 allowMargin = 0;
            try ICoreVaultV4Meta(r.cvAddr).v4Config() returns (CoreVaultLogicV4Lib.V4Config memory v4c) {
                if (v4c.singleSidedTrailing) {
                    allowMargin = v4c.trailDeadbandTicks + ts + 50;
                }
            } catch {}
            try ICoreVaultV4Meta(r.cvAddr).driftState() returns (CoreVaultLogicV4Lib.DriftState memory ds) {
                uint256 cap = block.number + 460;
                uint256 g = uint256(ds.driftAuctionGraceUntil) < cap ? uint256(ds.driftAuctionGraceUntil) : cap;
                if (g > maxNormalGrace) maxNormalGrace = g;
            } catch {}
            if (!r.isCurrent && (twap5m < pos.baseLower - allowMargin || twap5m >= pos.baseUpper + allowMargin)) {
                return out;
            }
            if (
                !r.isCurrent && pos.yieldState == ActiveYieldState.AERO_EARNING && pos.mainTokenId != 0
                    && sp.gauge != address(0) && !gaugeDead && !ICLGauge(sp.gauge).stakedContains(r.cvAddr, pos.mainTokenId)
                    && pos.restakeGraceUntilBlock > maxNormalGrace
            ) {
                return out;
            }
        }

        out.healthy = true;
        out.aeroAprBps = effAero;
        out.feeAprBps = feeAprBps;
        out.optimalYieldState =
            (params.yieldMode == YieldModeConfig.ALWAYS_FEES || gaugeDead || (params.yieldMode == YieldModeConfig.AUTO && feeAprBps > effAero))
            ? ActiveYieldState.FEE_EARNING
            : ActiveYieldState.AERO_EARNING;

        // F-02 / V4-M03 Fix: score ACTUAL active yield stream (pos.yieldState + stakedContains + dead-gauge + bucket dilution)
        // rather than hypothetical max(fee, aero) so 6h MODE_SWITCH_COOLDOWN or staked dead gauges NEVER block Fast De-Risk!
        bool hasSupply = cv.activeSupply() > 0;
        bool stakedNow =
            hasSupply && pos.mainTokenId != 0 && sp.gauge != address(0) && ICLGauge(sp.gauge).stakedContains(r.cvAddr, pos.mainTokenId);

        uint256 liveApr;
        if (!hasSupply) {
            // P2-4 Fix (v3 P9-H01 parity): respect persisted pos.yieldState on emptied vaults so FEE_EARNING
            // slots are never mis-scored as AERO_EARNING (prevents 15m ping-pong churn & Bunker re-entry break).
            bool willStake = pos.yieldState == ActiveYieldState.AERO_EARNING && sp.gauge != address(0)
                && params.yieldMode != YieldModeConfig.ALWAYS_FEES && !gaugeDead;
            liveApr = willStake ? effAero : feeAprBps;
        } else if (pos.yieldState == ActiveYieldState.AERO_EARNING) {
            if (gaugeDead) {
                if (stakedNow) {
                    // P2-3 Fix (v3 P11-H03/P20-B2/P25-B1 parity): flash-deposit-immune dead-gauge fee scoring using
                    // invariant liqMain + entryLiq (non-current) or settled/own staging (current).
                    (uint128 liqBase,, uint128 liqMain, uint128 liqStaging,,) = cv.totalBuckets();
                    if (!r.isCurrent) {
                        uint256 denom = uint256(liqMain) + entryLiq;
                        liveApr = denom > 0 ? Math.mulDiv(feeAprBps, entryLiq, denom) : 0;
                    } else {
                        uint128 effStg = cv.effectiveSettledStagingLiq();
                        uint256 sup = cv.totalSupply();
                        uint256 ourBase = sup > 0 ? Math.mulDiv(liqBase, r.curCoreBal, sup) : 0;
                        uint256 ownUnstaked = ourBase > liqMain ? ourBase - liqMain : 0;
                        if (ownUnstaked > liqStaging) ownUnstaked = liqStaging;
                        uint256 creditedStg = ownUnstaked > effStg ? ownUnstaked : uint256(effStg);
                        uint256 totBase = uint256(liqMain) + creditedStg;
                        liveApr = totBase > 0 ? Math.mulDiv(feeAprBps, creditedStg, totBase) : 0;
                    }
                } else {
                    liveApr = feeAprBps;
                }
            } else if (stakedNow || pos.restakeGraceUntilBlock <= maxNormalGrace) {
                liveApr = effAero;
            } else {
                liveApr = feeAprBps;
            }
        } else {
            liveApr = feeAprBps;
        }

        // P4-2 / P6-2 / P6-3 / P9-2 / P10-2 Fix:
        //   - Scale baseV1/totV1 symmetrically on current and non-dirty rivals (zero twin ping-pong).
        //   - Align excessLim to * 20 (matching StrategyMathLib & CoreVaultLogicV4Lib).
        //   - Require sureExcessIdle (* 19 > baseV1, > 5.26%) before relaxing cooldown to 1s so twap5m-vs-slot0 jitter
        //     never misclassifies a cooldown-locked rival as 1s-healable.
        if (hasSupply && liveApr > 0) {
            (uint128 liqBase, uint128 liqLimit,,, uint128 idle0, uint128 idle1) = cv.totalBuckets();
            if (liqLimit > 0 || idle0 > 0 || idle1 > 0) {
                (uint256 baseV1, uint256 limV1, uint256 idleV1) = StrategyMathLib.computeBucketValues1(
                    sqrtP, pos.baseLower, pos.baseUpper, liqBase, pos.limitLower, pos.limitUpper, liqLimit, idle0, idle1
                );
                bool willCleanOnEntry = false;
                if (!r.isCurrent) {
                    bool excessIdle = idleV1 * 20 > baseV1;
                    bool excessLim = limV1 * 20 > baseV1;
                    bool sureExcessIdle = idleV1 * 19 > baseV1;
                    bool nearDirty = idleV1 * 21 > baseV1 || limV1 * 21 > baseV1;
                    willCleanOnEntry = excessIdle || excessLim;
                    if (nearDirty) {
                        (bool locked,) = cv.isLockupActive();
                        bool onCooldown = sureExcessIdle
                            ? (block.timestamp <= pos.lastRebalanceAt)
                            : (block.timestamp < uint256(pos.lastRebalanceAt) + params.cooldown);
                        // P9-2 & P9-4 Fix: verify flash-proof rebalance oracle readiness (twapMain & Tier-1 clTick,
                        // zero slot0() dependence), non-dust baseV1 >= 25, and conservative * 21 boundary margin!
                        bool oracleReady = true;
                        (bool okMain, int24 twapMain) = OracleGuardLib.tryConsultTwapTick(sp.pool, params.twapWindow);
                        if (!okMain || OracleGuardLib.absTickDiff(twap5m, twapMain) > params.maxDeviationTicks) {
                            oracleReady = false;
                        } else if (cv.ORACLE_TIER() == OracleTier.TIER_1_DUAL_ORACLE) {
                            uint160 sqrtClX96 = OracleGuardLib.computeNormalizedSqrtPriceX96(
                                sp.p0 * (10 ** uint256(sp.d1)), sp.p1 * (10 ** uint256(sp.d0))
                            );
                            int24 clTick = StrategyMathLib.getTickAtSqrtRatio(sqrtClX96);
                            if (OracleGuardLib.absTickDiff(twap5m, clTick) > 100) oracleReady = false;
                        }
                        if (locked || onCooldown || !oracleReady || baseV1 < 25) {
                            out.healthy = false;
                            out.bestGrossAprBps = 0;
                            return out;
                        }
                    }
                }
                uint256 totV1 = baseV1 + limV1 + idleV1;
                if (!willCleanOnEntry && totV1 > 0) {
                    liveApr = Math.mulDiv(liveApr, baseV1, totV1);
                }
            }
        }
        out.bestGrossAprBps = liveApr;
    }
}
