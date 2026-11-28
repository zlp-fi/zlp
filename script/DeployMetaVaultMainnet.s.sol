// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {BaseAddresses} from "../src/BaseAddresses.sol";
import {ICoreVault, IVaultFactory} from "../src/interfaces/IAeroALM.sol";
import {VaultRouter} from "../src/VaultRouter.sol";
import {UsdcMetaVault} from "../src/UsdcMetaVault.sol";

/// @title DeployMetaVaultMainnet
/// @notice Deploys the 2 CL50 Twin Vaults (`ETH/USDC CL50` & `BTC/USDC CL50`) via live `VaultFactory`,
///         seeds `ETH/USDC CL50`, deploys `UsdcMetaVault` (`almMETA-USDC`), seeds canary `USDC`,
///         and writes updated deployment manifests.
contract DeployMetaVaultMainnet is Script {
    function run() external {
        require(block.chainid == 8453, "DeployMetaVaultMainnet: wrong chainId (expected Base 8453)");

        string memory existing = vm.readFile("./deployments/base-mainnet-8453.json");
        address factoryAddr = vm.parseJsonAddress(existing, ".factory");
        address routerAddr = vm.parseJsonAddress(existing, ".router");
        address lensAddr = vm.parseJsonAddress(existing, ".lens");
        uint256 deployBlock = vm.parseJsonUint(existing, ".deployBlock");

        address ethUsdcCl100Core = vm.parseJsonAddress(existing, ".ethUsdcCore");
        address ethUsdcCl100Auto = vm.parseJsonAddress(existing, ".ethUsdcAuto");
        address btcUsdcCl100Core = vm.parseJsonAddress(existing, ".btcUsdcCore");
        address btcUsdcCl100Auto = vm.parseJsonAddress(existing, ".btcUsdcAuto");
        address ethBtcCl10Core = vm.parseJsonAddress(existing, ".ethBtcCore");
        address ethBtcCl10Auto = vm.parseJsonAddress(existing, ".ethBtcAuto");

        IVaultFactory factory = IVaultFactory(factoryAddr);
        VaultRouter router = VaultRouter(payable(routerAddr));

        vm.startBroadcast();
        (, address sender,) = vm.readCallers();

        // 1. Deploy ETH/USDC CL50 Twin Vault (idempotent check)
        (address ethUsdcCl50Core, address ethUsdcCl50Auto) = _findVaultForPool(factory, BaseAddresses.POOL_WETH_USDC_CL50);
        if (ethUsdcCl50Core == address(0)) {
            (ethUsdcCl50Core, ethUsdcCl50Auto) = factory.createVault(
                BaseAddresses.POOL_WETH_USDC_CL50,
                BaseAddresses.flagshipEthUsdcParams(),
                "AeroALM ETH/USDC CL50",
                "almETH-USDC-50"
            );
        }

        // 2. Deploy BTC/USDC CL50 Twin Vault (idempotent check)
        (address btcUsdcCl50Core, address btcUsdcCl50Auto) = _findVaultForPool(factory, BaseAddresses.POOL_USDC_CBBTC_CL50);
        if (btcUsdcCl50Core == address(0)) {
            (btcUsdcCl50Core, btcUsdcCl50Auto) = factory.createVault(
                BaseAddresses.POOL_USDC_CBBTC_CL50,
                BaseAddresses.flagshipBtcUsdcParams(),
                "AeroALM BTC/USDC CL50",
                "almBTC-USDC-50"
            );
        }

        // 3. Seed ETH/USDC CL50 if unseeded (~$1.10 via 0.0006 ETH) so both ETH/USDC twins are active immediately
        if (ICoreVault(ethUsdcCl50Core).totalSupply() == 0) {
            router.zapInETH{value: 0.0006 ether}(ethUsdcCl50Core, false, 75, 1, sender);
            console2.log("Seeded ETH/USDC CL50 CoreVault via 0.0006 ETH zap");
        }

        (address btcUsdcCl50WideCore,) = factory.createVault(
            BaseAddresses.POOL_USDC_CBBTC_CL50,
            BaseAddresses.wideBtcUsdcBunkerParams(),
            "Freevert BTC/USDC CL50 Wide",
            "fvBTC-USDC-50W"
        );

        // 4. Deploy Immutable UsdcMetaVault across all 5 USDC-cushioned candidate CoreVaults
        address[5] memory candidateCoreVaults = [
            ethUsdcCl100Core,
            ethUsdcCl50Core,
            btcUsdcCl100Core,
            btcUsdcCl50Core,
            btcUsdcCl50WideCore
        ];

        UsdcMetaVault metaVault = new UsdcMetaVault(
            UsdcMetaVault.InitParams({
                factory: factoryAddr,
                router: routerAddr,
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                bridgeWethCbBtc: BaseAddresses.POOL_WETH_CBBTC_CL1,
                bridgeWethCbBtcAlt: BaseAddresses.POOL_WETH_CBBTC_CL10,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: candidateCoreVaults,
                initialActiveIndex: 1 // Start in ETH/USDC CL50 (highest live 15m APR)
            })
        );

        // 5. Seed UsdcMetaVault canary position with $0.45 USDC so share price ($1.0000) & dead shares are locked
        uint256 usdcBal = IERC20(BaseAddresses.USDC).balanceOf(sender);
        uint256 seedUsdc = usdcBal >= 450_000 ? 450_000 : (usdcBal >= 150_000 ? usdcBal : 0);
        if (seedUsdc >= 150_000) {
            IERC20(BaseAddresses.USDC).approve(address(metaVault), seedUsdc);
            uint256 minMetaOut = (seedUsdc * 1e12 * 9_500) / 10_000;
            uint256 minted = metaVault.depositUsdc(seedUsdc, minMetaOut, sender);
            console2.log("Seeded UsdcMetaVault with USDC raw:", seedUsdc, "-> almMETA-USDC shares:", minted);
        }

        vm.stopBroadcast();

        string memory obj = "deployMeta";
        vm.serializeString(obj, "defaultMode", "base-mainnet");
        vm.serializeUint(obj, "chainId", 8453);
        vm.serializeUint(obj, "deployBlock", deployBlock);
        vm.serializeUint(obj, "metaDeployBlock", block.number);
        vm.serializeAddress(obj, "factory", factoryAddr);
        vm.serializeAddress(obj, "router", routerAddr);
        vm.serializeAddress(obj, "lens", lensAddr);
        vm.serializeAddress(obj, "usdcMetaVault", address(metaVault));
        vm.serializeAddress(obj, "ethUsdcCore", ethUsdcCl100Core);
        vm.serializeAddress(obj, "ethUsdcAuto", ethUsdcCl100Auto);
        vm.serializeAddress(obj, "ethUsdcCl50Core", ethUsdcCl50Core);
        vm.serializeAddress(obj, "ethUsdcCl50Auto", ethUsdcCl50Auto);
        vm.serializeAddress(obj, "btcUsdcCore", btcUsdcCl100Core);
        vm.serializeAddress(obj, "btcUsdcAuto", btcUsdcCl100Auto);
        vm.serializeAddress(obj, "btcUsdcCl50Core", btcUsdcCl50Core);
        vm.serializeAddress(obj, "btcUsdcCl50Auto", btcUsdcCl50Auto);
        vm.serializeAddress(obj, "ethBtcCore", ethBtcCl10Core);
        string memory finalJson = vm.serializeAddress(obj, "ethBtcAuto", ethBtcCl10Auto);

        if (vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)) {
            vm.writeJson(finalJson, "./deployments/base-mainnet-8453.json");
            vm.writeJson(finalJson, "./web/src/config/deployments.json");
            console2.log("Updated ./deployments/base-mainnet-8453.json & ./web/src/config/deployments.json");
        } else {
            console2.log("[DRY-RUN] Simulation succeeded! Pass --broadcast to deploy to Base Mainnet.");
        }

        console2.log("ETH/USDC CL50 Core :", ethUsdcCl50Core, "Auto:", ethUsdcCl50Auto);
        console2.log("BTC/USDC CL50 Core :", btcUsdcCl50Core, "Auto:", btcUsdcCl50Auto);
        console2.log("UsdcMetaVault      :", address(metaVault));
    }

    function _findVaultForPool(IVaultFactory factory, address pool)
        internal
        view
        returns (address coreVault, address autoVault)
    {
        uint256 len = factory.allVaultsLength();
        for (uint256 i = 0; i < len; ++i) {
            IVaultFactory.VaultRecord memory r = factory.getVaultRecord(i);
            if (r.pool == pool) {
                return (r.coreVault, r.autoVault);
            }
        }
    }
}
