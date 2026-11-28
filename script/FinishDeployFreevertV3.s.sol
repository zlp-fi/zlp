// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {BaseAddresses} from "../src/BaseAddresses.sol";
import {IWETH9} from "../src/interfaces/IExternalInfra.sol";
import {VaultRouter} from "../src/VaultRouter.sol";
import {UsdcMetaVault} from "../src/UsdcMetaVault.sol";
import {EthBtcMetaVault} from "../src/EthBtcMetaVault.sol";
import {FreevertSeedSwapHelper} from "./DeployFreevertV3Mainnet.s.sol";

/// @title FinishDeployFreevertV3
/// @notice Completes txs 31..42 of Freevert v3 Base Mainnet deployment after `tx 31` (`swapEthForUsdc`) hit
///         `DynamicSwapFeeHook`'s `IG` (insufficient gas for cold `CLPoolTape` write) on initial broadcast.
///         Reuses the already-confirmed `VaultFactory`, `VaultRouter`, `VaultLens`, all 9 CoreVaults/AutoVaults,
///         and `FreevertSeedSwapHelper` from `deployments/base-mainnet-v3-8453.json`.
contract FinishDeployFreevertV3 is Script {
    address internal constant SEED_SWAP_HELPER = 0xd95fEd10406E081cD70341185043b9C4D49946E6;

    function run() external {
        require(block.chainid == 8453, "FinishDeployFreevertV3: wrong chainId");

        string memory raw = vm.readFile("./deployments/base-mainnet-v3-8453.json");
        uint256 deployBlock = vm.parseJsonUint(raw, ".deployBlock");
        address factory = vm.parseJsonAddress(raw, ".factory");
        address routerAddr = vm.parseJsonAddress(raw, ".router");
        address lens = vm.parseJsonAddress(raw, ".lens");
        address ethUsdcCore = vm.parseJsonAddress(raw, ".ethUsdcCore");
        address ethUsdcAuto = vm.parseJsonAddress(raw, ".ethUsdcAuto");
        address ethUsdcCl50Core = vm.parseJsonAddress(raw, ".ethUsdcCl50Core");
        address ethUsdcCl50Auto = vm.parseJsonAddress(raw, ".ethUsdcCl50Auto");
        address btcUsdcCore = vm.parseJsonAddress(raw, ".btcUsdcCore");
        address btcUsdcAuto = vm.parseJsonAddress(raw, ".btcUsdcAuto");
        address btcUsdcCl50Core = vm.parseJsonAddress(raw, ".btcUsdcCl50Core");
        address btcUsdcCl50Auto = vm.parseJsonAddress(raw, ".btcUsdcCl50Auto");
        address btcUsdcCl50WideCore = vm.parseJsonAddress(raw, ".btcUsdcCl50WideCore");
        address btcUsdcCl50WideAuto = vm.parseJsonAddress(raw, ".btcUsdcCl50WideAuto");
        address ethBtcCl1Core = vm.parseJsonAddress(raw, ".ethBtcCl1Core");
        address ethBtcCl1Auto = vm.parseJsonAddress(raw, ".ethBtcCl1Auto");
        address ethBtcCl10Core = vm.parseJsonAddress(raw, ".ethBtcCl10Core");
        address ethBtcCl10Auto = vm.parseJsonAddress(raw, ".ethBtcCl10Auto");
        address ethBtcCl1WideCore = vm.parseJsonAddress(raw, ".ethBtcCl1WideCore");
        address ethBtcCl1WideAuto = vm.parseJsonAddress(raw, ".ethBtcCl1WideAuto");
        address ethBtcCl10WideCore = vm.parseJsonAddress(raw, ".ethBtcCl10WideCore");
        address ethBtcCl10WideAuto = vm.parseJsonAddress(raw, ".ethBtcCl10WideAuto");

        VaultRouter router = VaultRouter(payable(routerAddr));
        uint256 metaBlock = block.number;

        vm.startBroadcast();
        (, address sender,) = vm.readCallers();

        // 1. Swap 0.012 ETH -> USDC via already-deployed FreevertSeedSwapHelper (with >=1.8x gas multiplier for cold tape)
        uint256 usdcBought = FreevertSeedSwapHelper(SEED_SWAP_HELPER).swapEthForUsdc{value: 0.012 ether}(
            sender, 12_000_000
        );
        uint256 totalUsdc = IERC20(BaseAddresses.USDC).balanceOf(sender);
        require(totalUsdc >= 12_000_000, "Insufficient USDC from swap helper");

        // 2. Warm-seed the 3 BTC/USDC CoreVaults ($2 CL100, $2 CL50, $3 CL50 Wide)
        IERC20(BaseAddresses.USDC).approve(routerAddr, 7_000_000);
        router.zapInSingleToken(btcUsdcCore, false, BaseAddresses.USDC, 2_000_000, 60, 1, sender);
        router.zapInSingleToken(btcUsdcCl50Core, false, BaseAddresses.USDC, 2_000_000, 60, 1, sender);
        router.zapInSingleToken(btcUsdcCl50WideCore, false, BaseAddresses.USDC, 3_000_000, 60, 1, sender);

        // 3. Deploy & Warm-Seed 5-Slot UsdcMetaVault (`fvMETA-USDC`)
        address[5] memory candidateCoreVaults =
            [ethUsdcCore, ethUsdcCl50Core, btcUsdcCore, btcUsdcCl50Core, btcUsdcCl50WideCore];
        UsdcMetaVault metaVault = new UsdcMetaVault(
            UsdcMetaVault.InitParams({
                factory: factory,
                router: routerAddr,
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                bridgeWethCbBtc: BaseAddresses.POOL_WETH_CBBTC_CL1,
                bridgeWethCbBtcAlt: BaseAddresses.POOL_WETH_CBBTC_CL10,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: candidateCoreVaults,
                initialActiveIndex: 3
            })
        );
        uint256 remUsdc = IERC20(BaseAddresses.USDC).balanceOf(sender);
        uint256 metaSeedUsdc = remUsdc > 5_000_000 ? 5_000_000 : remUsdc;
        IERC20(BaseAddresses.USDC).approve(address(metaVault), metaSeedUsdc);
        metaVault.depositUsdc(metaSeedUsdc, (metaSeedUsdc * 1e12 * 9_700) / 10_000, sender);

        // 4. Deploy & Warm-Seed 4-Slot EthBtcMetaVault (`fvMETA-ETHBTC`)
        address[4] memory ethBtcCandidates = [ethBtcCl1Core, ethBtcCl10Core, ethBtcCl1WideCore, ethBtcCl10WideCore];
        EthBtcMetaVault ethBtcMetaVault = new EthBtcMetaVault(
            EthBtcMetaVault.InitParams({
                factory: factory,
                router: routerAddr,
                usdc: BaseAddresses.USDC,
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                bridgeWethCbBtc: BaseAddresses.POOL_WETH_CBBTC_CL1,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: ethBtcCandidates,
                initialActiveIndex: 0
            })
        );
        uint256 ethBtcSeedWeth = 0.003 ether;
        IWETH9(BaseAddresses.WETH).deposit{value: ethBtcSeedWeth}();
        IERC20(BaseAddresses.WETH).approve(address(ethBtcMetaVault), ethBtcSeedWeth);
        ethBtcMetaVault.depositWeth(ethBtcSeedWeth, 2e18, sender);

        vm.stopBroadcast();

        console2.log("Finished Freevert v3! UsdcBought:", usdcBought, "MetaSeedUsdc:", metaSeedUsdc);
        console2.log("UsdcMetaVault  :", address(metaVault));
        console2.log("EthBtcMetaVault:", address(ethBtcMetaVault));

        string memory obj = "deployV3";
        vm.serializeString(obj, "protocolVersion", "v3-freevert");
        vm.serializeString(obj, "defaultMode", "base-mainnet");
        vm.serializeUint(obj, "chainId", 8453);
        vm.serializeUint(obj, "deployBlock", deployBlock);
        vm.serializeUint(obj, "metaDeployBlock", metaBlock);
        vm.serializeAddress(obj, "factory", factory);
        vm.serializeAddress(obj, "router", routerAddr);
        vm.serializeAddress(obj, "lens", lens);
        vm.serializeAddress(obj, "usdcMetaVault", address(metaVault));
        vm.serializeAddress(obj, "ethBtcMetaVault", address(ethBtcMetaVault));
        vm.serializeAddress(obj, "ethUsdcCore", ethUsdcCore);
        vm.serializeAddress(obj, "ethUsdcAuto", ethUsdcAuto);
        vm.serializeAddress(obj, "ethUsdcCl50Core", ethUsdcCl50Core);
        vm.serializeAddress(obj, "ethUsdcCl50Auto", ethUsdcCl50Auto);
        vm.serializeAddress(obj, "btcUsdcCore", btcUsdcCore);
        vm.serializeAddress(obj, "btcUsdcAuto", btcUsdcAuto);
        vm.serializeAddress(obj, "btcUsdcCl50Core", btcUsdcCl50Core);
        vm.serializeAddress(obj, "btcUsdcCl50Auto", btcUsdcCl50Auto);
        vm.serializeAddress(obj, "btcUsdcCl50WideCore", btcUsdcCl50WideCore);
        vm.serializeAddress(obj, "btcUsdcCl50WideAuto", btcUsdcCl50WideAuto);
        vm.serializeAddress(obj, "ethBtcCl1Core", ethBtcCl1Core);
        vm.serializeAddress(obj, "ethBtcCl1Auto", ethBtcCl1Auto);
        vm.serializeAddress(obj, "ethBtcCl10Core", ethBtcCl10Core);
        vm.serializeAddress(obj, "ethBtcCl10Auto", ethBtcCl10Auto);
        vm.serializeAddress(obj, "ethBtcCl1WideCore", ethBtcCl1WideCore);
        vm.serializeAddress(obj, "ethBtcCl1WideAuto", ethBtcCl1WideAuto);
        vm.serializeAddress(obj, "ethBtcCl10WideCore", ethBtcCl10WideCore);
        string memory finalJson = vm.serializeAddress(obj, "ethBtcCl10WideAuto", ethBtcCl10WideAuto);

        if (vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)) {
            vm.writeJson(finalJson, "./deployments/base-mainnet-v3-8453.json");
            console2.log("Updated Base Mainnet Freevert v3 manifest cleanly.");
        }
    }
}
