// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script, console2} from "forge-std/Script.sol";

import {FeedConfig} from "../src/interfaces/IAeroALM.sol";
import {BaseAddresses} from "../src/BaseAddresses.sol";
import {Id, IMorpho, MarketParams, MorphoBaseAddresses} from "../src/lending/IMorphoBlue.sol";
import {FreevertMetaOracle} from "../src/lending/FreevertMetaOracle.sol";
import {FreevertSelfRepayController} from "../src/lending/FreevertSelfRepayController.sol";

/// @title DeploySelfRepayMainnet
/// @notice Deploys Freevert's 100% immutable, ownerless Morpho Blue Self-Repaying Loan layer on top of LIVE
///         Freevert v3 Meta-Vaults (`fvMETA-USDC` & `fvMETA-ETHBTC`) on Base Mainnet (Chain ID 8453).
/// @dev ZERO changes to live Freevert v3 vaults. Creates all 3 permissionless Morpho Blue markets:
///      1. `fvMETA-USDC  / USDC` (LLTV 77.0%)
///      2. `fvMETA-ETHBTC / USDC` (LLTV 77.0%)
///      3. `fvMETA-ETHBTC / WETH` (LLTV 86.0%, like-kind crash-resistant market)
///      Usage (dry-run first!):
///        forge script script/DeploySelfRepayMainnet.s.sol --fork-url https://base-rpc.publicnode.com -vv
contract DeploySelfRepayMainnet is Script {
    // Live deployed Freevert v3 Base Mainnet Meta-Vaults (deployments/base-mainnet-v3-8453.json)
    address internal constant LIVE_USDC_META = 0xdd767c01Af81e8c7ebB0b54694a0b7828AF65563;
    address internal constant LIVE_ETHBTC_META = 0x772253108aAEF02e40fbC5fB099aE327F2c896dE;

    uint16 internal constant ORACLE_HAIRCUT_BPS = 100; // 1.00% immutable conservative safety haircut

    function run() external {
        require(block.chainid == 8453, "BASE_MAINNET_ONLY");

        uint256 pk = vm.envOr("PRIVATE_KEY", uint256(0));
        if (pk != 0) {
            vm.startBroadcast(pk);
        } else {
            vm.startBroadcast();
        }

        FeedConfig memory usdcFeed = FeedConfig({
            feed: BaseAddresses.FEED_USDC_USD,
            feedDecimals: 8,
            tokenDecimals: 6,
            maxStaleness: 90_000
        });
        FeedConfig memory ethFeed = FeedConfig({
            feed: BaseAddresses.FEED_ETH_USD,
            feedDecimals: 8,
            tokenDecimals: 18,
            maxStaleness: 4_500
        });

        FreevertMetaOracle oracleUsdcMeta = new FreevertMetaOracle(
            LIVE_USDC_META, BaseAddresses.USDC, usdcFeed, BaseAddresses.SEQ_UPTIME_FEED, ORACLE_HAIRCUT_BPS
        );
        FreevertMetaOracle oracleEthBtcUsdc = new FreevertMetaOracle(
            LIVE_ETHBTC_META, BaseAddresses.USDC, usdcFeed, BaseAddresses.SEQ_UPTIME_FEED, ORACLE_HAIRCUT_BPS
        );
        FreevertMetaOracle oracleEthBtcWeth = new FreevertMetaOracle(
            LIVE_ETHBTC_META, BaseAddresses.WETH, ethFeed, BaseAddresses.SEQ_UPTIME_FEED, ORACLE_HAIRCUT_BPS
        );

        FreevertSelfRepayController controller = new FreevertSelfRepayController(
            MorphoBaseAddresses.MORPHO_BLUE,
            BaseAddresses.USDC,
            BaseAddresses.WETH,
            LIVE_USDC_META,
            LIVE_ETHBTC_META,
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

        // Post-deploy live sanity verification
        uint256 p1 = oracleUsdcMeta.price();
        uint256 p2 = oracleEthBtcUsdc.price();
        uint256 p3 = oracleEthBtcWeth.price();
        require(p1 > 0 && p2 > 0 && p3 > 0, "ORACLE_ZERO_PRICE");

        console2.log("=== FREEVERT SELF-REPAYING LOANS (MORPHO BLUE BASE) ===");
        console2.log("oracleUsdcMeta      :", address(oracleUsdcMeta));
        console2.log("oracleEthBtcUsdc    :", address(oracleEthBtcUsdc));
        console2.log("oracleEthBtcWeth    :", address(oracleEthBtcWeth));
        console2.log("selfRepayController :", address(controller));
        console2.logBytes32(Id.unwrap(controller.MARKET_ID_USDC_META()));
        console2.logBytes32(Id.unwrap(controller.MARKET_ID_ETHBTC_USDC()));
        console2.logBytes32(Id.unwrap(controller.MARKET_ID_ETHBTC_WETH()));
        console2.log("Live price fvMETA-USDC/USDC   :", p1);
        console2.log("Live price fvMETA-ETHBTC/USDC :", p2);
        console2.log("Live price fvMETA-ETHBTC/WETH :", p3);

        if (vm.envOr("WRITE_DEPLOY_JSON", false)) {
            string memory obj = "selfRepay";
            vm.serializeUint(obj, "chainId", block.chainid);
            vm.serializeUint(obj, "deployBlock", block.number);
            vm.serializeAddress(obj, "morphoBlue", MorphoBaseAddresses.MORPHO_BLUE);
            vm.serializeAddress(obj, "irm", MorphoBaseAddresses.ADAPTIVE_CURVE_IRM);
            vm.serializeAddress(obj, "usdcMetaVault", LIVE_USDC_META);
            vm.serializeAddress(obj, "ethBtcMetaVault", LIVE_ETHBTC_META);
            vm.serializeAddress(obj, "oracleUsdcMeta", address(oracleUsdcMeta));
            vm.serializeAddress(obj, "oracleEthBtcUsdc", address(oracleEthBtcUsdc));
            vm.serializeAddress(obj, "oracleEthBtcWeth", address(oracleEthBtcWeth));
            vm.serializeAddress(obj, "selfRepayController", address(controller));
            vm.serializeBytes32(obj, "marketIdUsdcMeta", Id.unwrap(controller.MARKET_ID_USDC_META()));
            vm.serializeBytes32(obj, "marketIdEthBtcUsdc", Id.unwrap(controller.MARKET_ID_ETHBTC_USDC()));
            string memory json =
                vm.serializeBytes32(obj, "marketIdEthBtcWeth", Id.unwrap(controller.MARKET_ID_ETHBTC_WETH()));
            vm.writeJson(json, "./deployments/base-mainnet-self-repay-8453.json");
        }
    }

    function _createIfMissing(IMorpho morpho, MarketParams memory mp) internal {
        Id id = MorphoBaseAddresses.marketId(mp);
        if (morpho.market(id).lastUpdate == 0) {
            morpho.createMarket(mp);
        }
    }
}
