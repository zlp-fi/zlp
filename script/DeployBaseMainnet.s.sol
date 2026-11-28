// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {BaseAddresses} from "../src/BaseAddresses.sol";
import {CoreVaultDeployer, AutoVaultDeployer} from "../src/Deployers.sol";
import {VaultFactory} from "../src/VaultFactory.sol";
import {VaultRouter} from "../src/VaultRouter.sol";
import {VaultLens} from "../src/VaultLens.sol";

/// @title DeployBaseMainnet
/// @notice Production Base Mainnet (Chain ID 8453) deployment script for AeroALM v1 (100% Immutable & Ownerless).
contract DeployBaseMainnet is Script {
    function run() external {
        require(block.chainid == 8453, "DeployBaseMainnet: wrong chainId (expected Base 8453)");

        vm.startBroadcast();

        CoreVaultDeployer coreDeployer = new CoreVaultDeployer();
        AutoVaultDeployer autoDeployer = new AutoVaultDeployer();

        VaultFactory factory = new VaultFactory(
            VaultFactory.FactoryInitParams({
                clFactory: BaseAddresses.CL_FACTORY,
                nft: BaseAddresses.NFT,
                gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
                aero: BaseAddresses.AERO,
                weth: BaseAddresses.WETH,
                usdc: BaseAddresses.USDC,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                aeroUsdcPool: BaseAddresses.POOL_AERO_USDC_CL100,
                sequencerUptimeFeed: BaseAddresses.SEQ_UPTIME_FEED,
                coreDeployer: address(coreDeployer),
                autoDeployer: address(autoDeployer),
                flagshipPoolEthUsdc: BaseAddresses.POOL_WETH_USDC_CL100,
                flagshipPoolBtcUsdc: BaseAddresses.POOL_USDC_CBBTC_CL100,
                flagshipPoolEthBtc: BaseAddresses.POOL_WETH_CBBTC_CL10,
                feeds: BaseAddresses.canonicalFeedsArray()
            })
        );

        VaultRouter router = new VaultRouter(address(factory), BaseAddresses.WETH, BaseAddresses.PERMIT2);
        VaultLens lens = new VaultLens();

        (address ethUsdcCore, address ethUsdcAuto) = factory.createVault(
            BaseAddresses.POOL_WETH_USDC_CL100, BaseAddresses.flagshipEthUsdcParams(), "AeroALM ETH/USDC", "almETH-USDC"
        );
        (address btcUsdcCore, address btcUsdcAuto) = factory.createVault(
            BaseAddresses.POOL_USDC_CBBTC_CL100, BaseAddresses.flagshipBtcUsdcParams(), "AeroALM BTC/USDC", "almBTC-USDC"
        );
        (address ethBtcCore, address ethBtcAuto) = factory.createVault(
            BaseAddresses.POOL_WETH_CBBTC_CL10, BaseAddresses.flagshipEthBtcParams(), "AeroALM ETH/BTC", "almETH-BTC"
        );

        vm.stopBroadcast();

        string memory obj = "deploy";
        vm.serializeString(obj, "defaultMode", "base-mainnet");
        vm.serializeUint(obj, "chainId", 8453);
        vm.serializeAddress(obj, "factory", address(factory));
        vm.serializeAddress(obj, "router", address(router));
        vm.serializeAddress(obj, "lens", address(lens));
        vm.serializeAddress(obj, "ethUsdcCore", ethUsdcCore);
        vm.serializeAddress(obj, "ethUsdcAuto", ethUsdcAuto);
        vm.serializeAddress(obj, "btcUsdcCore", btcUsdcCore);
        vm.serializeAddress(obj, "btcUsdcAuto", btcUsdcAuto);
        vm.serializeAddress(obj, "ethBtcCore", ethBtcCore);
        string memory finalJson = vm.serializeAddress(obj, "ethBtcAuto", ethBtcAuto);

        if (vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)) {
            vm.writeJson(finalJson, "./deployments/base-mainnet-8453.json");
            vm.writeJson(finalJson, "./web/src/config/deployments.json");
            console2.log("Saved Base Mainnet config to ./deployments/base-mainnet-8453.json & ./web/src/config/deployments.json");
        } else {
            console2.log("[DRY-RUN] Base Mainnet simulation succeeded (pass --broadcast to deploy & write config).");
        }

        console2.log("VaultFactory          :", address(factory));
        console2.log("VaultRouter           :", address(router));
        console2.log("VaultLens             :", address(lens));
        console2.log("Flagship ETH/USDC Core:", ethUsdcCore, "Auto:", ethUsdcAuto);
        console2.log("Flagship BTC/USDC Core:", btcUsdcCore, "Auto:", btcUsdcAuto);
        console2.log("Flagship ETH/BTC  Core:", ethBtcCore, "Auto:", ethBtcAuto);
    }
}
