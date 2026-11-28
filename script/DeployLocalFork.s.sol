// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {ICLPool, ICLSwapCallback} from "../src/interfaces/IAeroCL.sol";
import {IWETH9} from "../src/interfaces/IExternalInfra.sol";
import {BaseAddresses} from "../src/BaseAddresses.sol";
import {StrategyMathLib} from "../src/libraries/StrategyMathLib.sol";
import {CoreVaultDeployer, AutoVaultDeployer} from "../src/Deployers.sol";
import {VaultFactory} from "../src/VaultFactory.sol";
import {VaultRouter} from "../src/VaultRouter.sol";
import {VaultLens} from "../src/VaultLens.sol";

contract ForkWalletFunder is ICLSwapCallback {
    function swapExactIn(address pool, bool zeroForOne, uint256 amountIn, address recipient) external {
        address tokenIn = zeroForOne ? ICLPool(pool).token0() : ICLPool(pool).token1();
        IERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn);
        uint160 limit = zeroForOne ? StrategyMathLib.MIN_SQRT_RATIO + 1 : StrategyMathLib.MAX_SQRT_RATIO - 1;
        ICLPool(pool).swap(recipient, zeroForOne, int256(amountIn), limit, "");
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external override {
        if (amount0Delta > 0) IERC20(ICLPool(msg.sender).token0()).transfer(msg.sender, uint256(amount0Delta));
        if (amount1Delta > 0) IERC20(ICLPool(msg.sender).token1()).transfer(msg.sender, uint256(amount1Delta));
    }
}

/// @title DeployLocalFork
/// @notice Deploys AeroALM to a local Anvil Base Mainnet fork, seeds all 3 Flagships + AERO/USDC, and exports JSON config.
contract DeployLocalFork is Script {
    uint256 internal constant ANVIL_PK_0 =
        0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;

    function run() external {
        address deployer = vm.addr(ANVIL_PK_0);
        vm.startBroadcast(ANVIL_PK_0);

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
        (address aeroUsdcCore, address aeroUsdcAuto) = factory.createVault(
            BaseAddresses.POOL_AERO_USDC_CL100, BaseAddresses.flagshipEthUsdcParams(), "AeroALM AERO/USDC", "almAERO-USDC"
        );

        // Fund deployer wallet with WETH, USDC, cbBTC, AERO via low-impact real pool swaps
        ForkWalletFunder funder = new ForkWalletFunder();
        IWETH9(BaseAddresses.WETH).deposit{value: 12 ether}();
        IERC20(BaseAddresses.WETH).approve(address(funder), type(uint256).max);

        // Swap 6 WETH -> USDC (~$10.5k, <18 ticks impact on WETH/USDC)
        funder.swapExactIn(BaseAddresses.POOL_WETH_USDC_CL100, true, 6 ether, deployer);
        // Swap 0.5 WETH -> cbBTC (<2 ticks impact on WETH/cbBTC)
        funder.swapExactIn(BaseAddresses.POOL_WETH_CBBTC_CL10, true, 0.5 ether, deployer);
        // Swap 0.5 WETH -> AERO on AERO/WETH
        funder.swapExactIn(BaseAddresses.POOL_AERO_WETH_CL200, false, 0.5 ether, deployer);

        // Seed all 4 vaults so UI displays live TVL, APRs, active tick ranges, and positions out of the box!
        router.zapInETH{value: 1.5 ether}(ethUsdcCore, false, 75, 1, deployer);
        router.zapInETH{value: 1 ether}(ethUsdcCore, true, 75, 1, deployer);
        router.zapInETH{value: 1.5 ether}(ethBtcCore, true, 75, 1, deployer);

        IERC20(BaseAddresses.USDC).approve(address(router), type(uint256).max);
        router.zapInSingleToken(btcUsdcCore, false, BaseAddresses.USDC, 3_000e6, 75, 1, deployer);
        router.zapInSingleToken(aeroUsdcCore, true, BaseAddresses.USDC, 2_000e6, 75, 1, deployer);

        vm.stopBroadcast();

        string memory obj = "deploy";
        vm.serializeString(obj, "defaultMode", "local-fork");
        vm.serializeUint(obj, "chainId", 8453);
        vm.serializeAddress(obj, "factory", address(factory));
        vm.serializeAddress(obj, "router", address(router));
        vm.serializeAddress(obj, "lens", address(lens));
        vm.serializeAddress(obj, "ethUsdcCore", ethUsdcCore);
        vm.serializeAddress(obj, "ethUsdcAuto", ethUsdcAuto);
        vm.serializeAddress(obj, "btcUsdcCore", btcUsdcCore);
        vm.serializeAddress(obj, "btcUsdcAuto", btcUsdcAuto);
        vm.serializeAddress(obj, "ethBtcCore", ethBtcCore);
        vm.serializeAddress(obj, "ethBtcAuto", ethBtcAuto);
        vm.serializeAddress(obj, "aeroUsdcCore", aeroUsdcCore);
        string memory finalJson = vm.serializeAddress(obj, "aeroUsdcAuto", aeroUsdcAuto);

        vm.writeJson(finalJson, "./deployments/local-fork-8453.json");
        vm.writeJson(finalJson, "./web/src/config/deployments.json");
        console2.log("Deployed & seeded AeroALM on local Base fork. Factory:", address(factory));
    }
}
