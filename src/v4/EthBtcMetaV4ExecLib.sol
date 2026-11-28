// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICLPool} from "../interfaces/IAeroCL.sol";
import {ICoreVault, PositionState, StrategyParams} from "../interfaces/IAeroALM.sol";
import {StrategyMathLib} from "../libraries/StrategyMathLib.sol";
import {OracleGuardLib} from "../libraries/OracleGuardLib.sol";
import {AeroAdapterLib} from "../libraries/AeroAdapterLib.sol";
import {MetaVaultTelemetryLib} from "../libraries/MetaVaultTelemetryLib.sol";
import {MetaVaultV4TelemetryLib} from "./MetaVaultV4TelemetryLib.sol";
import {MetaV4SwapLib} from "./MetaV4SwapLib.sol";

/// @title EthBtcMetaV4ExecLib
/// @notice External DELEGATECALL execution library for Freevert `EthBtcMetaVaultV4` (`fvMETA-ETHBTC v4`).
/// @dev Zero external `VaultRouter` dependency: executes direct 1h-TWAP deepest-pool swaps (`CL1` 1bp vs `CL10` 5bp)
///      and direct `CoreVaultV4.deposit()` calls, seamlessly supporting BOTH active LP pools AND the Built-In
///      Idle 50/50 `WETH + cbBTC` Spot Bunker (0% LVR, 0% external protocol risk, donation-proof accounting).
library EthBtcMetaV4ExecLib {
    using SafeERC20 for IERC20;

    bytes32 internal constant EXPECTED_SWAP_POOL_SLOT =
        0x74c2e1961fb157be90fb2df5b40812d9b7e2063db37a57f2d61f849d4b7d9902;

    uint16 internal constant MAX_SPOT_TWAP_TICKS = 35;
    uint16 internal constant MAX_WITHDRAW_TWAP_TICKS = 65;

    uint256 internal constant MIN_COMPOUND_AERO = 1e15;
    uint256 internal constant PRE_DEPOSIT_COMPOUND_MIN_USD_X18 = 2e18;
    uint256 internal constant MIN_WITHDRAW_SWAP_AERO = 1e17;
    uint256 internal constant COMPOUND_DUST_BUFFER_USD_X18 = 5e15;

    uint256 internal constant MAX_DEPOSIT_LOSS_BPS = 110;
    uint256 internal constant BASE_ROTATION_LOSS_BPS = 25;
    uint256 internal constant MAX_ROTATION_LOSS_BPS = 115; // Clears worst-case 100% single-sided unwind + dynamic fee

    struct ResidualState {
        uint256 weth;
        uint256 btc;
    }

    struct ExecCtx {
        address sequencerFeed;
        address usdc;
        address weth;
        address cbbtc;
        address aero;
        address bridgeWethUsdc;
        address bridgeUsdcCbBtc;
        address poolCl1;
        address poolCl10;
        address aeroWethPool;
    }

    error UnauthorizedSwapCallback(address caller);
    error RotationNotEligible(string reason);
    error ExcessiveRotationSlippage(uint256 usdBeforeX18, uint256 usdAfterX18, uint256 maxLossBps);
    error OrphanedRotationAssets(uint256 heldUsdX18, uint256 maxHeldUsdX18);
    error InsufficientGasForRotation();
    error ExcessiveDepositSlippage(uint256 receivedUsdX18, uint256 minUsdX18);
    error NothingToCompound(uint256 availableAero);
    error ExcessiveCompoundSlippage(uint256 receivedUsdX18, uint256 minUsdX18);

    /*//////////////////////////////////////////////////////////////
                    IDLE 50/50 BUNKER DEPOSIT & WITHDRAW
    //////////////////////////////////////////////////////////////*/

    /// @notice P2-8 Fix: matches live Bunker `(curBunkerWeth, curBunkerBtc)` ratio at spot and mints ratio-invariant
    ///         shares (`min(shW, shB)` Floor, `usedW/usedB` Ceil, excess refunded) — 0 wei Chainlink-lag arbitrage!
    function depositIntoBunker(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        bool isWeth,
        uint256 amountIn,
        uint256 supplyBefore,
        uint256 curBunkerWeth,
        uint256 curBunkerBtc,
        address receiver
    ) public returns (uint256 usedWeth, uint256 usedBtc, uint256 depositedUsdX18, uint256 metaSharesOut) {
        (uint256 pEth, uint256 pBtc, uint256 pUsdc) = MetaVaultTelemetryLib.readCorePrices(tctx);
        uint256 wBefore = IERC20(ectx.weth).balanceOf(address(this));
        uint256 bBefore = IERC20(ectx.cbbtc).balanceOf(address(this));

        address swapPool = _pickDeepestEthBtcPool(ectx, tctx.clFactory);
        uint256 targetWethBps = 5_000;
        if (supplyBefore > 0 && (curBunkerWeth > 0 || curBunkerBtc > 0)) {
            if (curBunkerBtc == 0) {
                targetWethBps = 10_000;
            } else if (curBunkerWeth == 0) {
                targetWethBps = 0;
            } else {
                MetaVaultTelemetryLib.verifySequencerAndTwap(ectx.sequencerFeed, swapPool, MAX_SPOT_TWAP_TICKS);
                (uint160 spotSqrt,,,,,) = ICLPool(swapPool).slot0();
                bool wethIs0 = ICLPool(swapPool).token0() == ectx.weth;
                // P3-2 Fix: upscale 8-dec cbBTC into 18-dec WETH wei (never downcast WETH to satoshis, which floors
                // <1 sat post-full-exit Bunker balances to 0 and collapses targetWethBps to 1 bp!).
                uint256 bValInW = wethIs0
                    ? StrategyMathLib.quote1To0(curBunkerBtc, spotSqrt)
                    : StrategyMathLib.quote0To1(curBunkerBtc, spotSqrt);
                uint256 totInW = curBunkerWeth + bValInW;
                targetWethBps = totInW > 0 ? Math.mulDiv(curBunkerWeth, 10_000, totInW) : 5_000;
                if (targetWethBps == 0) targetWethBps = 1;
                else if (targetWethBps >= 10_000) targetWethBps = 9_999;
            }
        }

        uint256 inUsdX18;
        if (isWeth) {
            MetaVaultTelemetryLib.verifySequencerAndTwap(ectx.sequencerFeed, swapPool, MAX_SPOT_TWAP_TICKS);
            IERC20(ectx.weth).safeTransferFrom(msg.sender, address(this), amountIn);
            uint256 toBtc = Math.mulDiv(amountIn, 10_000 - targetWethBps, 10_000);
            if (targetWethBps < 10_000 && toBtc < 5e11 && amountIn >= 1e12) toBtc = 1e12;
            if (_exceedsDust(ectx, ectx.weth, toBtc)) {
                _swapExactIn(swapPool, ectx.weth, ectx.cbbtc, toBtc, MAX_SPOT_TWAP_TICKS);
            }
            inUsdX18 = Math.mulDiv(amountIn, pEth, 1e18);
        } else {
            MetaVaultTelemetryLib.verifySequencerAndTwap(ectx.sequencerFeed, ectx.bridgeWethUsdc, MAX_SPOT_TWAP_TICKS);
            MetaVaultTelemetryLib.verifySequencerAndTwap(address(0), ectx.bridgeUsdcCbBtc, MAX_SPOT_TWAP_TICKS);
            IERC20(ectx.usdc).safeTransferFrom(msg.sender, address(this), amountIn);
            uint256 usdcForW = Math.mulDiv(amountIn, targetWethBps, 10_000);
            uint256 usdcForB = amountIn - usdcForW;
            if (usdcForW > 0) _swapExactIn(ectx.bridgeWethUsdc, ectx.usdc, ectx.weth, usdcForW, MAX_SPOT_TWAP_TICKS);
            if (usdcForB > 0) _swapExactIn(ectx.bridgeUsdcCbBtc, ectx.usdc, ectx.cbbtc, usdcForB, MAX_SPOT_TWAP_TICKS);
            inUsdX18 = Math.mulDiv(amountIn, pUsdc, 1e6);
        }

        uint256 dW = IERC20(ectx.weth).balanceOf(address(this)) - wBefore;
        uint256 dB = IERC20(ectx.cbbtc).balanceOf(address(this)) - bBefore;
        uint256 obtainedUsd = Math.mulDiv(dW, pEth, 1e18) + Math.mulDiv(dB, pBtc, 1e8);
        uint256 minUsdX18 = Math.mulDiv(inUsdX18, 10_000 - MAX_DEPOSIT_LOSS_BPS, 10_000);
        if (obtainedUsd < minUsdX18) revert ExcessiveDepositSlippage(obtainedUsd, minUsdX18);

        if (supplyBefore == 0) {
            usedWeth = dW;
            usedBtc = dB;
            depositedUsdX18 = obtainedUsd;
        } else {
            if (curBunkerWeth > 0 && curBunkerBtc > 0) {
                uint256 shW = Math.mulDiv(dW, supplyBefore, curBunkerWeth, Math.Rounding.Floor);
                uint256 shB = Math.mulDiv(dB, supplyBefore, curBunkerBtc, Math.Rounding.Floor);
                metaSharesOut = shW < shB ? shW : shB;
                usedWeth = Math.mulDiv(metaSharesOut, curBunkerWeth, supplyBefore, Math.Rounding.Ceil);
                usedBtc = Math.mulDiv(metaSharesOut, curBunkerBtc, supplyBefore, Math.Rounding.Ceil);
                if (usedWeth > dW) usedWeth = dW;
                if (usedBtc > dB) usedBtc = dB;
            } else if (curBunkerWeth > 0) {
                metaSharesOut = Math.mulDiv(dW, supplyBefore, curBunkerWeth, Math.Rounding.Floor);
                usedWeth = Math.mulDiv(metaSharesOut, curBunkerWeth, supplyBefore, Math.Rounding.Ceil);
                if (usedWeth > dW) usedWeth = dW;
            } else if (curBunkerBtc > 0) {
                metaSharesOut = Math.mulDiv(dB, supplyBefore, curBunkerBtc, Math.Rounding.Floor);
                usedBtc = Math.mulDiv(metaSharesOut, curBunkerBtc, supplyBefore, Math.Rounding.Ceil);
                if (usedBtc > dB) usedBtc = dB;
            }
            if (dW > usedWeth) IERC20(ectx.weth).safeTransfer(receiver, dW - usedWeth);
            if (dB > usedBtc) IERC20(ectx.cbbtc).safeTransfer(receiver, dB - usedBtc);
            depositedUsdX18 = Math.mulDiv(usedWeth, pEth, 1e18) + Math.mulDiv(usedBtc, pBtc, 1e8);
        }
    }

    function withdrawBunker(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        bool toWeth,
        uint256 wSlice,
        uint256 bSlice
    ) public returns (uint256 amountOut) {
        if (toWeth) {
            amountOut = wSlice;
            if (_exceedsDust(ectx, ectx.cbbtc, bSlice)) {
                address swapPool = _pickDeepestEthBtcPool(ectx, tctx.clFactory);
                MetaVaultTelemetryLib.verifySequencerAndTwap(ectx.sequencerFeed, swapPool, MAX_WITHDRAW_TWAP_TICKS);
                amountOut += _swapExactIn(swapPool, ectx.cbbtc, ectx.weth, bSlice, MAX_WITHDRAW_TWAP_TICKS);
            }
        } else {
            MetaVaultTelemetryLib.verifySequencerAndTwap(ectx.sequencerFeed, ectx.bridgeWethUsdc, MAX_WITHDRAW_TWAP_TICKS);
            if (wSlice > 0) {
                amountOut += _swapExactIn(ectx.bridgeWethUsdc, ectx.weth, ectx.usdc, wSlice, MAX_WITHDRAW_TWAP_TICKS);
            }
            if (bSlice > 0) {
                amountOut += _swapExactIn(ectx.bridgeUsdcCbBtc, ectx.cbbtc, ectx.usdc, bSlice, MAX_WITHDRAW_TWAP_TICKS);
            }
        }
    }

    /*//////////////////////////////////////////////////////////////
                    ACTIVE LP DEPOSIT & WITHDRAW
    //////////////////////////////////////////////////////////////*/

    function depositIntoCore(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        address activeCore,
        bool isWeth,
        uint256 amountIn,
        address receiver
    ) public returns (uint256 deltaCore, uint256 depositedUsdX18) {
        MetaVaultTelemetryLib.verifySequencerAndTwap(ectx.sequencerFeed, ICoreVault(activeCore).POOL(), MAX_SPOT_TWAP_TICKS);
        (uint256 pEth, uint256 pBtc, uint256 pUsdc) = MetaVaultTelemetryLib.readCorePrices(tctx);

        uint256 uBefore = IERC20(ectx.usdc).balanceOf(address(this));
        uint256 wBefore = IERC20(ectx.weth).balanceOf(address(this));
        uint256 bBefore = IERC20(ectx.cbbtc).balanceOf(address(this));
        uint256 cBefore = IERC20(activeCore).balanceOf(address(this));

        uint256 targetWethBps = _vaultWethShareBps(ectx, tctx.gaugeFactory, activeCore, pEth, pBtc);
        uint256 inUsdX18;
        if (isWeth) {
            IERC20(ectx.weth).safeTransferFrom(msg.sender, address(this), amountIn);
            uint256 toBtc = Math.mulDiv(amountIn, 10_000 - targetWethBps, 10_000);
            if (_exceedsDust(ectx, ectx.weth, toBtc)) {
                _swapExactIn(_pickDeepestEthBtcPool(ectx, tctx.clFactory), ectx.weth, ectx.cbbtc, toBtc, MAX_SPOT_TWAP_TICKS);
            }
            inUsdX18 = Math.mulDiv(amountIn, pEth, 1e18);
        } else {
            IERC20(ectx.usdc).safeTransferFrom(msg.sender, address(this), amountIn);
            uint256 effWethBps = (targetWethBps > 0 && targetWethBps <= 250) ? targetWethBps + 1 : targetWethBps;
            uint256 usdcForW = Math.mulDiv(amountIn, effWethBps, 10_000);
            uint256 usdcForB = amountIn - usdcForW;
            if (usdcForW > 0) _swapExactIn(ectx.bridgeWethUsdc, ectx.usdc, ectx.weth, usdcForW, MAX_SPOT_TWAP_TICKS);
            if (usdcForB > 0) _swapExactIn(ectx.bridgeUsdcCbBtc, ectx.usdc, ectx.cbbtc, usdcForB, MAX_SPOT_TWAP_TICKS);
            inUsdX18 = Math.mulDiv(amountIn, pUsdc, 1e6);
        }

        _depositDeltaIntoCore(ectx, tctx.clFactory, activeCore, wBefore, bBefore, pEth, pBtc);
        deltaCore = IERC20(activeCore).balanceOf(address(this)) - cBefore;

        depositedUsdX18 = MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, activeCore, deltaCore, pEth, pBtc, pUsdc);
        uint256 totalOutUsd = depositedUsdX18 + Math.mulDiv(_excessAbove(ectx.usdc, uBefore), pUsdc, 1e6)
            + Math.mulDiv(_excessAbove(ectx.weth, wBefore), pEth, 1e18)
            + Math.mulDiv(_excessAbove(ectx.cbbtc, bBefore), pBtc, 1e8);
        uint256 minOutUsd = Math.mulDiv(inUsdX18, 10_000 - MAX_DEPOSIT_LOSS_BPS, 10_000);
        if (totalOutUsd < minOutUsd) revert ExcessiveDepositSlippage(totalOutUsd, minOutUsd);

        if (!isWeth) _refundExcessAbove(ectx.usdc, uBefore, receiver);
        _refundExcessAbove(ectx.weth, wBefore, receiver);
        _refundExcessAbove(ectx.cbbtc, bBefore, receiver);
    }

    function withdrawCore(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        address activeCore,
        bool toWeth,
        uint256 coreToBurn,
        uint256 aeroEligibleShares,
        uint256 actSupBefore
    ) public returns (uint256 amountOut) {
        uint256 uBefore = IERC20(ectx.usdc).balanceOf(address(this));
        uint256 wBefore = IERC20(ectx.weth).balanceOf(address(this));
        uint256 bBefore = IERC20(ectx.cbbtc).balanceOf(address(this));
        _withdrawCoreAndSwapAero(ectx, tctx, activeCore, coreToBurn, aeroEligibleShares, actSupBefore);

        if (toWeth) {
            uint256 btcDelta = _excessAbove(ectx.cbbtc, bBefore);
            if (_exceedsDust(ectx, ectx.cbbtc, btcDelta)) {
                _swapExactIn(_pickDeepestEthBtcPool(ectx, tctx.clFactory), ectx.cbbtc, ectx.weth, btcDelta, MAX_WITHDRAW_TWAP_TICKS);
            }
            amountOut = _excessAbove(ectx.weth, wBefore);
        } else {
            uint256 wDelta = _excessAbove(ectx.weth, wBefore);
            if (wDelta > 0) _swapExactIn(ectx.bridgeWethUsdc, ectx.weth, ectx.usdc, wDelta, MAX_WITHDRAW_TWAP_TICKS);
            uint256 bDelta = _excessAbove(ectx.cbbtc, bBefore);
            if (bDelta > 0) _swapExactIn(ectx.bridgeUsdcCbBtc, ectx.cbbtc, ectx.usdc, bDelta, MAX_WITHDRAW_TWAP_TICKS);
            amountOut = _excessAbove(ectx.usdc, uBefore);
        }
    }

    /*//////////////////////////////////////////////////////////////
              ROTATIONS: LP -> BUNKER | BUNKER -> LP | TWIN
    //////////////////////////////////////////////////////////////*/

    function rotateCoreToBunker(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        address oldCore,
        uint256 oldCoreBal,
        ResidualState memory res
    )
        public
        returns (
            uint256 newBunkerWeth,
            uint256 newBunkerBtc,
            uint256 aeroCompounded,
            uint256 aeroUsdX18,
            uint256 oldPrincipalUsd,
            uint256 navAfterUsdX18
        )
    {
        MetaVaultTelemetryLib.verifySequencerAndTwap(ectx.sequencerFeed, ICoreVault(oldCore).POOL(), MAX_SPOT_TWAP_TICKS);
        (uint256 pEth, uint256 pBtc, uint256 pUsdc) = MetaVaultTelemetryLib.readCorePrices(tctx);
        uint256 pAero = OracleGuardLib.tryReadAeroPriceWithFallback(tctx.feedAero, ectx.aero, ectx.aeroWethPool, pEth);

        MetaVaultV4TelemetryLib.tryPokeFees(oldCore);
        (, bool oldHadLocked) = OracleGuardLib.readStreamCommitSnapshot(oldCore);
        if (!(oldCoreBal == ICoreVault(oldCore).activeSupply() && oldHadLocked)) {
            ICoreVault(oldCore).claimRewards(address(this));
        }

        oldPrincipalUsd = MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, oldCore, oldCoreBal, pEth, pBtc, pUsdc);
        MetaVaultTelemetryLib.checkUnstreamedAeroGuard(oldCore, oldCoreBal, oldPrincipalUsd, pAero);
        oldPrincipalUsd += Math.mulDiv(res.weth, pEth, 1e18) + Math.mulDiv(res.btc, pBtc, 1e8);

        uint256 curW = IERC20(ectx.weth).balanceOf(address(this));
        uint256 curB = IERC20(ectx.cbbtc).balanceOf(address(this));
        uint256 wBefore = curW > res.weth ? curW - res.weth : 0;
        uint256 bBefore = curB > res.btc ? curB - res.btc : 0;

        ICoreVault(oldCore).withdraw(oldCoreBal, 0, 0, address(this), false);
        ICoreVault(oldCore).claimRewards(address(this));

        (aeroCompounded, aeroUsdX18) = _sweepWalletAero(ectx, pAero);

        // Rebalance newly withdrawn + residual assets to clean 50/50 WETH + cbBTC via deepest 1h-TWAP pool
        _prebalanceDelta(ectx, tctx.clFactory, wBefore, bBefore, 5_000, pEth, pBtc, false);

        newBunkerWeth = _excessAbove(ectx.weth, wBefore);
        newBunkerBtc = _excessAbove(ectx.cbbtc, bBefore);
        navAfterUsdX18 = Math.mulDiv(newBunkerWeth, pEth, 1e18) + Math.mulDiv(newBunkerBtc, pBtc, 1e8);

        uint256 minPrincipal = Math.mulDiv(oldPrincipalUsd, 10_000 - MAX_ROTATION_LOSS_BPS, 10_000);
        uint256 minAero = aeroUsdX18 > 0 ? Math.mulDiv(aeroUsdX18, 9_700, 10_000) : 0;
        if (navAfterUsdX18 < minPrincipal + minAero) {
            revert ExcessiveRotationSlippage(oldPrincipalUsd + aeroUsdX18, navAfterUsdX18, MAX_ROTATION_LOSS_BPS);
        }
    }

    function rotateBunkerToCore(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        address newCore,
        uint256 bunkerWeth,
        uint256 bunkerBtc,
        ResidualState memory res
    )
        public
        returns (
            uint256 newCoreShares,
            uint256 aeroCompounded,
            uint256 aeroUsdX18,
            uint256 oldPrincipalUsd,
            uint256 navAfterUsdX18,
            ResidualState memory newRes
        )
    {
        MetaVaultTelemetryLib.verifySequencerAndTwap(ectx.sequencerFeed, ICoreVault(newCore).POOL(), MAX_SPOT_TWAP_TICKS);
        (uint256 pEth, uint256 pBtc, uint256 pUsdc) = MetaVaultTelemetryLib.readCorePrices(tctx);
        uint256 pAero = OracleGuardLib.tryReadAeroPriceWithFallback(tctx.feedAero, ectx.aero, ectx.aeroWethPool, pEth);

        bool willReseed = AeroAdapterLib.willReseedTarget(newCore, tctx.gaugeFactory);
        if (!willReseed) {
            MetaVaultV4TelemetryLib.ensureTargetCleanForEntryV4(newCore);
        }

        uint256 totW = bunkerWeth + res.weth;
        uint256 totB = bunkerBtc + res.btc;
        uint256 curW = IERC20(ectx.weth).balanceOf(address(this));
        uint256 curB = IERC20(ectx.cbbtc).balanceOf(address(this));
        uint256 wBase = curW > totW ? curW - totW : 0;
        uint256 bBase = curB > totB ? curB - totB : 0;

        oldPrincipalUsd = Math.mulDiv(totW, pEth, 1e18) + Math.mulDiv(totB, pBtc, 1e8);
        (aeroCompounded, aeroUsdX18) = _sweepWalletAero(ectx, pAero);
        uint256 targetWethBps = _vaultWethShareBps(ectx, tctx.gaugeFactory, newCore, pEth, pBtc);

        _prebalanceDelta(ectx, tctx.clFactory, wBase, bBase, targetWethBps, pEth, pBtc, false);

        uint256 cBefore = IERC20(newCore).balanceOf(address(this));
        _depositDeltaIntoCore(ectx, tctx.clFactory, newCore, wBase, bBase, pEth, pBtc);
        newCoreShares = IERC20(newCore).balanceOf(address(this)) - cBefore;
        if (newCoreShares == 0) revert RotationNotEligible("Zero target shares");

        MetaVaultV4TelemetryLib.tryConsolidate(newCore);

        navAfterUsdX18 = MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, newCore, newCoreShares, pEth, pBtc, pUsdc);
        newRes = ResidualState({weth: _excessAbove(ectx.weth, wBase), btc: _excessAbove(ectx.cbbtc, bBase)});
        uint256 remUsd = Math.mulDiv(newRes.weth, pEth, 1e18) + Math.mulDiv(newRes.btc, pBtc, 1e8);
        uint256 maxRem = Math.mulDiv(navAfterUsdX18, 10, 10_000);
        if (maxRem < 5e16) maxRem = 5e16;
        if (remUsd > maxRem) revert OrphanedRotationAssets(remUsd, maxRem);

        // P2-9 & P8-3 Fix: price slippage strictly against deployed CoreShares (including swept wallet AERO)!
        uint256 minPrincipal = Math.mulDiv(oldPrincipalUsd, 10_000 - MAX_ROTATION_LOSS_BPS, 10_000);
        uint256 minAero = aeroUsdX18 > 0 ? Math.mulDiv(aeroUsdX18, 9_700, 10_000) : 0;
        if (navAfterUsdX18 < minPrincipal + minAero) {
            revert ExcessiveRotationSlippage(oldPrincipalUsd + aeroUsdX18, navAfterUsdX18, MAX_ROTATION_LOSS_BPS);
        }
    }

    function rotateTwinCore(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        address oldCore,
        address newCore,
        uint256 oldCoreBal,
        ResidualState memory res
    )
        public
        returns (
            uint256 newCoreShares,
            uint256 aeroCompounded,
            uint256 aeroUsdX18,
            uint256 oldPrincipalUsd,
            uint256 navAfterUsdX18,
            ResidualState memory newRes
        )
    {
        MetaVaultTelemetryLib.verifySequencerAndTwap(ectx.sequencerFeed, ICoreVault(oldCore).POOL(), MAX_SPOT_TWAP_TICKS);
        MetaVaultTelemetryLib.verifySequencerAndTwap(address(0), ICoreVault(newCore).POOL(), MAX_SPOT_TWAP_TICKS);
        (uint256 pEth, uint256 pBtc, uint256 pUsdc) = MetaVaultTelemetryLib.readCorePrices(tctx);
        uint256 pAero = OracleGuardLib.tryReadAeroPriceWithFallback(tctx.feedAero, ectx.aero, ectx.aeroWethPool, pEth);

        MetaVaultV4TelemetryLib.tryPokeFees(oldCore);
        (, bool oldHadLocked) = OracleGuardLib.readStreamCommitSnapshot(oldCore);
        if (!(oldCoreBal == ICoreVault(oldCore).activeSupply() && oldHadLocked)) {
            ICoreVault(oldCore).claimRewards(address(this));
        }

        bool willReseed = AeroAdapterLib.willReseedTarget(newCore, tctx.gaugeFactory);
        if (!willReseed) {
            MetaVaultV4TelemetryLib.ensureTargetCleanForEntryV4(newCore);
        }

        oldPrincipalUsd = MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, oldCore, oldCoreBal, pEth, pBtc, pUsdc);
        MetaVaultTelemetryLib.checkUnstreamedAeroGuard(oldCore, oldCoreBal, oldPrincipalUsd, pAero);
        oldPrincipalUsd += Math.mulDiv(res.weth, pEth, 1e18) + Math.mulDiv(res.btc, pBtc, 1e8);

        uint256 curW = IERC20(ectx.weth).balanceOf(address(this));
        uint256 curB = IERC20(ectx.cbbtc).balanceOf(address(this));
        uint256 wBefore = curW > res.weth ? curW - res.weth : 0;
        uint256 bBefore = curB > res.btc ? curB - res.btc : 0;

        ICoreVault(oldCore).withdraw(oldCoreBal, 0, 0, address(this), false);
        ICoreVault(oldCore).claimRewards(address(this));

        (aeroCompounded, aeroUsdX18) = _sweepWalletAero(ectx, pAero);

        uint256 targetWethBps = _vaultWethShareBps(ectx, tctx.gaugeFactory, newCore, pEth, pBtc);
        _prebalanceDelta(ectx, tctx.clFactory, wBefore, bBefore, targetWethBps, pEth, pBtc, false);

        uint256 cBefore = IERC20(newCore).balanceOf(address(this));
        _depositDeltaIntoCore(ectx, tctx.clFactory, newCore, wBefore, bBefore, pEth, pBtc);
        newCoreShares = IERC20(newCore).balanceOf(address(this)) - cBefore;
        if (newCoreShares == 0) revert RotationNotEligible("Zero target shares");

        MetaVaultV4TelemetryLib.tryConsolidate(newCore);

        navAfterUsdX18 = MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, newCore, newCoreShares, pEth, pBtc, pUsdc);
        newRes = ResidualState({weth: _excessAbove(ectx.weth, wBefore), btc: _excessAbove(ectx.cbbtc, bBefore)});
        uint256 remUsd = Math.mulDiv(newRes.weth, pEth, 1e18) + Math.mulDiv(newRes.btc, pBtc, 1e8);
        uint256 maxRem = Math.mulDiv(navAfterUsdX18, 10, 10_000);
        if (maxRem < 5e16) maxRem = 5e16;
        if (remUsd > maxRem) revert OrphanedRotationAssets(remUsd, maxRem);

        uint256 minPrincipal = Math.mulDiv(oldPrincipalUsd, 10_000 - MAX_ROTATION_LOSS_BPS, 10_000);
        uint256 minAero = aeroUsdX18 > 0 ? Math.mulDiv(aeroUsdX18, 9_700, 10_000) : 0;
        if (navAfterUsdX18 < minPrincipal + minAero) {
            revert ExcessiveRotationSlippage(oldPrincipalUsd + aeroUsdX18, navAfterUsdX18, MAX_ROTATION_LOSS_BPS);
        }
    }

    /// @dev P8-3 Fix: fail closed when wallet AERO >= 1e18 and pAero == 0; swap wallet AERO -> WETH when priced.
    function _sweepWalletAero(ExecCtx memory ectx, uint256 pAero)
        internal
        returns (uint256 aeroCompounded, uint256 aeroUsdX18)
    {
        uint256 aeroBal = IERC20(ectx.aero).balanceOf(address(this));
        if (aeroBal >= MIN_COMPOUND_AERO) {
            if (pAero == 0) {
                if (aeroBal >= 1e18) revert RotationNotEligible("AERO price unavailable");
                return (0, 0);
            }
            aeroUsdX18 = Math.mulDiv(aeroBal, pAero, 1e18);
            _swapExactIn(ectx.aeroWethPool, ectx.aero, ectx.weth, aeroBal, 150);
            aeroCompounded = aeroBal;
        }
    }

    function compoundAeroIntoCore(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        address activeCore,
        bool isPreDepositHook,
        ResidualState memory res
    ) public returns (uint256 aeroSpent, uint256 coreSharesAdded, ResidualState memory newRes) {
        newRes = res;
        (bool locked,) = ICoreVault(activeCore).isLockupActive();
        MetaVaultTelemetryLib.verifySequencerAndTwap(ectx.sequencerFeed, ICoreVault(activeCore).POOL(), MAX_SPOT_TWAP_TICKS);
        (uint256 pEth, uint256 pBtc, uint256 pUsdc) = MetaVaultTelemetryLib.readCorePrices(tctx);
        uint256 resUsd = Math.mulDiv(res.weth, pEth, 1e18) + Math.mulDiv(res.btc, pBtc, 1e8);

        (uint128 u0, bool l0) = OracleGuardLib.readStreamCommitSnapshot(activeCore);
        ICoreVault(activeCore).claimRewards(address(this));
        uint256 walletAero = IERC20(ectx.aero).balanceOf(address(this));
        uint256 aeroUsd;
        if (walletAero >= MIN_COMPOUND_AERO) {
            uint256 pAero = OracleGuardLib.tryReadAeroPriceWithFallback(tctx.feedAero, ectx.aero, ectx.aeroWethPool, pEth);
            if (pAero == 0) revert OracleGuardLib.StaleOrInvalidChainlinkFeed(tctx.feedAero.feed);
            aeroSpent = walletAero;
            aeroUsd = Math.mulDiv(aeroSpent, pAero, 1e18);
        }

        // P3-6 / P5-3 Fix: sweep whenever aeroUsd + resUsd >= $2, and ALWAYS commit activeCore stream even with dust!
        if (aeroUsd + resUsd < PRE_DEPOSIT_COMPOUND_MIN_USD_X18) {
            if (isPreDepositHook) return (0, 0, res);
            (uint128 u1, bool l1) = OracleGuardLib.readStreamCommitSnapshot(activeCore);
            if (u1 > u0 || (l0 && !l1)) return (0, 0, res);
            if (locked && resUsd == 0) revert RotationNotEligible("Active gauge inside minStakeBlocks");
            revert NothingToCompound(walletAero);
        }

        uint256 curW = IERC20(ectx.weth).balanceOf(address(this));
        uint256 curB = IERC20(ectx.cbbtc).balanceOf(address(this));
        uint256 wBefore = curW > res.weth ? curW - res.weth : 0;
        uint256 bBefore = curB > res.btc ? curB - res.btc : 0;
        uint256 cBefore = IERC20(activeCore).balanceOf(address(this));

        if (aeroSpent > 0) {
            _swapExactIn(ectx.aeroWethPool, ectx.aero, ectx.weth, aeroSpent, 150);
        }

        uint256 targetWethBps = _vaultWethShareBps(ectx, tctx.gaugeFactory, activeCore, pEth, pBtc);
        _prebalanceDelta(ectx, tctx.clFactory, wBefore, bBefore, targetWethBps, pEth, pBtc, false);
        _depositDeltaIntoCore(ectx, tctx.clFactory, activeCore, wBefore, bBefore, pEth, pBtc);

        coreSharesAdded = IERC20(activeCore).balanceOf(address(this)) - cBefore;
        uint256 minUsd = Math.mulDiv(aeroUsd, 9_700, 10_000) + Math.mulDiv(resUsd, 9_885, 10_000);
        if (minUsd > COMPOUND_DUST_BUFFER_USD_X18) minUsd -= COMPOUND_DUST_BUFFER_USD_X18;
        if (coreSharesAdded == 0) revert ExcessiveCompoundSlippage(0, minUsd);

        // V4-C01 / P2-9 Fix: price strictly on deployed CoreShares + record exact donation-proof carryover residual!
        uint256 sharesUsd = MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, activeCore, coreSharesAdded, pEth, pBtc, pUsdc);
        newRes = ResidualState({weth: _excessAbove(ectx.weth, wBefore), btc: _excessAbove(ectx.cbbtc, bBefore)});
        uint256 remUsd = Math.mulDiv(newRes.weth, pEth, 1e18) + Math.mulDiv(newRes.btc, pBtc, 1e8);
        uint256 maxRem = Math.mulDiv(sharesUsd, 10, 10_000);
        if (maxRem < 5e16) maxRem = 5e16;
        if (remUsd > maxRem) revert OrphanedRotationAssets(remUsd, maxRem);
        if (sharesUsd < minUsd) revert ExcessiveCompoundSlippage(sharesUsd, minUsd);
    }

    /*//////////////////////////////////////////////////////////////
                          INTERNAL HELPERS
    //////////////////////////////////////////////////////////////*/

    function _withdrawCoreAndSwapAero(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        address activeCore,
        uint256 coreToBurn,
        uint256 aeroEligibleShares,
        uint256 actSupBefore
    ) internal {
        if (actSupBefore > 0) ICoreVault(activeCore).claimRewards(address(this));
        ICoreVault(activeCore).withdraw(coreToBurn, 0, 0, address(this), false);
        if (actSupBefore > 0) ICoreVault(activeCore).claimRewards(address(this));

        uint256 aeroAvail = IERC20(ectx.aero).balanceOf(address(this));
        uint256 userAero = (aeroEligibleShares > 0 && actSupBefore > 0)
            ? Math.mulDiv(aeroAvail, aeroEligibleShares, actSupBefore, Math.Rounding.Floor)
            : 0;

        MetaVaultTelemetryLib.verifySequencerAndTwap(ectx.sequencerFeed, ICoreVault(activeCore).POOL(), MAX_WITHDRAW_TWAP_TICKS);

        if (userAero >= MIN_WITHDRAW_SWAP_AERO) {
            (uint256 pEth,,,) = MetaVaultTelemetryLib.tryReadPrices(tctx);
            if (OracleGuardLib.tryReadAeroPriceWithFallback(tctx.feedAero, ectx.aero, ectx.aeroWethPool, pEth) > 0) {
                _swapExactIn(ectx.aeroWethPool, ectx.aero, ectx.weth, userAero, 150);
            }
        }
    }

    function _twoTokParams(
        ExecCtx memory ectx,
        address clFactory,
        uint256 wBase,
        uint256 bBase,
        uint256 pEth,
        uint256 pBtc
    ) internal view returns (MetaV4SwapLib.TwoTokenParams memory) {
        return MetaV4SwapLib.TwoTokenParams({
            swapSlot: EXPECTED_SWAP_POOL_SLOT,
            swapPool: _pickDeepestEthBtcPool(ectx, clFactory),
            tokA: ectx.weth,
            decA: 1e18,
            pA: pEth,
            dustA: 5e11,
            minA: 1e12,
            tokB: ectx.cbbtc,
            decB: 1e8,
            pB: pBtc,
            dustB: 5,
            minB: 10,
            baseA: wBase,
            baseB: bBase,
            maxTwapDiff: MAX_SPOT_TWAP_TICKS
        });
    }

    function _depositDeltaIntoCore(
        ExecCtx memory ectx,
        address clFactory,
        address targetCore,
        uint256 wBase,
        uint256 bBase,
        uint256 pEth,
        uint256 pBtc
    ) internal {
        MetaV4SwapLib.depositDelta2Pass(_twoTokParams(ectx, clFactory, wBase, bBase, pEth, pBtc), targetCore);
    }

    function _prebalanceDelta(
        ExecCtx memory ectx,
        address clFactory,
        uint256 wBase,
        uint256 bBase,
        uint256 targetWethBps,
        uint256 pEth,
        uint256 pBtc,
        bool isResidualPass
    ) internal {
        MetaV4SwapLib.prebalance2Token(
            _twoTokParams(ectx, clFactory, wBase, bBase, pEth, pBtc), targetWethBps, isResidualPass
        );
    }

    function _vaultWethShareBps(
        ExecCtx memory ectx,
        address gaugeFactory,
        address coreVault,
        uint256 pEth,
        uint256 pBtc
    ) internal returns (uint256) {
        return MetaVaultV4TelemetryLib.prepareTargetTokenShareBps(
            coreVault, gaugeFactory, ectx.weth, pEth, 1e18, pBtc, 1e8
        );
    }

    function _pickDeepestEthBtcPool(ExecCtx memory ectx, address clFactory) internal view returns (address) {
        return MetaVaultV4TelemetryLib.pickDeepestPool(clFactory, ectx.poolCl1, ectx.poolCl10);
    }

    function _exceedsDust(ExecCtx memory ectx, address token, uint256 amount) internal pure returns (bool) {
        if (token == ectx.weth) return amount >= 5e11;
        if (token == ectx.cbbtc) return amount >= 5;
        return amount > 0;
    }

    function _swapExactIn(address pool, address tokenIn, address tokenOut, uint256 amountIn, uint16 maxTwapDiff)
        internal
        returns (uint256 amountOut)
    {
        return MetaV4SwapLib.swapExactIn(EXPECTED_SWAP_POOL_SLOT, pool, tokenIn, tokenOut, amountIn, maxTwapDiff);
    }

    function _excessAbove(address token, uint256 baseline) internal view returns (uint256) {
        uint256 cur = IERC20(token).balanceOf(address(this));
        return cur > baseline ? cur - baseline : 0;
    }

    function _refundExcessAbove(address token, uint256 baseline, address receiver) internal {
        uint256 ex = _excessAbove(token, baseline);
        if (ex > 0) IERC20(token).safeTransfer(receiver, ex);
    }
}
