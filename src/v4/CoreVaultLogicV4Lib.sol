// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICLFactory, ICLPool} from "../interfaces/IAeroCL.sol";
import {ICLPoolTape} from "../interfaces/IAeroGaugeAndTape.sol";
import {
    ActiveYieldState,
    AeroStreamState,
    FeedConfig,
    IVaultRebalanceCallback,
    OracleTier,
    PositionState,
    StrategyParams,
    YieldModeConfig
} from "../interfaces/IAeroALM.sol";

import {StrategyMathLib} from "../libraries/StrategyMathLib.sol";
import {OracleGuardLib} from "../libraries/OracleGuardLib.sol";
import {AeroAdapterLib} from "../libraries/AeroAdapterLib.sol";
import {TapeAnalyticsLib} from "../libraries/TapeAnalyticsLib.sol";
import {CoreVaultLogicLib} from "../libraries/CoreVaultLogicLib.sol";

/// @title CoreVaultLogicV4Lib
/// @notice Stateless linked external library for Freevert v4 `CoreVaultV4`:
///         1. Oracle-Anchored Zero-Swap Single-Sided Trailing (blocks push-and-place MEV & eliminates swap drag).
///         2. Optional 1-tick-spacing Straddle mode for coarse CL100 (1.0%) pools.
///         3. 80/20 Inventory Drift Cap (re-centers to 50/50 via Dutch auction if >80/20 persists >= `driftCapDuration`).
///         4. Full reuse of battle-tested v3 `CoreVaultLogicLib` streaming, yield-mode switching, and fee compounding.
library CoreVaultLogicV4Lib {
    using SafeERC20 for IERC20;

    uint16 internal constant DRIFT_HIGH_BPS = 8_000; // > 80% token0
    uint16 internal constant DRIFT_LOW_BPS = 2_000; // < 20% token0 (> 80% token1)

    bytes32 private constant EXPECTED_SWAP_POOL_SLOT =
        0x92a8e1961fb157be90fb2df5b40812d9b7e2063db37a57f2d61f849d4b7d9302;

    struct V4Config {
        bool singleSidedTrailing; // True on CL1/CL10/CL50 (and CL100 with straddleSingleTick=true)
        bool straddleSingleTick; // True ONLY on coarse CL100 so 1% tick grid stays in-range
        int24 trailDeadbandTicks; // Minimum ticks outside [baseLower, baseUpper] before trailing (e.g. 25t / 50t)
        uint32 driftCapDuration; // Seconds >80/20 before centering rebalance unlocks (e.g. 43200 = 12h; 0 = off)
    }

    struct DriftState {
        uint40 driftSince;
        int8 driftDir; // -1 = >80% token0, +1 = >80% token1, 0 = balanced
        int24 startMidTick; // Base range midpoint when drift clock was armed (prevents sustained-trend tape deadlock)
        uint40 driftAuctionStart; // Dedicated in-range drift-cap Dutch auction clock (isolated from OOR auction)
        int8 driftAuctionDir; // Direction locked when driftAuctionStart was armed
        uint48 oorRestakeNotBefore; // P5-1 Fix: blocks 0-cost OOR early-unstake -> syncYieldMode lockup-pinning DoS
        uint48 driftAuctionGraceUntil; // P10-1 Fix: distinguishes 460-block Drift-Cap auction grace from dead-emission early grace
    }

    struct RebalanceEval {
        bool ready;
        bool isDriftCap;
        bool isExcessNonBase;
        bool isSingleSided;
        bool isZeroSwap; // P5-2 Fix: prevents pokeOutOfRange from arming phantom Dutch auctions on $0-swap trails
        int8 oorSide;
        int24 spotTick;
        int24 twapTick;
        string reason;
    }

    error RebalanceNotReady(string reason);
    error RebalanceRangeInactive(int24 lower, int24 tick, int24 upper);
    error RebalanceInsufficientOut(uint256 receivedOut, uint256 minOut);
    error RebalanceDeadLiqBreach(uint128 newLiq, uint128 deadLiq);
    error UnauthorizedSwapCallback(address caller);
    error YieldSwitchNotEligible();

    /*//////////////////////////////////////////////////////////////
                    INVENTORY DRIFT TRACKING (80/20 CAP)
    //////////////////////////////////////////////////////////////*/

    /// @notice Computes token0 share of total vault USD value (0..10_000 bps) strictly using Chainlink USD feeds.
    function computeToken0WeightBps(
        CoreVaultLogicLib.VaultCtx memory ctx,
        PositionState storage pos,
        FeedConfig storage feed0,
        FeedConfig storage feed1
    ) public view returns (bool ok, uint16 token0Bps) {
        (bool ok0, uint256 p0) = OracleGuardLib.tryReadChainlinkPriceX18(feed0);
        (bool ok1, uint256 p1) = OracleGuardLib.tryReadChainlinkPriceX18(feed1);
        if (!ok0 || !ok1 || p0 == 0 || p1 == 0) return (false, 5_000);

        uint160 sqrtClX96 = OracleGuardLib.computeNormalizedSqrtPriceX96(
            p0 * (10 ** uint256(feed1.tokenDecimals)), p1 * (10 ** uint256(feed0.tokenDecimals))
        );
        uint128 liqBase = AeroAdapterLib.positionLiquidity(ctx.nft, pos.mainTokenId)
            + AeroAdapterLib.positionLiquidity(ctx.nft, pos.stagingTokenId);
        uint128 liqLim = AeroAdapterLib.positionLiquidity(ctx.nft, pos.limitTokenId);

        (uint256 b0, uint256 b1) = liqBase > 0 && pos.baseLower < pos.baseUpper
            ? StrategyMathLib.getAmountsForLiquidity(sqrtClX96, pos.baseLower, pos.baseUpper, liqBase, false)
            : (0, 0);
        (uint256 l0, uint256 l1) = liqLim > 0 && pos.limitLower < pos.limitUpper
            ? StrategyMathLib.getAmountsForLiquidity(sqrtClX96, pos.limitLower, pos.limitUpper, liqLim, false)
            : (0, 0);

        uint256 usd0 = Math.mulDiv(b0 + l0 + uint256(pos.idle0), p0, 10 ** uint256(feed0.tokenDecimals));
        uint256 usd1 = Math.mulDiv(b1 + l1 + uint256(pos.idle1), p1, 10 ** uint256(feed1.tokenDecimals));
        uint256 tot = usd0 + usd1;
        if (tot == 0) return (false, 5_000);
        return (true, uint16(Math.mulDiv(usd0, 10_000, tot)));
    }

    function updateDriftState(
        CoreVaultLogicLib.VaultCtx memory ctx,
        PositionState storage pos,
        DriftState storage drift,
        V4Config storage v4,
        FeedConfig storage feed0,
        FeedConfig storage feed1
    ) public returns (int8 dir, uint40 since) {
        if (v4.driftCapDuration == 0) return (0, 0);
        (bool ok, uint16 t0Bps) = computeToken0WeightBps(ctx, pos, feed0, feed1);
        if (!ok) return (drift.driftDir, drift.driftSince);

        int8 curDir = t0Bps > DRIFT_HIGH_BPS ? int8(-1) : (t0Bps < DRIFT_LOW_BPS ? int8(1) : int8(0));
        if (curDir == 0) {
            drift.driftDir = 0;
            drift.driftSince = 0;
            drift.startMidTick = 0;
            drift.driftAuctionStart = 0;
            drift.driftAuctionDir = 0;
        } else if (drift.driftDir != curDir || drift.driftSince == 0) {
            drift.driftDir = curDir;
            drift.driftSince = uint40(block.timestamp);
            drift.startMidTick = int24((int256(pos.baseLower) + int256(pos.baseUpper)) / 2);
            drift.driftAuctionStart = 0;
            drift.driftAuctionDir = 0;
        }
        return (drift.driftDir, drift.driftSince);
    }

    /*//////////////////////////////////////////////////////////////
                    v4 REBALANCE ELIGIBILITY & EXECUTION
    //////////////////////////////////////////////////////////////*/

    function checkCanRebalanceV4(
        CoreVaultLogicLib.VaultCtx memory ctx,
        PositionState storage pos,
        DriftState storage drift,
        StrategyParams storage params,
        V4Config storage v4,
        FeedConfig storage feed0,
        FeedConfig storage feed1,
        uint256 supply,
        uint256 actSup
    ) public view returns (RebalanceEval memory ev) {
        if (supply == 0) {
            ev.reason = "UNSEEDED";
            return ev;
        }
        if (actSup == 0) {
            ev.reason = "NO_ACTIVE_SUPPLY";
            return ev;
        }

        bool excessIdle;
        bool excessLim;
        if (pos.idle0 > 0 || pos.idle1 > 0 || pos.limitTokenId != 0) {
            (uint160 sqrtP,,,,,) = ICLPool(ctx.pool).slot0();
            uint128 lb = AeroAdapterLib.positionLiquidity(ctx.nft, pos.mainTokenId)
                + AeroAdapterLib.positionLiquidity(ctx.nft, pos.stagingTokenId);
            uint128 ll = AeroAdapterLib.positionLiquidity(ctx.nft, pos.limitTokenId);
            (uint256 baseV1, uint256 limV1, uint256 idleV1) = StrategyMathLib.computeBucketValues1(
                sqrtP, pos.baseLower, pos.baseUpper, lb, pos.limitLower, pos.limitUpper, ll, pos.idle0, pos.idle1
            );
            excessIdle = idleV1 * 20 > baseV1;
            // P6-3 Fix: align excessLim strictly to StrategyMathLib.checkDepositAntiAmplification (* 20 = 5% of base)
            // so zero unhealable limitTokenId dead zone can ever exist on cbBTC vaults!
            excessLim = limV1 * 20 > baseV1;
        }

        if (excessIdle) {
            if (block.timestamp <= pos.lastRebalanceAt) {
                ev.reason = "COOLDOWN_ACTIVE";
                return ev;
            }
        } else if (block.timestamp < uint256(pos.lastRebalanceAt) + params.cooldown) {
            ev.reason = "COOLDOWN_ACTIVE";
            return ev;
        }

        (, bool locked,) =
            AeroAdapterLib.checkLockupStatus(address(this), ctx.gauge, ctx.gaugeFactory, pos.mainTokenId);
        if (locked) {
            ev.reason = "MIN_STAKE_BLOCKS_ACTIVE";
            return ev;
        }

        (bool fair, int24 spotTick, int24 twapTick, string memory oracleReason) = OracleGuardLib.checkOracleFairness(
            ctx.pool,
            ctx.oracleTier,
            params.twapWindow,
            params.maxDeviationTicks,
            feed0,
            feed1,
            ctx.sequencerFeed
        );
        if (!fair) {
            ev.reason = oracleReason;
            return ev;
        }
        if (!OracleGuardLib.checkRebalanceTwap5m(ctx.pool, spotTick, 15)) {
            ev.reason = "SPOT_TWAP5M_DEVIATION";
            return ev;
        }

        ev.spotTick = spotTick;
        ev.twapTick = twapTick;

        // 1. Check 80/20 Inventory Drift Cap (protects 86% LLTV Morpho borrowers against persistent single-sided drift)
        if (v4.driftCapDuration > 0 && drift.driftDir != 0 && drift.driftSince > 0) {
            (bool okW, uint16 t0Bps) = computeToken0WeightBps(ctx, pos, feed0, feed1);
            int8 liveDir = okW ? (t0Bps > DRIFT_HIGH_BPS ? int8(-1) : (t0Bps < DRIFT_LOW_BPS ? int8(1) : int8(0))) : int8(0);
            if (
                liveDir == drift.driftDir && block.timestamp >= uint256(drift.driftSince) + v4.driftCapDuration
                    && block.timestamp >= uint256(pos.lastRebalanceAt) + params.cooldown
                    && _checkDriftMidpointTape(
                        ctx.clFactory,
                        ctx.pool,
                        pos.baseLower,
                        pos.baseUpper,
                        drift.startMidTick,
                        drift.driftDir,
                        v4.driftCapDuration
                    )
            ) {
                ev.ready = true;
                ev.isDriftCap = true;
                ev.isExcessNonBase = (excessIdle || excessLim);
                return ev;
            }
        }

        // 2. Check excess idle / limit self-heal
        if (excessIdle || excessLim) {
            ev.ready = true;
            ev.isExcessNonBase = true;
            return ev;
        }

        // 3. Check single-sided trailing (v4) vs symmetric TWAP out-of-range (v3)
        if (v4.singleSidedTrailing) {
            int8 side = spotTick < pos.baseLower ? int8(-1) : (spotTick >= pos.baseUpper ? int8(1) : int8(0));
            if (side == 0) {
                ev.reason = "SPOT_IN_RANGE";
                return ev;
            }
            int24 dist = side == -1 ? (pos.baseLower - spotTick) : (spotTick - pos.baseUpper);
            if (dist < v4.trailDeadbandTicks) {
                ev.reason = "WITHIN_TRAIL_DEADBAND";
                return ev;
            }
            // P7-1 Fix: enforce deadband & straddle range on BOTH spotTick and 5m TWAP (blocks 2-tick flash-nudge auction pre-arming!)
            (bool ok5m, int24 twap5m) = OracleGuardLib.tryConsultTwapTick(ctx.pool, 300);
            if (ok5m) {
                int8 twapSide = twap5m < pos.baseLower ? int8(-1) : (twap5m >= pos.baseUpper ? int8(1) : int8(0));
                int24 twapDist = twapSide == -1 ? (pos.baseLower - twap5m) : (twap5m - pos.baseUpper);
                if (twapSide != side || twapDist < v4.trailDeadbandTicks) {
                    ev.reason = "WITHIN_TRAIL_DEADBAND";
                    return ev;
                }
            }
            // F-05 / V4-M01 Fix: require oracle-anchored target range to strictly move closer to spotTick
            // (eliminates 15m no-op lockup-reset griefing & backwards trailing on lagging Chainlink feeds)
            int24 clTick = _readChainlinkTick(feed0, feed1, twapTick);
            (int24 candLo, int24 candHi) = computeOracleAnchoredSingleSidedRange(
                spotTick, twapTick, clTick, ctx.tickSpacing, params.halfWidthTicks, side, v4.straddleSingleTick
            );
            bool progresses = side < 0 ? (candLo < pos.baseLower) : (candHi > pos.baseUpper);
            if (!progresses) {
                ev.reason = "ANCHOR_NO_PROGRESS";
                return ev;
            }
            // P2-1 / P7-1 Fix: ensure straddleSingleTick readiness matches executeRebalanceV4 in-range invariant on BOTH spot & twap5m!
            if (
                v4.straddleSingleTick
                    && (spotTick < candLo || spotTick >= candHi || (ok5m && (twap5m < candLo || twap5m >= candHi)))
            ) {
                ev.reason = "STRADDLE_ANCHOR_OOR";
                return ev;
            }
            ev.ready = true;
            ev.isSingleSided = true;
            ev.isZeroSwap = _wouldUseZeroSwap(ctx, pos, candLo, candHi);
            ev.oorSide = side;
            return ev;
        }

        if (twapTick >= pos.baseLower && twapTick < pos.baseUpper) {
            ev.reason = "TWAP_IN_RANGE";
            return ev;
        }

        if (params.crashDelay > 0 && params.crashVelocityTicks > 0) {
            int8 oorSide = twapTick < pos.baseLower ? int8(-1) : int8(1);
            if (
                TapeAnalyticsLib.isCrashDelayBlocking(
                    ctx.clFactory,
                    ctx.pool,
                    pos.baseLower,
                    pos.baseUpper,
                    pos.outOfRangeSide,
                    pos.outOfRangeSince,
                    pos.lastRebalanceAt,
                    params.crashDelay,
                    params.crashVelocityTicks,
                    twapTick,
                    oorSide
                )
            ) {
                ev.reason = "CRASH_DELAY_ACTIVE";
                return ev;
            }
        }

        ev.ready = true;
        ev.oorSide = twapTick < pos.baseLower ? int8(-1) : int8(1);
    }

    /// @notice Computes Oracle-Anchored single-sided `[newLower, newUpper]` immune to push-and-place attacks.
    /// @dev Below (`oorSide == -1`, holding token0): anchors `newLower >= max(spot, twap, clTick)` so an attacker
    ///      cannot flash-push spot down to force the vault to offer cheap token0 below fair value.
    ///      Above (`oorSide == +1`, holding token1): anchors `newUpper <= min(spot, twap, clTick)` so an attacker
    ///      cannot flash-push spot up to force the vault to bid expensive token0 above fair value.
    function computeOracleAnchoredSingleSidedRange(
        int24 spotTick,
        int24 twapTick,
        int24 clTick,
        int24 tickSpacing,
        int24 halfWidthTicks,
        int8 oorSide,
        bool straddleSingleTick
    ) public pure returns (int24 newLower, int24 newUpper) {
        int24 fullWidth = 2 * halfWidthTicks;
        int24 minAligned = (StrategyMathLib.floorDiv(StrategyMathLib.MIN_TICK, tickSpacing) + 1) * tickSpacing;
        int24 maxAligned = StrategyMathLib.floorDiv(StrategyMathLib.MAX_TICK, tickSpacing) * tickSpacing;

        if (oorSide < 0) {
            int24 anchor = spotTick > twapTick ? spotTick : twapTick;
            if (clTick > anchor) anchor = clTick;
            int24 baseGrid = StrategyMathLib.floorDiv(anchor, tickSpacing) * tickSpacing;
            newLower = straddleSingleTick ? baseGrid : baseGrid + tickSpacing;
            // Ensure strictly single-sided above spotTick when !straddleSingleTick
            if (!straddleSingleTick && newLower <= spotTick) {
                newLower = (StrategyMathLib.floorDiv(spotTick, tickSpacing) + 1) * tickSpacing;
            }
            newUpper = newLower + fullWidth;
            if (newUpper > maxAligned) {
                newUpper = maxAligned;
                newLower = maxAligned - fullWidth;
            }
        } else {
            int24 anchor = spotTick < twapTick ? spotTick : twapTick;
            if (clTick < anchor) anchor = clTick;
            int24 baseGrid = StrategyMathLib.floorDiv(anchor, tickSpacing) * tickSpacing;
            newUpper = straddleSingleTick ? baseGrid + tickSpacing : baseGrid;
            // Ensure strictly single-sided below spotTick when !straddleSingleTick (Aerodrome in-range: tLo <= tick < tHi)
            if (!straddleSingleTick && newUpper > spotTick) {
                newUpper = StrategyMathLib.floorDiv(spotTick, tickSpacing) * tickSpacing;
            }
            newLower = newUpper - fullWidth;
            if (newLower < minAligned) {
                newLower = minAligned;
                newUpper = minAligned + fullWidth;
            }
        }
    }

    function executeRebalanceV4(
        CoreVaultLogicLib.VaultCtx memory ctx,
        PositionState storage pos,
        AeroStreamState storage aeroStream,
        DriftState storage drift,
        StrategyParams storage params,
        V4Config storage v4,
        FeedConfig storage feed0,
        FeedConfig storage feed1,
        uint256 supply,
        uint256 actSup,
        address solver,
        bytes calldata solverData
    ) public returns (CoreVaultLogicLib.RebalanceResult memory res) {
        RebalanceEval memory ev =
            checkCanRebalanceV4(ctx, pos, drift, params, v4, feed0, feed1, supply, actSup);
        if (!ev.ready) revert RebalanceNotReady(ev.reason);

        (uint160 preSwapSqrt, int24 preSwapTick,,,,) = ICLPool(ctx.pool).slot0();
        uint128 prevComp = AeroAdapterLib.lockedCompLiqRemaining(aeroStream);
        uint256 oldCompUnitVal = prevComp > 0
            ? StrategyMathLib.computeLiqVal1(preSwapSqrt, pos.baseLower, pos.baseUpper, 1e15)
            : 0;

        // 1. Unwind all existing positions and settle mature AERO
        uint256 work0;
        uint256 work1;
        {
            (uint256 w0, uint256 w1, uint256 aeroDelta, bool stillLocked, bool settledAero) =
                AeroAdapterLib.unwindPositionsForRebalance(
                    ctx.nft, ctx.gauge, ctx.gaugeFactory, ctx.aero, ctx.token0, ctx.token1, pos
                );
            work0 = w0;
            work1 = w1;
            if (settledAero) {
                CoreVaultLogicLib.settlePostClaim(aeroStream, actSup, aeroDelta, stillLocked);
            }
        }

        // 2. Determine target range & whether this is a Zero-Swap Single-Sided trail
        bool zeroSwapMode = false;
        if (ev.isSingleSided) {
            int24 clTick = _readChainlinkTick(feed0, feed1, ev.twapTick);
            (res.newLower, res.newUpper) = computeOracleAnchoredSingleSidedRange(
                preSwapTick,
                ev.twapTick,
                clTick,
                ctx.tickSpacing,
                params.halfWidthTicks,
                ev.oorSide,
                v4.straddleSingleTick
            );
            // Verify pure single-sided (or exact-boundary straddle) mint has >= 1_000 liquidity AND consumes >= 96%
            // of total working value without swapping (residual <= 4% of total = <= 4.17% of base < 5% excessLim!).
            {
                uint128 estSingle =
                    StrategyMathLib.getLiquidityForAmounts(preSwapSqrt, res.newLower, res.newUpper, work0, work1);
                if (estSingle >= 1_000) {
                    (uint256 estUsed0, uint256 estUsed1) =
                        StrategyMathLib.getAmountsForLiquidity(preSwapSqrt, res.newLower, res.newUpper, estSingle, false);
                    uint256 usedVal1 = StrategyMathLib.quote0To1(estUsed0, preSwapSqrt) + estUsed1;
                    uint256 totVal1 = StrategyMathLib.quote0To1(work0, preSwapSqrt) + work1;
                    if (totVal1 > 0 && usedVal1 * 100 >= totVal1 * 96) {
                        zeroSwapMode = true;
                    }
                }
            }
        }

        if (!zeroSwapMode) {
            // Symmetric / Straddle / Drift-Cap / Excess-Idle rebalance with Dutch auction swap guard
            if (!ev.isSingleSided) {
                (res.newLower, res.newUpper) = StrategyMathLib.computeTargetRange(
                    ev.twapTick, preSwapTick, ctx.tickSpacing, params.halfWidthTicks, params.skewK
                );
                if (preSwapTick <= res.newLower || preSwapTick >= res.newUpper) {
                    revert RebalanceRangeInactive(res.newLower, preSwapTick, res.newUpper);
                }
            }

            uint16 slippageBps = _effectiveSlippageBps(ctx, pos, drift, params, ev, solver);
            uint24 poolFeePips = ICLPool(ctx.pool).fee();
            bool zeroForOne;
            (zeroForOne, res.swapAmountIn) = StrategyMathLib.computeRebalanceSwap(
                work0, work1, preSwapSqrt, res.newLower, res.newUpper, params.maxSwapBps, poolFeePips
            );
            if (res.swapAmountIn > 0) {
                uint256 refOut = OracleGuardLib.computeDirectedReferenceOut(
                    ctx.pool, ctx.oracleTier, zeroForOne, res.swapAmountIn, preSwapSqrt, feed0, feed1, ctx.sequencerFeed
                );
                uint256 minOut = Math.mulDiv(refOut, 10_000 - uint256(slippageBps), 10_000);
                res.swapAmountOut = _executeRebalanceSwap(ctx, solver, solverData, zeroForOne, res.swapAmountIn, minOut);
                if (zeroForOne) {
                    work0 -= res.swapAmountIn;
                    work1 += res.swapAmountOut;
                } else {
                    work1 -= res.swapAmountIn;
                    work0 += res.swapAmountOut;
                }
            }

            // Post-swap oracle & range verification
            (bool postFair, int24 postSwapTick,, string memory postReason) = OracleGuardLib.checkOracleFairness(
                ctx.pool, ctx.oracleTier, params.twapWindow, params.maxDeviationTicks, feed0, feed1, ctx.sequencerFeed
            );
            if (!postFair) revert RebalanceNotReady(postReason);
            if (solver != address(0)) {
                if (OracleGuardLib.absTickDiff(postSwapTick, preSwapTick) > 2) {
                    revert RebalanceNotReady("SOLVER_TICK_SHIFT");
                }
            } else if (!OracleGuardLib.checkRebalanceTwap5m(ctx.pool, postSwapTick, params.maxDeviationTicks)) {
                revert RebalanceNotReady("POST_TWAP5M_DEVIATION");
            }
            if (
                (!ev.isSingleSided && (postSwapTick <= res.newLower || postSwapTick >= res.newUpper))
                    || (v4.straddleSingleTick && (postSwapTick < res.newLower || postSwapTick >= res.newUpper))
            ) {
                revert RebalanceRangeInactive(res.newLower, postSwapTick, res.newUpper);
            }
        }

        // 3. Mint new mainTokenId & place any single-sided residual into limitTokenId
        (uint176 newMainId, uint128 mintedLiq, uint256 used0, uint256 used1) = AeroAdapterLib.mintPosition(
            ctx.nft, ctx.token0, ctx.token1, ctx.tickSpacing, res.newLower, res.newUpper, work0, work1
        );
        if (mintedLiq < 1_000) revert RebalanceDeadLiqBreach(mintedLiq, 1_000);
        res.newLiqBase = mintedLiq;

        (uint160 postSqrt, int24 curTick,,,,) = ICLPool(ctx.pool).slot0();
        if (prevComp > 0) {
            uint256 newCompUnitVal = StrategyMathLib.computeLiqVal1(postSqrt, res.newLower, res.newUpper, 1e15);
            AeroAdapterLib.scaleLockedCompLiq(aeroStream, prevComp, oldCompUnitVal, newCompUnitVal, mintedLiq);
        }

        work0 -= used0;
        work1 -= used1;
        pos.mainTokenId = newMainId;
        pos.baseLower = res.newLower;
        pos.baseUpper = res.newUpper;

        res.newLiqLimit = AeroAdapterLib.placeResidualLimit(
            ctx.pool, ctx.nft, ctx.token0, ctx.token1, ctx.tickSpacing, pos, curTick, work0, work1
        );

        // 4. Stake mainTokenId if AERO_EARNING (Slipstream CLGauge supports staking adjacent single-sided ranges so
        //    emissions stream the exact block spot ticks back inside!)
        bool gaugeDead = TapeAnalyticsLib.isGaugeZeroCapOrInactive(ctx.gauge, ctx.gaugeFactory);
        if (params.yieldMode == YieldModeConfig.AUTO && gaugeDead) {
            pos.yieldState = ActiveYieldState.FEE_EARNING;
        }
        if (
            pos.yieldState == ActiveYieldState.AERO_EARNING && ctx.gauge != address(0) && !gaugeDead
                && !TapeAnalyticsLib.isFeeSwitchStaged(pos, ctx.gauge, ctx.gaugeFactory)
        ) {
            AeroAdapterLib.mergeStagingAndStakeMain(
                ctx.nft, ctx.gauge, ctx.gaugeFactory, ctx.token0, ctx.token1, ctx.tickSpacing, pos, postSqrt
            );
            _resetLockupEpoch(aeroStream);
        }

        pos.outOfRangeSide = 0;
        pos.outOfRangeSince = 0;
        pos.rebalanceAuctionStart = 0;
        pos.restakeGraceUntilBlock = 0;
        pos.lastRebalanceAt = uint40(block.timestamp);
        drift.driftAuctionStart = 0;
        drift.driftAuctionDir = 0;
        drift.oorRestakeNotBefore = 0;
        drift.driftAuctionGraceUntil = 0;

        if (ev.isDriftCap || ev.isExcessNonBase) {
            drift.driftDir = 0;
            drift.driftSince = 0;
            drift.startMidTick = 0;
        } else {
            updateDriftState(ctx, pos, drift, v4, feed0, feed1);
        }
    }

    /// @notice v4-aware yield sync: allows restaking single-sided adjacent NFTs on `singleSidedTrailing` vaults
    ///         while enforcing `drift.oorRestakeNotBefore` & deadband guards to block 0-cost OOR lockup-pinning DoS.
    function executeSyncYieldModeV4(
        CoreVaultLogicLib.VaultCtx memory ctx,
        PositionState storage pos,
        AeroStreamState storage aeroStream,
        DriftState storage drift,
        StrategyParams storage params,
        V4Config storage v4,
        uint256 actSup
    ) public returns (ActiveYieldState oldState, ActiveYieldState newState) {
        if (!v4.singleSidedTrailing) {
            return CoreVaultLogicLib.executeSyncYieldMode(ctx, pos, aeroStream, params, actSup);
        }
        bool gaugeDead = TapeAnalyticsLib.isGaugeZeroCapOrInactive(ctx.gauge, ctx.gaugeFactory);
        if (gaugeDead && pos.yieldState == ActiveYieldState.AERO_EARNING) {
            return CoreVaultLogicLib.executeSyncYieldMode(ctx, pos, aeroStream, params, actSup);
        }
        if (pos.yieldState == ActiveYieldState.AERO_EARNING && ctx.gauge != address(0) && pos.mainTokenId != 0 && !gaugeDead) {
            (bool isStaked,,) =
                AeroAdapterLib.checkLockupStatus(address(this), ctx.gauge, ctx.gaugeFactory, pos.mainTokenId);
            (uint160 curSqrt, int24 curTick,,,,) = ICLPool(ctx.pool).slot0();
            (bool ok5m, int24 twap5m) = OracleGuardLib.tryConsultTwapTick(ctx.pool, 300);
            bool spotInRange = curTick >= pos.baseLower && curTick < pos.baseUpper;
            bool twapInRange = !ok5m || (twap5m >= pos.baseLower && twap5m < pos.baseUpper);
            bool bothInRange = spotInRange && twapInRange;
            if (!bothInRange) {
                // P5-1 / P6-1 Fix: require BOTH spot & 5m TWAP in-range to bypass OOR guards (blocks 1-tx flash-swap
                // bypass of oorRestakeNotBefore & trailDeadbandTicks, and enforces deadband on BOTH spot & twap5m!).
                if (block.number < drift.oorRestakeNotBefore) revert YieldSwitchNotEligible();
                if (v4.trailDeadbandTicks == 0) revert YieldSwitchNotEligible();
                if (!spotInRange) {
                    int24 spotOorDist = curTick < pos.baseLower ? (pos.baseLower - curTick) : (curTick - pos.baseUpper);
                    if (spotOorDist >= v4.trailDeadbandTicks) revert YieldSwitchNotEligible();
                }
                if (ok5m && !twapInRange) {
                    int24 twapOorDist = twap5m < pos.baseLower ? (pos.baseLower - twap5m) : (twap5m - pos.baseUpper);
                    if (twapOorDist >= v4.trailDeadbandTicks) revert YieldSwitchNotEligible();
                }
            }
            if (ok5m && OracleGuardLib.absTickDiff(curTick, twap5m) > params.maxDeviationTicks) {
                revert YieldSwitchNotEligible();
            }
            int24 margin = v4.trailDeadbandTicks + ctx.tickSpacing + params.maxDeviationTicks;
            int256 loRaw = int256(pos.baseLower) - int256(margin);
            int256 hiRaw = int256(pos.baseUpper) + int256(margin);
            int24 loGuard = loRaw < int256(StrategyMathLib.MIN_TICK) ? StrategyMathLib.MIN_TICK : int24(loRaw);
            int24 hiGuard = hiRaw > int256(StrategyMathLib.MAX_TICK) ? StrategyMathLib.MAX_TICK : int24(hiRaw);
            bool nearRange = curTick >= loGuard && curTick < hiGuard;
            bool twapNearRange = !ok5m || (twap5m >= loGuard && twap5m < hiGuard);
            if (
                actSup > 0 && !isStaked && nearRange && twapNearRange && block.number >= pos.restakeGraceUntilBlock
                    && !TapeAnalyticsLib.isFeeSwitchStaged(pos, ctx.gauge, ctx.gaugeFactory)
            ) {
                AeroAdapterLib.mergeStagingAndStakeMain(
                    ctx.nft, ctx.gauge, ctx.gaugeFactory, ctx.token0, ctx.token1, ctx.tickSpacing, pos, curSqrt
                );
                _resetLockupEpoch(aeroStream);
                return (pos.yieldState, pos.yieldState);
            }
        }
        revert YieldSwitchNotEligible();
    }

    /// @notice P7-1 / P11-2 Fix: unified flash-proof check for BOTH OOR (`isDrift == false`) and Drift-Cap
    ///         (`isDrift == true`) Dutch auctions so `pokeOutOfRange()` / `pokeDrift()` reset silently aging auctions!
    function shouldResetAuctionV4(
        CoreVaultLogicLib.VaultCtx memory ctx,
        PositionState storage pos,
        DriftState storage drift,
        StrategyParams storage params,
        V4Config storage v4,
        FeedConfig storage feed0,
        FeedConfig storage feed1,
        bool isDrift
    ) public view returns (bool) {
        if (isDrift) {
            if (drift.driftAuctionStart == 0) return false;
            if (
                v4.driftCapDuration == 0 || drift.driftDir == 0 || drift.driftSince == 0
                    || block.timestamp < uint256(pos.lastRebalanceAt) + params.cooldown
                    || block.timestamp < uint256(drift.driftSince) + v4.driftCapDuration
            ) {
                return true;
            }
        } else if (pos.rebalanceAuctionStart == 0) {
            return false;
        }

        (bool ok5m, int24 twap5m) = OracleGuardLib.tryConsultTwapTick(ctx.pool, 300);
        if (!ok5m) return true;
        (bool okM, int24 twM) = OracleGuardLib.tryConsultTwapTick(ctx.pool, params.twapWindow);
        if (!okM || OracleGuardLib.absTickDiff(twap5m, twM) > params.maxDeviationTicks) return true;

        int24 clT = twM;
        if (ctx.oracleTier == OracleTier.TIER_1_DUAL_ORACLE) {
            if (!OracleGuardLib.tryVerifySequencerUp(ctx.sequencerFeed)) return true;
            bool okCl;
            (okCl, clT) = _tryReadChainlinkTick(feed0, feed1);
            if (!okCl || OracleGuardLib.absTickDiff(twap5m, clT) > 100) return true;
        } else {
            (bool ok2h, int24 tw2h) = OracleGuardLib.tryConsultTwapTick(ctx.pool, 7_200);
            if (!ok2h || OracleGuardLib.absTickDiff(twM, tw2h) > 150) return true;
        }

        if (isDrift) {
            return !_checkDriftMidpointTape(
                ctx.clFactory,
                ctx.pool,
                pos.baseLower,
                pos.baseUpper,
                drift.startMidTick,
                drift.driftDir,
                v4.driftCapDuration
            );
        }
        if (!v4.singleSidedTrailing || pos.outOfRangeSide == 0) return false;
        int8 twapSide = twap5m < pos.baseLower ? int8(-1) : (twap5m >= pos.baseUpper ? int8(1) : int8(0));
        int24 twapDist = twapSide == -1 ? (pos.baseLower - twap5m) : (twap5m - pos.baseUpper);
        if (twapSide != pos.outOfRangeSide || twapDist < v4.trailDeadbandTicks) return true;
        (int24 tLo, int24 tHi) = computeOracleAnchoredSingleSidedRange(
            twap5m, twM, clT, ctx.tickSpacing, params.halfWidthTicks, pos.outOfRangeSide, v4.straddleSingleTick
        );
        bool progresses = pos.outOfRangeSide < 0 ? (tLo < pos.baseLower) : (tHi > pos.baseUpper);
        if (!progresses) return true;
        return v4.straddleSingleTick && (twap5m < tLo || twap5m >= tHi);
    }

    /// @notice Monotonic 0-bps-start Dutch auction slippage with strictly isolated OOR vs Drift-Cap auction clocks.
    function computeAuctionSlippageV4(
        address pool,
        PositionState storage pos,
        DriftState storage drift,
        StrategyParams storage params
    ) public view returns (uint16 slippageBps, uint256 elapsedAuctionSec) {
        (uint16 dSlip, uint256 dElap) = _driftAuctionSlippage(drift, params);
        if (dElap > 0) return (dSlip, dElap);
        return _oorAuctionSlippage(pool, pos, params);
    }

    function _auctionRamp(uint40 startTs, uint16 maxSlippageBps) internal view returns (uint16, uint256) {
        if (startTs == 0 || block.timestamp <= startTs) return (0, 0);
        uint256 elapsed = block.timestamp - startTs;
        if (elapsed > CoreVaultLogicLib.AUCTION_EXPIRY) return (0, 0);
        uint16 slip = elapsed >= CoreVaultLogicLib.AUCTION_DURATION
            ? maxSlippageBps
            : uint16(Math.mulDiv(maxSlippageBps, elapsed, CoreVaultLogicLib.AUCTION_DURATION));
        return (slip, elapsed);
    }

    function _oorAuctionSlippage(address pool, PositionState storage pos, StrategyParams storage params)
        internal
        view
        returns (uint16, uint256)
    {
        if (pos.outOfRangeSide == 0 || pos.rebalanceAuctionStart == 0) return (0, 0);
        (, int24 spotTick,,,,) = ICLPool(pool).slot0();
        int8 currentSide = spotTick < pos.baseLower ? int8(-1) : (spotTick >= pos.baseUpper ? int8(1) : int8(0));
        if (currentSide != pos.outOfRangeSide) return (0, 0);
        return _auctionRamp(pos.rebalanceAuctionStart, params.maxSlippageBps);
    }

    function _driftAuctionSlippage(DriftState storage drift, StrategyParams storage params)
        internal
        view
        returns (uint16, uint256)
    {
        if (drift.driftDir == 0 || drift.driftAuctionDir != drift.driftDir || drift.driftAuctionStart == 0) {
            return (0, 0);
        }
        return _auctionRamp(drift.driftAuctionStart, params.maxSlippageBps);
    }

    function _effectiveSlippageBps(
        CoreVaultLogicLib.VaultCtx memory ctx,
        PositionState storage pos,
        DriftState storage drift,
        StrategyParams storage params,
        RebalanceEval memory ev,
        address solver
    ) internal view returns (uint16 slippageBps) {
        // P2-5 / P3-4 / P4-4 / P9-1 Fix: bind drift-cap swaps to isolated driftAuctionStart and OOR swaps to
        // outOfRangeSide auction; for direct-pool (`solver == address(0)`) excess-non-base self-heal, allow up to
        // `params.maxSlippageBps` so Aerodrome's live `DynamicSwapFeeHook` (30-44 bps) + Chainlink heartbeat lag
        // can NEVER undercut static `pool.fee()` and deadlock in-range self-heal or MetaVault Fast De-Risk!
        if (ev.isDriftCap) {
            (slippageBps,) = _driftAuctionSlippage(drift, params);
            if (ev.isExcessNonBase && solver == address(0) && params.maxSlippageBps > slippageBps) {
                slippageBps = params.maxSlippageBps;
            }
            return slippageBps;
        }
        if (ev.isExcessNonBase) {
            (uint16 oorSlip,) = _oorAuctionSlippage(ctx.pool, pos, params);
            if (solver == address(0)) {
                return oorSlip > params.maxSlippageBps ? oorSlip : params.maxSlippageBps;
            }
            return oorSlip;
        }
        (slippageBps,) = _oorAuctionSlippage(ctx.pool, pos, params);
    }

    /// @dev F-09 / P2-2 Fix: verifies midpoint CLPoolTape observation at `driftCapDuration / 2` ago stayed on the
    ///      drifted side of `refMid = driftDir < 0 ? max(startMidTick, curMid) : min(startMidTick, curMid)` so
    ///      sustained-trend single-sided trailing never deadlocks the 80/20 drift cap.
    function _checkDriftMidpointTape(
        address clFactory,
        address pool,
        int24 baseLower,
        int24 baseUpper,
        int24 startMidTick,
        int8 driftDir,
        uint32 driftCapDuration
    ) internal view returns (bool) {
        if (clFactory == address(0) || driftCapDuration < 3_600) return true;
        address poolTape = ICLFactory(clFactory).clPoolTape();
        if (poolTape == address(0)) return true;

        uint48[] memory secs = new uint48[](1);
        secs[0] = uint48(driftCapDuration / 2);
        ICLPoolTape.ObservationSlots memory noExtra =
            ICLPoolTape.ObservationSlots({slot2: false, slot3: false, slot4: false, slot5: false, slot6: false});
        try ICLPoolTape(poolTape).observe(pool, secs, noExtra) returns (ICLPoolTape.Observation[] memory obs) {
            if (obs.length == 0 || obs[0].blockTimestamp == 0) return true;
            // Fail open only if tape observation wasn't close to midpoint (e.g. brand new pool or long fork warp)
            uint256 targetTs = block.timestamp - uint256(driftCapDuration / 2);
            uint256 obsTs = uint256(obs[0].blockTimestamp);
            uint256 tsDiff = obsTs > targetTs ? obsTs - targetTs : targetTs - obsTs;
            if (tsDiff > uint256(driftCapDuration / 4)) return true;
            int24 curMid = int24((int256(baseLower) + int256(baseUpper)) / 2);
            int24 refMid = driftDir < 0
                ? (startMidTick > curMid ? startMidTick : curMid)
                : (startMidTick < curMid ? startMidTick : curMid);
            return driftDir < 0 ? (obs[0].closeTick < refMid) : (obs[0].closeTick >= refMid);
        } catch {
            return true;
        }
    }

    function _wouldUseZeroSwap(
        CoreVaultLogicLib.VaultCtx memory ctx,
        PositionState storage pos,
        int24 candLo,
        int24 candHi
    ) internal view returns (bool) {
        (uint160 spotSqrt,,,,,) = ICLPool(ctx.pool).slot0();
        uint128 lb = AeroAdapterLib.positionLiquidity(ctx.nft, pos.mainTokenId)
            + AeroAdapterLib.positionLiquidity(ctx.nft, pos.stagingTokenId);
        uint128 ll = AeroAdapterLib.positionLiquidity(ctx.nft, pos.limitTokenId);
        (uint256 b0, uint256 b1) = lb > 0 && pos.baseLower < pos.baseUpper
            ? StrategyMathLib.getAmountsForLiquidity(spotSqrt, pos.baseLower, pos.baseUpper, lb, false)
            : (0, 0);
        (uint256 l0, uint256 l1) = ll > 0 && pos.limitLower < pos.limitUpper
            ? StrategyMathLib.getAmountsForLiquidity(spotSqrt, pos.limitLower, pos.limitUpper, ll, false)
            : (0, 0);
        uint256 w0 = b0 + l0 + uint256(pos.idle0);
        uint256 w1 = b1 + l1 + uint256(pos.idle1);
        uint128 estSingle = StrategyMathLib.getLiquidityForAmounts(spotSqrt, candLo, candHi, w0, w1);
        if (estSingle < 1_000) return false;
        (uint256 u0, uint256 u1) = StrategyMathLib.getAmountsForLiquidity(spotSqrt, candLo, candHi, estSingle, false);
        uint256 usedVal1 = StrategyMathLib.quote0To1(u0, spotSqrt) + u1;
        uint256 totVal1 = StrategyMathLib.quote0To1(w0, spotSqrt) + w1;
        return totVal1 > 0 && usedVal1 * 100 >= totVal1 * 96;
    }

    function _tryReadChainlinkTick(FeedConfig storage feed0, FeedConfig storage feed1)
        internal
        view
        returns (bool ok, int24 tick)
    {
        (bool ok0, uint256 p0) = OracleGuardLib.tryReadChainlinkPriceX18(feed0);
        (bool ok1, uint256 p1) = OracleGuardLib.tryReadChainlinkPriceX18(feed1);
        if (!ok0 || !ok1 || p0 == 0 || p1 == 0) return (false, 0);
        uint160 sqrtClX96 = OracleGuardLib.computeNormalizedSqrtPriceX96(
            p0 * (10 ** uint256(feed1.tokenDecimals)), p1 * (10 ** uint256(feed0.tokenDecimals))
        );
        return (true, StrategyMathLib.getTickAtSqrtRatio(sqrtClX96));
    }

    function _readChainlinkTick(FeedConfig storage feed0, FeedConfig storage feed1, int24 fallbackTick)
        internal
        view
        returns (int24)
    {
        (bool ok, int24 tick) = _tryReadChainlinkTick(feed0, feed1);
        return ok ? tick : fallbackTick;
    }

    function _executeRebalanceSwap(
        CoreVaultLogicLib.VaultCtx memory ctx,
        address solver,
        bytes calldata solverData,
        bool zeroForOne,
        uint256 swapAmountIn,
        uint256 minOut
    ) internal returns (uint256 receivedOut) {
        address tokenIn = zeroForOne ? ctx.token0 : ctx.token1;
        address tokenOut = zeroForOne ? ctx.token1 : ctx.token0;
        uint256 outBefore = IERC20(tokenOut).balanceOf(address(this));

        if (solver != address(0)) {
            IERC20(tokenIn).safeTransfer(solver, swapAmountIn);
            IVaultRebalanceCallback(solver).onVaultRebalanceCallback(
                tokenIn, tokenOut, swapAmountIn, minOut, solverData
            );
        } else {
            address pool = ctx.pool;
            assembly {
                tstore(EXPECTED_SWAP_POOL_SLOT, pool)
            }
            uint160 priceLimit =
                zeroForOne ? StrategyMathLib.MIN_SQRT_RATIO + 1 : StrategyMathLib.MAX_SQRT_RATIO - 1;
            ICLPool(pool).swap(address(this), zeroForOne, int256(swapAmountIn), priceLimit, "");
            address leftoverSlot;
            assembly {
                leftoverSlot := tload(EXPECTED_SWAP_POOL_SLOT)
            }
            if (leftoverSlot != address(0)) revert UnauthorizedSwapCallback(pool);
        }

        receivedOut = IERC20(tokenOut).balanceOf(address(this)) - outBefore;
        if (receivedOut < minOut) revert RebalanceInsufficientOut(receivedOut, minOut);
    }

    function _resetLockupEpoch(AeroStreamState storage aeroStream) internal {
        if (aeroStream.lockedMintShares > 0 || aeroStream.totalHarmLockedShares > 0) {
            aeroStream.lockedMintShares = 0;
            aeroStream.totalHarmLockedShares = 0;
            unchecked {
                ++aeroStream.lockupEpoch;
            }
        }
    }
}
