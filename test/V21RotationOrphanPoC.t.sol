// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ICLPool, ICLSwapCallback} from "../src/interfaces/IAeroCL.sol";
import {IAggregatorV3} from "../src/interfaces/IExternalInfra.sol";
import {BaseAddresses} from "../src/BaseAddresses.sol";
import {StrategyMathLib} from "../src/libraries/StrategyMathLib.sol";
import {UsdcMetaVault} from "../src/UsdcMetaVault.sol";
import {UsdcMetaVaultForkTest} from "./UsdcMetaVaultFork.t.sol";

contract PoolPusher is ICLSwapCallback {
    function pushToSqrt(address pool, uint160 targetSqrt) external {
        (uint160 cur,,,,,) = ICLPool(pool).slot0();
        bool zeroForOne = targetSqrt < cur;
        ICLPool(pool).swap(address(this), zeroForOne, type(int128).max, targetSqrt, "");
    }

    function uniswapV3SwapCallback(int256 a0, int256 a1, bytes calldata) external override {
        if (a0 > 0) IERC20(ICLPool(msg.sender).token0()).transfer(msg.sender, uint256(a0));
        if (a1 > 0) IERC20(ICLPool(msg.sender).token1()).transfer(msg.sender, uint256(a1));
    }
}

/// @notice Regression suite for H-01 (v2.1 audit): verifies that `UsdcMetaVault.rotate()` is strictly all-or-nothing
///         and CANNOT leave leftover tokens orphaned outside share accounting via target-pool push, source-pool push,
///         or low-gas EIP-150 subcall starvation.
contract V21RotationOrphanPoC is UsdcMetaVaultForkTest {
    PoolPusher internal pusher;

    function _prep() internal {
        pusher = new PoolPusher();
        deal(BaseAddresses.WETH, address(pusher), 100_000 ether);
        deal(BaseAddresses.USDC, address(pusher), 500_000_000e6);

        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 20_000e6);
        meta.depositUsdc(20_000e6, 0, alice);
        vm.stopPrank();

        _advance(100, 910);
        _mockGaugeBoost(ethUsdcCl50Core, 2e18);
    }

    function _heldUsdX18() internal view returns (uint256) {
        (, int256 ethAns,,,) = IAggregatorV3(BaseAddresses.FEED_ETH_USD).latestRoundData();
        uint256 w = IERC20(BaseAddresses.WETH).balanceOf(address(meta));
        uint256 u = IERC20(BaseAddresses.USDC).balanceOf(address(meta));
        return (w * uint256(ethAns)) / 1e8 + u * 1e12;
    }

    function test_Control_TwinRotationNoPush() public {
        _prep();
        uint256 tvlBefore = meta.totalValueUsdX18();
        meta.rotate(1);
        uint256 tvlAfter = meta.totalValueUsdX18();
        uint256 held = _heldUsdX18();

        assertEq(meta.activeIndex(), 1, "Control rotation succeeds");
        assertApproxEqRel(tvlAfter, tvlBefore, 0.0015e18);
        assertLe(held, (tvlAfter * 5) / 10_000, "Residual dust strictly <= 5 bps");
    }

    function test_BlocksTargetAndSourcePoolPushAttacks() public {
        _prep();
        address targetPool = BaseAddresses.POOL_WETH_USDC_CL50;
        address sourcePool = BaseAddresses.POOL_WETH_USDC_CL100;
        (, int24 tgtTick0,,,,) = ICLPool(targetPool).slot0();
        (, int24 srcTick0,,,,) = ICLPool(sourcePool).slot0();

        int24[4] memory pushes = [int24(40), int24(60), int24(150), int24(-150)];
        for (uint256 i = 0; i < pushes.length; ++i) {
            uint256 snap = vm.snapshotState();
            pusher.pushToSqrt(targetPool, StrategyMathLib.getSqrtRatioAtTick(tgtTick0 + pushes[i]));
            vm.expectRevert();
            meta.rotate(1);
            vm.revertToState(snap);
        }

        // Source-pool push (+60 ticks) must ALSO revert
        uint256 snapSrc = vm.snapshotState();
        pusher.pushToSqrt(sourcePool, StrategyMathLib.getSqrtRatioAtTick(srcTick0 + 60));
        vm.expectRevert();
        meta.rotate(1);
        vm.revertToState(snapSrc);
    }

    function test_BlocksLowGasOrphanAcrossAllGasLimits() public {
        _prep();
        bool sawSuccess = false;
        for (uint256 g = 500_000; g <= 10_500_000; g += 250_000) {
            uint256 snap = vm.snapshotState();
            (bool ok,) = address(meta).call{gas: g}(abi.encodeWithSelector(UsdcMetaVault.rotate.selector, uint8(1)));
            if (ok) {
                uint256 tvlAfter = meta.totalValueUsdX18();
                assertLe(_heldUsdX18(), (tvlAfter * 5) / 10_000, "H-01 regression: rotation left > 5 bps orphaned");
                sawSuccess = true;
            }
            vm.revertToState(snap);
        }
        assertTrue(sawSuccess, "Full-gas rotation succeeds cleanly");
    }
}
