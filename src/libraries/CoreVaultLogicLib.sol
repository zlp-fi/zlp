// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICLFactory, ICLPool, INonfungiblePositionManager} from "../interfaces/IAeroCL.sol";
import {ICLGaugeFactory, ICLPoolTape} from "../interfaces/IAeroGaugeAndTape.sol";
import {
    ActiveYieldState,
    AeroStreamState,
    FeedConfig,
    IVaultRebalanceCallback,
    LockTaint,
    OracleTier,
    PositionState,
    StrategyParams,
    YieldModeConfig
} from "../interfaces/IAeroALM.sol";

import {StrategyMathLib} from "./StrategyMathLib.sol";
import {OracleGuardLib} from "./OracleGuardLib.sol";
import {AeroAdapterLib} from "./AeroAdapterLib.sol";
import {TapeAnalyticsLib} from "./TapeAnalyticsLib.sol";

/// @title CoreVaultLogicLib
/// @notice Stateless, immutable linked external library for `CoreVault` rebalancing, consolidation, yield-mode & deposit/withdraw math.
/// @dev Keeps `CoreVault` and `CoreVaultDeployer` well below EIP-170 24,576-byte limit with zero proxies and zero admin keys.
library CoreVaultLogicLib {
    using SafeERC20 for IERC20;

    uint256 internal constant X36 = 1e36;
    uint32 internal constant AUCTION_DURATION = 900;
    uint32 internal constant AUCTION_EXPIRY = 1_800; // M-03 Fix: stale auction > 30m expires back to 0 bps
    uint32 internal constant LOCKUP_STREAM_DURATION = 21_600;
    uint32 internal constant MODE_SWITCH_COOLDOWN = 21_600;
    uint32 internal constant MODE_STAGE_MIN_DELAY = 60;
    uint32 internal constant MODE_STAGE_MAX_AGE = 1800;
    uint32 internal constant CONSOLIDATE_MAX_WAIT = 7_200; // P17-H02: 2h before relaxing 0.50% -> 0.25% proportional floor
    uint32 internal constant CONSOLIDATE_UNLOCK_GRACE_BLOCKS = 300; // P17-H02: ~10m guaranteed unlocked grace after lockup
    uint48 internal constant CRASH_VELOCITY_WINDOW = 14_400; // 4h velocity window
    uint32 internal constant CRASH_TAPE_TOLERANCE = 600; // 10m tolerance on historical tape age

    bytes32 private constant EXPECTED_SWAP_POOL_SLOT =
        0x92a8e1961fb157be90fb2df5b40812d9b7e2063db37a57f2d61f849d4b7d9302;

    struct VaultCtx {
        address clFactory;
        address pool;
        address gauge;
        address nft;
        address gaugeFactory;
        address token0;
        address token1;
        address aero;
        address weth;
        address aeroWethPool;
        address sequencerFeed;
        int24 tickSpacing;
        OracleTier oracleTier;
    }

    struct RebalanceResult {
        int24 newLower;
        int24 newUpper;
        uint128 newLiqBase;
        uint128 newLiqLimit;
        uint256 swapAmountIn;
        uint256 swapAmountOut;
    }

    error UnauthorizedSwapCallback(address caller);
    error RebalanceNotReady(string reason);
    error RebalanceRangeInactive(int24 lower, int24 tick, int24 upper);
    error RebalanceInsufficientOut(uint256 receivedOut, uint256 minOut);
    error RebalanceDeadLiqBreach(uint128 newLiq, uint128 deadLiq);
    error ConsolidateNotEligible();
    error YieldSwitchNotEligible();

    /*//////////////////////////////////////////////////////////////
                    STREAM & SUB-BUDGET HELPERS
    //////////////////////////////////////////////////////////////*/

    function advanceStream(AeroStreamState storage aeroStream, uint256 actSup) public {
        if (aeroStream.unstreamedAero > 0 && actSup > 0) {
            uint256 end = block.timestamp < aeroStream.streamPeriodFinish
                ? block.timestamp
                : uint256(aeroStream.streamPeriodFinish);
            if (end > aeroStream.lastStreamUpdate) {
                uint128 dripped;
                if (end >= aeroStream.streamPeriodFinish) {
                    dripped = aeroStream.unstreamedAero;
                } else {
                    uint256 dt = end - aeroStream.lastStreamUpdate;
                    uint256 raw = Math.mulDiv(aeroStream.rewardRateX36, dt, X36);
                    dripped = raw > aeroStream.unstreamedAero ? aeroStream.unstreamedAero : uint128(raw);
                }
                if (dripped > 0) {
                    aeroStream.aeroPerShareX36 += Math.mulDiv(dripped, X36, actSup);
                    aeroStream.unstreamedAero -= dripped;
                }
                aeroStream.lastStreamUpdate = uint40(end);
            }
        } else if (aeroStream.unstreamedAero == 0) {
            // M-02 Fix: never advance lastStreamUpdate past streamPeriodFinish while actSup == 0 & unstreamedAero > 0
            aeroStream.lastStreamUpdate = uint40(block.timestamp);
        }
    }

    function reanchorIdleStream(AeroStreamState storage aeroStream) public {
        if (aeroStream.unstreamedAero == 0) return;
        aeroStream.lastStreamUpdate = uint40(block.timestamp);
        aeroStream.streamPeriodFinish = uint40(block.timestamp + LOCKUP_STREAM_DURATION);
        aeroStream.rewardRateX36 = Math.mulDiv(aeroStream.unstreamedAero, X36, LOCKUP_STREAM_DURATION);
    }

    /// @notice P9-F03 Fix: pre-existing `unstreamedAero` is NEVER flushed prematurely (eliminates atomic/1-block
    ///         reanchorIdleStream bypass). Only newly harvested `aeroDelta` credits instantly when `!hadLockedDeposit`.
    function creditHarvestedAero(AeroStreamState storage aeroStream, uint256 actSup, uint256 aeroDelta) public {
        if (aeroDelta == 0) return;
        advanceStream(aeroStream, actSup);
        aeroStream.accountedAeroBal += uint128(aeroDelta);

        if (!aeroStream.hadLockedDeposit && actSup > 0) {
            aeroStream.aeroPerShareX36 += Math.mulDiv(aeroDelta, X36, actSup);
        } else {
            // H-02 Fix: value-weighted remaining duration prevents dust-griefing indefinite 6h stream clock resets
            uint256 remSec = block.timestamp < aeroStream.streamPeriodFinish
                ? uint256(aeroStream.streamPeriodFinish) - block.timestamp
                : 0;
            uint128 existingUnstreamed = aeroStream.unstreamedAero;
            uint128 totalToStream = existingUnstreamed + uint128(aeroDelta);
            uint256 weightedDur =
                (uint256(existingUnstreamed) * remSec + aeroDelta * uint256(LOCKUP_STREAM_DURATION)) / totalToStream;
            if (weightedDur == 0) weightedDur = 1;
            if (weightedDur > LOCKUP_STREAM_DURATION) weightedDur = LOCKUP_STREAM_DURATION;
            aeroStream.unstreamedAero = totalToStream;
            aeroStream.lastStreamUpdate = uint40(block.timestamp);
            aeroStream.streamPeriodFinish = uint40(block.timestamp + weightedDur);
            aeroStream.rewardRateX36 = Math.mulDiv(totalToStream, X36, weightedDur);
            aeroStream.hadLockedDeposit = false;
        }
        _resetLockupEpoch(aeroStream);
    }

    /// @notice P8-M02, P12/P14 & P19-LM01 helper: credits harvest, preserves `hadLockedDeposit` while locked/deferred,
    ///         clears stale post-lockup epoch on 0-emission claims, and advances stream.
    function settlePostClaim(AeroStreamState storage aeroStream, uint256 actSup, uint256 aeroDelta, bool insideLockup)
        public
    {
        bool prevLocked = aeroStream.hadLockedDeposit;
        creditHarvestedAero(aeroStream, actSup, aeroDelta);
        if (insideLockup && prevLocked) {
            aeroStream.hadLockedDeposit = true;
        } else if (!insideLockup && aeroDelta == 0) {
            aeroStream.hadLockedDeposit = false;
            _resetLockupEpoch(aeroStream);
        }
        advanceStream(aeroStream, actSup);
    }

    function _resetLockupEpoch(AeroStreamState storage aeroStream) private {
        if (aeroStream.lockedMintShares > 0 || aeroStream.totalHarmLockedShares > 0) {
            aeroStream.lockedMintShares = 0;
            aeroStream.totalHarmLockedShares = 0;
            unchecked {
                ++aeroStream.lockupEpoch;
            }
        }
    }

    /*//////////////////////////////////////////////////////////////
                    STAGING CONSOLIDATION
    //////////////////////////////////////////////////////////////*/

    function executeConsolidateStaging(
        VaultCtx memory ctx,
        PositionState storage pos,
        AeroStreamState storage aeroStream,
        uint256 actSup
    ) public returns (uint128 addedLiq) {
        if (
            pos.yieldState != ActiveYieldState.AERO_EARNING || pos.stagingTokenId == 0
                || TapeAnalyticsLib.isGaugeZeroCapOrInactive(ctx.gauge, ctx.gaugeFactory)
                || TapeAnalyticsLib.isFeeSwitchStaged(pos, ctx.gauge, ctx.gaugeFactory)
        ) {
            revert ConsolidateNotEligible();
        }
        (uint160 sqrtP, int24 spotTick,,,,) = ICLPool(ctx.pool).slot0();
        if (spotTick < pos.baseLower || spotTick >= pos.baseUpper) {
            revert ConsolidateNotEligible();
        }
        // P19-M01 Fix: require 5m TWAP in range (when warm) so flash-swapping an OOR pool cannot trigger consolidation
        (bool ok5m, int24 twap5m) = OracleGuardLib.tryConsultTwapTick(ctx.pool, 300);
        if (ok5m && (twap5m < pos.baseLower || twap5m >= pos.baseUpper)) {
            revert ConsolidateNotEligible();
        }
        (, bool stakeLocked, uint256 unlockBlock) =
            AeroAdapterLib.checkLockupStatus(address(this), ctx.gauge, ctx.gaugeFactory, pos.mainTokenId);
        if (stakeLocked) revert ConsolidateNotEligible();

        uint128 liqMain = AeroAdapterLib.positionLiquidity(ctx.nft, pos.mainTokenId);
        uint128 liqStaging = AeroAdapterLib.positionLiquidity(ctx.nft, pos.stagingTokenId);
        uint128 totalBase = liqMain + liqStaging;
        // P5-M01 Fix: keep permanent 0.40% (1/250) staging withdrawal buffer above dust threshold so 1-unit dust
        // withdrawals can NEVER unstake mainTokenId for lockup-reset or flash-swap OOR unstaking!
        uint128 targetBuf = uint256(totalBase) > uint256(pos.deadLiquidity) * 500 ? totalBase / 250 : 0;
        uint128 moveLiq = liqStaging > targetBuf ? liqStaging - targetBuf : 0;
        if (moveLiq == 0) revert ConsolidateNotEligible();

        // P17-H02, P18-H02 & P20-A2 Fix: unconditionally guarantee 300-block (~10m) unlocked grace window after every lockup
        if (block.number < unlockBlock + CONSOLIDATE_UNLOCK_GRACE_BLOCKS || block.number < pos.restakeGraceUntilBlock) {
            revert ConsolidateNotEligible();
        }
        uint256 elapsed = block.timestamp > pos.lastConsolidateAt ? block.timestamp - pos.lastConsolidateAt : 0;
        uint256 minCooldown = moveLiq >= liqMain / 20 ? 200 : 600;
        if (pos.lastConsolidateAt != 0 && elapsed < minCooldown) {
            revert ConsolidateNotEligible();
        }
        uint128 minMove = liqMain / 200 > 1_000 ? liqMain / 200 : 1_000;
        // P17-H02 Fix: enforce proportional 0.25% floor even after 2h CONSOLIDATE_MAX_WAIT (eliminates $0.001 dust DoS!)
        uint128 minRelaxed = liqMain / 400 > 1_000 ? liqMain / 400 : 1_000;
        if (moveLiq < minMove && (elapsed < CONSOLIDATE_MAX_WAIT || moveLiq < minRelaxed)) {
            revert ConsolidateNotEligible();
        }
        // P5-H01 Fix: pre-simulate re-mintable liquidity BEFORE decreasing stagingTokenId (blocks sqrtLower+1 idle drain!)
        if (!AeroAdapterLib.canMigrateLiquidity(sqrtP, pos.baseLower, pos.baseUpper, moveLiq)) {
            revert ConsolidateNotEligible();
        }

        (uint256 f0, uint256 f1) =
            AeroAdapterLib.collectAllUnstaked(ctx.nft, ctx.token0, ctx.token1, pos.stagingTokenId);
        pos.idle0 += uint128(f0);
        pos.idle1 += uint128(f1);

        (uint256 stg0, uint256 stg1, uint176 remStg) = AeroAdapterLib.decreaseAndCollect(
            ctx.nft, ctx.token0, ctx.token1, pos.stagingTokenId, moveLiq, moveLiq == liqStaging
        );
        pos.stagingTokenId = remStg;
        AeroAdapterLib.recordStagingMutation(pos, liqStaging, liqStaging - moveLiq);

        (uint256 aeroDelta, bool stillLocked,) =
            AeroAdapterLib.unstakeOrClaimMature(ctx.gauge, ctx.gaugeFactory, ctx.aero, pos.mainTokenId);
        settlePostClaim(aeroStream, actSup, aeroDelta, stillLocked);

        // 1a & P7-L02 Fix: when 5m TWAP agrees within 25 ticks AND sums fit in uint128 (Tier-2 high-supply safe),
        // fold idle fees into mainTokenId alongside staging liquidity
        uint256 tot0 = stg0;
        uint256 tot1 = stg1;
        if (
            (pos.idle0 > 0 || pos.idle1 > 0)
                && stg0 + uint256(pos.idle0) <= type(uint128).max
                && stg1 + uint256(pos.idle1) <= type(uint128).max
                && ok5m && OracleGuardLib.absTickDiff(spotTick, twap5m) <= 25
        ) {
            tot0 += pos.idle0;
            tot1 += pos.idle1;
            pos.idle0 = 0;
            pos.idle1 = 0;
        }

        uint128 estAddLiq = StrategyMathLib.getLiquidityForAmounts(sqrtP, pos.baseLower, pos.baseUpper, tot0, tot1);
        if (estAddLiq > 0) {
            uint256 used0;
            uint256 used1;
            (addedLiq, used0, used1) =
                AeroAdapterLib.increasePosition(ctx.nft, ctx.token0, ctx.token1, pos.mainTokenId, tot0, tot1);
            if (tot0 > used0) pos.idle0 += uint128(tot0 - used0);
            if (tot1 > used1) pos.idle1 += uint128(tot1 - used1);
        } else {
            pos.idle0 += uint128(tot0);
            pos.idle1 += uint128(tot1);
        }

        (uint256 sw0, uint256 sw1) =
            AeroAdapterLib.stakeNft(ctx.nft, ctx.gauge, ctx.gaugeFactory, ctx.token0, ctx.token1, pos.mainTokenId);
        pos.idle0 += uint128(sw0);
        pos.idle1 += uint128(sw1);
        _resetLockupEpoch(aeroStream);
        pos.lastConsolidateAt = uint40(block.timestamp);
        aeroStream.lastConsolidateBlock = uint48(block.number);
    }

    /*//////////////////////////////////////////////////////////////
                REBALANCE & CONTINUOUS DUTCH AUCTION
    //////////////////////////////////////////////////////////////*/

    function _bucketValues1(address pool, address nft, PositionState storage pos)
        private
        view
        returns (uint256 baseVal1, uint256 limVal1, uint256 idleVal1)
    {
        (uint160 sqrtP,,,,,) = ICLPool(pool).slot0();
        uint128 liqBase =
            AeroAdapterLib.positionLiquidity(nft, pos.mainTokenId) + AeroAdapterLib.positionLiquidity(nft, pos.stagingTokenId);
        uint128 liqLim = AeroAdapterLib.positionLiquidity(nft, pos.limitTokenId);
        return StrategyMathLib.computeBucketValues1(
            sqrtP, pos.baseLower, pos.baseUpper, liqBase, pos.limitLower, pos.limitUpper, liqLim, pos.idle0, pos.idle1
        );
    }

    function checkCanRebalance(
        VaultCtx memory ctx,
        PositionState storage pos,
        StrategyParams storage params,
        FeedConfig storage feed0,
        FeedConfig storage feed1,
        uint256 supply,
        uint256 actSup
    ) public view returns (bool ready, string memory reason) {
        if (supply == 0) return (false, "UNSEEDED");
        if (actSup == 0) return (false, "NO_ACTIVE_SUPPLY");

        bool excessIdle;
        bool excessLim;
        if (pos.idle0 > 0 || pos.idle1 > 0 || pos.limitTokenId != 0) {
            (uint256 baseVal1, uint256 limVal1, uint256 idleVal1) = _bucketValues1(ctx.pool, ctx.nft, pos);
            excessIdle = idleVal1 * 20 > baseVal1;
            excessLim = limVal1 * 20 > baseVal1;
        }
        if (excessIdle) {
            if (block.timestamp <= pos.lastRebalanceAt) return (false, "COOLDOWN_ACTIVE");
        } else if (block.timestamp < uint256(pos.lastRebalanceAt) + params.cooldown) {
            return (false, "COOLDOWN_ACTIVE");
        }
        (, bool locked,) =
            AeroAdapterLib.checkLockupStatus(address(this), ctx.gauge, ctx.gaugeFactory, pos.mainTokenId);
        if (locked) return (false, "MIN_STAKE_BLOCKS_ACTIVE");

        (bool fair, int24 spotTick, int24 twapTick, string memory oracleReason) = OracleGuardLib.checkOracleFairness(
            ctx.pool,
            ctx.oracleTier,
            params.twapWindow,
            params.maxDeviationTicks,
            feed0,
            feed1,
            ctx.sequencerFeed
        );
        if (!fair) return (false, oracleReason);
        // P24-A1 Fix: enforce tight 15-tick 5m TWAP guard so lagging 30m TWAP cannot enable pre-call pushes or in-range front-runs
        if (!OracleGuardLib.checkRebalanceTwap5m(ctx.pool, spotTick, 15)) {
            return (false, "SPOT_TWAP5M_DEVIATION");
        }

        if (twapTick >= pos.baseLower && twapTick < pos.baseUpper) {
            // P22-A1 Fix: allow permissionless in-range rebalance to deploy excess (> 5%) idle cash or limit residual
            if (excessIdle || excessLim) return (true, "");
            return (false, "TWAP_IN_RANGE");
        }

        // v3 Pillar 2: Velocity-gated crash-delay rebalance protection via stateless CLPoolTape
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
                return (false, "CRASH_DELAY_ACTIVE");
            }
        }
        return (true, "");
    }

    function computeAuctionSlippageBps(
        address pool,
        PositionState storage pos,
        StrategyParams storage params
    ) public view returns (uint16 slippageBps, uint256 elapsedAuctionSec) {
        (, int24 spotTick,,,,) = ICLPool(pool).slot0();
        int8 currentSide = spotTick < pos.baseLower ? int8(-1) : (spotTick >= pos.baseUpper ? int8(1) : int8(0));
        if (currentSide == 0) return (0, 0);

        // v3 Fix: Dutch auction starts strictly at 0 bps AFTER canRebalance() unlocks and auction is started
        if (
            pos.outOfRangeSide != currentSide || pos.rebalanceAuctionStart == 0
                || block.timestamp <= pos.rebalanceAuctionStart
        ) {
            return (0, 0);
        }

        elapsedAuctionSec = block.timestamp - pos.rebalanceAuctionStart;
        // M-03 Fix: expire stale auctions (> 30m) back to 0 bps so forgotten timestamps never open at maxSlippageBps
        if (elapsedAuctionSec > AUCTION_EXPIRY) {
            return (0, 0);
        }
        if (elapsedAuctionSec >= AUCTION_DURATION) {
            slippageBps = params.maxSlippageBps;
        } else {
            slippageBps = uint16(Math.mulDiv(params.maxSlippageBps, elapsedAuctionSec, AUCTION_DURATION));
        }
    }

    function executeRebalance(
        VaultCtx memory ctx,
        PositionState storage pos,
        AeroStreamState storage aeroStream,
        StrategyParams storage params,
        FeedConfig storage feed0,
        FeedConfig storage feed1,
        uint256 supply,
        uint256 actSup,
        address solver,
        bytes calldata solverData
    ) public returns (RebalanceResult memory res) {
        (bool ready, string memory reason) = checkCanRebalance(ctx, pos, params, feed0, feed1, supply, actSup);
        if (!ready) revert RebalanceNotReady(reason);

        (uint16 slippageBps,) = computeAuctionSlippageBps(ctx.pool, pos, params);
        int24 twapTick = OracleGuardLib.consultTwapTick(ctx.pool, params.twapWindow);
        (uint160 preSwapSqrt, int24 preSwapTick,,,,) = ICLPool(ctx.pool).slot0();
        // P22-A1 & P23-A1 Fix: on in-range excess-idle/limit rebalances, bound swap slippage strictly for direct pool
        // execution (`solver == address(0)`) to pool fee + 35 bps (clears normal 0.5% Chainlink heartbeat spread,
        // capped at maxSlippageBps); keep strictly 0 bps for external solvers!
        if (twapTick >= pos.baseLower && twapTick < pos.baseUpper) {
            if (solver == address(0)) {
                uint256 feeBps = (uint256(ICLPool(ctx.pool).fee()) + 99) / 100 + 35;
                slippageBps = feeBps > params.maxSlippageBps ? params.maxSlippageBps : uint16(feeBps);
            } else {
                slippageBps = 0;
            }
        }

        // 1. Snapshot exact per-1e15-L token1 value of any active 6h compLiq lock (P24-A3), then unwind all positions
        uint128 prevComp = AeroAdapterLib.lockedCompLiqRemaining(aeroStream);
        uint256 oldCompUnitVal = prevComp > 0
            ? StrategyMathLib.computeLiqVal1(preSwapSqrt, pos.baseLower, pos.baseUpper, 1e15)
            : 0;
        (uint256 work0, uint256 work1) = _unwindAllForRebalance(ctx, pos, aeroStream, actSup);

        // 2. Compute new active range & verify preSwapTick sits strictly inside
        (res.newLower, res.newUpper) = StrategyMathLib.computeTargetRange(
            twapTick, preSwapTick, ctx.tickSpacing, params.halfWidthTicks, params.skewK
        );
        if (preSwapTick <= res.newLower || preSwapTick >= res.newUpper) {
            revert RebalanceRangeInactive(res.newLower, preSwapTick, res.newUpper);
        }

        // 3. Execute directed-rate Dutch auction swap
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

        // 4. Verify postSwapTick remains strictly inside (newLower, newUpper), passes full post-swap TWAP/Chainlink
        //    fairness, AND (P24-A1) blocks external solver spot pushes (> 2 ticks) and direct-pool 5m TWAP spikes!
        (bool postFair, int24 postSwapTick,, string memory postReason) = OracleGuardLib.checkOracleFairness(
            ctx.pool, ctx.oracleTier, params.twapWindow, params.maxDeviationTicks, feed0, feed1, ctx.sequencerFeed
        );
        if (!postFair) {
            revert RebalanceNotReady(postReason);
        }
        if (solver != address(0)) {
            if (OracleGuardLib.absTickDiff(postSwapTick, preSwapTick) > 2) {
                revert RebalanceNotReady("SOLVER_TICK_SHIFT");
            }
        } else if (!OracleGuardLib.checkRebalanceTwap5m(ctx.pool, postSwapTick, params.maxDeviationTicks)) {
            revert RebalanceNotReady("POST_TWAP5M_DEVIATION");
        }
        if (postSwapTick <= res.newLower || postSwapTick >= res.newUpper) {
            revert RebalanceRangeInactive(res.newLower, postSwapTick, res.newUpper);
        }

        // 5. Mint new mainTokenId & place single-sided residual into limitTokenId
        // M-06 Fix: enforce non-zero minimum active base liquidity (>= 1_000) instead of frozen genesis deadLiquidity
        (uint176 newMainId, uint128 mintedLiq, uint256 used0, uint256 used1) = AeroAdapterLib.mintPosition(
            ctx.nft, ctx.token0, ctx.token1, ctx.tickSpacing, res.newLower, res.newUpper, work0, work1
        );
        if (mintedLiq < 1_000) {
            revert RebalanceDeadLiqBreach(mintedLiq, 1_000);
        }
        res.newLiqBase = mintedLiq;
        if (prevComp > 0) {
            (uint160 postSwapSqrt,,,,,) = ICLPool(ctx.pool).slot0();
            uint256 newCompUnitVal = StrategyMathLib.computeLiqVal1(postSwapSqrt, res.newLower, res.newUpper, 1e15);
            AeroAdapterLib.scaleLockedCompLiq(aeroStream, prevComp, oldCompUnitVal, newCompUnitVal, mintedLiq);
        }
        work0 -= used0;
        work1 -= used1;

        pos.mainTokenId = newMainId;
        pos.baseLower = res.newLower;
        pos.baseUpper = res.newUpper;

        res.newLiqLimit = AeroAdapterLib.placeResidualLimit(
            ctx.pool, ctx.nft, ctx.token0, ctx.token1, ctx.tickSpacing, pos, postSwapTick, work0, work1
        );

        // 6. Stake mainTokenId if AERO_EARNING (L-01 Fix: skip stakeNft if gauge is zero-cap/inactive even for ALWAYS_STAKE)
        bool gaugeDead = TapeAnalyticsLib.isGaugeZeroCapOrInactive(ctx.gauge, ctx.gaugeFactory);
        if (params.yieldMode == YieldModeConfig.AUTO && gaugeDead) {
            pos.yieldState = ActiveYieldState.FEE_EARNING;
        }
        if (
            pos.yieldState == ActiveYieldState.AERO_EARNING && ctx.gauge != address(0) && !gaugeDead
                && !TapeAnalyticsLib.isFeeSwitchStaged(pos, ctx.gauge, ctx.gaugeFactory)
        ) {
            (uint160 rebSqrt,,,,,) = ICLPool(ctx.pool).slot0();
            _carveAndStakeMain(ctx, pos, aeroStream, rebSqrt);
        }

        pos.outOfRangeSide = 0;
        pos.outOfRangeSince = 0;
        pos.rebalanceAuctionStart = 0;
        pos.restakeGraceUntilBlock = 0;
        pos.lastRebalanceAt = uint40(block.timestamp);
    }

    function _unwindAllForRebalance(
        VaultCtx memory ctx,
        PositionState storage pos,
        AeroStreamState storage aeroStream,
        uint256 actSup
    ) internal returns (uint256 work0, uint256 work1) {
        uint256 aeroDelta;
        bool stillLocked;
        bool settledAero;
        (work0, work1, aeroDelta, stillLocked, settledAero) = AeroAdapterLib.unwindPositionsForRebalance(
            ctx.nft, ctx.gauge, ctx.gaugeFactory, ctx.aero, ctx.token0, ctx.token1, pos
        );
        if (settledAero) {
            settlePostClaim(aeroStream, actSup, aeroDelta, stillLocked);
        }
    }

    function _executeRebalanceSwap(
        VaultCtx memory ctx,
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

    /*//////////////////////////////////////////////////////////////
                    TWO-STEP YIELD MODE SWITCHING
    //////////////////////////////////////////////////////////////*/

    function executeSyncYieldMode(
        VaultCtx memory ctx,
        PositionState storage pos,
        AeroStreamState storage aeroStream,
        StrategyParams storage params,
        uint256 actSup
    ) public returns (ActiveYieldState oldState, ActiveYieldState newState) {
        bool gaugeDead = TapeAnalyticsLib.isGaugeZeroCapOrInactive(ctx.gauge, ctx.gaugeFactory);
        if (gaugeDead && pos.yieldState == ActiveYieldState.AERO_EARNING) {
            (bool isStaked, bool locked,) =
                AeroAdapterLib.checkLockupStatus(address(this), ctx.gauge, ctx.gaugeFactory, pos.mainTokenId);
            if (locked) revert YieldSwitchNotEligible();
            if (params.yieldMode == YieldModeConfig.AUTO) {
                oldState = pos.yieldState;
                transitionYieldState(ctx, pos, aeroStream, actSup, ActiveYieldState.FEE_EARNING);
                return (oldState, pos.yieldState);
            }
            // P24-A2 Fix: allow permissionless dead-gauge unstake on ALWAYS_STAKE vaults while keeping AERO_EARNING
            // so swap fees accrue while inactive and lines below auto-restake if the gauge resumes!
            if (params.yieldMode == YieldModeConfig.ALWAYS_STAKE && isStaked) {
                (uint256 aeroDelta, bool stillLocked,) =
                    AeroAdapterLib.unstakeOrClaimMature(ctx.gauge, ctx.gaugeFactory, ctx.aero, pos.mainTokenId);
                settlePostClaim(aeroStream, actSup, aeroDelta, stillLocked);
                AeroAdapterLib.mergeStagingIntoUnstakedMain(ctx.pool, ctx.nft, ctx.token0, ctx.token1, pos);
                return (pos.yieldState, pos.yieldState);
            }
        }
        if (pos.yieldState == ActiveYieldState.AERO_EARNING && ctx.gauge != address(0) && pos.mainTokenId != 0 && !gaugeDead) {
            (bool isStaked,,) =
                AeroAdapterLib.checkLockupStatus(address(this), ctx.gauge, ctx.gaugeFactory, pos.mainTokenId);
            (uint160 curSqrt, int24 curTick,,,,) = ICLPool(ctx.pool).slot0();
            if (
                actSup > 0 && !isStaked && curTick >= pos.baseLower && curTick < pos.baseUpper
                    && block.number >= pos.restakeGraceUntilBlock
                    && !TapeAnalyticsLib.isFeeSwitchStaged(pos, ctx.gauge, ctx.gaugeFactory)
                    && OracleGuardLib.isTwap5mInRange(ctx.pool, pos.baseLower, pos.baseUpper)
            ) {
                _carveAndStakeMain(ctx, pos, aeroStream, curSqrt);
                return (pos.yieldState, pos.yieldState);
            }
        }
        revert YieldSwitchNotEligible();
    }

    function _evalYield(
        VaultCtx memory ctx,
        PositionState storage pos,
        StrategyParams storage params,
        FeedConfig storage feed0,
        FeedConfig storage feed1,
        FeedConfig storage aeroFeed
    ) private view returns (TapeAnalyticsLib.YieldEvaluation memory) {
        uint128 liqBase = AeroAdapterLib.positionLiquidity(ctx.nft, pos.mainTokenId)
            + AeroAdapterLib.positionLiquidity(ctx.nft, pos.stagingTokenId);
        return TapeAnalyticsLib.evaluateOptimalYieldState(
            TapeAnalyticsLib.YieldEvalReq({
                coreVault: address(this),
                clFactory: ctx.clFactory,
                gaugeFactory: ctx.gaugeFactory,
                pool: ctx.pool,
                gauge: ctx.gauge,
                aero: ctx.aero,
                weth: ctx.weth,
                aeroWethPool: ctx.aeroWethPool,
                aeroHopPool: params.aeroHopPool,
                vaultLiqBase: liqBase,
                currentState: pos.yieldState,
                tier: ctx.oracleTier,
                feed0: feed0,
                feed1: feed1,
                aeroFeed: aeroFeed,
                sequencerFeed: ctx.sequencerFeed
            })
        );
    }

    function executeStageYieldModeSwitch(
        VaultCtx memory ctx,
        PositionState storage pos,
        StrategyParams storage params,
        FeedConfig storage feed0,
        FeedConfig storage feed1,
        FeedConfig storage aeroFeed
    ) public returns (ActiveYieldState targetState, uint64 stagedBlock) {
        if (params.yieldMode != YieldModeConfig.AUTO || ctx.gauge == address(0)) revert YieldSwitchNotEligible();
        if (block.timestamp < uint256(pos.lastModeSwitchAt) + MODE_SWITCH_COOLDOWN) {
            revert YieldSwitchNotEligible();
        }

        TapeAnalyticsLib.YieldEvaluation memory eval = _evalYield(ctx, pos, params, feed0, feed1, aeroFeed);
        if (!eval.exceedsHysteresis || eval.recommendedState == pos.yieldState) {
            revert YieldSwitchNotEligible();
        }

        pos.stagedMode = eval.recommendedState;
        pos.stagedModeAt = uint40(block.timestamp);
        stagedBlock = uint64(block.number);
        targetState = eval.recommendedState;
    }

    function executeConfirmYieldModeSwitch(
        VaultCtx memory ctx,
        PositionState storage pos,
        AeroStreamState storage aeroStream,
        StrategyParams storage params,
        FeedConfig storage feed0,
        FeedConfig storage feed1,
        FeedConfig storage aeroFeed,
        uint64 stagedModeBlock,
        uint256 actSup
    ) public returns (ActiveYieldState oldState, ActiveYieldState newState) {
        if (params.yieldMode != YieldModeConfig.AUTO || ctx.gauge == address(0)) revert YieldSwitchNotEligible();
        if (pos.stagedMode == pos.yieldState || pos.stagedModeAt == 0) revert YieldSwitchNotEligible();
        uint256 minBlocks = ICLGaugeFactory(ctx.gaugeFactory).minStakeBlocks(ctx.gauge);
        // L-02 Fix: scale block count conservatively for up to 2s/block so confirmation window is never unsatisfiable
        uint256 blockWindowSec = minBlocks * 2 + 600;
        uint256 maxWindow = MODE_STAGE_MAX_AGE > blockWindowSec ? MODE_STAGE_MAX_AGE : blockWindowSec;
        if (
            block.timestamp < uint256(pos.stagedModeAt) + MODE_STAGE_MIN_DELAY
                || block.number < uint256(stagedModeBlock) + minBlocks
                || block.timestamp > uint256(pos.stagedModeAt) + maxWindow
        ) {
            revert YieldSwitchNotEligible();
        }
        (, bool locked,) =
            AeroAdapterLib.checkLockupStatus(address(this), ctx.gauge, ctx.gaugeFactory, pos.mainTokenId);
        if (locked) revert YieldSwitchNotEligible();

        TapeAnalyticsLib.YieldEvaluation memory eval = _evalYield(ctx, pos, params, feed0, feed1, aeroFeed);
        if (!eval.exceedsHysteresis || eval.recommendedState != pos.stagedMode) {
            revert YieldSwitchNotEligible();
        }

        oldState = pos.yieldState;
        transitionYieldState(ctx, pos, aeroStream, actSup, pos.stagedMode);
        pos.lastModeSwitchAt = uint40(block.timestamp);
        newState = pos.yieldState;
    }

    function transitionYieldState(
        VaultCtx memory ctx,
        PositionState storage pos,
        AeroStreamState storage aeroStream,
        uint256 actSup,
        ActiveYieldState target
    ) internal {
        if (pos.yieldState == target) return;

        if (target == ActiveYieldState.FEE_EARNING) {
            if (pos.mainTokenId != 0) {
                (uint256 aeroDelta, bool stillLocked,) =
                    AeroAdapterLib.unstakeOrClaimMature(ctx.gauge, ctx.gaugeFactory, ctx.aero, pos.mainTokenId);
                settlePostClaim(aeroStream, actSup, aeroDelta, stillLocked);
            }
            AeroAdapterLib.mergeStagingIntoUnstakedMain(ctx.pool, ctx.nft, ctx.token0, ctx.token1, pos);
        } else {
            if (pos.mainTokenId != 0) {
                (uint160 curSqrt, int24 curTick,,,,) = ICLPool(ctx.pool).slot0();
                if (
                    actSup > 0 && curTick >= pos.baseLower && curTick < pos.baseUpper
                        && block.number >= pos.restakeGraceUntilBlock
                        && OracleGuardLib.isTwap5mInRange(ctx.pool, pos.baseLower, pos.baseUpper)
                ) {
                    _carveAndStakeMain(ctx, pos, aeroStream, curSqrt);
                }
            }
        }
        pos.yieldState = target;
        pos.stagedMode = target;
        pos.stagedModeAt = 0;
    }

    function _carveAndStakeMain(
        VaultCtx memory ctx,
        PositionState storage pos,
        AeroStreamState storage aeroStream,
        uint160 curSqrt
    ) internal {
        AeroAdapterLib.mergeStagingAndStakeMain(
            ctx.nft, ctx.gauge, ctx.gaugeFactory, ctx.token0, ctx.token1, ctx.tickSpacing, pos, curSqrt
        );
        // P18-M02 Fix: start fresh lockup epoch on unstaked -> staked transitions (preserving hadLockedDeposit for any deferred AERO!)
        _resetLockupEpoch(aeroStream);
    }

    /// @notice Collects unstaked fees AND TWAP-guardedly auto-compounds idle fees back into unstaked `mainTokenId`.
    /// @dev Called from `CoreVault.pokeFees()`; keeps `AeroAdapterLib.pokeUnstakedFees()` collect-only inside deposit/withdraw.
    function pokeAndCompoundUnstakedFees(VaultCtx memory ctx, PositionState storage pos) public {
        AeroAdapterLib.pokeUnstakedFees(ctx.nft, ctx.token0, ctx.token1, pos);
        if (
            pos.mainTokenId != 0 && pos.idle0 > 0 && pos.idle1 > 0
                && INonfungiblePositionManager(ctx.nft).ownerOf(pos.mainTokenId) == address(this)
        ) {
            (uint160 curSqrt, int24 spotTick,,,,) = ICLPool(ctx.pool).slot0();
            if (spotTick >= pos.baseLower && spotTick < pos.baseUpper) {
                (bool ok5m, int24 twap5m) = OracleGuardLib.tryConsultTwapTick(ctx.pool, 300);
                if (ok5m && OracleGuardLib.absTickDiff(spotTick, twap5m) <= 25) {
                    uint128 estLiq = StrategyMathLib.getLiquidityForAmounts(
                        curSqrt, pos.baseLower, pos.baseUpper, pos.idle0, pos.idle1
                    );
                    if (estLiq > 0) {
                        (, uint256 u0, uint256 u1) = AeroAdapterLib.increasePosition(
                            ctx.nft, ctx.token0, ctx.token1, pos.mainTokenId, pos.idle0, pos.idle1
                        );
                        pos.idle0 -= uint128(u0);
                        pos.idle1 -= uint128(u1);
                    }
                }
            }
        }
    }
}
