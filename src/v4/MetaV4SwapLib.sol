// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICLPool} from "../interfaces/IAeroCL.sol";
import {ICoreVault} from "../interfaces/IAeroALM.sol";
import {StrategyMathLib} from "../libraries/StrategyMathLib.sol";
import {AeroAdapterLib} from "../libraries/AeroAdapterLib.sol";
import {MetaVaultTelemetryLib} from "../libraries/MetaVaultTelemetryLib.sol";
import {MetaVaultV4TelemetryLib} from "./MetaVaultV4TelemetryLib.sol";

/// @title MetaV4SwapLib
/// @notice Stateless shared DELEGATECALL swap, scarce-leg prebalance, and bounded 2-pass CoreVault deposit library
///         used by BOTH `EthBtcMetaV4ExecLib` and `UsdcMetaV4ExecLib` (zero duplication, huge EIP-170 margin).
library MetaV4SwapLib {
    using SafeERC20 for IERC20;

    struct TwoTokenParams {
        bytes32 swapSlot;
        address swapPool;
        address tokA;
        uint256 decA;
        uint256 pA;
        uint256 dustA;
        uint256 minA;
        address tokB;
        uint256 decB;
        uint256 pB;
        uint256 dustB;
        uint256 minB;
        uint256 baseA;
        uint256 baseB;
        uint16 maxTwapDiff;
    }

    error UnauthorizedSwapCallback(address caller);
    error InsufficientGasForRotation();

    function swapExactIn(
        bytes32 expectedSlot,
        address pool,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint16 maxTwapDiff
    ) public returns (uint256 amountOut) {
        if (amountIn == 0) return 0;
        MetaVaultTelemetryLib.verifySequencerAndTwap(address(0), pool, maxTwapDiff);
        bool zeroForOne = ICLPool(pool).token0() == tokenIn;
        uint256 outBefore = IERC20(tokenOut).balanceOf(address(this));

        assembly ("memory-safe") {
            tstore(expectedSlot, pool)
        }
        uint160 priceLimit = zeroForOne ? StrategyMathLib.MIN_SQRT_RATIO + 1 : StrategyMathLib.MAX_SQRT_RATIO - 1;
        ICLPool(pool).swap(address(this), zeroForOne, int256(amountIn), priceLimit, "");

        address leftover;
        assembly ("memory-safe") {
            leftover := tload(expectedSlot)
        }
        if (leftover != address(0)) revert UnauthorizedSwapCallback(pool);

        MetaVaultTelemetryLib.verifySequencerAndTwap(address(0), pool, maxTwapDiff);
        amountOut = IERC20(tokenOut).balanceOf(address(this)) - outBefore;
    }

    /// @notice P2-6 Fix: scarce-leg fractional deficit prebalancer (`diff / scarceTgt <= maxDeficitBps`) with
    ///         +300 bps fee/drift padding when scarce leg <= 2.5% of total, preventing edge-ratio `OrphanedRotationAssets`.
    function prebalance2Token(TwoTokenParams memory p, uint256 targetABps, bool isResidualPass) public {
        uint256 aBal = _excessAbove(p.tokA, p.baseA);
        uint256 bBal = _excessAbove(p.tokB, p.baseB);
        uint256 aUsd = Math.mulDiv(aBal, p.pA, p.decA);
        uint256 bUsd = Math.mulDiv(bBal, p.pB, p.decB);
        uint256 tot = aUsd + bUsd;
        if (tot == 0) return;

        // P4-1 Fix: bump +1 bps strictly when tokA is the scarce half (targetABps <= 5_000) so scarce tokA is never
        // starved by Floor quantization, while targetABps > 5_000 keeps Floor so scarce tokB is never zeroed at 9_999!
        uint256 effABps = (targetABps > 0 && targetABps <= 5_000) ? targetABps + 1 : targetABps;
        uint256 tgtA = Math.mulDiv(tot, effABps, 10_000);
        uint256 diff = aUsd > tgtA ? aUsd - tgtA : tgtA - aUsd;
        if (diff == 0) return;

        bool missingLeg = (aBal == 0 && targetABps > 0) || (bBal == 0 && targetABps < 10_000);
        uint256 scarceTgt = aUsd > tgtA ? (tot - tgtA) : tgtA;
        uint256 maxDeficitBps = isResidualPass ? 5 : 150;
        if (!missingLeg && (scarceTgt == 0 || Math.mulDiv(diff, 10_000, scarceTgt) <= maxDeficitBps)) return;

        bool tinyScarce = scarceTgt > 0 && Math.mulDiv(scarceTgt, 10_000, tot) <= 250;
        if (tinyScarce) {
            diff = Math.mulDiv(diff, 10_300, 10_000);
            if (tot >= 1e18 && diff < 2e16) diff = 2e16;
        }

        if (aUsd > tgtA) {
            uint256 swapA = Math.mulDiv(diff, p.decA, p.pA);
            if (swapA > aBal) swapA = aBal;
            if ((missingLeg || tinyScarce) && swapA < p.minA && aBal >= p.minA) swapA = p.minA;
            if (swapA >= p.dustA) {
                swapExactIn(p.swapSlot, p.swapPool, p.tokA, p.tokB, swapA, p.maxTwapDiff);
            }
        } else {
            uint256 swapB = Math.mulDiv(diff, p.decB, p.pB);
            if (swapB > bBal) swapB = bBal;
            if ((missingLeg || tinyScarce) && swapB < p.minB && bBal >= p.minB) swapB = p.minB;
            if (swapB >= p.dustB) {
                swapExactIn(p.swapSlot, p.swapPool, p.tokB, p.tokA, swapB, p.maxTwapDiff);
            }
        }
    }

    /// @notice Bounded 3-pass direct `CoreVaultV4.deposit()` with scarce-leg residual trims (P8-2: handles OOR rival
    ///         entry where initial prebalance nudges spot in-range causing Pass 0 `sHat == 0`, with 0 extra gas on 1-2 pass fills).
    function depositDelta2Pass(TwoTokenParams memory p, address targetCore) public {
        bool aIs0 = ICoreVault(targetCore).TOKEN0() == p.tokA;
        for (uint8 pass = 0; pass < 3; ++pass) {
            uint256 aAmt = _excessAbove(p.tokA, p.baseA);
            uint256 bAmt = _excessAbove(p.tokB, p.baseB);
            if (aAmt == 0 && bAmt == 0) break;

            (uint256 d0, uint256 d1) = aIs0 ? (aAmt, bAmt) : (bAmt, aAmt);
            if (aAmt > 0) IERC20(p.tokA).forceApprove(targetCore, aAmt);
            if (bAmt > 0) IERC20(p.tokB).forceApprove(targetCore, bAmt);
            try ICoreVault(targetCore).deposit(d0, d1, 0, address(this)) {} catch (bytes memory err) {
                _rethrowIfGasStarved(err);
            }
            if (aAmt > 0) IERC20(p.tokA).forceApprove(targetCore, 0);
            if (bAmt > 0) IERC20(p.tokB).forceApprove(targetCore, 0);

            if (pass < 2) {
                uint256 remA = _excessAbove(p.tokA, p.baseA);
                uint256 remB = _excessAbove(p.tokB, p.baseB);
                uint256 remUsd = Math.mulDiv(remA, p.pA, p.decA) + Math.mulDiv(remB, p.pB, p.decB);
                if (remUsd < 2e16) break;
                uint256 targetABps = MetaVaultV4TelemetryLib.prepareTargetTokenShareBps(
                    targetCore, ICoreVault(targetCore).GAUGE_FACTORY(), p.tokA, p.pA, p.decA, p.pB, p.decB
                );
                prebalance2Token(p, targetABps, true);
            }
        }
    }

    function _excessAbove(address token, uint256 baseline) internal view returns (uint256) {
        uint256 cur = IERC20(token).balanceOf(address(this));
        return cur > baseline ? cur - baseline : 0;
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
}
