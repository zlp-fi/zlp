// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {StrategyParams, YieldModeConfig} from "./interfaces/IAeroALM.sol";
import {VaultFactory} from "./VaultFactory.sol";

/// @title BaseAddresses
/// @notice Verified canonical Base Mainnet (Chain ID 8453) addresses & Flagship strategy configurations.
library BaseAddresses {
    // Aero MetaDEX03 Core & Periphery
    address internal constant AERO = 0x3f5bF3EdAc59d650D8fDf9657a71F2f904A3a4Ee;
    address internal constant XAERO = 0x6CdDa0E730744DC6fF67654B35350Adad05EceE7;
    address internal constant ROOT_EMISSIONS_HANDLER = 0x8C37F30F3c8fd48bEddb14086fa5148291D422C3;
    address internal constant CL_FACTORY = 0x9CB220581b91b0C83223012FE69688b92aD07a76;
    address internal constant DYNAMIC_SWAP_FEE_HOOK = 0xC0ed888AfE87ed1AcF01D9f19bB850159e3ce434;
    address internal constant CL_GAUGE_FACTORY = 0xf437f62053ACB121665b8fDBfeA8F214FB8E589d;
    address internal constant NFT = 0x4857DB576eE0e45F10525eC59527BfD10beeC60b;
    address internal constant LEAF_VOTER = 0x382409fad8503FbCdbB27A4211551fa03e884078;
    address internal constant CL_POOL_TAPE = 0x27D5EB73e7406675F6B0CbD037490ec3dba935a4;
    address internal constant CL_GAUGE_TAPE = 0x0575b823C22585f1828BBc133d5e522A8499165C;
    address internal constant SWAP_ROUTER = 0x9Ee35Bf1bd69a03c6F0393582030fCe8Bb93D418;

    // Base Infrastructure & Assets
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address internal constant MULTICALL3 = 0xcA11bde05977b3631167028862bE2a173976CA11;
    address internal constant WETH = 0x4200000000000000000000000000000000000006;
    address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;

    // Canonical Pools
    address internal constant POOL_WETH_USDC_CL100 = 0x2A430bEbD2082d8e05D56d64DEDE8944279bbC24;
    address internal constant POOL_WETH_USDC_CL50 = 0x4A7af46bC8aBc00048c6c7920a1488DAF568366c;
    address internal constant POOL_USDC_CBBTC_CL100 = 0x784E539F15Ca2D19449a6311c5dAb6cF37d8f1ba;
    address internal constant POOL_USDC_CBBTC_CL50 = 0x42609aA1E58C5dD7E5a012DC74118fFf975F0Eac;
    address internal constant POOL_WETH_CBBTC_CL10 = 0xbB5507DaaE822ba89C4dA61BbfDf4b49a1666BAc;
    address internal constant POOL_WETH_CBBTC_CL1 = 0xeC3c3755b9DED4a2960ef50C9b48C1694CE274C2;
    address internal constant POOL_AERO_WETH_CL200 = 0xc85D5CB72d1aaD6f152A8decAd228AE4A59Ac9B3;
    address internal constant POOL_AERO_USDC_CL100 = 0x422dF9aa896e883c9CDcBad309C0785b7364A1cF;

    // Chainlink Feeds (Base Mainnet)
    address internal constant SEQ_UPTIME_FEED = 0xBCF85224fc0756B9Fa45aA7892530B47e10b6433;
    address internal constant FEED_ETH_USD = 0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70;
    address internal constant FEED_CBBTC_USD = 0x07DA0E54543a844a80ABE69c8A12F22B3aA59f9D;
    address internal constant FEED_USDC_USD = 0x7e860098F58bBFC8648a4311b374B1D669a2bc6B;
    address internal constant FEED_AERO_USD = 0x4EC5970fC728C5f65ba413992CD5fF6FD70fcfF0;

    function canonicalFeedsArray() internal pure returns (VaultFactory.CanonicalFeedInit[] memory feeds) {
        feeds = new VaultFactory.CanonicalFeedInit[](4);
        feeds[0] = VaultFactory.CanonicalFeedInit({token: WETH, feed: FEED_ETH_USD, maxStaleness: 4500});
        feeds[1] = VaultFactory.CanonicalFeedInit({token: CBBTC, feed: FEED_CBBTC_USD, maxStaleness: 4500});
        feeds[2] = VaultFactory.CanonicalFeedInit({token: USDC, feed: FEED_USDC_USD, maxStaleness: 90_000});
        // P9-F01 Fix: Chainlink AERO/USD on Base Mainnet runs an 86,400s (24h) heartbeat + 0.50% deviation threshold (same class as USDC/USD)
        feeds[3] = VaultFactory.CanonicalFeedInit({token: AERO, feed: FEED_AERO_USD, maxStaleness: 90_000});
    }

    function flagshipEthUsdcParams() internal pure returns (StrategyParams memory) {
        return StrategyParams({
            halfWidthTicks: 300,
            twapWindow: 1800,
            maxDeviationTicks: 50,
            cooldown: 900,
            maxSwapBps: 5500,
            maxSlippageBps: 50, // M-05(B) Fix: clears live Base DynamicSwapFeeHook 30 bps cap + Chainlink lag (auction starts at 0 bps)
            skewK: 0,
            yieldMode: YieldModeConfig.AUTO,
            aeroHopPool: address(0),
            crashDelay: 21_600,
            crashVelocityTicks: 300
        });
    }

    function flagshipBtcUsdcParams() internal pure returns (StrategyParams memory) {
        return StrategyParams({
            halfWidthTicks: 300,
            twapWindow: 1800,
            maxDeviationTicks: 50,
            cooldown: 900,
            maxSwapBps: 5500,
            maxSlippageBps: 50, // M-05(B) Fix: clears live Base DynamicSwapFeeHook 30 bps cap + Chainlink lag (auction starts at 0 bps)
            skewK: 0,
            yieldMode: YieldModeConfig.AUTO,
            aeroHopPool: address(0),
            crashDelay: 14_400, // 1d: universal 4h OOR confirmation (+12%/yr on 365d data, wins 3/4 quarters)
            crashVelocityTicks: 1
        });
    }

    function wideBtcUsdcBunkerParams() internal pure returns (StrategyParams memory) {
        return StrategyParams({
            halfWidthTicks: 4_000, // +/-40.0% volatility bunker (~13x lower LVR during crashes/winters)
            twapWindow: 1800,
            maxDeviationTicks: 50,
            cooldown: 900,
            maxSwapBps: 5500,
            maxSlippageBps: 50,
            skewK: 0,
            yieldMode: YieldModeConfig.AUTO,
            aeroHopPool: address(0),
            crashDelay: 14_400,
            crashVelocityTicks: 1
        });
    }

    /// @notice Backtest-locked on 365-day ETH/BTC hourly data (27.3% pair vol, 0.893 corr, 8,755 bars) + 24-day live Base CL1/CL10 tape:
    ///         +/-1.5% (150t) + universal 6h OOR confirmation (`crashVelocityTicks = 1`) dominates 4h-2pct by +12.9%/yr across all 4 quarters.
    function flagshipEthBtcParams() internal pure returns (StrategyParams memory) {
        return StrategyParams({
            halfWidthTicks: 150,
            twapWindow: 1800,
            maxDeviationTicks: 40,
            cooldown: 900,
            maxSwapBps: 5500,
            maxSlippageBps: 60, // M-05(B) Fix: clears live Base ETH/BTC DynamicSwapFeeHook 44 bps cap (auction starts at 0 bps)
            skewK: 0,
            yieldMode: YieldModeConfig.AUTO,
            aeroHopPool: address(0),
            crashDelay: 21_600,
            crashVelocityTicks: 1
        });
    }

    function wideEthBtcBunkerParams() internal pure returns (StrategyParams memory) {
        return StrategyParams({
            halfWidthTicks: 2_500, // +/-25.0% ETH/BTC volatility bunker (~16x lower LVR during decoupling regimes)
            twapWindow: 1800,
            maxDeviationTicks: 40,
            cooldown: 900,
            maxSwapBps: 5500,
            maxSlippageBps: 60,
            skewK: 0,
            yieldMode: YieldModeConfig.AUTO,
            aeroHopPool: address(0),
            crashDelay: 21_600,
            crashVelocityTicks: 1
        });
    }
}
