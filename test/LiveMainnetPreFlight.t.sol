// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {ICLPool, ICLFactory, IDynamicSwapFeeHook} from "../src/interfaces/IAeroCL.sol";
import {ICLGaugeFactory, ICLPoolTape} from "../src/interfaces/IAeroGaugeAndTape.sol";
import {IAggregatorV3} from "../src/interfaces/IExternalInfra.sol";
import {ICoreVault, FeedConfig} from "../src/interfaces/IAeroALM.sol";
import {BaseAddresses} from "../src/BaseAddresses.sol";
import {OracleGuardLib} from "../src/libraries/OracleGuardLib.sol";
import {CoreVaultDeployer, AutoVaultDeployer} from "../src/Deployers.sol";
import {VaultFactory} from "../src/VaultFactory.sol";
import {VaultRouter} from "../src/VaultRouter.sol";
import {VaultLens} from "../src/VaultLens.sol";
import {UsdcMetaVault} from "../src/UsdcMetaVault.sol";
import {EthBtcMetaVault} from "../src/EthBtcMetaVault.sol";
import {IWETH9} from "../src/interfaces/IExternalInfra.sol";
import {FreevertSeedSwapHelper} from "../script/DeployFreevertV3Mainnet.s.sol";

/// @title LiveMainnetPreFlightTest
/// @notice End-to-end pre-deployment verification against LIVE Base Mainnet head (unpinned latest block):
///         1. Verifies every canonical address, pool, tickSpacing, live gauge, DynamicSwapFeeHook feeCap,
///            CLPoolTape 4h observation depth, and Chainlink feed freshness on live Base.
///         2. Executes full Freevert v3 deployment + warm-seeding + immediate real user lifecycle
///            (MetaVault deposit/pokeVolatility/withdraw, CoreVault Router zap/toggleAutoCompound/withdraw, VaultLens).
contract LiveMainnetPreFlightTest is Test {
    function setUp() public {
        vm.createSelectFork("https://mainnet.base.org");
    }

    function _assertPool(
        address pool,
        address expectedA,
        address expectedB,
        int24 expectedTickSpacing,
        uint256 maxSlippageBps,
        bool checkGaugeAndTape
    ) internal view {
        address t0 = ICLPool(pool).token0();
        address t1 = ICLPool(pool).token1();
        assertTrue(
            (t0 == expectedA && t1 == expectedB) || (t0 == expectedB && t1 == expectedA),
            "Pool pair mismatch"
        );
        int24 ts = ICLPool(pool).tickSpacing();
        assertEq(ts, expectedTickSpacing, "Pool tickSpacing mismatch");

        // Verify pool matches canonical CLFactory
        assertEq(ICLFactory(BaseAddresses.CL_FACTORY).getPool(t0, t1, ts), pool, "Pool != CLFactory.getPool");

        // Verify DynamicSwapFeeHook feeCap <= flagship maxSlippageBps
        if (maxSlippageBps > 0) {
            (uint24 baseFee, uint24 feeCap,) =
                IDynamicSwapFeeHook(BaseAddresses.DYNAMIC_SWAP_FEE_HOOK).dynamicFeeConfig(pool);
            uint256 effectiveCap = feeCap > 0
                ? uint256(feeCap)
                : IDynamicSwapFeeHook(BaseAddresses.DYNAMIC_SWAP_FEE_HOOK).defaultFeeCap();
            uint256 feeCapBps = effectiveCap / 100;
            console2.log("Pool baseFee (ppm) / feeCap (ppm):", baseFee, effectiveCap);
            assertLe(feeCapBps, maxSlippageBps, "DynamicSwapFeeHook feeCap exceeds flagship maxSlippageBps!");
        }

        if (checkGaugeAndTape) {
            address gauge = ICLPool(pool).gauge();
            assertTrue(gauge != address(0), "Missing gauge");
            assertTrue(ICLGaugeFactory(BaseAddresses.CL_GAUGE_FACTORY).isGauge(gauge), "Pool gauge not in factory");
            uint128 cap = ICLGaugeFactory(BaseAddresses.CL_GAUGE_FACTORY).emissionCap(gauge);
            console2.log("Live gauge emissionCap:", cap);

            // Verify CLPoolTape 4h observation works and gas is cheap (< 150k)
            uint48[] memory agos = new uint48[](2);
            agos[0] = 14_400;
            agos[1] = 0;
            uint256 g0 = gasleft();
            ICLPoolTape.Observation[] memory obs = ICLPoolTape(BaseAddresses.CL_POOL_TAPE).observe(pool, agos);
            uint256 gasUsed = g0 - gasleft();
            assertEq(obs.length, 2, "Tape observe length");
            assertGt(obs[1].blockTimestamp, obs[0].blockTimestamp, "Tape 4h observation not distinct");
            assertLt(gasUsed, 150_000, "CLPoolTape 4h observe gas unexpectedly high");
            console2.log("CLPoolTape 4h observe gas / closeTick delta:", gasUsed);
            console2.logInt(int256(obs[1].closeTick) - int256(obs[0].closeTick));
        }
    }

    function test_PreFlight_VerifyAllLiveBaseAddressesPoolsFeedsAndDeploymentLifecycle() public {
        assertEq(block.chainid, 8453, "Not Base Mainnet");
        console2.log("Live Base head block:", block.number, "ts:", block.timestamp);

        // 1. Verify all 5 flagship pools + 3 bridge/hop pools against live Base CLFactory, gauges, DynamicSwapFeeHook & Tape
        _assertPool(BaseAddresses.POOL_WETH_USDC_CL100, BaseAddresses.WETH, BaseAddresses.USDC, 100, 50, true);
        _assertPool(BaseAddresses.POOL_WETH_USDC_CL50, BaseAddresses.WETH, BaseAddresses.USDC, 50, 50, true);
        _assertPool(BaseAddresses.POOL_USDC_CBBTC_CL100, BaseAddresses.USDC, BaseAddresses.CBBTC, 100, 50, true);
        _assertPool(BaseAddresses.POOL_USDC_CBBTC_CL50, BaseAddresses.USDC, BaseAddresses.CBBTC, 50, 50, true);
        _assertPool(BaseAddresses.POOL_WETH_CBBTC_CL10, BaseAddresses.WETH, BaseAddresses.CBBTC, 10, 60, true);
        _assertPool(BaseAddresses.POOL_WETH_CBBTC_CL1, BaseAddresses.WETH, BaseAddresses.CBBTC, 1, 0, false);
        _assertPool(BaseAddresses.POOL_AERO_WETH_CL200, BaseAddresses.AERO, BaseAddresses.WETH, 200, 0, false);
        _assertPool(BaseAddresses.POOL_AERO_USDC_CL100, BaseAddresses.AERO, BaseAddresses.USDC, 100, 0, false);

        // 2. Verify live Chainlink Sequencer & all 4 price feeds are fresh and sane
        (, int256 seqAns, uint256 seqStartedAt,,) = IAggregatorV3(BaseAddresses.SEQ_UPTIME_FEED).latestRoundData();
        assertEq(seqAns, 0, "Base Sequencer reported DOWN");
        assertGt(block.timestamp - seqStartedAt, 3_600, "Base Sequencer still in grace period");

        VaultFactory.CanonicalFeedInit[] memory feeds = BaseAddresses.canonicalFeedsArray();
        for (uint256 i = 0; i < feeds.length; ++i) {
            (, int256 ans,, uint256 updatedAt,) = IAggregatorV3(feeds[i].feed).latestRoundData();
            assertGt(ans, 0, "Chainlink non-positive answer");
            assertLe(block.timestamp - updatedAt, feeds[i].maxStaleness, "Chainlink feed stale vs configured maxStaleness");
            console2.log("Feed idx / price (1e8) / age (s):", i, uint256(ans), block.timestamp - updatedAt);
        }

        // P7-A-M01 Live Check: verify tryReadAeroPriceWithFallback works on LIVE unpinned POOL_AERO_WETH_CL200 (card=1000, <2h span)
        (, int256 ethAns,,,) = IAggregatorV3(BaseAddresses.FEED_ETH_USD).latestRoundData();
        FeedConfig memory staleAeroFeed = FeedConfig({feed: address(0), maxStaleness: 4500, feedDecimals: 8, tokenDecimals: 18});
        uint256 liveFallbackAero = OracleGuardLib.tryReadAeroPriceWithFallback(
            staleAeroFeed, BaseAddresses.AERO, BaseAddresses.POOL_AERO_WETH_CL200, uint256(ethAns) * 1e10
        );
        console2.log("Live AERO/WETH TWAP fallback price (1e18):", liveFallbackAero);
        assertGt(liveFallbackAero, 1e16, "P7-A-M01: live POOL_AERO_WETH_CL200 fallback must return positive AERO price");

        // 3. Execute exact DeployFreevertV3Mainnet sequence on live Base head
        address deployer = makeAddr("livePreFlightDeployer");
        vm.deal(deployer, 0.1 ether);

        vm.startPrank(deployer);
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

        (address eth100,) = factory.createVault(
            BaseAddresses.POOL_WETH_USDC_CL100, BaseAddresses.flagshipEthUsdcParams(), "Freevert WETH/USDC CL100", "fvETH-USDC-100"
        );
        (address eth50,) = factory.createVault(
            BaseAddresses.POOL_WETH_USDC_CL50, BaseAddresses.flagshipEthUsdcParams(), "Freevert WETH/USDC CL50", "fvETH-USDC-50"
        );
        (address btc100,) = factory.createVault(
            BaseAddresses.POOL_USDC_CBBTC_CL100, BaseAddresses.flagshipBtcUsdcParams(), "Freevert cbBTC/USDC CL100", "fvBTC-USDC-100"
        );
        (address btc50,) = factory.createVault(
            BaseAddresses.POOL_USDC_CBBTC_CL50, BaseAddresses.flagshipBtcUsdcParams(), "Freevert cbBTC/USDC CL50", "fvBTC-USDC-50"
        );
        (address btc50Wide,) = factory.createVault(
            BaseAddresses.POOL_USDC_CBBTC_CL50, BaseAddresses.wideBtcUsdcBunkerParams(), "Freevert cbBTC/USDC CL50 Wide", "fvBTC-USDC-50W"
        );
        (address ethBtc1,) = factory.createVault(
            BaseAddresses.POOL_WETH_CBBTC_CL1, BaseAddresses.flagshipEthBtcParams(), "Freevert WETH/cbBTC CL1", "fvETH-BTC-1"
        );
        (address ethBtc10,) = factory.createVault(
            BaseAddresses.POOL_WETH_CBBTC_CL10, BaseAddresses.flagshipEthBtcParams(), "Freevert WETH/cbBTC CL10", "fvETH-BTC-10"
        );
        (address ethBtc1Wide,) = factory.createVault(
            BaseAddresses.POOL_WETH_CBBTC_CL1, BaseAddresses.wideEthBtcBunkerParams(), "Freevert WETH/cbBTC CL1 Wide", "fvETH-BTC-1W"
        );
        (address ethBtc10Wide,) = factory.createVault(
            BaseAddresses.POOL_WETH_CBBTC_CL10, BaseAddresses.wideEthBtcBunkerParams(), "Freevert WETH/cbBTC CL10 Wide", "fvETH-BTC-10W"
        );

        address[5] memory cands = [eth100, eth50, btc100, btc50, btc50Wide];
        UsdcMetaVault meta = new UsdcMetaVault(
            UsdcMetaVault.InitParams({
                factory: address(factory),
                router: address(router),
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                bridgeWethCbBtc: BaseAddresses.POOL_WETH_CBBTC_CL1,
                bridgeWethCbBtcAlt: BaseAddresses.POOL_WETH_CBBTC_CL10,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: cands,
                initialActiveIndex: 0
            })
        );

        address[4] memory ebCands = [ethBtc1, ethBtc10, ethBtc1Wide, ethBtc10Wide];
        EthBtcMetaVault ebMeta = new EthBtcMetaVault(
            EthBtcMetaVault.InitParams({
                factory: address(factory),
                router: address(router),
                usdc: BaseAddresses.USDC,
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                bridgeWethCbBtc: BaseAddresses.POOL_WETH_CBBTC_CL1,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: ebCands,
                initialActiveIndex: 0
            })
        );

        // Warm-seed all 9 CoreVaults + both MetaVaults exactly like DeployFreevertV3Mainnet
        FreevertSeedSwapHelper helper = new FreevertSeedSwapHelper();
        uint256 usdcBought = helper.swapEthForUsdc{value: 0.012 ether}(deployer, 12_000_000);
        console2.log("Live swap 0.012 ETH -> USDC:", usdcBought);

        IERC20(BaseAddresses.USDC).approve(address(router), type(uint256).max);
        router.zapInSingleToken(eth100, false, BaseAddresses.USDC, 500_000, 60, 1, deployer);
        router.zapInSingleToken(eth50, false, BaseAddresses.USDC, 500_000, 60, 1, deployer);
        router.zapInSingleToken(btc100, false, BaseAddresses.USDC, 2_000_000, 60, 1, deployer);
        router.zapInSingleToken(btc50, false, BaseAddresses.USDC, 2_000_000, 60, 1, deployer);
        router.zapInSingleToken(btc50Wide, false, BaseAddresses.USDC, 3_000_000, 60, 1, deployer);
        router.zapInETH{value: 0.0015 ether}(ethBtc1, false, 60, 1, deployer);
        router.zapInETH{value: 0.0015 ether}(ethBtc10, false, 60, 1, deployer);
        router.zapInETH{value: 0.0015 ether}(ethBtc1Wide, false, 60, 1, deployer);
        router.zapInETH{value: 0.0015 ether}(ethBtc10Wide, false, 60, 1, deployer);

        uint256 metaSeed = IERC20(BaseAddresses.USDC).balanceOf(deployer);
        if (metaSeed > 5_000_000) metaSeed = 5_000_000;
        IERC20(BaseAddresses.USDC).approve(address(meta), metaSeed);
        meta.depositUsdc(metaSeed, 1, deployer);

        IWETH9(BaseAddresses.WETH).deposit{value: 0.003 ether}();
        IERC20(BaseAddresses.WETH).approve(address(ebMeta), 0.003 ether);
        ebMeta.depositWeth(0.003 ether, 2e18, deployer);
        vm.stopPrank();

        // 4. Verify immediate post-deploy real user lifecycle on LIVE Base head!
        address user = makeAddr("liveBaseUser");
        deal(BaseAddresses.USDC, user, 1_500e6);
        deal(BaseAddresses.WETH, user, 1 ether);

        // VaultLens returns all 9 Freevert vaults cleanly
        VaultLens.VaultSummary[] memory summaries = lens.getAllVaultSummaries(address(factory), user);
        assertEq(summaries.length, 9, "Expected 9 Freevert vaults");
        assertEq(IERC20Metadata(eth100).symbol(), "fvETH-USDC-100");
        assertEq(meta.symbol(), "fvMETA-USDC");
        assertEq(ebMeta.symbol(), "fvMETA-ETHBTC");

        // Both MetaVault snapshots work immediately on live state (5-slot USDC & 4-slot ETH/BTC)
        UsdcMetaVault.MetaVaultSnapshot memory snap0 = meta.getMetaVaultSnapshot(user);
        console2.log("Live UsdcMetaVault activeIdx / currentNetAprBps:");
        console2.logUint(snap0.activeIndex);
        console2.logInt(snap0.currentNetAprBps);
        assertGt(snap0.tvlUsdX18, 4e18, "UsdcMetaVault genesis TVL > $4");

        EthBtcMetaVault.EthBtcSnapshot memory ebSnap0 = ebMeta.getMetaVaultSnapshot(user);
        console2.log("Live EthBtcMetaVault activeIdx / currentNetAprBps:");
        console2.logUint(ebSnap0.activeIndex);
        console2.logInt(ebSnap0.currentNetAprBps);
        assertGt(ebSnap0.tvlUsdX18, 2e18, "EthBtcMetaVault genesis TVL > $2");

        // Real user deposits & withdraws cleanly in 4-slot EthBtcMetaVault (1-hop WETH!)
        vm.startPrank(user);
        IERC20(BaseAddresses.WETH).approve(address(ebMeta), type(uint256).max);
        uint256 ebUserSh = ebMeta.depositWeth(0.5 ether, 1, user);
        assertGt(ebUserSh, 0);
        uint256 ebWethOut = ebMeta.withdrawWeth(ebUserSh, 0.49 ether, user);
        assertGt(ebWethOut, 0.495 ether, "EthBtcMetaVault 1-hop WETH round-trip > 99%");
        vm.stopPrank();

        // Real user deposits $500 USDC into fvMETA-USDC, withdraws 50%, then withdraws 100%
        vm.startPrank(user);
        IERC20(BaseAddresses.USDC).approve(address(meta), type(uint256).max);
        uint256 userShares = meta.depositUsdc(500e6, 490e18, user);
        assertGt(userShares, 490e18, "Deposit slippage > 2%");

        uint256 half = userShares / 2;
        uint256 usdc1 = meta.withdrawUsdc(half, 245e6, user);
        uint256 usdc2 = meta.withdrawUsdc(userShares - half, 245e6, user);
        assertGt(usdc1 + usdc2, 495e6, "Round-trip MetaVault slippage > 1%");
        assertEq(meta.balanceOf(user), 0, "User residual MetaVault shares");

        // Real user zaps $250 into BTC/USDC CL100 CoreVault, toggles AutoCompound ON -> OFF, withdraws all
        IERC20(BaseAddresses.USDC).approve(address(router), type(uint256).max);
        uint256 btcCoreShares = router.zapInSingleToken(btc100, false, BaseAddresses.USDC, 250e6, 60, 1, user);
        address btcAuto = factory.autoVaultForCore(btc100);
        IERC20(btc100).approve(address(router), type(uint256).max);
        IERC20(btcAuto).approve(address(router), type(uint256).max);
        uint256 autoShares = router.toggleAutoCompound(btc100, true, btcCoreShares, user);
        assertGt(autoShares, 0);
        uint256 coreBack = router.toggleAutoCompound(btc100, false, autoShares, user);
        assertGt(coreBack, 0);
        (uint256 out0, uint256 out1) = router.withdrawToTokens(btc100, false, coreBack, 0, 0, false, false, user);
        assertTrue(out0 > 0 || out1 > 0, "BTC CoreVault withdrawal empty");
        vm.stopPrank();

        // Zero residual custody on router
        assertEq(IERC20(BaseAddresses.USDC).balanceOf(address(router)), 0);
        assertEq(IERC20(BaseAddresses.WETH).balanceOf(address(router)), 0);
        assertEq(IERC20(BaseAddresses.CBBTC).balanceOf(address(router)), 0);
        assertEq(IERC20(BaseAddresses.AERO).balanceOf(address(router)), 0);
        assertEq(address(router).balance, 0);
    }
}
