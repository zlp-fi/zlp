// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {ICLPool, ICLSwapCallback} from "../src/interfaces/IAeroCL.sol";
import {ICLGaugeFactory, ICLGaugeTape} from "../src/interfaces/IAeroGaugeAndTape.sol";
import {IAggregatorV3} from "../src/interfaces/IExternalInfra.sol";
import {ICoreVault, IVaultFactory} from "../src/interfaces/IAeroALM.sol";
import {BaseAddresses} from "../src/BaseAddresses.sol";
import {StrategyMathLib} from "../src/libraries/StrategyMathLib.sol";
import {CoreVaultDeployer, AutoVaultDeployer} from "../src/Deployers.sol";
import {VaultFactory} from "../src/VaultFactory.sol";
import {VaultRouter} from "../src/VaultRouter.sol";
import {UsdcMetaVault} from "../src/UsdcMetaVault.sol";

contract MetaForkPoolTrader is ICLSwapCallback {
    function generatePoolVolume(address pool, uint256 rounds, int256 amount0In, int256 amount1In) external {
        uint160 minSqrt = StrategyMathLib.MIN_SQRT_RATIO + 1;
        uint160 maxSqrt = StrategyMathLib.MAX_SQRT_RATIO - 1;
        for (uint256 i = 0; i < rounds; ++i) {
            ICLPool(pool).swap(address(this), true, amount0In, minSqrt, "");
            ICLPool(pool).swap(address(this), false, amount1In, maxSqrt, "");
        }
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external override {
        if (amount0Delta > 0) IERC20(ICLPool(msg.sender).token0()).transfer(msg.sender, uint256(amount0Delta));
        if (amount1Delta > 0) IERC20(ICLPool(msg.sender).token1()).transfer(msg.sender, uint256(amount1Delta));
    }
}

contract UsdcMetaVaultForkTest is Test {
    // Actual Live Base Mainnet AeroALM Deployments
    address internal constant LIVE_FACTORY = 0x53215570614C001203b9141D4d19E80F0506a7bA;
    address internal constant LIVE_ROUTER = 0xA2C31D72E6Ac4E41287C7E630aAC97cb8AD3FaFe;
    address internal constant LIVE_ETH_USDC_CL100 = 0xEb635De4A78BE31B8FE01DA1eb2c6Ab3e5A688cB;
    address internal constant LIVE_BTC_USDC_CL100 = 0xfF9caa62cd72f95873E4bfeDC9E1d34DE8682275;
    address internal constant LIVE_ETH_BTC_CL10 = 0xd021E4932cfC0223959D984435Ba6afE8B2920B2;

    VaultFactory internal factory;
    VaultRouter internal router;
    UsdcMetaVault internal meta;
    MetaForkPoolTrader internal trader;

    address internal ethUsdcCl100Core;
    address internal ethUsdcCl50Core;
    address internal btcUsdcCl100Core;
    address internal btcUsdcCl50Core;
    address internal btcUsdcCl50WideCore;
    address internal ethBtcCl10Core;

    address internal alice = makeAddr("metaAlice");
    address internal bob = makeAddr("metaBob");
    address internal attacker = makeAddr("metaAttacker");

    function setUp() public {
        vm.createSelectFork("https://mainnet.base.org", 57_823_900);

        CoreVaultDeployer coreDep = new CoreVaultDeployer();
        AutoVaultDeployer autoDep = new AutoVaultDeployer();
        factory = new VaultFactory(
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
                coreDeployer: address(coreDep),
                autoDeployer: address(autoDep),
                flagshipPoolEthUsdc: BaseAddresses.POOL_WETH_USDC_CL100,
                flagshipPoolBtcUsdc: BaseAddresses.POOL_USDC_CBBTC_CL100,
                flagshipPoolEthBtc: BaseAddresses.POOL_WETH_CBBTC_CL10,
                feeds: BaseAddresses.canonicalFeedsArray()
            })
        );
        router = new VaultRouter(address(factory), BaseAddresses.WETH, BaseAddresses.PERMIT2);
        trader = new MetaForkPoolTrader();

        (ethUsdcCl100Core,) = factory.createVault(
            BaseAddresses.POOL_WETH_USDC_CL100,
            BaseAddresses.flagshipEthUsdcParams(),
            "AeroALM v2 ETH/USDC",
            "almV2-ETH-USDC"
        );
        (ethUsdcCl50Core,) = factory.createVault(
            BaseAddresses.POOL_WETH_USDC_CL50,
            BaseAddresses.flagshipEthUsdcParams(),
            "AeroALM v2 ETH/USDC CL50",
            "almV2-ETH-USDC-50"
        );
        (btcUsdcCl100Core,) = factory.createVault(
            BaseAddresses.POOL_USDC_CBBTC_CL100,
            BaseAddresses.flagshipBtcUsdcParams(),
            "AeroALM v2 BTC/USDC",
            "almV2-BTC-USDC"
        );
        (btcUsdcCl50Core,) = factory.createVault(
            BaseAddresses.POOL_USDC_CBBTC_CL50,
            BaseAddresses.flagshipBtcUsdcParams(),
            "AeroALM v2 BTC/USDC CL50",
            "almV2-BTC-USDC-50"
        );
        (btcUsdcCl50WideCore,) = factory.createVault(
            BaseAddresses.POOL_USDC_CBBTC_CL50,
            BaseAddresses.wideBtcUsdcBunkerParams(),
            "Freevert BTC/USDC CL50 Wide",
            "fvBTC-USDC-50W"
        );
        (ethBtcCl10Core,) = factory.createVault(
            BaseAddresses.POOL_WETH_CBBTC_CL10,
            BaseAddresses.flagshipEthBtcParams(),
            "AeroALM v2 ETH/BTC",
            "almV2-ETH-BTC"
        );

        deal(BaseAddresses.USDC, alice, 50_000e6);
        deal(BaseAddresses.USDC, bob, 50_000e6);
        deal(BaseAddresses.USDC, attacker, 100_000e6);

        deal(BaseAddresses.WETH, address(trader), 100_000 ether);
        deal(BaseAddresses.USDC, address(trader), 50_000_000e6);
        deal(BaseAddresses.CBBTC, address(trader), 5_000e8);

        // Settle 30m TWAP cleanly and pre-seed ETH/USDC CL100 & CL50 + BTC/USDC CL50 Wide
        _advance(10, 1805);

        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 5e6);
        router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 1e6, 35, 1, alice);
        router.zapInSingleToken(ethUsdcCl50Core, false, BaseAddresses.USDC, 1e6, 35, 1, alice);
        router.zapInSingleToken(btcUsdcCl50WideCore, false, BaseAddresses.USDC, 3e6, 60, 1, alice);
        vm.stopPrank();
        // Clear one-time genesis 370-block launch grace (70-block lockup + 300-block post-unlock grace)
        _advance(400, 10);

        address[5] memory cands = [
            ethUsdcCl100Core,
            ethUsdcCl50Core,
            btcUsdcCl100Core,
            btcUsdcCl50Core,
            btcUsdcCl50WideCore
        ];

        meta = new UsdcMetaVault(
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
    }

    function _advance(uint256 blocks, uint256 secs) internal {
        uint256 nextBlock = vm.getBlockNumber() + blocks;
        uint256 nextTs = vm.getBlockTimestamp() + secs;
        vm.roll(nextBlock);
        vm.warp(nextTs);
        _refreshFeeds(nextTs);
    }

    function _refreshFeeds(uint256 nowTs) internal {
        _refreshFeed(BaseAddresses.FEED_ETH_USD, nowTs);
        _refreshFeed(BaseAddresses.FEED_CBBTC_USD, nowTs);
        _refreshFeed(BaseAddresses.FEED_USDC_USD, nowTs);
        _refreshFeed(BaseAddresses.FEED_AERO_USD, nowTs);
        vm.mockCall(
            BaseAddresses.SEQ_UPTIME_FEED,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(0), nowTs - 7 days, nowTs, uint80(1))
        );
    }

    function _refreshFeed(address feed, uint256 nowTs) internal {
        (uint80 rId, int256 ans, uint256 sAt,, uint80 ansInR) = IAggregatorV3(feed).latestRoundData();
        vm.mockCall(
            feed,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(rId, ans, sAt, nowTs, ansInR)
        );
    }

    function test_GenesisDepositMultiUserWithdrawAndEmergencyExit() public {
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 1_000e6);
        uint256 aliceShares = meta.depositUsdc(1_000e6, 990e18, alice);
        vm.stopPrank();

        assertEq(aliceShares, 1_000e18 - meta.DEAD_SHARES());
        assertEq(meta.balanceOf(meta.DEAD_ADDRESS()), meta.DEAD_SHARES());

        UsdcMetaVault.MetaVaultSnapshot memory snap = meta.getMetaVaultSnapshot(alice);
        assertApproxEqRel(snap.sharePriceUsdcX18, 1e18, 0.005e18); // Within 0.5% of $1.0000

        // Bob deposits $2,000 USDC
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(meta), 2_000e6);
        uint256 bobShares = meta.depositUsdc(2_000e6, 1_980e18, bob);
        assertApproxEqRel(bobShares, 2_000e18, 0.005e18);

        // Advance blocks past 15s minStakeBlocks and withdraw half straight to pure USDC (0 approve needed!)
        _advance(100, 20);

        uint256 bobUsdcBefore = IERC20(BaseAddresses.USDC).balanceOf(bob);
        uint256 usdcOut = meta.withdrawUsdc(bobShares / 2, 990e6, bob);
        assertApproxEqRel(usdcOut, 1_000e6, 0.006e18);
        assertEq(IERC20(BaseAddresses.USDC).balanceOf(bob) - bobUsdcBefore, usdcOut);

        // Emergency raw exit for remaining half
        (, uint256 amt0,, uint256 amt1) = meta.emergencyWithdrawUnderlying(bobShares - (bobShares / 2), bob);
        assertTrue(amt0 > 0 || amt1 > 0);
        vm.stopPrank();
    }

    function _mockGaugeBoost(address coreVault, uint112 aeroPerSec) internal {
        address gauge = ICoreVault(coreVault).GAUGE();
        address gaugeTape = ICLGaugeFactory(BaseAddresses.CL_GAUGE_FACTORY).clGaugeTape();
        uint32 nowTs = uint32(vm.getBlockTimestamp());
        uint48[] memory secs = new uint48[](2);
        secs[0] = 900;
        secs[1] = 0;
        ICLGaugeTape.Observation[] memory obs = new ICLGaugeTape.Observation[](2);
        obs[0] = ICLGaugeTape.Observation({cumulativeEffective: 1_000e18, cumulativeCredited: 1_000e18, blockTimestamp: nowTs - 900});
        obs[1] = ICLGaugeTape.Observation({
            cumulativeEffective: 1_000e18 + aeroPerSec * 900,
            cumulativeCredited: 1_000e18 + aeroPerSec * 900,
            blockTimestamp: nowTs
        });
        vm.mockCall(
            gaugeTape,
            abi.encodeWithSelector(ICLGaugeTape.observe.selector, gauge, secs),
            abi.encode(obs)
        );
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, gauge),
            abi.encode(uint128(aeroPerSec) * 2)
        );
    }

    function test_TwinPoolAndCrossAssetRotationsWithAutoSeed() public {
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 2_000e6);
        meta.depositUsdc(2_000e6, 1_980e18, alice);
        vm.stopPrank();

        // 1. Twin Hop (ETH CL100 -> ETH CL50) after 15m cooldown when ETH CL50 gauge emissions beat CL100 by > +15%
        _advance(100, 910);
        _mockGaugeBoost(ethUsdcCl50Core, 2e18); // Realistic hot gauge rate on ETH CL50

        uint256 tvlBeforeTwin = meta.totalValueUsdX18();
        meta.rotate(1);
        assertEq(meta.activeIndex(), 1);
        assertEq(meta.totalRotations(), 1);
        uint256 tvlAfterTwin = meta.totalValueUsdX18();
        assertApproxEqRel(tvlAfterTwin, tvlBeforeTwin, 0.0015e18); // < 0.15% twin hop cost!
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 2. Cross-Asset Hop into UNSEEDED BTC/USDC CL50 (Index 3) after 24h v3 anti-churn cooldown (> +80% Net-of-LVR!)
        _advance(43_250, 86_450); // > 24h v3 cross-asset cooldown
        trader.generatePoolVolume(BaseAddresses.POOL_WETH_USDC_CL50, 1, 0.01 ether, 18e6);
        trader.generatePoolVolume(BaseAddresses.POOL_USDC_CBBTC_CL50, 1, 100e6, 0.0015e8);
        _mockGaugeBoost(btcUsdcCl50Core, 5e18); // Strong real gauge emissions on BTC CL50

        uint256 tvlBeforeBtc = meta.totalValueUsdX18();
        meta.rotate(3);
        assertEq(meta.activeIndex(), 3);
        assertGt(ICoreVault(btcUsdcCl50Core).totalSupply(), 0); // Self-seeded with $0.0026 deadLiq!
        // 24h accrued AERO profit is auto-compounded and locked in 6h anti-sandwich vest (INV-08); verify full NAV after 6h unlock!
        assertGt(meta.lockedProfitCoreShares(), 0, "24h compounded AERO profit locked in 6h vest");
        _advance(10_805, 21_610);
        assertGe(meta.totalValueUsdX18(), (tvlBeforeBtc * 9_960) / 10_000, "Full NAV (principal + 24h AERO) preserved within 40 bps");
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 3. v3 Security Regression: Rotating into out-of-bounds Index 5 MUST ALWAYS REVERT (5-slot USDC universe!)
        _advance(200, 7250);
        vm.expectRevert(
            abi.encodeWithSelector(
                UsdcMetaVault.RotationNotEligible.selector,
                "Invalid target in 5-slot USDC universe"
            )
        );
        meta.rotate(5);
        assertEq(meta.activeIndex(), 3);
    }

    function test_CompoundAeroAndSixHourAntiSandwichLock() public {
        _advance(100, 20); // exit initial setUp 15s minStakeBlocks lockup
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 5_000e6);
        meta.depositUsdc(5_000e6, 4_950e18, alice);
        vm.stopPrank();

        // Consolidate staging into Aero gauge just like the autonomous keeper does
        _advance(100, 20);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();

        // Advance 4 hours so real AERO emissions accrue in ETH/USDC CL100 gauge
        _advance(72_000, 14_400);

        uint256 sharePxBefore = meta.getMetaVaultSnapshot(address(0)).sharePriceUsdcX18;

        // C-01 Regression: JIT Attacker deposits $10,000 USDC right before manual compoundAero()
        // v3 auto-compounds & 6h-locks all accrued AERO BEFORE minting attacker shares!
        vm.startPrank(attacker);
        IERC20(BaseAddresses.USDC).approve(address(meta), 10_000e6);
        uint256 atkShares = meta.depositUsdc(10_000e6, 1, attacker);
        vm.stopPrank();

        assertGt(meta.cumulativeAeroCompounded(), 0, "Pre-deposit guard auto-compounded accrued AERO");
        assertGt(meta.lockedProfitCoreShares(), 0, "Auto-compounded AERO locked in 6h anti-sandwich vest");

        // Same-block sharePrice must NOT jump & immediate same-block attacker exit CANNOT steal accrued AERO!
        uint256 sharePxSameBlock = meta.getMetaVaultSnapshot(address(0)).sharePriceUsdcX18;
        assertLe(sharePxSameBlock, sharePxBefore + 1e12);

        vm.prank(attacker);
        uint256 atkOut = meta.withdrawUsdc(atkShares, 0, attacker);
        assertLe(atkOut, 10_000e6, "C-01: Same-block flash-deposit withdraw cannot extract accrued AERO");

        // Also verify standalone manual compoundAero() works cleanly on newly accrued emissions
        _advance(7_200, 14_400);
        (uint256 aeroSpent, uint256 coreAdded) = meta.compoundAero();
        assertGt(aeroSpent, 0);
        assertGt(coreAdded, 0);

        // After 6 hours, 100% of compounded AERO unlocks to loyal holder Alice!
        _advance(100_000, 21_601);
        assertEq(meta.lockedProfitCoreShares(), 0);
        assertGt(meta.getMetaVaultSnapshot(alice).sharePriceUsdcX18, sharePxBefore);
    }
}
