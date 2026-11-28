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
import {IVaultRouterExec} from "./MetaVaultExecLib.sol";

/// @title EthBtcMetaExecLib
/// @notice External DELEGATECALL execution library for Freevert `EthBtcMetaVault` v3 (`fvMETA-ETHBTC`).
/// @dev Handles 1-hop WETH entry/exit, capital-efficient split USDC entry/exit, zero-swap CL1 <-> CL10 twin rotations,
///      and 1-hop AERO -> WETH auto-compounding.
library EthBtcMetaExecLib {
    using SafeERC20 for IERC20;

    bytes32 internal constant EXPECTED_SWAP_POOL_SLOT =
        0x74c2e1961fb157be90fb2df5b40812d9b7e2063db37a57f2d61f849d4b7d9802;

    uint16 internal constant MAX_SPOT_TWAP_TICKS = 35;
    uint16 internal constant MAX_WITHDRAW_TWAP_TICKS = 65;

    uint256 internal constant MIN_COMPOUND_AERO = 1e15; // 0.001 AERO
    uint256 internal constant PRE_DEPOSIT_COMPOUND_MIN_USD_X18 = 2e18; // $2.00 BTC-safe pre-deposit floor (M-02)
    uint256 internal constant MIN_WITHDRAW_SWAP_AERO = 1e17; // 0.1 AERO dust floor on withdraw swap
    uint256 internal constant COMPOUND_DUST_BUFFER_USD_X18 = 5e15; // $0.005 satoshi-rounding buffer

    uint256 internal constant TWIN_MAX_NAV_LOSS_BPS = 15; // 0.15% base max NAV loss on aligned twin rotation
    uint256 internal constant FIRST_SEED_MAX_NAV_LOSS_BPS = 40; // 0.40% when seeding unseeded target
    uint256 internal constant MAX_WETH_DEPOSIT_LOSS_BPS = 110; // M-01 Fix: clears 44bps dynamic fee + CL lag at 100% OOR
    uint256 internal constant MAX_USDC_DEPOSIT_LOSS_BPS = 110; // M-01 Fix: clears 44bps dynamic fee + CL lag on split USDC
    uint256 internal constant PREBALANCE_MIN_IMBALANCE_BPS = 200; // >2.0% imbalance pre-balanced on deepest (CL1, CL10)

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
                    1-HOP WETH DEPOSIT & SPLIT USDC DEPOSIT
    //////////////////////////////////////////////////////////////*/

    function executeDepositWeth(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        address activeCore,
        uint256 wethAmount,
        address receiver
    ) public returns (uint256 deltaCore, uint256 depositedUsdX18) {
        MetaVaultTelemetryLib.verifySequencerAndTwap(ectx.sequencerFeed, ICoreVault(activeCore).POOL(), MAX_SPOT_TWAP_TICKS);
        (uint256 pEth, uint256 pBtc, uint256 pUsdc) = MetaVaultTelemetryLib.readCorePrices(tctx);

        uint256 wBefore = IERC20(ectx.weth).balanceOf(address(this));
        uint256 bBefore = IERC20(ectx.cbbtc).balanceOf(address(this));
        uint256 cBefore = IERC20(activeCore).balanceOf(address(this));

        IERC20(ectx.weth).safeTransferFrom(msg.sender, address(this), wethAmount);

        IERC20(ectx.weth).forceApprove(ectx.router, wethAmount);
        IVaultRouterExec(ectx.router)
            .zapInSingleToken(activeCore, false, ectx.weth, wethAmount, MAX_SPOT_TWAP_TICKS, 1, address(this));
        IERC20(ectx.weth).forceApprove(ectx.router, 0);

        deltaCore = IERC20(activeCore).balanceOf(address(this)) - cBefore;

        uint256 exWeth = _excessAbove(ectx.weth, wBefore);
        uint256 exBtc = _excessAbove(ectx.cbbtc, bBefore);

        uint256 inputUsdX18 = Math.mulDiv(wethAmount, pEth, 1e18);
        depositedUsdX18 = MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, activeCore, deltaCore, pEth, pBtc, pUsdc);
        uint256 totalOutUsdX18 = depositedUsdX18 + Math.mulDiv(exWeth, pEth, 1e18) + Math.mulDiv(exBtc, pBtc, 1e8);
        uint256 minOutUsdX18 = Math.mulDiv(inputUsdX18, 10_000 - MAX_WETH_DEPOSIT_LOSS_BPS, 10_000);
        if (totalOutUsdX18 < minOutUsdX18) {
            revert ExcessiveDepositSlippage(totalOutUsdX18, minOutUsdX18);
        }

        _refundExcessAbove(ectx.weth, wBefore, receiver);
        _refundExcessAbove(ectx.cbbtc, bBefore, receiver);
    }

    function executeDepositUsdc(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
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

        // Compute optimal 1.0x-fee split between USDC->WETH and USDC->cbBTC matching activeCore's oracle-evaluated ratio
        (uint256 usdcForWeth, uint256 usdcForBtc) =
            _computeUsdcSplit(ectx, tctx.gaugeFactory, activeCore, usdcAmount, pEth, pBtc);

        if (usdcForWeth > 0) {
            _swapExactIn(ectx.bridgeWethUsdc, ectx.usdc, ectx.weth, usdcForWeth, MAX_SPOT_TWAP_TICKS);
        }
        if (usdcForBtc > 0) {
            _swapExactIn(ectx.bridgeUsdcCbBtc, ectx.usdc, ectx.cbbtc, usdcForBtc, MAX_SPOT_TWAP_TICKS);
        }

        // Deposit ONLY the newly acquired (WETH, cbBTC) above baseline (never touch pre-existing donated dust)
        _depositNewBalancesIntoCore(ectx, activeCore, wBefore, bBefore);

        deltaCore = IERC20(activeCore).balanceOf(address(this)) - cBefore;

        uint256 exUsdc = _excessAbove(ectx.usdc, uBefore);
        uint256 exWeth = _excessAbove(ectx.weth, wBefore);
        uint256 exBtc = _excessAbove(ectx.cbbtc, bBefore);

        uint256 inputUsdX18 = Math.mulDiv(usdcAmount, pUsdc, 1e6);
        depositedUsdX18 = MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, activeCore, deltaCore, pEth, pBtc, pUsdc);
        uint256 totalOutUsdX18 = depositedUsdX18 + Math.mulDiv(exUsdc, pUsdc, 1e6)
            + Math.mulDiv(exWeth, pEth, 1e18) + Math.mulDiv(exBtc, pBtc, 1e8);
        uint256 minOutUsdX18 = Math.mulDiv(inputUsdX18, 10_000 - MAX_USDC_DEPOSIT_LOSS_BPS, 10_000);
        if (totalOutUsdX18 < minOutUsdX18) {
            revert ExcessiveDepositSlippage(totalOutUsdX18, minOutUsdX18);
        }

        _refundExcessAbove(ectx.usdc, uBefore, receiver);
        _refundExcessAbove(ectx.weth, wBefore, receiver);
        _refundExcessAbove(ectx.cbbtc, bBefore, receiver);
    }

    /*//////////////////////////////////////////////////////////////
                    1-CLICK WETH & USDC WITHDRAWALS
    //////////////////////////////////////////////////////////////*/

    function executeWithdrawToWeth(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        address activeCore,
        address altPool,
        uint256 coreToBurn,
        uint256 aeroEligibleShares,
        uint256 actSupBefore
    ) public returns (uint256 wethOut) {
        uint256 wBefore = IERC20(ectx.weth).balanceOf(address(this));
        uint256 bBefore = IERC20(ectx.cbbtc).balanceOf(address(this));

        _withdrawAndSwapAeroToWeth(ectx, tctx, activeCore, coreToBurn, aeroEligibleShares, actSupBefore);

        // F-04 Fix: pick deepest exit pool using flash-loan-proof 1h harmonic TWAP liquidity from CLPoolTape
        // (never instantaneous spot ICLPool.liquidity(), which is cheaply spoofable with single-tick JIT liquidity!)
        uint256 btcToConvert = _excessAbove(ectx.cbbtc, bBefore);
        if (btcToConvert > 0) {
            address swapPool = ICoreVault(activeCore).POOL();
            uint128 bestLiq = _twapPoolLiquidity(tctx.clFactory, swapPool);
            if (altPool != address(0) && altPool != swapPool) {
                uint128 altLiq = _twapPoolLiquidity(tctx.clFactory, altPool);
                if (altLiq > bestLiq) {
                    swapPool = altPool;
                    bestLiq = altLiq;
                }
            }
            if (ectx.bridgeWethCbBtc != swapPool && _twapPoolLiquidity(tctx.clFactory, ectx.bridgeWethCbBtc) > bestLiq) {
                swapPool = ectx.bridgeWethCbBtc;
            }
            _swapExactIn(swapPool, ectx.cbbtc, ectx.weth, btcToConvert, MAX_WITHDRAW_TWAP_TICKS);
        }

        wethOut = _excessAbove(ectx.weth, wBefore);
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

        _withdrawAndSwapAeroToWeth(ectx, tctx, activeCore, coreToBurn, aeroEligibleShares, actSupBefore);

        // 1.0x-fee parallel exit: WETH -> USDC (CL50) + cbBTC -> USDC (CL50)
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

    function _withdrawAndSwapAeroToWeth(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
        address activeCore,
        uint256 coreToBurn,
        uint256 aeroEligibleShares,
        uint256 actSupBefore
    ) internal {
        // Finding 3 Fix: call claimRewards directly without bare try/catch so eth_estimateGas can never
        // converge on a gas limit that silently skips gauge AERO settlement (CoreVault.claimRewards never reverts inside lockup).
        if (actSupBefore > 0) {
            ICoreVault(activeCore).claimRewards(address(this));
        }

        ICoreVault(activeCore).withdraw(coreToBurn, 0, 0, address(this), false);

        if (actSupBefore > 0) {
            ICoreVault(activeCore).claimRewards(address(this));
        }

        uint256 aeroAvail = IERC20(ectx.aero).balanceOf(address(this));
        // F-05 & P5-L02 Fix: only shares NOT minted in the same block are eligible for uncompounded AERO payout
        uint256 userAeroShare = (aeroEligibleShares > 0 && actSupBefore > 0)
            ? Math.mulDiv(aeroAvail, aeroEligibleShares, actSupBefore, Math.Rounding.Floor)
            : 0;

        // F-01 & P5-L03 Defense-in-Depth: always verify Sequencer + activeCore.POOL() spot vs 5m TWAP on BOTH withdrawWeth & withdrawUsdc
        MetaVaultTelemetryLib.verifySequencerAndTwap(
            ectx.sequencerFeed, ICoreVault(activeCore).POOL(), MAX_WITHDRAW_TWAP_TICKS
        );

        if (userAeroShare >= MIN_WITHDRAW_SWAP_AERO) {
            (uint256 pEth,,,) = MetaVaultTelemetryLib.tryReadPrices(tctx);
            if (OracleGuardLib.tryReadAeroPriceWithFallback(tctx.feedAero, ectx.aero, ectx.aeroWethPool, pEth) > 0) {
                _swapExactIn(ectx.aeroWethPool, ectx.aero, ectx.weth, userAeroShare, 150);
            }
        }
    }

    /*//////////////////////////////////////////////////////////////
            ZERO-SWAP TWIN ROTATION & 1-HOP AERO AUTO-COMPOUND
    //////////////////////////////////////////////////////////////*/

    struct TwinRotState {
        uint256 pEth;
        uint256 pBtc;
        uint256 pUsdc;
        uint256 pAero;
        uint256 targetWethBps;
        uint256 mismatchBps;
        bool targetWasUnseeded;
    }

    function executeTwinRotation(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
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

        TwinRotState memory rs;
        (rs.pEth, rs.pBtc, rs.pUsdc) = MetaVaultTelemetryLib.readCorePrices(tctx);
        rs.pAero = OracleGuardLib.tryReadAeroPriceWithFallback(tctx.feedAero, ectx.aero, ectx.aeroWethPool, rs.pEth);

        try ICoreVault(oldCore).pokeFees() {} catch (bytes memory err) {
            _rethrowIfGasStarved(err);
        }
        // P8-M02 Fix: if MetaVault is sole LP with hadLockedDeposit armed, skip pre-withdraw claimRewards so
        // oldCore.withdraw(oldCoreBal) hits isFullExit == true, flushes mature gauge AERO cleanly into rotate(),
        // and locks it under MetaVault's own 6h UNLOCK_DURATION.
        (, bool oldHadLocked) = OracleGuardLib.readStreamCommitSnapshot(oldCore);
        if (!(oldCoreBal == ICoreVault(oldCore).activeSupply() && oldHadLocked)) {
            ICoreVault(oldCore).claimRewards(address(this));
        }

        rs.targetWasUnseeded = AeroAdapterLib.willReseedTarget(newCore, tctx.gaugeFactory);
        // P11-H01 & P22-A1 Fix: verify target spotTick is in-range and heal/reject excess idle cash on non-reseeding entry
        if (!rs.targetWasUnseeded) {
            if (!AeroAdapterLib.isTargetSpotInRange(newCore)) {
                revert RotationNotEligible("Target vault out of range");
            }
            MetaVaultTelemetryLib.ensureTargetCleanForEntry(newCore);
        }
        rs.targetWethBps =
            rs.targetWasUnseeded ? 5_000 : _vaultWethShareBps(ectx, tctx.gaugeFactory, newCore, rs.pEth, rs.pBtc);
        // P7-L01 Fix: always compute real range mismatch even when target is unseeded/re-seeding (OOR -> 50/50 swaps 50%)
        rs.mismatchBps =
            _computeRangeMismatchBps(ectx, tctx.gaugeFactory, oldCore, oldCoreBal, rs.targetWethBps, rs.pEth, rs.pBtc);

        oldPrincipalUsdX18 = MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, oldCore, oldCoreBal, rs.pEth, rs.pBtc, rs.pUsdc)
            + _computeHeldPairUsd(ectx, rs.pEth, rs.pBtc);

        MetaVaultTelemetryLib.checkUnstreamedAeroGuard(oldCore, oldCoreBal, oldPrincipalUsdX18, rs.pAero);

        ICoreVault(oldCore).withdraw(oldCoreBal, 0, 0, address(this), false);
        ICoreVault(oldCore).claimRewards(address(this));

        uint256 aeroBal = IERC20(ectx.aero).balanceOf(address(this));
        if (aeroBal >= MIN_COMPOUND_AERO && rs.pAero > 0) {
            aeroUsdX18 = Math.mulDiv(aeroBal, rs.pAero, 1e18);
            _swapExactIn(ectx.aeroWethPool, ectx.aero, ectx.weth, aeroBal, 150);
            aeroCompounded = aeroBal;
        }

        _prebalancePair(ectx, tctx.clFactory, newCore, altTargetPool, rs.targetWethBps, rs.pEth, rs.pBtc);

        uint256 cBefore = IERC20(newCore).balanceOf(address(this));
        _depositAllHeldIntoCore(ectx, newCore);
        newCoreShares = IERC20(newCore).balanceOf(address(this)) - cBefore;
        if (newCoreShares == 0) revert RotationNotEligible("Zero target shares");

        usdAfterX18 = MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, newCore, newCoreShares, rs.pEth, rs.pBtc, rs.pUsdc);
        uint256 heldAfterUsdX18 = _computeHeldPairUsd(ectx, rs.pEth, rs.pBtc);
        uint256 bpsCap = Math.mulDiv(usdAfterX18, 5, 10_000);
        uint256 maxHeldUsdX18 = bpsCap > 5e16 ? bpsCap : 5e16;
        if (heldAfterUsdX18 > maxHeldUsdX18) {
            revert OrphanedRotationAssets(heldAfterUsdX18, maxHeldUsdX18);
        }

        uint256 maxLossBps = TWIN_MAX_NAV_LOSS_BPS + Math.mulDiv(rs.mismatchBps, 100, 10_000, Math.Rounding.Ceil);
        if (maxLossBps > 115) maxLossBps = 115;
        if (rs.targetWasUnseeded) {
            maxLossBps += 25; // additive first-seed deadLiq allowance (40 bps at 0 mismatch, up to 140 bps on OOR)
            if (maxLossBps > 140) maxLossBps = 140;
        }

        uint256 minPrincipalOut = Math.mulDiv(oldPrincipalUsdX18, 10_000 - maxLossBps, 10_000);
        uint256 minAeroOut = aeroUsdX18 > 0 ? Math.mulDiv(aeroUsdX18, 9_750, 10_000) : 0;
        if (usdAfterX18 + heldAfterUsdX18 < minPrincipalOut + minAeroOut) {
            revert ExcessiveRotationSlippage(oldPrincipalUsdX18 + aeroUsdX18, usdAfterX18 + heldAfterUsdX18, maxLossBps);
        }
    }

    /// @notice 1-hop `$AERO -> WETH` (via AERO/WETH pool) -> direct `WETH` zap into active `ETH/BTC` CoreVault!
    function executeCompoundAero(
        ExecCtx memory ectx,
        MetaVaultTelemetryLib.TelemetryCtx memory tctx,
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
        // M-02 Vector B Fix: pre-deposit hook never attempts to zap sub-$2.00 wallet dust
        if (isPreDepositHook && aeroUsdX18 < PRE_DEPOSIT_COMPOUND_MIN_USD_X18) {
            return (0, 0);
        }

        uint256 heldBeforeUsdX18 = _computeHeldPairUsd(ectx, pEth, pBtc);

        // 1-hop AERO -> WETH directly (never touches USDC!)
        uint256 wethOut = _swapExactIn(ectx.aeroWethPool, ectx.aero, ectx.weth, aeroSpent, 150);

        uint256 cBefore = IERC20(activeCore).balanceOf(address(this));
        IERC20(ectx.weth).forceApprove(ectx.router, wethOut);
        IVaultRouterExec(ectx.router)
            .zapInSingleToken(activeCore, false, ectx.weth, wethOut, MAX_SPOT_TWAP_TICKS, 1, address(this));
        IERC20(ectx.weth).forceApprove(ectx.router, 0);
        // P11-M02 Post-zap fail-closed 5m TWAP check on activeCore.POOL()
        MetaVaultTelemetryLib.verifySequencerAndTwap(address(0), ICoreVault(activeCore).POOL(), MAX_SPOT_TWAP_TICKS);

        coreSharesAdded = IERC20(activeCore).balanceOf(address(this)) - cBefore;

        uint256 heldAfterUsdX18 = _computeHeldPairUsd(ectx, pEth, pBtc);
        uint256 exUsdX18 = heldAfterUsdX18 > heldBeforeUsdX18 ? heldAfterUsdX18 - heldBeforeUsdX18 : 0;
        uint256 maxExUsdX18 = Math.mulDiv(aeroUsdX18, 50, 10_000);
        if (maxExUsdX18 < 5e16) maxExUsdX18 = 5e16;
        uint256 addedUsdX18 = MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, activeCore, coreSharesAdded, pEth, pBtc, pUsdc)
            + (exUsdX18 > maxExUsdX18 ? maxExUsdX18 : exUsdX18);
        uint256 rawMin = Math.mulDiv(aeroUsdX18, 9_750, 10_000); // 2.5% clears CL200 dynamic fee + ETH/BTC fee + CL lag
        uint256 minAddedUsdX18 = rawMin > COMPOUND_DUST_BUFFER_USD_X18 ? rawMin - COMPOUND_DUST_BUFFER_USD_X18 : 0;
        if (addedUsdX18 < minAddedUsdX18) {
            revert ExcessiveCompoundSlippage(addedUsdX18, minAddedUsdX18);
        }
    }

    /*//////////////////////////////////////////////////////////////
                            INTERNAL HELPERS
    //////////////////////////////////////////////////////////////*/

    function _computeHeldPairUsd(ExecCtx memory ectx, uint256 pEth, uint256 pBtc) internal view returns (uint256) {
        uint256 w = IERC20(ectx.weth).balanceOf(address(this));
        uint256 b = IERC20(ectx.cbbtc).balanceOf(address(this));
        return Math.mulDiv(w, pEth, 1e18) + Math.mulDiv(b, pBtc, 1e8);
    }

    function _vaultPairAmountsAtOracle(ExecCtx memory ectx, address coreVault, uint256 pEth, uint256 pBtc)
        internal
        view
        returns (uint256 wAmt, uint256 bAmt)
    {
        bool wethIs0 = ICoreVault(coreVault).TOKEN0() == ectx.weth;
        uint160 sqrtOracle = wethIs0
            ? OracleGuardLib.computeNormalizedSqrtPriceX96(pEth * 1e8, pBtc * 1e18)
            : OracleGuardLib.computeNormalizedSqrtPriceX96(pBtc * 1e18, pEth * 1e8);
        (uint256 v0, uint256 v1) = OracleGuardLib.underlyingAtSqrtPrice(coreVault, sqrtOracle, false);
        return wethIs0 ? (v0, v1) : (v1, v0);
    }

    function _vaultWethShareBps(
        ExecCtx memory ectx,
        address gaugeFactory,
        address coreVault,
        uint256 pEth,
        uint256 pBtc
    ) internal view returns (uint256) {
        if (AeroAdapterLib.willReseedTarget(coreVault, gaugeFactory)) return 5_000;
        (uint256 wAmt, uint256 bAmt) = _vaultPairAmountsAtOracle(ectx, coreVault, pEth, pBtc);
        uint256 usdWeth = Math.mulDiv(wAmt, pEth, 1e18);
        uint256 usdBtc = Math.mulDiv(bAmt, pBtc, 1e8);
        uint256 tot = usdWeth + usdBtc;
        return tot > 0 ? Math.mulDiv(usdWeth, 10_000, tot) : 5_000;
    }

    function _computeRangeMismatchBps(
        ExecCtx memory ectx,
        address gaugeFactory,
        address oldCore,
        uint256 oldCoreBal,
        uint256 newW,
        uint256 pEth,
        uint256 pBtc
    ) internal view returns (uint256) {
        uint256 oldW;
        uint256 sup = ICoreVault(oldCore).totalSupply();
        if (sup > 0 && oldCoreBal > 0) {
            (uint256 vW, uint256 vB) = _vaultPairAmountsAtOracle(ectx, oldCore, pEth, pBtc);
            uint256 wUsd =
                Math.mulDiv(Math.mulDiv(vW, oldCoreBal, sup) + IERC20(ectx.weth).balanceOf(address(this)), pEth, 1e18);
            uint256 bUsd =
                Math.mulDiv(Math.mulDiv(vB, oldCoreBal, sup) + IERC20(ectx.cbbtc).balanceOf(address(this)), pBtc, 1e8);
            oldW = (wUsd + bUsd) > 0 ? Math.mulDiv(wUsd, 10_000, wUsd + bUsd) : 5_000;
        } else {
            oldW = _vaultWethShareBps(ectx, gaugeFactory, oldCore, pEth, pBtc);
        }
        return oldW > newW ? oldW - newW : newW - oldW;
    }

    function _prebalancePair(
        ExecCtx memory ectx,
        address clFactory,
        address newCore,
        address altTargetPool,
        uint256 targetWethBps,
        uint256 pEth,
        uint256 pBtc
    ) internal {
        uint256 wBal = IERC20(ectx.weth).balanceOf(address(this));
        uint256 bBal = IERC20(ectx.cbbtc).balanceOf(address(this));
        uint256 wUsd = Math.mulDiv(wBal, pEth, 1e18);
        uint256 bUsd = Math.mulDiv(bBal, pBtc, 1e8);
        uint256 totUsd = wUsd + bUsd;
        if (totUsd == 0) return;

        uint256 targetWUsd = Math.mulDiv(totUsd, targetWethBps, 10_000);
        uint256 diffUsd = wUsd > targetWUsd ? wUsd - targetWUsd : targetWUsd - wUsd;
        if (Math.mulDiv(diffUsd, 10_000, totUsd) <= PREBALANCE_MIN_IMBALANCE_BPS) return;

        address swapPool = ICoreVault(newCore).POOL();
        uint128 bestLiq = _twapPoolLiquidity(clFactory, swapPool);
        if (altTargetPool != address(0) && altTargetPool != swapPool) {
            uint128 altLiq = _twapPoolLiquidity(clFactory, altTargetPool);
            if (altLiq > bestLiq) {
                swapPool = altTargetPool;
                bestLiq = altLiq;
            }
        }
        if (ectx.bridgeWethCbBtc != swapPool && _twapPoolLiquidity(clFactory, ectx.bridgeWethCbBtc) > bestLiq) {
            swapPool = ectx.bridgeWethCbBtc;
        }

        if (wUsd > targetWUsd) {
            uint256 swapW = Math.mulDiv(diffUsd, 1e18, pEth);
            if (swapW > wBal) swapW = wBal;
            if (_exceedsZapDust(ectx, ectx.weth, swapW)) {
                _swapExactIn(swapPool, ectx.weth, ectx.cbbtc, swapW, MAX_SPOT_TWAP_TICKS);
            }
        } else {
            uint256 swapB = Math.mulDiv(diffUsd, 1e8, pBtc);
            if (swapB > bBal) swapB = bBal;
            if (_exceedsZapDust(ectx, ectx.cbbtc, swapB)) {
                _swapExactIn(swapPool, ectx.cbbtc, ectx.weth, swapB, MAX_SPOT_TWAP_TICKS);
            }
        }
    }

    function _computeUsdcSplit(
        ExecCtx memory ectx,
        address gaugeFactory,
        address activeCore,
        uint256 usdcAmount,
        uint256 pEth,
        uint256 pBtc
    ) internal view returns (uint256 usdcForWeth, uint256 usdcForBtc) {
        uint256 wethShareBps = _vaultWethShareBps(ectx, gaugeFactory, activeCore, pEth, pBtc);
        usdcForWeth = Math.mulDiv(usdcAmount, wethShareBps, 10_000);
        usdcForBtc = usdcAmount - usdcForWeth;
    }

    function _depositNewBalancesIntoCore(
        ExecCtx memory ectx,
        address targetCore,
        uint256 wBaseline,
        uint256 bBaseline
    ) internal {
        bool wethIs0 = ICoreVault(targetCore).TOKEN0() == ectx.weth;
        uint256 initW = _excessAbove(ectx.weth, wBaseline);
        uint256 initB = _excessAbove(ectx.cbbtc, bBaseline);

        // Pass-6 Finding 1 Fix: bounded 2-pass sweep shrinks VaultRouter 30bps simFee mismatch residual to < 0.07 bps
        // while skipping Pass 2 whenever Pass 1 already placed >= 99.98% (<= 2 bps residual, saving ~1.5M gas).
        for (uint8 pass = 0; pass < 2; ++pass) {
            uint256 newW = _excessAbove(ectx.weth, wBaseline);
            uint256 newB = _excessAbove(ectx.cbbtc, bBaseline);

            if (newW > 0 && newB > 0) {
                (uint256 d0, uint256 d1) = wethIs0 ? (newW, newB) : (newB, newW);
                IERC20(ectx.weth).forceApprove(ectx.router, newW);
                IERC20(ectx.cbbtc).forceApprove(ectx.router, newB);
                try IVaultRouterExec(ectx.router).depositDual(targetCore, false, d0, d1, 0, address(this)) {}
                catch (bytes memory err) {
                    _rethrowIfGasStarved(err);
                }
                IERC20(ectx.weth).forceApprove(ectx.router, 0);
                IERC20(ectx.cbbtc).forceApprove(ectx.router, 0);
            }

            uint256 remW = _excessAbove(ectx.weth, wBaseline);
            if (_exceedsZapDust(ectx, ectx.weth, remW)) {
                IERC20(ectx.weth).forceApprove(ectx.router, remW);
                try IVaultRouterExec(ectx.router)
                    .zapInSingleToken(targetCore, false, ectx.weth, remW, MAX_SPOT_TWAP_TICKS, 0, address(this)) {}
                catch (bytes memory err) {
                    _rethrowIfGasStarved(err);
                }
                IERC20(ectx.weth).forceApprove(ectx.router, 0);
            }

            uint256 remB = _excessAbove(ectx.cbbtc, bBaseline);
            if (_exceedsZapDust(ectx, ectx.cbbtc, remB)) {
                IERC20(ectx.cbbtc).forceApprove(ectx.router, remB);
                try IVaultRouterExec(ectx.router)
                    .zapInSingleToken(targetCore, false, ectx.cbbtc, remB, MAX_SPOT_TWAP_TICKS, 0, address(this)) {}
                catch (bytes memory err) {
                    _rethrowIfGasStarved(err);
                }
                IERC20(ectx.cbbtc).forceApprove(ectx.router, 0);
            }

            uint256 leftW = _excessAbove(ectx.weth, wBaseline);
            uint256 leftB = _excessAbove(ectx.cbbtc, bBaseline);
            bool needPass2 = (_exceedsZapDust(ectx, ectx.weth, leftW) && leftW > initW / 5_000)
                || (_exceedsZapDust(ectx, ectx.cbbtc, leftB) && leftB > initB / 5_000);
            if (!needPass2) {
                break;
            }
        }
    }

    function _depositAllHeldIntoCore(ExecCtx memory ectx, address targetCore) internal {
        MetaVaultTelemetryLib.verifySequencerAndTwap(address(0), ICoreVault(targetCore).POOL(), MAX_SPOT_TWAP_TICKS);
        _depositNewBalancesIntoCore(ectx, targetCore, 0, 0);

        // L-01 Fix: ONLY ignore ConsolidateNotEligible; re-throw InsufficientGasForGaugeTape & any unexpected error!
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

    function _twapPoolLiquidity(address clFactory, address pool) internal view returns (uint128) {
        (bool ok,,,, uint128 pLiq1h,) = TapeAnalyticsLib.observeNetPoolFeesAndLiq(clFactory, pool, 3_600);
        if (!ok || pLiq1h == 0) return 0;
        // P20-A3 Fix: cap live spot liquidity by 1h TWAP (blocks JIT flash inflation AND detects post-withdraw pool depletion!)
        uint128 spotLiq = ICLPool(pool).liquidity();
        return spotLiq < pLiq1h ? spotLiq : pLiq1h;
    }

    function _exceedsZapDust(ExecCtx memory ectx, address token, uint256 amount) internal pure returns (bool) {
        if (token == ectx.weth) return amount >= 5e11; // L-01 Fix: < $0.025 up to ETH=$50k (< $0.05 to $100k)
        if (token == ectx.cbbtc) return amount >= 5; // L-01 Fix: 4 sats < $0.020 up to BTC=$500k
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
