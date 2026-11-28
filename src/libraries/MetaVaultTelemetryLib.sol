// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICLPool} from "../interfaces/IAeroCL.sol";
import {ICLGauge, ICLGaugeFactory, ICLGaugeTape} from "../interfaces/IAeroGaugeAndTape.sol";
import {
    ActiveYieldState,
    AeroStreamState,
    FeedConfig,
    ICoreVault,
    PositionState,
    StrategyParams
} from "../interfaces/IAeroALM.sol";
import {OracleGuardLib} from "./OracleGuardLib.sol";
import {StrategyMathLib} from "./StrategyMathLib.sol";
import {TapeAnalyticsLib} from "./TapeAnalyticsLib.sol";
import {VolOracleLib} from "./VolOracleLib.sol";

/// @title MetaVaultTelemetryLib
/// @notice External view library for Freevert `UsdcMetaVault` (5-slot dynamic + BTC Wide Bunker) and `EthBtcMetaVault`
///         (4-slot dynamic Tight <-> Wide): 15m live `CLGaugeTape` + `CLPoolTape` APR scoring with same-pool
///         self-dilution correction, exact Milionis v3 LVR deduction via `VolOracleLib`, asymmetric rotation hurdles,
///         and USD NAV math.
library MetaVaultTelemetryLib {
    // Shared cooldowns & hurdles (recalibrated for exact v3 LVR = sigma^2 * (1/(4w) + 1/16))
    uint32 internal constant TWIN_HOP_COOLDOWN = 900; // 15m for $0-swap same-asset same-width twin hops
    uint32 internal constant WIDTH_HOP_COOLDOWN = 86_400; // 24h anti-churn cooldown for Tight <-> Wide hops
    uint32 internal constant CROSS_HOP_COOLDOWN = 86_400; // 24h anti-churn cooldown for ETH <-> BTC hops
    uint32 internal constant DEAD_GAUGE_COOLDOWN = 1_800; // 30m emergency fast-track if active gross < 30%

    int256 internal constant TWIN_HURDLE_NET_BPS = 1_500; // +15.0% Net-of-LVR advantage for twin-pool hop
    int256 internal constant USDC_WIDTH_HURDLE_NET_BPS = 4_000; // +40.0% Net-of-LVR advantage for BTC Tight <-> Wide
    int256 internal constant ETHBTC_WIDTH_HURDLE_NET_BPS = 2_500; // +25.0% Net-of-LVR advantage for ETH/BTC Tight <-> Wide
    int256 internal constant CROSS_HURDLE_NET_BPS = 8_000; // +80.0% Net-of-LVR advantage for ETH <-> BTC cross hop
    int256 internal constant CROSS_MIN_TARGET_NET_BPS = 0; // 2a Recalibrated: >= 0% net for tight targets (Wide has no floor!)
    uint256 internal constant DEAD_GAUGE_GROSS_BPS = 3_000; // < 30% active gross APR on Tight slots enables fast-track
    uint256 internal constant DEAD_GAUGE_WIDE_GROSS_BPS = 200; // P7-H02 Fix: < 2.0% gross APR for +/-25%..+/-40% Wide Bunkers
    int256 internal constant DEAD_GAUGE_TARGET_NET_BPS = 1_000; // 2a Recalibrated: >= +10% target net for tight fast-track
    int256 internal constant DEAD_GAUGE_TWIN_HURDLE_BPS = 500; // +5.0% for dead/weak ETH/BTC same-width twin fast-track

    struct TelemetryCtx {
        address clFactory;
        address gaugeFactory;
        address sequencerFeed;
        address bridgeWethUsdc;
        address bridgeUsdcCbBtc;
        address aeroWethPool;
        address weth;
        address cbbtc;
        address usdc;
        address aero;
        FeedConfig feedEth;
        FeedConfig feedBtc;
        FeedConfig feedUsdc;
        FeedConfig feedAero;
    }

    error SpotManipulationDetected(address pool, int24 spotTick, int24 twapTick);
    error RotationNotEligible(string reason);

    /// @notice Shared P9-M01 live unstreamed-AERO abandonment guard for both `MetaVaultExecLib` & `EthBtcMetaExecLib`.
    function checkUnstreamedAeroGuard(address oldCore, uint256 oldCoreBal, uint256 oldPrincipalUsdX18, uint256 pAero)
        public
        view
    {
        AeroStreamState memory oldStream = ICoreVault(oldCore).getAeroStreamState();
        uint256 oldActSup = ICoreVault(oldCore).activeSupply();
        uint256 remUnstreamed = oldStream.unstreamedAero;
        if (remUnstreamed > 0 && oldActSup > 0 && oldCoreBal > 0) {
            uint256 end = block.timestamp < oldStream.streamPeriodFinish
                ? block.timestamp
                : uint256(oldStream.streamPeriodFinish);
            if (end > oldStream.lastStreamUpdate) {
                if (end >= oldStream.streamPeriodFinish) {
                    remUnstreamed = 0;
                } else {
                    uint256 dripped = Math.mulDiv(oldStream.rewardRateX36, end - oldStream.lastStreamUpdate, 1e36);
                    remUnstreamed = dripped >= remUnstreamed ? 0 : remUnstreamed - dripped;
                }
            }
        }
        if (remUnstreamed > 0 && oldActSup > 0 && oldCoreBal > 0) {
            uint256 metaUnstreamed = Math.mulDiv(remUnstreamed, oldCoreBal, oldActSup);
            if (pAero == 0) {
                if (metaUnstreamed >= 1e18) revert RotationNotEligible("Unstreamed AERO unpriceable");
            } else {
                uint256 unstreamedUsdX18 = Math.mulDiv(metaUnstreamed, pAero, 1e18);
                uint256 minMatUsd = Math.mulDiv(oldPrincipalUsdX18, 10, 10_000);
                if (minMatUsd < 1e18) minMatUsd = 1e18;
                if (unstreamedUsdX18 >= minMatUsd) {
                    revert RotationNotEligible("Unstreamed AERO pending");
                }
            }
        }
        // P22-A2 Fix: also block abandoning material 6h-vesting early-exit lockedCompLiq (>= max($1, 10 bps TVL))!
        if (oldStream.lockedCompLiq > 0 && block.timestamp < oldStream.compLockFinish && oldCoreBal > 0) {
            uint256 dur = uint256(oldStream.compLockFinish) - uint256(oldStream.compLockUpdate);
            uint256 remComp = dur > 0
                ? Math.mulDiv(
                    oldStream.lockedCompLiq, uint256(oldStream.compLockFinish) - block.timestamp, dur, Math.Rounding.Ceil
                )
                : 0;
            (uint128 liqBase,,,,,) = ICoreVault(oldCore).totalBuckets();
            if (remComp > 0 && liqBase > 0) {
                uint256 compUsdX18 = Math.mulDiv(oldPrincipalUsdX18, remComp, liqBase);
                uint256 minMatUsd = Math.mulDiv(oldPrincipalUsdX18, 10, 10_000);
                if (minMatUsd < 1e18) minMatUsd = 1e18;
                if (compUsdX18 >= minMatUsd) {
                    revert RotationNotEligible("Locked compLiq pending");
                }
            }
        }
    }

    /// @notice P22-A1 & P24-B2 Fix: ensures a non-reseeding target CoreVault has <= 5% unearning idle & limit non-base
    ///         buckets (auto-healing via permissionless in-range rebalance when unlocked, or reverting cleanly if locked).
    function ensureTargetCleanForEntry(address newCore) public {
        (bool excessIdle, bool excessLim) = _checkVaultExcessNonBase(newCore);
        if (excessIdle || excessLim) {
            try ICoreVault(newCore).rebalance(address(0), "") {} catch {}
            (excessIdle, excessLim) = _checkVaultExcessNonBase(newCore);
            if (excessIdle || excessLim) {
                revert RotationNotEligible("Target vault excess non-base");
            }
        }
    }

    function _checkVaultExcessNonBase(address coreVault) internal view returns (bool excessIdle, bool excessLim) {
        ICoreVault cv = ICoreVault(coreVault);
        (uint128 lb, uint128 ll,,, uint128 id0, uint128 id1) = cv.totalBuckets();
        if (id0 == 0 && id1 == 0 && ll == 0) return (false, false);
        PositionState memory pos = cv.getPositionState();
        (uint160 sqrtP,,,,,) = ICLPool(cv.POOL()).slot0();
        (uint256 baseV1, uint256 limV1, uint256 idleV1) = StrategyMathLib.computeBucketValues1(
            sqrtP, pos.baseLower, pos.baseUpper, lb, pos.limitLower, pos.limitUpper, ll, id0, id1
        );
        excessIdle = idleV1 * 20 > baseV1;
        excessLim = limV1 * 20 > baseV1;
    }

    function verifySequencerAndTwap(address sequencerFeed, address pool, uint16 maxTwapDiff) public view {
        if (sequencerFeed != address(0)) {
            OracleGuardLib.verifySequencerUp(sequencerFeed);
        }
        if (pool != address(0)) {
            // P10-M03 Fix: fail CLOSED if 5m TWAP cannot be observed (blocks ring-buffer wraparound sandwich bypass!)
            OracleGuardLib.requireSpotWithinTwap5m(pool, maxTwapDiff);
        }
    }

    /// @notice Forwarding helper preserving ABI compatibility with callers/tests of `MetaVaultTelemetryLib.computeLvrBps`.
    function computeLvrBps(uint64 ewmaAnnVarBps, int24 halfWidthTicks) public pure returns (uint256) {
        return VolOracleLib.computeLvrBps(ewmaAnnVarBps, halfWidthTicks);
    }

    /*//////////////////////////////////////////////////////////////
            5-SLOT USDC METAVAULT NET-OF-LVR ROTATION SCORING
            0: ETH CL100 Tight | 1: ETH CL50 Tight
            2: BTC CL100 Tight | 3: BTC CL50 Tight | 4: BTC CL50 Wide (+/-40%)
    //////////////////////////////////////////////////////////////*/

    function evaluateRotationCandidates(
        TelemetryCtx memory ctx,
        address[5] memory vaults,
        uint8 curIdx,
        uint256 accountedCoreShares,
        uint256 settledCoreShares,
        uint256 settled18hCoreShares,
        uint256 tvlUsdX18,
        uint40 lastRotationAt,
        uint40 lastRegimeRotationAt,
        VolOracleLib.AssetVolState memory ethVol,
        VolOracleLib.AssetVolState memory btcVol
    )
        public
        view
        returns (
            bool shouldRotate,
            uint8 bestTargetIndex,
            uint256 currentGrossAprBps,
            int256 currentNetAprBps,
            int256 bestNetAprBps,
            string memory reason,
            uint256[5] memory candidateGrossAprs,
            uint256[5] memory candidateLvrBps,
            int256[5] memory candidateNetAprs,
            bool[5] memory candidateReady
        )
    {
        address curVault = vaults[curIdx];
        address curPool = ICoreVault(curVault).POOL();
        (uint128 ourPool1h, uint128 ourStaked1h, uint128 ourPool24h, uint128 ourStaked24h) =
            _activeVaultOurLiq(ctx.clFactory, curVault, settledCoreShares, settled18hCoreShares);

        for (uint8 i = 0; i < 5; ++i) {
            bool isCur = (i == curIdx && accountedCoreShares > 0);
            bool samePoolOther = (!isCur && accountedCoreShares > 0 && ICoreVault(vaults[i]).POOL() == curPool);
            (bool healthy, uint256 gross) = _previewCandidateLiveAprBpsChecked(
                ctx,
                vaults[i],
                tvlUsdX18,
                isCur,
                isCur ? accountedCoreShares : 0,
                samePoolOther ? ourPool1h : 0,
                samePoolOther ? ourStaked1h : 0,
                samePoolOther ? ourPool24h : 0,
                samePoolOther ? ourStaked24h : 0
            );
            candidateReady[i] = _isSizeReady(vaults[i], tvlUsdX18) && (isCur || healthy);
            uint64 varBps = _usdcPairGroup(i) == 1 ? ethVol.ewmaAnnVarBps : btcVol.ewmaAnnVarBps;
            int24 hw = ICoreVault(vaults[i]).strategyParams().halfWidthTicks;
            uint256 lvr = VolOracleLib.computeLvrBps(varBps, hw);
            candidateGrossAprs[i] = gross;
            candidateLvrBps[i] = lvr;
            candidateNetAprs[i] = int256(gross) - int256(lvr);
        }

        currentGrossAprBps = candidateGrossAprs[curIdx];
        currentNetAprBps = candidateNetAprs[curIdx];
        bestNetAprBps = currentNetAprBps;
        bestTargetIndex = curIdx;

        (bool canEval, string memory blockReason) = _checkBaseRotationPreconditions(ctx, curVault, accountedCoreShares, tvlUsdX18);
        if (!canEval) {
            return (
                false,
                curIdx,
                currentGrossAprBps,
                currentNetAprBps,
                currentNetAprBps,
                blockReason,
                candidateGrossAprs,
                candidateLvrBps,
                candidateNetAprs,
                candidateReady
            );
        }

        (bool activeGaugeDead, bool activeStakedDeadGauge) =
            _isActiveGaugeDead(curVault, ctx.gaugeFactory, accountedCoreShares);

        int256 bestAdvantage = 0;
        int256 bestBlockedDiff = 0;
        string memory bestBlockReason = "Active vault already leads Net-of-LVR";

        for (uint8 i = 0; i < 5; ++i) {
            if (i == curIdx || !candidateReady[i]) continue;
            int256 candNet = candidateNetAprs[i];
            if (candNet <= currentNetAprBps) continue;

            int256 diff = candNet - currentNetAprBps;
            (bool gateOk, int256 reqHurdle, string memory why) = _hurdleUsdc(
                curIdx,
                i,
                activeGaugeDead,
                activeStakedDeadGauge,
                currentGrossAprBps,
                candNet,
                lastRotationAt,
                lastRegimeRotationAt
            );

            if (gateOk && diff >= reqHurdle) {
                if (diff > bestAdvantage) {
                    bestAdvantage = diff;
                    bestTargetIndex = i;
                    bestNetAprBps = candNet;
                    shouldRotate = true;
                    reason = "Profitable Net-of-LVR rotation ready";
                }
            } else if (!shouldRotate && diff > bestBlockedDiff) {
                bestBlockedDiff = diff;
                bestTargetIndex = i;
                bestNetAprBps = candNet;
                bestBlockReason = gateOk ? "Net-of-LVR spread below hurdle" : why;
            }
        }
        if (!shouldRotate) reason = bestBlockReason;
    }

    /// @notice P10-H03 Fix: enforces STRICT global optimality (`targetIdx == bestTargetIndex`) across all 5 slots,
    ///         eliminating competitor LP deflection into inferior Wide Bunkers / 24h cooldown traps.
    function validateOptimalUsdcTarget(
        TelemetryCtx memory ctx,
        address[5] memory vaults,
        uint8 curIdx,
        uint8 targetIdx,
        uint256 accountedCoreShares,
        uint256 settledCoreShares,
        uint256 settled18hCoreShares,
        uint256 tvlUsd,
        uint40 lastRotationAt,
        uint40 lastRegimeRotationAt,
        VolOracleLib.AssetVolState memory ethVol,
        VolOracleLib.AssetVolState memory btcVol
    ) public view returns (bool ok, string memory reason, int256 curNetAprBps, int256 tgtNetAprBps) {
        if (targetIdx >= 5 || targetIdx == curIdx) {
            return (false, "Invalid target in 5-slot USDC universe", 0, 0);
        }
        if (!_isSizeReady(vaults[targetIdx], tvlUsd)) {
            return (false, "Unseeded vault requires >= $1 TVL", 0, 0);
        }
        (bool canEval, string memory preReason) =
            _checkBaseRotationPreconditions(ctx, vaults[curIdx], accountedCoreShares, tvlUsd);
        if (!canEval) return (false, preReason, 0, 0);

        (
            bool shouldRotate,
            uint8 bestIdx,
            uint256 curGross,
            int256 curNet,
            int256 bestNet,
            ,
            ,
            ,
            int256[5] memory candNets,
            bool[5] memory candReady
        ) = evaluateRotationCandidates(
            ctx,
            vaults,
            curIdx,
            accountedCoreShares,
            settledCoreShares,
            settled18hCoreShares,
            tvlUsd,
            lastRotationAt,
            lastRegimeRotationAt,
            ethVol,
            btcVol
        );
        if (!candReady[targetIdx]) {
            return (false, "Target vault out of range or unhealthy", curNet, candNets[targetIdx]);
        }
        if (candNets[targetIdx] <= curNet) {
            return (false, "Target Net-of-LVR does not beat active vault", curNet, candNets[targetIdx]);
        }
        (bool activeGaugeDead, bool activeStakedDeadGauge) =
            _isActiveGaugeDead(vaults[curIdx], ctx.gaugeFactory, accountedCoreShares);
        (bool gateOk, int256 reqHurdle, string memory why) = _hurdleUsdc(
            curIdx,
            targetIdx,
            activeGaugeDead,
            activeStakedDeadGauge,
            curGross,
            candNets[targetIdx],
            lastRotationAt,
            lastRegimeRotationAt
        );
        if (!gateOk) return (false, why, curNet, candNets[targetIdx]);
        if (candNets[targetIdx] - curNet < reqHurdle) {
            return (false, "Net-of-LVR spread below hurdle", curNet, candNets[targetIdx]);
        }
        if (!shouldRotate || targetIdx != bestIdx) {
            return (false, "Suboptimal rotation target", curNet, candNets[targetIdx]);
        }
        return (true, "", curNet, bestNet);
    }

    /*//////////////////////////////////////////////////////////////
            4-SLOT ETH/BTC METAVAULT NET-OF-LVR ROTATION SCORING
            0: CL1 Tight (+/-1.5%) | 1: CL10 Tight (+/-1.5%)
            2: CL1 Wide  (+/-25%)  | 3: CL10 Wide  (+/-25%)
    //////////////////////////////////////////////////////////////*/

    function evaluateEthBtcCandidates(
        TelemetryCtx memory ctx,
        address[4] memory vaults,
        uint8 curIdx,
        uint256 accountedCoreShares,
        uint256 settledCoreShares,
        uint256 settled18hCoreShares,
        uint256 tvlUsdX18,
        uint40 lastRotationAt,
        uint40 lastRegimeRotationAt,
        VolOracleLib.AssetVolState memory ethBtcVol
    )
        public
        view
        returns (
            bool shouldRotate,
            uint8 bestTargetIndex,
            uint256 currentGrossAprBps,
            int256 currentNetAprBps,
            int256 bestNetAprBps,
            string memory reason,
            uint256[4] memory candidateGrossAprs,
            uint256[4] memory candidateLvrBps,
            int256[4] memory candidateNetAprs,
            bool[4] memory candidateReady
        )
    {
        address curVault = vaults[curIdx];
        address curPool = ICoreVault(curVault).POOL();
        (uint128 ourPool1h, uint128 ourStaked1h, uint128 ourPool24h, uint128 ourStaked24h) =
            _activeVaultOurLiq(ctx.clFactory, curVault, settledCoreShares, settled18hCoreShares);

        for (uint8 i = 0; i < 4; ++i) {
            bool isCur = (i == curIdx && accountedCoreShares > 0);
            bool samePoolOther = (!isCur && accountedCoreShares > 0 && ICoreVault(vaults[i]).POOL() == curPool);
            (bool healthy, uint256 gross) = _previewCandidateLiveAprBpsChecked(
                ctx,
                vaults[i],
                tvlUsdX18,
                isCur,
                isCur ? accountedCoreShares : 0,
                samePoolOther ? ourPool1h : 0,
                samePoolOther ? ourStaked1h : 0,
                samePoolOther ? ourPool24h : 0,
                samePoolOther ? ourStaked24h : 0
            );
            candidateReady[i] = _isSizeReady(vaults[i], tvlUsdX18) && (isCur || healthy);
            int24 hw = ICoreVault(vaults[i]).strategyParams().halfWidthTicks;
            uint256 lvr = VolOracleLib.computeLvrBps(ethBtcVol.ewmaAnnVarBps, hw);
            candidateGrossAprs[i] = gross;
            candidateLvrBps[i] = lvr;
            candidateNetAprs[i] = int256(gross) - int256(lvr);
        }

        currentGrossAprBps = candidateGrossAprs[curIdx];
        currentNetAprBps = candidateNetAprs[curIdx];
        bestNetAprBps = currentNetAprBps;
        bestTargetIndex = curIdx;

        (bool canEval, string memory blockReason) = _checkBaseRotationPreconditions(ctx, curVault, accountedCoreShares, tvlUsdX18);
        if (!canEval) {
            return (
                false,
                curIdx,
                currentGrossAprBps,
                currentNetAprBps,
                currentNetAprBps,
                blockReason,
                candidateGrossAprs,
                candidateLvrBps,
                candidateNetAprs,
                candidateReady
            );
        }

        (bool activeGaugeDead, bool activeStakedDeadGauge) =
            _isActiveGaugeDead(curVault, ctx.gaugeFactory, accountedCoreShares);

        int256 bestAdvantage = 0;
        int256 bestBlockedDiff = 0;
        string memory bestBlockReason = "Current ETH/BTC slot leads Net-of-LVR";

        for (uint8 i = 0; i < 4; ++i) {
            if (i == curIdx || !candidateReady[i]) continue;
            int256 candNet = candidateNetAprs[i];
            if (candNet <= currentNetAprBps) continue;

            int256 diff = candNet - currentNetAprBps;
            (bool gateOk, int256 reqHurdle, string memory why) = _hurdleEthBtc(
                curIdx,
                i,
                activeGaugeDead,
                activeStakedDeadGauge,
                currentGrossAprBps,
                candNet,
                lastRotationAt,
                lastRegimeRotationAt
            );

            if (gateOk && diff >= reqHurdle) {
                if (diff > bestAdvantage) {
                    bestAdvantage = diff;
                    bestTargetIndex = i;
                    bestNetAprBps = candNet;
                    shouldRotate = true;
                    reason = _ethBtcWidthGroup(curIdx) == _ethBtcWidthGroup(i)
                        ? "Twin CL1/CL10 Net-of-LVR hurdle met"
                        : (i >= 2 ? "Widening to ETH/BTC +/-25% bunker" : "Tightening to ETH/BTC +/-1.5% regime");
                }
            } else if (!shouldRotate && diff > bestBlockedDiff) {
                bestBlockedDiff = diff;
                bestTargetIndex = i;
                bestNetAprBps = candNet;
                bestBlockReason = gateOk ? "Net-of-LVR spread below hurdle" : why;
            }
        }
        if (!shouldRotate) reason = bestBlockReason;
    }

    /// @notice P10-H03 Fix: enforces STRICT global optimality (`targetIdx == bestTargetIndex`) across all 4 slots.
    function validateOptimalEthBtcTarget(
        TelemetryCtx memory ctx,
        address[4] memory vaults,
        uint8 curIdx,
        uint8 targetIdx,
        uint256 accountedCoreShares,
        uint256 settledCoreShares,
        uint256 settled18hCoreShares,
        uint256 tvlUsd,
        uint40 lastRotationAt,
        uint40 lastRegimeRotationAt,
        VolOracleLib.AssetVolState memory ethBtcVol
    ) public view returns (bool ok, string memory reason, int256 curNetAprBps, int256 tgtNetAprBps) {
        if (targetIdx >= 4 || targetIdx == curIdx) {
            return (false, "Invalid target in 4-slot ETH/BTC universe", 0, 0);
        }
        if (!_isSizeReady(vaults[targetIdx], tvlUsd)) {
            return (false, "Unseeded vault requires >= $1 TVL", 0, 0);
        }
        (bool canEval, string memory preReason) =
            _checkBaseRotationPreconditions(ctx, vaults[curIdx], accountedCoreShares, tvlUsd);
        if (!canEval) return (false, preReason, 0, 0);

        (
            bool shouldRotate,
            uint8 bestIdx,
            uint256 curGross,
            int256 curNet,
            int256 bestNet,
            ,
            ,
            ,
            int256[4] memory candNets,
            bool[4] memory candReady
        ) = evaluateEthBtcCandidates(
            ctx,
            vaults,
            curIdx,
            accountedCoreShares,
            settledCoreShares,
            settled18hCoreShares,
            tvlUsd,
            lastRotationAt,
            lastRegimeRotationAt,
            ethBtcVol
        );
        if (!candReady[targetIdx]) {
            return (false, "Target vault out of range or unhealthy", curNet, candNets[targetIdx]);
        }
        if (candNets[targetIdx] <= curNet) {
            return (false, "Target Net-of-LVR does not beat active slot", curNet, candNets[targetIdx]);
        }
        (bool activeGaugeDead, bool activeStakedDeadGauge) =
            _isActiveGaugeDead(vaults[curIdx], ctx.gaugeFactory, accountedCoreShares);
        (bool gateOk, int256 reqHurdle, string memory why) = _hurdleEthBtc(
            curIdx,
            targetIdx,
            activeGaugeDead,
            activeStakedDeadGauge,
            curGross,
            candNets[targetIdx],
            lastRotationAt,
            lastRegimeRotationAt
        );
        if (!gateOk) return (false, why, curNet, candNets[targetIdx]);
        if (candNets[targetIdx] - curNet < reqHurdle) {
            return (false, "Net-of-LVR spread below hurdle", curNet, candNets[targetIdx]);
        }
        if (!shouldRotate || targetIdx != bestIdx) {
            return (false, "Suboptimal rotation target", curNet, candNets[targetIdx]);
        }
        return (true, "", curNet, bestNet);
    }

    /*//////////////////////////////////////////////////////////////
                    HURDLE & PRECONDITION HELPERS
    //////////////////////////////////////////////////////////////*/

    function _checkBaseRotationPreconditions(
        TelemetryCtx memory ctx,
        address curVault,
        uint256 accountedCoreShares,
        uint256 tvlUsdX18
    ) internal view returns (bool ok, string memory reason) {
        if (accountedCoreShares == 0 || tvlUsdX18 < 1e17) {
            return (false, "TVL below rotation minimum");
        }
        (bool gaugeLocked,) = ICoreVault(curVault).isLockupActive();
        if (gaugeLocked) {
            return (false, "Active gauge inside minStakeBlocks");
        }
        // P6-A-L01 Fix: block spurious evacuation out of an AERO_EARNING vault if AERO is completely unpriceable
        if (ICoreVault(curVault).getPositionState().yieldState == ActiveYieldState.AERO_EARNING) {
            (uint256 pEth,,,) = tryReadPrices(ctx);
            if (OracleGuardLib.tryReadAeroPriceWithFallback(ctx.feedAero, ctx.aero, ctx.aeroWethPool, pEth) == 0) {
                return (false, "AERO price unavailable");
            }
        }
        return (true, "");
    }

    function _usdcPairGroup(uint8 idx) internal pure returns (uint8) {
        return idx <= 1 ? 1 : 2;
    }

    function _ethBtcWidthGroup(uint8 idx) internal pure returns (uint8) {
        return idx <= 1 ? 0 : 1;
    }

    function _isSizeReady(address cv, uint256 tvlUsdX18) internal view returns (bool) {
        if (ICoreVault(cv).activeSupply() > 0) return true;
        return tvlUsdX18 >= 1e18;
    }

    /// @dev 5-slot UsdcMetaVault asymmetric rotation hurdles (Slot 4 = BTC Wide Bunker +/-40%):
    ///      - Same-asset same-width twin (0<->1, 2<->3): 15m CD, +15% hurdle
    ///      - Same-asset width hop (2/3 <-> 4): 24h CD, +40% hurdle (Widening into Slot 4: NO floor; Tightening: >= 0%)
    ///      - Cross-asset hop (0/1 <-> 2/3/4): 24h CD, +80% hurdle (Tight target: >= 0%; Wide Slot 4: NO floor!)
    ///      - Dead-gauge fast-track (< 30% Tight / < 2% Wide or dead gauge): 30m CD (Tight target: >= +10% net; Wide: NO floor)
    function _hurdleUsdc(
        uint8 fromIdx,
        uint8 toIdx,
        bool activeGaugeDead,
        bool activeStakedDeadGauge,
        uint256 curGrossAprBps,
        int256 tgtNetAprBps,
        uint40 lastRotationAt,
        uint40 lastRegimeRotationAt
    ) internal view returns (bool gateOk, int256 hurdleBps, string memory blockReason) {
        // P10-H01 Fix: separate 15m/30m `elapsedAny` from 24h `elapsedRegime` so twin hops NEVER starve
        // or front-run-lockout Wide Bunker evacuation / cross-asset regime switches!
        // P21-B1 Fix: enforce 30m DEAD_GAUGE_COOLDOWN (== 2 * STAGING_EPOCH_SEC) whenever active vault is staked
        // in a dead gauge so staging liquidity fully settles before rotating out (eliminates 15m/30m ping-pong churn!).
        uint256 elapsedAny = block.timestamp >= lastRotationAt ? block.timestamp - lastRotationAt : 0;
        uint256 elapsedRegime = block.timestamp >= lastRegimeRotationAt ? block.timestamp - lastRegimeRotationAt : 0;
        uint256 reqAnyCd = activeStakedDeadGauge ? DEAD_GAUGE_COOLDOWN : TWIN_HOP_COOLDOWN;
        bool sameAsset = (_usdcPairGroup(fromIdx) == _usdcPairGroup(toIdx));
        bool fromWide = (fromIdx == 4);
        bool toWide = (toIdx == 4);
        bool involvesWide = (fromWide || toWide);

        // P24-B1 Fix: mirror _hurdleEthBtc — evaluate deadOrWeak BEFORE twin check and enforce matching 500 bps
        // floor on both dead/weak twin hops and same-asset width fast-track so 24h Wide Bunker NEVER undercuts a
        // strictly superior $0-swap Tight twin!
        bool deadOrWeak =
            activeGaugeDead || curGrossAprBps < (fromWide ? DEAD_GAUGE_WIDE_GROSS_BPS : DEAD_GAUGE_GROSS_BPS);

        // 1. Same-asset, same-width twin hop (0<->1 or 2<->3)
        if (sameAsset && !involvesWide) {
            int256 twinReq = deadOrWeak ? DEAD_GAUGE_TWIN_HURDLE_BPS : TWIN_HURDLE_NET_BPS;
            if (elapsedAny < reqAnyCd) {
                return (
                    false,
                    twinReq,
                    activeStakedDeadGauge ? "Dead-gauge 30m cooldown active" : "Twin-pool 15m cooldown active"
                );
            }
            return (true, twinReq, "");
        }

        // 2. Dead-gauge emergency fast-track (P7-H02 & P24-B1 Fix: 2.0% threshold for Wide Bunker, 500 bps same-asset
        //    / 1_500 bps cross-asset fast-track hurdle)
        int256 fastTrackHurdle = sameAsset ? DEAD_GAUGE_TWIN_HURDLE_BPS : TWIN_HURDLE_NET_BPS;
        if (deadOrWeak && elapsedAny >= DEAD_GAUGE_COOLDOWN && (toWide || tgtNetAprBps >= DEAD_GAUGE_TARGET_NET_BPS)) {
            return (true, fastTrackHurdle, "");
        }

        int256 reqHurdle = sameAsset ? USDC_WIDTH_HURDLE_NET_BPS : CROSS_HURDLE_NET_BPS;
        uint32 reqCd = sameAsset ? WIDTH_HOP_COOLDOWN : CROSS_HOP_COOLDOWN;

        if (elapsedRegime < reqCd) {
            if (deadOrWeak) {
                return (
                    false,
                    fastTrackHurdle,
                    elapsedAny < DEAD_GAUGE_COOLDOWN
                        ? "Dead-gauge 30m cooldown active"
                        : "Target Net-of-LVR below 10% fast-track floor"
                );
            }
            return (
                false,
                reqHurdle,
                sameAsset ? "Width-regime 24h anti-churn cooldown active" : "Cross-asset 24h anti-churn cooldown active"
            );
        }
        if (elapsedAny < reqAnyCd) {
            return (
                false,
                reqHurdle,
                activeStakedDeadGauge ? "Dead-gauge 30m cooldown active" : "Twin-pool 15m cooldown active"
            );
        }

        // 3. Asymmetric floor: Widening into Slot 4 has NO positive target net floor (always evacuate negative tight LVR!);
        //    Tightening out of Slot 4 or cross-asset into tight slots requires tgtNet >= 0.
        if (!toWide && tgtNetAprBps < CROSS_MIN_TARGET_NET_BPS) {
            return (false, reqHurdle, "Target Net-of-LVR below 0% floor");
        }
        return (true, reqHurdle, "");
    }

    /// @dev 4-slot EthBtcMetaVault asymmetric rotation hurdles (0,1 = Tight +/-1.5%; 2,3 = Wide +/-25%):
    ///      - Same-width twin hop (0<->1, 2<->3, $0 swap): 15m CD (30m if staked in dead gauge), +15% hurdle (+5% if active gauge dead or < 30% Tight / < 2% Wide)
    ///      - Width-regime hop (Tight <-> Wide): 24h regime CD, +25% hurdle (Widening: NO floor; Tightening: tgtNet >= 0%)
    ///      - Dead-gauge fast-track on width hop: 30m CD (Wide target: NO floor; Tight target: >= +10% net)
    function _hurdleEthBtc(
        uint8 fromIdx,
        uint8 toIdx,
        bool activeGaugeDead,
        bool activeStakedDeadGauge,
        uint256 curGrossAprBps,
        int256 tgtNetAprBps,
        uint40 lastRotationAt,
        uint40 lastRegimeRotationAt
    ) internal view returns (bool gateOk, int256 hurdleBps, string memory blockReason) {
        uint256 elapsedAny = block.timestamp >= lastRotationAt ? block.timestamp - lastRotationAt : 0;
        uint256 elapsedRegime = block.timestamp >= lastRegimeRotationAt ? block.timestamp - lastRegimeRotationAt : 0;
        uint256 reqAnyCd = activeStakedDeadGauge ? DEAD_GAUGE_COOLDOWN : TWIN_HOP_COOLDOWN;
        bool sameWidth = (_ethBtcWidthGroup(fromIdx) == _ethBtcWidthGroup(toIdx));
        bool fromWide = (fromIdx >= 2);
        bool toWide = (toIdx >= 2);
        // P7-H02 Fix: scale dead threshold to 2.0% for +/-25% Wide Bunkers so healthy bunkers enforce 24h/+25% & 15m/+15%
        bool weakOrDead =
            activeGaugeDead || curGrossAprBps < (fromWide ? DEAD_GAUGE_WIDE_GROSS_BPS : DEAD_GAUGE_GROSS_BPS);

        if (sameWidth) {
            int256 twinReq = weakOrDead ? DEAD_GAUGE_TWIN_HURDLE_BPS : TWIN_HURDLE_NET_BPS;
            if (elapsedAny < reqAnyCd) {
                return (
                    false,
                    twinReq,
                    activeStakedDeadGauge ? "Dead-gauge 30m cooldown active" : "Twin rotation cooldown active"
                );
            }
            return (true, twinReq, "");
        }

        if (weakOrDead && elapsedAny >= DEAD_GAUGE_COOLDOWN && (toWide || tgtNetAprBps >= DEAD_GAUGE_TARGET_NET_BPS)) {
            return (true, DEAD_GAUGE_TWIN_HURDLE_BPS, "");
        }

        if (elapsedRegime < WIDTH_HOP_COOLDOWN) {
            if (weakOrDead) {
                return (
                    false,
                    DEAD_GAUGE_TWIN_HURDLE_BPS,
                    elapsedAny < DEAD_GAUGE_COOLDOWN
                        ? "Dead-gauge 30m cooldown active"
                        : "Target Net-of-LVR below 10% fast-track floor"
                );
            }
            return (false, ETHBTC_WIDTH_HURDLE_NET_BPS, "Width-regime 24h anti-churn cooldown active");
        }
        if (elapsedAny < reqAnyCd) {
            return (
                false,
                ETHBTC_WIDTH_HURDLE_NET_BPS,
                activeStakedDeadGauge ? "Dead-gauge 30m cooldown active" : "Twin rotation cooldown active"
            );
        }

        if (!toWide && tgtNetAprBps < CROSS_MIN_TARGET_NET_BPS) {
            return (false, ETHBTC_WIDTH_HURDLE_NET_BPS, "Tightening requires Net-of-LVR >= 0%");
        }
        return (true, ETHBTC_WIDTH_HURDLE_NET_BPS, "");
    }

    /// @notice P11-H03, P20-B2 & P21-B1 Fix: flash-deposit-immune dead-gauge check using fixed-epoch settled staging +
    ///         own excess over liqMain. Returns `(activeGaugeDead, activeStakedDeadGauge)` so dead-gauge vaults ALWAYS
    ///         enforce 30m dwell (`DEAD_GAUGE_COOLDOWN == 2 * STAGING_EPOCH_SEC`) before rotating out.
    function _isActiveGaugeDead(address curVault, address gaugeFactory, uint256 curCoreBal)
        internal
        view
        returns (bool activeGaugeDead, bool activeStakedDeadGauge)
    {
        ICoreVault cv = ICoreVault(curVault);
        PositionState memory pos = cv.getPositionState();
        if (pos.yieldState != ActiveYieldState.AERO_EARNING) return (false, false);
        address gauge = cv.GAUGE();
        if (!TapeAnalyticsLib.isGaugeZeroCapOrInactive(gauge, gaugeFactory)) return (false, false);
        if (pos.mainTokenId == 0 || !ICLGauge(gauge).stakedContains(curVault, pos.mainTokenId)) return (false, false);
        activeStakedDeadGauge = true;
        (uint128 liqBase,, uint128 liqMain, uint128 liqStaging,,) = cv.totalBuckets();
        uint128 effStg = cv.effectiveSettledStagingLiq();
        uint256 sup = cv.totalSupply();
        uint256 ourBase = sup > 0 ? Math.mulDiv(liqBase, curCoreBal, sup) : 0;
        uint256 ownUnstaked = ourBase > liqMain ? ourBase - liqMain : 0;
        if (ownUnstaked > liqStaging) ownUnstaked = liqStaging;
        uint256 creditedStg = ownUnstaked > effStg ? ownUnstaked : uint256(effStg);
        activeGaugeDead = uint256(liqMain) >= creditedStg;
    }

    /// @notice Computes our MetaVault's proven 45m-resident (1h tape) AND 18h-resident (24h tape) in-range pool &
    ///         FIFO-staked liquidity for 2b self-dilution exclusion.
    /// @dev P14-H01, P15-H01, P17-H01 & P20-B1 Fix: uses 30m flash-proof `effectiveSettledStagingLiq()` (never raw
    ///      instantaneous `liqStaging`!) so third-party flash deposits into `curVault` cannot suppress self-dilution exclusion!
    function _activeVaultOurLiq(
        address clFactory,
        address curVault,
        uint256 settledCoreShares,
        uint256 settled18hCoreShares
    ) internal view returns (uint128 ourPool1h, uint128 ourStaked1h, uint128 ourPool24h, uint128 ourStaked24h) {
        if (settledCoreShares == 0) return (0, 0, 0, 0);
        ICoreVault cv = ICoreVault(curVault);
        uint256 sup = cv.totalSupply();
        if (sup == 0) return (0, 0, 0, 0);

        PositionState memory pos = cv.getPositionState();
        if (block.timestamp < uint256(pos.lastRebalanceAt) + 2_700) return (0, 0, 0, 0);

        address pool = cv.POOL();
        (bool ok5m, int24 twap5m) = OracleGuardLib.tryConsultTwapTick(pool, 300);
        if (!ok5m || twap5m < pos.baseLower || twap5m >= pos.baseUpper) return (0, 0, 0, 0);
        if (!TapeAnalyticsLib.wasRangeActiveLast45m(clFactory, pool, pos.baseLower, pos.baseUpper)) return (0, 0, 0, 0);

        (uint128 liqBase,, uint128 liqMain,,,) = cv.totalBuckets();
        uint128 effStg = cv.effectiveSettledStagingLiq();
        uint256 p1h = Math.mulDiv(liqBase, settledCoreShares, sup);
        ourPool1h = p1h > type(uint128).max ? type(uint128).max : uint128(p1h);

        bool warmed24h = settled18hCoreShares > 0 && block.timestamp >= uint256(pos.lastRebalanceAt) + 64_800
            && TapeAnalyticsLib.wasRangeActiveLast18h(clFactory, pool, pos.baseLower, pos.baseUpper);
        uint256 p24h;
        if (warmed24h) {
            p24h = Math.mulDiv(liqBase, settled18hCoreShares, sup);
            ourPool24h = p24h > type(uint128).max ? type(uint128).max : uint128(p24h);
        }

        address gauge = cv.GAUGE();
        if (
            pos.yieldState == ActiveYieldState.AERO_EARNING && pos.mainTokenId != 0 && gauge != address(0)
                && ICLGauge(gauge).stakedContains(curVault, pos.mainTokenId)
        ) {
            uint256 depBlk = ICLGauge(gauge).depositBlock(pos.mainTokenId);
            if (block.number >= depBlk + 1_350) {
                uint256 s1h = p1h > effStg ? p1h - effStg : 0;
                if (s1h > liqMain) s1h = liqMain;
                ourStaked1h = s1h > type(uint128).max ? type(uint128).max : uint128(s1h);
                if (warmed24h && block.number >= depBlk + 32_400) {
                    uint256 s24h = p24h > effStg ? p24h - effStg : 0;
                    if (s24h > liqMain) s24h = liqMain;
                    ourStaked24h = s24h > type(uint128).max ? type(uint128).max : uint128(s24h);
                }
            }
        }
    }

    /*//////////////////////////////////////////////////////////////
                    PRICING & LIVE GROSS APR TELEMETRY
    //////////////////////////////////////////////////////////////*/

    function readCorePrices(TelemetryCtx memory ctx)
        public
        view
        returns (uint256 pEth, uint256 pBtc, uint256 pUsdc)
    {
        pEth = OracleGuardLib.readChainlinkPriceX18(ctx.feedEth);
        pBtc = OracleGuardLib.readChainlinkPriceX18(ctx.feedBtc);
        pUsdc = OracleGuardLib.readChainlinkPriceX18(ctx.feedUsdc);
    }

    function tryReadPrices(TelemetryCtx memory ctx)
        public
        view
        returns (uint256 pEth, uint256 pBtc, uint256 pUsdc, uint256 pAero)
    {
        (, pEth) = OracleGuardLib.tryReadChainlinkPriceX18(ctx.feedEth);
        (, pBtc) = OracleGuardLib.tryReadChainlinkPriceX18(ctx.feedBtc);
        (, pUsdc) = OracleGuardLib.tryReadChainlinkPriceX18(ctx.feedUsdc);
        (, pAero) = OracleGuardLib.tryReadChainlinkPriceX18(ctx.feedAero);
    }

    function computeCoreSharesUsd(
        TelemetryCtx memory ctx,
        address coreVault,
        uint256 coreShareAmt,
        uint256 pEth,
        uint256 pBtc,
        uint256 pUsdc
    ) public view returns (uint256) {
        if (coreShareAmt == 0) return 0;
        ICoreVault cv = ICoreVault(coreVault);
        uint256 sup = cv.totalSupply();
        if (sup == 0) return 0;

        address t0 = cv.TOKEN0();
        address t1 = cv.TOKEN1();
        uint256 p0 = _priceForToken(ctx, t0, pEth, pBtc, pUsdc);
        uint256 p1 = _priceForToken(ctx, t1, pEth, pBtc, pUsdc);
        if (p0 == 0 || p1 == 0) return 0;

        uint256 scale0 = 10 ** uint256(IERC20Metadata(t0).decimals());
        uint256 scale1 = 10 ** uint256(IERC20Metadata(t1).decimals());
        // P11-M02 Fix: evaluate buckets at Chainlink sqrtOracle (eliminates up to +11.07% raw slot0() convexity!)
        uint160 sqrtOracle = OracleGuardLib.computeNormalizedSqrtPriceX96(p0 * scale1, p1 * scale0);
        (uint256 tot0, uint256 tot1) = OracleGuardLib.underlyingAtSqrtPrice(coreVault, sqrtOracle, false);
        uint256 a0 = Math.mulDiv(tot0, coreShareAmt, sup);
        uint256 a1 = Math.mulDiv(tot1, coreShareAmt, sup);

        return Math.mulDiv(a0, p0, scale0) + Math.mulDiv(a1, p1, scale1);
    }

    function computeHeldTokensUsd(
        TelemetryCtx memory ctx,
        address holder,
        uint256 pEth,
        uint256 pBtc,
        uint256 pUsdc
    ) public view returns (uint256) {
        uint256 w = IERC20(ctx.weth).balanceOf(holder);
        uint256 b = IERC20(ctx.cbbtc).balanceOf(holder);
        uint256 u = IERC20(ctx.usdc).balanceOf(holder);
        return Math.mulDiv(w, pEth, 1e18) + Math.mulDiv(b, pBtc, 1e8) + Math.mulDiv(u, pUsdc, 1e6);
    }

    /// @notice Backward-compatible 4-arg live APR preview (zero same-pool exclusion).
    function previewCandidateLiveAprBps(
        TelemetryCtx memory ctx,
        address cvAddr,
        uint256 evalUsdX18,
        bool isCurrent
    ) public view returns (uint256 liveAprBps) {
        (, liveAprBps) = _previewCandidateLiveAprBpsChecked(ctx, cvAddr, evalUsdX18, isCurrent, 0, 0, 0, 0, 0);
    }

    function _previewCandidateLiveAprBpsChecked(
        TelemetryCtx memory ctx,
        address cvAddr,
        uint256 evalUsdX18,
        bool isCurrent,
        uint256 curCoreBal,
        uint128 excludePoolLiq,
        uint128 excludeStakedLiq,
        uint128 excludePoolLiq24h,
        uint128 excludeStakedLiq24h
    ) internal view returns (bool healthy, uint256 liveAprBps) {
        return VolOracleLib.scoreCandidate(
            VolOracleLib.CandidateScoreReq({
                clFactory: ctx.clFactory,
                gaugeFactory: ctx.gaugeFactory,
                aeroWethPool: ctx.aeroWethPool,
                weth: ctx.weth,
                cbbtc: ctx.cbbtc,
                usdc: ctx.usdc,
                aero: ctx.aero,
                feedEth: ctx.feedEth,
                feedBtc: ctx.feedBtc,
                feedUsdc: ctx.feedUsdc,
                feedAero: ctx.feedAero,
                cvAddr: cvAddr,
                evalUsdX18: evalUsdX18,
                isCurrent: isCurrent,
                curCoreBal: curCoreBal,
                excludePoolLiq: excludePoolLiq,
                excludeStakedLiq: excludeStakedLiq,
                excludePoolLiq24h: excludePoolLiq24h,
                excludeStakedLiq24h: excludeStakedLiq24h
            })
        );
    }

    function _priceForToken(TelemetryCtx memory ctx, address tok, uint256 pEth, uint256 pBtc, uint256 pUsdc)
        internal
        pure
        returns (uint256)
    {
        if (tok == ctx.weth) return pEth;
        if (tok == ctx.cbbtc) return pBtc;
        if (tok == ctx.usdc) return pUsdc;
        return 0;
    }
}
