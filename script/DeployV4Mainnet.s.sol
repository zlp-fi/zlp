// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {BaseAddresses} from "../src/BaseAddresses.sol";
import {ICLPool, ICLSwapCallback} from "../src/interfaces/IAeroCL.sol";
import {IWETH9} from "../src/interfaces/IExternalInfra.sol";
import {
    FeedConfig,
    OracleTier,
    StrategyParams,
    VaultDeploymentArgs,
    YieldModeConfig
} from "../src/interfaces/IAeroALM.sol";
import {StrategyMathLib} from "../src/libraries/StrategyMathLib.sol";

import {CoreVaultLogicV4Lib} from "../src/v4/CoreVaultLogicV4Lib.sol";
import {CoreVaultV4} from "../src/v4/CoreVaultV4.sol";
import {EthBtcMetaVaultV4} from "../src/v4/EthBtcMetaVaultV4.sol";
import {UsdcMetaVaultV4} from "../src/v4/UsdcMetaVaultV4.sol";

import {Id, IMorpho, MarketParams, MorphoBaseAddresses} from "../src/lending/IMorphoBlue.sol";
import {FreevertMetaOracle} from "../src/lending/FreevertMetaOracle.sol";
import {FreevertSelfRepayController} from "../src/lending/FreevertSelfRepayController.sol";

