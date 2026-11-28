// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {StrategyMathLib} from "../src/libraries/StrategyMathLib.sol";
import {OracleGuardLib} from "../src/libraries/OracleGuardLib.sol";

contract StrategyMathTest is Test {
    function test_TickSqrtRoundtripAcrossFullRange() public pure {
        int24[11] memory ticks = [
            int24(-887272),
            int24(-500000),
            int24(-200150),
            int24(-69080),
            int24(-1),
            int24(0),
            int24(1),
            int24(45000),
            int24(200150),
            int24(500000),
            int24(887271)
        ];
        for (uint256 i = 0; i < ticks.length; ++i) {
            uint160 sqrtP = StrategyMathLib.getSqrtRatioAtTick(ticks[i]);
            int24 recovered = StrategyMathLib.getTickAtSqrtRatio(sqrtP);
            assertEq(recovered, ticks[i], "tick roundtrip mismatch");
        }
    }

    function testFuzz_FloorDivAndLimitRangeNegativeSafe(int24 postSwapTick, uint8 tsIdx, bool excess0) public pure {
        int24[5] memory spacings = [int24(1), int24(10), int24(50), int24(100), int24(200)];
        int24 ts = spacings[tsIdx % 5];
        postSwapTick = int24(bound(postSwapTick, -880000, 880000));

        (int24 limLower, int24 limUpper) = StrategyMathLib.computeLimitRange(postSwapTick, ts, excess0);
        assertEq(limUpper - limLower, ts, "limit width must equal tickSpacing");
        assertEq(limLower % ts, 0, "limitLower must align to tickSpacing");
        assertEq(limUpper % ts, 0, "limitUpper must align to tickSpacing");

        if (excess0) {
            // Strictly single-sided token0: postSwapTick < limLower
            assertLt(postSwapTick, limLower, "excess0 must place limit strictly above postSwapTick");
        } else {
            // Strictly single-sided token1: postSwapTick >= limUpper
            assertGe(postSwapTick, limUpper, "excess1 must place limit at or below postSwapTick");
        }
    }

    function test_LowDecimalDeadLiquidityUsdcCbBtc() public pure {
        // USDC (6 dec) / cbBTC (8 dec) around $90,000 BTC -> 1 USDC ~ 1111 sats -> tick ~ 70,130
        int24 baseLower = 69800;
        int24 baseUpper = 70400;
        uint128 deadLiq = StrategyMathLib.computeDeadLiquidity(baseLower, baseUpper);
        assertGe(deadLiq, 1000);

        uint160 sqrtLow = StrategyMathLib.getSqrtRatioAtTick(baseLower);
        uint160 sqrtUp = StrategyMathLib.getSqrtRatioAtTick(baseUpper);

        // Out-of-range below -> 100% token0 (USDC)
        (uint256 amt0Below, uint256 amt1Below) =
            StrategyMathLib.getAmountsForLiquidity(sqrtLow, baseLower, baseUpper, deadLiq, false);
        assertGe(amt0Below, 1000, "below-range burn(deadLiq) must yield >= 1000 raw USDC units");
        assertEq(amt1Below, 0);

        // Out-of-range above -> 100% token1 (cbBTC)
        (uint256 amt0Above, uint256 amt1Above) =
            StrategyMathLib.getAmountsForLiquidity(sqrtUp, baseLower, baseUpper, deadLiq, false);
        assertEq(amt0Above, 0);
        assertGe(amt1Above, 1000, "above-range burn(deadLiq) must yield >= 1000 satoshis");
    }

    function test_NormalizedSqrtPriceX96ExtremeDecimals() public pure {
        // WETH (18 dec, $3,000) / USDC (6 dec, $1) -> raw1 / raw0 = 3000 * 10^6 / 10^18 = 3e-9
        uint256 pEthX18 = 3000e18;
        uint256 pUsdcX18 = 1e18;
        uint256 num = pEthX18 * 1e6;
        uint256 den = pUsdcX18 * 1e18;

        uint160 sqrtP = OracleGuardLib.computeNormalizedSqrtPriceX96(num, den);
        int24 tick = StrategyMathLib.getTickAtSqrtRatio(sqrtP);
        // ln(3e-9) / ln(1.0001) = -19.6246535 / 0.000099995 = -196256.35
        assertApproxEqAbs(tick, -196256, 1);
        assertApproxEqAbs(StrategyMathLib.quote0To1(1e18, sqrtP), 3000e6, 1);

        // USDC (6 dec, $1) / cbBTC (8 dec, $90,000) -> raw1 / raw0 = (1 * 10^8) / (90000 * 10^6) = 1 / 900 ~ 0.001111
        uint256 pBtcX18 = 90_000e18;
        uint256 num2 = pUsdcX18 * 1e8;
        uint256 den2 = pBtcX18 * 1e6;
        uint160 sqrtP2 = OracleGuardLib.computeNormalizedSqrtPriceX96(num2, den2);
        int24 tick2 = StrategyMathLib.getTickAtSqrtRatio(sqrtP2);
        // ln(1/900) / ln(1.0001) = -68027.35
        assertApproxEqAbs(tick2, -68027, 1);
        assertApproxEqAbs(StrategyMathLib.quote1To0(1e8, sqrtP2), 90_000e6, 2);
    }
}
