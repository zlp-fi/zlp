// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ICLPool, INonfungiblePositionManager} from "../interfaces/IAeroCL.sol";
import {ICLGauge, ICLGaugeFactory, ILeafVoter} from "../interfaces/IAeroGaugeAndTape.sol";
import {ActiveYieldState, AeroStreamState, ICoreVault, PositionState} from "../interfaces/IAeroALM.sol";
import {StrategyMathLib} from "./StrategyMathLib.sol";

/// @title AeroAdapterLib
/// @notice EIP-150 gas-guarded, balance-isolated external library wrappers for Aero NPM and CLGauge.
/// @dev State-mutating functions are `public` (linked DELEGATECALL in `CoreVault` context); view functions pass explicit `account`.
library AeroAdapterLib {
    using SafeERC20 for IERC20;

    uint256 internal constant MAX_PIPS = 1_000_000;
    uint256 internal constant Q128 = 1 << 128;
    uint256 internal constant GAUGE_GAS_HEADROOM = 400_000;
    uint40 internal constant STAGING_EPOCH_SEC = 900; // P21-A2: 15m fixed epochs -> 15m..30m residency (== DEAD_GAUGE_COOLDOWN < 45m MetaVault window!)

    error InsufficientGasForGaugeTape(uint256 gasLeft, uint256 requiredGas);
    error PositionInsideMinStakeBlocks(uint256 currentBlock, uint256 unlockBlock);
    error GaugeWithdrawFailed();

    /*//////////////////////////////////////////////////////////////
                    EIP-150 GAUGE TAPE GAS GUARD
    //////////////////////////////////////////////////////////////*/

    function requireGaugeGasBudget(address gaugeFactory) public view {
        if (gaugeFactory == address(0)) return;
        uint256 tapeLimit = ICLGaugeFactory(gaugeFactory).clGaugeTapeGasLimit();
        uint256 required = tapeLimit + GAUGE_GAS_HEADROOM;
        if (gasleft() < required) {
            revert InsufficientGasForGaugeTape(gasleft(), required);
        }
    }

    function checkLockupStatus(address account, address gauge, address gaugeFactory, uint256 tokenId)
        public
        view
        returns (bool isStaked, bool isLocked, uint256 unlockBlock)
    {
        if (gauge == address(0) || tokenId == 0) return (false, false, 0);
        isStaked = ICLGauge(gauge).stakedContains(account, tokenId);
        if (!isStaked) return (false, false, 0);

        uint256 depBlock = ICLGauge(gauge).depositBlock(tokenId);
        uint256 minBlocks = ICLGaugeFactory(gaugeFactory).minStakeBlocks(gauge);
        unlockBlock = depBlock + minBlocks;
        isLocked = block.number < unlockBlock;
    }

    /// @notice Exact early-withdraw AERO penalty that would be forfeited if `tokenId` were withdrawn at `block.number`.
    function estimateEarlyPenaltyAero(address account, address gauge, address gaugeFactory, uint256 tokenId)
        public
        view
        returns (uint256 penaltyAero)
    {
        if (gauge == address(0) || tokenId == 0) return 0;
        if (!ICLGauge(gauge).stakedContains(account, tokenId)) return 0;

        uint256 depBlock = ICLGauge(gauge).depositBlock(tokenId);
        ICLGaugeFactory.PenaltyConfig memory pCfg = ICLGaugeFactory(gaugeFactory).effectivePenaltyConfig(gauge);
        if (pCfg.penaltyRate == 0 || pCfg.minStakeBlocks == 0 || block.number >= depBlock + pCfg.minStakeBlocks) {
            return 0;
        }

        // P6-B-H01 Fix: live Aero CLGauge.earned() already subtracts early-withdraw penalty (returning 0 at 100% penalty!).
        // Mirror CLGauge._earned(_tokenId, _rewardGrowthGlobalX128) directly to compute exact pre-penalty grossReward.
        address pool = ICLGauge(gauge).pool();
        uint256 rewardGrowthGlobalX128 = ICLPool(pool).rewardGrowthGlobalX128();
        uint256 stakedLiq = ICLPool(pool).stakedLiquidity();
        if (stakedLiq > 0) {
            uint256 projected = ILeafVoter(ICLGauge(gauge).voter()).projectedCumulativeRewardShare(gauge);
            uint256 lastCum = ICLGauge(gauge).lastCumulativeRewardShare();
            if (projected > lastCum) {
                unchecked {
                    rewardGrowthGlobalX128 += Math.mulDiv(projected - lastCum, Q128, stakedLiq);
                }
            }
        }
        (,,,,, int24 tickLower, int24 tickUpper, uint128 liquidity,,,,) =
            INonfungiblePositionManager(ICLGauge(gauge).nft()).positions(tokenId);
        if (liquidity == 0) return 0;
        uint256 insideX128 = ICLPool(pool).getRewardGrowthInside(tickLower, tickUpper, rewardGrowthGlobalX128);
        uint256 deltaGrowth;
        unchecked {
            deltaGrowth = insideX128 - ICLGauge(gauge).rewardGrowthInside(tokenId);
        }
        uint256 grossReward = Math.mulDiv(deltaGrowth, liquidity, Q128);
        // P21-A1 Fix: Ceil rounding ensures non-zero early accrued rewards never round down to 0
        penaltyAero = Math.mulDiv(grossReward, pCfg.penaltyRate, MAX_PIPS, Math.Rounding.Ceil);
    }

    /// @notice P21-A1 Fix: guards zero-emission early-unstake grace arming so same-block `B` back-runs
    ///         (where `deltaGrowth == 0`) or `penaltyRate == 0` gauges NEVER permanently unstake `mainTokenId`.
    function shouldArmEarlyGrace(address gauge, address gaugeFactory, uint256 tokenId, uint256 penaltyAero)
        public
        view
        returns (bool)
    {
        if (penaltyAero > 0 || gauge == address(0) || tokenId == 0) return false;
        ICLGaugeFactory.PenaltyConfig memory pCfg = ICLGaugeFactory(gaugeFactory).effectivePenaltyConfig(gauge);
        if (pCfg.penaltyRate == 0 || pCfg.minStakeBlocks == 0) return false;
        uint256 depBlock = ICLGauge(gauge).depositBlock(tokenId);
        return block.number > depBlock && block.number >= depBlock + (pCfg.minStakeBlocks + 1) / 2;
    }

    /// @notice P21-A4 Fix: returns currently locked portion of 6h-vesting early-exit `compLiq`.
    function lockedCompLiqRemaining(AeroStreamState storage aeroStream) public view returns (uint128) {
        uint128 rem = aeroStream.lockedCompLiq;
        if (rem == 0 || block.timestamp >= aeroStream.compLockFinish) return 0;
        uint256 dur = uint256(aeroStream.compLockFinish) - uint256(aeroStream.compLockUpdate);
        if (dur == 0) return 0;
        uint256 left = uint256(aeroStream.compLockFinish) - block.timestamp;
        return uint128(Math.mulDiv(rem, left, dur, Math.Rounding.Ceil));
    }

    /// @notice P21-A4 Fix: value-weighted 6h linear lock on newly retained early-exit `compLiq`.
    function lockEarlyExitCompLiq(AeroStreamState storage aeroStream, uint128 compLiq, uint32 duration) public {
        if (compLiq == 0) return;
        uint128 prevRem = lockedCompLiqRemaining(aeroStream);
        uint256 prevLeft = prevRem > 0 && block.timestamp < aeroStream.compLockFinish
            ? uint256(aeroStream.compLockFinish) - block.timestamp
            : 0;
        uint256 newTot = uint256(prevRem) + uint256(compLiq);
        uint256 wDur = (uint256(prevRem) * prevLeft + uint256(compLiq) * uint256(duration)) / newTot;
        if (wDur == 0) wDur = 1;
        if (wDur > duration) wDur = duration;
        aeroStream.lockedCompLiq = newTot > type(uint128).max ? type(uint128).max : uint128(newTot);
        aeroStream.compLockUpdate = uint40(block.timestamp);
        aeroStream.compLockFinish = uint40(block.timestamp + wDur);
    }

    /// @notice P21-A4 & P24-A3 Fix: scales active 6h `compLiq` lock by exact per-1e15-L token1 value ratio across
    ///         rebalances (zero sub-satoshi truncation; independent of folded/created `limitTokenId` & `idle0/1`).
    function scaleLockedCompLiq(
        AeroStreamState storage aeroStream,
        uint128 prevComp,
        uint256 oldUnitVal,
        uint256 newUnitVal,
        uint128 newBaseLiq
    ) public {
        if (prevComp == 0) return;
        if (oldUnitVal == 0 || newUnitVal == 0 || newBaseLiq == 0) {
            aeroStream.lockedCompLiq = 0;
            return;
        }
        uint256 scaled = Math.mulDiv(prevComp, oldUnitVal, newUnitVal);
        if (scaled >= newBaseLiq) scaled = newBaseLiq - 1;
        aeroStream.lockedCompLiq = uint128(scaled);
        aeroStream.compLockUpdate = uint40(block.timestamp);
    }

    /*//////////////////////////////////////////////////////////////
                    ISOLATED GAUGE INTERACTIONS
    //////////////////////////////////////////////////////////////*/

    /// @notice Stakes `tokenId` in `gauge`. Any owed LP fees swept during `gauge.deposit` are returned as `(swept0, swept1)`.
    function stakeNft(address nft, address gauge, address gaugeFactory, address token0, address token1, uint256 tokenId)
        public
        returns (uint256 swept0, uint256 swept1)
    {
        requireGaugeGasBudget(gaugeFactory);
        uint256 bal0Before = IERC20(token0).balanceOf(address(this));
        uint256 bal1Before = IERC20(token1).balanceOf(address(this));

        INonfungiblePositionManager(nft).approve(gauge, tokenId);
        ICLGauge(gauge).deposit(tokenId);

        swept0 = IERC20(token0).balanceOf(address(this)) - bal0Before;
        swept1 = IERC20(token1).balanceOf(address(this)) - bal1Before;
    }

    /// @notice Claims mature AERO emissions without ever forfeiting early-withdraw rewards.
    function claimMatureGaugeAero(address gauge, address gaugeFactory, address aero, uint256 tokenId)
        public
        returns (uint256 aeroClaimed, bool insideLockup)
    {
        if (gauge == address(0)) return (0, false);
        requireGaugeGasBudget(gaugeFactory);

        (bool isStaked, bool isLocked,) = checkLockupStatus(address(this), gauge, gaugeFactory, tokenId);
        if (isStaked) {
            if (isLocked) return (0, true);

            uint256 aeroBefore = IERC20(aero).balanceOf(address(this));
            uint256[] memory ids = new uint256[](1);
            ids[0] = tokenId;
            bool failed;
            try ICLGauge(gauge).claimEmissions(address(this), address(this), ids) {} catch {
                if (gasleft() < 200_000) revert InsufficientGasForGaugeTape(gasleft(), 200_000);
                failed = true;
            }
            uint256 aeroAfter = IERC20(aero).balanceOf(address(this));
            // M-01(Final) Fix: whenever claim returns 0 delta (reverted OR deferred below MIN_REDEEM_AMOUNT),
            // check earned() so (0, false) strictly guarantees 0 pending lockup emissions.
            if (aeroAfter == aeroBefore) {
                try ICLGauge(gauge).earned(address(this), ids) returns (uint256 pend) {
                    if (pend > 0) return (0, true);
                } catch {
                    if (failed) return (0, true);
                }
            }
            return (aeroAfter - aeroBefore, false);
        }

        // Sweep any account-level deferred emissions when unstaked
        uint256 deferred = ICLGauge(gauge).deferredEmissions(address(this));
        if (deferred > 0) {
            uint256 aeroBefore = IERC20(aero).balanceOf(address(this));
            uint256[] memory emptyIds = new uint256[](0);
            bool failed;
            try ICLGauge(gauge).claimEmissions(address(this), address(this), emptyIds) {} catch {
                if (gasleft() < 200_000) revert InsufficientGasForGaugeTape(gasleft(), 200_000);
                failed = true;
            }
            uint256 aeroAfter = IERC20(aero).balanceOf(address(this));
            if (aeroAfter == aeroBefore) {
                if (failed || ICLGauge(gauge).deferredEmissions(address(this)) > 0) return (0, true);
            }
            return (aeroAfter - aeroBefore, false);
        }
        return (0, false);
    }

    /// @notice Unstakes `tokenId` from `gauge` with EIP-150 gas guard and `emergencyWithdraw` fallback.
    function unstakeNft(address gauge, address gaugeFactory, address aero, uint256 tokenId, bool allowEarly)
        public
        returns (uint256 aeroClaimed, bool usedEmergency)
    {
        requireGaugeGasBudget(gaugeFactory);
        (bool isStaked, bool isLocked, uint256 unlockBlock) =
            checkLockupStatus(address(this), gauge, gaugeFactory, tokenId);
        if (!isStaked) return (0, false);
        if (isLocked && !allowEarly) {
            revert PositionInsideMinStakeBlocks(block.number, unlockBlock);
        }

        uint256 aeroBefore = IERC20(aero).balanceOf(address(this));
        try ICLGauge(gauge).withdraw(tokenId) {
            usedEmergency = false;
        } catch {
            if (ICLGaugeFactory(gaugeFactory).emergencyWithdrawEnabled()) {
                ICLGauge(gauge).emergencyWithdraw(tokenId);
                usedEmergency = true;
            } else {
                revert GaugeWithdrawFailed();
            }
        }
        uint256 aeroAfter = IERC20(aero).balanceOf(address(this));
        aeroClaimed = aeroAfter - aeroBefore;
    }

    /// @notice P19-LM01 Fix: unstakes `tokenId` if staked (checking residual `deferredEmissions`), or sweeps
    ///         account-level `deferredEmissions` when already unstaked so `hadLockedDeposit` never clears prematurely.
    function unstakeOrClaimMature(address gauge, address gaugeFactory, address aero, uint256 tokenId)
        public
        returns (uint256 aeroDelta, bool stillLocked, bool usedEmg)
    {
        if (gauge == address(0) || tokenId == 0) return (0, false, false);
        (bool isStaked,,) = checkLockupStatus(address(this), gauge, gaugeFactory, tokenId);
        if (isStaked) {
            (aeroDelta, usedEmg) = unstakeNft(gauge, gaugeFactory, aero, tokenId, false);
            stillLocked = (ICLGauge(gauge).deferredEmissions(address(this)) > 0);
        } else {
            (aeroDelta, stillLocked) = claimMatureGaugeAero(gauge, gaugeFactory, aero, tokenId);
        }
    }

    function hasDeferredEmissions(address gauge, address account) public view returns (bool) {
        return gauge != address(0) && ICLGauge(gauge).deferredEmissions(account) > 0;
    }

    /*//////////////////////////////////////////////////////////////
                NONFUNGIBLE POSITION MANAGER HELPERS
    //////////////////////////////////////////////////////////////*/

    function positionLiquidity(address nft, uint256 tokenId) public view returns (uint128 liquidity) {
        if (tokenId == 0) return 0;
        (,,,,,,, liquidity,,,,) = INonfungiblePositionManager(nft).positions(tokenId);
    }

    /// @notice Collects owed fees/principal from an unstaked NFT and measures exact balance deltas.
    function collectAllUnstaked(address nft, address token0, address token1, uint256 tokenId)
        public
        returns (uint256 collected0, uint256 collected1)
    {
        if (tokenId == 0) return (0, 0);
        uint256 bal0Before = IERC20(token0).balanceOf(address(this));
        uint256 bal1Before = IERC20(token1).balanceOf(address(this));

        INonfungiblePositionManager(nft).collect(
            INonfungiblePositionManager.CollectParams({
                tokenId: tokenId,
                recipient: address(this),
                amount0Max: type(uint128).max,
                amount1Max: type(uint128).max
            })
        );

        collected0 = IERC20(token0).balanceOf(address(this)) - bal0Before;
        collected1 = IERC20(token1).balanceOf(address(this)) - bal1Before;
    }

    function mintPosition(
        address nft,
        address token0,
        address token1,
        int24 tickSpacing,
        int24 tickLower,
        int24 tickUpper,
        uint256 amount0Desired,
        uint256 amount1Desired
    ) public returns (uint176 tokenId, uint128 liquidity, uint256 used0, uint256 used1) {
        if (amount0Desired > 0) IERC20(token0).forceApprove(nft, amount0Desired);
        if (amount1Desired > 0) IERC20(token1).forceApprove(nft, amount1Desired);

        (uint256 rawId, uint128 liq, uint256 u0, uint256 u1) = INonfungiblePositionManager(nft).mint(
            INonfungiblePositionManager.MintParams({
                token0: token0,
                token1: token1,
                tickSpacing: tickSpacing,
                tickLower: tickLower,
                tickUpper: tickUpper,
                amount0Desired: amount0Desired,
                amount1Desired: amount1Desired,
                amount0Min: 0,
                amount1Min: 0,
                recipient: address(this),
                deadline: block.timestamp,
                sqrtPriceX96: 0
            })
        );

        if (amount0Desired > u0) IERC20(token0).forceApprove(nft, 0);
        if (amount1Desired > u1) IERC20(token1).forceApprove(nft, 0);

        tokenId = uint176(rawId);
        liquidity = liq;
        used0 = u0;
        used1 = u1;
    }

    function increasePosition(
        address nft,
        address token0,
        address token1,
        uint256 tokenId,
        uint256 amount0Desired,
        uint256 amount1Desired
    ) public returns (uint128 liquidity, uint256 used0, uint256 used1) {
        if (amount0Desired > 0) IERC20(token0).forceApprove(nft, amount0Desired);
        if (amount1Desired > 0) IERC20(token1).forceApprove(nft, amount1Desired);

        (liquidity, used0, used1) = INonfungiblePositionManager(nft).increaseLiquidity(
            INonfungiblePositionManager.IncreaseLiquidityParams({
                tokenId: tokenId,
                amount0Desired: amount0Desired,
                amount1Desired: amount1Desired,
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp
            })
        );

        if (amount0Desired > used0) IERC20(token0).forceApprove(nft, 0);
        if (amount1Desired > used1) IERC20(token1).forceApprove(nft, 0);
    }

    /// @notice Decreases `liquidityToRemove` from an unstaked NFT, collects all owed tokens, and burns if empty.
    function decreaseAndCollect(
        address nft,
        address token0,
        address token1,
        uint176 tokenId,
        uint128 liquidityToRemove,
        bool burnIfEmpty
    ) public returns (uint256 collected0, uint256 collected1, uint176 remainingTokenId) {
        remainingTokenId = tokenId;
        if (liquidityToRemove > 0) {
            INonfungiblePositionManager(nft).decreaseLiquidity(
                INonfungiblePositionManager.DecreaseLiquidityParams({
                    tokenId: tokenId,
                    liquidity: liquidityToRemove,
                    amount0Min: 0,
                    amount1Min: 0,
                    deadline: block.timestamp
                })
            );
        }
        (collected0, collected1) = collectAllUnstaked(nft, token0, token1, tokenId);

        if (burnIfEmpty && positionLiquidity(nft, tokenId) == 0) {
            INonfungiblePositionManager(nft).burn(tokenId);
            remainingTokenId = 0;
        }
    }

    /// @notice P5-H01 Fix: pre-simulates floored decrease + re-mint at `sqrtP` BEFORE burning liquidity so boundary
    ///         sqrtPriceX96 (`sqrtLower + 1` / `sqrtUpper - 1`) can NEVER evacuate active LP into unearning `idle0`/`idle1`.
    function canMigrateLiquidity(uint160 sqrtP, int24 baseLower, int24 baseUpper, uint128 moveLiq)
        public
        pure
        returns (bool)
    {
        if (moveLiq < 1_000) return true;
        (uint256 sim0, uint256 sim1) =
            StrategyMathLib.getAmountsForLiquidity(sqrtP, baseLower, baseUpper, moveLiq, false);
        uint128 simEst = StrategyMathLib.getLiquidityForAmounts(sqrtP, baseLower, baseUpper, sim0, sim1);
        return uint256(simEst) >= (uint256(moveLiq) * 99) / 100;
    }

    /// @notice P5-H01 & P5-M01 Fix: pre-simulates and carves a 0.40% (1/250) unstaked withdrawal buffer from unstaked
    ///         `mainTokenId` into `stagingTokenId` ONLY if >= 99% of `carveLiq` re-mints cleanly at `curSqrt`.
    function tryCarveStagingNft(
        address nft,
        address token0,
        address token1,
        int24 tickSpacing,
        int24 baseLower,
        int24 baseUpper,
        uint176 mainTokenId,
        uint160 curSqrt,
        uint128 deadLiquidity
    ) public returns (uint176 stgId, uint256 rem0, uint256 rem1) {
        uint128 liqMain = positionLiquidity(nft, mainTokenId);
        uint128 carveLiq = liqMain / 250;
        if (carveLiq < 1_000 || uint256(liqMain) <= uint256(deadLiquidity) * 500) return (0, 0, 0);
        if (!canMigrateLiquidity(curSqrt, baseLower, baseUpper, carveLiq)) return (0, 0, 0);

        (uint256 c0, uint256 c1,) = decreaseAndCollect(nft, token0, token1, mainTokenId, carveLiq, false);
        uint256 u0;
        uint256 u1;
        (stgId,, u0, u1) = mintPosition(nft, token0, token1, tickSpacing, baseLower, baseUpper, c0, c1);
        rem0 = c0 > u0 ? c0 - u0 : 0;
        rem1 = c1 > u1 ? c1 - u1 : 0;
    }

    /// @notice P11-H01 helper: checks target CoreVault spotTick in `[baseLower, baseUpper)` without pulling `PositionState` decoder into ExecLibs.
    function isTargetSpotInRange(address coreVault) public view returns (bool) {
        ICoreVault cv = ICoreVault(coreVault);
        PositionState memory pos = cv.getPositionState();
        (, int24 spotTick,,,,) = ICLPool(cv.POOL()).slot0();
        return spotTick >= pos.baseLower && spotTick < pos.baseUpper;
    }

    /// @notice P8-H01 Fix: returns true when `coreVault` is unseeded or emptied (`activeSupply == 0`) & OOR/unstaked.
    function willReseedTarget(address coreVault, address gaugeFactory) public view returns (bool) {
        ICoreVault cv = ICoreVault(coreVault);
        if (cv.totalSupply() == 0) return true;
        if (cv.activeSupply() != 0) return false;
        PositionState memory pos = cv.getPositionState();
        (, int24 spotTick,,,,) = ICLPool(cv.POOL()).slot0();
        return needsEmptiedReseed(
            coreVault,
            cv.GAUGE(),
            gaugeFactory,
            pos.baseLower,
            pos.baseUpper,
            pos.yieldState == ActiveYieldState.AERO_EARNING,
            pos.mainTokenId,
            spotTick,
            pos.idle0 > 0 || pos.idle1 > 0 || pos.limitTokenId != 0
        );
    }

    /// @notice P8-H01 & P22-A1 Fix: returns true when an emptied vault (`activeSupply == 0`) is OOR, unstaked with a
    ///         live gauge, or carrying leftover `idle0/1` / `limitTokenId` dust, so the next deposit atomically re-seeds.
    function needsEmptiedReseed(
        address vault,
        address gauge,
        address gaugeFactory,
        int24 baseLower,
        int24 baseUpper,
        bool isAeroMode,
        uint176 mainTokenId,
        int24 spotTick,
        bool hasDust
    ) public view returns (bool) {
        if (hasDust || spotTick < baseLower || spotTick >= baseUpper) return true;
        if (isAeroMode && gauge != address(0) && gaugeFactory != address(0) && mainTokenId != 0) {
            bool staked = ICLGauge(gauge).stakedContains(vault, mainTokenId);
            // P9-L01 & P11-H03 Fix: match TapeAnalyticsLib.isGaugeZeroCapOrInactive (include voter activation!)
            // and ALSO re-seed if an emptied vault's deadLiq NFT is still stuck staked inside a dead gauge.
            address voter = ICLGauge(gauge).voter();
            bool gaugeLive = !ICLGaugeFactory(gaugeFactory).emergencyWithdrawEnabled()
                && ICLGaugeFactory(gaugeFactory).isGauge(gauge)
                && ICLGaugeFactory(gaugeFactory).emissionCap(gauge) > 0
                && voter != address(0)
                && ILeafVoter(voter).isActivated(gauge);
            if (!staked && gaugeLive) return true;
            if (staked && !gaugeLive) return true;
        }
        return false;
    }

    /// @notice P8-H01 Fix: unwinds all stale dead-liquidity NFTs of an emptied (`activeSupply == 0`) CoreVault for re-seeding.
    function unwindAllForReseed(
        address nft,
        address gauge,
        address gaugeFactory,
        address aero,
        address token0,
        address token1,
        uint176 mainId,
        uint176 stagingId,
        uint176 limitId
    ) public returns (uint256 amt0, uint256 amt1, uint256 aeroClaimed) {
        if (mainId != 0) {
            if (gauge != address(0)) {
                (aeroClaimed,) = unstakeNft(gauge, gaugeFactory, aero, mainId, true);
            }
            uint128 mLiq = positionLiquidity(nft, mainId);
            (uint256 m0, uint256 m1,) = decreaseAndCollect(nft, token0, token1, mainId, mLiq, true);
            amt0 += m0;
            amt1 += m1;
        }
        if (stagingId != 0) {
            uint128 sLiq = positionLiquidity(nft, stagingId);
            (uint256 s0, uint256 s1,) = decreaseAndCollect(nft, token0, token1, stagingId, sLiq, true);
            amt0 += s0;
            amt1 += s1;
        }
        if (limitId != 0) {
            uint128 lLiq = positionLiquidity(nft, limitId);
            (uint256 l0, uint256 l1,) = decreaseAndCollect(nft, token0, token1, limitId, lLiq, true);
            amt0 += l0;
            amt1 += l1;
        }
    }

    function computeTotalUnderlying(address pool, address nft, PositionState storage pos)
        public
        view
        returns (uint256 total0, uint256 total1)
    {
        (uint160 sqrtPriceX96,,,,,) = ICLPool(pool).slot0();
        uint128 liqBase = positionLiquidity(nft, pos.mainTokenId) + positionLiquidity(nft, pos.stagingTokenId);
        uint128 liqLimit = positionLiquidity(nft, pos.limitTokenId);

        uint256 base0;
        uint256 base1;
        if (liqBase > 0) {
            (base0, base1) =
                StrategyMathLib.getAmountsForLiquidity(sqrtPriceX96, pos.baseLower, pos.baseUpper, liqBase, false);
        }
        uint256 lim0;
        uint256 lim1;
        if (liqLimit > 0) {
            (lim0, lim1) =
                StrategyMathLib.getAmountsForLiquidity(sqrtPriceX96, pos.limitLower, pos.limitUpper, liqLimit, false);
        }
        total0 = base0 + lim0 + uint256(pos.idle0);
        total1 = base1 + lim1 + uint256(pos.idle1);
    }

    function computePendingAero(
        address vault,
        address gauge,
        address gaugeFactory,
        PositionState storage pos,
        AeroStreamState storage aeroStream,
        uint256 bal,
        uint256 actSup,
        uint256 userClaimable,
        uint256 userDebtX36
    ) public view returns (uint256 totalPending) {
        uint256 perShare = aeroStream.aeroPerShareX36;
        if (aeroStream.unstreamedAero > 0 && actSup > 0) {
            uint256 end = block.timestamp < aeroStream.streamPeriodFinish
                ? block.timestamp
                : uint256(aeroStream.streamPeriodFinish);
            if (end > aeroStream.lastStreamUpdate) {
                if (end >= aeroStream.streamPeriodFinish) {
                    perShare += Math.mulDiv(aeroStream.unstreamedAero, 1e36, actSup);
                } else {
                    uint256 dt = end - aeroStream.lastStreamUpdate;
                    uint256 dripped = Math.mulDiv(aeroStream.rewardRateX36, dt, 1e36);
                    if (dripped > aeroStream.unstreamedAero) dripped = aeroStream.unstreamedAero;
                    perShare += Math.mulDiv(dripped, 1e36, actSup);
                }
            }
        }
        totalPending = userClaimable + Math.mulDiv(bal, perShare - userDebtX36, 1e36);

        if (gauge != address(0) && actSup > 0) {
            (bool isStaked, bool stakeLocked,) = checkLockupStatus(vault, gauge, gaugeFactory, pos.mainTokenId);
            if (isStaked && !stakeLocked && pos.mainTokenId != 0) {
                uint256[] memory ids = new uint256[](1);
                ids[0] = pos.mainTokenId;
                try ICLGauge(gauge).earned(vault, ids) returns (uint256 gaugeEarned) {
                    totalPending += Math.mulDiv(gaugeEarned, bal, actSup);
                } catch {}
            } else if (!isStaked) {
                // P16-M01 Fix: include unstaked account-level deferredEmissions so MetaVault/AutoCompoundVault
                // pre-deposit guards always sweep & compound deferred AERO before minting new shares!
                try ICLGauge(gauge).deferredEmissions(vault) returns (uint256 deferred) {
                    totalPending += Math.mulDiv(deferred, bal, actSup);
                } catch {}
            }
        }
    }

    /// @notice P16-H02 defense-in-depth & EIP-170 consolidation helper: merges excess unstaked staging liquidity
    ///         (keeping the permanent 0.40% withdrawal buffer) OR carves a 0.40% buffer when staging == 0, then stakes mainTokenId.
    function mergeStagingAndStakeMain(
        address nft,
        address gauge,
        address gaugeFactory,
        address token0,
        address token1,
        int24 tickSpacing,
        PositionState storage pos,
        uint160 curSqrt
    ) public {
        if (pos.stagingTokenId != 0) {
            uint128 liqMain = positionLiquidity(nft, pos.mainTokenId);
            uint128 liqStaging = positionLiquidity(nft, pos.stagingTokenId);
            uint128 totalBase = liqMain + liqStaging;
            uint128 targetBuf = uint256(totalBase) > uint256(pos.deadLiquidity) * 500 ? totalBase / 250 : 0;
            uint128 moveLiq = liqStaging > targetBuf ? liqStaging - targetBuf : 0;
            if (moveLiq > 0 && canMigrateLiquidity(curSqrt, pos.baseLower, pos.baseUpper, moveLiq)) {
                (uint256 f0, uint256 f1) = collectAllUnstaked(nft, token0, token1, pos.stagingTokenId);
                pos.idle0 += uint128(f0);
                pos.idle1 += uint128(f1);
                (uint256 s0, uint256 s1, uint176 remStg) =
                    decreaseAndCollect(nft, token0, token1, pos.stagingTokenId, moveLiq, moveLiq == liqStaging);
                pos.stagingTokenId = remStg;
                recordStagingMutation(pos, liqStaging, liqStaging - moveLiq);
                if (StrategyMathLib.getLiquidityForAmounts(curSqrt, pos.baseLower, pos.baseUpper, s0, s1) > 0) {
                    (, uint256 u0, uint256 u1) = increasePosition(nft, token0, token1, pos.mainTokenId, s0, s1);
                    if (s0 > u0) pos.idle0 += uint128(s0 - u0);
                    if (s1 > u1) pos.idle1 += uint128(s1 - u1);
                } else {
                    pos.idle0 += uint128(s0);
                    pos.idle1 += uint128(s1);
                }
                pos.lastConsolidateAt = uint40(block.timestamp);
            }
        } else {
            (uint176 stgId, uint256 r0, uint256 r1) = tryCarveStagingNft(
                nft, token0, token1, tickSpacing, pos.baseLower, pos.baseUpper, pos.mainTokenId, curSqrt, pos.deadLiquidity
            );
            if (stgId != 0) {
                pos.stagingTokenId = stgId;
                pos.idle0 += uint128(r0);
                pos.idle1 += uint128(r1);
                pos.lastConsolidateAt = uint40(block.timestamp);
                recordStagingMutation(pos, 0, positionLiquidity(nft, stgId));
            }
        }
        (uint256 sw0, uint256 sw1) = stakeNft(nft, gauge, gaugeFactory, token0, token1, pos.mainTokenId);
        pos.idle0 += uint128(sw0);
        pos.idle1 += uint128(sw1);
    }

    /// @notice P20-B1 & P21-A2 Fix: monotonic fixed-epoch (15m) sliding-window minimum of `stagingTokenId` liquidity.
    ///         Timer resets are mathematically impossible (`ep = block.timestamp / 900`), settling in 15m..30m (< 45m MetaVault window)
    ///         while staying 100% immune to flash deposits and 2x-jump reset attacks!
    function recordStagingMutation(PositionState storage pos, uint128 preStg, uint128 postStg) public {
        uint40 ep = uint40(block.timestamp / STAGING_EPOCH_SEC);
        uint128 minBoth = preStg < postStg ? preStg : postStg;
        if (pos.stgEpoch == 0) {
            pos.stgEpoch = ep;
            pos.prevStgEpochMin = 0;
            pos.curStgEpochMin = minBoth;
        } else if (ep == pos.stgEpoch) {
            if (minBoth < pos.curStgEpochMin) pos.curStgEpochMin = minBoth;
        } else if (ep == pos.stgEpoch + 1) {
            pos.prevStgEpochMin = pos.curStgEpochMin;
            pos.curStgEpochMin = minBoth;
            pos.stgEpoch = ep;
        } else {
            pos.prevStgEpochMin = preStg;
            pos.curStgEpochMin = minBoth;
            pos.stgEpoch = ep;
        }
    }

    function effectiveSettledStagingLiq(address nft, PositionState storage pos) public view returns (uint128) {
        uint128 curStg = positionLiquidity(nft, pos.stagingTokenId);
        if (pos.stgEpoch == 0) return 0;
        uint40 ep = uint40(block.timestamp / STAGING_EPOCH_SEC);
        uint128 m = curStg;
        if (ep == pos.stgEpoch) {
            if (pos.curStgEpochMin < m) m = pos.curStgEpochMin;
            if (pos.prevStgEpochMin < m) m = pos.prevStgEpochMin;
        } else if (ep == pos.stgEpoch + 1) {
            if (pos.curStgEpochMin < m) m = pos.curStgEpochMin;
        }
        return m;
    }

    /// @notice Unwinds staging, limit, and main NFTs during rebalance (returns AERO claim status for `settlePostClaim`).
    function unwindPositionsForRebalance(
        address nft,
        address gauge,
        address gaugeFactory,
        address aero,
        address token0,
        address token1,
        PositionState storage pos
    ) public returns (uint256 work0, uint256 work1, uint256 aeroDelta, bool stillLocked, bool settledAero) {
        work0 = pos.idle0;
        work1 = pos.idle1;
        pos.idle0 = 0;
        pos.idle1 = 0;

        if (pos.stagingTokenId != 0) {
            uint128 stgLiq = positionLiquidity(nft, pos.stagingTokenId);
            (uint256 s0, uint256 s1,) = decreaseAndCollect(nft, token0, token1, pos.stagingTokenId, stgLiq, true);
            pos.stagingTokenId = 0;
            recordStagingMutation(pos, stgLiq, 0);
            work0 += s0;
            work1 += s1;
        }

        if (pos.limitTokenId != 0) {
            uint128 limLiq = positionLiquidity(nft, pos.limitTokenId);
            (uint256 l0, uint256 l1,) = decreaseAndCollect(nft, token0, token1, pos.limitTokenId, limLiq, true);
            pos.limitTokenId = 0;
            pos.limitLower = 0;
            pos.limitUpper = 0;
            work0 += l0;
            work1 += l1;
        }

        if (pos.mainTokenId != 0) {
            if (pos.yieldState == ActiveYieldState.AERO_EARNING) {
                (aeroDelta, stillLocked,) = unstakeOrClaimMature(gauge, gaugeFactory, aero, pos.mainTokenId);
                settledAero = true;
            }
            uint128 mainLiq = positionLiquidity(nft, pos.mainTokenId);
            (uint256 m0, uint256 m1,) = decreaseAndCollect(nft, token0, token1, pos.mainTokenId, mainLiq, true);
            pos.mainTokenId = 0;
            work0 += m0;
            work1 += m1;
        }
    }

    /// @notice Places residual single-sided tokens into an adjacent limit NFT after rebalance minting.
    function placeResidualLimit(
        address pool,
        address nft,
        address token0,
        address token1,
        int24 tickSpacing,
        PositionState storage pos,
        int24 postSwapTick,
        uint256 rem0,
        uint256 rem1
    ) public returns (uint128 limitLiq) {
        (uint160 sqrtPost,,,,,) = ICLPool(pool).slot0();
        uint256 rem0In1 = StrategyMathLib.quote0To1(rem0, sqrtPost);
        bool place0 = rem0In1 > rem1 && rem0 > 1_000;
        bool place1 = !place0 && rem1 > 1_000;

        if (place0 || place1) {
            (int24 limLower, int24 limUpper) = StrategyMathLib.computeLimitRange(postSwapTick, tickSpacing, place0);
            uint256 d0 = place0 ? rem0 : 0;
            uint256 d1 = place1 ? rem1 : 0;
            uint128 estLiq = StrategyMathLib.getLiquidityForAmounts(sqrtPost, limLower, limUpper, d0, d1);
            if (estLiq > 0) {
                (uint176 limId, uint128 mintedLim, uint256 u0, uint256 u1) =
                    mintPosition(nft, token0, token1, tickSpacing, limLower, limUpper, d0, d1);
                pos.limitTokenId = limId;
                pos.limitLower = limLower;
                pos.limitUpper = limUpper;
                limitLiq = mintedLim;
                rem0 -= u0;
                rem1 -= u1;
            }
        }
        if (rem0 > type(uint128).max || rem1 > type(uint128).max) revert();
        pos.idle0 += uint128(rem0);
        pos.idle1 += uint128(rem1);
    }

    /// @notice Merges `stagingTokenId` into unstaked `mainTokenId` during `FEE_EARNING` transition if >= 99% migrates cleanly.
    function mergeStagingIntoUnstakedMain(
        address pool,
        address nft,
        address token0,
        address token1,
        PositionState storage pos
    ) public {
        if (pos.stagingTokenId == 0 || pos.mainTokenId == 0) return;
        (uint256 f0, uint256 f1) = collectAllUnstaked(nft, token0, token1, pos.stagingTokenId);
        pos.idle0 += uint128(f0);
        pos.idle1 += uint128(f1);
        uint128 stgLiq = positionLiquidity(nft, pos.stagingTokenId);
        (uint160 sqrtP,,,,,) = ICLPool(pool).slot0();
        if (canMigrateLiquidity(sqrtP, pos.baseLower, pos.baseUpper, stgLiq)) {
            (uint256 s0, uint256 s1, uint176 remStg) =
                decreaseAndCollect(nft, token0, token1, pos.stagingTokenId, stgLiq, true);
            pos.stagingTokenId = remStg;
            recordStagingMutation(pos, stgLiq, 0);
            if (StrategyMathLib.getLiquidityForAmounts(sqrtP, pos.baseLower, pos.baseUpper, s0, s1) > 0) {
                (, uint256 u0, uint256 u1) = increasePosition(nft, token0, token1, pos.mainTokenId, s0, s1);
                if (s0 > u0) pos.idle0 += uint128(s0 - u0);
                if (s1 > u1) pos.idle1 += uint128(s1 - u1);
            } else {
                pos.idle0 += uint128(s0);
                pos.idle1 += uint128(s1);
            }
        }
    }

    /// @notice Collects accrued fees from any unstaked main/staging/limit NFTs into `pos.idle0/1`.
    function pokeUnstakedFees(address nft, address token0, address token1, PositionState storage pos) public {
        if (pos.mainTokenId != 0 && INonfungiblePositionManager(nft).ownerOf(pos.mainTokenId) == address(this)) {
            (uint256 c0, uint256 c1) = collectAllUnstaked(nft, token0, token1, pos.mainTokenId);
            pos.idle0 += uint128(c0);
            pos.idle1 += uint128(c1);
        }
        if (pos.stagingTokenId != 0) {
            (uint256 s0, uint256 s1) = collectAllUnstaked(nft, token0, token1, pos.stagingTokenId);
            pos.idle0 += uint128(s0);
            pos.idle1 += uint128(s1);
        }
        if (pos.limitTokenId != 0) {
            (uint256 l0, uint256 l1) = collectAllUnstaked(nft, token0, token1, pos.limitTokenId);
            pos.idle0 += uint128(l0);
            pos.idle1 += uint128(l1);
        }
    }
}
