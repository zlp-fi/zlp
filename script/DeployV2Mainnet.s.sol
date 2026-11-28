// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {BaseAddresses} from "../src/BaseAddresses.sol";
import {ICLPool, ICLSwapCallback} from "../src/interfaces/IAeroCL.sol";
import {IWETH9} from "../src/interfaces/IExternalInfra.sol";
import {StrategyMathLib} from "../src/libraries/StrategyMathLib.sol";
import {CoreVaultDeployer, AutoVaultDeployer} from "../src/Deployers.sol";
import {VaultFactory} from "../src/VaultFactory.sol";
import {VaultRouter} from "../src/VaultRouter.sol";
import {VaultLens} from "../src/VaultLens.sol";
import {UsdcMetaVault} from "../src/UsdcMetaVault.sol";

contract SeedSwapHelper is ICLSwapCallback {
    function swapEthForUsdc(address receiver) external payable returns (uint256 usdcOut) {
        IWETH9(BaseAddresses.WETH).deposit{value: msg.value}();
        address pool = BaseAddresses.POOL_WETH_USDC_CL50;
        bool zeroForOne = ICLPool(pool).token0() == BaseAddresses.WETH;
        uint160 limit = zeroForOne ? StrategyMathLib.MIN_SQRT_RATIO + 1 : StrategyMathLib.MAX_SQRT_RATIO - 1;
        uint256 beforeBal = IERC20(BaseAddresses.USDC).balanceOf(address(this));
        ICLPool(pool).swap(address(this), zeroForOne, int256(msg.value), limit, "");
        usdcOut = IERC20(BaseAddresses.USDC).balanceOf(address(this)) - beforeBal;
        IERC20(BaseAddresses.USDC).transfer(receiver, usdcOut);
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external override {
        if (amount0Delta > 0) IERC20(ICLPool(msg.sender).token0()).transfer(msg.sender, uint256(amount0Delta));
        if (amount1Delta > 0) IERC20(ICLPool(msg.sender).token1()).transfer(msg.sender, uint256(amount1Delta));
    }
}

/// @title DeployV2Mainnet
/// @notice Deploys & warm-seeds the security-hardened AeroALM v2 protocol + 4-Pool USDC-Cushioned UsdcMetaVault on Base Mainnet (8453).
contract DeployV2Mainnet is Script {
    function run() external {
        require(block.chainid == 8453, "DeployV2Mainnet: wrong chainId (expected Base 8453)");

        uint256 startBlock = block.number;
        vm.startBroadcast();
        (, address sender,) = vm.readCallers();

        // 1. Deploy v2 Core Infrastructure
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

        // 2. Create all 5 v2 Automated LP Vaults
        (address ethUsdcCore, address ethUsdcAuto) = factory.createVault(
            BaseAddresses.POOL_WETH_USDC_CL100, BaseAddresses.flagshipEthUsdcParams(), "AeroALM v2 ETH/USDC", "almV2-ETH-USDC"
        );
        (address ethUsdcCl50Core, address ethUsdcCl50Auto) = factory.createVault(
            BaseAddresses.POOL_WETH_USDC_CL50, BaseAddresses.flagshipEthUsdcParams(), "AeroALM v2 ETH/USDC CL50", "almV2-ETH-USDC-50"
        );
        (address btcUsdcCore, address btcUsdcAuto) = factory.createVault(
            BaseAddresses.POOL_USDC_CBBTC_CL100, BaseAddresses.flagshipBtcUsdcParams(), "AeroALM v2 BTC/USDC", "almV2-BTC-USDC"
        );
        (address btcUsdcCl50Core, address btcUsdcCl50Auto) = factory.createVault(
            BaseAddresses.POOL_USDC_CBBTC_CL50, BaseAddresses.flagshipBtcUsdcParams(), "AeroALM v2 BTC/USDC CL50", "almV2-BTC-USDC-50"
        );
        (address ethBtcCore, address ethBtcAuto) = factory.createVault(
            BaseAddresses.POOL_WETH_CBBTC_CL10, BaseAddresses.flagshipEthBtcParams(), "AeroALM v2 ETH/BTC", "almV2-ETH-BTC"
        );

        // 3. Warm-seed all 5 v2 CoreVaults (~$0.40-$0.50 each) so zero vaults ever pay genesis seed friction later
        router.zapInETH{value: 0.00025 ether}(ethUsdcCore, true, 35, 1, sender);
        router.zapInETH{value: 0.00025 ether}(ethUsdcCl50Core, false, 35, 1, sender);
        router.zapInETH{value: 0.00025 ether}(ethBtcCore, true, 35, 1, sender);

        SeedSwapHelper swapHelper = new SeedSwapHelper();
        uint256 usdcBought = swapHelper.swapEthForUsdc{value: 0.0008 ether}(sender);
        uint256 totalUsdc = IERC20(BaseAddresses.USDC).balanceOf(sender);
        require(totalUsdc >= 1_200_000, "Insufficient USDC from swap helper");

        IERC20(BaseAddresses.USDC).approve(address(router), 800_000);
        router.zapInSingleToken(btcUsdcCore, false, BaseAddresses.USDC, 400_000, 35, 1, sender);
        router.zapInSingleToken(btcUsdcCl50Core, false, BaseAddresses.USDC, 400_000, 35, 1, sender);

        (address btcUsdcCl50WideCore,) = factory.createVault(
            BaseAddresses.POOL_USDC_CBBTC_CL50,
            BaseAddresses.wideBtcUsdcBunkerParams(),
            "Freevert BTC/USDC CL50 Wide",
            "fvBTC-USDC-50W"
        );

        // 4. Deploy Hardened UsdcMetaVault (5-Slot USDC-Cushioned Universe: indices 0..4)
        address[5] memory candidateCoreVaults = [
            ethUsdcCore,
            ethUsdcCl50Core,
            btcUsdcCore,
            btcUsdcCl50Core,
            btcUsdcCl50WideCore
        ];

        UsdcMetaVault metaVault = new UsdcMetaVault(
            UsdcMetaVault.InitParams({
                factory: address(factory),
                router: address(router),
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                bridgeWethCbBtc: BaseAddresses.POOL_WETH_CBBTC_CL1,
                bridgeWethCbBtcAlt: BaseAddresses.POOL_WETH_CBBTC_CL10,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: candidateCoreVaults,
                initialActiveIndex: 0
            })
        );

        // 5. Warm-seed v2 UsdcMetaVault with remaining USDC (~$0.65+)
        uint256 remUsdc = IERC20(BaseAddresses.USDC).balanceOf(sender);
        uint256 metaSeedUsdc = remUsdc > 650_000 ? 650_000 : remUsdc;
        IERC20(BaseAddresses.USDC).approve(address(metaVault), metaSeedUsdc);
        metaVault.depositUsdc(metaSeedUsdc, (metaSeedUsdc * 1e12 * 9_700) / 10_000, sender);

        vm.stopBroadcast();

        console2.log("v2 UsdcBought:", usdcBought, "MetaSeedUsdc:", metaSeedUsdc);

        string memory obj = "deployV2";
        vm.serializeString(obj, "protocolVersion", "v2");
        vm.serializeString(obj, "defaultMode", "base-mainnet");
        vm.serializeUint(obj, "chainId", 8453);
        vm.serializeUint(obj, "deployBlock", startBlock);
        vm.serializeUint(obj, "metaDeployBlock", startBlock);
        vm.serializeAddress(obj, "factory", address(factory));
        vm.serializeAddress(obj, "router", address(router));
        vm.serializeAddress(obj, "lens", address(lens));
        vm.serializeAddress(obj, "usdcMetaVault", address(metaVault));
        vm.serializeAddress(obj, "ethUsdcCore", ethUsdcCore);
        vm.serializeAddress(obj, "ethUsdcAuto", ethUsdcAuto);
        vm.serializeAddress(obj, "ethUsdcCl50Core", ethUsdcCl50Core);
        vm.serializeAddress(obj, "ethUsdcCl50Auto", ethUsdcCl50Auto);
        vm.serializeAddress(obj, "btcUsdcCore", btcUsdcCore);
        vm.serializeAddress(obj, "btcUsdcAuto", btcUsdcAuto);
        vm.serializeAddress(obj, "btcUsdcCl50Core", btcUsdcCl50Core);
        vm.serializeAddress(obj, "btcUsdcCl50Auto", btcUsdcCl50Auto);
        vm.serializeAddress(obj, "ethBtcCore", ethBtcCore);
        string memory finalJson = vm.serializeAddress(obj, "ethBtcAuto", ethBtcAuto);

        if (vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)) {
            vm.writeJson(finalJson, "./deployments/base-mainnet-v2-8453.json");
            vm.writeJson(finalJson, "./deployments/base-mainnet-8453.json");
            vm.writeJson(finalJson, "./web/src/config/deployments.json");
            console2.log("Saved Base Mainnet v2 manifests cleanly.");
        }
    }
}
