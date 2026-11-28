// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICLPool} from "../interfaces/IAeroCL.sol";
import {ActiveYieldState, AeroStreamState, ICoreVault, PositionState} from "../interfaces/IAeroALM.sol";
import {StrategyMathLib} from "./StrategyMathLib.sol";
import {OracleGuardLib} from "./OracleGuardLib.sol";
import {AeroAdapterLib} from "./AeroAdapterLib.sol";
import {TapeAnalyticsLib} from "./TapeAnalyticsLib.sol";
import {CoreVaultLogicLib} from "./CoreVaultLogicLib.sol";
import {MetaVaultTelemetryLib} from "./MetaVaultTelemetryLib.sol";

interface IVaultRouterExec {
    function depositDual(
        address coreVault,
        bool autoCompound,
        uint256 amount0Desired,
        uint256 amount1Desired,
        uint256 minSharesOut,
        address receiver
    ) external payable returns (uint256 sharesOut, uint256 used0, uint256 used1);

    function zapInSingleToken(
        address coreVault,
        bool autoCompound,
        address tokenIn,
        uint256 amountIn,
        uint16 maxSpotSlippageBps,
        uint256 minSharesOut,
        address receiver
    ) external returns (uint256 sharesOut);
}

/// @title MetaVaultExecLib
/// @notice External DELEGATECALL execution library for Freevert `UsdcMetaVault` v3 (5-slot dynamic + BTC Wide Bunker).
/// @dev Features:
///      - Smart 1-hop cross-asset bridging (eliminates OOR WETH -> cbBTC -> USDC double-swaps!)
///      - >2% pair imbalance pre-balancing via deepest 1h-TWAP twin pool before CoreVault deposit
///      - Bounded 2-pass sweep in `_depositAllHeldIntoCore` (eliminates 30bps simFee residual `OrphanedRotationAssets`)
///      - Dynamic range-mismatch principal slippage floors (15..115 same-pair, 30..130 cross) + separate AERO floor
library MetaVaultExecLib {
    using SafeERC20 for IERC20;

    bytes32 internal constant EXPECTED_SWAP_POOL_SLOT =
        0x91e3a764c3d5910b6819a33d78e02f491ab6f23c1b849e72f38471c5a4d2c902;

    uint16 internal constant MAX_SPOT_TWAP_TICKS = 35;
    uint16 internal constant MAX_WITHDRAW_TWAP_TICKS = 65;
    uint256 internal constant MIN_COMPOUND_AERO = 1e15;
    uint256 internal constant PRE_DEPOSIT_COMPOUND_MIN_USD_X18 = 2e18; // $2.00 BTC-safe floor
    uint256 internal constant MIN_WITHDRAW_SWAP_AERO = 1e17; // 0.1 AERO dust floor on withdraw swap
    uint256 internal constant COMPOUND_DUST_BUFFER_USD_X18 = 5e15; // $0.005 satoshi-rounding buffer

    uint256 internal constant TWIN_MAX_NAV_LOSS_BPS = 15;
    uint256 internal constant SAME_PAIR_MAX_NAV_LOSS_CAP_BPS = 115; // Clears 44bps dynamic fee + CL lag at 100% mismatch
    uint256 internal constant CROSS_MAX_NAV_LOSS_CAP_BPS = 130; // Clears cross-asset dynamic fee + CL lag on OOR hop
    uint256 internal constant FIRST_SEED_MAX_NAV_LOSS_BPS = 40;
    uint256 internal constant MAX_DEPOSIT_ZAP_LOSS_BPS = 110;
    uint256 internal constant PREBALANCE_MIN_IMBALANCE_BPS = 200; // >2.0% imbalance pre-balanced on deepest twin

    struct ExecCtx {
        address router;
        address sequencerFeed;
        address usdc;
        address weth;
        address cbbtc;
        address aero;
        address bridgeWethUsdc;
        address bridgeUsdcCbBtc;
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

    function executeDepositZap(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        uint8,
        address activeCore,
        uint256 usdcAmount,
        address receiver
    ) public returns (uint256 deltaCore) {
        // P11-M02 Fix: enforce fail-closed 5m TWAP guard directly on activeCore.POOL()
        MetaVaultTelemetryLib.verifySequencerAndTwap(
            ectx.sequencerFeed, ICoreVault(activeCore).POOL(), MAX_SPOT_TWAP_TICKS
        );
        (uint256 pEth, uint256 pBtc, uint256 pUsdc) = MetaVaultTelemetryLib.readCorePrices(tctx);

        uint256 uBefore = IERC20(ectx.usdc).balanceOf(address(this));
        uint256 wBefore = IERC20(ectx.weth).balanceOf(address(this));
        uint256 bBefore = IERC20(ectx.cbbtc).balanceOf(address(this));
        uint256 cBefore = IERC20(activeCore).balanceOf(address(this));

        IERC20(ectx.usdc).safeTransferFrom(msg.sender, address(this), usdcAmount);

        IERC20(ectx.usdc).forceApprove(ectx.router, usdcAmount);
        IVaultRouterExec(ectx.router)
            .zapInSingleToken(activeCore, false, ectx.usdc, usdcAmount, MAX_SPOT_TWAP_TICKS, 1, address(this));
        IERC20(ectx.usdc).forceApprove(ectx.router, 0);

        deltaCore = IERC20(activeCore).balanceOf(address(this)) - cBefore;

        uint256 excessUsdc = _excessAbove(ectx.usdc, uBefore);
        uint256 excessWeth = _excessAbove(ectx.weth, wBefore);
        uint256 excessBtc = _excessAbove(ectx.cbbtc, bBefore);

        uint256 inputUsdX18 = Math.mulDiv(usdcAmount, pUsdc, 1e6);
        uint256 outUsdX18 = MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, activeCore, deltaCore, pEth, pBtc, pUsdc)
            + Math.mulDiv(excessUsdc, pUsdc, 1e6) + Math.mulDiv(excessWeth, pEth, 1e18)
            + Math.mulDiv(excessBtc, pBtc, 1e8);
        uint256 minOutUsdX18 = Math.mulDiv(inputUsdX18, 10_000 - MAX_DEPOSIT_ZAP_LOSS_BPS, 10_000);
        if (outUsdX18 < minOutUsdX18) {
            revert ExcessiveDepositSlippage(outUsdX18, minOutUsdX18);
        }

        _refundExcessAbove(ectx.usdc, uBefore, receiver);
        _refundExcessAbove(ectx.weth, wBefore, receiver);
        _refundExcessAbove(ectx.cbbtc, bBefore, receiver);
    }

    function executeWithdrawToUsdc(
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

        if (actSupBefore > 0) {
            ICoreVault(activeCore).claimRewards(address(this));
        }

        ICoreVault(activeCore).withdraw(coreToBurn, 0, 0, address(this), false);

        if (actSupBefore > 0) {
            ICoreVault(activeCore).claimRewards(address(this));
        }

        uint256 aeroAvail = IERC20(ectx.aero).balanceOf(address(this));
        uint256 userAeroShare = (aeroEligibleShares > 0 && actSupBefore > 0)
            ? Math.mulDiv(aeroAvail, aeroEligibleShares, actSupBefore, Math.Rounding.Floor)
            : 0;

        MetaVaultTelemetryLib.verifySequencerAndTwap(
            ectx.sequencerFeed, ICoreVault(activeCore).POOL(), MAX_WITHDRAW_TWAP_TICKS
        );

        if (userAeroShare >= MIN_WITHDRAW_SWAP_AERO) {
            (uint256 pEth,,,) = MetaVaultTelemetryLib.tryReadPrices(tctx);
            if (OracleGuardLib.tryReadAeroPriceWithFallback(tctx.feedAero, ectx.aero, ectx.aeroWethPool, pEth) > 0) {
                _swapExactIn(ectx.aeroWethPool, ectx.aero, ectx.weth, userAeroShare, 150);
            }
        }

        uint256 wethToConvert = _excessAbove(ectx.weth, wBefore);
        if (wethToConvert > 0) {
            _swapExactIn(ectx.bridgeWethUsdc, ectx.weth, ectx.usdc, wethToConvert, MAX_WITHDRAW_TWAP_TICKS);
        }

        uint256 btcToConvert = _excessAbove(ectx.cbbtc, bBefore);
        if (btcToConvert > 0) {
            _swapExactIn(ectx.bridgeUsdcCbBtc, ectx.cbbtc, ectx.usdc, btcToConvert, MAX_WITHDRAW_TWAP_TICKS);
        }

        usdcOut = _excessAbove(ectx.usdc, uBefore);
    }

    struct RotState {
        uint256 pEth;
        uint256 pBtc;
        uint256 pUsdc;
        uint256 pAero;
        uint8 targetGroup;
        uint256 targetCryptoBps;
        uint256 maxLossBps;
    }

    function executeRotation(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        uint8 oldIdx,
        uint8 targetIdx,
        address oldCore,
        address newCore,
        address altTargetPool,
        uint256 oldCoreBal
    )
        public
        returns (
            uint256 newCoreShares,
            uint256 aeroCompounded,
            uint256 aeroUsdX18,
            uint256 oldPrincipalUsdX18,
            uint256 usdAfterX18
        )
    {
        MetaVaultTelemetryLib.verifySequencerAndTwap(
            ectx.sequencerFeed, ICoreVault(oldCore).POOL(), MAX_SPOT_TWAP_TICKS
        );
        MetaVaultTelemetryLib.verifySequencerAndTwap(address(0), ICoreVault(newCore).POOL(), MAX_SPOT_TWAP_TICKS);

        RotState memory rs;
        (rs.pEth, rs.pBtc, rs.pUsdc) = MetaVaultTelemetryLib.readCorePrices(tctx);
        rs.pAero = OracleGuardLib.tryReadAeroPriceWithFallback(tctx.feedAero, ectx.aero, ectx.aeroWethPool, rs.pEth);

        try ICoreVault(oldCore).pokeFees() {} catch (bytes memory err) {
            _rethrowIfGasStarved(err);
        }
        // P8-M02 Fix: if MetaVault is sole LP with hadLockedDeposit armed, skip pre-withdraw claimRewards so
        // oldCore.withdraw(oldCoreBal) hits isFullExit == true and flushes mature gauge AERO into MetaVault's 6h lock.
        (, bool oldHadLocked) = OracleGuardLib.readStreamCommitSnapshot(oldCore);
        if (!(oldCoreBal == ICoreVault(oldCore).activeSupply() && oldHadLocked)) {
            ICoreVault(oldCore).claimRewards(address(this));
        }

        rs.targetGroup = _pairGroup(targetIdx);
        bool willReseed = AeroAdapterLib.willReseedTarget(newCore, tctx.gaugeFactory);
        // P11-H01 & P22-A1 Fix: verify target spotTick is in-range and heal/reject excess idle cash on non-reseeding entry
        if (!willReseed) {
            if (!AeroAdapterLib.isTargetSpotInRange(newCore)) {
                revert RotationNotEligible("Target vault out of range");
            }
            MetaVaultTelemetryLib.ensureTargetCleanForEntry(newCore);
        }
        rs.targetCryptoBps =
            willReseed ? 5_000 : _vaultCryptoShareBps(ectx, newCore, rs.targetGroup, rs.pEth, rs.pBtc, rs.pUsdc);

        oldPrincipalUsdX18 = MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, oldCore, oldCoreBal, rs.pEth, rs.pBtc, rs.pUsdc)
            + MetaVaultTelemetryLib.computeHeldTokensUsd(tctx, address(this), rs.pEth, rs.pBtc, rs.pUsdc);

        // Compute dynamic mismatch / swapped notional (+ P12-L01 held foreign-group crypto) BEFORE withdrawing oldCore
        rs.maxLossBps = _computeRotationMaxLossBps(
            ectx,
            oldCore,
            oldCoreBal,
            oldPrincipalUsdX18,
            _pairGroup(oldIdx),
            rs.targetGroup,
            rs.targetCryptoBps,
            willReseed,
            rs.pEth,
            rs.pBtc,
            rs.pUsdc
        );

        // Block abandoning material unstreamedAero (>= max($1, 10 bps TVL), fail closed if pAero==0)
        MetaVaultTelemetryLib.checkUnstreamedAeroGuard(oldCore, oldCoreBal, oldPrincipalUsdX18, rs.pAero);

        ICoreVault(oldCore).withdraw(oldCoreBal, 0, 0, address(this), false);
        ICoreVault(oldCore).claimRewards(address(this));

        uint256 aeroBal = IERC20(ectx.aero).balanceOf(address(this));
        if (aeroBal >= MIN_COMPOUND_AERO && rs.pAero > 0) {
            aeroUsdX18 = Math.mulDiv(aeroBal, rs.pAero, 1e18);
            _swapExactIn(ectx.aeroWethPool, ectx.aero, ectx.weth, aeroBal, 150);
            aeroCompounded = aeroBal;
        }

        // Smart 1-hop cross-asset bridge (eliminates WETH -> cbBTC -> USDC double-swap on OOR rotations!)
        _smartBridgeForTarget(ectx, tctx.clFactory, rs);

        // Pre-balance >2% pair imbalance via deepest 1h-TWAP twin pool before entering newCore
        _prebalanceForTarget(ectx, tctx.clFactory, newCore, altTargetPool, rs);

        uint256 cBefore = IERC20(newCore).balanceOf(address(this));
        _depositAllHeldIntoCore(ectx, newCore);
        newCoreShares = IERC20(newCore).balanceOf(address(this)) - cBefore;
        if (newCoreShares == 0) revert RotationNotEligible("Zero target shares");

        usdAfterX18 = MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, newCore, newCoreShares, rs.pEth, rs.pBtc, rs.pUsdc);
        uint256 heldAfterUsdX18 = MetaVaultTelemetryLib.computeHeldTokensUsd(tctx, address(this), rs.pEth, rs.pBtc, rs.pUsdc);
        uint256 bpsCap = Math.mulDiv(usdAfterX18, 5, 10_000);
        uint256 maxHeldUsdX18 = bpsCap > 5e16 ? bpsCap : 5e16;
        if (heldAfterUsdX18 > maxHeldUsdX18) {
            revert OrphanedRotationAssets(heldAfterUsdX18, maxHeldUsdX18);
        }

        // Pass-6 F-01 Fix: separate principal floor + separate AERO floor (97.5% ETH / 97.0% BTC) + symmetric bounded dust credit
        uint256 minPrincipalOut = Math.mulDiv(oldPrincipalUsdX18, 10_000 - rs.maxLossBps, 10_000);
        uint256 aeroMinRatio = rs.targetGroup == 1 ? 9_750 : 9_700;
        uint256 minAeroOut = aeroUsdX18 > 0 ? Math.mulDiv(aeroUsdX18, aeroMinRatio, 10_000) : 0;
        if (usdAfterX18 + heldAfterUsdX18 < minPrincipalOut + minAeroOut) {
            revert ExcessiveRotationSlippage(oldPrincipalUsdX18 + aeroUsdX18, usdAfterX18 + heldAfterUsdX18, rs.maxLossBps);
        }
    }

    function executeCompoundAero(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        uint8 idx,
        address activeCore,
        bool isPreDepositHook
    ) public returns (uint256 aeroSpent, uint256 coreSharesAdded) {
        (bool locked,) = ICoreVault(activeCore).isLockupActive();

        // P11-M02 Fix: enforce fail-closed 5m TWAP guard directly on activeCore.POOL()
        MetaVaultTelemetryLib.verifySequencerAndTwap(
            ectx.sequencerFeed, ICoreVault(activeCore).POOL(), MAX_SPOT_TWAP_TICKS
        );
        (uint256 pEth, uint256 pBtc, uint256 pUsdc) = MetaVaultTelemetryLib.readCorePrices(tctx);
        uint256 pAero = OracleGuardLib.tryReadAeroPriceWithFallback(tctx.feedAero, ectx.aero, ectx.aeroWethPool, pEth);
        if (pAero == 0) revert OracleGuardLib.StaleOrInvalidChainlinkFeed(tctx.feedAero.feed);

        (uint128 u0, bool l0) = OracleGuardLib.readStreamCommitSnapshot(activeCore);
        ICoreVault(activeCore).claimRewards(address(this));

        aeroSpent = IERC20(ectx.aero).balanceOf(address(this));
        if (aeroSpent < MIN_COMPOUND_AERO) {
            if (isPreDepositHook) return (0, 0);
            // P9-M02 Fix: if claimRewards committed a new 6h locked stream or cleared stale hadLockedDeposit,
            // return (0, 0) cleanly so the CoreVault stream state change is NOT rolled back!
            (uint128 u1, bool l1) = OracleGuardLib.readStreamCommitSnapshot(activeCore);
            if (u1 > u0 || (l0 && !l1)) {
                return (0, 0);
            }
            if (locked) revert RotationNotEligible("Active gauge inside minStakeBlocks");
            revert NothingToCompound(aeroSpent);
        }

        uint256 aeroUsdX18 = Math.mulDiv(aeroSpent, pAero, 1e18);
        if (isPreDepositHook && aeroUsdX18 < PRE_DEPOSIT_COMPOUND_MIN_USD_X18) {
            return (0, 0);
        }

        uint256 heldBeforeUsdX18 = MetaVaultTelemetryLib.computeHeldTokensUsd(tctx, address(this), pEth, pBtc, pUsdc);
        uint256 wethOut = _swapExactIn(ectx.aeroWethPool, ectx.aero, ectx.weth, aeroSpent, 150);

        uint256 cBefore = IERC20(activeCore).balanceOf(address(this));
        if (_pairGroup(idx) == 1) {
            IERC20(ectx.weth).forceApprove(ectx.router, wethOut);
            IVaultRouterExec(ectx.router)
                .zapInSingleToken(activeCore, false, ectx.weth, wethOut, MAX_SPOT_TWAP_TICKS, 1, address(this));
            IERC20(ectx.weth).forceApprove(ectx.router, 0);
        } else {
            uint256 usdcOut = _swapExactIn(ectx.bridgeWethUsdc, ectx.weth, ectx.usdc, wethOut, MAX_SPOT_TWAP_TICKS);
            IERC20(ectx.usdc).forceApprove(ectx.router, usdcOut);
            IVaultRouterExec(ectx.router)
                .zapInSingleToken(activeCore, false, ectx.usdc, usdcOut, MAX_SPOT_TWAP_TICKS, 1, address(this));
            IERC20(ectx.usdc).forceApprove(ectx.router, 0);
        }
        // P11-M02 Post-zap fail-closed 5m TWAP check on activeCore.POOL()
        MetaVaultTelemetryLib.verifySequencerAndTwap(address(0), ICoreVault(activeCore).POOL(), MAX_SPOT_TWAP_TICKS);

        coreSharesAdded = IERC20(activeCore).balanceOf(address(this)) - cBefore;

        uint256 heldAfterUsdX18 = MetaVaultTelemetryLib.computeHeldTokensUsd(tctx, address(this), pEth, pBtc, pUsdc);
        uint256 exUsdX18 = heldAfterUsdX18 > heldBeforeUsdX18 ? heldAfterUsdX18 - heldBeforeUsdX18 : 0;
        uint256 maxExUsdX18 = Math.mulDiv(aeroUsdX18, 50, 10_000);
        if (maxExUsdX18 < 5e16) maxExUsdX18 = 5e16;
        uint256 addedUsdX18 =
            MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, activeCore, coreSharesAdded, pEth, pBtc, pUsdc)
                + (exUsdX18 > maxExUsdX18 ? maxExUsdX18 : exUsdX18);
        uint256 minRatio = _pairGroup(idx) == 1 ? 9_750 : 9_700;
        uint256 rawMin = Math.mulDiv(aeroUsdX18, minRatio, 10_000);
        uint256 minAddedUsdX18 = rawMin > COMPOUND_DUST_BUFFER_USD_X18 ? rawMin - COMPOUND_DUST_BUFFER_USD_X18 : 0;
        if (addedUsdX18 < minAddedUsdX18) {
            revert ExcessiveCompoundSlippage(addedUsdX18, minAddedUsdX18);
        }
    }

    /*//////////////////////////////////////////////////////////////
                SMART BRIDGING, PRE-BALANCING & 2-PASS SWEEP
    //////////////////////////////////////////////////////////////*/

    function _pairGroup(uint8 idx) internal pure returns (uint8) {
        return idx <= 1 ? 1 : 2;
    }

    function _vaultCryptoShareBps(
        ExecCtx memory ectx,
        address coreVault,
        uint8 pairGroup,
        uint256 pEth,
        uint256 pBtc,
        uint256 pUsdc
    ) internal view returns (uint256) {
        if (ICoreVault(coreVault).totalSupply() == 0) return 5_000;
        address crypto = pairGroup == 1 ? ectx.weth : ectx.cbbtc;
        uint256 pCrypto = pairGroup == 1 ? pEth : pBtc;
        uint256 decCrypto = pairGroup == 1 ? 1e18 : 1e8;

        bool cryptoIs0 = ICoreVault(coreVault).TOKEN0() == crypto;
        uint160 sqrtOracle = cryptoIs0
            ? OracleGuardLib.computeNormalizedSqrtPriceX96(pCrypto * 1e6, pUsdc * decCrypto)
            : OracleGuardLib.computeNormalizedSqrtPriceX96(pUsdc * decCrypto, pCrypto * 1e6);
        (uint256 v0, uint256 v1) = OracleGuardLib.underlyingAtSqrtPrice(coreVault, sqrtOracle, false);
        (uint256 cAmt, uint256 uAmt) = cryptoIs0 ? (v0, v1) : (v1, v0);
        uint256 cUsd = Math.mulDiv(cAmt, pCrypto, decCrypto);
        uint256 uUsd = Math.mulDiv(uAmt, pUsdc, 1e6);
        uint256 tot = cUsd + uUsd;
        return tot > 0 ? Math.mulDiv(cUsd, 10_000, tot) : 5_000;
    }

    function _computeRotationMaxLossBps(
        ExecCtx memory ectx,
        address oldCore,
        uint256 oldCoreBal,
        uint256 oldPrincipalUsdX18,
        uint8 oldGroup,
        uint8 targetGroup,
        uint256 targetCryptoBps,
        bool targetWasUnseeded,
        uint256 pEth,
        uint256 pBtc,
        uint256 pUsdc
    ) internal view returns (uint256 maxLossBps) {
        uint256 oldCryptoBps = _heldPlusCoreCryptoShareBps(ectx, oldCore, oldCoreBal, oldGroup, pEth, pBtc, pUsdc);
        uint256 baseCap;
        if (oldGroup == targetGroup) {
            uint256 mismatchBps =
                oldCryptoBps > targetCryptoBps ? oldCryptoBps - targetCryptoBps : targetCryptoBps - oldCryptoBps;
            // P12-L01 Fix: include held foreign-group crypto (swapped by _smartBridgeForTarget) in same-pair maxLossBps
            uint256 foreignUsd = oldGroup == 1
                ? Math.mulDiv(IERC20(ectx.cbbtc).balanceOf(address(this)), pBtc, 1e8)
                : Math.mulDiv(IERC20(ectx.weth).balanceOf(address(this)), pEth, 1e18);
            uint256 foreignBps = (foreignUsd > 0 && oldPrincipalUsdX18 > 0)
                ? Math.mulDiv(foreignUsd, 115, oldPrincipalUsdX18, Math.Rounding.Ceil)
                : 0;
            maxLossBps = TWIN_MAX_NAV_LOSS_BPS + Math.mulDiv(mismatchBps, 100, 10_000, Math.Rounding.Ceil) + foreignBps;
            baseCap = foreignUsd > 0 ? CROSS_MAX_NAV_LOSS_CAP_BPS : SAME_PAIR_MAX_NAV_LOSS_CAP_BPS;
            if (maxLossBps > baseCap) maxLossBps = baseCap;
        } else {
            uint256 swappedBps = oldCryptoBps > targetCryptoBps ? oldCryptoBps : targetCryptoBps;
            maxLossBps = TWIN_MAX_NAV_LOSS_BPS + Math.mulDiv(swappedBps, 115, 10_000, Math.Rounding.Ceil);
            baseCap = CROSS_MAX_NAV_LOSS_CAP_BPS;
            if (maxLossBps > baseCap) maxLossBps = baseCap;
        }
        if (targetWasUnseeded) {
            maxLossBps += 25; // additive first-seed/re-seed deadLiq allowance
            uint256 capWithSeed = baseCap + 25;
            if (maxLossBps > capWithSeed) maxLossBps = capWithSeed;
        }
    }

    function _heldPlusCoreCryptoShareBps(
        ExecCtx memory ectx,
        address oldCore,
        uint256 oldCoreBal,
        uint8 oldGroup,
        uint256 pEth,
        uint256 pBtc,
        uint256 pUsdc
    ) internal view returns (uint256) {
        uint256 sup = ICoreVault(oldCore).totalSupply();
        if (sup == 0 || oldCoreBal == 0) return 5_000;
        address crypto = oldGroup == 1 ? ectx.weth : ectx.cbbtc;
        uint256 pCrypto = oldGroup == 1 ? pEth : pBtc;
        uint256 decCrypto = oldGroup == 1 ? 1e18 : 1e8;

        bool cryptoIs0 = ICoreVault(oldCore).TOKEN0() == crypto;
        uint160 sqrtOracle = cryptoIs0
            ? OracleGuardLib.computeNormalizedSqrtPriceX96(pCrypto * 1e6, pUsdc * decCrypto)
            : OracleGuardLib.computeNormalizedSqrtPriceX96(pUsdc * decCrypto, pCrypto * 1e6);
        (uint256 v0, uint256 v1) = OracleGuardLib.underlyingAtSqrtPrice(oldCore, sqrtOracle, false);
        (uint256 coreC, uint256 coreU) = cryptoIs0 ? (v0, v1) : (v1, v0);

        uint256 cTot = Math.mulDiv(coreC, oldCoreBal, sup) + IERC20(crypto).balanceOf(address(this));
        uint256 uTot = Math.mulDiv(coreU, oldCoreBal, sup) + IERC20(ectx.usdc).balanceOf(address(this));
        uint256 cUsd = Math.mulDiv(cTot, pCrypto, decCrypto);
        uint256 uUsd = Math.mulDiv(uTot, pUsdc, 1e6);
        uint256 tot = cUsd + uUsd;
        return tot > 0 ? Math.mulDiv(cUsd, 10_000, tot) : 5_000;
    }

    function _smartBridgeForTarget(ExecCtx memory ectx, address clFactory, RotState memory rs) internal {
        uint256 wBal = IERC20(ectx.weth).balanceOf(address(this));
        uint256 bBal = IERC20(ectx.cbbtc).balanceOf(address(this));
        uint256 uBal = IERC20(ectx.usdc).balanceOf(address(this));

        uint256 totUsd =
            Math.mulDiv(wBal, rs.pEth, 1e18) + Math.mulDiv(bBal, rs.pBtc, 1e8) + Math.mulDiv(uBal, rs.pUsdc, 1e6);
        if (totUsd == 0) return;
        uint256 targetCryptoUsd = Math.mulDiv(totUsd, rs.targetCryptoBps, 10_000);

        if (rs.targetGroup == 1) {
            if (!_exceedsZapDust(ectx, ectx.cbbtc, bBal)) return;
            uint256 heldWUsd = Math.mulDiv(wBal, rs.pEth, 1e18);
            uint256 needWUsd = targetCryptoUsd > heldWUsd ? targetCryptoUsd - heldWUsd : 0;
            uint256 btcToBridge = Math.mulDiv(needWUsd, 1e8, rs.pBtc);
            if (btcToBridge > bBal) btcToBridge = bBal;

            address ethBtcPool = _deepestTwapPool(clFactory, ectx.bridgeWethCbBtc, ectx.bridgeWethCbBtcAlt, address(0));
            if (_exceedsZapDust(ectx, ectx.cbbtc, btcToBridge)) {
                _swapExactIn(ethBtcPool, ectx.cbbtc, ectx.weth, btcToBridge, MAX_SPOT_TWAP_TICKS);
            }
            uint256 btcRem = IERC20(ectx.cbbtc).balanceOf(address(this));
            if (_exceedsZapDust(ectx, ectx.cbbtc, btcRem)) {
                _swapExactIn(ectx.bridgeUsdcCbBtc, ectx.cbbtc, ectx.usdc, btcRem, MAX_SPOT_TWAP_TICKS);
            }
        } else {
            if (!_exceedsZapDust(ectx, ectx.weth, wBal)) return;
            uint256 heldBUsd = Math.mulDiv(bBal, rs.pBtc, 1e8);
            uint256 needBUsd = targetCryptoUsd > heldBUsd ? targetCryptoUsd - heldBUsd : 0;
            uint256 wethToBridge = Math.mulDiv(needBUsd, 1e18, rs.pEth);
            if (wethToBridge > wBal) wethToBridge = wBal;

            address ethBtcPool = _deepestTwapPool(clFactory, ectx.bridgeWethCbBtc, ectx.bridgeWethCbBtcAlt, address(0));
            if (_exceedsZapDust(ectx, ectx.weth, wethToBridge)) {
                _swapExactIn(ethBtcPool, ectx.weth, ectx.cbbtc, wethToBridge, MAX_SPOT_TWAP_TICKS);
            }
            uint256 wethRem = IERC20(ectx.weth).balanceOf(address(this));
            if (_exceedsZapDust(ectx, ectx.weth, wethRem)) {
                _swapExactIn(ectx.bridgeWethUsdc, ectx.weth, ectx.usdc, wethRem, MAX_SPOT_TWAP_TICKS);
            }
        }
    }

    function _prebalanceForTarget(
        ExecCtx memory ectx,
        address clFactory,
        address newCore,
        address altTargetPool,
        RotState memory rs
    ) internal {
        address crypto = rs.targetGroup == 1 ? ectx.weth : ectx.cbbtc;
        uint256 pCrypto = rs.targetGroup == 1 ? rs.pEth : rs.pBtc;
        uint256 decCrypto = rs.targetGroup == 1 ? 1e18 : 1e8;

        uint256 cBal = IERC20(crypto).balanceOf(address(this));
        uint256 uBal = IERC20(ectx.usdc).balanceOf(address(this));
        uint256 cUsd = Math.mulDiv(cBal, pCrypto, decCrypto);
        uint256 uUsd = Math.mulDiv(uBal, rs.pUsdc, 1e6);
        uint256 totUsd = cUsd + uUsd;
        if (totUsd == 0) return;

        uint256 targetCUsd = Math.mulDiv(totUsd, rs.targetCryptoBps, 10_000);
        uint256 diffUsd = cUsd > targetCUsd ? cUsd - targetCUsd : targetCUsd - cUsd;
        if (Math.mulDiv(diffUsd, 10_000, totUsd) <= PREBALANCE_MIN_IMBALANCE_BPS) return;

        address canonBridge = rs.targetGroup == 1 ? ectx.bridgeWethUsdc : ectx.bridgeUsdcCbBtc;
        address swapPool = _deepestTwapPool(clFactory, ICoreVault(newCore).POOL(), altTargetPool, canonBridge);

        if (cUsd > targetCUsd) {
            uint256 swapAmt = Math.mulDiv(diffUsd, decCrypto, pCrypto);
            if (swapAmt > cBal) swapAmt = cBal;
            if (_exceedsZapDust(ectx, crypto, swapAmt)) {
                _swapExactIn(swapPool, crypto, ectx.usdc, swapAmt, MAX_SPOT_TWAP_TICKS);
            }
        } else {
            uint256 swapAmt = Math.mulDiv(diffUsd, 1e6, rs.pUsdc);
            if (swapAmt > uBal) swapAmt = uBal;
            if (_exceedsZapDust(ectx, ectx.usdc, swapAmt)) {
                _swapExactIn(swapPool, ectx.usdc, crypto, swapAmt, MAX_SPOT_TWAP_TICKS);
            }
        }
    }

    function _deepestTwapPool(address clFactory, address p0, address p1, address p2)
        internal
        view
        returns (address best)
    {
        best = p0;
        uint128 bestLiq = _twapPoolLiquidity(clFactory, p0);
        if (p1 != address(0) && p1 != best) {
            uint128 l1 = _twapPoolLiquidity(clFactory, p1);
            if (l1 > bestLiq) {
                best = p1;
                bestLiq = l1;
            }
        }
        if (p2 != address(0) && p2 != best && _twapPoolLiquidity(clFactory, p2) > bestLiq) {
            best = p2;
        }
    }

    function _twapPoolLiquidity(address clFactory, address pool) internal view returns (uint128) {
        (bool ok,,,, uint128 pLiq1h,) = TapeAnalyticsLib.observeNetPoolFeesAndLiq(clFactory, pool, 3_600);
        if (!ok || pLiq1h == 0) return 0;
        // P20-A3 Fix: cap live spot liquidity by 1h TWAP (blocks JIT flash inflation AND detects post-withdraw pool depletion!)
        uint128 spotLiq = ICLPool(pool).liquidity();
        return spotLiq < pLiq1h ? spotLiq : pLiq1h;
    }

    function _depositAllHeldIntoCore(ExecCtx memory ectx, address targetCore) internal {
        MetaVaultTelemetryLib.verifySequencerAndTwap(address(0), ICoreVault(targetCore).POOL(), MAX_SPOT_TWAP_TICKS);
        address t0 = ICoreVault(targetCore).TOKEN0();
        address t1 = ICoreVault(targetCore).TOKEN1();

        uint256 initB0 = IERC20(t0).balanceOf(address(this));
        uint256 initB1 = IERC20(t1).balanceOf(address(this));

        // Pass-6 Finding 1 Fix: bounded 2-pass sweep shrinks VaultRouter 30bps simFee mismatch residual to < 0.07 bps
        // while skipping Pass 2 whenever Pass 1 already placed >= 99.98% (<= 2 bps residual, saving ~1.5M gas).
        for (uint8 pass = 0; pass < 2; ++pass) {
            uint256 b0 = IERC20(t0).balanceOf(address(this));
            uint256 b1 = IERC20(t1).balanceOf(address(this));
            if (b0 > 0 && b1 > 0) {
                IERC20(t0).forceApprove(ectx.router, b0);
                IERC20(t1).forceApprove(ectx.router, b1);
                try IVaultRouterExec(ectx.router).depositDual(targetCore, false, b0, b1, 0, address(this)) {}
                catch (bytes memory err) {
                    _rethrowIfGasStarved(err);
                }
                IERC20(t0).forceApprove(ectx.router, 0);
                IERC20(t1).forceApprove(ectx.router, 0);
            }

            b0 = IERC20(t0).balanceOf(address(this));
            if (_exceedsZapDust(ectx, t0, b0)) {
                IERC20(t0).forceApprove(ectx.router, b0);
                try IVaultRouterExec(ectx.router)
                    .zapInSingleToken(targetCore, false, t0, b0, MAX_SPOT_TWAP_TICKS, 0, address(this)) {}
                catch (bytes memory err) {
                    _rethrowIfGasStarved(err);
                }
                IERC20(t0).forceApprove(ectx.router, 0);
            }

            b1 = IERC20(t1).balanceOf(address(this));
            if (_exceedsZapDust(ectx, t1, b1)) {
                IERC20(t1).forceApprove(ectx.router, b1);
                try IVaultRouterExec(ectx.router)
                    .zapInSingleToken(targetCore, false, t1, b1, MAX_SPOT_TWAP_TICKS, 0, address(this)) {}
                catch (bytes memory err) {
                    _rethrowIfGasStarved(err);
                }
                IERC20(t1).forceApprove(ectx.router, 0);
            }

            uint256 rem0 = IERC20(t0).balanceOf(address(this));
            uint256 rem1 = IERC20(t1).balanceOf(address(this));
            bool needPass2 = (_exceedsZapDust(ectx, t0, rem0) && rem0 > initB0 / 5_000)
                || (_exceedsZapDust(ectx, t1, rem1) && rem1 > initB1 / 5_000);
            if (!needPass2) {
                break;
            }
        }

        try ICoreVault(targetCore).consolidateStaging() {}
        catch (bytes memory err) {
            if (err.length < 4 || bytes4(err) != CoreVaultLogicLib.ConsolidateNotEligible.selector) {
                if (err.length > 0) {
                    assembly ("memory-safe") {
                        revert(add(err, 32), mload(err))
                    }
                }
                revert InsufficientGasForRotation();
            }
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
            revert InsufficientGasForRotation();
        }
    }

    function _exceedsZapDust(ExecCtx memory ectx, address token, uint256 amount) internal pure returns (bool) {
        if (token == ectx.usdc) return amount >= 10_000;
        if (token == ectx.weth) return amount >= 5e11; // < $0.025 up to ETH=$50k
        if (token == ectx.cbbtc) return amount >= 5; // 4 sats < $0.020 up to BTC=$500k
        return amount > 0;
    }

    function _swapExactIn(address pool, address tokenIn, address tokenOut, uint256 amountIn, uint16 maxTwapDiff)
        internal
        returns (uint256 amountOut)
    {
        if (amountIn == 0) return 0;
        MetaVaultTelemetryLib.verifySequencerAndTwap(address(0), pool, maxTwapDiff);

        bool zeroForOne = ICLPool(pool).token0() == tokenIn;
        uint256 outBefore = IERC20(tokenOut).balanceOf(address(this));

        assembly ("memory-safe") {
            tstore(EXPECTED_SWAP_POOL_SLOT, pool)
        }
        uint160 priceLimit = zeroForOne ? StrategyMathLib.MIN_SQRT_RATIO + 1 : StrategyMathLib.MAX_SQRT_RATIO - 1;
        ICLPool(pool).swap(address(this), zeroForOne, int256(amountIn), priceLimit, "");

        address leftover;
        assembly ("memory-safe") {
            leftover := tload(EXPECTED_SWAP_POOL_SLOT)
        }
        if (leftover != address(0)) revert UnauthorizedSwapCallback(pool);

        MetaVaultTelemetryLib.verifySequencerAndTwap(address(0), pool, maxTwapDiff);

        amountOut = IERC20(tokenOut).balanceOf(address(this)) - outBefore;
    }

    function _excessAbove(address token, uint256 baseline) internal view returns (uint256) {
        uint256 cur = IERC20(token).balanceOf(address(this));
        return cur > baseline ? cur - baseline : 0;
    }

    function _refundExcessAbove(address token, uint256 baseline, address receiver) internal {
        uint256 ex = _excessAbove(token, baseline);
        if (ex > 0) {
            IERC20(token).safeTransfer(receiver, ex);
        }
    }
}
