// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title StrategyMathLib
/// @notice Clean-room Q64.96 TickMath, SqrtPriceMath, LiquidityAmounts, negative-tick-safe alignment,
///         low-decimal-safe L_dead sizing, and 4-bucket coupled zap / rebalance math.
library StrategyMathLib {
    int24 internal constant MIN_TICK = -887272;
    int24 internal constant MAX_TICK = 887272;

    uint160 internal constant MIN_SQRT_RATIO = 4295128739;
    uint160 internal constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;

    uint256 internal constant Q96 = 0x1000000000000000000000000;
    uint8 internal constant RESOLUTION = 96;
    uint128 internal constant MIN_RAW_DEAD_UNITS = 1_000;

    error InvalidTick(int24 tick);
    error InvalidSqrtRatio(uint160 sqrtPriceX96);
    error InvalidTickRange(int24 lower, int24 upper);

    /*//////////////////////////////////////////////////////////////
                            SIGNED TICK ALIGNMENT
    //////////////////////////////////////////////////////////////*/

    /// @notice Mathematical floor division toward -infinity for tickSpacing > 0.
    function floorDiv(int24 a, int24 b) internal pure returns (int24) {
        int24 q = a / b;
        int24 r = a % b;
        if (r < 0) {
            return q - 1;
        }
        return q;
    }

    /// @notice Aligns `tick` to the nearest multiple of `tickSpacing` (ties round up).
    function alignTickNearest(int24 tick, int24 tickSpacing) internal pure returns (int24) {
        int24 f = floorDiv(tick, tickSpacing);
        int24 lowerAligned = f * tickSpacing;
        int24 rem = tick - lowerAligned;
        if (int256(rem) * 2 >= int256(tickSpacing)) {
            return (f + 1) * tickSpacing;
        }
        return lowerAligned;
    }

    /// @notice Computes strictly single-sided limit range adjacent to `postSwapTick`.
    /// @dev When `isExcessToken0` is true, `postSwapTick < limitLower` holds strictly.
    ///      When `isExcessToken0` is false, `postSwapTick >= limitUpper` holds across all positive & negative ticks.
    function computeLimitRange(int24 postSwapTick, int24 tickSpacing, bool isExcessToken0)
        internal
        pure
        returns (int24 limitLower, int24 limitUpper)
    {
        int24 f = floorDiv(postSwapTick, tickSpacing);
        if (isExcessToken0) {
            limitLower = (f + 1) * tickSpacing;
            limitUpper = limitLower + tickSpacing;
        } else {
            limitUpper = f * tickSpacing;
            limitLower = limitUpper - tickSpacing;
        }
    }

    /// @notice Computes target `[newLower, newUpper]` centered on `twapTick + clampedSkew` while ensuring `preSwapTick` is strictly inside.
    function computeTargetRange(
        int24 twapTick,
        int24 preSwapTick,
        int24 tickSpacing,
        int24 halfWidthTicks,
        int16 skewK
    ) public pure returns (int24 newLower, int24 newUpper) {
        int256 rawOffset = (int256(skewK) * int256(halfWidthTicks)) / 10_000;
        int256 maxOffset = int256(halfWidthTicks) / 4;
        if (rawOffset > maxOffset) rawOffset = maxOffset;
        if (rawOffset < -maxOffset) rawOffset = -maxOffset;

        int24 center = alignTickNearest(twapTick + int24(rawOffset), tickSpacing);
        newLower = center - halfWidthTicks;
        newUpper = center + halfWidthTicks;

        // Ensure preSwapTick sits strictly inside (newLower, newUpper)
        if (preSwapTick <= newLower || preSwapTick >= newUpper) {
            center = alignTickNearest(preSwapTick, tickSpacing);
            newLower = center - halfWidthTicks;
            newUpper = center + halfWidthTicks;
            if (preSwapTick <= newLower) {
                newLower -= tickSpacing;
                newUpper -= tickSpacing;
            } else if (preSwapTick >= newUpper) {
                newLower += tickSpacing;
                newUpper += tickSpacing;
            }
        }

        int24 minAligned = (floorDiv(MIN_TICK, tickSpacing) + 1) * tickSpacing;
        int24 maxAligned = floorDiv(MAX_TICK, tickSpacing) * tickSpacing;
        if (newLower < minAligned) {
            newLower = minAligned;
            newUpper = minAligned + 2 * halfWidthTicks;
        }
        if (newUpper > maxAligned) {
            newUpper = maxAligned;
            newLower = maxAligned - 2 * halfWidthTicks;
        }
    }

    /*//////////////////////////////////////////////////////////////
                        TICK <-> SQRT PRICE (Q64.96)
    //////////////////////////////////////////////////////////////*/

    function getSqrtRatioAtTick(int24 tick) public pure returns (uint160 sqrtPriceX96) {
        unchecked {
            uint256 absTick = tick < 0 ? uint256(-int256(tick)) : uint256(int256(tick));
            if (absTick > uint256(int256(MAX_TICK))) revert InvalidTick(tick);

            uint256 ratio = (absTick & 0x1) != 0
                ? 0xfffcb933bd6fad37aa2d162d1a594001
                : 0x100000000000000000000000000000000;
            if ((absTick & 0x2) != 0) ratio = (ratio * 0xfff97272373d413259a46990580e213a) >> 128;
            if ((absTick & 0x4) != 0) ratio = (ratio * 0xfff2e50f5f656932ef12357cf3c7fdcc) >> 128;
            if ((absTick & 0x8) != 0) ratio = (ratio * 0xffe5caca7e10e4e61c3624eaa0941cd0) >> 128;
            if ((absTick & 0x10) != 0) ratio = (ratio * 0xffcb9843d60f6159c9db58835c926644) >> 128;
            if ((absTick & 0x20) != 0) ratio = (ratio * 0xff973b41fa98c081472e6896dfb254c0) >> 128;
            if ((absTick & 0x40) != 0) ratio = (ratio * 0xff2ea16466c96a3843ec78b326b52861) >> 128;
            if ((absTick & 0x80) != 0) ratio = (ratio * 0xfe5dee046a99a2a811c461f1969c3053) >> 128;
            if ((absTick & 0x100) != 0) ratio = (ratio * 0xfcbe86c7900a88aedcffc83b479aa3a4) >> 128;
            if ((absTick & 0x200) != 0) ratio = (ratio * 0xf987a7253ac413176f2b074cf7815e54) >> 128;
            if ((absTick & 0x400) != 0) ratio = (ratio * 0xf3392b0822b70005940c7a398e4b70f3) >> 128;
            if ((absTick & 0x800) != 0) ratio = (ratio * 0xe7159475a2c29b7443b29c7fa6e889d9) >> 128;
            if ((absTick & 0x1000) != 0) ratio = (ratio * 0xd097f3bdfd2022b8845ad8f792aa5825) >> 128;
            if ((absTick & 0x2000) != 0) ratio = (ratio * 0xa9f746462d870fdf8a65dc1f90e061e5) >> 128;
            if ((absTick & 0x4000) != 0) ratio = (ratio * 0x70d869a156d2a1b890bb3df62baf32f7) >> 128;
            if ((absTick & 0x8000) != 0) ratio = (ratio * 0x31be135f97d08fd981231505542fcfa6) >> 128;
            if ((absTick & 0x10000) != 0) ratio = (ratio * 0x9aa508b5b7a84e1c677de54f3e99bc9) >> 128;
            if ((absTick & 0x20000) != 0) ratio = (ratio * 0x5d6af8dedb81196699c329225ee604) >> 128;
            if ((absTick & 0x40000) != 0) ratio = (ratio * 0x2216e584f5fa1ea926041bedfe98) >> 128;
            if ((absTick & 0x80000) != 0) ratio = (ratio * 0x48a170391f7dc42444e8fa2) >> 128;

            if (tick > 0) ratio = type(uint256).max / ratio;

            sqrtPriceX96 = uint160((ratio >> 32) + (ratio % (1 << 32) == 0 ? 0 : 1));
        }
    }

    function getTickAtSqrtRatio(uint160 sqrtPriceX96) public pure returns (int24 tick) {
        if (sqrtPriceX96 < MIN_SQRT_RATIO || sqrtPriceX96 >= MAX_SQRT_RATIO) {
            revert InvalidSqrtRatio(sqrtPriceX96);
        }
        unchecked {
            uint256 ratio = uint256(sqrtPriceX96) << 32;
            uint256 r = ratio;
            uint256 msb = 0;

            if (r >= 0x100000000000000000000000000000000) { r >>= 128; msb |= 128; }
            if (r >= 0x10000000000000000) { r >>= 64; msb |= 64; }
            if (r >= 0x100000000) { r >>= 32; msb |= 32; }
            if (r >= 0x10000) { r >>= 16; msb |= 16; }
            if (r >= 0x100) { r >>= 8; msb |= 8; }
            if (r >= 0x10) { r >>= 4; msb |= 4; }
            if (r >= 0x4) { r >>= 2; msb |= 2; }
            if (r >= 0x2) msb |= 1;

            uint256 log_2 = (msb - 128) << 64;
            if (msb >= 128) r = ratio >> (msb - 127);
            else r = ratio << (127 - msb);

            for (uint8 i = 0; i < 14; ++i) {
                r = (r * r) >> 127;
                uint256 f = r >> 128;
                log_2 |= f << (63 - i);
                r >>= f;
            }

            int256 log_sqrt10001 = int256(log_2) * 255738958999603826347141;

            int24 tickLow = int24((log_sqrt10001 - 3402992956809132418596140100660247210) >> 128);
            int24 tickHi = int24((log_sqrt10001 + 291339464771989622907027621153398088495) >> 128);

            tick = tickLow == tickHi
                ? tickLow
                : (getSqrtRatioAtTick(tickHi) <= sqrtPriceX96 ? tickHi : tickLow);
        }
    }

    /*//////////////////////////////////////////////////////////////
                    SQRT PRICE & LIQUIDITY AMOUNTS
    //////////////////////////////////////////////////////////////*/

    function getAmount0Delta(
        uint160 sqrtRatioAX96,
        uint160 sqrtRatioBX96,
        uint128 liquidity,
        bool roundUp
    ) internal pure returns (uint256 amount0) {
        if (sqrtRatioAX96 > sqrtRatioBX96) (sqrtRatioAX96, sqrtRatioBX96) = (sqrtRatioBX96, sqrtRatioAX96);
        uint256 numerator1 = uint256(liquidity) << RESOLUTION;
        uint256 numerator2 = sqrtRatioBX96 - sqrtRatioAX96;

        if (roundUp) {
            uint256 prod = Math.mulDiv(numerator1, numerator2, sqrtRatioBX96, Math.Rounding.Ceil);
            amount0 = Math.ceilDiv(prod, sqrtRatioAX96);
        } else {
            amount0 = Math.mulDiv(numerator1, numerator2, sqrtRatioBX96) / sqrtRatioAX96;
        }
    }

    function getAmount1Delta(
        uint160 sqrtRatioAX96,
        uint160 sqrtRatioBX96,
        uint128 liquidity,
        bool roundUp
    ) internal pure returns (uint256 amount1) {
        if (sqrtRatioAX96 > sqrtRatioBX96) (sqrtRatioAX96, sqrtRatioBX96) = (sqrtRatioBX96, sqrtRatioAX96);
        amount1 = Math.mulDiv(
            liquidity,
            sqrtRatioBX96 - sqrtRatioAX96,
            Q96,
            roundUp ? Math.Rounding.Ceil : Math.Rounding.Floor
        );
    }

    function getAmountsForLiquidity(
        uint160 sqrtPriceX96,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity,
        bool roundUp
    ) public pure returns (uint256 amount0, uint256 amount1) {
        if (tickLower >= tickUpper) revert InvalidTickRange(tickLower, tickUpper);
        if (liquidity == 0) return (0, 0);

        uint160 sqrtLower = getSqrtRatioAtTick(tickLower);
        uint160 sqrtUpper = getSqrtRatioAtTick(tickUpper);

        if (sqrtPriceX96 <= sqrtLower) {
            amount0 = getAmount0Delta(sqrtLower, sqrtUpper, liquidity, roundUp);
        } else if (sqrtPriceX96 < sqrtUpper) {
            amount0 = getAmount0Delta(sqrtPriceX96, sqrtUpper, liquidity, roundUp);
            amount1 = getAmount1Delta(sqrtLower, sqrtPriceX96, liquidity, roundUp);
        } else {
            amount1 = getAmount1Delta(sqrtLower, sqrtUpper, liquidity, roundUp);
        }
    }

    function getLiquidityForAmount0(uint160 sqrtRatioAX96, uint160 sqrtRatioBX96, uint256 amount0)
        internal
        pure
        returns (uint128 liquidity)
    {
        if (sqrtRatioAX96 > sqrtRatioBX96) (sqrtRatioAX96, sqrtRatioBX96) = (sqrtRatioBX96, sqrtRatioAX96);
        uint256 intermediate = Math.mulDiv(sqrtRatioAX96, sqrtRatioBX96, Q96);
        uint256 liq = Math.mulDiv(amount0, intermediate, sqrtRatioBX96 - sqrtRatioAX96);
        liquidity = liq > type(uint128).max ? type(uint128).max : uint128(liq);
    }

    function getLiquidityForAmount1(uint160 sqrtRatioAX96, uint160 sqrtRatioBX96, uint256 amount1)
        internal
        pure
        returns (uint128 liquidity)
    {
        if (sqrtRatioAX96 > sqrtRatioBX96) (sqrtRatioAX96, sqrtRatioBX96) = (sqrtRatioBX96, sqrtRatioAX96);
        uint256 liq = Math.mulDiv(amount1, Q96, sqrtRatioBX96 - sqrtRatioAX96);
        liquidity = liq > type(uint128).max ? type(uint128).max : uint128(liq);
    }

    function getLiquidityForAmounts(
        uint160 sqrtPriceX96,
        int24 tickLower,
        int24 tickUpper,
        uint256 amount0,
        uint256 amount1
    ) public pure returns (uint128 liquidity) {
        uint160 sqrtLower = getSqrtRatioAtTick(tickLower);
        uint160 sqrtUpper = getSqrtRatioAtTick(tickUpper);

        if (sqrtPriceX96 <= sqrtLower) {
            liquidity = getLiquidityForAmount0(sqrtLower, sqrtUpper, amount0);
        } else if (sqrtPriceX96 < sqrtUpper) {
            uint128 l0 = getLiquidityForAmount0(sqrtPriceX96, sqrtUpper, amount0);
            uint128 l1 = getLiquidityForAmount1(sqrtLower, sqrtPriceX96, amount1);
            liquidity = l0 < l1 ? l0 : l1;
        } else {
            liquidity = getLiquidityForAmount1(sqrtLower, sqrtUpper, amount1);
        }
    }

    /*//////////////////////////////////////////////////////////////
                LOW-DECIMAL-SAFE DEAD LIQUIDITY (INV-01)
    //////////////////////////////////////////////////////////////*/

    /// @notice Computes minimum dead liquidity `L_dead` guaranteeing non-zero raw units of both tokens across `[baseLower, baseUpper]`
    ///         while scaling down raw unit count on low-decimal high-value assets (e.g. 8-decimal BTC -> 4 satoshis ~ $0.0026).
    function computeDeadLiquidity(int24 baseLower, int24 baseUpper) public pure returns (uint128 deadLiq) {
        return computeDeadLiquidityForDecimals(baseLower, baseUpper, 18, 18);
    }

    function computeDeadLiquidityForDecimals(int24 baseLower, int24 baseUpper, uint8 dec0, uint8 dec1)
        public
        pure
        returns (uint128 deadLiq)
    {
        uint160 sqrtLower = getSqrtRatioAtTick(baseLower);
        uint160 sqrtUpper = getSqrtRatioAtTick(baseUpper);

        uint128 minUnits0 = dec0 <= 8 ? (dec0 <= 6 ? 200 : 4) : MIN_RAW_DEAD_UNITS;
        uint128 minUnits1 = dec1 <= 8 ? (dec1 <= 6 ? 200 : 4) : MIN_RAW_DEAD_UNITS;

        uint128 l0 = getLiquidityForAmount0(sqrtLower, sqrtUpper, minUnits0 + 2) + 1;
        while (getAmount0Delta(sqrtLower, sqrtUpper, l0, false) < minUnits0) {
            l0 += 1;
        }

        uint128 l1 = getLiquidityForAmount1(sqrtLower, sqrtUpper, minUnits1 + 2) + 1;
        while (getAmount1Delta(sqrtLower, sqrtUpper, l1, false) < minUnits1) {
            l1 += 1;
        }

        deadLiq = 1_000;
        if (l0 > deadLiq) deadLiq = l0;
        if (l1 > deadLiq) deadLiq = l1;
    }

    /*//////////////////////////////////////////////////////////////
                        REBALANCE SWAP SIZING
    //////////////////////////////////////////////////////////////*/

    /// @notice Converts `amount0` into `token1` raw units at `sqrtPriceX96`.
    function quote0To1(uint256 amount0, uint160 sqrtPriceX96) internal pure returns (uint256 amount1) {
        if (amount0 == 0) return 0;
        // H-03 Fix: guard against checked uint256 overflow when sqrtPriceX96 >= 2^128 (tick >= 443_636)
        if (sqrtPriceX96 <= type(uint128).max) {
            return Math.mulDiv(amount0, uint256(sqrtPriceX96) * uint256(sqrtPriceX96), 1 << 192);
        }
        uint256 inter = Math.mulDiv(amount0, sqrtPriceX96, Q96);
        return Math.mulDiv(inter, sqrtPriceX96, Q96);
    }

    /// @notice Converts `amount1` into `token0` raw units at `sqrtPriceX96`.
    function quote1To0(uint256 amount1, uint160 sqrtPriceX96) internal pure returns (uint256 amount0) {
        if (amount1 == 0) return 0;
        if (sqrtPriceX96 <= type(uint128).max) {
            return Math.mulDiv(amount1, 1 << 192, uint256(sqrtPriceX96) * uint256(sqrtPriceX96));
        }
        uint256 inter = Math.mulDiv(amount1, Q96, sqrtPriceX96);
        return Math.mulDiv(inter, Q96, sqrtPriceX96);
    }

    /// @notice Ceiling variant of `quote0To1` guaranteeing zero underestimation on 1-unit minimum swaps.
    function quote0To1Ceil(uint256 amount0, uint160 sqrtPriceX96) internal pure returns (uint256 amount1) {
        if (amount0 == 0) return 0;
        if (sqrtPriceX96 <= type(uint128).max) {
            return Math.mulDiv(amount0, uint256(sqrtPriceX96) * uint256(sqrtPriceX96), 1 << 192, Math.Rounding.Ceil);
        }
        uint256 inter = Math.mulDiv(amount0, sqrtPriceX96, Q96, Math.Rounding.Ceil);
        return Math.mulDiv(inter, sqrtPriceX96, Q96, Math.Rounding.Ceil);
    }

    /// @notice Ceiling variant of `quote1To0` guaranteeing zero underestimation on 1-unit minimum swaps.
    function quote1To0Ceil(uint256 amount1, uint160 sqrtPriceX96) internal pure returns (uint256 amount0) {
        if (amount1 == 0) return 0;
        if (sqrtPriceX96 <= type(uint128).max) {
            return Math.mulDiv(amount1, 1 << 192, uint256(sqrtPriceX96) * uint256(sqrtPriceX96), Math.Rounding.Ceil);
        }
        uint256 inter = Math.mulDiv(amount1, Q96, sqrtPriceX96, Math.Rounding.Ceil);
        return Math.mulDiv(inter, Q96, sqrtPriceX96, Math.Rounding.Ceil);
    }

    /// @notice Computes the optimal rebalance swap direction and exact input amount capped by `maxSwapBps`.
    function computeRebalanceSwap(
        uint256 bal0,
        uint256 bal1,
        uint160 sqrtPriceX96,
        int24 newLower,
        int24 newUpper,
        uint16 maxSwapBps,
        uint24 feePips
    ) public pure returns (bool zeroForOne, uint256 swapAmountIn) {
        (uint256 req0, uint256 req1) = getAmountsForLiquidity(sqrtPriceX96, newLower, newUpper, 1e18, true);
        if (req0 == 0 && req1 == 0) return (false, 0);

        // Compare bal0 / bal1 against req0 / req1 in token1 value terms
        uint256 req0In1 = quote0To1(req0, sqrtPriceX96);
        uint256 bal0In1 = quote0To1(bal0, sqrtPriceX96);
        uint256 totalReqIn1 = req0In1 + req1;
        if (totalReqIn1 == 0) return (false, 0);

        uint256 totalBalIn1 = bal0In1 + bal1;
        if (totalBalIn1 == 0) return (false, 0);

        uint256 feeComp = feePips < 1_000_000 ? (1_000_000 - uint256(feePips)) : 990_000;
        // Desired token1 share of portfolio: req1 / (req0In1 + req1)
        // Accounting for swap fee on excess leg:
        // If zeroForOne (bal0In1 > target0In1):
        //   after swapping x0 of token0: rem0In1 = bal0In1 - x0In1; new1 = bal1 + x0In1 * feeComp / 1e6
        //   (bal0In1 - x0In1) * req1 = (bal1 + x0In1 * feeComp / 1e6) * req0In1
        //   x0In1 * (req1 + req0In1 * feeComp / 1e6) = bal0In1 * req1 - bal1 * req0In1
        uint256 lhs = bal0In1 * req1;
        uint256 rhs = bal1 * req0In1;

        if (lhs > rhs) {
            zeroForOne = true;
            uint256 numIn1 = lhs - rhs;
            uint256 den = req1 + Math.mulDiv(req0In1, feeComp, 1_000_000);
            uint256 swap0In1 = den > 0 ? numIn1 / den : 0;
            swapAmountIn = quote1To0(swap0In1, sqrtPriceX96);
            uint256 cap0 = Math.mulDiv(bal0, maxSwapBps, 10_000);
            if (swapAmountIn > cap0) swapAmountIn = cap0;
            if (swapAmountIn > bal0) swapAmountIn = bal0;
        } else if (rhs > lhs) {
            zeroForOne = false;
            uint256 numIn1 = rhs - lhs;
            uint256 den = req0In1 + Math.mulDiv(req1, feeComp, 1_000_000);
            swapAmountIn = den > 0 ? numIn1 / den : 0;
            uint256 cap1 = Math.mulDiv(bal1, maxSwapBps, 10_000);
            if (swapAmountIn > cap1) swapAmountIn = cap1;
            if (swapAmountIn > bal1) swapAmountIn = bal1;
        }
    }

    function _mul512(uint256 x, uint256 y) private pure returns (uint256 hi, uint256 lo) {
        assembly {
            let mm := mulmod(x, y, not(0))
            lo := mul(x, y)
            hi := sub(sub(mm, lo), lt(mm, lo))
        }
    }

    /// @notice Exact, overflow-free 512-bit ratio comparison: returns `a0 * b1 > a1 * b0`.
    function gtRatio(uint256 a0, uint256 a1, uint256 b0, uint256 b1) internal pure returns (bool) {
        (uint256 lHi, uint256 lLo) = _mul512(a0, b1);
        (uint256 rHi, uint256 rLo) = _mul512(a1, b0);
        return lHi > rHi || (lHi == rHi && lLo > rLo);
    }

    function _computeScaledWeights(uint256 v0, uint256 v1, uint160 sqrtP)
        private
        pure
        returns (uint256 w0, uint256 w1)
    {
        bool canScale =
            v0 < 1e30 && v1 < 1e30 && sqrtP >= (Q96 >> 48) && sqrtP <= (Q96 << 48);
        uint256 scale = canScale ? 1_000_000 : 1;
        if (sqrtP < Q96) {
            w0 = v0 * scale;
            w1 = quote1To0(v1 * scale, sqrtP);
        } else {
            w0 = quote0To1(v0 * scale, sqrtP);
            w1 = v1 * scale;
        }
        if (w0 == 0 && v0 > 0) w0 = 1;
        if (w1 == 0 && v1 > 0) w1 = 1;
    }

    /// @notice Computes the exact single-swap rebalance for `AutoCompoundVault._selfCompoundOnChain` without
    ///         zero-truncation skips, top-end `swap == bal` skips, double-floor OOR collapse, or 3-bucket Ceil shortfalls.
    function computeSelfCompoundSwap(
        uint256 bal0,
        uint256 bal1,
        uint256 v0,
        uint256 v1,
        uint160 sqrtP,
        uint24 feePips
    ) public pure returns (bool zeroForOne, uint256 swapIn) {
        return computeSelfCompoundSwapWithReserve(bal0, bal1, v0, v1, sqrtP, feePips, 3, 3);
    }

    function _computeDiscreteReserve(uint256 tot, uint256 minRes) private pure returns (uint256) {
        uint256 fl = minRes > 3 ? minRes : 3;
        return tot >= fl * 200 ? fl : (tot >= 600 ? 3 : (tot >= 400 ? 2 : (tot >= 2 ? 1 : 0)));
    }

    function _solveSelfCompoundLeg(
        bool zeroForOne,
        uint256 balIn,
        uint256 balOut,
        uint256 vIn,
        uint256 vOut,
        uint256 wIn,
        uint256 wOut,
        uint256 resIn,
        uint256 resOut,
        uint160 sqrtP,
        uint256 feeComp,
        uint256 minOutFeeComp
    ) private pure returns (uint256 swapIn) {
        uint256 effIn = balIn > resIn ? balIn - resIn : 0;
        uint256 effOut = balOut > resOut ? balOut - resOut : 0;
        uint256 defOut = balOut < resOut ? resOut - balOut : 0;

        uint256 oneUnitIn = zeroForOne ? quote1To0Ceil(1, sqrtP) : quote0To1Ceil(1, sqrtP);
        uint256 minFor1Out = Math.mulDiv(oneUnitIn + 1, 1_000_000, minOutFeeComp, Math.Rounding.Ceil) + 2;

        uint256 prePad;
        if (defOut > 0) {
            uint256 defUnitsIn = zeroForOne ? quote1To0Ceil(defOut, sqrtP) : quote0To1Ceil(defOut, sqrtP);
            uint256 rawDefIn = Math.mulDiv(defUnitsIn + 1, 1_000_000, minOutFeeComp, Math.Rounding.Ceil) + 2;
            prePad = rawDefIn < effIn ? rawDefIn : effIn;
        }

        uint256 availIn = effIn > prePad ? effIn - prePad : 0;
        uint256 needInFromEffOut = Math.mulDiv(effOut, vIn, vOut);
        uint256 excessIn = availIn > needInFromEffOut ? availIn - needInFromEffOut : 0;
        uint256 contSwap =
            excessIn > 0 ? Math.mulDiv(excessIn, wOut, wOut + Math.mulDiv(wIn, feeComp, 1_000_000)) : 0;
        swapIn = prePad + contSwap;

        if (defOut == 0 && swapIn < balIn && minFor1Out * 200 <= balIn - swapIn) {
            swapIn += minFor1Out;
        }
        if (balOut == 0 && swapIn < minFor1Out) swapIn = minFor1Out;
        uint256 maxAllowedIn = balIn > resIn ? balIn - resIn : (balIn > 1 ? balIn - 1 : 0);
        if (swapIn > maxAllowedIn) swapIn = maxAllowedIn;
    }

    /// @notice P9-F02 Fix: generalized self-compound swap sizing accepting exact `L = 1` per-bucket Ceil floor reserves
    ///         `(minRes0, minRes1)` so residual `limitTokenId` vaults with large per-liq wei steps never under-reserve.
    function computeSelfCompoundSwapWithReserve(
        uint256 bal0,
        uint256 bal1,
        uint256 v0,
        uint256 v1,
        uint160 sqrtP,
        uint24 feePips,
        uint256 minRes0,
        uint256 minRes1
    ) public pure returns (bool zeroForOne, uint256 swapIn) {
        if (v0 == 0 && v1 > 0) return (true, bal0);
        if (v1 == 0 && v0 > 0) return (false, bal1);
        if (v0 == 0 || v1 == 0) return (false, 0);

        uint256 rawFeeComp = feePips < 1_000_000 ? (1_000_000 - uint256(feePips)) : 990_000;
        uint256 feeComp = rawFeeComp < 997_000 ? rawFeeComp : 997_000;
        uint256 minOutFeeComp = rawFeeComp < 995_000 ? rawFeeComp : 995_000;

        uint256 res0 = _computeDiscreteReserve(bal0 + quote1To0(bal1, sqrtP), minRes0);
        uint256 res1 = _computeDiscreteReserve(bal1 + quote0To1(bal0, sqrtP), minRes1);

        bool need0To1;
        bool need1To0;
        {
            uint256 eff0 = bal0 > res0 ? bal0 - res0 : 0;
            uint256 eff1 = bal1 > res1 ? bal1 - res1 : 0;
            if (eff0 > 0 || eff1 > 0) {
                need0To1 = (eff0 > 0 && eff1 == 0) || (eff0 > 0 && eff1 > 0 && gtRatio(eff0, eff1, v0, v1));
                need1To0 =
                    !need0To1 && ((eff1 > 0 && eff0 == 0) || (eff0 > 0 && eff1 > 0 && gtRatio(eff1, eff0, v1, v0)));
            } else {
                need0To1 = (bal0 > 0 && bal1 == 0) || (bal0 > 0 && bal1 > 0 && gtRatio(bal0, bal1, v0, v1));
                need1To0 =
                    !need0To1 && ((bal1 > 0 && bal0 == 0) || (bal0 > 0 && bal1 > 0 && gtRatio(bal1, bal0, v1, v0)));
            }
        }

        (uint256 w0, uint256 w1) = _computeScaledWeights(v0, v1, sqrtP);

        if (need0To1) {
            return (
                true,
                _solveSelfCompoundLeg(true, bal0, bal1, v0, v1, w0, w1, res0, res1, sqrtP, feeComp, minOutFeeComp)
            );
        }
        if (need1To0) {
            return (
                false,
                _solveSelfCompoundLeg(false, bal1, bal0, v1, v0, w1, w0, res1, res0, sqrtP, feeComp, minOutFeeComp)
            );
        }
    }

    /*//////////////////////////////////////////////////////////////
                PASS-22 BUCKET VALUATION & ANTI-AMPLIFICATION
    //////////////////////////////////////////////////////////////*/

    struct DepositAntiAmpReq {
        uint160 sqrtPriceX96;
        int24 baseLower;
        int24 baseUpper;
        uint128 liqBasePre;
        uint128 liqBasePost;
        int24 limitLower;
        int24 limitUpper;
        uint128 liqLimit;
        uint128 actualLiqLimit;
        uint128 idle0;
        uint128 idle1;
        uint256 reqIdle0;
        uint256 reqIdle1;
        uint256 shares;
        uint256 S;
    }

    struct ReseedShareReq {
        uint160 seedSqrt;
        int24 baseLower;
        int24 baseUpper;
        uint128 deadLiq;
        uint128 liq0;
        uint256 work0;
        uint256 work1;
        uint256 used0;
        uint256 used1;
        uint256 amount0Used;
        uint256 amount1Used;
        uint256 existingDeadSupply;
        uint256 deadBacking;
    }

    function computeLiqVal1(uint160 sqrtP, int24 lower, int24 upper, uint128 liq) public pure returns (uint256) {
        if (liq == 0) return 0;
        (uint256 a0, uint256 a1) = getAmountsForLiquidity(sqrtP, lower, upper, liq, false);
        return quote0To1(a0, sqrtP) + a1;
    }

    function computeBucketValues1(
        uint160 sqrtP,
        int24 baseLower,
        int24 baseUpper,
        uint128 liqBase,
        int24 limLower,
        int24 limUpper,
        uint128 liqLim,
        uint128 idle0,
        uint128 idle1
    ) public pure returns (uint256 baseVal1, uint256 limVal1, uint256 idleVal1) {
        baseVal1 = computeLiqVal1(sqrtP, baseLower, baseUpper, liqBase);
        limVal1 = computeLiqVal1(sqrtP, limLower, limUpper, liqLim);
        idleVal1 = quote0To1(idle0, sqrtP) + uint256(idle1);
    }

    function checkDepositAntiAmplification(DepositAntiAmpReq memory r) public pure returns (bool) {
        (uint256 baseVal1Post, uint256 limVal1Post,) = computeBucketValues1(
            r.sqrtPriceX96,
            r.baseLower,
            r.baseUpper,
            r.liqBasePost,
            r.limitLower,
            r.limitUpper,
            r.liqLimit + r.actualLiqLimit,
            0,
            0
        );
        uint256 baseVal1Pre = computeLiqVal1(r.sqrtPriceX96, r.baseLower, r.baseUpper, r.liqBasePre);
        // P23-A2 & P25-A2 Fix: align threshold strictly to checkCanRebalance()'s 5% (* 20), check combined idle0+idle1,
        // and block any Ceil-vs-Floor rounding excess > 1 bps of pre-deposit baseVal1 (closes small-vault poisoning).
        if (r.liqLimit > 0 && limVal1Post * 20 > baseVal1Post) {
            uint256 exactLim = Math.mulDiv(r.liqLimit, r.shares, r.S);
            if (r.actualLiqLimit > exactLim) {
                if (r.actualLiqLimit > exactLim + exactLim / 100 + 100) return false;
                uint256 diffLim = uint256(r.actualLiqLimit) - exactLim;
                uint256 excessLimVal1X10k =
                    computeLiqVal1(r.sqrtPriceX96, r.limitLower, r.limitUpper, uint128(diffLim)) * 10_000;
                uint256 unitLimVal1 = computeLiqVal1(r.sqrtPriceX96, r.limitLower, r.limitUpper, 1e15);
                if (unitLimVal1 > 0) {
                    uint256 scaledX10k = Math.mulDiv(diffLim, unitLimVal1, 1e11, Math.Rounding.Ceil);
                    if (scaledX10k > excessLimVal1X10k) excessLimVal1X10k = scaledX10k;
                }
                if (excessLimVal1X10k > baseVal1Pre) return false;
            }
        }
        if (r.idle0 > 0 || r.idle1 > 0) {
            uint256 idleVal1Post =
                quote0To1(uint256(r.idle0) + r.reqIdle0, r.sqrtPriceX96) + uint256(r.idle1) + r.reqIdle1;
            if (idleVal1Post * 20 > baseVal1Post) {
                uint256 exactIdle0 = r.idle0 > 0 ? Math.mulDiv(r.idle0, r.shares, r.S) : 0;
                uint256 exactIdle1 = r.idle1 > 0 ? Math.mulDiv(r.idle1, r.shares, r.S) : 0;
                uint256 diff0 = r.reqIdle0 > exactIdle0 ? r.reqIdle0 - exactIdle0 : 0;
                uint256 diff1 = r.reqIdle1 > exactIdle1 ? r.reqIdle1 - exactIdle1 : 0;
                if (diff0 > 0 || diff1 > 0) {
                    if ((diff0 > 0 && exactIdle0 < 100) || (diff1 > 0 && exactIdle1 < 100)) return false;
                    uint256 excessIdleVal1X10k =
                        (diff0 > 0 ? quote0To1(diff0 * 10_000, r.sqrtPriceX96) : 0) + diff1 * 10_000;
                    if (excessIdleVal1X10k > baseVal1Pre) return false;
                }
            }
        }
        return true;
    }

    function computeReseedShares(ReseedShareReq memory r)
        public
        pure
        returns (bool ok, uint128 userLiq, uint256 shares)
    {
        if (r.existingDeadSupply == 0) {
            return (true, r.liq0, Math.mulDiv(uint256(r.liq0) - uint256(r.deadLiq), r.deadBacking, uint256(r.deadLiq)));
        }
        uint256 workVal1 = quote0To1(r.work0, r.seedSqrt) + r.work1;
        uint256 userVal1 = quote0To1(r.amount0Used, r.seedSqrt) + r.amount1Used;
        uint256 usedVal1 = quote0To1(r.used0, r.seedSqrt) + r.used1;
        uint256 uLiq = usedVal1 > 0 ? Math.mulDiv(r.liq0, userVal1, usedVal1) : 0;
        userLiq = uLiq > type(uint128).max ? type(uint128).max : uint128(uLiq);
        if (uLiq < uint256(r.deadLiq) * 100) return (false, userLiq, 0);

        (uint256 d0, uint256 d1) = getAmountsForLiquidity(r.seedSqrt, r.baseLower, r.baseUpper, r.deadLiq, false);
        uint256 deadVal1 = quote0To1(d0, r.seedSqrt) + d1;
        if (deadVal1 == 0) deadVal1 = 1;
        if (workVal1 >= deadVal1) {
            return (true, userLiq, Math.mulDiv(userVal1, r.deadBacking, workVal1));
        }
        uint256 shortfall = deadVal1 - workVal1;
        if (userVal1 <= shortfall) return (false, 0, 0);
        return (true, userLiq, Math.mulDiv(userVal1 - shortfall, r.deadBacking, deadVal1));
    }
}
