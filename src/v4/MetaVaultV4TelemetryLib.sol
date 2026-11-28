// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ActiveYieldState, ICoreVault, PositionState, StrategyParams} from "../interfaces/IAeroALM.sol";
import {ICLPool} from "../interfaces/IAeroCL.sol";
import {ICLGauge} from "../interfaces/IAeroGaugeAndTape.sol";
import {AeroAdapterLib} from "../libraries/AeroAdapterLib.sol";
import {CoreVaultLogicLib} from "../libraries/CoreVaultLogicLib.sol";
import {MetaVaultTelemetryLib} from "../libraries/MetaVaultTelemetryLib.sol";
import {OracleGuardLib} from "../libraries/OracleGuardLib.sol";
import {StrategyMathLib} from "../libraries/StrategyMathLib.sol";
import {TapeAnalyticsLib} from "../libraries/TapeAnalyticsLib.sol";
import {VolOracleLib} from "../libraries/VolOracleLib.sol";
import {CoreVaultLogicV4Lib} from "./CoreVaultLogicV4Lib.sol";
import {ICoreVaultV4Meta, VolOracleV4Lib} from "./VolOracleV4Lib.sol";

/// @title MetaVaultV4TelemetryLib
/// @notice Asymmetric scale-invariant APR/LVR Ratio Regime Engine for Freevert v4:
///         - Fast De-Risk to Idle Bunker (`1h` cooldown, `fastEwmaVarBps` ONLY, `APR/LVR(fast) < 1.00x`).
///         - Slow Re-Entry from Idle Bunker (pair-specific cooldown: `6h` ETH/BTC, `12h` USD;
///           `effectiveVarBps = max(fast, slow)`, `APR/LVR(max) >= 1.30x`).
///           Zero ping-pong invariant: since `max(fast, slow) >= fast`, re-entry can never immediately exit to Bunker.
///         - Dynamic `max(Staked AERO, Unstaked Fee)` candidate scoring across all active pools.
///         - Strict global optimality (`targetIdx == bestTargetIndex`) closing competitor deflection.
library MetaVaultV4TelemetryLib {
    uint8 public constant ETHBTC_BUNKER_INDEX = 2; // 0: CL1 ±1.0%, 1: CL10 ±1.0%, 2: Idle 50/50 Spot Bunker
    uint8 public constant USDC_BUNKER_INDEX = 4; // 0: ETH CL50, 1: ETH CL100, 2: BTC CL50, 3: BTC CL100, 4: Idle 100% USDC

    uint32 public constant DE_RISK_COOLDOWN = 3_600; // 1h fast escape into Idle Bunker
    uint32 public constant ETHBTC_RE_ENTER_COOLDOWN = 21_600; // 6h ETH/BTC re-entry cooldown out of Idle Bunker
    uint32 public constant USDC_RE_ENTER_COOLDOWN = 43_200; // 12h USD re-entry cooldown out of Cash Shelter
    uint32 internal constant TWIN_HOP_COOLDOWN = 900; // 15m for $0-swap same-pair twin hops
    uint32 internal constant CROSS_HOP_COOLDOWN = 43_200; // 12h for ETH/USDC <-> BTC/USDC cross-asset hops
    uint32 internal constant DEAD_GAUGE_COOLDOWN = 1_800; // 30m emergency fast-track if staked in dead gauge

    uint256 internal constant DE_RISK_RATIO_BPS = 10_000; // 1.00x: evacuate if APR/LVR(fast) < 1.00x
    uint256 internal constant RE_ENTER_RATIO_BPS = 13_000; // 1.30x: enter from Bunker if APR/LVR(max) >= 1.30x
    uint256 internal constant ULTRA_ENTER_RATIO_BPS = 15_000; // 1.50x: ULTRA gating threshold on max(fast, slow)
    uint256 internal constant TWIN_MIN_RATIO_BPS = 11_500; // 1.15x: minimum quality ratio for twin hop
    uint256 internal constant CROSS_MIN_RATIO_BPS = 13_000; // 1.30x: minimum quality ratio for cross-asset hop

    int256 internal constant TWIN_HURDLE_NET_BPS = 1_500; // +15.0% Net-of-LVR spread for twin hop
    int256 internal constant CROSS_HURDLE_NET_BPS = 4_000; // +40.0% Net-of-LVR spread for cross-asset hop

    struct EthBtcEval {
        bool shouldRotate;
        uint8 bestTargetIndex;
        uint256 currentGrossAprBps;
        int256 currentNetAprBps;
        int256 bestNetAprBps;
        uint256 activeExitLvrBps; // LVR(fastEwmaVarBps) used strictly for LP -> Bunker de-risk
        string reason;
        uint256[3] candidateGrossAprs; // [0]=CL1, [1]=CL10, [2]=Idle 50/50 (0%)
        uint256[3] candidateLvrBps; // [0]=CL1 LVR(max), [1]=CL10 LVR(max), [2]=0%
        int256[3] candidateNetAprs;
        uint256[2] candidateAeroAprs;
        uint256[2] candidateFeeAprs;
        bool[3] candidateReady;
    }

    struct UsdcEval {
        bool shouldRotate;
        uint8 bestTargetIndex;
        uint256 currentGrossAprBps;
        int256 currentNetAprBps;
        int256 bestNetAprBps;
        uint256 activeExitLvrBps; // LVR(fastEwmaVarBps) used strictly for LP -> Cash Shelter de-risk
        string reason;
        uint256[5] candidateGrossAprs; // [0..3]=pools, [4]=Idle 100% USDC (0%)
        uint256[5] candidateLvrBps; // LVR(max(fast, slow))
        int256[5] candidateNetAprs;
        uint256[4] candidateAeroAprs;
        uint256[4] candidateFeeAprs;
        bool[5] candidateReady;
    }

    /*//////////////////////////////////////////////////////////////
                  2-POOL + IDLE BUNKER ETH/BTC SCORING
    //////////////////////////////////////////////////////////////*/

    function evaluateEthBtcV4(
        MetaVaultTelemetryLib.TelemetryCtx memory ctx,
        address[2] memory vaults,
        uint8 curIdx,
        uint256 accountedCoreShares,
        uint256 settledCoreShares,
        uint256 settled18hCoreShares,
        uint256 tvlUsdX18,
        uint40 lastRotationAt,
        uint40 lastRegimeRotationAt,
        uint32 reEntryCooldown,
        VolOracleV4Lib.DualVolState memory vol
    ) public view returns (EthBtcEval memory ev) {
        uint64 enterVar = VolOracleV4Lib.effectiveVarBps(vol); // max(fast, slow) for re-entry & upgrades
        uint64 exitVar = vol.fastEwmaVarBps; // fastEwmaVarBps ONLY for LP -> Bunker de-risk
        bool inBunker = (curIdx == ETHBTC_BUNKER_INDEX);

        for (uint8 i = 0; i < 2; ++i) {
            bool isCur = (!inBunker && i == curIdx && accountedCoreShares > 0);
            VolOracleV4Lib.CandidateScoreV4 memory sc = VolOracleV4Lib.scoreCandidateV4(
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
                    cvAddr: vaults[i],
                    evalUsdX18: tvlUsdX18,
                    isCurrent: isCur,
                    curCoreBal: isCur ? accountedCoreShares : 0,
                    excludePoolLiq: 0,
                    excludeStakedLiq: 0,
                    excludePoolLiq24h: 0,
                    excludeStakedLiq24h: 0
                })
            );
            ev.candidateReady[i] = _isSizeReady(vaults[i], tvlUsdX18) && (isCur || sc.healthy);
            int24 hw = ICoreVault(vaults[i]).strategyParams().halfWidthTicks;
            uint256 lvrEnter = VolOracleV4Lib.computeLvrBps(enterVar, hw);
            ev.candidateGrossAprs[i] = sc.bestGrossAprBps;
            ev.candidateAeroAprs[i] = sc.aeroAprBps;
            ev.candidateFeeAprs[i] = sc.feeAprBps;
            ev.candidateLvrBps[i] = lvrEnter;
            ev.candidateNetAprs[i] = int256(sc.bestGrossAprBps) - int256(lvrEnter);
            if (!inBunker && i == curIdx) {
                ev.activeExitLvrBps = VolOracleV4Lib.computeLvrBps(exitVar, hw);
            }
        }
        // Index 2 = Idle 50/50 Spot Bunker (0% gross, 0% LVR, 0% Net, always ready)
        ev.candidateReady[ETHBTC_BUNKER_INDEX] = true;
        ev.currentGrossAprBps = ev.candidateGrossAprs[curIdx];
        ev.currentNetAprBps = ev.candidateNetAprs[curIdx];
        ev.bestNetAprBps = ev.currentNetAprBps;
        ev.bestTargetIndex = curIdx;

        // Unused settled vars kept in signature for API parity with v3/extensions
        settledCoreShares;
        settled18hCoreShares;

        (bool preOk, string memory preReason) = _checkBasePreconditions(ctx, inBunker ? address(0) : vaults[curIdx], tvlUsdX18);
        if (!preOk) {
            ev.reason = preReason;
            return ev;
        }

        uint256 elapsedAny = block.timestamp >= lastRotationAt ? block.timestamp - lastRotationAt : 0;
        uint256 elapsedRegime = block.timestamp >= lastRegimeRotationAt ? block.timestamp - lastRegimeRotationAt : 0;

        if (inBunker) {
            // Patient re-entry: pair-specific cooldown (6h ETH/BTC) AND APR/LVR(max(fast, slow)) >= 1.30x
            uint8 bestPool = 0;
            bool foundPool = false;
            int256 bestNet = type(int256).min;
            for (uint8 i = 0; i < 2; ++i) {
                if (!ev.candidateReady[i]) continue;
                int24 hw = ICoreVault(vaults[i]).strategyParams().halfWidthTicks;
                uint256 enterRatio = hw < 80 ? ULTRA_ENTER_RATIO_BPS : RE_ENTER_RATIO_BPS;
                if (_meetsRatio(ev.candidateGrossAprs[i], ev.candidateLvrBps[i], enterRatio)) {
                    if (!foundPool || ev.candidateNetAprs[i] > bestNet) {
                        foundPool = true;
                        bestPool = i;
                        bestNet = ev.candidateNetAprs[i];
                    }
                }
            }
            if (!foundPool) {
                ev.reason = "Idle 50/50 Bunker: no pool meets 1.3x APR/LVR";
                return ev;
            }
            if (elapsedRegime < reEntryCooldown) {
                ev.bestTargetIndex = bestPool;
                ev.bestNetAprBps = bestNet;
                ev.reason = "Bunker re-entry cooldown active";
                return ev;
            }
            ev.shouldRotate = true;
            ev.bestTargetIndex = bestPool;
            ev.bestNetAprBps = bestNet;
            ev.reason = "Entering Tight LP (APR/LVR >= 1.3x)";
            return ev;
        }

        // Currently in Tight pool (0 or 1):
        // 1. Check twin-pool hop first (0 <-> 1): 15m CD (30m if staked in dead gauge — P3-1 / v3 P21-B1 parity)
        uint8 twin = curIdx == 0 ? 1 : 0;
        bool twinQualifies = ev.candidateReady[twin]
            && _meetsRatio(ev.candidateGrossAprs[twin], ev.candidateLvrBps[twin], TWIN_MIN_RATIO_BPS)
            && ev.candidateNetAprs[twin] >= ev.currentNetAprBps + TWIN_HURDLE_NET_BPS;

        if (twinQualifies) {
            uint256 twinCd = _isStakedDeadGauge(vaults[curIdx], ctx.gaugeFactory) ? DEAD_GAUGE_COOLDOWN : TWIN_HOP_COOLDOWN;
            if (elapsedAny >= twinCd) {
                ev.shouldRotate = true;
                ev.bestTargetIndex = twin;
                ev.bestNetAprBps = ev.candidateNetAprs[twin];
                ev.reason = "Twin CL1/CL10 Net-of-LVR hurdle met";
                return ev;
            }
            ev.bestTargetIndex = twin;
            ev.bestNetAprBps = ev.candidateNetAprs[twin];
            ev.reason = twinCd == DEAD_GAUGE_COOLDOWN ? "Dead-gauge 30m cooldown active" : "Twin-pool 15m cooldown active";
            return ev;
        }

        // 2. Fast De-Risk to Idle 50/50 Spot Bunker: 1h CD when active APR/LVR(fastEwmaVarBps ONLY) < 1.00x
        bool activeBelowBreakeven = !_meetsRatio(ev.currentGrossAprBps, ev.activeExitLvrBps, DE_RISK_RATIO_BPS);
        if (activeBelowBreakeven) {
            if (elapsedRegime >= DE_RISK_COOLDOWN && elapsedAny >= DE_RISK_COOLDOWN) {
                ev.shouldRotate = true;
                ev.bestTargetIndex = ETHBTC_BUNKER_INDEX;
                ev.bestNetAprBps = 0;
                ev.reason = "Fast de-risk to Idle 50/50 Bunker (APR/LVR_fast < 1.0x)";
                return ev;
            }
            ev.bestTargetIndex = ETHBTC_BUNKER_INDEX;
            ev.bestNetAprBps = 0;
            ev.reason = "Fast de-risk 1h cooldown active";
            return ev;
        }

        ev.reason = "Active ETH/BTC pool leads Net-of-LVR";
    }

    function validateOptimalEthBtcV4(
        MetaVaultTelemetryLib.TelemetryCtx memory ctx,
        address[2] memory vaults,
        uint8 curIdx,
        uint8 targetIdx,
        uint256 accountedCoreShares,
        uint256 settledCoreShares,
        uint256 settled18hCoreShares,
        uint256 tvlUsdX18,
        uint40 lastRotationAt,
        uint40 lastRegimeRotationAt,
        uint32 reEntryCooldown,
        VolOracleV4Lib.DualVolState memory vol
    ) public view returns (bool ok, string memory reason, int256 curNetAprBps, int256 tgtNetAprBps) {
        if (targetIdx > ETHBTC_BUNKER_INDEX || targetIdx == curIdx) {
            return (false, "Invalid target index", 0, 0);
        }
        EthBtcEval memory ev = evaluateEthBtcV4(
            ctx,
            vaults,
            curIdx,
            accountedCoreShares,
            settledCoreShares,
            settled18hCoreShares,
            tvlUsdX18,
            lastRotationAt,
            lastRegimeRotationAt,
            reEntryCooldown,
            vol
        );
        if (!ev.shouldRotate) return (false, ev.reason, ev.currentNetAprBps, ev.candidateNetAprs[targetIdx]);
        if (targetIdx != ev.bestTargetIndex) {
            return (false, "Suboptimal rotation target", ev.currentNetAprBps, ev.candidateNetAprs[targetIdx]);
        }
        return (true, "", ev.currentNetAprBps, ev.bestNetAprBps);
    }

    /*//////////////////////////////////////////////////////////////
              4-POOL + IDLE 100% USDC CASH SHELTER SCORING
              0: ETH CL50 | 1: ETH CL100 | 2: BTC CL50 | 3: BTC CL100 | 4: Idle USDC
    //////////////////////////////////////////////////////////////*/

    function evaluateUsdcV4(
        MetaVaultTelemetryLib.TelemetryCtx memory ctx,
        address[4] memory vaults,
        uint8 curIdx,
        uint256 accountedCoreShares,
        uint256 settledCoreShares,
        uint256 settled18hCoreShares,
        uint256 tvlUsdX18,
        uint40 lastRotationAt,
        uint40 lastRegimeRotationAt,
        uint32 reEntryCooldown,
        VolOracleV4Lib.DualVolState memory ethVol,
        VolOracleV4Lib.DualVolState memory btcVol
    ) public view returns (UsdcEval memory ev) {
        uint64 enterEthVar = VolOracleV4Lib.effectiveVarBps(ethVol); // max(fast, slow)
        uint64 enterBtcVar = VolOracleV4Lib.effectiveVarBps(btcVol); // max(fast, slow)
        bool inBunker = (curIdx == USDC_BUNKER_INDEX);

        for (uint8 i = 0; i < 4; ++i) {
            bool isCur = (!inBunker && i == curIdx && accountedCoreShares > 0);
            VolOracleV4Lib.CandidateScoreV4 memory sc = VolOracleV4Lib.scoreCandidateV4(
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
                    cvAddr: vaults[i],
                    evalUsdX18: tvlUsdX18,
                    isCurrent: isCur,
                    curCoreBal: isCur ? accountedCoreShares : 0,
                    excludePoolLiq: 0,
                    excludeStakedLiq: 0,
                    excludePoolLiq24h: 0,
                    excludeStakedLiq24h: 0
                })
            );
            ev.candidateReady[i] = _isSizeReady(vaults[i], tvlUsdX18) && (isCur || sc.healthy);
            int24 hw = ICoreVault(vaults[i]).strategyParams().halfWidthTicks;
            uint64 vEnter = i <= 1 ? enterEthVar : enterBtcVar;
            uint256 lvrEnter = VolOracleV4Lib.computeLvrBps(vEnter, hw);
            ev.candidateGrossAprs[i] = sc.bestGrossAprBps;
            ev.candidateAeroAprs[i] = sc.aeroAprBps;
            ev.candidateFeeAprs[i] = sc.feeAprBps;
            ev.candidateLvrBps[i] = lvrEnter;
            ev.candidateNetAprs[i] = int256(sc.bestGrossAprBps) - int256(lvrEnter);
            if (!inBunker && i == curIdx) {
                uint64 vExit = i <= 1 ? ethVol.fastEwmaVarBps : btcVol.fastEwmaVarBps;
                ev.activeExitLvrBps = VolOracleV4Lib.computeLvrBps(vExit, hw);
            }
        }
        ev.candidateReady[USDC_BUNKER_INDEX] = true;
        ev.currentGrossAprBps = ev.candidateGrossAprs[curIdx];
        ev.currentNetAprBps = ev.candidateNetAprs[curIdx];
        ev.bestNetAprBps = ev.currentNetAprBps;
        ev.bestTargetIndex = curIdx;

        settledCoreShares;
        settled18hCoreShares;

        (bool preOk, string memory preReason) = _checkBasePreconditions(ctx, inBunker ? address(0) : vaults[curIdx], tvlUsdX18);
        if (!preOk) {
            ev.reason = preReason;
            return ev;
        }

        uint256 elapsedAny = block.timestamp >= lastRotationAt ? block.timestamp - lastRotationAt : 0;
        uint256 elapsedRegime = block.timestamp >= lastRegimeRotationAt ? block.timestamp - lastRegimeRotationAt : 0;

        if (inBunker) {
            uint8 bestPool = 0;
            bool foundPool = false;
            int256 bestNet = type(int256).min;
            for (uint8 i = 0; i < 4; ++i) {
                if (!ev.candidateReady[i]) continue;
                int24 hw = ICoreVault(vaults[i]).strategyParams().halfWidthTicks;
                uint256 enterRatio = hw < 80 ? ULTRA_ENTER_RATIO_BPS : RE_ENTER_RATIO_BPS;
                if (_meetsRatio(ev.candidateGrossAprs[i], ev.candidateLvrBps[i], enterRatio)) {
                    if (!foundPool || ev.candidateNetAprs[i] > bestNet) {
                        foundPool = true;
                        bestPool = i;
                        bestNet = ev.candidateNetAprs[i];
                    }
                }
            }
            if (!foundPool) {
                ev.reason = "USDC Cash Shelter: no pool meets 1.3x APR/LVR";
                return ev;
            }
            if (elapsedRegime < reEntryCooldown) {
                ev.bestTargetIndex = bestPool;
                ev.bestNetAprBps = bestNet;
                ev.reason = "Bunker re-entry cooldown active";
                return ev;
            }
            ev.shouldRotate = true;
            ev.bestTargetIndex = bestPool;
            ev.bestNetAprBps = bestNet;
            ev.reason = "Entering Tight LP from USDC Cash Shelter";
            return ev;
        }

        // Active in pool 0..3: check best strictly qualifying pool upgrade (twin or cross-asset)
        // F-04 / V4-H03 / P3-1 Fix: separate bestReadyAdv vs bestBlockedAdv & wire DEAD_GAUGE_COOLDOWN (30m)!
        uint8 curGroup = curIdx <= 1 ? 1 : 2;
        uint256 reqAnyCd = _isStakedDeadGauge(vaults[curIdx], ctx.gaugeFactory) ? DEAD_GAUGE_COOLDOWN : TWIN_HOP_COOLDOWN;
        int256 bestReadyAdv = 0;
        int256 bestBlockedAdv = 0;
        string memory blockWhy = "Active USDC pool leads Net-of-LVR";

        for (uint8 i = 0; i < 4; ++i) {
            if (i == curIdx || !ev.candidateReady[i]) continue;
            bool sameGroup = ((i <= 1 ? 1 : 2) == curGroup);
            uint256 minRat = sameGroup ? TWIN_MIN_RATIO_BPS : CROSS_MIN_RATIO_BPS;
            int256 reqHurdle = sameGroup ? TWIN_HURDLE_NET_BPS : CROSS_HURDLE_NET_BPS;
            if (!_meetsRatio(ev.candidateGrossAprs[i], ev.candidateLvrBps[i], minRat)) continue;
            int256 diff = ev.candidateNetAprs[i] - ev.currentNetAprBps;
            if (diff < reqHurdle) continue;

            bool cdOk = sameGroup ? (elapsedAny >= reqAnyCd) : (elapsedRegime >= CROSS_HOP_COOLDOWN && elapsedAny >= reqAnyCd);
            if (cdOk && diff > bestReadyAdv) {
                bestReadyAdv = diff;
                ev.shouldRotate = true;
                ev.bestTargetIndex = i;
                ev.bestNetAprBps = ev.candidateNetAprs[i];
                ev.reason = sameGroup ? "Twin-pool Net-of-LVR hurdle met" : "Cross-asset Net-of-LVR hurdle met";
            } else if (!ev.shouldRotate && !cdOk && diff > bestBlockedAdv) {
                bestBlockedAdv = diff;
                ev.bestTargetIndex = i;
                ev.bestNetAprBps = ev.candidateNetAprs[i];
                blockWhy = sameGroup
                    ? (reqAnyCd == DEAD_GAUGE_COOLDOWN ? "Dead-gauge 30m cooldown active" : "Twin-pool 15m cooldown active")
                    : "Cross-asset 12h cooldown active";
            }
        }
        if (ev.shouldRotate) return ev;

        // Fast De-Risk into 100% Idle USDC Cash Shelter when active APR/LVR(fastEwmaVarBps ONLY) < 1.00x
        if (!_meetsRatio(ev.currentGrossAprBps, ev.activeExitLvrBps, DE_RISK_RATIO_BPS)) {
            if (elapsedRegime >= DE_RISK_COOLDOWN && elapsedAny >= DE_RISK_COOLDOWN) {
                ev.shouldRotate = true;
                ev.bestTargetIndex = USDC_BUNKER_INDEX;
                ev.bestNetAprBps = 0;
                ev.reason = "Fast de-risk to 100% USDC Cash Shelter (APR/LVR_fast < 1.0x)";
                return ev;
            }
            ev.bestTargetIndex = USDC_BUNKER_INDEX;
            ev.bestNetAprBps = 0;
            ev.reason = "Fast de-risk 1h cooldown active";
            return ev;
        }
        ev.reason = blockWhy;
    }

    function validateOptimalUsdcV4(
        MetaVaultTelemetryLib.TelemetryCtx memory ctx,
        address[4] memory vaults,
        uint8 curIdx,
        uint8 targetIdx,
        uint256 accountedCoreShares,
        uint256 settledCoreShares,
        uint256 settled18hCoreShares,
        uint256 tvlUsdX18,
        uint40 lastRotationAt,
        uint40 lastRegimeRotationAt,
        uint32 reEntryCooldown,
        VolOracleV4Lib.DualVolState memory ethVol,
        VolOracleV4Lib.DualVolState memory btcVol
    ) public view returns (bool ok, string memory reason, int256 curNetAprBps, int256 tgtNetAprBps) {
        if (targetIdx > USDC_BUNKER_INDEX || targetIdx == curIdx) {
            return (false, "Invalid target index", 0, 0);
        }
        UsdcEval memory ev = evaluateUsdcV4(
            ctx,
            vaults,
            curIdx,
            accountedCoreShares,
            settledCoreShares,
            settled18hCoreShares,
            tvlUsdX18,
            lastRotationAt,
            lastRegimeRotationAt,
            reEntryCooldown,
            ethVol,
            btcVol
        );
        if (!ev.shouldRotate) return (false, ev.reason, ev.currentNetAprBps, ev.candidateNetAprs[targetIdx]);
        if (targetIdx != ev.bestTargetIndex) {
            return (false, "Suboptimal rotation target", ev.currentNetAprBps, ev.candidateNetAprs[targetIdx]);
        }
        return (true, "", ev.currentNetAprBps, ev.bestNetAprBps);
    }

    /*//////////////////////////////////////////////////////////////
                              HELPERS
    //////////////////////////////////////////////////////////////*/

    function _isStakedDeadGauge(address curVault, address gaugeFactory) internal view returns (bool) {
        ICoreVault cv = ICoreVault(curVault);
        PositionState memory pos = cv.getPositionState();
        if (pos.yieldState != ActiveYieldState.AERO_EARNING || pos.mainTokenId == 0) return false;
        address gauge = cv.GAUGE();
        return TapeAnalyticsLib.isGaugeZeroCapOrInactive(gauge, gaugeFactory)
            && ICLGauge(gauge).stakedContains(curVault, pos.mainTokenId);
    }

    function _meetsRatio(uint256 grossAprBps, uint256 lvrBps, uint256 minRatioBps) internal pure returns (bool) {
        if (grossAprBps == 0) return false;
        if (lvrBps == 0) return true;
        return grossAprBps * 10_000 >= lvrBps * minRatioBps;
    }

    function _isSizeReady(address cv, uint256 tvlUsdX18) internal view returns (bool) {
        if (ICoreVault(cv).activeSupply() > 0) return true;
        // P10-3 Fix: $20 min TVL to seed unseeded 8-dec cbBTC CoreVaultV4 (7 * deadLiq ~42 sats <= 25 bps << 115 bps)
        return tvlUsdX18 >= 20e18;
    }

    function _checkBasePreconditions(
        MetaVaultTelemetryLib.TelemetryCtx memory ctx,
        address curVault,
        uint256 tvlUsdX18
    ) internal view returns (bool ok, string memory reason) {
        if (tvlUsdX18 < 1e17) return (false, "TVL below rotation minimum");
        if (curVault != address(0)) {
            (bool gaugeLocked,) = ICoreVault(curVault).isLockupActive();
            if (gaugeLocked) return (false, "Active gauge inside minStakeBlocks");
            if (ICoreVault(curVault).getPositionState().yieldState == ActiveYieldState.AERO_EARNING) {
                (uint256 pEth,,,) = MetaVaultTelemetryLib.tryReadPrices(ctx);
                if (OracleGuardLib.tryReadAeroPriceWithFallback(ctx.feedAero, ctx.aero, ctx.aeroWethPool, pEth) == 0) {
                    return (false, "AERO price unavailable");
                }
            }
        }
        return (true, "");
    }

    /// @notice Computes live TVL in USD (1e18), supporting BOTH active LP and Built-In Idle Bunker modes.
    function computeMetaTvlUsdX18(
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        address metaVault,
        address activeCore,
        uint256 accountedCoreShares,
        uint256 bunkerWeth,
        uint256 bunkerBtc,
        uint256 bunkerUsdc,
        bool includePendingAero
    ) public view returns (uint256) {
        (uint256 pEth, uint256 pBtc, uint256 pUsdc,) = MetaVaultTelemetryLib.tryReadPrices(tctx);
        if (pEth == 0 || pBtc == 0 || pUsdc == 0) return 0;
        if (activeCore == address(0)) {
            return Math.mulDiv(bunkerWeth, pEth, 1e18) + Math.mulDiv(bunkerBtc, pBtc, 1e8)
                + Math.mulDiv(bunkerUsdc, pUsdc, 1e6);
        }
        uint256 val = MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, activeCore, accountedCoreShares, pEth, pBtc, pUsdc);
        if (includePendingAero && accountedCoreShares > 0) {
            uint256 pAero = OracleGuardLib.tryReadAeroPriceWithFallback(tctx.feedAero, tctx.aero, tctx.aeroWethPool, pEth);
            if (pAero > 0) {
                uint256 totAero = ICoreVault(activeCore).pendingAero(metaVault) + IERC20(tctx.aero).balanceOf(metaVault);
                val += Math.mulDiv(totAero, pAero, 1e18);
            }
        }
        return val;
    }

    /// @notice P3-6 Fix: checks whether wallet AERO + carryover residuals exceed the pre-deposit sweep threshold
    ///         (ensures residuals are swept even in FEE_EARNING mode & before new deposits price against `preFullCore`).
    function shouldPreDepositCompound(
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        address metaVault,
        uint256 minAero,
        uint256 minUsdX18,
        uint256 resWeth,
        uint256 resBtc,
        uint256 resUsdc
    ) public view returns (bool) {
        (uint256 pEth, uint256 pBtc, uint256 pUsdc,) = MetaVaultTelemetryLib.tryReadPrices(tctx);
        uint256 resUsd = (pEth > 0 ? Math.mulDiv(resWeth, pEth, 1e18) : 0)
            + (pBtc > 0 ? Math.mulDiv(resBtc, pBtc, 1e8) : 0) + (pUsdc > 0 ? Math.mulDiv(resUsdc, pUsdc, 1e6) : 0);
        uint256 walletAero = IERC20(tctx.aero).balanceOf(metaVault);
        uint256 aeroUsd;
        if (walletAero >= minAero) {
            uint256 pAero = OracleGuardLib.tryReadAeroPriceWithFallback(tctx.feedAero, tctx.aero, tctx.aeroWethPool, pEth);
            if (pAero == 0) {
                if (walletAero >= 1e18) revert OracleGuardLib.StaleOrInvalidChainlinkFeed(tctx.feedAero.feed);
            } else {
                aeroUsd = Math.mulDiv(walletAero, pAero, 1e18);
            }
        }
        return aeroUsd + resUsd >= minUsdX18;
    }

    /// @notice P2-7 Fix: pokes uncollected NPM fees BEFORE quoting target token share so OOR single-sided
    ///         CoreVaultV4s with uncollected opposite-leg fees never deadlock MetaVault deposits/rotations/compounds!
    function tryPokeFees(address coreVault) public {
        try ICoreVault(coreVault).pokeFees() {} catch (bytes memory err) {
            _rethrowIfGasStarved(err);
        }
    }

    function tryConsolidate(address coreVault) public {
        try ICoreVault(coreVault).consolidateStaging() {} catch (bytes memory err) {
            if (err.length < 4 || bytes4(err) != CoreVaultLogicLib.ConsolidateNotEligible.selector) {
                if (err.length > 0) {
                    assembly ("memory-safe") {
                        revert(add(err, 32), mload(err))
                    }
                }
                revert MetaVaultTelemetryLib.RotationNotEligible("Insufficient gas for consolidate");
            }
        }
    }

    /// @notice Pokes uncollected fees first, then predicts exact tokenA USD weight (0..10_000 bps) for `coreVault.deposit()`.
    function prepareTargetTokenShareBps(
        address coreVault,
        address gaugeFactory,
        address tokenA,
        uint256 priceA,
        uint256 decA,
        uint256 priceB,
        uint256 decB
    ) public returns (uint256) {
        tryPokeFees(coreVault);
        return vaultTargetTokenShareBps(coreVault, gaugeFactory, tokenA, priceA, decA, priceB, decB);
    }

    /// @notice Predicts exact tokenA USD weight (0..10_000 bps) required by `coreVault.deposit()` at live `pool.slot0()`.
    function vaultTargetTokenShareBps(
        address coreVault,
        address gaugeFactory,
        address tokenA,
        uint256 priceA,
        uint256 decA,
        uint256 priceB,
        uint256 decB
    ) public view returns (uint256) {
        address pool = ICoreVault(coreVault).POOL();
        (uint160 spotSqrt, int24 spotTick,,,,) = ICLPool(pool).slot0();
        bool aIs0 = ICoreVault(coreVault).TOKEN0() == tokenA;
        uint256 v0;
        uint256 v1;
        if (AeroAdapterLib.willReseedTarget(coreVault, gaugeFactory)) {
            StrategyParams memory sp = ICoreVault(coreVault).strategyParams();
            (bool ok, int24 tw) = OracleGuardLib.tryConsultTwapTick(pool, sp.twapWindow);
            if (!ok) tw = spotTick;
            (int24 lo, int24 hi) = StrategyMathLib.computeTargetRange(
                tw, spotTick, ICoreVault(coreVault).TICK_SPACING(), sp.halfWidthTicks, sp.skewK
            );
            (v0, v1) = StrategyMathLib.getAmountsForLiquidity(spotSqrt, lo, hi, 1e15, true);
        } else {
            // P4-3 Fix: roundUp = true mirrors CoreVaultV4.deposit (computeSubBudgets) near tick boundaries!
            (v0, v1) = OracleGuardLib.underlyingAtSqrtPrice(coreVault, spotSqrt, true);
        }
        (uint256 aAmt, uint256 bAmt) = aIs0 ? (v0, v1) : (v1, v0);
        uint256 aUsd = Math.mulDiv(aAmt, priceA, decA);
        uint256 bUsd = Math.mulDiv(bAmt, priceB, decB);
        if (aUsd + bUsd == 0) return 5_000;
        uint256 bps = Math.mulDiv(aUsd, 10_000, aUsd + bUsd);
        // F-01 / V4-H01 Fix: never floor to 0 or round to 10_000 when both underlying legs are strictly non-zero!
        if (aAmt > 0 && bAmt > 0) {
            if (bps == 0) bps = 1;
            else if (bps >= 10_000) bps = 9_999;
        }
        return bps;
    }

    /// @notice F-03 / V4-H02 / P2-7 Fix: pokes fees first, then verifies clean-entry alignment with v4's 25% limit self-heal.
    function ensureTargetCleanForEntryV4(address coreVault) public {
        tryPokeFees(coreVault);
        if (!_isVaultDirtyV4(coreVault)) return;
        try ICoreVault(coreVault).rebalance(address(0), "") {} catch (bytes memory err) {
            _rethrowIfGasStarved(err);
        }
        if (_isVaultDirtyV4(coreVault)) {
            revert MetaVaultTelemetryLib.RotationNotEligible("Target vault excess non-base");
        }
    }

    function _rethrowIfGasStarved(bytes memory err) internal view {
        if (
            gasleft() < 250_000
                || (err.length >= 4 && bytes4(err) == AeroAdapterLib.InsufficientGasForGaugeTape.selector)
        ) {
            if (err.length > 0) {
                assembly ("memory-safe") {
                    revert(add(err, 32), mload(err))
                }
            }
            revert MetaVaultTelemetryLib.RotationNotEligible("Insufficient gas");
        }
    }

    function _isVaultDirtyV4(address coreVault) internal view returns (bool) {
        if (ICoreVault(coreVault).activeSupply() == 0) return false;
        (uint128 liqBase, uint128 liqLimit,,, uint128 idle0, uint128 idle1) = ICoreVault(coreVault).totalBuckets();
        if (idle0 == 0 && idle1 == 0 && liqLimit == 0) return false;
        PositionState memory pos = ICoreVault(coreVault).getPositionState();
        (uint160 sqrtP,,,,,) = ICLPool(ICoreVault(coreVault).POOL()).slot0();
        (uint256 baseV1, uint256 limV1, uint256 idleV1) = StrategyMathLib.computeBucketValues1(
            sqrtP, pos.baseLower, pos.baseUpper, liqBase, pos.limitLower, pos.limitUpper, liqLimit, idle0, idle1
        );
        if (idleV1 * 20 > baseV1) return true;
        return limV1 * 20 > baseV1;
    }

    /// @notice Picks deeper of two same-pair pools using min(spotLiquidity, 1h TWAP harmonic liquidity).
    function pickDeepestPool(address clFactory, address poolA, address poolB) public view returns (address) {
        if (poolB == address(0)) return poolA;
        uint128 lA = _twapLiq(clFactory, poolA);
        uint128 lB = _twapLiq(clFactory, poolB);
        return lB > lA ? poolB : poolA;
    }

    function _twapLiq(address clFactory, address pool) internal view returns (uint128) {
        (bool ok,,,, uint128 pLiq1h,) = TapeAnalyticsLib.observeNetPoolFeesAndLiq(clFactory, pool, 3_600);
        if (!ok || pLiq1h == 0) return 0;
        uint128 spotLiq = ICLPool(pool).liquidity();
        return spotLiq < pLiq1h ? spotLiq : pLiq1h;
    }
}
