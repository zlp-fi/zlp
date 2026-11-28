// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BaseAddresses} from "../src/BaseAddresses.sol";
import {VaultRouter} from "../src/VaultRouter.sol";

/// @title SeedFlagshipsMainnet
/// @notice Optional canary seeding script for the 3 Flagship vaults on Base Mainnet after DeployBaseMainnet.
/// @dev Reads `./deployments/base-mainnet-8453.json`. Defaults to ~0.005 ETH on ETH/USDC, ~0.005 ETH on ETH/BTC,
///      and 10 USDC on BTC/USDC (override via SEED_ETH_WEI and SEED_USDC_RAW env vars).
contract SeedFlagshipsMainnet is Script {
    function run() external {
        require(block.chainid == 8453, "SeedFlagshipsMainnet: wrong chainId (expected Base 8453)");

        string memory json = vm.readFile("./deployments/base-mainnet-8453.json");
        address routerAddr = vm.parseJsonAddress(json, ".router");
        address ethUsdcCore = vm.parseJsonAddress(json, ".ethUsdcCore");
        address btcUsdcCore = vm.parseJsonAddress(json, ".btcUsdcCore");
        address ethBtcCore = vm.parseJsonAddress(json, ".ethBtcCore");

        uint256 ethPerVault = vm.envOr("SEED_ETH_WEI", uint256(0.005 ether));
        uint256 usdcForBtcVault = vm.envOr("SEED_USDC_RAW", uint256(10e6));

        VaultRouter router = VaultRouter(payable(routerAddr));

        vm.startBroadcast();
        (, address sender,) = vm.readCallers();

        if (ethPerVault > 0) {
            router.zapInETH{value: ethPerVault}(ethUsdcCore, true, 75, 1, sender);
            console2.log("Seeded Flagship ETH/USDC via zapInETH:", ethPerVault);

            router.zapInETH{value: ethPerVault}(ethBtcCore, true, 75, 1, sender);
            console2.log("Seeded Flagship ETH/BTC  via zapInETH:", ethPerVault);
        }

        if (usdcForBtcVault > 0 && IERC20(BaseAddresses.USDC).balanceOf(sender) >= usdcForBtcVault) {
            IERC20(BaseAddresses.USDC).approve(routerAddr, usdcForBtcVault);
            router.zapInSingleToken(btcUsdcCore, true, BaseAddresses.USDC, usdcForBtcVault, 75, 1, sender);
            console2.log("Seeded Flagship BTC/USDC via USDC zap:", usdcForBtcVault);
        } else {
            console2.log("Skipped BTC/USDC CLI seed (no USDC in deployer wallet; seed anytime via UI).");
        }

        vm.stopBroadcast();
    }
}
