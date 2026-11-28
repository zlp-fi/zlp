// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {BaseAddresses} from "../src/BaseAddresses.sol";
import {FeedConfig} from "../src/interfaces/IAeroALM.sol";
import {UsdcMetaVaultV4} from "../src/v4/UsdcMetaVaultV4.sol";
import {Id, IMorpho, MarketParams, MorphoBaseAddresses} from "../src/lending/IMorphoBlue.sol";
import {FreevertMetaOracle} from "../src/lending/FreevertMetaOracle.sol";
import {FreevertSelfRepayController} from "../src/lending/FreevertSelfRepayController.sol";

/// @title FinishDeployV4Mainnet
/// @notice Completes the remaining Base Mainnet txs after `DeployV4Mainnet` confirmed all 7 libraries, 6 CoreVaultV4s,
///         EthBtcMetaVaultV4 (seeded), and UsdcMetaVaultV4 (USDC already swapped & approved):
///         1) Seed UsdcMetaVaultV4 with 25 USDC
///         2) Deploy 3 FreevertMetaOracles (1.00% haircut) + FreevertSelfRepayController
///         3) Create all 3 permissionless Morpho Blue markets (`77% / 77% / 86%` LLTV)
///         4) Verify all 3 live oracle prices > 0 and write `deployments/base-mainnet-v4-8453.json`
contract FinishDeployV4Mainnet is Script {
    uint16 internal constant ORACLE_HAIRCUT_BPS = 100;

    // Already confirmed live on Base Mainnet (Chain ID 8453)
    address internal constant EB_CL1 = 0x01c29768aD006d6eb677f13f2dD103dbE3FBAa30;
    address internal constant EB_CL10 = 0xdFB2bdA6A06daF57fB55Bf6ba791F31a586Eb5B5;
    address internal constant EU_CL50 = 0x99f340393692145660462fD668Ba2e76b66801A4;
    address internal constant EU_CL100 = 0x66F21de87Ab08f70D9FF7Ab0E034D12da593CE2b;
    address internal constant BU_CL50 = 0x4481DC54f74BCf570aFbE00c04b65432922831f7;
    address internal constant BU_CL100 = 0x69239431D586a3a0E70AE690097F1099939bB17f;
    address internal constant ETHBTC_META = 0xC33235a717fD6083cD597d6d64bE8576b7886222;
    address internal constant USDC_META = 0xD7eD7F0360D7eb1580Df4dcCa2eC3c642c253CC1;

    function _feedEth() internal pure returns (FeedConfig memory) {
        return FeedConfig({feed: BaseAddresses.FEED_ETH_USD, feedDecimals: 8, tokenDecimals: 18, maxStaleness: 4_500});
    }

    function _feedUsdc() internal pure returns (FeedConfig memory) {
        return FeedConfig({feed: BaseAddresses.FEED_USDC_USD, feedDecimals: 8, tokenDecimals: 6, maxStaleness: 90_000});
    }

    function run() external {
        require(block.chainid == 8453, "BASE_MAINNET_ONLY");

        uint256 pk = vm.envOr("PRIVATE_KEY", uint256(0));
        if (pk != 0) vm.startBroadcast(pk);
        else vm.startBroadcast();

        (, address sender,) = vm.readCallers();

        // 1. Seed UsdcMetaVaultV4 (25 USDC) if not yet seeded
        if (UsdcMetaVaultV4(USDC_META).totalSupply() == 0) {
            if (IERC20(BaseAddresses.USDC).allowance(sender, USDC_META) < 25_000_000) {
                IERC20(BaseAddresses.USDC).approve(USDC_META, 25_000_000);
            }
            UsdcMetaVaultV4(USDC_META).depositUsdc(25_000_000, 1, sender);
        }

        // 2. Deploy 3 Immutable FreevertMetaOracles (1.00% haircut) + FreevertSelfRepayController
        FreevertMetaOracle oracleUsdcMeta = new FreevertMetaOracle(
            USDC_META, BaseAddresses.USDC, _feedUsdc(), BaseAddresses.SEQ_UPTIME_FEED, ORACLE_HAIRCUT_BPS
        );
        FreevertMetaOracle oracleEthBtcUsdc = new FreevertMetaOracle(
            ETHBTC_META, BaseAddresses.USDC, _feedUsdc(), BaseAddresses.SEQ_UPTIME_FEED, ORACLE_HAIRCUT_BPS
        );
        FreevertMetaOracle oracleEthBtcWeth = new FreevertMetaOracle(
            ETHBTC_META, BaseAddresses.WETH, _feedEth(), BaseAddresses.SEQ_UPTIME_FEED, ORACLE_HAIRCUT_BPS
        );

        FreevertSelfRepayController controller = new FreevertSelfRepayController(
            MorphoBaseAddresses.MORPHO_BLUE,
            BaseAddresses.USDC,
            BaseAddresses.WETH,
            USDC_META,
            ETHBTC_META,
            MorphoBaseAddresses.ADAPTIVE_CURVE_IRM,
            address(oracleUsdcMeta),
            address(oracleEthBtcUsdc),
            address(oracleEthBtcWeth),
            MorphoBaseAddresses.LLTV_770,
            MorphoBaseAddresses.LLTV_770,
            MorphoBaseAddresses.LLTV_860
        );

        // 3. Create all 3 permissionless Morpho Blue markets
        IMorpho morpho = IMorpho(MorphoBaseAddresses.MORPHO_BLUE);
        _createIfMissing(morpho, controller.marketParamsOf(controller.MARKET_ID_USDC_META()));
        _createIfMissing(morpho, controller.marketParamsOf(controller.MARKET_ID_ETHBTC_USDC()));
        _createIfMissing(morpho, controller.marketParamsOf(controller.MARKET_ID_ETHBTC_WETH()));

        vm.stopBroadcast();

        // 4. Verify live block-1 oracle prices > 0
        uint256 p1 = oracleUsdcMeta.price();
        uint256 p2 = oracleEthBtcUsdc.price();
        uint256 p3 = oracleEthBtcWeth.price();
        require(p1 > 0 && p2 > 0 && p3 > 0, "ORACLE_ZERO_PRICE");

        console2.log("=== FREEVERT v4 + MORPHO SELF-REPAY LIVE ON BASE MAINNET ===");
        console2.log("oracleUsdcMetaV4    :", address(oracleUsdcMeta));
        console2.log("oracleEthBtcUsdcV4  :", address(oracleEthBtcUsdc));
        console2.log("oracleEthBtcWethV4  :", address(oracleEthBtcWeth));
        console2.log("selfRepayController :", address(controller));
        console2.log("Live price fvMETA-USDC/USDC   :", p1);
        console2.log("Live price fvMETA-ETHBTC/USDC :", p2);
        console2.log("Live price fvMETA-ETHBTC/WETH :", p3);

        // 5. Persist canonical Base Mainnet v4 deployment manifest
        string memory obj = "v4";
        vm.serializeUint(obj, "chainId", block.chainid);
        vm.serializeUint(obj, "deployBlock", block.number);
        vm.serializeString(obj, "protocolVersion", "v4-freevert");
        vm.serializeAddress(obj, "ethBtcCl1Core", EB_CL1);
        vm.serializeAddress(obj, "ethBtcCl10Core", EB_CL10);
        vm.serializeAddress(obj, "ethUsdcCl50Core", EU_CL50);
        vm.serializeAddress(obj, "ethUsdcCl100Core", EU_CL100);
        vm.serializeAddress(obj, "btcUsdcCl50Core", BU_CL50);
        vm.serializeAddress(obj, "btcUsdcCl100Core", BU_CL100);
        vm.serializeAddress(obj, "ethBtcMetaVault", ETHBTC_META);
        vm.serializeAddress(obj, "usdcMetaVault", USDC_META);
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

    function _createIfMissing(IMorpho morpho, MarketParams memory mp) internal {
        Id id = MorphoBaseAddresses.marketId(mp);
        if (morpho.market(id).lastUpdate == 0) {
            morpho.createMarket(mp);
        }
    }
}
