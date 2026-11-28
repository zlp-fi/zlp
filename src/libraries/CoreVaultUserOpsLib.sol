// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICLPool, INonfungiblePositionManager} from "../interfaces/IAeroCL.sol";
import {
    ActiveYieldState,
    AeroStreamState,
    FeedConfig,
    LockTaint,
    PositionState,
    StrategyParams,
    YieldModeConfig
} from "../interfaces/IAeroALM.sol";

import {StrategyMathLib} from "./StrategyMathLib.sol";
import {OracleGuardLib} from "./OracleGuardLib.sol";
import {AeroAdapterLib} from "./AeroAdapterLib.sol";
import {TapeAnalyticsLib} from "./TapeAnalyticsLib.sol";
import {CoreVaultLogicLib} from "./CoreVaultLogicLib.sol";

/// @title CoreVaultUserOpsLib
/// @notice Stateless linked external library for `CoreVault` deposit & withdraw execution flows.
library CoreVaultUserOpsLib {
    using SafeERC20 for IERC20;

    uint256 public constant INITIAL_SHARE_MULTIPLIER = 1_000_000_000; // 1e9

    struct WithdrawPlan {
        uint256 amount0Out;
        uint256 amount1Out;
        uint128 remMainToDecrease;
        uint256 harmAeroToPull;
        bool mainNeedsRestake;
        bool switchToFeeState;
        bool preserveLockedForDeferred;
    }

    error InitialSeedTooSmall(uint128 actualLiq, uint256 requiredLiq);
    error InitialRangeInactive(int24 lower, int24 spot, int24 upper);
    error SlippageShares(uint256 actualShares, uint256 minShares);
    error SlippageWithdraw(uint256 out0, uint256 out1, uint256 min0, uint256 min1);
    error EarlyExitCompensationExceedsSlice(uint128 sliceLiq, uint128 compLiq);
    error EarlyExitOracleUnavailable();
    error SameBlockCompLiqWithdraw();
    error RebalanceNotReady(string reason);

    function pokeUnstakedFees(CoreVaultLogicLib.VaultCtx memory ctx, PositionState storage pos) internal {
        AeroAdapterLib.pokeUnstakedFees(ctx.nft, ctx.token0, ctx.token1, pos);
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

    function _recordSameBlockTaint(mapping(address => LockTaint) storage lockTaint, address receiver, uint256 shares)
        internal
    {
        LockTaint storage rt = lockTaint[receiver];
        uint64 curBlk = uint64(block.number);
        if (rt.sameBlock != curBlk) {
            rt.sameBlock = curBlk;
            rt.sameBlockShares = shares;
        } else {
            rt.sameBlockShares += shares;
        }
    }

    function executeDeposit(
        CoreVaultLogicLib.VaultCtx memory ctx,
        PositionState storage pos,
        AeroStreamState storage aeroStream,
        mapping(address => LockTaint) storage lockTaint,
        StrategyParams storage params,
        FeedConfig storage feed0,
        FeedConfig storage feed1,
        uint256 S,
        uint256 actSup,
        address payer,
        address receiver,
        uint256 amount0Desired,
        uint256 amount1Desired,
        uint256 minShares
    ) public returns (uint256 deadShares, uint256 shares, uint256 amount0Used, uint256 amount1Used) {
        // P8-H01 Fix: single unified genesis / emptied-vault re-seed path (avoids Yul double-inlining & closes Catch-22!)
        bool doReseed = (S == 0);
        uint256 w0;
        uint256 w1;
        if (!doReseed && actSup == 0) {
            (, int24 curTick,,,,) = ICLPool(ctx.pool).slot0();
            doReseed = AeroAdapterLib.needsEmptiedReseed(
                address(this),
                ctx.gauge,
                ctx.gaugeFactory,
                pos.baseLower,
                pos.baseUpper,
                pos.yieldState == ActiveYieldState.AERO_EARNING,
                pos.mainTokenId,
                curTick,
                pos.idle0 > 0 || pos.idle1 > 0 || pos.limitTokenId != 0
            );
            if (doReseed) {
                uint256 aeroDelta0;
                (w0, w1, aeroDelta0) = AeroAdapterLib.unwindAllForReseed(
                    ctx.nft,
                    ctx.gauge,
                    ctx.gaugeFactory,
                    ctx.aero,
                    ctx.token0,
                    ctx.token1,
                    pos.mainTokenId,
                    pos.stagingTokenId,
                    pos.limitTokenId
                );
                CoreVaultLogicLib.creditHarvestedAero(aeroStream, 0, aeroDelta0);
                aeroStream.hadLockedDeposit = AeroAdapterLib.hasDeferredEmissions(ctx.gauge, address(this));
                _resetLockupEpoch(aeroStream);
                w0 += pos.idle0;
                w1 += pos.idle1;
                pos.idle0 = 0;
                pos.idle1 = 0;
                pos.mainTokenId = 0;
                pos.stagingTokenId = 0;
                pos.limitTokenId = 0;
                pos.limitLower = 0;
                pos.limitUpper = 0;
            }
        }
        if (doReseed) {
            (deadShares, shares, amount0Used, amount1Used) = _initialSeed(
                ctx, pos, params, feed0, feed1, payer, amount0Desired, amount1Desired, minShares, S, w0, w1
            );
            aeroStream.lockedCompLiq = 0;
            aeroStream.compLockUpdate = 0;
            aeroStream.compLockFinish = 0;
            _recordSameBlockTaint(lockTaint, receiver, shares);
            return (deadShares, shares, amount0Used, amount1Used);
        }

        (uint256 aeroDelta, bool insideLockup) =
            AeroAdapterLib.claimMatureGaugeAero(ctx.gauge, ctx.gaugeFactory, ctx.aero, pos.mainTokenId);
        CoreVaultLogicLib.creditHarvestedAero(aeroStream, actSup, aeroDelta);

        pokeUnstakedFees(ctx, pos);

        (uint160 sqrtPriceX96, int24 spotTick,,,,) = ICLPool(ctx.pool).slot0();
        if (spotTick >= pos.baseLower && spotTick < pos.baseUpper) {
            if (pos.outOfRangeSide != 0 || pos.rebalanceAuctionStart != 0) {
                // M-02 Fix: require 5m TWAP in range too so a single-block flash-swap + dust deposit cannot reset auction timer
                (bool ok5m, int24 twap5m) = OracleGuardLib.tryConsultTwapTick(ctx.pool, 300);
                if (ok5m && twap5m >= pos.baseLower && twap5m < pos.baseUpper) {
                    pos.outOfRangeSide = 0;
                    pos.outOfRangeSince = 0;
                    pos.rebalanceAuctionStart = 0;
                }
            }
        }
        uint128 liqBase = AeroAdapterLib.positionLiquidity(ctx.nft, pos.mainTokenId)
            + AeroAdapterLib.positionLiquidity(ctx.nft, pos.stagingTokenId);
        uint128 liqLimit = AeroAdapterLib.positionLiquidity(ctx.nft, pos.limitTokenId);

        (uint256 sHat, uint256 b0, uint256 b1, uint256 l0, uint256 l1, uint256 i0, uint256 i1) = OracleGuardLib
            .computeSubBudgets(
                OracleGuardLib.SubBudgetReq({
                    baseLower: pos.baseLower,
                    baseUpper: pos.baseUpper,
                    limitLower: pos.limitLower,
                    limitUpper: pos.limitUpper,
                    idle0: pos.idle0,
                    idle1: pos.idle1,
                    sqrtPriceX96: sqrtPriceX96,
                    S: S,
                    liqBase: liqBase,
                    liqLimit: liqLimit,
                    amount0Desired: amount0Desired,
                    amount1Desired: amount1Desired
                })
            );
        if (sHat == 0) revert SlippageShares(0, minShares);

        uint256 pull0 = b0 + l0 + i0;
        uint256 pull1 = b1 + l1 + i1;
        if (pull0 > 0) IERC20(ctx.token0).safeTransferFrom(payer, address(this), pull0);
        if (pull1 > 0) IERC20(ctx.token1).safeTransferFrom(payer, address(this), pull1);

        (uint128 actualLiqBase, uint256 usedBase0, uint256 usedBase1) = _addBaseLiquidity(ctx, pos, b0, b1);
        uint128 actualLiqLimit;
        uint256 usedLim0;
        uint256 usedLim1;
        if (liqLimit > 0 && (l0 > 0 || l1 > 0)) {
            (actualLiqLimit, usedLim0, usedLim1) =
                AeroAdapterLib.increasePosition(ctx.nft, ctx.token0, ctx.token1, pos.limitTokenId, l0, l1);
        }

        shares = Math.mulDiv(actualLiqBase, S, liqBase);
        if (liqLimit > 0) {
            uint256 sharesLim = Math.mulDiv(actualLiqLimit, S, liqLimit);
            if (sharesLim < shares) shares = sharesLim;
        }
        if (shares > sHat) shares = sHat;
        if (shares == 0 || shares < minShares) revert SlippageShares(shares, minShares);

        // Track cumulative + per-account epoch-scoped locked shares & same-block taint (blocks M-1 & P12-H01/H02/H03)
        _recordSameBlockTaint(lockTaint, receiver, shares);
        if (insideLockup) {
            uint64 ep = aeroStream.lockupEpoch;
            LockTaint storage rt = lockTaint[receiver];
            if (rt.lockedEpoch != ep) {
                rt.lockedEpoch = ep;
                rt.lockedShares = shares;
                rt.harmLockedShares = shares;
            } else {
                rt.lockedShares += shares;
                rt.harmLockedShares += shares;
            }
            aeroStream.lockedMintShares += shares;
            aeroStream.totalHarmLockedShares += shares;
            if (actSup == 0 || aeroStream.lockedMintShares * 200 >= actSup) {
                aeroStream.hadLockedDeposit = true;
            }
        } else {
            // M-01(Final) Fix: !insideLockup strictly proves 0 lockup AERO remains pending
            aeroStream.hadLockedDeposit = false;
            _resetLockupEpoch(aeroStream);
        }

        uint256 reqIdle0 = Math.mulDiv(pos.idle0, shares, S, Math.Rounding.Ceil);
        uint256 reqIdle1 = Math.mulDiv(pos.idle1, shares, S, Math.Rounding.Ceil);
        // M-03(Final) Fix: prevent silent uint128 truncation on high-supply Tier-2 tokens
        if (reqIdle0 > type(uint128).max || reqIdle1 > type(uint128).max) revert SlippageShares(0, minShares);
        // P22-A1 Fix: block discrete-unit Ceil-vs-Floor amplification of `pos.idle0/1` & `limitTokenId` on small vaults
        if (
            (liqLimit > 0 || pos.idle0 > 0 || pos.idle1 > 0)
                && !StrategyMathLib.checkDepositAntiAmplification(
                    StrategyMathLib.DepositAntiAmpReq({
                        sqrtPriceX96: sqrtPriceX96,
                        baseLower: pos.baseLower,
                        baseUpper: pos.baseUpper,
                        liqBasePre: liqBase,
                        liqBasePost: liqBase + actualLiqBase,
                        limitLower: pos.limitLower,
                        limitUpper: pos.limitUpper,
                        liqLimit: liqLimit,
                        actualLiqLimit: actualLiqLimit,
                        idle0: pos.idle0,
                        idle1: pos.idle1,
                        reqIdle0: reqIdle0,
                        reqIdle1: reqIdle1,
                        shares: shares,
                        S: S
                    })
                )
        ) {
            revert SlippageShares(shares, minShares);
        }
        pos.idle0 += uint128(reqIdle0);
        pos.idle1 += uint128(reqIdle1);

        amount0Used = usedBase0 + usedLim0 + reqIdle0;
        amount1Used = usedBase1 + usedLim1 + reqIdle1;
        if (pull0 > amount0Used) IERC20(ctx.token0).safeTransfer(payer, pull0 - amount0Used);
        if (pull1 > amount1Used) IERC20(ctx.token1).safeTransfer(payer, pull1 - amount1Used);

        // P5-M01, P16-H02, P20-A1, P20-A2 & P22-A3 Fix: self-heal transiently unstaked AERO_EARNING mainTokenId ONLY
        // when spot & 5m TWAP are in range, outside 300-block grace, AND no FEE_EARNING switch is actively staged!
        if (
            pos.yieldState == ActiveYieldState.AERO_EARNING && ctx.gauge != address(0) && pos.mainTokenId != 0
                && spotTick >= pos.baseLower && spotTick < pos.baseUpper
                && block.number >= pos.restakeGraceUntilBlock
                && !TapeAnalyticsLib.isFeeSwitchStaged(pos, ctx.gauge, ctx.gaugeFactory)
                && OracleGuardLib.isTwap5mInRange(ctx.pool, pos.baseLower, pos.baseUpper)
                && !TapeAnalyticsLib.isGaugeZeroCapOrInactive(ctx.gauge, ctx.gaugeFactory)
        ) {
            (bool isStaked,,) =
                AeroAdapterLib.checkLockupStatus(address(this), ctx.gauge, ctx.gaugeFactory, pos.mainTokenId);
            if (!isStaked) {
                AeroAdapterLib.mergeStagingAndStakeMain(
                    ctx.nft, ctx.gauge, ctx.gaugeFactory, ctx.token0, ctx.token1, ctx.tickSpacing, pos, sqrtPriceX96
                );
                // P18-M02 Fix: reset epoch counters on unstaked -> staked transition (preserves hadLockedDeposit for deferred AERO)
                _resetLockupEpoch(aeroStream);
            }
        }
    }

    function _initialSeed(
        CoreVaultLogicLib.VaultCtx memory ctx,
        PositionState storage pos,
        StrategyParams storage params,
        FeedConfig storage feed0,
        FeedConfig storage feed1,
        address payer,
        uint256 amount0Desired,
        uint256 amount1Desired,
        uint256 minShares,
        uint256 existingDeadSupply,
        uint256 work0,
        uint256 work1
    ) internal returns (uint256 deadShares, uint256 shares, uint256 amount0Used, uint256 amount1Used) {
        (bool fair, int24 spotTick, int24 twapTick, string memory reason) = OracleGuardLib.checkOracleFairness(
            ctx.pool, ctx.oracleTier, params.twapWindow, params.maxDeviationTicks, feed0, feed1, ctx.sequencerFeed
        );
        if (!fair) revert RebalanceNotReady(reason);

        (int24 baseLower, int24 baseUpper) = StrategyMathLib.computeTargetRange(
            twapTick, spotTick, ctx.tickSpacing, params.halfWidthTicks, params.skewK
        );
        if (spotTick <= baseLower || spotTick >= baseUpper) {
            revert InitialRangeInactive(baseLower, spotTick, baseUpper);
        }

        uint8 dec0 = IERC20Metadata(ctx.token0).decimals();
        uint8 dec1 = IERC20Metadata(ctx.token1).decimals();
        uint128 deadLiq = StrategyMathLib.computeDeadLiquidityForDecimals(baseLower, baseUpper, dec0, dec1);
        (uint160 seedSqrt,,,,,) = ICLPool(ctx.pool).slot0();

        if (amount0Desired > 0) IERC20(ctx.token0).safeTransferFrom(payer, address(this), amount0Desired);
        if (amount1Desired > 0) IERC20(ctx.token1).safeTransferFrom(payer, address(this), amount1Desired);

        (uint176 tokenId, uint128 liq0, uint256 used0, uint256 used1) = AeroAdapterLib.mintPosition(
            ctx.nft,
            ctx.token0,
            ctx.token1,
            ctx.tickSpacing,
            baseLower,
            baseUpper,
            work0 + amount0Desired,
            work1 + amount1Desired
        );
        if (uint256(liq0) < uint256(deadLiq) * 100) {
            revert InitialSeedTooSmall(liq0, uint256(deadLiq) * 100);
        }

        amount0Used = used0 > work0 ? used0 - work0 : 0;
        amount1Used = used1 > work1 ? used1 - work1 : 0;
        if (amount0Desired > amount0Used) IERC20(ctx.token0).safeTransfer(payer, amount0Desired - amount0Used);
        if (amount1Desired > amount1Used) IERC20(ctx.token1).safeTransfer(payer, amount1Desired - amount1Used);
        if (work0 > used0) pos.idle0 += uint128(work0 - used0);
        if (work1 > used1) pos.idle1 += uint128(work1 - used1);

        pos.deadLiquidity = deadLiq;
        pos.mainTokenId = tokenId;
        pos.baseLower = baseLower;
        pos.baseUpper = baseUpper;
        pos.outOfRangeSide = 0;
        pos.outOfRangeSince = 0;
        pos.rebalanceAuctionStart = 0;
        pos.restakeGraceUntilBlock = 0;
        pos.stgEpoch = 0;
        pos.prevStgEpochMin = 0;
        pos.curStgEpochMin = 0;
        pos.lastRebalanceAt = uint40(block.timestamp);

        // P11-H03 Fix: mirror executeRebalance — transition AUTO vaults cleanly to FEE_EARNING if gauge is dead at seed/re-seed
        bool gaugeDead = TapeAnalyticsLib.isGaugeZeroCapOrInactive(ctx.gauge, ctx.gaugeFactory);
        if (params.yieldMode == YieldModeConfig.AUTO && gaugeDead) {
            pos.yieldState = ActiveYieldState.FEE_EARNING;
            pos.stagedMode = ActiveYieldState.FEE_EARNING;
            pos.stagedModeAt = 0;
        }
        if (pos.yieldState == ActiveYieldState.AERO_EARNING && !gaugeDead) {
            // P5-M01 Fix: pre-carve 0.40% staging withdrawal buffer at genesis when above dust threshold
            (uint176 stgId, uint256 r0, uint256 r1) = AeroAdapterLib.tryCarveStagingNft(
                ctx.nft, ctx.token0, ctx.token1, ctx.tickSpacing, baseLower, baseUpper, tokenId, seedSqrt, deadLiq
            );
            if (stgId != 0) {
                pos.stagingTokenId = stgId;
                pos.idle0 += uint128(r0);
                pos.idle1 += uint128(r1);
            }
            (uint256 sw0, uint256 sw1) =
                AeroAdapterLib.stakeNft(ctx.nft, ctx.gauge, ctx.gaugeFactory, ctx.token0, ctx.token1, tokenId);
            pos.idle0 += uint128(sw0);
            pos.idle1 += uint128(sw1);
        }
        AeroAdapterLib.recordStagingMutation(pos, 0, AeroAdapterLib.positionLiquidity(ctx.nft, pos.stagingTokenId));

        uint256 minDeadShares = uint256(deadLiq) * INITIAL_SHARE_MULTIPLIER;
        deadShares = minDeadShares > existingDeadSupply ? minDeadShares - existingDeadSupply : 0;
        (bool seedOk, uint128 userLiq, uint256 calcShares) = StrategyMathLib.computeReseedShares(
            StrategyMathLib.ReseedShareReq({
                seedSqrt: seedSqrt,
                baseLower: baseLower,
                baseUpper: baseUpper,
                deadLiq: deadLiq,
                liq0: liq0,
                work0: work0,
                work1: work1,
                used0: used0,
                used1: used1,
                amount0Used: amount0Used,
                amount1Used: amount1Used,
                existingDeadSupply: existingDeadSupply,
                deadBacking: existingDeadSupply + deadShares
            })
        );
        if (!seedOk) revert InitialSeedTooSmall(userLiq, uint256(deadLiq) * 100);
        shares = calcShares;
        if (shares == 0 || shares < minShares) revert SlippageShares(shares, minShares);
    }

    function _addBaseLiquidity(
        CoreVaultLogicLib.VaultCtx memory ctx,
        PositionState storage pos,
        uint256 b0,
        uint256 b1
    ) internal returns (uint128 addedLiq, uint256 used0, uint256 used1) {
        if (pos.yieldState == ActiveYieldState.FEE_EARNING) {
            return AeroAdapterLib.increasePosition(ctx.nft, ctx.token0, ctx.token1, pos.mainTokenId, b0, b1);
        }
        if (pos.stagingTokenId == 0) {
            (uint176 stgId, uint128 liq, uint256 u0, uint256 u1) = AeroAdapterLib.mintPosition(
                ctx.nft, ctx.token0, ctx.token1, ctx.tickSpacing, pos.baseLower, pos.baseUpper, b0, b1
            );
            pos.stagingTokenId = stgId;
            AeroAdapterLib.recordStagingMutation(pos, 0, liq);
            return (liq, u0, u1);
        }
        uint128 preStg = AeroAdapterLib.positionLiquidity(ctx.nft, pos.stagingTokenId);
        (addedLiq, used0, used1) =
            AeroAdapterLib.increasePosition(ctx.nft, ctx.token0, ctx.token1, pos.stagingTokenId, b0, b1);
        AeroAdapterLib.recordStagingMutation(pos, preStg, preStg + addedLiq);
    }

    function prepareWithdrawBeforeBurn(
        CoreVaultLogicLib.VaultCtx memory ctx,
        PositionState storage pos,
        AeroStreamState storage aeroStream,
        mapping(address => LockTaint) storage lockTaint,
        FeedConfig storage feed0,
        FeedConfig storage feed1,
        FeedConfig storage aeroFeed,
        uint256 S,
        uint256 actSup,
        address owner,
        uint256 ownerBal,
        uint256 shares,
        bool reimburseInAero
    ) public returns (WithdrawPlan memory plan) {
        pokeUnstakedFees(ctx, pos);

        // P12-H02 Fix: consume same-block taint and block atomic same-block back-run extraction of compLiq
        LockTaint storage ot = lockTaint[owner];
        uint64 curBlk = uint64(block.number);
        uint256 burnedSameBlock;
        if (ot.sameBlock == curBlk && ot.sameBlockShares > 0) {
            burnedSameBlock = shares < ot.sameBlockShares ? shares : ot.sameBlockShares;
            ot.sameBlockShares -= burnedSameBlock;
        }
        // P12-H02 & P19-M01 Fix: block same-block extraction after compLiq OR same-block flash-loan consolidation
        // (checked BEFORE remBase == 0 so 0.25% CONSOLIDATE_MAX_WAIT exits out of 0.40% staging buffer cannot bypass!)
        if (
            burnedSameBlock > 0
                && (
                    aeroStream.lastCompLiqBlock == uint48(block.number)
                        || aeroStream.lastConsolidateBlock == uint48(block.number)
                )
        ) {
            revert SameBlockCompLiqWithdraw();
        }

        // P12/P14 Fix: decoupled dual-semantic per-account lockup bounds:
        //   - burnedPreLock via locked-first `harmLockedShares`: prevents flash dilution AND wrapper deposit/withdraw cycle zeroing of preLockActSup!
        //   - guaranteedLockedBurned via pre-lock-first `lockedShares`: prevents honest pre-lock exits (incl. shared MetaVault) from clearing hadLockedDeposit!
        uint64 ep = aeroStream.lockupEpoch;
        uint256 ownerLocked = (ot.lockedEpoch == ep) ? ot.lockedShares : 0;
        if (ownerLocked > ownerBal) ownerLocked = ownerBal;
        uint256 ownerHarmLocked = (ot.lockedEpoch == ep) ? ot.harmLockedShares : 0;
        if (ownerHarmLocked > ownerBal) ownerHarmLocked = ownerBal;
        uint256 preLockBal = ownerBal - ownerLocked;
        uint256 burnedHarmLocked = shares < ownerHarmLocked ? shares : ownerHarmLocked;
        uint256 burnedPreLock = shares - burnedHarmLocked;
        uint256 guaranteedLockedBurned = shares > preLockBal ? shares - preLockBal : 0;

        // P9-F03 Fix: NEVER flush pre-existing unstreamedAero on full exit (blocks atomic/1-block reanchorIdleStream bypass!).
        // On full exit, clearing hadLockedDeposit before crediting NEW aeroDelta ensures newly harvested gauge AERO still
        // credits 100% instantly to the exiting sole LP while any pre-existing 6h stream stays frozen for future LPs.
        bool isFullExit = (shares == actSup && actSup > 0);

        uint128 liqMain = AeroAdapterLib.positionLiquidity(ctx.nft, pos.mainTokenId);
        uint128 liqStaging = AeroAdapterLib.positionLiquidity(ctx.nft, pos.stagingTokenId);
        uint128 liqBase = liqMain + liqStaging;
        uint128 liqLimit = AeroAdapterLib.positionLiquidity(ctx.nft, pos.limitTokenId);

        uint256 outIdle0 = Math.mulDiv(pos.idle0, shares, S);
        uint256 outIdle1 = Math.mulDiv(pos.idle1, shares, S);
        uint128 outLiqLimit = uint128(Math.mulDiv(liqLimit, shares, S));
        // P21-A4 Fix: exclude 6h-vesting early-exit `compLiq` from immediate withdrawal claims (closes 1-block sandwich!)
        uint128 lockedComp = AeroAdapterLib.lockedCompLiqRemaining(aeroStream);
        uint128 unlockedBase = liqBase > lockedComp ? liqBase - lockedComp : 0;
        uint128 outLiqBase = uint128(Math.mulDiv(unlockedBase, shares, S));

        pos.idle0 -= uint128(outIdle0);
        pos.idle1 -= uint128(outIdle1);
        plan.amount0Out = outIdle0;
        plan.amount1Out = outIdle1;

        if (outLiqLimit > 0) {
            (uint256 lim0, uint256 lim1, uint176 remLim) =
                AeroAdapterLib.decreaseAndCollect(ctx.nft, ctx.token0, ctx.token1, pos.limitTokenId, outLiqLimit, true);
            pos.limitTokenId = remLim;
            plan.amount0Out += lim0;
            plan.amount1Out += lim1;
        }

        uint128 fromStaging = outLiqBase <= liqStaging ? outLiqBase : liqStaging;
        if (fromStaging > 0) {
            (uint256 stg0, uint256 stg1, uint176 remStg) =
                AeroAdapterLib.decreaseAndCollect(ctx.nft, ctx.token0, ctx.token1, pos.stagingTokenId, fromStaging, true);
            pos.stagingTokenId = remStg;
            AeroAdapterLib.recordStagingMutation(pos, liqStaging, liqStaging - fromStaging);
            plan.amount0Out += stg0;
            plan.amount1Out += stg1;
        }

        uint128 remBase = outLiqBase - fromStaging;
        // H-01(B), P18-M02 & P19-H01 Fix: harvest mature gauge AERO BEFORE burning shares & unwind lockup taint cleanly
        if (remBase == 0 || pos.yieldState == ActiveYieldState.FEE_EARNING) {
            (uint256 aeroDelta, bool insideLockup) =
                AeroAdapterLib.claimMatureGaugeAero(ctx.gauge, ctx.gaugeFactory, ctx.aero, pos.mainTokenId);
            _settleAndUnwindIfLocked(
                ctx.gauge,
                aeroStream,
                ot,
                actSup,
                shares,
                aeroDelta,
                insideLockup,
                isFullExit,
                ownerLocked,
                guaranteedLockedBurned,
                ownerHarmLocked,
                burnedHarmLocked
            );
            if (remBase == 0) {
                return plan;
            }
            plan.remMainToDecrease = remBase;
            return plan;
        }

        (bool isStaked, bool stakeLocked, uint256 unlockBlock) =
            AeroAdapterLib.checkLockupStatus(address(this), ctx.gauge, ctx.gaugeFactory, pos.mainTokenId);
        if (!stakeLocked) {
            // P20-A2 Fix: if a mature withdrawal unstakes mainTokenId inside the 300-block post-unlock grace window,
            // persist restakeGraceUntilBlock so withdraw/deposit self-heal cannot bypass the 300-block unlocked guarantee!
            if (isStaked && unlockBlock > 0 && block.number < unlockBlock + CoreVaultLogicLib.CONSOLIDATE_UNLOCK_GRACE_BLOCKS)
            {
                pos.restakeGraceUntilBlock = uint48(unlockBlock + CoreVaultLogicLib.CONSOLIDATE_UNLOCK_GRACE_BLOCKS);
            }
            (uint256 aeroDelta, bool unstakedStillLocked, bool usedEmg) =
                AeroAdapterLib.unstakeOrClaimMature(ctx.gauge, ctx.gaugeFactory, ctx.aero, pos.mainTokenId);
            _settleAndUnwindIfLocked(
                ctx.gauge,
                aeroStream,
                ot,
                actSup,
                shares,
                aeroDelta,
                unstakedStillLocked,
                isFullExit,
                ownerLocked,
                guaranteedLockedBurned,
                ownerHarmLocked,
                burnedHarmLocked
            );
            plan.remMainToDecrease = remBase;
            plan.mainNeedsRestake = !usedEmg;
            plan.switchToFeeState = usedEmg;
        } else {
            uint256 penaltyAero =
                AeroAdapterLib.estimateEarlyPenaltyAero(address(this), ctx.gauge, ctx.gaugeFactory, pos.mainTokenId);
            // P20-A2 & P21-A1 Fix: preserve post-unlock grace ONLY on proven zero-emission gauges past half-lockup
            // (NEVER on block == depositBlock where deltaGrowth == 0 -> blocks permanent AERO unstaking DoS!)
            if (
                AeroAdapterLib.shouldArmEarlyGrace(ctx.gauge, ctx.gaugeFactory, pos.mainTokenId, penaltyAero)
                    && unlockBlock > 0 && block.number < unlockBlock + CoreVaultLogicLib.CONSOLIDATE_UNLOCK_GRACE_BLOCKS
            ) {
                pos.restakeGraceUntilBlock = uint48(unlockBlock + CoreVaultLogicLib.CONSOLIDATE_UNLOCK_GRACE_BLOCKS);
            }
            // P12-H01/H02 & P14-H02 Fix: compute harmAero strictly over pre-lockup shares using locked-first totalHarmLockedShares
            uint256 preLockActSup =
                actSup > aeroStream.totalHarmLockedShares ? actSup - aeroStream.totalHarmLockedShares : 0;
            uint256 harmAero;
            if (preLockActSup > 0) {
                uint256 remPreLock = preLockActSup > burnedPreLock ? preLockActSup - burnedPreLock : 0;
                harmAero = remPreLock > 0 ? Math.mulDiv(penaltyAero, remPreLock, preLockActSup, Math.Rounding.Ceil) : 0;
            } else if (actSup > shares) {
                harmAero = Math.mulDiv(penaltyAero, actSup - shares, actSup, Math.Rounding.Ceil);
            }

            uint128 compLiq = 0;
            if (harmAero > 0 && !reimburseInAero) {
                compLiq = OracleGuardLib.computeEarlyExitCompLiq(
                    OracleGuardLib.EarlyExitCompReq({
                        vault: address(this),
                        pool: ctx.pool,
                        token0: ctx.token0,
                        token1: ctx.token1,
                        aero: ctx.aero,
                        weth: ctx.weth,
                        aeroWethPool: ctx.aeroWethPool,
                        sequencerFeed: ctx.sequencerFeed,
                        baseLower: pos.baseLower,
                        baseUpper: pos.baseUpper,
                        probeLiq: AeroAdapterLib.positionLiquidity(ctx.nft, pos.mainTokenId),
                        feed0: feed0,
                        feed1: feed1,
                        aeroFeed: aeroFeed,
                        harmAero: harmAero
                    })
                );
                if (remBase <= compLiq) revert EarlyExitCompensationExceedsSlice(remBase, compLiq);
                if (compLiq > 0) {
                    aeroStream.lastCompLiqBlock = uint48(block.number);
                    AeroAdapterLib.lockEarlyExitCompLiq(aeroStream, compLiq, CoreVaultLogicLib.LOCKUP_STREAM_DURATION);
                }
            }

            (uint256 aeroDelta, bool usedEmg) =
                AeroAdapterLib.unstakeNft(ctx.gauge, ctx.gaugeFactory, ctx.aero, pos.mainTokenId, true);
            if (isFullExit) {
                aeroStream.hadLockedDeposit = false;
                _resetLockupEpoch(aeroStream);
            }
            // P10-L01 & P19-M02 Fix: evaluate post-burn materiality (`postActSup`) BEFORE crediting/resetting so
            // <0.5% locked depositors cannot snipe `reimburseInAero` instantaneously when a large pre-lock LP exits!
            uint256 postActSup = actSup > shares ? actSup - shares : 0;
            uint256 remLockedMint = aeroStream.lockedMintShares > guaranteedLockedBurned
                ? aeroStream.lockedMintShares - guaranteedLockedBurned
                : 0;
            bool postHasLocked = aeroStream.hadLockedDeposit
                || (remLockedMint > 0 && (postActSup == 0 || remLockedMint * 200 >= postActSup));
            bool keepLockedForHarm = (harmAero > 0 && reimburseInAero && postHasLocked && !isFullExit);
            bool keepLockedForDeferred =
                (postHasLocked && !isFullExit && AeroAdapterLib.hasDeferredEmissions(ctx.gauge, address(this)));
            CoreVaultLogicLib.creditHarvestedAero(aeroStream, actSup, aeroDelta);
            _resetLockupEpoch(aeroStream);
            if (keepLockedForHarm || keepLockedForDeferred) {
                aeroStream.hadLockedDeposit = true;
            } else if (aeroDelta == 0) {
                aeroStream.hadLockedDeposit = false;
            }

            plan.remMainToDecrease = remBase - compLiq;
            plan.harmAeroToPull = (harmAero > 0 && reimburseInAero) ? harmAero : 0;
            plan.mainNeedsRestake = !usedEmg;
            plan.switchToFeeState = usedEmg;
            plan.preserveLockedForDeferred = keepLockedForDeferred;
        }
    }

    function _settleAndUnwindIfLocked(
        address gauge,
        AeroStreamState storage aeroStream,
        LockTaint storage ot,
        uint256 actSup,
        uint256 shares,
        uint256 aeroDelta,
        bool stillLocked,
        bool isFullExit,
        uint256 ownerLocked,
        uint256 guaranteedLockedBurned,
        uint256 ownerHarmLocked,
        uint256 burnedHarmLocked
    ) private {
        if (isFullExit && !stillLocked) {
            aeroStream.hadLockedDeposit = false;
            _resetLockupEpoch(aeroStream);
        }
        bool prevLocked = aeroStream.hadLockedDeposit;
        CoreVaultLogicLib.creditHarvestedAero(aeroStream, actSup, aeroDelta);
        if (!stillLocked && aeroDelta == 0) {
            aeroStream.hadLockedDeposit = false;
            _resetLockupEpoch(aeroStream);
        } else if (stillLocked) {
            if (prevLocked) aeroStream.hadLockedDeposit = true;
            if (guaranteedLockedBurned > 0) {
                ot.lockedShares = ownerLocked - guaranteedLockedBurned;
                if (aeroStream.lockedMintShares > 0) {
                    uint256 dec = guaranteedLockedBurned >= aeroStream.lockedMintShares
                        ? aeroStream.lockedMintShares
                        : guaranteedLockedBurned;
                    aeroStream.lockedMintShares -= dec;
                }
            }
            uint256 postActSup = actSup > shares ? actSup - shares : 0;
            if (aeroStream.lockedMintShares > 0 && (postActSup == 0 || aeroStream.lockedMintShares * 200 >= postActSup))
            {
                aeroStream.hadLockedDeposit = true;
            } else if (guaranteedLockedBurned > 0 && !AeroAdapterLib.hasDeferredEmissions(gauge, address(this))) {
                aeroStream.hadLockedDeposit = false;
            }
            if (burnedHarmLocked > 0) {
                ot.harmLockedShares = ownerHarmLocked - burnedHarmLocked;
                uint256 decH = burnedHarmLocked >= aeroStream.totalHarmLockedShares
                    ? aeroStream.totalHarmLockedShares
                    : burnedHarmLocked;
                aeroStream.totalHarmLockedShares -= decH;
            }
        }
    }

    function finishWithdrawAfterBurn(
        CoreVaultLogicLib.VaultCtx memory ctx,
        PositionState storage pos,
        AeroStreamState storage aeroStream,
        WithdrawPlan memory plan,
        uint256 postBurnActSup,
        address payer,
        address receiver,
        uint256 amount0Min,
        uint256 amount1Min,
        bool isAutoYieldMode
    ) public returns (uint256 amount0Out, uint256 amount1Out) {
        if (plan.harmAeroToPull > 0) {
            IERC20(ctx.aero).safeTransferFrom(payer, address(this), plan.harmAeroToPull);
            CoreVaultLogicLib.creditHarvestedAero(aeroStream, postBurnActSup, plan.harmAeroToPull);
            if (plan.preserveLockedForDeferred) aeroStream.hadLockedDeposit = true;
        }

        amount0Out = plan.amount0Out;
        amount1Out = plan.amount1Out;

        if (plan.remMainToDecrease > 0) {
            (uint256 m0, uint256 m1,) = AeroAdapterLib.decreaseAndCollect(
                ctx.nft, ctx.token0, ctx.token1, pos.mainTokenId, plan.remMainToDecrease, false
            );
            amount0Out += m0;
            amount1Out += m1;
        }

        if (plan.mainNeedsRestake) {
            (uint160 curSqrt, int24 curTick,,,,) = ICLPool(ctx.pool).slot0();
            bool inActiveRange = (curTick >= pos.baseLower && curTick < pos.baseUpper);
            // Deterministic zero-cap/inactive + P20-A1/A2/A4 check:
            // - Never re-stake $0.001 deadLiquidity when emptied (postBurnActSup == 0 -> atomic re-seed on next entry!)
            // - Require 5m TWAP in range (blocks flash-swap OOR re-staking) and respect restakeGraceUntilBlock!
            if (
                postBurnActSup > 0 && inActiveRange && block.number >= pos.restakeGraceUntilBlock
                    && !TapeAnalyticsLib.isFeeSwitchStaged(pos, ctx.gauge, ctx.gaugeFactory)
                    && OracleGuardLib.isTwap5mInRange(ctx.pool, pos.baseLower, pos.baseUpper)
                    && !TapeAnalyticsLib.isGaugeZeroCapOrInactive(ctx.gauge, ctx.gaugeFactory)
            ) {
                // F-02 & P5-H01 Fix: pre-simulated 0.40% staging carve (NEVER decreases mainTokenId if simEst < 99%)
                if (pos.stagingTokenId == 0) {
                    (uint176 stgId, uint256 r0, uint256 r1) = AeroAdapterLib.tryCarveStagingNft(
                        ctx.nft,
                        ctx.token0,
                        ctx.token1,
                        ctx.tickSpacing,
                        pos.baseLower,
                        pos.baseUpper,
                        pos.mainTokenId,
                        curSqrt,
                        pos.deadLiquidity
                    );
                    if (stgId != 0) {
                        pos.stagingTokenId = stgId;
                        pos.idle0 += uint128(r0);
                        pos.idle1 += uint128(r1);
                        pos.lastConsolidateAt = uint40(block.timestamp);
                        AeroAdapterLib.recordStagingMutation(pos, 0, AeroAdapterLib.positionLiquidity(ctx.nft, stgId));
                    }
                }
                (uint256 sw0, uint256 sw1) = AeroAdapterLib.stakeNft(
                    ctx.nft, ctx.gauge, ctx.gaugeFactory, ctx.token0, ctx.token1, pos.mainTokenId
                );
                pos.idle0 += uint128(sw0);
                pos.idle1 += uint128(sw1);
                // P19-H01 Fix: start fresh lockup epoch on EVERY unstaked -> staked restake (preserving hadLockedDeposit!)
                _resetLockupEpoch(aeroStream);
            }
        } else if (plan.switchToFeeState && isAutoYieldMode) {
            pos.yieldState = ActiveYieldState.FEE_EARNING;
            pos.stagedMode = ActiveYieldState.FEE_EARNING;
            pos.stagedModeAt = 0;
        }

        if (amount0Out < amount0Min || amount1Out < amount1Min) {
            revert SlippageWithdraw(amount0Out, amount1Out, amount0Min, amount1Min);
        }
        if (amount0Out > 0) IERC20(ctx.token0).safeTransfer(receiver, amount0Out);
        if (amount1Out > 0) IERC20(ctx.token1).safeTransfer(receiver, amount1Out);
    }
}
