// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ICLFactory, ICLPool} from "../interfaces/IAeroCL.sol";
import {ICLGauge, ICLGaugeFactory, ICLGaugeTape, ICLPoolTape, ILeafVoter} from "../interfaces/IAeroGaugeAndTape.sol";
import {ActiveYieldState, FeedConfig, OracleTier, PositionState} from "../interfaces/IAeroALM.sol";
import {OracleGuardLib} from "./OracleGuardLib.sol";
import {StrategyMathLib} from "./StrategyMathLib.sol";

/// @title TapeAnalyticsLib
/// @notice Flash-loan-proof, afterSwapFee-clean, self-dilution-aware 24h yield comparison from Aero CLPoolTape & CLGaugeTape.
library TapeAnalyticsLib {
    uint48 internal constant TAPE_WINDOW_24H = 86_400;
    uint48 internal constant TAPE_WINDOW_1H = 3_600;
    uint256 internal constant RATE_SCALE = 86_400; // M-03 Fix: scale per-day raw token1 units to prevent 8-dec cbBTC truncation
    uint256 internal constant HYSTERESIS_NUM = 11_500; // 1.15x (15% hysteresis threshold)
    uint256 internal constant HYSTERESIS_DEN = 10_000;
    uint256 internal constant MAX_PIPS = 1_000_000;

    struct YieldEvalReq {
        address coreVault;
        address clFactory;
        address gaugeFactory;
        address pool;
        address gauge;
        address aero;
        address weth;
        address aeroWethPool;
        address aeroHopPool;
        uint128 vaultLiqBase;
        ActiveYieldState currentState;
        OracleTier tier;
        FeedConfig feed0;
        FeedConfig feed1;
        FeedConfig aeroFeed;
        address sequencerFeed;
    }

    struct YieldEvaluation {
        bool zeroCapOrInactive;
        uint256 aeroPerSec; // Vault expected AERO/sec (1e18) if staked
        uint256 aeroValueInToken1PerSec; // Vault expected AERO/sec converted to token1 raw units
        uint256 unstakedFeeInToken1PerSec; // Vault expected net unstaked fee/sec in token1 raw units
        ActiveYieldState recommendedState;
        bool exceedsHysteresis;
    }

    function isGaugeZeroCapOrInactive(address gauge, address gaugeFactory) public view returns (bool) {
        if (gauge == address(0) || gaugeFactory == address(0)) return true;
        if (ICLGaugeFactory(gaugeFactory).emergencyWithdrawEnabled()) return true;
        if (ICLGaugeFactory(gaugeFactory).emissionCap(gauge) == 0) return true;
        address voter = ICLGauge(gauge).voter();
        if (voter == address(0) || !ILeafVoter(voter).isActivated(gauge)) return true;
        return false;
    }

    /// @notice Reads 24h `beforeSwap` fees and volumes from `CLPoolTape` using modular uint120 subtraction.
    function readPoolTape24h(address clFactory, address pool)
        public
        view
        returns (bool ok, uint256 dt, uint256 fee0, uint256 fee1, uint256 vol0, uint256 vol1)
    {
        return _readPoolTapeWindow(clFactory, pool, TAPE_WINDOW_24H);
    }

    function _readPoolTapeWindow(address clFactory, address pool, uint48 windowSec)
        internal
        view
        returns (bool ok, uint256 dt, uint256 fee0, uint256 fee1, uint256 vol0, uint256 vol1)
    {
        address poolTape = ICLFactory(clFactory).clPoolTape();
        if (poolTape == address(0)) return (false, 0, 0, 0, 0, 0);

        uint48[] memory secondsAgo = new uint48[](2);
        secondsAgo[0] = windowSec;
        secondsAgo[1] = 0;

        ICLPoolTape.ObservationSlots memory slots = ICLPoolTape.ObservationSlots({
            slot2: false,
            slot3: true, // volumes
            slot4: true, // beforeSwap fees
            slot5: false,
            slot6: true // 1c Fix: subtract MEV fees so AUTO yield mode stays accurate if Aero enables MEV fees
        });

        try ICLPoolTape(poolTape).observe(pool, secondsAgo, slots) returns (
            ICLPoolTape.Observation[] memory obs
        ) {
            if (obs.length < 2 || obs[1].blockTimestamp <= obs[0].blockTimestamp) {
                return (false, 0, 0, 0, 0, 0);
            }
            dt = uint256(obs[1].blockTimestamp - obs[0].blockTimestamp);
            if (dt < (uint256(windowSec) * 3) / 4) return (false, 0, 0, 0, 0, 0);
            uint120 df0;
            uint120 df1;
            uint120 dMev0;
            uint120 dMev1;
            uint120 dv0;
            uint120 dv1;
            unchecked {
                df0 = obs[1].cumulativeFee0 - obs[0].cumulativeFee0;
                df1 = obs[1].cumulativeFee1 - obs[0].cumulativeFee1;
                dMev0 = obs[1].cumulativeMevFee0 - obs[0].cumulativeMevFee0;
                dMev1 = obs[1].cumulativeMevFee1 - obs[0].cumulativeMevFee1;
                dv0 = obs[1].cumulativeVolume0 - obs[0].cumulativeVolume0;
                dv1 = obs[1].cumulativeVolume1 - obs[0].cumulativeVolume1;
            }
            uint256 net0 = df0 > dMev0 ? uint256(df0 - dMev0) : 0;
            uint256 net1 = df1 > dMev1 ? uint256(df1 - dMev1) : 0;
            return (true, dt, net0, net1, uint256(dv0), uint256(dv1));
        } catch {
            return (false, 0, 0, 0, 0, 0);
        }
    }

    /// @notice Reads 24h effective emission rate (capped by `emissionCap`) from `CLGaugeTape`.
    function readGaugeTapeRatePerSec(address gaugeFactory, address gauge)
        public
        view
        returns (bool ok, uint256 effectiveAeroPerSec)
    {
        return _readGaugeTapeWindow(gaugeFactory, gauge, TAPE_WINDOW_24H);
    }

    function _readGaugeTapeWindow(address gaugeFactory, address gauge, uint48 windowSec)
        internal
        view
        returns (bool ok, uint256 effectiveAeroPerSec)
    {
        if (isGaugeZeroCapOrInactive(gauge, gaugeFactory)) return (true, 0);

        address gaugeTape = ICLGaugeFactory(gaugeFactory).clGaugeTape();
        uint256 cap = ICLGaugeFactory(gaugeFactory).emissionCap(gauge);
        if (gaugeTape == address(0)) return (false, 0);

        uint48[] memory secondsAgo = new uint48[](2);
        secondsAgo[0] = windowSec;
        secondsAgo[1] = 0;

        try ICLGaugeTape(gaugeTape).observe(gauge, secondsAgo) returns (
            ICLGaugeTape.Observation[] memory obs
        ) {
            if (obs.length < 2 || obs[1].blockTimestamp <= obs[0].blockTimestamp) {
                return (false, 0);
            }
            if (obs[1].cumulativeEffective < obs[0].cumulativeEffective) {
                return (false, 0);
            }
            uint256 dt = uint256(obs[1].blockTimestamp - obs[0].blockTimestamp);
            if (dt < (uint256(windowSec) * 3) / 4) return (false, 0);
            uint256 rawRate = uint256(obs[1].cumulativeEffective - obs[0].cumulativeEffective) / dt;
            effectiveAeroPerSec = rawRate < cap ? rawRate : cap;
            return (true, effectiveAeroPerSec);
        } catch {
            return (false, 0);
        }
    }

    /// @notice Evaluates counterfactual Vault AERO/sec vs Net Unstaked Fee/sec with 15% hysteresis.
    function evaluateOptimalYieldState(YieldEvalReq memory r) public view returns (YieldEvaluation memory eval) {
        eval.recommendedState = r.currentState;
        if (isGaugeZeroCapOrInactive(r.gauge, r.gaugeFactory)) {
            eval.zeroCapOrInactive = true;
            eval.recommendedState = ActiveYieldState.FEE_EARNING;
            eval.exceedsHysteresis = (r.currentState != ActiveYieldState.FEE_EARNING);
            return eval;
        }

        uint128 effVaultLiq = r.vaultLiqBase > 0 ? r.vaultLiqBase : 1e12;

        // Require warm 1h TWAP harmonic liquidity (closes M-6 & L-02: never fall back to manipulable spot liquidity)
        (uint128 poolLiq, uint128 poolStakedLiq) = _tryReadTwapPoolLiquidities(r.clFactory, r.pool, 3600);
        if (poolLiq == 0) return eval;

        // 1. Counterfactual AERO/sec if vault stakes
        (bool gaugeOk, uint256 gaugeRatePerSec) = readGaugeTapeRatePerSec(r.gaugeFactory, r.gauge);
        if (!gaugeOk) return eval;

        bool isCurrentlyStaked = (r.currentState == ActiveYieldState.AERO_EARNING);
        uint256 stakedIfAero = isCurrentlyStaked
            ? (poolStakedLiq > effVaultLiq ? uint256(poolStakedLiq) : uint256(effVaultLiq))
            : (uint256(poolStakedLiq) + uint256(effVaultLiq));
        eval.aeroPerSec = stakedIfAero > 0 ? Math.mulDiv(gaugeRatePerSec, effVaultLiq, stakedIfAero) : 0;

        // 2. Counterfactual unstaked Fee/sec in token1 raw units
        (bool poolOk, uint256 dt, uint256 fee0_24h, uint256 fee1_24h,,) = readPoolTape24h(r.clFactory, r.pool);
        if (!poolOk || dt == 0) return eval;

        (bool twapOk, int24 poolTwap30m) = OracleGuardLib.tryConsultTwapTick(r.pool, 1800);
        if (!twapOk) {
            (, poolTwap30m,,,,) = ICLPool(r.pool).slot0();
        }
        uint160 sqrtPool = StrategyMathLib.getSqrtRatioAtTick(poolTwap30m);

        uint256 totalPoolFeesIn1 = StrategyMathLib.quote0To1(fee0_24h, sqrtPool) + fee1_24h;
        uint24 unstakedFeePips = ICLPool(r.pool).unstakedFee();
        uint256 retentionPips = unstakedFeePips < MAX_PIPS ? (MAX_PIPS - unstakedFeePips) : 0;

        // M-03 Fix: compute scaled per-day (86_400x) token1 rates so 8-decimal cbBTC never truncates to 0 sat/sec
        uint256 activeTotalIfFees = poolLiq > effVaultLiq ? uint256(poolLiq) : uint256(effVaultLiq);
        uint256 netPoolFee24hScaled = Math.mulDiv(totalPoolFeesIn1, retentionPips * RATE_SCALE, dt * MAX_PIPS);
        uint256 fee24hScaled =
            activeTotalIfFees > 0 ? Math.mulDiv(netPoolFee24hScaled, effVaultLiq, activeTotalIfFees) : 0;
        eval.unstakedFeeInToken1PerSec = fee24hScaled / RATE_SCALE;

        // 3. Convert eval.aeroPerSec * RATE_SCALE -> scaled token1 raw units/day (H-02 & P18-M01 Fix)
        (bool conv24hOk, uint256 aero24hScaled) = _convertAeroToToken1(r, eval.aeroPerSec * RATE_SCALE, sqrtPool);
        if (eval.aeroPerSec > 0 && !conv24hOk) return eval;
        eval.aeroValueInToken1PerSec = aero24hScaled / RATE_SCALE;

        // 4. v3 Dual-Window Hysteresis (prevents lagging 24h post-crash fee flips into 6h FEE_EARNING lock)
        //    - AERO -> FEE requires BOTH 24h AND live 1h fees to beat AERO by >= 1.15x
        //    - FEE  -> AERO recovers as soon as EITHER 24h OR live 1h AERO beats fees by >= 1.15x
        (bool ok1h, uint256 fee1hScaled, uint256 aero1hScaled) = _evaluateShortWindowRates(
            r, sqrtPool, effVaultLiq, stakedIfAero, activeTotalIfFees, retentionPips
        );

        if (r.currentState == ActiveYieldState.AERO_EARNING) {
            bool feesLead24h = fee24hScaled * HYSTERESIS_DEN > aero24hScaled * HYSTERESIS_NUM;
            bool feesLead1h = ok1h && (fee1hScaled * HYSTERESIS_DEN > aero1hScaled * HYSTERESIS_NUM);
            if (feesLead24h && feesLead1h) {
                eval.recommendedState = ActiveYieldState.FEE_EARNING;
                eval.exceedsHysteresis = true;
            }
        } else {
            bool aeroLead24h = aero24hScaled * HYSTERESIS_DEN > fee24hScaled * HYSTERESIS_NUM;
            bool aeroLead1h = ok1h && (aero1hScaled * HYSTERESIS_DEN > fee1hScaled * HYSTERESIS_NUM);
            if (aeroLead24h || aeroLead1h) {
                eval.recommendedState = ActiveYieldState.AERO_EARNING;
                eval.exceedsHysteresis = true;
            }
        }
    }

    function _evaluateShortWindowRates(
        YieldEvalReq memory r,
        uint160 sqrtPool,
        uint128 effVaultLiq,
        uint256 stakedIfAero,
        uint256 activeTotalIfFees,
        uint256 retentionPips
    ) private view returns (bool ok, uint256 fee1hScaled, uint256 aero1hScaled) {
        (bool gOk, uint256 gRate) = _readGaugeTapeWindow(r.gaugeFactory, r.gauge, TAPE_WINDOW_1H);
        (bool pOk, uint256 dt, uint256 f0, uint256 f1,,) = _readPoolTapeWindow(r.clFactory, r.pool, TAPE_WINDOW_1H);
        if (!gOk || !pOk || dt == 0 || activeTotalIfFees == 0) return (false, 0, 0);

        uint256 poolFeesIn1 = StrategyMathLib.quote0To1(f0, sqrtPool) + f1;
        uint256 netPoolFeeScaled = Math.mulDiv(poolFeesIn1, retentionPips * RATE_SCALE, dt * MAX_PIPS);
        fee1hScaled = Math.mulDiv(netPoolFeeScaled, effVaultLiq, activeTotalIfFees);

        uint256 vaultAeroPerSec = stakedIfAero > 0 ? Math.mulDiv(gRate, effVaultLiq, stakedIfAero) : 0;
        bool conv1hOk;
        (conv1hOk, aero1hScaled) = _convertAeroToToken1(r, vaultAeroPerSec * RATE_SCALE, sqrtPool);
        if (vaultAeroPerSec > 0 && !conv1hOk) return (false, 0, 0);
        return (true, fee1hScaled, aero1hScaled);
    }

    function _convertAeroToToken1(YieldEvalReq memory r, uint256 aeroAmount, uint160 sqrtPool)
        private
        view
        returns (bool ok, uint256 amountInToken1)
    {
        if (aeroAmount == 0) return (true, 0);
        address t0 = ICLPool(r.pool).token0();
        address t1 = ICLPool(r.pool).token1();
        if (t1 == r.aero) return (true, aeroAmount);
        if (t0 == r.aero) return (true, StrategyMathLib.quote0To1(aeroAmount, sqrtPool));

        if (r.tier == OracleTier.TIER_1_DUAL_ORACLE || r.feed1.feed != address(0) || r.feed0.feed != address(0)) {
            if (OracleGuardLib.tryVerifySequencerUp(r.sequencerFeed)) {
                // P9-F01 & P18-M01 Fix: pass explicit coreVault (never address(this) inside STATICCALL!) for AERO/WETH dual-TWAP fallback
                uint256 pAero = OracleGuardLib.tryReadAeroPriceFromVault(r.coreVault, r.aeroFeed);
                if (pAero > 0) {
                    uint256 usdX18 = Math.mulDiv(aeroAmount, pAero, 1e18);
                    (bool ok1, uint256 p1) = OracleGuardLib.tryReadChainlinkPriceX18(r.feed1);
                    if (ok1) {
                        return (true, Math.mulDiv(usdX18, 10 ** uint256(r.feed1.tokenDecimals), p1));
                    }
                    (bool ok0, uint256 p0) = OracleGuardLib.tryReadChainlinkPriceX18(r.feed0);
                    if (ok0) {
                        uint256 amtIn0 = Math.mulDiv(usdX18, 10 ** uint256(r.feed0.tokenDecimals), p0);
                        return (true, StrategyMathLib.quote0To1(amtIn0, sqrtPool));
                    }
                }
            }
        }

        // TWAP fallback via AERO/WETH pool -> WETH -> token1
        if (r.aeroWethPool != address(0) && (t0 == r.weth || t1 == r.weth)) {
            (bool okAW, int24 awTick) = OracleGuardLib.tryConsultTwapTick(r.aeroWethPool, 1800);
            if (okAW) {
                uint160 sqrtAW = StrategyMathLib.getSqrtRatioAtTick(awTick);
                address aw0 = ICLPool(r.aeroWethPool).token0();
                uint256 wethAmt = (aw0 == r.aero)
                    ? StrategyMathLib.quote0To1(aeroAmount, sqrtAW)
                    : StrategyMathLib.quote1To0(aeroAmount, sqrtAW);
                return (true, (t1 == r.weth) ? wethAmt : StrategyMathLib.quote0To1(wethAmt, sqrtPool));
            }
        }

        // Exotic hop pool fallback (aeroHopPool bridges AERO or WETH to t0/t1)
        if (r.aeroHopPool != address(0)) {
            (bool okHop, int24 hopTick) = OracleGuardLib.tryConsultTwapTick(r.aeroHopPool, 1800);
            if (okHop) {
                uint160 sqrtHop = StrategyMathLib.getSqrtRatioAtTick(hopTick);
                address h0 = ICLPool(r.aeroHopPool).token0();
                address h1 = ICLPool(r.aeroHopPool).token1();
                if (h0 == r.aero || h1 == r.aero) {
                    uint256 legAmt = (h0 == r.aero)
                        ? StrategyMathLib.quote0To1(aeroAmount, sqrtHop)
                        : StrategyMathLib.quote1To0(aeroAmount, sqrtHop);
                    address legTok = (h0 == r.aero) ? h1 : h0;
                    if (legTok == t1) return (true, legAmt);
                    if (legTok == t0) return (true, StrategyMathLib.quote0To1(legAmt, sqrtPool));
                } else if (r.aeroWethPool != address(0) && (h0 == r.weth || h1 == r.weth)) {
                    (bool okAW, int24 awTick) = OracleGuardLib.tryConsultTwapTick(r.aeroWethPool, 1800);
                    if (okAW) {
                        uint160 sqrtAW = StrategyMathLib.getSqrtRatioAtTick(awTick);
                        address aw0 = ICLPool(r.aeroWethPool).token0();
                        uint256 wethAmt = (aw0 == r.aero)
                            ? StrategyMathLib.quote0To1(aeroAmount, sqrtAW)
                            : StrategyMathLib.quote1To0(aeroAmount, sqrtAW);
                        uint256 legAmt = (h0 == r.weth)
                            ? StrategyMathLib.quote0To1(wethAmt, sqrtHop)
                            : StrategyMathLib.quote1To0(wethAmt, sqrtHop);
                        address legTok = (h0 == r.weth) ? h1 : h0;
                        if (legTok == t1) return (true, legAmt);
                        if (legTok == t0) return (true, StrategyMathLib.quote0To1(legAmt, sqrtPool));
                    }
                }
            }
        }
        return (false, 0);
    }

    function _tryReadTwapPoolLiquidities(address clFactory, address pool, uint48 windowSec)
        internal
        view
        returns (uint128 twapPoolLiq, uint128 twapStakedLiq)
    {
        address poolTape = ICLFactory(clFactory).clPoolTape();
        if (poolTape == address(0)) return (0, 0);

        uint48 q = windowSec / 4;
        uint48[] memory secs = new uint48[](5);
        secs[0] = windowSec;
        secs[1] = q * 3;
        secs[2] = q * 2;
        secs[3] = q;
        secs[4] = 0;
        ICLPoolTape.ObservationSlots memory slots =
            ICLPoolTape.ObservationSlots({slot2: true, slot3: false, slot4: false, slot5: false, slot6: false});

        try ICLPoolTape(poolTape).observe(pool, secs, slots) returns (ICLPoolTape.Observation[] memory obs) {
            if (obs.length < 5 || obs[4].blockTimestamp <= obs[0].blockTimestamp) return (0, 0);
            uint256 dt = uint256(obs[4].blockTimestamp - obs[0].blockTimestamp);
            if (dt < (uint256(windowSec) * 3) / 4) return (0, 0);
            (bool rOk, uint128 rPool, uint128 rStaked,,) = _computeRobustLiqFromObs(obs, q);
            if (rOk) return (rPool, rStaked);
            return _harmonicLiqDelta(obs[0], obs[4], dt);
        } catch {
            return (0, 0);
        }
    }

    function _harmonicLiqDelta(
        ICLPoolTape.Observation memory o0,
        ICLPoolTape.Observation memory o1,
        uint256 dt
    ) internal pure returns (uint128 poolLiq, uint128 stakedLiq) {
        uint160 dSecPoolX128;
        uint160 dSecStakedX128;
        unchecked {
            dSecPoolX128 = o1.secondsPerLiquidityCumulativeX128 - o0.secondsPerLiquidityCumulativeX128;
            dSecStakedX128 = o1.secondsPerStakedLiquidityCumulativeX128 - o0.secondsPerStakedLiquidityCumulativeX128;
        }
        uint256 pLiq = dSecPoolX128 > 0 ? Math.mulDiv(dt, uint256(1) << 128, uint256(dSecPoolX128)) : 0;
        uint256 sLiq = dSecStakedX128 > 0 ? Math.mulDiv(dt, uint256(1) << 128, uint256(dSecStakedX128)) : 0;
        poolLiq = pLiq > type(uint128).max ? type(uint128).max : uint128(pLiq);
        stakedLiq = sLiq > type(uint128).max ? type(uint128).max : uint128(sLiq);
    }

    /// @notice P11-H02 & P16-H01 Fix: outlier-resistant 4-subwindow upper-median AND 4-subwindow max harmonic liquidity
    ///         computed in-memory from a single 5-point `CLPoolTape.observe` call (0 extra tape calls!).
    function _computeRobustLiqFromObs(ICLPoolTape.Observation[] memory obs, uint48 q)
        internal
        pure
        returns (bool ok, uint128 robustPoolLiq, uint128 robustStakedLiq, uint128 maxPoolLiq, uint128 maxStakedLiq)
    {
        if (q == 0 || obs.length < 5) return (false, 0, 0, 0, 0);
        uint128[4] memory pArr;
        uint128[4] memory sArr;
        uint8 n;
        for (uint8 i = 0; i < 4; ++i) {
            if (obs[i + 1].blockTimestamp <= obs[i].blockTimestamp) continue;
            uint256 dt = uint256(obs[i + 1].blockTimestamp - obs[i].blockTimestamp);
            if (dt < (uint256(q) * 2) / 3) continue;
            (pArr[n], sArr[n]) = _harmonicLiqDelta(obs[i], obs[i + 1], dt);
            ++n;
        }
        if (n < 3) return (false, 0, 0, 0, 0);
        (robustPoolLiq, maxPoolLiq) = _selectUpperMedianAndMax(pArr, n);
        (robustStakedLiq, maxStakedLiq) = _selectUpperMedianAndMax(sArr, n);
        return (robustPoolLiq > 0, robustPoolLiq, robustStakedLiq, maxPoolLiq, maxStakedLiq);
    }

    function _selectUpperMedianAndMax(uint128[4] memory a, uint8 n)
        internal
        pure
        returns (uint128 upperMed, uint128 maxVal)
    {
        for (uint8 i = 1; i < n; ++i) {
            uint128 key = a[i];
            uint8 j = i;
            while (j > 0 && a[j - 1] > key) {
                a[j] = a[j - 1];
                --j;
            }
            a[j] = key;
        }
        return (n == 4 ? a[2] : a[1], a[n - 1]);
    }

    /// @notice Reads non-MEV pool fees (`slot4 - slot6`) and outlier-resistant 4-subwindow TWAP liquidity (`slot2`)
    ///         over `windowSec` in a SINGLE `CLPoolTape.observe` call, enforcing `dt >= 3/4 * windowSec`.
    function observeNetPoolFeesAndLiq(address clFactory, address pool, uint48 windowSec)
        public
        view
        returns (bool ok, uint256 dt, uint256 netF0, uint256 netF1, uint128 twapPoolLiq, uint128 twapStakedLiq)
    {
        (ok, dt, netF0, netF1, twapPoolLiq, twapStakedLiq,,) = _observeNetPoolFeesAndLiqFull(clFactory, pool, windowSec);
    }

    function _observeNetPoolFeesAndLiqFull(address clFactory, address pool, uint48 windowSec)
        internal
        view
        returns (
            bool ok,
            uint256 dt,
            uint256 netF0,
            uint256 netF1,
            uint128 twapPoolLiq,
            uint128 twapStakedLiq,
            uint128 maxPoolLiq,
            uint128 maxStakedLiq
        )
    {
        address poolTape = ICLFactory(clFactory).clPoolTape();
        if (poolTape == address(0)) return (false, 0, 0, 0, 0, 0, 0, 0);

        uint48 q = windowSec / 4;
        uint48[] memory secs = new uint48[](5);
        secs[0] = windowSec;
        secs[1] = q * 3;
        secs[2] = q * 2;
        secs[3] = q;
        secs[4] = 0;
        ICLPoolTape.ObservationSlots memory slots =
            ICLPoolTape.ObservationSlots({slot2: true, slot3: false, slot4: true, slot5: false, slot6: true});

        try ICLPoolTape(poolTape).observe(pool, secs, slots) returns (ICLPoolTape.Observation[] memory obs) {
            if (obs.length < 5 || obs[4].blockTimestamp <= obs[0].blockTimestamp) {
                return (false, 0, 0, 0, 0, 0, 0, 0);
            }
            dt = uint256(obs[4].blockTimestamp - obs[0].blockTimestamp);
            if (dt < (uint256(windowSec) * 3) / 4) return (false, 0, 0, 0, 0, 0, 0, 0);

            uint120 f0;
            uint120 f1;
            uint120 mev0;
            uint120 mev1;
            unchecked {
                f0 = obs[4].cumulativeFee0 - obs[0].cumulativeFee0;
                f1 = obs[4].cumulativeFee1 - obs[0].cumulativeFee1;
                mev0 = obs[4].cumulativeMevFee0 - obs[0].cumulativeMevFee0;
                mev1 = obs[4].cumulativeMevFee1 - obs[0].cumulativeMevFee1;
            }
            netF0 = f0 > mev0 ? uint256(f0 - mev0) : 0;
            netF1 = f1 > mev1 ? uint256(f1 - mev1) : 0;
            (bool rOk, uint128 rPool, uint128 rStaked, uint128 mPool, uint128 mStaked) =
                _computeRobustLiqFromObs(obs, q);
            if (rOk) {
                twapPoolLiq = rPool;
                twapStakedLiq = rStaked;
                maxPoolLiq = mPool;
                maxStakedLiq = mStaked;
            } else {
                (twapPoolLiq, twapStakedLiq) = _harmonicLiqDelta(obs[0], obs[4], dt);
                maxPoolLiq = twapPoolLiq;
                maxStakedLiq = twapStakedLiq;
            }
            return (true, dt, netF0, netF1, twapPoolLiq, twapStakedLiq, maxPoolLiq, maxStakedLiq);
        } catch {
            return (false, 0, 0, 0, 0, 0, 0, 0);
        }
    }

    /// @notice v3 Pillar 2: Velocity-gated crash-delay check via stateless `CLPoolTape` (reduces CoreVaultLogicLib size).
    function isCrashDelayBlocking(
        address clFactory,
        address pool,
        int24 baseLower,
        int24 baseUpper,
        int8 outOfRangeSide,
        uint40 outOfRangeSince,
        uint40 lastRebalanceAt,
        uint32 crashDelay,
        int24 crashVelocityTicks,
        int24 twapTick,
        int8 oorSide
    ) public view returns (bool) {
        address poolTape = ICLFactory(clFactory).clPoolTape();
        if (poolTape == address(0)) return false;

        uint48[] memory velSecs = new uint48[](2);
        velSecs[0] = 14_400; // 4h velocity window
        velSecs[1] = 0;
        ICLPoolTape.ObservationSlots memory noExtra =
            ICLPoolTape.ObservationSlots({slot2: false, slot3: false, slot4: false, slot5: false, slot6: false});

        try ICLPoolTape(poolTape).observe(pool, velSecs, noExtra) returns (ICLPoolTape.Observation[] memory obs) {
            if (obs.length < 2 || obs[1].blockTimestamp < obs[0].blockTimestamp + 10_800) {
                return false; // Tape too young (< 3h) -> fail-open so rebalancing never bricks
            }
            int24 vel4h = OracleGuardLib.absTickDiff(twapTick, obs[0].closeTick);
            if (vel4h < crashVelocityTicks) {
                return false; // Velocity calmed below threshold -> rebalance normally
            }
        } catch {
            return false;
        }

        // P10-M01 Fix: current range was strictly in-range at `lastRebalanceAt`; never let pre-rebalance
        // CLPoolTape observations from before `lastRebalanceAt` bypass the 4h/6h crashDelay on post-rebalance whipsaws!
        if (block.timestamp < uint256(lastRebalanceAt) + crashDelay) {
            return true;
        }

        uint48[] memory holdSecs = new uint48[](2);
        holdSecs[0] = uint48(crashDelay);
        holdSecs[1] = uint48(crashDelay / 2);

        try ICLPoolTape(poolTape).observe(pool, holdSecs, noExtra) returns (ICLPoolTape.Observation[] memory obs2) {
            uint256 minReqAge = crashDelay > 600 ? uint256(crashDelay) - 600 : 0;
            if (
                obs2.length >= 2 && block.timestamp >= uint256(obs2[0].blockTimestamp) + minReqAge
                    && obs2[0].blockTimestamp >= lastRebalanceAt
                    && obs2[1].blockTimestamp > obs2[0].blockTimestamp
            ) {
                bool t0Out = oorSide == -1 ? (obs2[0].closeTick < baseLower) : (obs2[0].closeTick >= baseUpper);
                bool t1Out = oorSide == -1 ? (obs2[1].closeTick < baseLower) : (obs2[1].closeTick >= baseUpper);
                return !(t0Out && t1Out);
            }
        } catch {}

        bool stateHeld =
            outOfRangeSide == oorSide && outOfRangeSince > 0 && block.timestamp >= uint256(outOfRangeSince) + crashDelay;
        return !stateHeld;
    }

    struct ShortAprParams {
        address clFactory;
        address gaugeFactory;
        address pool;
        address gauge;
        uint256 p0;
        uint256 p1;
        uint256 pAero;
        uint8 d0;
        uint8 d1;
        uint128 simLiq;
        uint256 simUsd;
        bool isCurrent;
        uint128 excludePoolLiq;
        uint128 excludeStakedLiq;
        uint128 excludePoolLiq24h;
        uint128 excludeStakedLiq24h;
    }

    /// @notice Computes 1h/24h min non-MEV fee APR and 15m/1h gauge AERO APR (bps) with 2b same-pool exclusion.
    function computeShortWindowFeeAndAeroAprBps(ShortAprParams memory p)
        public
        view
        returns (bool liqOk, uint256 feeAprBps, uint256 aeroAprBps)
    {
        (
            bool ok1h,
            uint256 dt1h,
            uint256 df0_1h,
            uint256 df1_1h,
            uint128 pLiq1h,
            uint128 sLiq1h,
            uint128 maxP1h,
            uint128 maxS1h
        ) = _observeNetPoolFeesAndLiqFull(p.clFactory, p.pool, 3_600);
        if (!ok1h || dt1h == 0 || pLiq1h == 0) return (false, 0, 0);
        liqOk = true;

        (
            bool ok24h,
            uint256 dt24h,
            uint256 df0_24h,
            uint256 df1_24h,
            uint128 pLiq24h,
            uint128 sLiq24h,
            uint128 maxP24h,
            uint128 maxS24h
        ) = _observeNetPoolFeesAndLiqFull(p.clFactory, p.pool, 86_400);
        if (ok24h && dt24h > 0 && pLiq24h > 0) {
            uint24 unstakedFeePips = ICLPool(p.pool).unstakedFee();
            uint256 retention = unstakedFeePips < MAX_PIPS ? MAX_PIPS - unstakedFeePips : 0;
            uint256 apr1h = _windowFeeAprBps(dt1h, df0_1h, df1_1h, p, retention, pLiq1h, maxP1h, maxP24h);
            uint256 apr24h = _windowFeeAprBps(dt24h, df0_24h, df1_24h, p, retention, pLiq24h, maxP1h, maxP24h);
            feeAprBps = apr1h < apr24h ? apr1h : apr24h;
        }

        aeroAprBps = _shortWindowAeroAprBps(p, sLiq1h, ok24h ? sLiq24h : 0, maxS1h, ok24h ? maxS24h : 0);
    }

    function _windowFeeAprBps(
        uint256 dt,
        uint256 df0,
        uint256 df1,
        ShortAprParams memory p,
        uint256 retention,
        uint128 effPoolLiq,
        uint128 maxP1h,
        uint128 maxP24h
    ) internal pure returns (uint256) {
        uint256 denom;
        if (p.isCurrent) {
            denom = effPoolLiq > p.simLiq ? uint256(effPoolLiq) : uint256(p.simLiq);
        } else if (p.excludePoolLiq > 0) {
            // P17-H01 & P18-H01 Fix: purely flash-loan-proof CLPoolTape exclusion (NO instantaneous spotPoolLiq!).
            // Separates 1h exclusion (maxP1h - excludePoolLiq) and 24h exclusion (maxP24h - excludePoolLiq24h).
            uint256 other1h = maxP1h > p.excludePoolLiq ? uint256(maxP1h - p.excludePoolLiq) : 0;
            uint256 other24h = maxP24h > p.excludePoolLiq24h ? uint256(maxP24h - p.excludePoolLiq24h) : 0;
            uint256 otherLiq = other1h > other24h ? other1h : other24h;
            denom = otherLiq + uint256(p.simLiq);
        } else {
            denom = uint256(effPoolLiq) + uint256(p.simLiq);
        }
        if (denom == 0) return 0;

        uint256 feeUsd =
            Math.mulDiv(df0, p.p0, 10 ** uint256(p.d0)) + Math.mulDiv(df1, p.p1, 10 ** uint256(p.d1));
        uint256 annualNetFeeUsd = Math.mulDiv(Math.mulDiv(feeUsd, 365 days, dt), retention, MAX_PIPS);
        uint256 vaultAnnualFeeUsd = Math.mulDiv(annualNetFeeUsd, p.simLiq, denom);
        return Math.mulDiv(vaultAnnualFeeUsd, 10_000, p.simUsd);
    }

    function _shortWindowAeroAprBps(
        ShortAprParams memory p,
        uint128 stakedLiq,
        uint128 sLiq24h,
        uint128 maxS1h,
        uint128 maxS24h
    ) internal view returns (uint256) {
        if (p.pAero == 0 || isGaugeZeroCapOrInactive(p.gauge, p.gaugeFactory)) return 0;

        address gaugeTape = ICLGaugeFactory(p.gaugeFactory).clGaugeTape();
        uint256 cap = ICLGaugeFactory(p.gaugeFactory).emissionCap(p.gauge);
        if (gaugeTape == address(0)) return 0;

        (bool ok, uint256 aeroPerSec) = _tryObserveShortGaugeRate(gaugeTape, p.gauge, 900);
        if (!ok) {
            (ok, aeroPerSec) = _tryObserveShortGaugeRate(gaugeTape, p.gauge, 3_600);
        }
        if (!ok || aeroPerSec == 0) return 0;
        if (aeroPerSec > cap) aeroPerSec = cap;

        // P11-H02, P17-H01 & P18-H01 Fix: purely flash-loan-proof CLPoolTape exclusion (NO instantaneous spotStakedLiq!).
        uint128 refTwap = sLiq24h > stakedLiq ? sLiq24h : stakedLiq;
        uint256 denom;
        if (p.isCurrent) {
            denom = refTwap > p.simLiq ? uint256(refTwap) : uint256(p.simLiq);
        } else if (p.excludeStakedLiq > 0) {
            uint256 other1h = maxS1h > p.excludeStakedLiq ? uint256(maxS1h - p.excludeStakedLiq) : 0;
            uint256 other24h = maxS24h > p.excludeStakedLiq24h ? uint256(maxS24h - p.excludeStakedLiq24h) : 0;
            uint256 otherStaked = other1h > other24h ? other1h : other24h;
            denom = otherStaked + uint256(p.simLiq);
        } else {
            denom = uint256(refTwap) + uint256(p.simLiq);
        }
        if (denom == 0) return 0;

        uint256 annualGaugeUsd = Math.mulDiv(aeroPerSec * 365 days, p.pAero, 1e18);
        uint256 vaultAnnualAeroUsd = Math.mulDiv(annualGaugeUsd, p.simLiq, denom);
        return Math.mulDiv(vaultAnnualAeroUsd, 10_000, p.simUsd);
    }

    /// @notice P14-H01 & P17-H01 Fix: proves `pool` stayed strictly in the interior 80% of `[baseLower, baseUpper)`
    ///         across BOTH `CLPoolTape` `[2700, 1800, 900, 0]` AND continuous `ICLPool.observe` subwindow TWAPs,
    ///         eliminating predominantly-OOR boundary-oscillation spoofing!
    function wasRangeActiveLast45m(address clFactory, address pool, int24 baseLower, int24 baseUpper)
        public
        view
        returns (bool)
    {
        if (!_checkTapeTicksInterior(clFactory, pool, baseLower, baseUpper, 2_700, 2_400)) return false;
        int24 margin = baseUpper > baseLower ? (baseUpper - baseLower) / 10 : int24(0);
        int24 loIn = baseLower + margin;
        int24 hiIn = baseUpper - margin;

        // Primary: 4 x 15m continuous subwindow TWAPs over the last 1h; fallback: 3 x 10m over 30m if buffer < 1h
        if (_checkPoolSubwindowTwaps(pool, loIn, hiIn, 900, 4)) return true;
        return _checkPoolSubwindowTwaps(pool, loIn, hiIn, 600, 3);
    }

    /// @notice P17-H01 Fix: proves `pool` stayed in interior 80% of `[baseLower, baseUpper)` across 4x6h (18h) CLPoolTape checkpoints.
    function wasRangeActiveLast18h(address clFactory, address pool, int24 baseLower, int24 baseUpper)
        public
        view
        returns (bool)
    {
        return _checkTapeTicksInterior(clFactory, pool, baseLower, baseUpper, 64_800, 57_600);
    }

    function _checkTapeTicksInterior(
        address clFactory,
        address pool,
        int24 baseLower,
        int24 baseUpper,
        uint48 spanSec,
        uint256 minActualSpan
    ) internal view returns (bool) {
        address poolTape = ICLFactory(clFactory).clPoolTape();
        if (poolTape == address(0) || baseUpper <= baseLower) return false;
        int24 margin = (baseUpper - baseLower) / 10;
        int24 loIn = baseLower + margin;
        int24 hiIn = baseUpper - margin;

        uint48 step = spanSec / 3;
        uint48[] memory secs = new uint48[](4);
        secs[0] = spanSec;
        secs[1] = step * 2;
        secs[2] = step;
        secs[3] = 0;
        ICLPoolTape.ObservationSlots memory noExtra =
            ICLPoolTape.ObservationSlots({slot2: false, slot3: false, slot4: false, slot5: false, slot6: false});

        try ICLPoolTape(poolTape).observe(pool, secs, noExtra) returns (ICLPoolTape.Observation[] memory obs) {
            if (obs.length < 4 || obs[3].blockTimestamp <= obs[0].blockTimestamp) return false;
            if (uint256(obs[3].blockTimestamp - obs[0].blockTimestamp) < minActualSpan) return false;
            for (uint8 i = 0; i < 4; ++i) {
                if (obs[i].closeTick < loIn || obs[i].closeTick >= hiIn) return false;
            }
            return true;
        } catch {
            return false;
        }
    }

    function _checkPoolSubwindowTwaps(address pool, int24 loIn, int24 hiIn, uint32 stepSec, uint8 buckets)
        internal
        view
        returns (bool)
    {
        uint32[] memory secs = new uint32[](buckets + 1);
        for (uint8 i = 0; i <= buckets; ++i) {
            secs[i] = uint32(buckets - i) * stepSec;
        }
        try ICLPool(pool).observe(secs) returns (int56[] memory tickCum, uint160[] memory) {
            if (tickCum.length <= buckets) return false;
            int56 step = int56(uint56(stepSec));
            for (uint8 i = 0; i < buckets; ++i) {
                int56 diff = tickCum[i + 1] - tickCum[i];
                int24 twap = int24(diff / step);
                if (diff < 0 && (diff % step != 0)) --twap;
                if (twap < loIn || twap >= hiIn) return false;
            }
            return true;
        } catch {
            return false;
        }
    }

    function _tryObserveShortGaugeRate(address gaugeTape, address gauge, uint48 windowSec)
        internal
        view
        returns (bool ok, uint256 ratePerSec)
    {
        uint48[] memory secs = new uint48[](2);
        secs[0] = windowSec;
        secs[1] = 0;

        try ICLGaugeTape(gaugeTape).observe(gauge, secs) returns (ICLGaugeTape.Observation[] memory obs) {
            if (obs.length < 2 || obs[1].blockTimestamp <= obs[0].blockTimestamp) return (false, 0);
            uint256 dt = uint256(obs[1].blockTimestamp - obs[0].blockTimestamp);
            if (dt < (uint256(windowSec) * 2) / 3) return (false, 0);
            uint112 dCred;
            unchecked {
                dCred = obs[1].cumulativeCredited - obs[0].cumulativeCredited;
            }
            return (true, uint256(dCred) / dt);
        } catch {
            return (false, 0);
        }
    }

    /// @notice P22-A3 Fix: returns true while a verified AUTO `AERO_EARNING -> FEE_EARNING` switch stage is active,
    ///         so withdraw/deposit/consolidate/rebalance/syncYieldMode never reset `depositBlock` past confirmation!
    function isFeeSwitchStaged(PositionState storage pos, address gauge, address gaugeFactory)
        public
        view
        returns (bool)
    {
        if (
            pos.yieldState != ActiveYieldState.AERO_EARNING || pos.stagedMode != ActiveYieldState.FEE_EARNING
                || pos.stagedModeAt == 0
        ) {
            return false;
        }
        uint256 minBlocks = gauge != address(0) ? ICLGaugeFactory(gaugeFactory).minStakeBlocks(gauge) : 0;
        uint256 blockWindowSec = minBlocks * 2 + 600;
        uint256 maxWindow = 1_800 > blockWindowSec ? 1_800 : blockWindowSec;
        return block.timestamp <= uint256(pos.stagedModeAt) + maxWindow;
    }
}