contract FreevertV4SeedHelper is ICLSwapCallback {
    bool private _inSwap;

    function swapEthForUsdc(address receiver, uint256 minUsdcOut) external payable returns (uint256 usdcOut) {
        require(!_inSwap, "REENTRANT");
        _inSwap = true;
        IWETH9(BaseAddresses.WETH).deposit{value: msg.value}();
        address pool = BaseAddresses.POOL_WETH_USDC_CL50;
        bool zeroForOne = ICLPool(pool).token0() == BaseAddresses.WETH;
        uint160 limit = zeroForOne ? StrategyMathLib.MIN_SQRT_RATIO + 1 : StrategyMathLib.MAX_SQRT_RATIO - 1;
        uint256 beforeBal = IERC20(BaseAddresses.USDC).balanceOf(address(this));
        ICLPool(pool).swap(address(this), zeroForOne, int256(msg.value), limit, "");
        _inSwap = false;
        usdcOut = IERC20(BaseAddresses.USDC).balanceOf(address(this)) - beforeBal;
        require(usdcOut >= minUsdcOut, "SLIPPAGE");
        IERC20(BaseAddresses.USDC).transfer(receiver, usdcOut);
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external override {
        require(_inSwap && msg.sender == BaseAddresses.POOL_WETH_USDC_CL50, "ONLY_POOL");
        if (amount0Delta > 0) IERC20(ICLPool(msg.sender).token0()).transfer(msg.sender, uint256(amount0Delta));
        if (amount1Delta > 0) IERC20(ICLPool(msg.sender).token1()).transfer(msg.sender, uint256(amount1Delta));
    }
}

/// @title DeployV4Mainnet
/// @notice Deploys the complete 100% immutable, ownerless, 0%-fee Freevert v4 protocol + Morpho Blue Self-Repaying
///         Loans layer on Base Mainnet (Chain ID 8453):
///         - 6 CoreVaultV4 pools (ETH/BTC CL1 & CL10 ±1.0%, ETH/USDC CL50 & CL100 ±2.0%, BTC/USDC CL50 & CL100 ±2.0%)
///         - EthBtcMetaVaultV4 (`fvMETA-ETHBTC v4`: 2 pools + Built-In Idle 50/50 Spot Bunker)
///         - UsdcMetaVaultV4 (`fvMETA-USDC v4`: 4 pools + Built-In Idle 100% USDC Cash Shelter)
///         - 3 FreevertMetaOracles (1.0% haircut, LP + Idle Bunker continuous) + FreevertSelfRepayController
///         - 3 Permissionless Morpho Blue markets (`fvMETA-USDC/USDC`, `fvMETA-ETHBTC/USDC`, `fvMETA-ETHBTC/WETH`)
/// @dev Dry-run first (DO NOT add --broadcast until verified!):
///      forge script script/DeployV4Mainnet.s.sol --fork-url https://base-rpc.publicnode.com -vv
contract DeployV4Mainnet is Script {
    uint16 internal constant ORACLE_HAIRCUT_BPS = 100; // 1.00% immutable conservative safety haircut
    // Immutable Base Mainnet VaultFactory holding canonical Chainlink feeds (used by OracleGuardLib WETH fallback)
    address internal constant CANONICAL_FACTORY = 0xb4791D48De8C32F1379a047c89b63a6B34233c82;

    function _feedEth() internal pure returns (FeedConfig memory) {
        return FeedConfig({feed: BaseAddresses.FEED_ETH_USD, feedDecimals: 8, tokenDecimals: 18, maxStaleness: 4_500});
    }

    function _feedBtc() internal pure returns (FeedConfig memory) {
        return FeedConfig({feed: BaseAddresses.FEED_CBBTC_USD, feedDecimals: 8, tokenDecimals: 8, maxStaleness: 4_500});
    }

    function _feedUsdc() internal pure returns (FeedConfig memory) {
        return FeedConfig({feed: BaseAddresses.FEED_USDC_USD, feedDecimals: 8, tokenDecimals: 6, maxStaleness: 90_000});
    }

    function _feedAero() internal pure returns (FeedConfig memory) {
        return FeedConfig({feed: BaseAddresses.FEED_AERO_USD, feedDecimals: 8, tokenDecimals: 18, maxStaleness: 90_000});
    }

    function _deployCoreV4(
        address deployer,
        address pool,
        int24 halfWidth,
        int24 maxDev,
        uint16 maxSlip,
        bool straddle,
        int24 deadband,
        string memory name,
        string memory sym
    ) internal returns (CoreVaultV4) {
        address t0 = ICLPool(pool).token0();
        address t1 = ICLPool(pool).token1();
        FeedConfig memory f0 =
            t0 == BaseAddresses.WETH ? _feedEth() : (t0 == BaseAddresses.CBBTC ? _feedBtc() : _feedUsdc());
        FeedConfig memory f1 =
            t1 == BaseAddresses.WETH ? _feedEth() : (t1 == BaseAddresses.CBBTC ? _feedBtc() : _feedUsdc());

        return new CoreVaultV4(
            VaultDeploymentArgs({
                factory: deployer,
                clFactory: BaseAddresses.CL_FACTORY,
                nft: BaseAddresses.NFT,
                gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
                pool: pool,
                gauge: ICLPool(pool).gauge(),
                aero: BaseAddresses.AERO,
                weth: BaseAddresses.WETH,
                usdc: BaseAddresses.USDC,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                aeroUsdcPool: BaseAddresses.POOL_AERO_USDC_CL100,
                sequencerUptimeFeed: BaseAddresses.SEQ_UPTIME_FEED,
                feed0: f0,
                feed1: f1,
                aeroFeed: _feedAero(),
                hopPartnerFeed: _feedEth(),
                oracleTier: OracleTier.TIER_1_DUAL_ORACLE,
                params: StrategyParams({
                    halfWidthTicks: halfWidth,
                    twapWindow: 1800,
                    maxDeviationTicks: maxDev,
                    cooldown: 900,
                    maxSwapBps: 8000, // P9-5 / P11-3 Fix: covers worst-case 75.0% CL100 grid+TWAP offset in 1 pass
                    maxSlippageBps: maxSlip,
                    skewK: 0,
                    yieldMode: YieldModeConfig.AUTO,
                    aeroHopPool: address(0),
                    crashDelay: 0,
                    crashVelocityTicks: 0
                }),
                name: name,
                symbol: sym
            }),
            CoreVaultLogicV4Lib.V4Config({
                singleSidedTrailing: true,
                straddleSingleTick: straddle,
                trailDeadbandTicks: deadband,
                driftCapDuration: 43_200 // 12h 80/20 Inventory Drift Cap
            })
        );
    }

    function run() external {
        require(block.chainid == 8453, "BASE_MAINNET_ONLY");

        uint256 pk = vm.envOr("PRIVATE_KEY", uint256(0));
        if (pk != 0) vm.startBroadcast(pk);
        else vm.startBroadcast();

        (, address sender,) = vm.readCallers();

        // 1. Deploy 6 Immutable 0%-fee ZLP v4 CoreVaults (wired to immutable CANONICAL_FACTORY for AERO->WETH fallback)
        CoreVaultV4 ebCl1 = _deployCoreV4(
            CANONICAL_FACTORY, BaseAddresses.POOL_WETH_CBBTC_CL1, 100, 40, 75, false, 25, "ZLP ETH/BTC CL1", "zlpCORE-EB-1"
        );
        CoreVaultV4 ebCl10 = _deployCoreV4(
            CANONICAL_FACTORY, BaseAddresses.POOL_WETH_CBBTC_CL10, 100, 40, 75, false, 25, "ZLP ETH/BTC CL10", "zlpCORE-EB-10"
        );
        CoreVaultV4 euCl50 = _deployCoreV4(
            CANONICAL_FACTORY, BaseAddresses.POOL_WETH_USDC_CL50, 200, 50, 75, false, 50, "ZLP ETH/USDC CL50", "zlpCORE-EU-50"
        );
        CoreVaultV4 euCl100 = _deployCoreV4(
            CANONICAL_FACTORY, BaseAddresses.POOL_WETH_USDC_CL100, 200, 50, 80, true, 50, "ZLP ETH/USDC CL100", "zlpCORE-EU-100"
        );
        CoreVaultV4 buCl50 = _deployCoreV4(
            CANONICAL_FACTORY, BaseAddresses.POOL_USDC_CBBTC_CL50, 200, 50, 75, false, 50, "ZLP BTC/USDC CL50", "zlpCORE-BU-50"
        );
        CoreVaultV4 buCl100 = _deployCoreV4(
            CANONICAL_FACTORY, BaseAddresses.POOL_USDC_CBBTC_CL100, 200, 50, 80, true, 50, "ZLP BTC/USDC CL100", "zlpCORE-BU-100"
        );

        // 2. Deploy EthBtcMetaVaultV4 (`fvMETA-ETHBTC v4`) & UsdcMetaVaultV4 (`fvMETA-USDC v4`)
        EthBtcMetaVaultV4 ethBtcMeta = new EthBtcMetaVaultV4(
            EthBtcMetaVaultV4.InitParams({
                clFactory: BaseAddresses.CL_FACTORY,
                gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
                usdc: BaseAddresses.USDC,
                weth: BaseAddresses.WETH,
                cbbtc: BaseAddresses.CBBTC,
                aero: BaseAddresses.AERO,
                sequencerFeed: BaseAddresses.SEQ_UPTIME_FEED,
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: [address(ebCl1), address(ebCl10)],
                initialActiveIndex: 1, // Active CL10 ±1.0%
                feedEth: _feedEth(),
                feedBtc: _feedBtc(),
                feedUsdc: _feedUsdc(),
                feedAero: _feedAero()
            })
        );

        UsdcMetaVaultV4 usdcMeta = new UsdcMetaVaultV4(
            UsdcMetaVaultV4.InitParams({
                clFactory: BaseAddresses.CL_FACTORY,
                gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
                usdc: BaseAddresses.USDC,
                weth: BaseAddresses.WETH,
                cbbtc: BaseAddresses.CBBTC,
                aero: BaseAddresses.AERO,
                sequencerFeed: BaseAddresses.SEQ_UPTIME_FEED,
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                bridgeWethCbBtc: BaseAddresses.POOL_WETH_CBBTC_CL1,
                bridgeWethCbBtcAlt: BaseAddresses.POOL_WETH_CBBTC_CL10,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: [address(euCl50), address(euCl100), address(buCl50), address(buCl100)],
                initialActiveIndex: 2, // Active BTC/USDC CL50 ±2.0% (current #1 Net-of-LVR pool)
                feedEth: _feedEth(),
                feedBtc: _feedBtc(),
                feedUsdc: _feedUsdc(),
                feedAero: _feedAero()
            })
        );

        // 3. Seed both v4 Meta-Vaults (~$30 WETH + $25 USDC >= $20 _isSizeReady) so Morpho oracles & all rotations are live from block 1!
        uint256 wethBal = IERC20(BaseAddresses.WETH).balanceOf(sender);
        if (wethBal < 0.015 ether) {
            IWETH9(BaseAddresses.WETH).deposit{value: 0.015 ether - wethBal}();
        }
        IERC20(BaseAddresses.WETH).approve(address(ethBtcMeta), 0.015 ether);
        ethBtcMeta.depositWeth(0.015 ether, 1, sender);

        uint256 usdcBal = IERC20(BaseAddresses.USDC).balanceOf(sender);
        if (usdcBal < 25_000_000) {
            FreevertV4SeedHelper helper = new FreevertV4SeedHelper();
            helper.swapEthForUsdc{value: 0.02 ether}(sender, 25_000_000);
        }
        IERC20(BaseAddresses.USDC).approve(address(usdcMeta), 25_000_000);
        usdcMeta.depositUsdc(25_000_000, 1, sender);

        // 4. Deploy 3 Immutable FreevertMetaOracles (LP + Idle Bunker continuous) + FreevertSelfRepayController
        FreevertMetaOracle oracleUsdcMeta = new FreevertMetaOracle(
            address(usdcMeta), BaseAddresses.USDC, _feedUsdc(), BaseAddresses.SEQ_UPTIME_FEED, ORACLE_HAIRCUT_BPS
        );
        FreevertMetaOracle oracleEthBtcUsdc = new FreevertMetaOracle(
            address(ethBtcMeta), BaseAddresses.USDC, _feedUsdc(), BaseAddresses.SEQ_UPTIME_FEED, ORACLE_HAIRCUT_BPS
        );
        FreevertMetaOracle oracleEthBtcWeth = new FreevertMetaOracle(
            address(ethBtcMeta), BaseAddresses.WETH, _feedEth(), BaseAddresses.SEQ_UPTIME_FEED, ORACLE_HAIRCUT_BPS
        );

        FreevertSelfRepayController controller = new FreevertSelfRepayController(
            MorphoBaseAddresses.MORPHO_BLUE,
            BaseAddresses.USDC,
            BaseAddresses.WETH,
            address(usdcMeta),
            address(ethBtcMeta),
            MorphoBaseAddresses.ADAPTIVE_CURVE_IRM,
            address(oracleUsdcMeta),
            address(oracleEthBtcUsdc),
            address(oracleEthBtcWeth),
            MorphoBaseAddresses.LLTV_770,
            MorphoBaseAddresses.LLTV_770,
            MorphoBaseAddresses.LLTV_860
        );

        IMorpho morpho = IMorpho(MorphoBaseAddresses.MORPHO_BLUE);
        _createIfMissing(morpho, controller.marketParamsOf(controller.MARKET_ID_USDC_META()));
        _createIfMissing(morpho, controller.marketParamsOf(controller.MARKET_ID_ETHBTC_USDC()));
        _createIfMissing(morpho, controller.marketParamsOf(controller.MARKET_ID_ETHBTC_WETH()));

        vm.stopBroadcast();

        // 5. Post-deploy live sanity verification
        uint256 p1 = oracleUsdcMeta.price();
        uint256 p2 = oracleEthBtcUsdc.price();
        uint256 p3 = oracleEthBtcWeth.price();
        require(p1 > 0 && p2 > 0 && p3 > 0, "ORACLE_ZERO_PRICE");

        console2.log("=== ZLP v4 + MORPHO SELF-REPAY (BASE MAINNET) ===");
        console2.log("ethBtcCl1CoreV4     :", address(ebCl1));
        console2.log("ethBtcCl10CoreV4    :", address(ebCl10));
        console2.log("ethUsdcCl50CoreV4   :", address(euCl50));
        console2.log("ethUsdcCl100CoreV4  :", address(euCl100));
        console2.log("btcUsdcCl50CoreV4   :", address(buCl50));
        console2.log("btcUsdcCl100CoreV4  :", address(buCl100));
        console2.log("ethBtcMetaVaultV4   :", address(ethBtcMeta));
        console2.log("usdcMetaVaultV4     :", address(usdcMeta));
        console2.log("oracleUsdcMetaV4    :", address(oracleUsdcMeta));
        console2.log("oracleEthBtcUsdcV4  :", address(oracleEthBtcUsdc));
        console2.log("oracleEthBtcWethV4  :", address(oracleEthBtcWeth));
        console2.log("selfRepayController :", address(controller));
        console2.log("Live price zlpUSDC/USDC    :", p1);
        console2.log("Live price zlpETHBTC/USDC  :", p2);
        console2.log("Live price zlpETHBTC/WETH  :", p3);

        if (vm.envOr("WRITE_DEPLOY_JSON", false)) {
            string memory obj = "v4";
            vm.serializeUint(obj, "chainId", block.chainid);
            vm.serializeUint(obj, "deployBlock", block.number);
            vm.serializeString(obj, "protocolVersion", "v4-zlp");
            vm.serializeAddress(obj, "ethBtcCl1Core", address(ebCl1));
            vm.serializeAddress(obj, "ethBtcCl10Core", address(ebCl10));
            vm.serializeAddress(obj, "ethUsdcCl50Core", address(euCl50));
            vm.serializeAddress(obj, "ethUsdcCl100Core", address(euCl100));
            vm.serializeAddress(obj, "btcUsdcCl50Core", address(buCl50));
            vm.serializeAddress(obj, "btcUsdcCl100Core", address(buCl100));
            vm.serializeAddress(obj, "ethBtcMetaVault", address(ethBtcMeta));
            vm.serializeAddress(obj, "usdcMetaVault", address(usdcMeta));
            vm.serializeAddress(obj, "oracleUsdcMeta", address(oracleUsdcMeta));
            vm.serializeAddress(obj, "oracleEthBtcUsdc", address(oracleEthBtcUsdc));
            vm.serializeAddress(obj, "oracleEthBtcWeth", address(oracleEthBtcWeth));
            vm.serializeAddress(obj, "selfRepayController", address(controller));
            vm.serializeBytes32(obj, "marketIdUsdcMeta", Id.unwrap(controller.MARKET_ID_USDC_META()));
            vm.serializeBytes32(obj, "marketIdEthBtcUsdc", Id.unwrap(controller.MARKET_ID_ETHBTC_USDC()));
            string memory json =
                vm.serializeBytes32(obj, "marketIdEthBtcWeth", Id.unwrap(controller.MARKET_ID_ETHBTC_WETH()));
            vm.writeJson(json, "./deployments/base-mainnet-v4-8453.json");
        }
    }

    function _createIfMissing(IMorpho morpho, MarketParams memory mp) internal {
        Id id = MorphoBaseAddresses.marketId(mp);
        if (morpho.market(id).lastUpdate == 0) {
            morpho.createMarket(mp);
        }
    }
}
