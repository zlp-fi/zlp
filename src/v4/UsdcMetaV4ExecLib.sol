// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICLPool} from "../interfaces/IAeroCL.sol";
import {ICoreVault, StrategyParams} from "../interfaces/IAeroALM.sol";
import {StrategyMathLib} from "../libraries/StrategyMathLib.sol";
import {OracleGuardLib} from "../libraries/OracleGuardLib.sol";
import {AeroAdapterLib} from "../libraries/AeroAdapterLib.sol";
import {MetaVaultTelemetryLib} from "../libraries/MetaVaultTelemetryLib.sol";
import {MetaVaultV4TelemetryLib} from "./MetaVaultV4TelemetryLib.sol";
import {MetaV4SwapLib} from "./MetaV4SwapLib.sol";

/// @title UsdcMetaV4ExecLib
/// @notice External DELEGATECALL execution library for Freevert `UsdcMetaVaultV4` (`fvMETA-USDC v4`).
/// @dev Zero external `VaultRouter` dependency: executes direct 1h-TWAP deepest-pool swaps, smart 1-hop
///      `WETH <-> cbBTC` cross-asset bridging, direct bounded 2-pass `CoreVaultV4.deposit()`, and 0%-slippage
///      Built-In Idle 100% `USDC` Cash Shelter transitions.
library UsdcMetaV4ExecLib {
    using SafeERC20 for IERC20;

    bytes32 internal constant EXPECTED_SWAP_POOL_SLOT =
        0x84d3e1961fb157be90fb2df5b40812d9b7e2063db37a57f2d61f849d4b7d9a02;

    uint16 internal constant MAX_SPOT_TWAP_TICKS = 35;
    uint16 internal constant MAX_WITHDRAW_TWAP_TICKS = 65;

    uint256 internal constant MIN_COMPOUND_AERO = 1e15;
    uint256 internal constant PRE_DEPOSIT_COMPOUND_MIN_USD_X18 = 2e18;
    uint256 internal constant MIN_WITHDRAW_SWAP_AERO = 1e17;
    uint256 internal constant COMPOUND_DUST_BUFFER_USD_X18 = 5e15;

    uint256 internal constant MAX_DEPOSIT_LOSS_BPS = 110;
    uint256 internal constant MAX_SAME_PAIR_ROTATION_LOSS_BPS = 115;
    uint256 internal constant MAX_CROSS_ROTATION_LOSS_BPS = 135;

    struct ResidualState {
        uint256 usdc;
        uint256 weth;
        uint256 btc;
    }

    struct ExecCtx {
        address sequencerFeed;
        address usdc;
        address weth;
        address cbbtc;
        address aero;
        address poolEthCl50;
        address poolEthCl100;
        address poolBtcCl50;
        address poolBtcCl100;
        address bridgeWethCbBtc;
        address bridgeWethCbBtcAlt;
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
                       ACTIVE LP DEPOSIT & WITHDRAW
    //////////////////////////////////////////////////////////////*/

    function depositUsdcIntoCore(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        uint8 idx,
        address activeCore,
        uint256 usdcAmount,
        address receiver
    ) public returns (uint256 deltaCore, uint256 depositedUsdX18) {
        MetaVaultTelemetryLib.verifySequencerAndTwap(ectx.sequencerFeed, ICoreVault(activeCore).POOL(), MAX_SPOT_TWAP_TICKS);
        (uint256 pEth, uint256 pBtc, uint256 pUsdc) = MetaVaultTelemetryLib.readCorePrices(tctx);

        uint256 uBefore = IERC20(ectx.usdc).balanceOf(address(this));
        uint256 wBefore = IERC20(ectx.weth).balanceOf(address(this));
        uint256 bBefore = IERC20(ectx.cbbtc).balanceOf(address(this));
        uint256 cBefore = IERC20(activeCore).balanceOf(address(this));

        IERC20(ectx.usdc).safeTransferFrom(msg.sender, address(this), usdcAmount);

        uint8 group = _pairGroup(idx);
        uint256 targetCryptoBps = _vaultCryptoShareBps(ectx, tctx.gaugeFactory, activeCore, group, pEth, pBtc, pUsdc);
        uint256 effCryptoBps = (targetCryptoBps > 0 && targetCryptoBps <= 250) ? targetCryptoBps + 1 : targetCryptoBps;
        uint256 usdcForCrypto = Math.mulDiv(usdcAmount, effCryptoBps, 10_000);
        if (usdcForCrypto > 0) {
            address crypto = group == 1 ? ectx.weth : ectx.cbbtc;
            address swapPool = _pickDeepestPairPool(ectx, tctx.clFactory, group);
            _swapExactIn(swapPool, ectx.usdc, crypto, usdcForCrypto, MAX_SPOT_TWAP_TICKS);
        }

        _depositDeltaIntoCore(ectx, tctx.clFactory, group, activeCore, uBefore, wBefore, bBefore, pEth, pBtc, pUsdc);
        deltaCore = IERC20(activeCore).balanceOf(address(this)) - cBefore;

        uint256 exU = _excessAbove(ectx.usdc, uBefore);
        uint256 exW = _excessAbove(ectx.weth, wBefore);
        uint256 exB = _excessAbove(ectx.cbbtc, bBefore);
        depositedUsdX18 = MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, activeCore, deltaCore, pEth, pBtc, pUsdc);
        uint256 totalOutUsd = depositedUsdX18 + Math.mulDiv(exU, pUsdc, 1e6) + Math.mulDiv(exW, pEth, 1e18)
            + Math.mulDiv(exB, pBtc, 1e8);
        uint256 minOutUsd = Math.mulDiv(Math.mulDiv(usdcAmount, pUsdc, 1e6), 10_000 - MAX_DEPOSIT_LOSS_BPS, 10_000);
        if (totalOutUsd < minOutUsd) revert ExcessiveDepositSlippage(totalOutUsd, minOutUsd);

        _refundExcessAbove(ectx.usdc, uBefore, receiver);
        _refundExcessAbove(ectx.weth, wBefore, receiver);
        _refundExcessAbove(ectx.cbbtc, bBefore, receiver);
    }

    function withdrawCoreToUsdc(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        address activeCore,
        uint256 coreToBurn,
        uint256 aeroEligibleShares,
        uint256 actSupBefore
    ) public returns (uint256 usdcOut) {
        uint256 uBefore = IERC20(ectx.usdc).balanceOf(address(this));
        uint256 wBefore = IERC20(ectx.weth).balanceOf(address(this));
        uint256 bBefore = IERC20(ectx.cbbtc).balanceOf(address(this));

        if (actSupBefore > 0) ICoreVault(activeCore).claimRewards(address(this));
        ICoreVault(activeCore).withdraw(coreToBurn, 0, 0, address(this), false);
        if (actSupBefore > 0) ICoreVault(activeCore).claimRewards(address(this));

        uint256 aeroAvail = IERC20(ectx.aero).balanceOf(address(this));
        uint256 userAero = (aeroEligibleShares > 0 && actSupBefore > 0)
            ? Math.mulDiv(aeroAvail, aeroEligibleShares, actSupBefore, Math.Rounding.Floor)
            : 0;

        MetaVaultTelemetryLib.verifySequencerAndTwap(
            ectx.sequencerFeed, ICoreVault(activeCore).POOL(), MAX_WITHDRAW_TWAP_TICKS
        );

        if (userAero >= MIN_WITHDRAW_SWAP_AERO) {
            (uint256 pEth,,,) = MetaVaultTelemetryLib.tryReadPrices(tctx);
            if (OracleGuardLib.tryReadAeroPriceWithFallback(tctx.feedAero, ectx.aero, ectx.aeroWethPool, pEth) > 0) {
                _swapExactIn(ectx.aeroWethPool, ectx.aero, ectx.weth, userAero, 150);
            }
        }

        uint256 wDelta = _excessAbove(ectx.weth, wBefore);
        if (_exceedsDust(ectx, ectx.weth, wDelta)) {
            address ethPool = _pickDeepestPairPool(ectx, tctx.clFactory, 1);
            _swapExactIn(ethPool, ectx.weth, ectx.usdc, wDelta, MAX_WITHDRAW_TWAP_TICKS);
        }
        uint256 bDelta = _excessAbove(ectx.cbbtc, bBefore);
        if (_exceedsDust(ectx, ectx.cbbtc, bDelta)) {
            address btcPool = _pickDeepestPairPool(ectx, tctx.clFactory, 2);
            _swapExactIn(btcPool, ectx.cbbtc, ectx.usdc, bDelta, MAX_WITHDRAW_TWAP_TICKS);
        }

        usdcOut = _excessAbove(ectx.usdc, uBefore);
    }

    /*//////////////////////////////////////////////////////////////
              ROTATIONS: LP -> CASH | CASH -> LP | LP -> LP
    //////////////////////////////////////////////////////////////*/

    function rotateCoreToCash(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        address oldCore,
        uint256 oldCoreBal,
        ResidualState memory res
    )
        public
        returns (
            uint256 newBunkerUsdc,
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
        oldPrincipalUsd += Math.mulDiv(res.usdc, pUsdc, 1e6) + Math.mulDiv(res.weth, pEth, 1e18)
            + Math.mulDiv(res.btc, pBtc, 1e8);

        uint256 curU = IERC20(ectx.usdc).balanceOf(address(this));
        uint256 curW = IERC20(ectx.weth).balanceOf(address(this));
        uint256 curB = IERC20(ectx.cbbtc).balanceOf(address(this));
        uint256 uBefore = curU > res.usdc ? curU - res.usdc : 0;
        uint256 wBefore = curW > res.weth ? curW - res.weth : 0;
        uint256 bBefore = curB > res.btc ? curB - res.btc : 0;

        ICoreVault(oldCore).withdraw(oldCoreBal, 0, 0, address(this), false);
        ICoreVault(oldCore).claimRewards(address(this));

        (aeroCompounded, aeroUsdX18) = _sweepWalletAero(ectx, pAero);

        uint256 wDelta = _excessAbove(ectx.weth, wBefore);
        if (_exceedsDust(ectx, ectx.weth, wDelta)) {
            _swapExactIn(_pickDeepestPairPool(ectx, tctx.clFactory, 1), ectx.weth, ectx.usdc, wDelta, MAX_SPOT_TWAP_TICKS);
        }
        uint256 bDelta = _excessAbove(ectx.cbbtc, bBefore);
        if (_exceedsDust(ectx, ectx.cbbtc, bDelta)) {
            _swapExactIn(_pickDeepestPairPool(ectx, tctx.clFactory, 2), ectx.cbbtc, ectx.usdc, bDelta, MAX_SPOT_TWAP_TICKS);
        }

        newBunkerUsdc = _excessAbove(ectx.usdc, uBefore);
        navAfterUsdX18 = Math.mulDiv(newBunkerUsdc, pUsdc, 1e6);

        uint256 minPrincipal = Math.mulDiv(oldPrincipalUsd, 10_000 - MAX_SAME_PAIR_ROTATION_LOSS_BPS, 10_000);
        uint256 minAero = aeroUsdX18 > 0 ? Math.mulDiv(aeroUsdX18, 9_700, 10_000) : 0;
        if (navAfterUsdX18 < minPrincipal + minAero) {
            revert ExcessiveRotationSlippage(oldPrincipalUsd + aeroUsdX18, navAfterUsdX18, MAX_SAME_PAIR_ROTATION_LOSS_BPS);
        }
    }

    function rotateCashToCore(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        uint8 targetIdx,
        address newCore,
        uint256 bunkerUsdc,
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

        uint256 totU = bunkerUsdc + res.usdc;
        uint256 curU = IERC20(ectx.usdc).balanceOf(address(this));
        uint256 curW = IERC20(ectx.weth).balanceOf(address(this));
        uint256 curB = IERC20(ectx.cbbtc).balanceOf(address(this));
        uint256 uBase = curU > totU ? curU - totU : 0;
        uint256 wBase = curW > res.weth ? curW - res.weth : 0;
        uint256 bBase = curB > res.btc ? curB - res.btc : 0;

        uint8 tgtGroup = _pairGroup(targetIdx);
        oldPrincipalUsd = Math.mulDiv(totU, pUsdc, 1e6) + Math.mulDiv(res.weth, pEth, 1e18)
            + Math.mulDiv(res.btc, pBtc, 1e8);
        (aeroCompounded, aeroUsdX18) = _sweepWalletAero(ectx, pAero);
        _bridgeOtherCrypto(ectx, tctx.clFactory, tgtGroup, wBase, bBase);
        uint256 targetCryptoBps = _vaultCryptoShareBps(ectx, tctx.gaugeFactory, newCore, tgtGroup, pEth, pBtc, pUsdc);

        _prebalanceDelta(ectx, tctx.clFactory, tgtGroup, uBase, wBase, bBase, targetCryptoBps, pEth, pBtc, pUsdc, false);

        uint256 cBefore = IERC20(newCore).balanceOf(address(this));
        _depositDeltaIntoCore(ectx, tctx.clFactory, tgtGroup, newCore, uBase, wBase, bBase, pEth, pBtc, pUsdc);
        newCoreShares = IERC20(newCore).balanceOf(address(this)) - cBefore;
        if (newCoreShares == 0) revert RotationNotEligible("Zero target shares");

        MetaVaultV4TelemetryLib.tryConsolidate(newCore);

        navAfterUsdX18 = MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, newCore, newCoreShares, pEth, pBtc, pUsdc);
        newRes = ResidualState({
            usdc: _excessAbove(ectx.usdc, uBase),
            weth: _excessAbove(ectx.weth, wBase),
            btc: _excessAbove(ectx.cbbtc, bBase)
        });
        uint256 remUsd = Math.mulDiv(newRes.usdc, pUsdc, 1e6) + Math.mulDiv(newRes.weth, pEth, 1e18)
            + Math.mulDiv(newRes.btc, pBtc, 1e8);
        uint256 maxRem = Math.mulDiv(navAfterUsdX18, 10, 10_000);
        if (maxRem < 5e16) maxRem = 5e16;
        if (remUsd > maxRem) revert OrphanedRotationAssets(remUsd, maxRem);

        // P2-9 & P8-3 Fix: price slippage strictly against deployed CoreShares (including swept wallet AERO)!
        uint256 minPrincipal = Math.mulDiv(oldPrincipalUsd, 10_000 - MAX_SAME_PAIR_ROTATION_LOSS_BPS, 10_000);
        uint256 minAero = aeroUsdX18 > 0 ? Math.mulDiv(aeroUsdX18, 9_700, 10_000) : 0;
        if (navAfterUsdX18 < minPrincipal + minAero) {
            revert ExcessiveRotationSlippage(oldPrincipalUsd + aeroUsdX18, navAfterUsdX18, MAX_SAME_PAIR_ROTATION_LOSS_BPS);
        }
    }

    function rotateCoreToCore(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        uint8 oldIdx,
        uint8 targetIdx,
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
        oldPrincipalUsd += Math.mulDiv(res.usdc, pUsdc, 1e6) + Math.mulDiv(res.weth, pEth, 1e18)
            + Math.mulDiv(res.btc, pBtc, 1e8);

        uint256 curU = IERC20(ectx.usdc).balanceOf(address(this));
        uint256 curW = IERC20(ectx.weth).balanceOf(address(this));
        uint256 curB = IERC20(ectx.cbbtc).balanceOf(address(this));
        uint256 uBefore = curU > res.usdc ? curU - res.usdc : 0;
        uint256 wBefore = curW > res.weth ? curW - res.weth : 0;
        uint256 bBefore = curB > res.btc ? curB - res.btc : 0;

        ICoreVault(oldCore).withdraw(oldCoreBal, 0, 0, address(this), false);
        ICoreVault(oldCore).claimRewards(address(this));

        (aeroCompounded, aeroUsdX18) = _sweepWalletAero(ectx, pAero);

        uint8 tgtGroup = _pairGroup(targetIdx);
        _bridgeOtherCrypto(ectx, tctx.clFactory, tgtGroup, wBefore, bBefore);

        uint256 targetCryptoBps = _vaultCryptoShareBps(ectx, tctx.gaugeFactory, newCore, tgtGroup, pEth, pBtc, pUsdc);
        _prebalanceDelta(ectx, tctx.clFactory, tgtGroup, uBefore, wBefore, bBefore, targetCryptoBps, pEth, pBtc, pUsdc, false);

        uint256 cBefore = IERC20(newCore).balanceOf(address(this));
        _depositDeltaIntoCore(ectx, tctx.clFactory, tgtGroup, newCore, uBefore, wBefore, bBefore, pEth, pBtc, pUsdc);
        newCoreShares = IERC20(newCore).balanceOf(address(this)) - cBefore;
        if (newCoreShares == 0) revert RotationNotEligible("Zero target shares");

        MetaVaultV4TelemetryLib.tryConsolidate(newCore);

        navAfterUsdX18 = MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, newCore, newCoreShares, pEth, pBtc, pUsdc);
        newRes = ResidualState({
            usdc: _excessAbove(ectx.usdc, uBefore),
            weth: _excessAbove(ectx.weth, wBefore),
            btc: _excessAbove(ectx.cbbtc, bBefore)
        });
        uint256 remUsd = Math.mulDiv(newRes.usdc, pUsdc, 1e6) + Math.mulDiv(newRes.weth, pEth, 1e18)
            + Math.mulDiv(newRes.btc, pBtc, 1e8);
        uint256 maxRem = Math.mulDiv(navAfterUsdX18, 10, 10_000);
        if (maxRem < 5e16) maxRem = 5e16;
        if (remUsd > maxRem) revert OrphanedRotationAssets(remUsd, maxRem);

        uint256 maxLossBps =
            _pairGroup(oldIdx) == tgtGroup ? MAX_SAME_PAIR_ROTATION_LOSS_BPS : MAX_CROSS_ROTATION_LOSS_BPS;
        uint256 minPrincipal = Math.mulDiv(oldPrincipalUsd, 10_000 - maxLossBps, 10_000);
        uint256 minAero = aeroUsdX18 > 0 ? Math.mulDiv(aeroUsdX18, 9_700, 10_000) : 0;
        if (navAfterUsdX18 < minPrincipal + minAero) {
            revert ExcessiveRotationSlippage(oldPrincipalUsd + aeroUsdX18, navAfterUsdX18, maxLossBps);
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

    function _bridgeOtherCrypto(ExecCtx memory ectx, address clFactory, uint8 tgtGroup, uint256 wBase, uint256 bBase)
        internal
    {
        if (tgtGroup == 1) {
            uint256 bDelta = _excessAbove(ectx.cbbtc, bBase);
            if (_exceedsDust(ectx, ectx.cbbtc, bDelta)) {
                _swapExactIn(_pickDeepestEthBtcPool(ectx, clFactory), ectx.cbbtc, ectx.weth, bDelta, MAX_SPOT_TWAP_TICKS);
            }
        } else {
            uint256 wDelta = _excessAbove(ectx.weth, wBase);
            if (_exceedsDust(ectx, ectx.weth, wDelta)) {
                _swapExactIn(_pickDeepestEthBtcPool(ectx, clFactory), ectx.weth, ectx.cbbtc, wDelta, MAX_SPOT_TWAP_TICKS);
            }
        }
    }

    function compoundAeroIntoCore(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        uint8 idx,
        address activeCore,
        bool isPreDepositHook,
        ResidualState memory res
    ) public returns (uint256 aeroSpent, uint256 coreSharesAdded, ResidualState memory newRes) {
        newRes = res;
        (bool locked,) = ICoreVault(activeCore).isLockupActive();
        MetaVaultTelemetryLib.verifySequencerAndTwap(ectx.sequencerFeed, ICoreVault(activeCore).POOL(), MAX_SPOT_TWAP_TICKS);
        (uint256 pEth, uint256 pBtc, uint256 pUsdc) = MetaVaultTelemetryLib.readCorePrices(tctx);
        uint256 resUsd = Math.mulDiv(res.usdc, pUsdc, 1e6) + Math.mulDiv(res.weth, pEth, 1e18)
            + Math.mulDiv(res.btc, pBtc, 1e8);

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

        uint256 curU = IERC20(ectx.usdc).balanceOf(address(this));
        uint256 curW = IERC20(ectx.weth).balanceOf(address(this));
        uint256 curB = IERC20(ectx.cbbtc).balanceOf(address(this));
        uint256 uBefore = curU > res.usdc ? curU - res.usdc : 0;
        uint256 wBefore = curW > res.weth ? curW - res.weth : 0;
        uint256 bBefore = curB > res.btc ? curB - res.btc : 0;
        uint256 cBefore = IERC20(activeCore).balanceOf(address(this));

        if (aeroSpent > 0) {
            _swapExactIn(ectx.aeroWethPool, ectx.aero, ectx.weth, aeroSpent, 150);
        }
        uint8 group = _pairGroup(idx);
        if (group == 2) {
            uint256 wDelta = _excessAbove(ectx.weth, wBefore);
            if (_exceedsDust(ectx, ectx.weth, wDelta)) {
                _swapExactIn(_pickDeepestEthBtcPool(ectx, tctx.clFactory), ectx.weth, ectx.cbbtc, wDelta, MAX_SPOT_TWAP_TICKS);
            }
        } else {
            uint256 bDelta = _excessAbove(ectx.cbbtc, bBefore);
            if (_exceedsDust(ectx, ectx.cbbtc, bDelta)) {
                _swapExactIn(_pickDeepestEthBtcPool(ectx, tctx.clFactory), ectx.cbbtc, ectx.weth, bDelta, MAX_SPOT_TWAP_TICKS);
            }
        }

        uint256 targetCryptoBps = _vaultCryptoShareBps(ectx, tctx.gaugeFactory, activeCore, group, pEth, pBtc, pUsdc);
        _prebalanceDelta(ectx, tctx.clFactory, group, uBefore, wBefore, bBefore, targetCryptoBps, pEth, pBtc, pUsdc, false);
        _depositDeltaIntoCore(ectx, tctx.clFactory, group, activeCore, uBefore, wBefore, bBefore, pEth, pBtc, pUsdc);

        coreSharesAdded = IERC20(activeCore).balanceOf(address(this)) - cBefore;
        uint256 minUsd = Math.mulDiv(aeroUsd, 9_700, 10_000) + Math.mulDiv(resUsd, 9_885, 10_000);
        if (minUsd > COMPOUND_DUST_BUFFER_USD_X18) minUsd -= COMPOUND_DUST_BUFFER_USD_X18;
        if (coreSharesAdded == 0) revert ExcessiveCompoundSlippage(0, minUsd);

        // V4-C01 / P2-9 Fix: price strictly on deployed CoreShares + record exact donation-proof carryover residual!
        uint256 sharesUsd = MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, activeCore, coreSharesAdded, pEth, pBtc, pUsdc);
        newRes = ResidualState({
            usdc: _excessAbove(ectx.usdc, uBefore),
            weth: _excessAbove(ectx.weth, wBefore),
            btc: _excessAbove(ectx.cbbtc, bBefore)
        });
        uint256 remUsd = Math.mulDiv(newRes.usdc, pUsdc, 1e6) + Math.mulDiv(newRes.weth, pEth, 1e18)
            + Math.mulDiv(newRes.btc, pBtc, 1e8);
        uint256 maxRem = Math.mulDiv(sharesUsd, 10, 10_000);
        if (maxRem < 5e16) maxRem = 5e16;
        if (remUsd > maxRem) revert OrphanedRotationAssets(remUsd, maxRem);
        if (sharesUsd < minUsd) revert ExcessiveCompoundSlippage(sharesUsd, minUsd);
    }

    /*//////////////////////////////////////////////////////////////
                          INTERNAL HELPERS
    //////////////////////////////////////////////////////////////*/

    function _pairGroup(uint8 idx) internal pure returns (uint8) {
        return idx <= 1 ? 1 : 2;
    }

    function _twoTokParams(
        ExecCtx memory ectx,
        address clFactory,
        uint8 group,
        uint256 uBase,
        uint256 wBase,
        uint256 bBase,
        uint256 pEth,
        uint256 pBtc,
        uint256 pUsdc
    ) internal view returns (MetaV4SwapLib.TwoTokenParams memory) {
        return MetaV4SwapLib.TwoTokenParams({
            swapSlot: EXPECTED_SWAP_POOL_SLOT,
            swapPool: _pickDeepestPairPool(ectx, clFactory, group),
            tokA: group == 1 ? ectx.weth : ectx.cbbtc,
            decA: group == 1 ? 1e18 : 1e8,
            pA: group == 1 ? pEth : pBtc,
            dustA: group == 1 ? 5e11 : 5,
            minA: group == 1 ? 1e12 : 10,
            tokB: ectx.usdc,
            decB: 1e6,
            pB: pUsdc,
            dustB: 1,
            minB: 20_000,
            baseA: group == 1 ? wBase : bBase,
            baseB: uBase,
            maxTwapDiff: MAX_SPOT_TWAP_TICKS
        });
    }

    function _depositDeltaIntoCore(
        ExecCtx memory ectx,
        address clFactory,
        uint8 group,
        address targetCore,
        uint256 uBase,
        uint256 wBase,
        uint256 bBase,
        uint256 pEth,
        uint256 pBtc,
        uint256 pUsdc
    ) internal {
        MetaV4SwapLib.depositDelta2Pass(
            _twoTokParams(ectx, clFactory, group, uBase, wBase, bBase, pEth, pBtc, pUsdc), targetCore
        );
    }

    function _prebalanceDelta(
        ExecCtx memory ectx,
        address clFactory,
        uint8 group,
        uint256 uBase,
        uint256 wBase,
        uint256 bBase,
        uint256 targetCryptoBps,
        uint256 pEth,
        uint256 pBtc,
        uint256 pUsdc,
        bool isResidualPass
    ) internal {
        MetaV4SwapLib.prebalance2Token(
            _twoTokParams(ectx, clFactory, group, uBase, wBase, bBase, pEth, pBtc, pUsdc),
            targetCryptoBps,
            isResidualPass
        );
    }

    function _vaultCryptoShareBps(
        ExecCtx memory ectx,
        address gaugeFactory,
        address coreVault,
        uint8 group,
        uint256 pEth,
        uint256 pBtc,
        uint256 pUsdc
    ) internal returns (uint256) {
        return MetaVaultV4TelemetryLib.prepareTargetTokenShareBps(
            coreVault,
            gaugeFactory,
            group == 1 ? ectx.weth : ectx.cbbtc,
            group == 1 ? pEth : pBtc,
            group == 1 ? 1e18 : 1e8,
            pUsdc,
            1e6
        );
    }

    function _pickDeepestPairPool(ExecCtx memory ectx, address clFactory, uint8 group) internal view returns (address) {
        return MetaVaultV4TelemetryLib.pickDeepestPool(
            clFactory, group == 1 ? ectx.poolEthCl50 : ectx.poolBtcCl50, group == 1 ? ectx.poolEthCl100 : ectx.poolBtcCl100
        );
    }

    function _pickDeepestEthBtcPool(ExecCtx memory ectx, address clFactory) internal view returns (address) {
        return MetaVaultV4TelemetryLib.pickDeepestPool(clFactory, ectx.bridgeWethCbBtc, ectx.bridgeWethCbBtcAlt);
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
