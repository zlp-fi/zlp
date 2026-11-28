// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ICLPool} from "../src/interfaces/IAeroCL.sol";
import {StrategyMathLib} from "../src/libraries/StrategyMathLib.sol";
import {BaseAddresses} from "../src/BaseAddresses.sol";
import {UsdcMetaVaultForkTest} from "./UsdcMetaVaultFork.t.sol";

/// @notice Regression suite for M-01 (v2.2 final review): verifies that twin rotations (`CL100 <-> CL50`) convert
///         both AERO-derived WETH (on BTC twin hops) and donated off-pair tokens (on ETH twin hops) cleanly into
///         target-vault shares without tripping `OrphanedRotationAssets`.
contract V22DonationGriefPoC is UsdcMetaVaultForkTest {
    function _prepTwin() internal {
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 20_000e6);
        meta.depositUsdc(20_000e6, 0, alice);
        vm.stopPrank();
        _advance(100, 910);
        _mockGaugeBoost(ethUsdcCl50Core, 2e18);
    }

    function test_OffPairDonationAbsorbedOnTwinRotation() public {
        _prepTwin();
        // ~0.0003 cbBTC (~$25-30): > 5 bps of a $20k vault donated directly to MetaVault
        deal(BaseAddresses.CBBTC, attacker, 30_000);
        vm.prank(attacker);
        IERC20(BaseAddresses.CBBTC).transfer(address(meta), 30_000);

        uint256 tvlBefore = meta.totalValueUsdX18();
        meta.rotate(1);

        assertEq(meta.activeIndex(), 1, "ETH twin rotation succeeds despite off-pair cbBTC donation");
        assertEq(IERC20(BaseAddresses.CBBTC).balanceOf(address(meta)), 0, "Donated cbBTC bridged & absorbed");
        assertGt(meta.totalValueUsdX18(), tvlBefore, "Donated cbBTC accrued to shareholders");
    }

    function _toBtcCl50() internal {
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 1e6);
        router.zapInSingleToken(btcUsdcCl100Core, false, BaseAddresses.USDC, 1e6, 35, 1, alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 2_000e6);
        meta.depositUsdc(2_000e6, 1_980e18, alice);
        vm.stopPrank();
        _advance(100, 910);
        _mockGaugeBoost(ethUsdcCl50Core, 2e18);
        meta.rotate(1);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        _advance(43_250, 86_450); // v3 24h cross-asset anti-churn cooldown
        trader.generatePoolVolume(BaseAddresses.POOL_WETH_USDC_CL50, 1, 0.01 ether, 18e6);
        trader.generatePoolVolume(BaseAddresses.POOL_USDC_CBBTC_CL50, 1, 100e6, 0.0015e8);
        _mockGaugeBoost(btcUsdcCl50Core, 5e18);
        meta.rotate(3);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());
        require(meta.activeIndex() == 3, "setup: not in BTC CL50");
    }

    function _btcTwinSpike() internal {
        _advance(200, 1000);
        trader.generatePoolVolume(BaseAddresses.POOL_USDC_CBBTC_CL100, 1, 100e6, 0.0015e8);
        _mockGaugeBoost(btcUsdcCl100Core, 5e18);
    }

    function test_BtcTwinRotationControl() public {
        _toBtcCl50();
        _btcTwinSpike();
        meta.rotate(2);
        assertEq(meta.activeIndex(), 2, "BTC twin control rotation succeeds");
    }

    function test_BtcTwinRotationWithAccruedAeroSucceeds() public {
        _toBtcCl50();
        _btcTwinSpike();
        // ~20 AERO (~$8.68, > 5 bps of $2k vault) sitting on MetaVault at BTC twin rotation time
        deal(BaseAddresses.AERO, address(meta), 20e18);
        meta.rotate(2);

        assertEq(meta.activeIndex(), 2, "BTC twin rotation with accrued AERO succeeds");
        assertLt(IERC20(BaseAddresses.WETH).balanceOf(address(meta)), 5e12, "AERO-derived WETH bridged into BTC shares");
        assertGt(meta.lockedProfitCoreShares(), 0, "Compounded AERO profit locked over 6h");
    }
}
