// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICLPool, ICLSwapCallback} from "./interfaces/IAeroCL.sol";
import {IPermit2, IWETH9} from "./interfaces/IExternalInfra.sol";
import {
    ActiveYieldState,
    FeedConfig,
    IAutoCompoundVault,
    ICoreVault,
    IVaultFactory,
    OracleTier,
    PositionState,
    StrategyParams
} from "./interfaces/IAeroALM.sol";

import {StrategyMathLib} from "./libraries/StrategyMathLib.sol";
import {OracleGuardLib} from "./libraries/OracleGuardLib.sol";
import {AeroAdapterLib} from "./libraries/AeroAdapterLib.sol";

/// @title VaultRouter
/// @notice Zero-custody stateless periphery for single-token Zaps, native ETH, Permit2, and 1-click Auto-Compound toggling.
/// @dev Enforces 0 residual ERC-20 and 0 residual ETH custody at the end of every call (INV-09).
contract VaultRouter is ICLSwapCallback {
    using SafeERC20 for IERC20;

    bytes32 private constant EXPECTED_SWAP_POOL_SLOT =
        0xb3c8e1961fb157be90fb2df5b40812d9b7e2063db37a57f2d61f849d4b7d9501;

    IVaultFactory public immutable FACTORY;
    address public immutable WETH;
    IPermit2 public immutable PERMIT2;

    error UnauthorizedETH(address sender);
    error UnauthorizedSwapCallback(address caller);
    error UnknownVault(address vault);
    error InvalidReceiver();
    error InvalidZapToken(address token);
    error SpotManipulationDetected(int24 spotTick, int24 twap5mTick);
    error InsufficientSharesOut(uint256 actual, uint256 minRequired);
    error ETHTransferFailed();

    constructor(address factory, address weth, address permit2) {
        FACTORY = IVaultFactory(factory);
        WETH = weth;
        PERMIT2 = IPermit2(permit2);
    }

    receive() external payable {
        if (msg.sender != WETH) revert UnauthorizedETH(msg.sender);
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external override {
        address expectedPool;
        assembly {
            expectedPool := tload(EXPECTED_SWAP_POOL_SLOT)
        }
        if (msg.sender != expectedPool || expectedPool == address(0)) {
            revert UnauthorizedSwapCallback(msg.sender);
        }
        assembly {
            tstore(EXPECTED_SWAP_POOL_SLOT, 0)
        }
        address t0 = ICLPool(msg.sender).token0();
        address t1 = ICLPool(msg.sender).token1();
        if (amount0Delta > 0) IERC20(t0).safeTransfer(msg.sender, uint256(amount0Delta));
        if (amount1Delta > 0) IERC20(t1).safeTransfer(msg.sender, uint256(amount1Delta));
    }

    /*//////////////////////////////////////////////////////////////
                    DUAL DEPOSIT (ERC-20 + NATIVE ETH)
    //////////////////////////////////////////////////////////////*/

    function depositDual(
        address coreVault,
        bool autoCompound,
        uint256 amount0Desired,
        uint256 amount1Desired,
        uint256 minSharesOut,
        address receiver
    ) external payable returns (uint256 sharesOut, uint256 used0, uint256 used1) {
        address autoVault = FACTORY.autoVaultForCore(coreVault);
        if (autoVault == address(0)) revert UnknownVault(coreVault);

        address t0 = ICoreVault(coreVault).TOKEN0();
        address t1 = ICoreVault(coreVault).TOKEN1();

        if (msg.value > 0) {
            if (t0 != WETH && t1 != WETH) revert InvalidZapToken(WETH);
            IWETH9(WETH).deposit{value: msg.value}();
            if (t0 == WETH) {
                if (amount0Desired > msg.value) {
                    IERC20(t0).safeTransferFrom(msg.sender, address(this), amount0Desired - msg.value);
                } else {
                    amount0Desired = msg.value;
                }
            } else {
                if (amount1Desired > msg.value) {
                    IERC20(t1).safeTransferFrom(msg.sender, address(this), amount1Desired - msg.value);
                } else {
                    amount1Desired = msg.value;
                }
            }
        } else {
            if (amount0Desired > 0) IERC20(t0).safeTransferFrom(msg.sender, address(this), amount0Desired);
        }

        if (msg.value == 0 || t0 == WETH) {
            if (msg.value > 0 && t1 == WETH) {
                // already handled above
            } else if (t1 != WETH || msg.value == 0) {
                if (amount1Desired > 0) IERC20(t1).safeTransferFrom(msg.sender, address(this), amount1Desired);
            }
        } else if (t1 == WETH && amount0Desired > 0) {
            IERC20(t0).safeTransferFrom(msg.sender, address(this), amount0Desired);
        }

        (sharesOut, used0, used1) =
            _depositAndSweep(ICoreVault(coreVault), autoCompound ? autoVault : address(0), t0, t1, minSharesOut, receiver);
    }

    /*//////////////////////////////////////////////////////////////
            COUPLED 4-BUCKET POST-IMPACT SINGLE-TOKEN & ETH ZAPS
    //////////////////////////////////////////////////////////////*/

    function zapInETH(address coreVault, bool autoCompound, uint16 maxSpotSlippageBps, uint256 minSharesOut, address receiver)
        external
        payable
        returns (uint256 sharesOut)
    {
        address autoVault = FACTORY.autoVaultForCore(coreVault);
        if (autoVault == address(0)) revert UnknownVault(coreVault);
        address t0 = ICoreVault(coreVault).TOKEN0();
        address t1 = ICoreVault(coreVault).TOKEN1();
        if (t0 != WETH && t1 != WETH) revert InvalidZapToken(WETH);

        IWETH9(WETH).deposit{value: msg.value}();
        (sharesOut,,) = _executeZapFromHeldBalances(
            ICoreVault(coreVault),
            autoCompound ? autoVault : address(0),
            t0,
            t1,
            maxSpotSlippageBps,
            minSharesOut,
            receiver
        );
    }

    function zapInSingleToken(
        address coreVault,
        bool autoCompound,
        address tokenIn,
        uint256 amountIn,
        uint16 maxSpotSlippageBps,
        uint256 minSharesOut,
        address receiver
    ) external returns (uint256 sharesOut) {
        address autoVault = FACTORY.autoVaultForCore(coreVault);
        if (autoVault == address(0)) revert UnknownVault(coreVault);
        address t0 = ICoreVault(coreVault).TOKEN0();
        address t1 = ICoreVault(coreVault).TOKEN1();
        if (tokenIn != t0 && tokenIn != t1) revert InvalidZapToken(tokenIn);

        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        (sharesOut,,) = _executeZapFromHeldBalances(
            ICoreVault(coreVault),
            autoCompound ? autoVault : address(0),
            t0,
            t1,
            maxSpotSlippageBps,
            minSharesOut,
            receiver
        );
    }

    function zapInWithPermit2(
        address coreVault,
        bool autoCompound,
        IPermit2.PermitTransferFrom calldata permit,
        uint256 amountIn,
        bytes calldata signature,
        uint16 maxSpotSlippageBps,
        uint256 minSharesOut,
        address receiver
    ) external returns (uint256 sharesOut) {
        address autoVault = FACTORY.autoVaultForCore(coreVault);
        if (autoVault == address(0)) revert UnknownVault(coreVault);
        address t0 = ICoreVault(coreVault).TOKEN0();
        address t1 = ICoreVault(coreVault).TOKEN1();
        address tokenIn = permit.permitted.token;
        if (tokenIn != t0 && tokenIn != t1) revert InvalidZapToken(tokenIn);

        PERMIT2.permitTransferFrom(
            permit,
            IPermit2.SignatureTransferDetails({to: address(this), requestedAmount: amountIn}),
            msg.sender,
            signature
        );
        (sharesOut,,) = _executeZapFromHeldBalances(
            ICoreVault(coreVault),
            autoCompound ? autoVault : address(0),
            t0,
            t1,
            maxSpotSlippageBps,
            minSharesOut,
            receiver
        );
    }

    /*//////////////////////////////////////////////////////////////
                1-CLICK AUTO-COMPOUND ON <-> OFF TOGGLE
    //////////////////////////////////////////////////////////////*/

    /// @notice Toggles between `CoreVault` (`Auto-Compound: OFF`, raw AERO) and `AutoCompoundVault` (`ON`) with 0% swap slippage.
    function toggleAutoCompound(
        address coreVault,
        bool enableAutoCompound,
        uint256 sharesAmount,
        address receiver
    ) external returns (uint256 resultingShares) {
        if (receiver == address(0)) revert InvalidReceiver();
        address autoVault = FACTORY.autoVaultForCore(coreVault);
        if (autoVault == address(0)) revert UnknownVault(coreVault);

        if (enableAutoCompound) {
            // H-01(R2) + Regression #2 Fix: direct call (never silently skipped under eth_estimateGas gas starvation!)
            ICoreVault(coreVault).claimRewards(msg.sender);
            IERC20(coreVault).safeTransferFrom(msg.sender, address(this), sharesAmount);
            IERC20(coreVault).forceApprove(autoVault, sharesAmount);
            resultingShares = IAutoCompoundVault(autoVault).deposit(sharesAmount, receiver);
        } else {
            // Unwrap AutoCompoundVault shares directly into CoreVault shares
            IERC20(autoVault).safeTransferFrom(msg.sender, address(this), sharesAmount);
            resultingShares = IAutoCompoundVault(autoVault).redeem(sharesAmount, receiver, address(this));
        }
    }

    /*//////////////////////////////////////////////////////////////
                WITHDRAWAL HELPER (WITH OPTIONAL ETH UNWRAP)
    //////////////////////////////////////////////////////////////*/

    function withdrawToTokens(
        address coreVault,
        bool fromAutoVault,
        uint256 shares,
        uint256 amount0Min,
        uint256 amount1Min,
        bool unwrapETH,
        bool reimburseInAero,
        address receiver
    ) external returns (uint256 amount0Out, uint256 amount1Out) {
        if (receiver == address(0)) revert InvalidReceiver();
        address autoVault = FACTORY.autoVaultForCore(coreVault);
        if (autoVault == address(0)) revert UnknownVault(coreVault);

        uint256 coreSharesToBurn = shares;
        if (fromAutoVault) {
            IERC20(autoVault).safeTransferFrom(msg.sender, address(this), shares);
            coreSharesToBurn = IAutoCompoundVault(autoVault).redeem(shares, address(this), address(this));
        } else {
            // P8-M01 Fix: pull shares BEFORE CoreVault.withdraw (which harvests mature gauge AERO cleanly with
            // isFullExit sole-LP hadLockedDeposit clearing, then line 303 sweeps freshly harvested AERO to receiver)
            IERC20(coreVault).safeTransferFrom(msg.sender, address(this), shares);
        }

        uint256 aeroBufBefore = 0;
        address aeroTok = ICoreVault(coreVault).AERO();
        if (reimburseInAero) {
            // Pull small AERO buffer if user opted into raw AERO reimbursement inside minStakeBlocks, refunding unused
            aeroBufBefore = IERC20(aeroTok).balanceOf(address(this));
            uint256 allow = IERC20(aeroTok).allowance(msg.sender, address(this));
            uint256 uBal = IERC20(aeroTok).balanceOf(msg.sender);
            uint256 pullAero = allow < uBal ? allow : uBal;
            if (pullAero > 0) {
                IERC20(aeroTok).safeTransferFrom(msg.sender, address(this), pullAero);
                IERC20(aeroTok).forceApprove(coreVault, pullAero);
            }
        }

        address withdrawRecipient = unwrapETH ? address(this) : receiver;
        (amount0Out, amount1Out) = ICoreVault(coreVault).withdraw(
            coreSharesToBurn, amount0Min, amount1Min, withdrawRecipient, reimburseInAero
        );

        // Refund only unused AERO reimbursement buffer (closes L-2 on AERO pair pools)
        if (reimburseInAero) {
            IERC20(aeroTok).forceApprove(coreVault, 0);
            uint256 expectedAEROFromWithdraw = 0;
            if (unwrapETH) {
                if (ICoreVault(coreVault).TOKEN0() == aeroTok) expectedAEROFromWithdraw += amount0Out;
                if (ICoreVault(coreVault).TOKEN1() == aeroTok) expectedAEROFromWithdraw += amount1Out;
            }
            uint256 aeroNow = IERC20(aeroTok).balanceOf(address(this));
            uint256 floorBal = aeroBufBefore + expectedAEROFromWithdraw;
            if (aeroNow > floorBal) {
                IERC20(aeroTok).safeTransfer(msg.sender, aeroNow - floorBal);
            }
        }

        // Sweep any newly settled gauge AERO from burning router-held shares directly to receiver (direct call prevents gas-starve trap)
        ICoreVault(coreVault).claimRewards(receiver);

        if (unwrapETH) {
            address t0 = ICoreVault(coreVault).TOKEN0();
            address t1 = ICoreVault(coreVault).TOKEN1();
            if (t0 == WETH && amount0Out > 0) {
                IWETH9(WETH).withdraw(amount0Out);
                _safeSendETH(receiver, amount0Out);
            } else if (amount0Out > 0) {
                IERC20(t0).safeTransfer(receiver, amount0Out);
            }

            if (t1 == WETH && amount1Out > 0) {
                IWETH9(WETH).withdraw(amount1Out);
                _safeSendETH(receiver, amount1Out);
            } else if (amount1Out > 0) {
                IERC20(t1).safeTransfer(receiver, amount1Out);
            }
        }
    }

    /*//////////////////////////////////////////////////////////////
            INTERNAL 18-STEP BISECTION 4-BUCKET ZAP ENGINE
    //////////////////////////////////////////////////////////////*/

    function _executeZapFromHeldBalances(
        ICoreVault vault,
        address autoVault,
        address t0,
        address t1,
        uint16 maxSpotSlippageBps,
        uint256 minSharesOut,
        address receiver
    ) internal returns (uint256 sharesOut, uint256 used0, uint256 used1) {
        address pool = vault.POOL();

        // Trend-safe spot check against 5m TWAP + Sequencer uptime on Tier 1
        if (vault.ORACLE_TIER() == OracleTier.TIER_1_DUAL_ORACLE) {
            (,,, address seqFeed) = vault.getFeeds();
            OracleGuardLib.verifySequencerUp(seqFeed);
        }
        (uint160 sqrtPriceX96, int24 spotTick,,,,) = ICLPool(pool).slot0();
        // P11-M02 Fix: fail CLOSED if 5m TWAP cannot be observed (blocks low-cardinality ring-buffer wraparound sandwich!)
        int24 twap5m = OracleGuardLib.consultTwapTick(pool, 300);
        int24 maxTicks = int24(
            uint24(
                maxSpotSlippageBps == 0
                    ? 50
                    : (maxSpotSlippageBps < 10 ? 10 : (maxSpotSlippageBps > 300 ? 300 : maxSpotSlippageBps))
            )
        );
        if (OracleGuardLib.absTickDiff(spotTick, twap5m) > maxTicks) {
            revert SpotManipulationDetected(spotTick, twap5m);
        }

        uint256 bal0 = IERC20(t0).balanceOf(address(this));
        uint256 bal1 = IERC20(t1).balanceOf(address(this));

        (bool needSwap, bool zeroForOne, uint256 swapIn) =
            _solveCoupledZapSwap(vault, pool, sqrtPriceX96, spotTick, bal0, bal1);

        if (needSwap && swapIn > 0) {
            assembly {
                tstore(EXPECTED_SWAP_POOL_SLOT, pool)
            }
            int24 boundTick = zeroForOne ? (twap5m - maxTicks - 1) : (twap5m + maxTicks + 1);
            if (boundTick <= StrategyMathLib.MIN_TICK) boundTick = StrategyMathLib.MIN_TICK + 1;
            if (boundTick >= StrategyMathLib.MAX_TICK) boundTick = StrategyMathLib.MAX_TICK - 1;
            uint160 priceLimit = StrategyMathLib.getSqrtRatioAtTick(boundTick);
            // Ensure priceLimit sits strictly on the valid side of current sqrtPriceX96
            if (zeroForOne && priceLimit >= sqrtPriceX96) {
                priceLimit = StrategyMathLib.MIN_SQRT_RATIO + 1;
            } else if (!zeroForOne && priceLimit <= sqrtPriceX96) {
                priceLimit = StrategyMathLib.MAX_SQRT_RATIO - 1;
            }
            ICLPool(pool).swap(address(this), zeroForOne, int256(swapIn), priceLimit, "");
            address leftover;
            assembly {
                leftover := tload(EXPECTED_SWAP_POOL_SLOT)
            }
            if (leftover != address(0)) revert UnauthorizedSwapCallback(pool);

            (, int24 postSwapTick,,,,) = ICLPool(pool).slot0();
            if (OracleGuardLib.absTickDiff(postSwapTick, twap5m) > maxTicks) {
                revert SpotManipulationDetected(postSwapTick, twap5m);
            }
        }

        return _depositAndSweep(vault, autoVault, t0, t1, minSharesOut, receiver);
    }

    struct CachedBuckets {
        int24 baseLower;
        int24 baseUpper;
        int24 limitLower;
        int24 limitUpper;
        uint128 liqBase;
        uint128 liqLimit;
        uint128 idle0;
        uint128 idle1;
    }

    function _loadCachedBuckets(ICoreVault vault, address pool, int24 fallbackTick)
        internal
        view
        returns (CachedBuckets memory b)
    {
        if (AeroAdapterLib.willReseedTarget(address(vault), FACTORY.GAUGE_FACTORY())) {
            StrategyParams memory p = vault.strategyParams();
            (bool ok, int24 twap) = OracleGuardLib.tryConsultTwapTick(pool, p.twapWindow);
            int24 refTick = ok ? twap : fallbackTick;
            (b.baseLower, b.baseUpper) = StrategyMathLib.computeTargetRange(
                refTick, fallbackTick, vault.TICK_SPACING(), p.halfWidthTicks, p.skewK
            );
            b.liqBase = 1e15;
            return b;
        }
        PositionState memory pos = vault.getPositionState();
        (uint128 liqBase, uint128 liqLimit,,, uint128 idle0, uint128 idle1) = vault.totalBuckets();
        b.baseLower = pos.baseLower;
        b.baseUpper = pos.baseUpper;
        b.limitLower = pos.limitLower;
        b.limitUpper = pos.limitUpper;
        b.liqBase = liqBase;
        b.liqLimit = liqLimit;
        b.idle0 = idle0;
        b.idle1 = idle1;
    }

    function _minSingleUnitReserve(CachedBuckets memory b, uint160 sqrtP)
        internal
        pure
        returns (uint256 min0, uint256 min1)
    {
        if (b.liqBase > 0) {
            (uint256 u0, uint256 u1) = StrategyMathLib.getAmountsForLiquidity(sqrtP, b.baseLower, b.baseUpper, 1, true);
            min0 += u0;
            min1 += u1;
        }
        if (b.liqLimit > 0) {
            (uint256 u0, uint256 u1) =
                StrategyMathLib.getAmountsForLiquidity(sqrtP, b.limitLower, b.limitUpper, 1, true);
            min0 += u0;
            min1 += u1;
        }
        if (b.idle0 > 0) min0 += 1;
        if (b.idle1 > 0) min1 += 1;
    }

    function _targetAmountsFromBuckets(CachedBuckets memory b, uint160 sqrtP)
        internal
        pure
        returns (uint256 req0, uint256 req1)
    {
        (uint256 b0, uint256 b1) =
            StrategyMathLib.getAmountsForLiquidity(sqrtP, b.baseLower, b.baseUpper, b.liqBase, true);
        uint256 l0;
        uint256 l1;
        if (b.liqLimit > 0) {
            (l0, l1) = StrategyMathLib.getAmountsForLiquidity(sqrtP, b.limitLower, b.limitUpper, b.liqLimit, true);
        }
        req0 = b0 + l0 + uint256(b.idle0);
        req1 = b1 + l1 + uint256(b.idle1);
    }

    function _solveCoupledZapSwap(
        ICoreVault vault,
        address pool,
        uint160 sqrtPriceX96,
        int24 spotTick,
        uint256 bal0,
        uint256 bal1
    ) internal view returns (bool needSwap, bool zeroForOne, uint256 swapAmountIn) {
        uint24 feePips = ICLPool(pool).fee();
        uint24 simFee = feePips < 3_000 ? 3_000 : feePips;
        uint128 poolLiq = ICLPool(pool).liquidity();

        // P8-H02 Fix: cache vault buckets ONCE outside the loop so 80-step bisection resolves exact 1-wei precision cheaply
        CachedBuckets memory buckets = _loadCachedBuckets(vault, pool, spotTick);
        (uint256 initReq0, uint256 initReq1) = _targetAmountsFromBuckets(buckets, sqrtPriceX96);
        if (initReq0 == 0 && initReq1 == 0) return (false, false, 0);

        if (initReq0 == 0 && initReq1 > 0) {
            if (bal0 == 0) return (false, false, 0);
            zeroForOne = true;
        } else if (initReq1 == 0 && initReq0 > 0) {
            if (bal1 == 0) return (false, false, 0);
            zeroForOne = false;
        } else if (bal0 == 0 && initReq0 > 0 && bal1 > 0) {
            zeroForOne = false;
        } else if (bal1 == 0 && initReq1 > 0 && bal0 > 0) {
            zeroForOne = true;
        } else if (StrategyMathLib.gtRatio(bal0, bal1, initReq0, initReq1)) {
            zeroForOne = true;
        } else if (StrategyMathLib.gtRatio(bal1, bal0, initReq1, initReq0)) {
            zeroForOne = false;
        } else {
            return (false, false, 0);
        }

        needSwap = true;
        uint256 balIn = zeroForOne ? bal0 : bal1;
        uint256 balOut = zeroForOne ? bal1 : bal0;
        uint256 lo = 0;
        uint256 hi = balIn;

        // 80-step early-terminating monotonic bisection with 30 bps dynamic-fee simulation (resolves 1 wei up to 2^80)
        for (uint8 step = 0; step < 80; ++step) {
            if (hi - lo <= 1) break;
            uint256 mid = lo + (hi - lo) / 2;
            (uint160 sqrtPost, uint256 estOut) =
                _simulateSwapImpact(sqrtPriceX96, poolLiq, simFee, zeroForOne, mid);
            (uint256 r0, uint256 r1) = _targetAmountsFromBuckets(buckets, sqrtPost);

            uint256 rem0 = zeroForOne ? (bal0 - mid) : (bal0 + estOut);
            uint256 rem1 = zeroForOne ? (bal1 + estOut) : (bal1 - mid);

            bool stillExcessIn;
            if (zeroForOne) {
                stillExcessIn = r1 == 0 ? false : (r0 == 0 ? true : StrategyMathLib.gtRatio(rem0, rem1, r0, r1));
            } else {
                stillExcessIn = r0 == 0 ? false : (r1 == 0 ? true : StrategyMathLib.gtRatio(rem1, rem0, r1, r0));
            }

            if (stillExcessIn) {
                lo = mid;
            } else {
                hi = mid;
            }
        }

        // P8-H02 & P9-F02 Fix: start from `lo` (never `hi == balIn`), then apply exact `L = 1` per-bucket Ceil reserves
        (uint256 min0, uint256 min1) = _minSingleUnitReserve(buckets, sqrtPriceX96);
        uint256 minIn = zeroForOne ? min0 : min1;
        uint256 minOut = zeroForOne ? min1 : min0;
        bool needNonZeroOut = zeroForOne ? (bal1 == 0 && initReq1 > 0) : (bal0 == 0 && initReq0 > 0);
        bool needNonZeroIn = zeroForOne ? (initReq0 > 0) : (initReq1 > 0);
        uint256 initReqOut = zeroForOne ? initReq1 : initReq0;

        uint256 sw = lo;
        uint256 floorIn = minIn > 3 ? minIn : 3;
        uint256 resIn =
            balIn >= floorIn * 200 ? floorIn : (balIn >= 600 ? 3 : (balIn >= 400 ? 2 : (balIn > 1 ? 1 : 0)));
        if (needNonZeroIn && balIn - sw < resIn * 2 && sw > resIn && resIn * 200 <= sw) {
            sw -= resIn;
        }

        uint256 floorOut = minOut > 3 ? minOut : 3;
        if (needNonZeroOut || (balOut < floorOut && initReqOut > 0)) {
            uint256 rawFeeComp = feePips < 1_000_000 ? (1_000_000 - uint256(feePips)) : 990_000;
            uint256 minOutFeeComp = rawFeeComp < 995_000 ? rawFeeComp : 995_000;
            uint256 oneUnitIn = zeroForOne
                ? StrategyMathLib.quote1To0Ceil(1, sqrtPriceX96)
                : StrategyMathLib.quote0To1Ceil(1, sqrtPriceX96);
            uint256 minFor1Out = Math.mulDiv(oneUnitIn + 1, 1_000_000, minOutFeeComp, Math.Rounding.Ceil) + 2;

            uint256 defOut = balOut < floorOut ? floorOut - balOut : 1;
            uint256 reqPadUnits = zeroForOne
                ? StrategyMathLib.quote1To0Ceil(defOut, sqrtPriceX96)
                : StrategyMathLib.quote0To1Ceil(defOut, sqrtPriceX96);
            uint256 fullPad = Math.mulDiv(reqPadUnits + 1, 1_000_000, minOutFeeComp, Math.Rounding.Ceil) + 2;

            uint256 remAfter = balIn > sw ? balIn - sw : 0;
            uint256 pad;
            if (fullPad * 200 <= remAfter) {
                pad = fullPad;
            } else if (minFor1Out * 2 * 200 <= remAfter) {
                pad = minFor1Out * 2;
            } else if (minFor1Out * 200 <= remAfter) {
                pad = minFor1Out;
            }
            sw += pad;
            if (balOut == 0 && sw < minFor1Out) sw = minFor1Out;
        }

        if (needNonZeroIn) {
            uint256 maxIn = balIn > resIn ? balIn - resIn : (balIn > 1 ? balIn - 1 : 0);
            if (sw > maxIn) sw = maxIn;
        } else if (sw > balIn) {
            sw = balIn;
        }
        swapAmountIn = sw;
    }

    function _simulateSwapImpact(
        uint160 sqrtP,
        uint128 poolLiq,
        uint24 feePips,
        bool zeroForOne,
        uint256 amountIn
    ) internal pure returns (uint160 sqrtPost, uint256 amountOut) {
        if (amountIn == 0) return (sqrtP, 0);
        uint256 effIn = Math.mulDiv(amountIn, 1_000_000 - (feePips < 1_000_000 ? feePips : 10_000), 1_000_000);
        if (poolLiq == 0) {
            amountOut = zeroForOne
                ? StrategyMathLib.quote0To1(effIn, sqrtP)
                : StrategyMathLib.quote1To0(effIn, sqrtP);
            return (sqrtP, amountOut);
        }

        uint256 L = uint256(poolLiq);
        if (zeroForOne) {
            // sqrtPost = L * sqrtP / (L + effIn * sqrtP / 2^96)
            uint256 term = Math.mulDiv(effIn, sqrtP, StrategyMathLib.Q96);
            uint256 next = Math.mulDiv(L, sqrtP, L + term);
            if (next < StrategyMathLib.MIN_SQRT_RATIO + 1) next = StrategyMathLib.MIN_SQRT_RATIO + 1;
            sqrtPost = uint160(next);
            amountOut = StrategyMathLib.getAmount1Delta(sqrtPost, sqrtP, poolLiq, false);
        } else {
            // sqrtPost = sqrtP + effIn * 2^96 / L
            uint256 deltaSqrt = Math.mulDiv(effIn, StrategyMathLib.Q96, L);
            uint256 next = uint256(sqrtP) + deltaSqrt;
            if (next >= StrategyMathLib.MAX_SQRT_RATIO) next = StrategyMathLib.MAX_SQRT_RATIO - 1;
            sqrtPost = uint160(next);
            amountOut = StrategyMathLib.getAmount0Delta(sqrtP, sqrtPost, poolLiq, false);
        }
    }

    function _depositAndSweep(
        ICoreVault vault,
        address autoVault,
        address t0,
        address t1,
        uint256 minSharesOut,
        address receiver
    ) internal returns (uint256 sharesOut, uint256 used0, uint256 used1) {
        uint256 b0 = IERC20(t0).balanceOf(address(this));
        uint256 b1 = IERC20(t1).balanceOf(address(this));

        if (b0 > 0) IERC20(t0).forceApprove(address(vault), b0);
        if (b1 > 0) IERC20(t1).forceApprove(address(vault), b1);

        address coreRecipient = autoVault != address(0) ? address(this) : receiver;
        uint256 coreShares;
        (coreShares, used0, used1) = vault.deposit(b0, b1, 0, coreRecipient);

        if (autoVault != address(0)) {
            IERC20(address(vault)).forceApprove(autoVault, coreShares);
            sharesOut = IAutoCompoundVault(autoVault).deposit(coreShares, receiver);
        } else {
            sharesOut = coreShares;
        }

        if (sharesOut < minSharesOut) revert InsufficientSharesOut(sharesOut, minSharesOut);

        // Reset approvals & sweep 100% of leftover tokens back to msg.sender (INV-09: zero router custody)
        uint256 rem0 = IERC20(t0).balanceOf(address(this));
        uint256 rem1 = IERC20(t1).balanceOf(address(this));
        if (IERC20(t0).allowance(address(this), address(vault)) > 0) IERC20(t0).forceApprove(address(vault), 0);
        if (IERC20(t1).allowance(address(this), address(vault)) > 0) IERC20(t1).forceApprove(address(vault), 0);

        if (rem0 > 0) {
            if (t0 == WETH && msg.value > 0) {
                IWETH9(WETH).withdraw(rem0);
                _safeSendETH(msg.sender, rem0);
            } else {
                IERC20(t0).safeTransfer(msg.sender, rem0);
            }
        }
        if (rem1 > 0) {
            if (t1 == WETH && msg.value > 0) {
                IWETH9(WETH).withdraw(rem1);
                _safeSendETH(msg.sender, rem1);
            } else {
                IERC20(t1).safeTransfer(msg.sender, rem1);
            }
        }
    }

    function _safeSendETH(address to, uint256 amount) internal {
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert ETHTransferFailed();
    }
}
