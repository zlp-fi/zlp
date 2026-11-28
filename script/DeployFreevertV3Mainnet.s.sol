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
import {EthBtcMetaVault} from "../src/EthBtcMetaVault.sol";

contract FreevertSeedSwapHelper is ICLSwapCallback {
    bool private _inSwap;

    function swapEthForUsdc(address receiver, uint256 minUsdcOut) external payable returns (uint256 usdcOut) {
        require(!_inSwap, "SeedSwapHelper: reentrant");
        _inSwap = true;
        IWETH9(BaseAddresses.WETH).deposit{value: msg.value}();
        address pool = BaseAddresses.POOL_WETH_USDC_CL50;
        bool zeroForOne = ICLPool(pool).token0() == BaseAddresses.WETH;
        uint160 limit = zeroForOne ? StrategyMathLib.MIN_SQRT_RATIO + 1 : StrategyMathLib.MAX_SQRT_RATIO - 1;
        uint256 beforeBal = IERC20(BaseAddresses.USDC).balanceOf(address(this));
        ICLPool(pool).swap(address(this), zeroForOne, int256(msg.value), limit, "");
        _inSwap = false;
        usdcOut = IERC20(BaseAddresses.USDC).balanceOf(address(this)) - beforeBal;
        require(usdcOut >= minUsdcOut, "SeedSwapHelper: slippage");
        IERC20(BaseAddresses.USDC).transfer(receiver, usdcOut);
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external override {
        require(_inSwap && msg.sender == BaseAddresses.POOL_WETH_USDC_CL50, "Unauthorized callback");
        if (amount0Delta > 0) IERC20(ICLPool(msg.sender).token0()).transfer(msg.sender, uint256(amount0Delta));
        if (amount1Delta > 0) IERC20(ICLPool(msg.sender).token1()).transfer(msg.sender, uint256(amount1Delta));
    }
}

/// @title DeployFreevertV3Mainnet
/// @notice Deploys & warm-seeds the immutable, 0%-fee Freevert v3 protocol + 9 Flagship/Wide CoreVaults +
///         5-Slot Dynamic UsdcMetaVault (`fvMETA-USDC`) + 4-Slot Dynamic EthBtcMetaVault (`fvMETA-ETHBTC`)
///         on Base Mainnet (Chain ID 8453).
contract DeployFreevertV3Mainnet is Script {
    function run() external {
        require(block.chainid == 8453, "DeployFreevertV3Mainnet: wrong chainId (expected Base 8453)");

        uint256 startBlock = block.number;
        vm.startBroadcast();
        (, address sender,) = vm.readCallers();

        // 1. Deploy Freevert v3 Core Infrastructure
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

        // P10-M03 Defense-in-Depth: ensure >= 360 observation slots (>= 12m consecutive-block buffer on 2s Base)
        _ensureCardinality(BaseAddresses.POOL_WETH_USDC_CL100, 360);
        _ensureCardinality(BaseAddresses.POOL_WETH_USDC_CL50, 360);
        _ensureCardinality(BaseAddresses.POOL_USDC_CBBTC_CL100, 360);
        _ensureCardinality(BaseAddresses.POOL_USDC_CBBTC_CL50, 360);
        _ensureCardinality(BaseAddresses.POOL_WETH_CBBTC_CL1, 360);
        _ensureCardinality(BaseAddresses.POOL_WETH_CBBTC_CL10, 360);
        _ensureCardinality(BaseAddresses.POOL_AERO_WETH_CL200, 360);
        _ensureCardinality(BaseAddresses.POOL_AERO_USDC_CL100, 360);

        // 2. Create all 9 Flagship & Wide-Bunker Freevert v3 Vaults
        //    USDC-cushioned tight (+/-3.0%) + BTC/USDC CL50 Wide Bunker (+/-40.0%)
        (address ethUsdcCore, address ethUsdcAuto) = factory.createVault(
            BaseAddresses.POOL_WETH_USDC_CL100,
            BaseAddresses.flagshipEthUsdcParams(),
            "Freevert ETH/USDC CL100",
            "fvETH-USDC-100"
        );
        (address ethUsdcCl50Core, address ethUsdcCl50Auto) = factory.createVault(
            BaseAddresses.POOL_WETH_USDC_CL50,
            BaseAddresses.flagshipEthUsdcParams(),
            "Freevert ETH/USDC CL50",
            "fvETH-USDC-50"
        );
        (address btcUsdcCore, address btcUsdcAuto) = factory.createVault(
            BaseAddresses.POOL_USDC_CBBTC_CL100,
            BaseAddresses.flagshipBtcUsdcParams(),
            "Freevert BTC/USDC CL100",
            "fvBTC-USDC-100"
        );
        (address btcUsdcCl50Core, address btcUsdcCl50Auto) = factory.createVault(
            BaseAddresses.POOL_USDC_CBBTC_CL50,
            BaseAddresses.flagshipBtcUsdcParams(),
            "Freevert BTC/USDC CL50",
            "fvBTC-USDC-50"
        );
        (address btcUsdcCl50WideCore, address btcUsdcCl50WideAuto) = factory.createVault(
            BaseAddresses.POOL_USDC_CBBTC_CL50,
            BaseAddresses.wideBtcUsdcBunkerParams(),
            "Freevert BTC/USDC CL50 Wide",
            "fvBTC-USDC-50W"
        );
        //    ETH/BTC tight (+/-1.5%) + ETH/BTC Wide Bunkers (+/-25.0%) across twin CL1 & CL10
        (address ethBtcCl1Core, address ethBtcCl1Auto) = factory.createVault(
            BaseAddresses.POOL_WETH_CBBTC_CL1,
            BaseAddresses.flagshipEthBtcParams(),
            "Freevert ETH/BTC CL1",
            "fvETH-BTC-1"
        );
        (address ethBtcCl10Core, address ethBtcCl10Auto) = factory.createVault(
            BaseAddresses.POOL_WETH_CBBTC_CL10,
            BaseAddresses.flagshipEthBtcParams(),
            "Freevert ETH/BTC CL10",
            "fvETH-BTC-10"
        );
        (address ethBtcCl1WideCore, address ethBtcCl1WideAuto) = factory.createVault(
            BaseAddresses.POOL_WETH_CBBTC_CL1,
            BaseAddresses.wideEthBtcBunkerParams(),
            "Freevert ETH/BTC CL1 Wide",
            "fvETH-BTC-1W"
        );
        (address ethBtcCl10WideCore, address ethBtcCl10WideAuto) = factory.createVault(
            BaseAddresses.POOL_WETH_CBBTC_CL10,
            BaseAddresses.wideEthBtcBunkerParams(),
            "Freevert ETH/BTC CL10 Wide",
            "fvETH-BTC-10W"
        );

        // 3. Warm-seed all 9 CoreVaults ($2.00-$3.00+ BTC/ETH-BTC seeds safe to BTC=$200k+, 60 bps spot guard)
        router.zapInETH{value: 0.0005 ether}(ethUsdcCore, false, 60, 1, sender);
        router.zapInETH{value: 0.0005 ether}(ethUsdcCl50Core, false, 60, 1, sender);
        router.zapInETH{value: 0.0015 ether}(ethBtcCl1Core, false, 60, 1, sender);
        router.zapInETH{value: 0.0015 ether}(ethBtcCl10Core, false, 60, 1, sender);
        router.zapInETH{value: 0.0015 ether}(ethBtcCl1WideCore, false, 60, 1, sender);
        router.zapInETH{value: 0.0015 ether}(ethBtcCl10WideCore, false, 60, 1, sender);

        FreevertSeedSwapHelper swapHelper = new FreevertSeedSwapHelper();
        uint256 usdcBought = swapHelper.swapEthForUsdc{value: 0.012 ether}(sender, 12_000_000);
        uint256 totalUsdc = IERC20(BaseAddresses.USDC).balanceOf(sender);
        require(totalUsdc >= 12_000_000, "Insufficient USDC from swap helper");

        IERC20(BaseAddresses.USDC).approve(address(router), 7_000_000);
        router.zapInSingleToken(btcUsdcCore, false, BaseAddresses.USDC, 2_000_000, 60, 1, sender);
        router.zapInSingleToken(btcUsdcCl50Core, false, BaseAddresses.USDC, 2_000_000, 60, 1, sender);
        router.zapInSingleToken(btcUsdcCl50WideCore, false, BaseAddresses.USDC, 3_000_000, 60, 1, sender);

        // 4. Deploy Immutable Freevert v3 5-Slot UsdcMetaVault (`fvMETA-USDC`) + BTC Wide Bunker
        address[5] memory candidateCoreVaults =
            [ethUsdcCore, ethUsdcCl50Core, btcUsdcCore, btcUsdcCl50Core, btcUsdcCl50WideCore];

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
                initialActiveIndex: 3 // Start in lower-vol BTC/USDC CL50 Tight (auto-rotates across all 5 slots)
            })
        );

        // 5. Warm-seed Freevert UsdcMetaVault with $5.00 USDC (cuts 8-dec satoshi rounding to < 10 bps even at BTC=$140k+)
        uint256 remUsdc = IERC20(BaseAddresses.USDC).balanceOf(sender);
        uint256 metaSeedUsdc = remUsdc > 5_000_000 ? 5_000_000 : remUsdc;
        IERC20(BaseAddresses.USDC).approve(address(metaVault), metaSeedUsdc);
        metaVault.depositUsdc(metaSeedUsdc, (metaSeedUsdc * 1e12 * 9_700) / 10_000, sender);

        // 6. Deploy & Warm-Seed Immutable Freevert v3 4-Slot EthBtcMetaVault (`fvMETA-ETHBTC`) across Tight <-> Wide CL1/CL10
        address[4] memory ethBtcCandidates = [ethBtcCl1Core, ethBtcCl10Core, ethBtcCl1WideCore, ethBtcCl10WideCore];
        EthBtcMetaVault ethBtcMetaVault = new EthBtcMetaVault(
            EthBtcMetaVault.InitParams({
                factory: address(factory),
                router: address(router),
                usdc: BaseAddresses.USDC,
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                bridgeWethCbBtc: BaseAddresses.POOL_WETH_CBBTC_CL1,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: ethBtcCandidates,
                initialActiveIndex: 0 // Start in ETH/BTC CL1 Tight (auto-rotates across Tight/Wide CL1/CL10)
            })
        );

        uint256 ethBtcSeedWeth = 0.003 ether;
        IWETH9(BaseAddresses.WETH).deposit{value: ethBtcSeedWeth}();
        IERC20(BaseAddresses.WETH).approve(address(ethBtcMetaVault), ethBtcSeedWeth);
        ethBtcMetaVault.depositWeth(ethBtcSeedWeth, 2e18, sender);

        vm.stopBroadcast();

        console2.log("Freevert v3 UsdcBought:", usdcBought, "MetaSeedUsdc:", metaSeedUsdc);
        console2.log("Freevert v3 EthBtcMetaVault:", address(ethBtcMetaVault), "SeedWeth:", ethBtcSeedWeth);

        string memory obj = "deployV3";
        vm.serializeString(obj, "protocolVersion", "v3-freevert");
        vm.serializeString(obj, "defaultMode", "base-mainnet");
        vm.serializeUint(obj, "chainId", 8453);
        vm.serializeUint(obj, "deployBlock", startBlock);
        vm.serializeUint(obj, "metaDeployBlock", startBlock);
        vm.serializeAddress(obj, "factory", address(factory));
        vm.serializeAddress(obj, "router", address(router));
        vm.serializeAddress(obj, "lens", address(lens));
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
            console2.log("Saved Base Mainnet Freevert v3 manifest cleanly.");
        }
    }

    function _ensureCardinality(address pool, uint16 minCard) internal {
        (,,,, uint16 cardNext,) = ICLPool(pool).slot0();
        if (cardNext < minCard) {
            ICLPool(pool).increaseObservationCardinalityNext(minCard);
        }
    }
}
