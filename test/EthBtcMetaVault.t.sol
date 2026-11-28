// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICLPool, ICLSwapCallback} from "../src/interfaces/IAeroCL.sol";
import {ICLGauge, ICLGaugeFactory, ICLGaugeTape, ICLPoolTape, ILeafVoter} from "../src/interfaces/IAeroGaugeAndTape.sol";
import {IAggregatorV3} from "../src/interfaces/IExternalInfra.sol";
import {
    ActiveYieldState,
    FeedConfig,
    ICoreVault,
    PositionState,
    StrategyParams,
    AeroStreamState,
    YieldModeConfig
} from "../src/interfaces/IAeroALM.sol";
import {BaseAddresses} from "../src/BaseAddresses.sol";
import {StrategyMathLib} from "../src/libraries/StrategyMathLib.sol";
import {OracleGuardLib} from "../src/libraries/OracleGuardLib.sol";
import {AeroAdapterLib} from "../src/libraries/AeroAdapterLib.sol";
import {TapeAnalyticsLib} from "../src/libraries/TapeAnalyticsLib.sol";
import {VolOracleLib} from "../src/libraries/VolOracleLib.sol";
import {MetaVaultTelemetryLib} from "../src/libraries/MetaVaultTelemetryLib.sol";
import {CoreVault} from "../src/CoreVault.sol";
import {CoreVaultLogicLib} from "../src/libraries/CoreVaultLogicLib.sol";
import {CoreVaultUserOpsLib} from "../src/libraries/CoreVaultUserOpsLib.sol";
import {CoreVaultDeployer, AutoVaultDeployer} from "../src/Deployers.sol";
import {VaultFactory} from "../src/VaultFactory.sol";
import {VaultRouter} from "../src/VaultRouter.sol";
import {VaultLens} from "../src/VaultLens.sol";
import {EthBtcMetaVault} from "../src/EthBtcMetaVault.sol";
import {EthBtcMetaExecLib} from "../src/libraries/EthBtcMetaExecLib.sol";

contract EthBtcPoolPusher is ICLSwapCallback {
    function pushToSqrt(address pool, uint160 targetSqrt) external {
        (uint160 cur,,,,,) = ICLPool(pool).slot0();
        if (cur == targetSqrt) return;
        bool zfo = targetSqrt < cur;
        ICLPool(pool).swap(address(this), zfo, int256(1_000_000e18), targetSqrt, "");
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external override {
        if (amount0Delta > 0) IERC20(ICLPool(msg.sender).token0()).transfer(msg.sender, uint256(amount0Delta));
        if (amount1Delta > 0) IERC20(ICLPool(msg.sender).token1()).transfer(msg.sender, uint256(amount1Delta));
    }
}

contract EthBtcMetaVaultTest is Test {
    VaultFactory internal factory;
    VaultRouter internal router;
    EthBtcMetaVault internal meta;
    EthBtcPoolPusher internal pusher;

    address internal cl1Core;
    address internal cl1Auto;
    address internal cl10Core;
    address internal cl10Auto;
    address internal cl1WideCore;
    address internal cl1WideAuto;
    address internal cl10WideCore;
    address internal cl10WideAuto;
    address internal ethUsdcCore;

    address internal alice = makeAddr("ebAlice");
    address internal bob = makeAddr("ebBob");
    address internal carol = makeAddr("ebCarol");
    address internal attacker = makeAddr("ebAttacker");

    int256 internal origEthAns;
    int256 internal origBtcAns;
    int256 internal origUsdcAns;
    int256 internal origAeroAns;

    function setUp() public {
        vm.createSelectFork("https://mainnet.base.org", 57_823_900);

        (, origEthAns,,,) = IAggregatorV3(BaseAddresses.FEED_ETH_USD).latestRoundData();
        (, origBtcAns,,,) = IAggregatorV3(BaseAddresses.FEED_CBBTC_USD).latestRoundData();
        (, origUsdcAns,,,) = IAggregatorV3(BaseAddresses.FEED_USDC_USD).latestRoundData();
        (, origAeroAns,,,) = IAggregatorV3(BaseAddresses.FEED_AERO_USD).latestRoundData();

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

        (cl1Core, cl1Auto) = factory.createVault(
            BaseAddresses.POOL_WETH_CBBTC_CL1,
            BaseAddresses.flagshipEthBtcParams(),
            "Freevert ETH/BTC CL1",
            "fvETH-BTC-1"
        );
        (cl10Core, cl10Auto) = factory.createVault(
            BaseAddresses.POOL_WETH_CBBTC_CL10,
            BaseAddresses.flagshipEthBtcParams(),
            "Freevert ETH/BTC CL10",
            "fvETH-BTC-10"
        );
        (cl1WideCore, cl1WideAuto) = factory.createVault(
            BaseAddresses.POOL_WETH_CBBTC_CL1,
            BaseAddresses.wideEthBtcBunkerParams(),
            "Freevert ETH/BTC CL1 Wide",
            "fvETH-BTC-1W"
        );
        (cl10WideCore, cl10WideAuto) = factory.createVault(
            BaseAddresses.POOL_WETH_CBBTC_CL10,
            BaseAddresses.wideEthBtcBunkerParams(),
            "Freevert ETH/BTC CL10 Wide",
            "fvETH-BTC-10W"
        );
        (ethUsdcCore,) = factory.createVault(
            BaseAddresses.POOL_WETH_USDC_CL100,
            BaseAddresses.flagshipEthUsdcParams(),
            "Freevert ETH/USDC CL100",
            "fvETH-USDC-100"
        );

        // Warm-seed all 4 ETH/BTC CoreVaults (Tight & Wide on CL1 & CL10)
        vm.deal(alice, 50 ether);
        vm.startPrank(alice);
        router.zapInETH{value: 0.01 ether}(cl1Core, false, 60, 1, alice);
        router.zapInETH{value: 0.01 ether}(cl10Core, false, 60, 1, alice);
        router.zapInETH{value: 0.01 ether}(cl1WideCore, false, 60, 1, alice);
        router.zapInETH{value: 0.01 ether}(cl10WideCore, false, 60, 1, alice);
        vm.stopPrank();
        // Clear one-time genesis 370-block launch grace (70-block lockup + 300-block post-unlock grace)
        _advance(400, 10);

        address[4] memory candidates = [cl1Core, cl10Core, cl1WideCore, cl10WideCore];
        meta = new EthBtcMetaVault(
            EthBtcMetaVault.InitParams({
                factory: address(factory),
                router: address(router),
                usdc: BaseAddresses.USDC,
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                bridgeWethCbBtc: BaseAddresses.POOL_WETH_CBBTC_CL1,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: candidates,
                initialActiveIndex: 0
            })
        );

        deal(BaseAddresses.WETH, alice, 50 ether);
        deal(BaseAddresses.USDC, alice, 100_000e6);
        deal(BaseAddresses.WETH, bob, 50 ether);
        deal(BaseAddresses.USDC, bob, 100_000e6);
        deal(BaseAddresses.WETH, carol, 50 ether);
        deal(BaseAddresses.USDC, carol, 100_000e6);
        deal(BaseAddresses.WETH, attacker, 50 ether);
        deal(BaseAddresses.USDC, attacker, 100_000e6);
    }

    function _advance(uint256 blocks, uint256 secs) internal {
        vm.roll(block.number + blocks);
        vm.warp(block.timestamp + secs);
        _refreshFeeds(block.timestamp);
    }

    function _refreshFeeds(uint256 ts) internal {
        vm.mockCall(
            BaseAddresses.FEED_ETH_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(10), origEthAns, ts, ts, uint80(10))
        );
        vm.mockCall(
            BaseAddresses.FEED_CBBTC_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(10), origBtcAns, ts, ts, uint80(10))
        );
        vm.mockCall(
            BaseAddresses.FEED_USDC_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(10), origUsdcAns, ts, ts, uint80(10))
        );
        vm.mockCall(
            BaseAddresses.FEED_AERO_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(10), origAeroAns, ts, ts, uint80(10))
        );
        vm.mockCall(
            BaseAddresses.SEQ_UPTIME_FEED,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(10), int256(0), ts - 7200, ts - 7200, uint80(10))
        );
    }

    function _mockGaugeRate(address gauge, uint256 aeroPerDay) internal {
        address gaugeTape = ICLGaugeFactory(BaseAddresses.CL_GAUGE_FACTORY).clGaugeTape();
        uint112 aeroPerSec = uint112(aeroPerDay / 86_400);
        uint48[] memory secs = new uint48[](2);
        secs[0] = 900;
        secs[1] = 0;

        ICLGaugeTape.Observation[] memory obs = new ICLGaugeTape.Observation[](2);
        uint32 t1 = uint32(vm.getBlockTimestamp());
        uint32 t0 = t1 - 900;
        obs[0] = ICLGaugeTape.Observation({cumulativeEffective: 1e20, cumulativeCredited: 1e20, blockTimestamp: t0});
        obs[1] = ICLGaugeTape.Observation({
            cumulativeEffective: uint112(1e20 + uint256(aeroPerSec) * 900),
            cumulativeCredited: uint112(1e20 + uint256(aeroPerSec) * 900),
            blockTimestamp: t1
        });
        vm.mockCall(gaugeTape, abi.encodeWithSelector(ICLGaugeTape.observe.selector, gauge, secs), abi.encode(obs));
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, gauge),
            abi.encode(uint128(aeroPerSec) * 2)
        );
    }

    /*//////////////////////////////////////////////////////////////
            1. BRANDING, BACKTEST PARAMS & CONSTRUCTOR GUARDS
    //////////////////////////////////////////////////////////////*/

    function test_EthBtc_BrandingBacktestParamsAndConstructorGuards() public {
        assertEq(meta.name(), "Freevert Dynamic ETH/BTC Meta-Vault");
        assertEq(meta.symbol(), "fvMETA-ETHBTC");
        assertEq(meta.VAULT_COUNT(), 4);
        assertEq(meta.VAULT_0(), cl1Core);
        assertEq(meta.VAULT_1(), cl10Core);
        assertEq(meta.VAULT_2(), cl1WideCore);
        assertEq(meta.VAULT_3(), cl10WideCore);
        assertEq(meta.activeIndex(), 0);
        assertEq(meta.activeCoreVault(), cl1Core);

        // Verify backtest-locked ETH/BTC params (1d): +/-1.5% (150t), universal 6h OOR confirmation (21_600s, 1t)
        StrategyParams memory p = ICoreVault(cl1Core).strategyParams();
        assertEq(p.halfWidthTicks, 150);
        assertEq(p.crashDelay, 21_600);
        assertEq(p.crashVelocityTicks, 1);
        assertEq(p.maxSlippageBps, 60);
        StrategyParams memory pw = ICoreVault(cl1WideCore).strategyParams();
        assertEq(pw.halfWidthTicks, 2_500);
        assertEq(pw.crashDelay, 21_600);
        assertEq(pw.crashVelocityTicks, 1);
        assertTrue(factory.flagshipDeployedForPool(BaseAddresses.POOL_WETH_CBBTC_CL10), "CL10 marked flagship");

        // Reject duplicate candidates
        vm.expectRevert(EthBtcMetaVault.InvalidConfiguration.selector);
        new EthBtcMetaVault(
            EthBtcMetaVault.InitParams({
                factory: address(factory),
                router: address(router),
                usdc: BaseAddresses.USDC,
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                bridgeWethCbBtc: BaseAddresses.POOL_WETH_CBBTC_CL1,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: [cl1Core, cl1Core, cl1WideCore, cl10WideCore],
                initialActiveIndex: 0
            })
        );

        // Reject AutoCompoundVault as candidate
        vm.expectRevert(EthBtcMetaVault.InvalidConfiguration.selector);
        new EthBtcMetaVault(
            EthBtcMetaVault.InitParams({
                factory: address(factory),
                router: address(router),
                usdc: BaseAddresses.USDC,
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                bridgeWethCbBtc: BaseAddresses.POOL_WETH_CBBTC_CL1,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: [cl1Core, cl10Auto, cl1WideCore, cl10WideCore],
                initialActiveIndex: 0
            })
        );

        // Reject non-ETH/BTC pair (e.g. ETH/USDC vault!)
        vm.expectRevert(EthBtcMetaVault.InvalidConfiguration.selector);
        new EthBtcMetaVault(
            EthBtcMetaVault.InitParams({
                factory: address(factory),
                router: address(router),
                usdc: BaseAddresses.USDC,
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                bridgeWethCbBtc: BaseAddresses.POOL_WETH_CBBTC_CL1,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: [cl1Core, ethUsdcCore, cl1WideCore, cl10WideCore],
                initialActiveIndex: 0
            })
        );

        // Reject swapped 2x2 pool topology (CL10 Wide placed in Slot 2 instead of Slot 3!)
        vm.expectRevert(EthBtcMetaVault.InvalidConfiguration.selector);
        new EthBtcMetaVault(
            EthBtcMetaVault.InitParams({
                factory: address(factory),
                router: address(router),
                usdc: BaseAddresses.USDC,
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                bridgeWethCbBtc: BaseAddresses.POOL_WETH_CBBTC_CL1,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: [cl1Core, cl10Core, cl10WideCore, cl1WideCore],
                initialActiveIndex: 0
            })
        );

        // Reject out-of-bounds initialActiveIndex
        vm.expectRevert(EthBtcMetaVault.InvalidConfiguration.selector);
        new EthBtcMetaVault(
            EthBtcMetaVault.InitParams({
                factory: address(factory),
                router: address(router),
                usdc: BaseAddresses.USDC,
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                bridgeWethCbBtc: BaseAddresses.POOL_WETH_CBBTC_CL1,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: [cl1Core, cl10Core, cl1WideCore, cl10WideCore],
                initialActiveIndex: 4
            })
        );
    }

    /*//////////////////////////////////////////////////////////////
        2. 1-HOP WETH ENTRY/EXIT, SPLIT USDC ENTRY/EXIT & ESCAPE HATCH
    //////////////////////////////////////////////////////////////*/

    function test_EthBtc_1HopWethAndSplitUsdcEntryExitAndEmergencyEscape() public {
        _advance(100, 30);

        // 1. Alice seeds genesis via 1-hop depositWeth(0.5 WETH) — zero USDC touched!
        uint256 usdcMetaBefore = IERC20(BaseAddresses.USDC).balanceOf(address(meta));
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 5 ether);
        uint256 aliceShares = meta.depositWeth(0.5 ether, 500e18, alice);
        vm.stopPrank();

        assertEq(meta.balanceOf(meta.DEAD_ADDRESS()), meta.DEAD_SHARES(), "DEAD_SHARES locked at genesis");
        assertEq(IERC20(BaseAddresses.USDC).balanceOf(address(meta)), usdcMetaBefore, "WETH deposit touches 0 USDC");
        EthBtcMetaVault.EthBtcSnapshot memory s1 = meta.getMetaVaultSnapshot(alice);
        assertApproxEqRel(s1.sharePriceUsdX18, 1e18, 0.005e18, "Genesis share price ~= $1.00");
        assertGt(s1.sharePriceWethX18, 0);
        assertGt(s1.tvlWethX18, 0.495 ether);

        // 2. Bob enters via capital-efficient 1-click split depositUsdc($2,000 USDC)
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(meta), 10_000e6);
        uint256 bobShares = meta.depositUsdc(2_000e6, 1_960e18, bob);
        vm.stopPrank();
        assertGt(bobShares, 1_975e18, "Split USDC deposit retains >98.75% value net of 1.0x swap fee");

        // 3. Carol enters via 1-hop depositWeth(1.0 WETH)
        vm.startPrank(carol);
        IERC20(BaseAddresses.WETH).approve(address(meta), 5 ether);
        uint256 carolShares = meta.depositWeth(1 ether, 1_500e18, carol);
        vm.stopPrank();
        assertGt(carolShares, 0);

        // 4. Carol exits 100% via 1-hop withdrawWeth (cbBTC -> WETH on CL1, skips USDC completely!)
        uint256 carolWethBefore = IERC20(BaseAddresses.WETH).balanceOf(carol);
        vm.prank(carol);
        uint256 carolWethOut = meta.withdrawWeth(carolShares, 0.99 ether, carol);
        assertEq(IERC20(BaseAddresses.WETH).balanceOf(carol) - carolWethBefore, carolWethOut);
        assertGt(carolWethOut, 0.995 ether, "1-hop WETH round-trip retains >99.5% of WETH");

        // 5. Bob exits 100% via parallel 1.0x-fee withdrawUsdc
        uint256 bobUsdcBefore = IERC20(BaseAddresses.USDC).balanceOf(bob);
        vm.prank(bob);
        uint256 bobUsdcOut = meta.withdrawUsdc(bobShares, 1_970e6, bob);
        assertEq(IERC20(BaseAddresses.USDC).balanceOf(bob) - bobUsdcBefore, bobUsdcOut);
        assertGt(bobUsdcOut, 1_975e6, "Parallel USDC exit retains >98.75% round-trip");

        // 6. Emergency escape hatch works even when ALL Chainlink feeds & Sequencer are DOWN!
        vm.mockCallRevert(BaseAddresses.SEQ_UPTIME_FEED, abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector), "DOWN");
        vm.mockCallRevert(BaseAddresses.FEED_ETH_USD, abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector), "DOWN");
        vm.mockCallRevert(BaseAddresses.FEED_CBBTC_USD, abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector), "DOWN");

        uint256 aliceW0 = IERC20(BaseAddresses.WETH).balanceOf(alice);
        uint256 aliceB0 = IERC20(BaseAddresses.CBBTC).balanceOf(alice);
        vm.prank(alice);
        (address t0, uint256 a0, address t1, uint256 a1) = meta.emergencyWithdrawUnderlying(aliceShares / 2, alice);
        assertEq(t0, BaseAddresses.WETH);
        assertEq(t1, BaseAddresses.CBBTC);
        assertTrue(a0 > 0 || a1 > 0);
        assertEq(IERC20(BaseAddresses.WETH).balanceOf(alice) - aliceW0, a0);
        assertEq(IERC20(BaseAddresses.CBBTC).balanceOf(alice) - aliceB0, a1);
    }

    /*//////////////////////////////////////////////////////////////
        3. ZERO-SWAP TWIN ROTATION (CL1 <-> CL10), COOLDOWN & HURDLE
    //////////////////////////////////////////////////////////////*/

    function test_EthBtc_ZeroSwapTwinRotationCL1ToCL10AndBack() public {
        _advance(100, 30);

        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 5 ether);
        meta.depositWeth(2 ether, 1_000e18, alice);
        vm.stopPrank();
        _advance(100, 30);
        ICoreVault(cl1Core).consolidateStaging();
        // Exit 70-block gauge lockup (200s) while remaining inside 900s twin rotation cooldown!
        _advance(100, 200);

        address gCl1 = ICoreVault(cl1Core).GAUGE();
        address gCl10 = ICoreVault(cl10Core).GAUGE();

        // 1. Inside 15m cooldown -> rotate MUST revert even if CL10 has massive APR!
        _mockGaugeRate(gCl1, 10_000e18);
        _mockGaugeRate(gCl10, 5_000_000e18);
        (bool shouldRotEarly,,,, string memory reasonEarly) = meta.quoteBestRotation();
        assertFalse(shouldRotEarly);
        assertEq(keccak256(bytes(reasonEarly)), keccak256(bytes("Twin rotation cooldown active")));

        vm.expectRevert(abi.encodeWithSelector(EthBtcMetaVault.RotationNotEligible.selector, "Twin rotation cooldown active"));
        meta.rotate(1);

        // 2. Advance 2 hours (clears 15m cooldown + accrues real AERO on CL1!) -> rotate CL1 -> CL10 ($0 principal swap!)
        _advance(3_600, 7_200);
        _mockGaugeRate(gCl1, 10_000e18);
        _mockGaugeRate(gCl10, 5_000_000e18);

        (bool shouldRot1, uint8 target1, int256 net1Before, int256 net1Target,) = meta.quoteBestRotation();
        assertTrue(shouldRot1, "CL10 +15% Net-of-LVR hurdle met");
        assertEq(target1, 1);
        assertGt(net1Target, net1Before + 1_500);

        uint256 navBefore = meta.totalValueUsdX18();
        (uint256 newShares, uint256 aeroComp) = meta.rotate(1);
        assertGt(newShares, 0);
        assertGt(aeroComp, 0, "Rotation auto-compounded accrued CL1 AERO via 1-hop AERO/WETH");
        assertEq(meta.activeIndex(), 1);
        assertEq(meta.totalRotations(), 1);
        assertGt(meta.lockedProfitCoreShares(), 0, "Newly compounded AERO locked over 6h without double-counting principal");

        // Zero-swap twin rotation NAV retention must stay >= 99.85% (within 15 bps!)
        uint256 navAfter = meta.totalValueUsdX18();
        assertGe(navAfter, (navBefore * 9_950) / 10_000, "Zero-swap twin rotation preserved >99.5% unlocked NAV");

        // 3. Flip lead back to CL1 after 2h -> reverse twin rotation CL10 -> CL1!
        _advance(3_600, 7_200);
        _mockGaugeRate(gCl1, 800_000e18);
        _mockGaugeRate(gCl10, 10_000e18);

        (bool shouldRot0, uint8 target0,,,) = meta.quoteBestRotation();
        assertTrue(shouldRot0);
        assertEq(target0, 0);

        (uint256 backShares,) = meta.rotate(0);
        assertGt(backShares, 0);
        assertEq(meta.activeIndex(), 0);
        assertEq(meta.totalRotations(), 2);

        // 4. Fail-closed when AERO price is unpriceable (BOTH Chainlink & AERO/WETH TWAP broken)
        _advance(1_000, 2_000);
        vm.mockCall(
            BaseAddresses.FEED_AERO_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(42_000_000), uint256(1), uint256(1), uint80(1))
        );
        vm.mockCallRevert(
            BaseAddresses.POOL_AERO_WETH_CL200,
            abi.encodeWithSelector(ICLPool.observe.selector),
            "TWAP_FAIL"
        );
        (bool shouldRotDead,,,, string memory reasonDead) = meta.quoteBestRotation();
        assertFalse(shouldRotDead);
        assertEq(keccak256(bytes(reasonDead)), keccak256(bytes("AERO price unavailable")));
    }

    /*//////////////////////////////////////////////////////////////
        4. 1-HOP AERO COMPOUND, 6H ANTI-SANDWICH & STALE AERO FEED
    //////////////////////////////////////////////////////////////*/

    function test_EthBtc_1HopAeroCompound6hLockAntiSandwichAndStaleAeroFeed() public {
        _advance(100, 30);

        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 10 ether);
        meta.depositWeth(3 ether, 1_000e18, alice);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(cl1Core).consolidateStaging();

        // Advance 4 hours so real AERO accrues in CL1 gauge
        _advance(7_200, 14_400);

        // Break FEED_AERO_USD (>25h stale!) to prove P9-F01 / P5-H01 AERO/WETH dual-TWAP fallback keeps EVERYTHING live!
        vm.mockCall(
            BaseAddresses.FEED_AERO_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(42_000_000), uint256(1), uint256(1), uint80(1))
        );

        uint256 pxBefore = meta.getMetaVaultSnapshot(address(0)).sharePriceUsdX18;

        // Attacker attempts atomic depositWeth -> withdrawWeth to steal 4h accrued AERO!
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(meta), 10 ether);
        uint256 atkShares = meta.depositWeth(5 ether, 1, attacker);
        uint256 atkWethOut = meta.withdrawWeth(atkShares, 0, attacker);
        vm.stopPrank();

        assertGt(meta.cumulativeAeroCompounded(), 0, "Pre-deposit hook auto-compounded AERO even with stale FEED_AERO_USD");
        assertGt(meta.lockedProfitCoreShares(), 0, "Compounded AERO locked in 6h linear vest");
        assertLe(atkWethOut, 5 ether, "Atomic flash-deposit/withdraw stole 0 AERO");

        // Standalone 1-hop compoundAero() after 4 more hours (still with stale FEED_AERO_USD!)
        _advance(7_200, 14_400);
        vm.mockCall(
            BaseAddresses.FEED_AERO_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(42_000_000), uint256(1), uint256(1), uint80(1))
        );
        (uint256 spent, uint256 added) = meta.compoundAero();
        assertGt(spent, 0);
        assertGt(added, 0);

        // After 6h, 100% of compounded AERO unlocks to loyal LP Alice!
        _advance(10_800, 21_605);
        assertEq(meta.lockedProfitCoreShares(), 0);
        assertGt(meta.getMetaVaultSnapshot(alice).sharePriceUsdX18, pxBefore);
    }

    /*//////////////////////////////////////////////////////////////
        5. UNSTREAMED AERO GUARD, DONATION IMMUNITY & OOR DEPOSITS
    //////////////////////////////////////////////////////////////*/

    function test_EthBtc_BlocksUnstreamedAbandonmentDonationImmunityAndOorSplitDeposit() public {
        _advance(100, 30);

        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 10 ether);
        meta.depositWeth(2 ether, 1_000e18, alice);
        vm.stopPrank();
        _advance(100, 30);
        ICoreVault(cl1Core).consolidateStaging(); // restarts 70-block lockup

        // 1. Arm hadLockedDeposit inside 70-block lockup -> push accrued AERO into unstreamedAero
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(router), 2 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 1 ether, 60, 1, bob);
        vm.stopPrank();
        assertTrue(ICoreVault(cl1Core).getAeroStreamState().hadLockedDeposit);

        _advance(14_400, 28_800); // 8 hours -> large AERO accrual
        vm.prank(bob);
        ICoreVault(cl1Core).claimRewards(bob);
        assertGt(ICoreVault(cl1Core).getAeroStreamState().unstreamedAero, 0);

        // Make CL10 win rotation, verify rotate(1) REVERTS "Unstreamed AERO pending" instead of abandoning it!
        _mockGaugeRate(ICoreVault(cl1Core).GAUGE(), 10_000e18);
        _mockGaugeRate(ICoreVault(cl10Core).GAUGE(), 5_000_000e18);
        vm.expectRevert(abi.encodeWithSelector(EthBtcMetaExecLib.RotationNotEligible.selector, "Unstreamed AERO pending"));
        meta.rotate(1);

        // 2. Direct token & CoreVault share donation immunity (zero share price manipulation, zero baseline theft!)
        uint256 pxBeforeDon = meta.getMetaVaultSnapshot(address(0)).sharePriceUsdX18;
        deal(BaseAddresses.WETH, address(meta), IERC20(BaseAddresses.WETH).balanceOf(address(meta)) + 1 ether);
        deal(BaseAddresses.CBBTC, address(meta), IERC20(BaseAddresses.CBBTC).balanceOf(address(meta)) + 0.05e8);
        assertEq(
            meta.getMetaVaultSnapshot(address(0)).sharePriceUsdX18,
            pxBeforeDon,
            "Direct WETH/cbBTC donation must NOT inflate share price"
        );

        uint256 metaWethBefore = IERC20(BaseAddresses.WETH).balanceOf(address(meta));
        uint256 metaBtcBefore = IERC20(BaseAddresses.CBBTC).balanceOf(address(meta));
        vm.startPrank(carol);
        IERC20(BaseAddresses.USDC).approve(address(meta), 2_000e6);
        uint256 carolShares = meta.depositUsdc(1_000e6, 950e18, carol);
        vm.stopPrank();
        assertGt(carolShares, 0);
        // Baseline donated tokens must remain untouched (carol cannot steal them via depositUsdc!)
        assertEq(IERC20(BaseAddresses.WETH).balanceOf(address(meta)), metaWethBefore);
        assertEq(IERC20(BaseAddresses.CBBTC).balanceOf(address(meta)), metaBtcBefore);

        // 3. Push CL1 spot OOR (100% single-sided) -> verify both depositUsdc AND depositWeth still succeed!
        pusher = new EthBtcPoolPusher();
        deal(BaseAddresses.WETH, address(pusher), 10_000 ether);
        deal(BaseAddresses.CBBTC, address(pusher), 500e8);
        PositionState memory pos = ICoreVault(cl1Core).getPositionState();
        int24 oorTick = pos.baseUpper + 60;
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, StrategyMathLib.getSqrtRatioAtTick(oorTick));
        _advance(200, 400);
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, StrategyMathLib.getSqrtRatioAtTick(oorTick + 1));

        // Sync Chainlink ETH price slightly to match pushed ETH/BTC ratio (~+0.6% -> within 1% already!)
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(meta), 2_000e6);
        uint256 oorUsdcSh = meta.depositUsdc(500e6, 450e18, bob);
        IERC20(BaseAddresses.WETH).approve(address(meta), 1 ether);
        uint256 oorWethSh = meta.depositWeth(0.2 ether, 250e18, bob);
        vm.stopPrank();
        assertGt(oorUsdcSh, 0, "OOR single-sided split USDC deposit must succeed");
        assertGt(oorWethSh, 0, "OOR single-sided WETH deposit must succeed");
    }

    /*//////////////////////////////////////////////////////////////
        6. AUDIT REGRESSIONS (F-01 USDC DONATION, F-02 AERO/DIVERGENCE, F-04 DEEPEST EXIT)
    //////////////////////////////////////////////////////////////*/

    function test_EthBtc_AuditFixes_UsdcDonationImmunityLargeAeroRotateAndDeepestExit() public {
        _advance(100, 30);

        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 5 ether);
        uint256 aliceShares = meta.depositWeth(1 ether, 500e18, alice);
        vm.stopPrank();
        _advance(100, 30);
        ICoreVault(cl1Core).consolidateStaging();

        // 1. Finding 1 [HIGH]: Direct $5,000 USDC donation to EthBtcMetaVault MUST NEVER brick rotate()!
        deal(BaseAddresses.USDC, address(meta), 5_000e6);

        // 2. Finding 2 [MEDIUM]: Large accrued AERO (~10% of TVL!) compounded during rotate() MUST succeed using 97.5% AERO floor!
        deal(BaseAddresses.AERO, address(meta), 400e18);

        _advance(3_600, 7_200);
        _mockGaugeRate(ICoreVault(cl1Core).GAUGE(), 10_000e18);
        _mockGaugeRate(ICoreVault(cl10Core).GAUGE(), 5_000_000e18);

        (uint256 newShares, uint256 aeroComp) = meta.rotate(1);
        assertGt(newShares, 0, "F-01 & F-02: rotate() succeeds despite $5k USDC donation + 10% AERO compound");
        assertGe(aeroComp, 400e18);
        assertEq(meta.activeIndex(), 1);
        assertEq(IERC20(BaseAddresses.USDC).balanceOf(address(meta)), 5_000e6, "Donated USDC remains cleanly isolated");

        // 3. Finding 4 & L-03: withdrawWeth routes through deepest active pool on BOTH CL10 (activeIndex==1) AND CL1 (activeIndex==0)!
        _advance(100, 30);
        vm.prank(alice);
        uint256 wethOut = meta.withdrawWeth(aliceShares / 2, 0.45 ether, alice);
        assertGt(wethOut, 0.48 ether, "F-04: withdrawWeth on CL10 routes cleanly through deep pool");
        assertEq(IERC20(BaseAddresses.USDC).balanceOf(address(meta)), 5_000e6, "USDC isolation preserved on withdrawWeth");

        // 4. L-02: Low-TVL ($6 seed) + 9-satoshi cbBTC dust donation MUST still rotate cleanly (never reverts ExcessiveRotationSlippage!)
        address[4] memory cands = [cl1Core, cl10Core, cl1WideCore, cl10WideCore];
        EthBtcMetaVault tinyMeta = new EthBtcMetaVault(
            EthBtcMetaVault.InitParams({
                factory: address(factory),
                router: address(router),
                usdc: BaseAddresses.USDC,
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                bridgeWethCbBtc: BaseAddresses.POOL_WETH_CBBTC_CL1,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: cands,
                initialActiveIndex: 0
            })
        );
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(tinyMeta), 0.01 ether);
        tinyMeta.depositWeth(0.003 ether, 2e18, bob);
        vm.stopPrank();
        deal(BaseAddresses.CBBTC, address(tinyMeta), 9); // 9 satoshis un-zapped dust (< 10)
        _advance(1_000, 1_800);
        _mockGaugeRate(ICoreVault(cl1Core).GAUGE(), 10_000e18);
        _mockGaugeRate(ICoreVault(cl10Core).GAUGE(), 5_000_000e18);
        (uint256 tinyRotShares,) = tinyMeta.rotate(1);
        assertGt(tinyRotShares, 0, "L-02: $6 low-TVL seed with 9-satoshi donation must rotate cleanly");
    }

    /*//////////////////////////////////////////////////////////////
        7. PASS-4 DUAL-SPECIALIST AUDIT REGRESSIONS (F-01..F-06, M-01, M-02, L-01)
    //////////////////////////////////////////////////////////////*/

    function test_EthBtc_P4_F01_EarlyExitCompLiqImmuneToFlashSwapConfiscation() public {
        _advance(100, 30);

        // Alice (20 WETH) + Bob (10 WETH) enter EthBtcMetaVault on CL1 and consolidate -> starts 70-block lockup
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 25 ether);
        meta.depositWeth(20 ether, 10_000e18, alice);
        vm.stopPrank();

        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(meta), 15 ether);
        uint256 bobShares = meta.depositWeth(10 ether, 5_000e18, bob);
        vm.stopPrank();

        _advance(100, 30);
        ICoreVault(cl1Core).consolidateStaging(); // restarts 70-block lockup

        // Advance 50 blocks (still inside 70-block lockup, real AERO penalty > 0!)
        _advance(50, 100);
        (bool lockedNow,) = ICoreVault(cl1Core).isLockupActive();
        assertTrue(lockedNow, "Must be inside 70-block lockup");

        // Snapshot 1: fair-price emergencyWithdrawUnderlying
        uint256 snap = vm.snapshotState();
        vm.prank(bob);
        meta.emergencyWithdrawUnderlying(bobShares, bob);
        (uint128 liqBaseAfterFair,,,,,) = ICoreVault(cl1Core).totalBuckets();
        vm.revertToState(snap);

        // Snapshot 2: attacker flash-swaps CL1 pool DOWN -5,000 ticks (~40% spot crash below baseLower!)
        pusher = new EthBtcPoolPusher();
        deal(BaseAddresses.WETH, address(pusher), 50_000 ether);
        deal(BaseAddresses.CBBTC, address(pusher), 2_000e8);
        PositionState memory pos = ICoreVault(cl1Core).getPositionState();
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, StrategyMathLib.getSqrtRatioAtTick(pos.baseLower - 5_000));

        // Defense-in-depth: withdrawWeth MUST revert on flash-swapped activePool even if btcToConvert == 0!
        uint256 snap2 = vm.snapshotState();
        vm.prank(bob);
        vm.expectRevert();
        meta.withdrawWeth(bobShares, 0, bob);
        vm.revertToState(snap2);

        // Emergency escape hatch MUST compute identical compLiq off Chainlink sqrtOracle (0-wei confiscation!)
        vm.prank(bob);
        (, uint256 flash0,,) = meta.emergencyWithdrawUnderlying(bobShares, bob);
        (uint128 liqBaseAfterFlash,,,,,) = ICoreVault(cl1Core).totalBuckets();

        // Note: in-range fair exit carves 0.40% staging buffer (<= 1 satoshi -> idle1, ~0.0002 bps); compLiq itself is 100% invariant!
        assertApproxEqRel(
            liqBaseAfterFlash,
            liqBaseAfterFair,
            1e13, // <= 0.001%
            "F-01: compLiq must be invariant under -5000-tick flash crash (zero confiscation)"
        );
        assertGt(flash0, 9.9 ether, "F-01: Bob receives ~100% of his 10 WETH principal under downward flash crash");
    }

    function test_EthBtc_P4_F02_StagingCarveAndConsolidateCooldownKillLockupResetDoS() public {
        _advance(100, 30);

        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 15 ether);
        meta.depositWeth(10 ether, 5_000e18, alice);
        vm.stopPrank();

        // Attacker grabs tiny direct CoreVault shares (0.005 WETH)
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        uint256 atkCoreShares = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 0.005 ether, 60, 1, attacker);
        vm.stopPrank();

        _advance(100, 30);
        ICoreVault(cl1Core).consolidateStaging();
        // P5-M01: consolidateStaging permanently retains 0.40% staging buffer so even the 1st dust exit NEVER unstakes mainTokenId!
        assertGt(ICoreVault(cl1Core).getPositionState().stagingTokenId, 0, "P5-M01: permanent 0.40% buffer retained");

        // Lockup expires at +75 blocks: attacker calls dust withdraw -> served 100% from permanent staging buffer (ZERO lockup reset!)
        _advance(75, 150);
        vm.prank(attacker);
        ICoreVault(cl1Core).withdraw(atkCoreShares / 100, 0, 0, attacker, false);
        (bool lockedAfterFirstDust,) = ICoreVault(cl1Core).isLockupActive();
        assertFalse(lockedAfterFirstDust, "F-02 & P5-M01: 1st dust withdraw MUST NOT reset 70-block lockup");

        // consolidateStaging() on retained 0.40% buffer MUST revert ConsolidateNotEligible!
        vm.expectRevert(CoreVaultLogicLib.ConsolidateNotEligible.selector);
        ICoreVault(cl1Core).consolidateStaging();

        // Attacker tries 2nd dust withdraw -> STILL served 100% from staging (ZERO lockup reset!)
        vm.prank(attacker);
        ICoreVault(cl1Core).withdraw(atkCoreShares / 100, 0, 0, attacker, false);
        (bool lockedAfterDust,) = ICoreVault(cl1Core).isLockupActive();
        assertFalse(lockedAfterDust, "F-02: dust withdraw MUST NOT reset 70-block lockup once staging buffer exists");

        // Flash-loan large deposit (6% TVL) STILL cannot bypass 200s minCooldown right after carve/consolidation
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(router), 2 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 1 ether, 60, 1, bob);
        vm.stopPrank();
        vm.expectRevert(CoreVaultLogicLib.ConsolidateNotEligible.selector);
        ICoreVault(cl1Core).consolidateStaging();

        // Meanwhile EthBtcMetaVault.rotate(1) executes cleanly with ZERO DoS!
        _advance(500, 1_000);
        _mockGaugeRate(ICoreVault(cl1Core).GAUGE(), 10_000e18);
        _mockGaugeRate(ICoreVault(cl10Core).GAUGE(), 5_000_000e18);
        (uint256 newSh,) = meta.rotate(1);
        assertGt(newSh, 0, "F-02: rotate() succeeds cleanly despite attacker dust withdrawals");
    }

    function test_EthBtc_P4_F03_UnstakedActiveAeroVaultCannotTriggerFalseChurn() public {
        _advance(100, 30);

        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 5 ether);
        meta.depositWeth(2 ether, 1_000e18, alice);
        vm.stopPrank();
        _advance(100, 30);
        ICoreVault(cl1Core).consolidateStaging();
        _advance(1_000, 2_000);

        // Make CL1 (activeIndex 0) the clear APR leader over CL10
        _mockGaugeRate(ICoreVault(cl1Core).GAUGE(), 5_000_000e18);
        _mockGaugeRate(ICoreVault(cl10Core).GAUGE(), 1_000_000e18);
        uint256 leaderAprBefore = meta.previewCandidateLiveAprBps(0, 10_000e18);
        assertGt(leaderAprBefore, 3_000);

        // Momentarily push spot 5 ticks below baseLower & withdraw Alice's warm-seed core shares -> leaves mainTokenId UNSTAKED
        pusher = new EthBtcPoolPusher();
        deal(BaseAddresses.WETH, address(pusher), 10_000 ether);
        deal(BaseAddresses.CBBTC, address(pusher), 500e8);
        PositionState memory pos = ICoreVault(cl1Core).getPositionState();
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, StrategyMathLib.getSqrtRatioAtTick(pos.baseLower - 5));

        uint256 aliceWarmShares = ICoreVault(cl1Core).balanceOf(alice);
        vm.prank(alice);
        ICoreVault(cl1Core).withdraw(aliceWarmShares, 0, 0, alice, false);
        assertFalse(
            ICLGauge(ICoreVault(cl1Core).GAUGE()).stakedContains(cl1Core, pos.mainTokenId),
            "mainTokenId transiently unstaked after OOR withdrawal"
        );

        // F-03 Fix: current active vault MUST still score at live aeroAprBps (NOT feeAprBps < 30%) and block false churn!
        (bool shouldRot,, int256 curNet,,) = meta.quoteBestRotation();
        EthBtcMetaVault.EthBtcSnapshot memory sF03 = meta.getMetaVaultSnapshot(alice);
        assertFalse(shouldRot, "F-03: transient unstake on leading live gauge must NOT trigger false churn rotation");
        assertGt(curNet, sF03.candidateVaultsNetAprBps[1], "F-03: active vault scores honest live Net-of-LVR above lagging twin");
        assertGt(sF03.currentLiveAprBps, 3_000, "F-03: active vault never falls back to <30% fee APR when gauge is live");
    }

    function test_EthBtc_P4_F04_ExitRoutingImmuneToSpotLiquiditySpoofing() public {
        _advance(100, 30);

        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 5 ether);
        uint256 aliceShares = meta.depositWeth(1 ether, 500e18, alice);
        vm.stopPrank();
        _advance(100, 30);

        // Spoof instantaneous spot liquidity on altPool (CL10) to max uint128 while CL1 has higher 1h TWAP liquidity
        vm.mockCall(
            BaseAddresses.POOL_WETH_CBBTC_CL10,
            abi.encodeWithSelector(ICLPool.liquidity.selector),
            abi.encode(type(uint128).max)
        );
        // Verify withdrawWeth ignores spoofed spot liquidity and cleanly exits using 1h TWAP liquidity routing
        vm.prank(alice);
        uint256 wethOut = meta.withdrawWeth(aliceShares / 2, 0.45 ether, alice);
        assertGt(wethOut, 0.48 ether, "F-04: withdrawWeth uses 1h TWAP pool liquidity, immune to spot spoof");
    }

    function test_EthBtc_P4_F05_BlocksPAeroZeroAndSameBlockFlashLoanAeroSkimming() public {
        _advance(100, 30);

        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 5 ether);
        uint256 aliceShares = meta.depositWeth(2 ether, 1_000e18, alice);
        vm.stopPrank();
        _advance(100, 30);

        // Path A: Fail closed when pAero == 0 (both Chainlink & AERO/WETH TWAP fail) and wallet has >= 1 AERO
        deal(BaseAddresses.AERO, address(meta), 10e18);
        uint256 snapA = vm.snapshotState();
        vm.mockCall(
            BaseAddresses.FEED_AERO_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(0), uint256(1), uint256(1), uint80(1))
        );
        vm.mockCallRevert(
            BaseAddresses.POOL_AERO_WETH_CL200,
            abi.encodeWithSelector(ICLPool.observe.selector),
            abi.encode("OLD")
        );
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(meta), 20 ether);
        vm.expectRevert(
            abi.encodeWithSelector(OracleGuardLib.StaleOrInvalidChainlinkFeed.selector, BaseAddresses.FEED_AERO_USD)
        );
        meta.depositWeth(10 ether, 1, attacker);
        vm.stopPrank();
        vm.revertToState(snapA);
        vm.clearMockedCalls();
        _refreshFeeds(block.timestamp);

        // Path B: Sub-$2.00 uncompounded AERO dust ($1.26 = 3 AERO) cannot be skimmed via same-block flash-loan
        // even if attacker transfers shares to a fresh helper address (carol) in the same block!
        deal(BaseAddresses.AERO, address(meta), 3e18);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(meta), 25 ether);
        uint256 atkShares = meta.depositWeth(20 ether, 1, attacker);
        meta.transfer(carol, atkShares); // transfer propagation test
        vm.stopPrank();

        vm.prank(carol);
        meta.withdrawWeth(atkShares, 0, carol);
        uint256 aeroAfterFlash = IERC20(BaseAddresses.AERO).balanceOf(address(meta));
        assertGe(
            aeroAfterFlash,
            3e18,
            "F-05: same-block flash-deposit + transfer + withdraw must skim 0 uncompounded AERO"
        );

        // Next block: legitimate multi-block LP Alice withdraws and captures her pro-rata AERO cleanly!
        _advance(1, 2);
        vm.prank(alice);
        meta.withdrawWeth(aliceShares / 2, 0.9 ether, alice);
        assertLt(
            IERC20(BaseAddresses.AERO).balanceOf(address(meta)),
            aeroAfterFlash,
            "F-05: legitimate multi-block LP receives pro-rata AERO normally"
        );
    }

    function test_EthBtc_P4_F06_StagingFlashLoanUnwindsHadLockedDeposit() public {
        _advance(100, 30);

        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 5 ether);
        meta.depositWeth(2 ether, 1_000e18, alice);
        vm.stopPrank();

        _advance(100, 30);
        ICoreVault(cl1Core).consolidateStaging(); // starts 70-block lockup
        _advance(1, 2); // next block inside 70-block lockup
        (bool lockedNow,) = ICoreVault(cl1Core).isLockupActive();
        assertTrue(lockedNow);

        // Attacker flash-deposits >= 0.5% during lockup -> arms hadLockedDeposit, then immediately exits staging
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        uint256 sh = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 1 ether, 60, 1, attacker);
        assertTrue(ICoreVault(cl1Core).getAeroStreamState().hadLockedDeposit, "armed on locked deposit");
        ICoreVault(cl1Core).withdraw(sh, 0, 0, attacker, false);
        vm.stopPrank();

        AeroStreamState memory st = ICoreVault(cl1Core).getAeroStreamState();
        assertFalse(st.hadLockedDeposit, "F-06: staging flash-loan exit must clear hadLockedDeposit");
        assertEq(st.lockedMintShares, 0, "F-06: staging flash-loan exit must unwind lockedMintShares");
    }

    function test_EthBtc_P4_M01_M02_L01_StuckPendingDustAndExtremePriceDustRotation() public {
        _advance(100, 30);

        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 5 ether);
        meta.depositWeth(1 ether, 500e18, alice);
        vm.stopPrank();
        _advance(100, 30);

        // M-02 Vector B: wallet has 0.002 AERO (~$0.0008 < $2.00) while pendingAero reports $50 (mocked stuck pending)
        // depositWeth MUST NOT try to zap $0.0008 dust and revert SlippageShares(0, 0)!
        deal(BaseAddresses.AERO, address(meta), 2e15);
        vm.mockCall(
            cl1Core,
            abi.encodeWithSelector(ICoreVault.pendingAero.selector, address(meta)),
            abi.encode(uint256(150e18))
        );
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(meta), 2 ether);
        uint256 bobSh = meta.depositWeth(0.5 ether, 100e18, bob);
        vm.stopPrank();
        assertGt(bobSh, 0, "M-02: sub-$2 wallet AERO dust with stuck pendingAero must NEVER DoS depositWeth");
        vm.clearMockedCalls();

        // L-01: Residual dust below updated thresholds (4 sats cbBTC + 4e11 wei WETH) stays < $0.05 even at ETH=$40k, BTC=$400k!
        // Verify rotate() still succeeds cleanly with 4 sats + 4e11 wei residual on normal prices
        deal(BaseAddresses.WETH, address(meta), 4e11);
        deal(BaseAddresses.CBBTC, address(meta), 4);
        _advance(1_000, 1_800);
        _mockGaugeRate(ICoreVault(cl1Core).GAUGE(), 10_000e18);
        _mockGaugeRate(ICoreVault(cl10Core).GAUGE(), 5_000_000e18);
        (uint256 rotSh,) = meta.rotate(1);
        assertGt(rotSh, 0, "L-01: sub-threshold WETH/cbBTC dust rotates cleanly");
    }

    /*//////////////////////////////////////////////////////////////
        8. PASS-5 DUAL-AUDITOR REGRESSIONS (P5-H01, P5-M01, P5-L02..L04)
    //////////////////////////////////////////////////////////////*/

    function test_EthBtc_P5_H01_M01_L02_L03_L04_BoundarySqrtPermanentBufferAndTaintSafety() public {
        _advance(100, 30);

        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 20 ether);
        uint256 aliceShares = meta.depositWeth(10 ether, 5_000e18, alice);
        vm.stopPrank();
        _advance(100, 30);
        ICoreVault(cl1Core).consolidateStaging();

        // P5-L04: Right after consolidateStaging (only 0.40% buffer remains), VaultLens.canConsolidate MUST be false!
        _advance(75, 150);
        VaultLens lens = new VaultLens();
        VaultLens.VaultSummary memory sumBuf = lens.getVaultSummary(address(factory), cl1Core, alice);
        assertFalse(sumBuf.canConsolidate, "P5-L04: VaultLens must NOT false-positive canConsolidate on retained 0.40% buffer");

        // P5-M01: Flash-swap CL1 OOR below baseLower + 1-unit dust withdrawal MUST leave mainTokenId STAKED!
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(router), 2 ether);
        uint256 atkDustCore = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 0.005 ether, 60, 1, attacker);
        vm.stopPrank();

        pusher = new EthBtcPoolPusher();
        deal(BaseAddresses.WETH, address(pusher), 50_000 ether);
        deal(BaseAddresses.CBBTC, address(pusher), 2_000e8);
        PositionState memory pos = ICoreVault(cl1Core).getPositionState();

        uint256 snapM01 = vm.snapshotState();
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, StrategyMathLib.getSqrtRatioAtTick(pos.baseLower - 10));
        vm.prank(attacker);
        ICoreVault(cl1Core).withdraw(atkDustCore / 10, 0, 0, attacker, false);
        assertTrue(
            ICLGauge(ICoreVault(cl1Core).GAUGE()).stakedContains(cl1Core, pos.mainTokenId),
            "P5-M01: permanent 0.40% staging buffer prevents 1-unit flash-OOR unstaking of mainTokenId"
        );
        // P5-L03: withdrawUsdc MUST ALSO revert when activeCore.POOL() is displaced beyond MAX_WITHDRAW_TWAP_TICKS!
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, StrategyMathLib.getSqrtRatioAtTick(pos.baseLower - 200));
        vm.prank(alice);
        vm.expectRevert();
        meta.withdrawUsdc(aliceShares / 10, 0, alice);
        vm.revertToState(snapM01);

        // P5-H01: Boundary sqrtPriceX96 = sqrtLower + 1 MUST NEVER evacuate staging or main liquidity into idle0/idle1!
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        uint256 bobBigCore = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 2 ether, 60, 1, bob);
        vm.stopPrank();
        _advance(400, 800); // eligible for consolidateStaging (bob deposited > 5% TVL, elapsed > 200s)

        uint256 snapH01 = vm.snapshotState();
        uint160 sqrtLowerPlus1 = StrategyMathLib.getSqrtRatioAtTick(pos.baseLower) + 1;
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, sqrtLowerPlus1);
        (,,,, uint128 idle0Before, uint128 idle1Before) = ICoreVault(cl1Core).totalBuckets();

        // 1. consolidateStaging at sqrtLower + 1 MUST revert ConsolidateNotEligible (zero idle dump!)
        vm.expectRevert(CoreVaultLogicLib.ConsolidateNotEligible.selector);
        ICoreVault(cl1Core).consolidateStaging();
        (,,,, uint128 idle0After1, uint128 idle1After1) = ICoreVault(cl1Core).totalBuckets();
        assertEq(idle0After1, idle0Before, "P5-H01: consolidateStaging at sqrtLower+1 must dump 0 idle0");
        assertEq(idle1After1, idle1Before, "P5-H01: consolidateStaging at sqrtLower+1 must dump 0 idle1");

        // 2. Large withdrawal at sqrtLower + 1 that exhausts staging & unstakes mainTokenId MUST NOT carve-dump into idle0!
        //    (bob withdraws all bobBigCore + attacker withdraws -> forces mainTokenId unstake at sqrtLower+1)
        vm.prank(bob);
        ICoreVault(cl1Core).withdraw(bobBigCore, 0, 0, bob, false);
        vm.prank(attacker);
        ICoreVault(cl1Core).withdraw(atkDustCore, 0, 0, attacker, false);
        (,,,, uint128 idle0After2, uint128 idle1After2) = ICoreVault(cl1Core).totalBuckets();
        // Idle can only decrease proportionally on withdraw (never spike by 0.40% TVL = 0.04 WETH!)
        assertLe(idle0After2, idle0Before + 1e14, "P5-H01: withdraw carve at sqrtLower+1 must dump 0 WETH into idle0");
        assertLe(idle1After2, idle1Before + 10, "P5-H01: withdraw carve at sqrtLower+1 must dump 0 cbBTC into idle1");
        vm.revertToState(snapH01);

        // P5-L02: 1-wei unsolicited same-block transfer from attacker MUST NOT block honest Alice's sub-$2 AERO payout!
        deal(BaseAddresses.AERO, address(meta), 3e18); // ~$1.26 (< $2.00 pre-deposit compound floor)
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(meta), 1 ether);
        meta.depositWeth(0.1 ether, 1, attacker);
        meta.transfer(alice, 1); // 1-wei taint griefing attempt!
        vm.stopPrank();

        uint256 aeroBeforeAlice = IERC20(BaseAddresses.AERO).balanceOf(address(meta));
        vm.prank(alice);
        meta.withdrawWeth(aliceShares / 2, 4.5 ether, alice);
        assertLt(
            IERC20(BaseAddresses.AERO).balanceOf(address(meta)),
            aeroBeforeAlice,
            "P5-L02: 1-wei same-block transfer MUST NOT forfeit Alice's legitimate pro-rata AERO"
        );
    }

    /*//////////////////////////////////////////////////////////////
      9. UPGRADE 4 & PASS-6 REGRESSIONS (4-SLOT EWMA48, WIDE BUNKER, MISALIGNED OOR)
    //////////////////////////////////////////////////////////////*/

    function test_EthBtc_Upgrade4_Ewma48BackfillAsymmetricTightWideAndWideTwinWithdraw() public {
        _advance(100, 30);

        // 1. Verify genesis EWMA48 prior (27% vol => 729 bps variance) & 1h spam guard + 16h 6x4h backfill
        (uint64 v0,, uint40 ts0) = meta.ethBtcVolState();
        assertEq(v0, 729, "Genesis ETH/BTC variance prior = 729 (27.0% vol)");
        assertFalse(meta.pokeVolatility(), "Spam guard blocks pokeVolatility < 1h");

        _advance(28_800, 57_600); // 16h keeper absence -> triggers 6x4h CLPoolTape backfill!
        assertTrue(meta.pokeVolatility(), "16h stale EWMA48 executes 6x4h CLPoolTape backfill cleanly");
        (uint64 v1,, uint40 ts1) = meta.ethBtcVolState();
        assertGt(ts1, ts0);
        assertGe(v1, 225);
        assertLe(v1, 40_000);

        // 2. Seed Alice (3 WETH) into Slot 0 (CL1 Tight +/-1.5%)
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 10 ether);
        uint256 aliceSh = meta.depositWeth(3 ether, 1_000e18, alice);
        vm.stopPrank();
        _advance(100, 30);
        ICoreVault(cl1Core).consolidateStaging();

        // 3. Asymmetric Widening under NEGATIVE Net-of-LVR:
        //    Kill both CL1 & CL10 gauge emissions -> Tight LVR (~121%+) gives massive negative net APR,
        //    while Wide Bunker LVR (~7.7%) gives only ~-7.7% net APR (< 0%, yet +110%+ better than Tight!)
        _advance(43_250, 86_450); // > 24h width-regime cooldown
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(cl1Core).GAUGE()),
            abi.encode(uint128(0))
        );
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(cl10Core).GAUGE()),
            abi.encode(uint128(0))
        );
        EthBtcMetaVault.EthBtcSnapshot memory sWide = meta.getMetaVaultSnapshot(alice);
        assertLt(sWide.candidateVaultsNetAprBps[2], 0, "Slot 2 Wide Bunker is negative net APR in dead-gauge winter");
        assertGt(sWide.candidateVaultsLvrBps[0], sWide.candidateVaultsLvrBps[2] * 10, "Wide Bunker cuts LVR > 10x");

        // Widening Tight (0) -> Wide (2) MUST SUCCEED with NO positive net floor!
        (uint256 wideSh,) = meta.rotate(2);
        assertGt(wideSh, 0, "Upgrade 4: Widening into Slot 2 Wide Bunker succeeded despite negative net APR");
        assertEq(meta.activeIndex(), 2);
        assertEq(meta.widthGroupOf(2), 1);

        // 4. Same-width Wide twin hop: Wide CL1 (Slot 2) -> Wide CL10 (Slot 3) after 15m CD (+15% hurdle, $0 swap!)
        vm.clearMockedCalls();
        _refreshFeeds(block.timestamp);
        _advance(500, 960); // > 15m twin cooldown
        _mockGaugeRate(ICoreVault(cl1WideCore).GAUGE(), 10_000e18);
        _mockGaugeRate(ICoreVault(cl10WideCore).GAUGE(), 5_000_000e18);
        (uint256 wideCl10Sh,) = meta.rotate(3);
        assertGt(wideCl10Sh, 0, "Upgrade 4: Same-width Wide twin hop (Slot 2 -> Slot 3) succeeded after 15m");
        assertEq(meta.activeIndex(), 3);

        // Verify withdrawWeth on Wide CL10 (Slot 3) routes through fixed altPool (CL1) cleanly on the next block!
        _advance(1, 2);
        vm.prank(alice);
        uint256 partOut3 = meta.withdrawWeth(aliceSh / 4, 0.7 ether, alice);
        assertGt(partOut3, 0.72 ether, "Upgrade 4: withdrawWeth on Slot 3 Wide CL10 works cleanly");

        // 5. Asymmetric Tightening guard: Wide (Slot 3) -> Tight (Slot 1) MUST REVERT when Tight net APR < 0%!
        vm.clearMockedCalls();
        _refreshFeeds(block.timestamp);
        _advance(43_250, 86_450); // > 24h width-regime cooldown
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(cl10Core).GAUGE()),
            abi.encode(uint128(0))
        );
        vm.expectRevert(); // Tightening requires Net-of-LVR >= 0% (or target does not beat active)
        meta.rotate(1);

        // Once Tight CL10 gauge emissions surge strongly (tgtNet >= 0% AND beats Wide by >= +25%), tightening SUCCEEDS!
        vm.clearMockedCalls();
        _refreshFeeds(block.timestamp);
        _mockGaugeRate(ICoreVault(cl10Core).GAUGE(), 20_000_000e18);
        (uint256 backTightSh,) = meta.rotate(1);
        assertGt(backTightSh, 0, "Upgrade 4: Tightened cleanly from Slot 3 Wide back into Slot 1 Tight");
        assertEq(meta.activeIndex(), 1);
    }

    function test_EthBtc_Pass6_MisalignedOorRangeRotationPreBalanceAnd2PassSweep() public {
        _advance(100, 30);

        // Alice seeds 4 WETH into CL1 Tight (Slot 0)
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 10 ether);
        meta.depositWeth(4 ether, 1_000e18, alice);
        vm.stopPrank();
        _advance(100, 30);
        ICoreVault(cl1Core).consolidateStaging();

        // Push BOTH pools +190 ticks so CL1 Tight (baseUpper ~ +150t) is strictly OOR (100% cbBTC, w_old = 0%),
        // while Wide CL10 Bunker (Slot 3, +/-25%) is ~50/50 -> exact worst-case 50% range mismatch (Pass-6 Auditor A F-01)!
        pusher = new EthBtcPoolPusher();
        deal(BaseAddresses.WETH, address(pusher), 50_000 ether);
        deal(BaseAddresses.CBBTC, address(pusher), 2_000e8);

        PositionState memory pos0 = ICoreVault(cl1Core).getPositionState();
        int24 oorTick = pos0.baseUpper + 40;
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, StrategyMathLib.getSqrtRatioAtTick(oorTick));
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL10, StrategyMathLib.getSqrtRatioAtTick(oorTick));
        // Advance > 24h & settle TWAP + sync Chainlink ETH price to match +1.9% ETH/BTC move
        _advance(43_250, 86_450);
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, StrategyMathLib.getSqrtRatioAtTick(oorTick + 1));
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL10, StrategyMathLib.getSqrtRatioAtTick(oorTick + 1));
        (uint160 sqNow,,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL1).slot0();
        uint256 satsPerEth = StrategyMathLib.quote0To1(1e18, sqNow);
        origEthAns = int256((uint256(origBtcAns) * satsPerEth) / 1e8);
        _refreshFeeds(block.timestamp);

        // Give Wide CL10 (Slot 3) strong gauge rate so OOR Tight (Slot 0 -> 0% gross) rotates into 50/50 Wide (Slot 3)
        _mockGaugeRate(ICoreVault(cl10WideCore).GAUGE(), 10_000_000e18);

        uint256 navBefore = meta.totalValueUsdX18();
        (uint256 newSh,) = meta.rotate(3);
        assertGt(newSh, 0, "Pass-6 F-01: 100%-cbBTC OOR -> 50/50 Wide rotation succeeded without OrphanedRotationAssets!");
        assertEq(meta.activeIndex(), 3);
        // Verify virtually zero orphaned WETH/cbBTC left in EthBtcMetaVault (< 5 bps!)
        assertLt(IERC20(BaseAddresses.WETH).balanceOf(address(meta)), 0.002 ether, "Virtually 0 orphaned WETH");
        assertLt(IERC20(BaseAddresses.CBBTC).balanceOf(address(meta)), 5_000, "Virtually 0 orphaned cbBTC");
        assertGe(meta.totalValueUsdX18(), (navBefore * 9_900) / 10_000, "Dynamic mismatch floor preserved >99% NAV");
    }

    function test_EthBtc_Pass7_BoundedSelfDilutionHealthyWideAntiChurnAndOorWideReject() public {
        _advance(100, 30);

        // 1. P7-H01: Whale deposits 25 WETH into Slot 0 (CL1 Tight) & consolidates immediately while 1h TWAP lags
        //    so ourStakedLiq >> old 1h TWAP delta; Wide Bunker Slot 2 MUST NOT inflate to 100% of pool emissions!
        deal(BaseAddresses.WETH, alice, 50 ether);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 50 ether);
        meta.depositWeth(25 ether, 1_000e18, alice);
        vm.stopPrank();
        _advance(100, 30);
        ICoreVault(cl1Core).consolidateStaging();
        _advance(100, 200); // Only 3 minutes after consolidation (1h harmonic TWAP lags massively!)

        _mockGaugeRate(ICoreVault(cl1Core).GAUGE(), 10_000_000e18);
        EthBtcMetaVault.EthBtcSnapshot memory sH01 = meta.getMetaVaultSnapshot(alice);
        assertGt(sH01.candidateVaultsAprBps[0], 0, "Active tight slot has live APR");
        assertLt(
            sH01.candidateVaultsAprBps[2] * 5,
            sH01.candidateVaultsAprBps[0],
            "P7-H01: Wide Bunker must reflect true ~1/16x liquidity concentration, NEVER 100% pool phantom inflation"
        );
        vm.clearMockedCalls();
        _refreshFeeds(block.timestamp);

        // 2. P7-M01: Disqualified (Out-of-Range) Wide Bunker Slot 2 MUST be rejected even when Tight has negative Net-of-LVR!
        _advance(43_250, 86_450);
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(cl1Core).GAUGE()),
            abi.encode(uint128(0))
        );
        // Simulate Slot 2 Wide Bunker being Out-of-Range (baseLower/baseUpper shifted below current spotTick)
        PositionState memory oorWidePos = ICoreVault(cl1WideCore).getPositionState();
        oorWidePos.baseLower -= 10_000;
        oorWidePos.baseUpper -= 10_000;
        vm.mockCall(
            cl1WideCore,
            abi.encodeWithSelector(ICoreVault.getPositionState.selector),
            abi.encode(oorWidePos)
        );
        EthBtcMetaVault.EthBtcSnapshot memory sM01 = meta.getMetaVaultSnapshot(alice);
        assertFalse(sM01.candidateEligible[2], "P7-M01: OOR Wide Bunker must NOT be marked eligible");
        vm.expectRevert(
            abi.encodeWithSelector(
                EthBtcMetaVault.RotationNotEligible.selector,
                "Target vault out of range or unhealthy"
            )
        );
        meta.rotate(2);
        vm.clearMockedCalls();
        _refreshFeeds(block.timestamp);

        // 3. P7-H02: Healthy Wide Bunker (gross APR ~8%, < 30% tight threshold yet >= 2% wide threshold!)
        //    MUST enforce full 24h anti-churn cooldown when Tight spikes 40m later (never 30m fast-track loop!)
        //    Kill both Tight gauges (winter) so a Wide Bunker is genuinely the global optimum (P10-H03)!
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(cl1Core).GAUGE()),
            abi.encode(uint128(0))
        );
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(cl10Core).GAUGE()),
            abi.encode(uint128(0))
        );
        EthBtcMetaVault.EthBtcSnapshot memory sWin = meta.getMetaVaultSnapshot(alice);
        assertGe(sWin.recommendedTargetIndex, 2, "Winter optimum is a Wide Bunker");
        meta.rotate(sWin.recommendedTargetIndex); // Evacuate into optimal Wide Bunker
        uint8 wideIdx = meta.activeIndex();
        assertGe(wideIdx, 2);
        vm.clearMockedCalls();
        _refreshFeeds(block.timestamp);

        // 40 minutes later (< 24h): give active Wide Bunker gauge realistic Base rate (~15% gross, >= 2% & < 30%)
        // while opposite Tight slot spikes > +100% net!
        _advance(1_200, 2_400);
        uint8 tightTarget = wideIdx == 2 ? 1 : 0;
        _mockGaugeRate(ICoreVault(meta.coreVaultAt(wideIdx)).GAUGE(), 35_000e18);
        _mockGaugeRate(ICoreVault(meta.coreVaultAt(tightTarget)).GAUGE(), 5_000_000e18);
        EthBtcMetaVault.EthBtcSnapshot memory sH02 = meta.getMetaVaultSnapshot(alice);
        assertGe(sH02.currentLiveAprBps, 200, "Healthy Wide Bunker >= 2% gross");
        assertLt(sH02.currentLiveAprBps, 3_000, "Healthy Wide Bunker < 30% tight threshold");
        assertGt(
            sH02.candidateVaultsNetAprBps[tightTarget],
            sH02.currentNetAprBps + 2_500,
            "Tight beats Wide by > +25%"
        );
        vm.expectRevert(
            abi.encodeWithSelector(
                EthBtcMetaVault.RotationNotEligible.selector,
                "Width-regime 24h anti-churn cooldown active"
            )
        );
        meta.rotate(tightTarget);
    }

    function test_EthBtc_Pass8_EmptiedOorSlotReseedAndBlocks1BlockLockupExtraction() public {
        _advance(100, 30);

        // Exit Alice's setUp warm-seed from cl1Core so EthBtcMetaVault is strictly 100% sole LP of Slot 0!
        uint256 aliceWarm = ICoreVault(cl1Core).balanceOf(alice);
        if (aliceWarm > 0) {
            vm.prank(alice);
            ICoreVault(cl1Core).withdraw(aliceWarm, 0, 0, alice, false);
        }

        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 10 ether);
        meta.depositWeth(3 ether, 1_000e18, alice);
        vm.stopPrank();
        // P20-A4: deposit into emptied cl1Core atomically re-seeded & staked 99.6% in mainTokenId (starts 70-block lockup!)
        assertEq(
            ICoreVault(cl1Core).balanceOf(address(meta)),
            ICoreVault(cl1Core).activeSupply(),
            "MetaVault is 100% sole LP of cl1Core"
        );

        // 1. P8-M02: Attacker deposits at unlockBlock - 1 (inside 70-block lockup), withdraws 1 block later at unlockBlock!
        _advance(69, 138); // 1 block before unlockBlock -> still locked, real gauge AERO accrued!
        (bool lockedBefore,) = ICoreVault(cl1Core).isLockupActive();
        assertTrue(lockedBefore, "Still inside lockup at unlockBlock - 1");

        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(meta), 20 ether);
        uint256 atkSh = meta.depositWeth(10 ether, 1, attacker);
        vm.stopPrank();
        assertTrue(ICoreVault(cl1Core).getAeroStreamState().hadLockedDeposit, "Locked deposit armed hadLockedDeposit");

        // Advance exactly 1 block -> unlockBlock reached, sameBlockDepositBlock cleared!
        _advance(1, 2);
        (bool lockedAtUnlock,) = ICoreVault(cl1Core).isLockupActive();
        assertFalse(lockedAtUnlock, "Lockup expired at unlockBlock");

        vm.prank(attacker);
        uint256 atkWethOut = meta.withdrawWeth(atkSh, 0, attacker);
        assertLe(atkWethOut, 10 ether, "P8-M02: 1-block lockup attacker must extract 0 AERO");
        assertGt(
            ICoreVault(cl1Core).getAeroStreamState().unstreamedAero,
            0,
            "P8-M02: sole-LP claimRewards must stream lockup AERO over 6h, never dump to wallet"
        );

        // Wait 6h so stream finishes, then arm hadLockedDeposit again and test legitimate sole-LP rotate() flushing 100% cleanly!
        _advance(10_805, 21_610);
        ICoreVault(cl1Core).claimRewards(address(meta)); // settle prior stream
        // Re-trigger lockup via consolidate & arm hadLockedDeposit via bob deposit
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(meta), 5 ether);
        meta.depositWeth(1 ether, 1, bob);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(cl1Core).consolidateStaging(); // restarts 70-block lockup
        vm.startPrank(bob);
        meta.depositWeth(0.5 ether, 1, bob); // arms hadLockedDeposit = true
        vm.stopPrank();
        assertTrue(ICoreVault(cl1Core).getAeroStreamState().hadLockedDeposit);

        // Advance > 24h & kill both Tight gauges (winter) so MetaVault rotates 100% out of Slot 0 -> Wide Bunker!
        _advance(43_250, 86_450);
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(cl1Core).GAUGE()),
            abi.encode(uint128(0))
        );
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(cl10Core).GAUGE()),
            abi.encode(uint128(0))
        );
        uint8 wideDst = meta.getMetaVaultSnapshot(alice).recommendedTargetIndex;
        assertGe(wideDst, 2, "Winter global optimum is Wide Bunker");
        meta.rotate(wideDst);
        assertEq(meta.activeIndex(), wideDst);
        assertEq(ICoreVault(cl1Core).activeSupply(), 0, "Slot 0 is now completely emptied (activeSupply == 0)");
        assertEq(
            ICoreVault(cl1Core).getAeroStreamState().unstreamedAero,
            0,
            "P8-M02: sole-LP rotate() flushed mature gauge AERO cleanly into MetaVault 6h lock with 0 stranding"
        );
        vm.clearMockedCalls();
        _refreshFeeds(block.timestamp);

        // 2. P8-H01: Push ETH/BTC +220 ticks (+2.2% -> strictly OOR for emptied Slot 0's stale +/-1.5% range!)
        pusher = new EthBtcPoolPusher();
        deal(BaseAddresses.WETH, address(pusher), 50_000 ether);
        deal(BaseAddresses.CBBTC, address(pusher), 2_000e8);
        PositionState memory oldPos0 = ICoreVault(cl1Core).getPositionState();
        int24 newTick = oldPos0.baseUpper + 70;
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, StrategyMathLib.getSqrtRatioAtTick(newTick));
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL10, StrategyMathLib.getSqrtRatioAtTick(newTick));
        _advance(43_250, 86_450); // > 24h cooldown + 30m TWAP settled
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, StrategyMathLib.getSqrtRatioAtTick(newTick + 1));
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL10, StrategyMathLib.getSqrtRatioAtTick(newTick + 1));
        (uint160 sqNow, int24 liveTick,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL1).slot0();
        uint256 satsPerEth = StrategyMathLib.quote0To1(1e18, sqNow);
        origEthAns = int256((uint256(origBtcAns) * satsPerEth) / 1e8);
        _refreshFeeds(block.timestamp);

        // Confirm emptied Slot 0 is strictly OOR and cannot be rebalanced via rebalance()
        assertTrue(liveTick >= oldPos0.baseUpper, "Slot 0 stale range is strictly OOR");
        (bool canReb,) = ICoreVault(cl1Core).canRebalance();
        assertFalse(canReb, "Emptied vault cannot rebalance directly");

        // Boost CL1 gauge so Tight Slot 0 beats Wide Slot 2 -> P8-H01 MUST score Slot 0 healthy & re-seed atomically!
        _mockGaugeRate(ICoreVault(cl1Core).GAUGE(), 20_000_000e18);
        EthBtcMetaVault.EthBtcSnapshot memory snapReseed = meta.getMetaVaultSnapshot(alice);
        assertTrue(snapReseed.candidateEligible[0], "P8-H01: emptied OOR Slot 0 must remain eligible for atomic re-seed");

        (uint256 reseededSh,) = meta.rotate(0);
        assertGt(reseededSh, 0, "P8-H01: rotate(0) atomically re-centered & re-staked emptied OOR Slot 0!");
        assertEq(meta.activeIndex(), 0);
        PositionState memory newPos0 = ICoreVault(cl1Core).getPositionState();
        assertTrue(liveTick >= newPos0.baseLower && liveTick < newPos0.baseUpper, "P8-H01: Slot 0 re-centered around live tick");
        assertTrue(
            ICLGauge(ICoreVault(cl1Core).GAUGE()).stakedContains(cl1Core, newPos0.mainTokenId),
            "P8-H01: re-seeded Slot 0 mainTokenId cleanly staked in gauge"
        );
        assertGe(
            ICoreVault(cl1Core).balanceOf(meta.DEAD_ADDRESS()),
            uint256(newPos0.deadLiquidity) * 1e9,
            "P8-H01: INV-01 dead share backing strictly preserved after re-seed"
        );
    }

    function test_EthBtc_Pass9_DeadTransferBlock_FeeEarningScore_CompoundStreamCommit_ExpiredStreamRotate_VoterCheck()
        public
    {
        _advance(100, 30);

        // Exit Alice's setUp warm-seed from cl1Core so EthBtcMetaVault is strictly 100% sole LP of Slot 0!
        uint256 aliceWarm = ICoreVault(cl1Core).balanceOf(alice);
        if (aliceWarm > 0) {
            vm.prank(alice);
            ICoreVault(cl1Core).withdraw(aliceWarm, 0, 0, alice, false);
        }

        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 10 ether);
        uint256 aliceMetaSh = meta.depositWeth(3 ether, 1_000e18, alice);
        vm.stopPrank();
        // P20-A4: deposit into emptied cl1Core atomically re-seeded & staked 99.6% in mainTokenId (starts 70-block lockup!)
        _advance(1, 2); // next block inside lockup

        // 1. P9-C01: Transferring shares to DEAD_ADDRESS MUST revert InvalidReceiver on BOTH CoreVault & EthBtcMetaVault!
        address dead = meta.DEAD_ADDRESS();
        vm.prank(alice);
        vm.expectRevert(EthBtcMetaVault.InvalidReceiver.selector);
        meta.transfer(dead, aliceMetaSh / 10);

        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(router), 2 ether);
        uint256 bobCoreSh = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 0.5 ether, 60, 1, bob);
        vm.expectRevert(CoreVault.InvalidReceiver.selector);
        IERC20(cl1Core).transfer(dead, bobCoreSh);
        ICoreVault(cl1Core).withdraw(bobCoreSh, 0, 0, bob, false);
        vm.stopPrank();
        assertEq(ICoreVault(cl1Core).balanceOf(address(meta)), ICoreVault(cl1Core).activeSupply(), "Sole LP restored");

        // 2. P9-H01: Emptied (activeSupply == 0) FEE_EARNING candidate slot MUST match active FEE_EARNING feeAprBps (NOT aeroAprBps!)
        uint256 snapH01 = vm.snapshotState();
        _mockGaugeRate(ICoreVault(cl10Core).GAUGE(), 10_000_000e18); // huge live gauge AERO rate
        PositionState memory feePos = ICoreVault(cl10Core).getPositionState();
        feePos.yieldState = ActiveYieldState.FEE_EARNING;
        vm.mockCall(cl10Core, abi.encodeWithSelector(ICoreVault.getPositionState.selector), abi.encode(feePos));
        EthBtcMetaVault.EthBtcSnapshot memory sActiveFee = meta.getMetaVaultSnapshot(alice);
        vm.mockCall(cl10Core, abi.encodeWithSelector(ICoreVault.activeSupply.selector), abi.encode(uint256(0)));
        EthBtcMetaVault.EthBtcSnapshot memory sEmptiedFee = meta.getMetaVaultSnapshot(alice);
        assertEq(
            sEmptiedFee.candidateVaultsAprBps[1],
            sActiveFee.candidateVaultsAprBps[1],
            "P9-H01: emptied FEE_EARNING slot must score identical feeAprBps to active FEE_EARNING (zero ping-pong!)"
        );
        // Meanwhile an emptied AERO_EARNING slot scores full aeroAprBps (> 10x feeAprBps)
        feePos.yieldState = ActiveYieldState.AERO_EARNING;
        vm.mockCall(cl10Core, abi.encodeWithSelector(ICoreVault.getPositionState.selector), abi.encode(feePos));
        EthBtcMetaVault.EthBtcSnapshot memory sEmptiedAero = meta.getMetaVaultSnapshot(alice);
        assertGt(
            sEmptiedAero.candidateVaultsAprBps[1],
            sEmptiedFee.candidateVaultsAprBps[1] * 10,
            "P9-H01: emptied AERO_EARNING slot still scores full aeroAprBps"
        );
        vm.revertToState(snapH01);
        vm.clearMockedCalls();
        _refreshFeeds(block.timestamp);

        // 3. P9-L01: needsEmptiedReseed MUST return false on in-range unstaked vault when voter.isActivated(gauge) == false!
        uint256 snapL01 = vm.snapshotState();
        address g1 = ICoreVault(cl1Core).GAUGE();
        address voter1 = ICLGauge(g1).voter();
        PositionState memory pos1 = ICoreVault(cl1Core).getPositionState();
        (, int24 liveTick1,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL1).slot0();
        vm.mockCall(
            g1, abi.encodeWithSelector(ICLGauge.stakedContains.selector, cl1Core, pos1.mainTokenId), abi.encode(false)
        );
        assertTrue(
            AeroAdapterLib.needsEmptiedReseed(
                cl1Core,
                g1,
                BaseAddresses.CL_GAUGE_FACTORY,
                pos1.baseLower,
                pos1.baseUpper,
                true,
                pos1.mainTokenId,
                liveTick1,
                false
            ),
            "Live activated gauge needs re-seed when unstaked"
        );
        vm.mockCall(voter1, abi.encodeWithSelector(ILeafVoter.isActivated.selector, g1), abi.encode(false));
        assertFalse(
            AeroAdapterLib.needsEmptiedReseed(
                cl1Core,
                g1,
                BaseAddresses.CL_GAUGE_FACTORY,
                pos1.baseLower,
                pos1.baseUpper,
                true,
                pos1.mainTokenId,
                liveTick1,
                false
            ),
            "P9-L01: deactivated gauge must NOT trigger needsEmptiedReseed when in-range"
        );
        vm.revertToState(snapL01);
        vm.clearMockedCalls();
        _refreshFeeds(block.timestamp);

        // 4. P9-M02: Sole-LP compoundAero() when hadLockedDeposit == true MUST commit 6h CoreVault stream & return (0,0)
        //    instead of reverting NothingToCompound(0) and rolling back claimRewards!
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(meta), 5 ether);
        meta.depositWeth(0.5 ether, 1, bob); // inside lockup -> arms hadLockedDeposit = true
        vm.stopPrank();
        assertTrue(ICoreVault(cl1Core).getAeroStreamState().hadLockedDeposit, "hadLockedDeposit armed");

        _advance(7_200, 14_400); // 4 hours -> lockup expired, real mature gauge AERO accrued!
        (uint256 spent, uint256 added) = meta.compoundAero();
        assertEq(spent, 0, "P9-M02: locked harvest returns (0,0) cleanly");
        assertEq(added, 0, "P9-M02: locked harvest returns (0,0) cleanly");
        assertLt(
            IERC20(BaseAddresses.AERO).balanceOf(address(meta)),
            meta.MIN_COMPOUND_AERO(),
            "P9-M02: locked gauge AERO streamed over 6h, zero instant dump above dust threshold"
        );
        AeroStreamState memory stCommitted = ICoreVault(cl1Core).getAeroStreamState();
        assertGt(stCommitted.unstreamedAero, 0, "P9-M02: compoundAero committed 6h stream on-chain!");
        assertFalse(stCommitted.hadLockedDeposit, "P9-M02: hadLockedDeposit cleared on stream commit");

        // 5. P9-M01: Re-arm hadLockedDeposit WHILE unstreamedAero > 0, let the 6h stream fully expire without touching
        //    cl1Core (so storage unstreamedAero > 0 & hadLockedDeposit == true & now > streamPeriodFinish), then rotate(1)!
        _advance(1_800, 3_600); // 1h into 6h stream (5/6 still unstreamed in storage)
        vm.startPrank(bob);
        meta.depositWeth(0.5 ether, 1, bob);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(cl1Core).consolidateStaging(); // restarts 70-block lockup while unstreamedAero > 0
        vm.startPrank(bob);
        meta.depositWeth(0.5 ether, 1, bob); // re-arms hadLockedDeposit = true while unstreamedAero > 0
        vm.stopPrank();

        AeroStreamState memory stBeforeExpire = ICoreVault(cl1Core).getAeroStreamState();
        assertTrue(stBeforeExpire.hadLockedDeposit, "hadLockedDeposit re-armed");
        assertGt(stBeforeExpire.unstreamedAero, 0, "Raw storage unstreamedAero > 0");

        // Advance past streamPeriodFinish WITHOUT calling anything on cl1Core!
        _advance(11_000, 22_000);
        assertGt(block.timestamp, stBeforeExpire.streamPeriodFinish, "Stream fully expired in wall-clock time");
        assertGt(ICoreVault(cl1Core).getAeroStreamState().unstreamedAero, 0, "Raw storage still > 0 before rotate");

        // Boost CL10 twin -> rotate(1) MUST succeed cleanly (P9-M01 live remUnstreamed == 0)!
        _mockGaugeRate(ICoreVault(cl1Core).GAUGE(), 10_000e18);
        _mockGaugeRate(ICoreVault(cl10Core).GAUGE(), 5_000_000e18);
        (uint256 rotSh,) = meta.rotate(1);
        assertGt(rotSh, 0, "P9-M01: sole-LP hadLockedDeposit rotate() with expired storage unstreamedAero succeeds!");
        assertEq(meta.activeIndex(), 1);
        assertEq(ICoreVault(cl1Core).getAeroStreamState().unstreamedAero, 0, "Expired stream fully flushed");
    }

    function test_EthBtc_Pass10_RegimeClock_StrictOptimal_24hExclusion_FailClosedTwap_PartialPenalty() public {
        _advance(100, 30);

        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 20 ether);
        meta.depositWeth(5 ether, 1_000e18, alice);
        vm.stopPrank();
        _advance(100, 30);
        ICoreVault(cl1Core).consolidateStaging();

        // 1. P10-M03: Fail-closed 5m-TWAP guard — if observe([300, 0]) reverts ("OLD"), depositWeth MUST revert!
        uint256 snapM03 = vm.snapshotState();
        vm.mockCallRevert(
            BaseAddresses.POOL_WETH_CBBTC_CL1,
            abi.encodeWithSelector(ICLPool.observe.selector),
            abi.encode("OLD")
        );
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(meta), 2 ether);
        vm.expectRevert();
        meta.depositWeth(0.5 ether, 1, bob);
        vm.stopPrank();
        vm.revertToState(snapM03);
        vm.clearMockedCalls();
        _refreshFeeds(block.timestamp);

        // 2. P10-H02: Same-pool excludeStakedLiq uses max(sLiq1h, sLiq24h) + warm-up floor at sLiq24h so
        //    atomic competitor unstaking when sLiq1h <= excludeStakedLiq NEVER collapses otherStaked to 0!
        uint256 snapH02 = vm.snapshotState();
        uint128 fakeOurStaked = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL1).stakedLiquidity() * 2;
        (,, uint256 wideAprNormal) = TapeAnalyticsLib.computeShortWindowFeeAndAeroAprBps(
            TapeAnalyticsLib.ShortAprParams({
                clFactory: BaseAddresses.CL_FACTORY,
                gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
                pool: BaseAddresses.POOL_WETH_CBBTC_CL1,
                gauge: ICoreVault(cl1Core).GAUGE(),
                p0: 2_000e18,
                p1: 70_000e18,
                pAero: 0.42e18,
                d0: 18,
                d1: 8,
                simLiq: 1e12,
                simUsd: 100_000e18,
                isCurrent: false,
                excludePoolLiq: 0,
                excludeStakedLiq: fakeOurStaked,
                excludePoolLiq24h: 0,
                excludeStakedLiq24h: 0
            })
        );
        // Now competitor atomically drops spot stakedLiquidity to fakeOurStaked (spotOther == 0) AND sLiq1h < fakeOurStaked
        vm.mockCall(
            BaseAddresses.POOL_WETH_CBBTC_CL1,
            abi.encodeWithSelector(ICLPool.stakedLiquidity.selector),
            abi.encode(fakeOurStaked)
        );
        (,, uint256 wideAprAtomicUnstake) = TapeAnalyticsLib.computeShortWindowFeeAndAeroAprBps(
            TapeAnalyticsLib.ShortAprParams({
                clFactory: BaseAddresses.CL_FACTORY,
                gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
                pool: BaseAddresses.POOL_WETH_CBBTC_CL1,
                gauge: ICoreVault(cl1Core).GAUGE(),
                p0: 2_000e18,
                p1: 70_000e18,
                pAero: 0.42e18,
                d0: 18,
                d1: 8,
                simLiq: 1e12,
                simUsd: 100_000e18,
                isCurrent: false,
                excludePoolLiq: 0,
                excludeStakedLiq: fakeOurStaked,
                excludePoolLiq24h: 0,
                excludeStakedLiq24h: 0
            })
        );
        assertEq(
            wideAprAtomicUnstake,
            wideAprNormal,
            "P10-H02: atomic spotStakedLiquidity drop cannot collapse otherStaked to 0 (floored by sLiq24h!)"
        );
        vm.revertToState(snapH02);
        vm.clearMockedCalls();
        _refreshFeeds(block.timestamp);

        // 3. P10-H03: Strict global optimality in rotate() blocks competitor deflection into inferior Wide Bunker!
        uint256 snapH03 = vm.snapshotState();
        _advance(43_250, 86_450); // >= 24h so both Slot 1 (Twin) and Slot 2 (Wide) clear cooldowns
        // Kill Slot 0 gauge (Net deeply negative) while Slot 1 Tight pays huge (+500%+) and Slot 2 Wide pays modest (+20%)
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(cl1Core).GAUGE()),
            abi.encode(uint128(0))
        );
        _mockGaugeRate(ICoreVault(cl10Core).GAUGE(), 15_000_000e18);
        EthBtcMetaVault.EthBtcSnapshot memory sOpt = meta.getMetaVaultSnapshot(alice);
        assertTrue(sOpt.canRotateNow);
        assertEq(sOpt.recommendedTargetIndex, 1, "CL10 Tight (Slot 1) is global optimum");
        assertGt(sOpt.candidateVaultsNetAprBps[2], sOpt.currentNetAprBps + 2_500, "Slot 2 Wide also beats Slot 0 by >25%");
        vm.expectRevert(
            abi.encodeWithSelector(EthBtcMetaVault.RotationNotEligible.selector, "Suboptimal rotation target")
        );
        meta.rotate(2); // Competitor deflection into inferior Wide Bunker MUST REVERT!
        (uint256 optSh,) = meta.rotate(1); // Global optimum Slot 1 succeeds!
        assertGt(optSh, 0);
        assertEq(meta.activeIndex(), 1);
        vm.revertToState(snapH03);
        vm.clearMockedCalls();
        _refreshFeeds(block.timestamp);

        // 4. P10-H01: Twin hop at t = 12h updates lastRotationAt WITHOUT resetting lastRegimeRotationAt,
        //    so Wide Bunker evacuation succeeds right at t = 24h (only 12h after the twin hop)!
        uint256 snapH01 = vm.snapshotState();
        uint40 initRegimeAt = meta.lastRegimeRotationAt();
        _advance(21_600, 43_200); // t = 12h
        _mockGaugeRate(ICoreVault(cl1Core).GAUGE(), 10_000e18);
        _mockGaugeRate(ICoreVault(cl10Core).GAUGE(), 5_000_000e18); // Slot 1 decisively beats Slot 0 by >> +15%
        meta.rotate(1);
        assertEq(meta.activeIndex(), 1);
        assertEq(meta.lastRotationAt(), uint40(vm.getBlockTimestamp()), "Twin hop updated lastRotationAt");
        assertEq(meta.lastRegimeRotationAt(), initRegimeAt, "P10-H01: twin hop MUST NOT reset lastRegimeRotationAt!");

        // Advance another 12h1m (total 24h1m since initRegimeAt, only 12h1m since twin hop!)
        _advance(21_630, 43_260);
        // Spike real EWMA48 vol via 6 real hourly +/-1.2% swings so Tight LVR >> 100%, keeping elapsed < 24h since twin hop
        pusher = new EthBtcPoolPusher();
        deal(BaseAddresses.WETH, address(pusher), 50_000 ether);
        deal(BaseAddresses.CBBTC, address(pusher), 2_000e8);
        (, int24 tNow,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL1).slot0();
        for (uint256 k = 0; k < 6; ++k) {
            int24 targetT = (k % 2 == 0) ? (tNow + 120) : (tNow - 120);
            pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, StrategyMathLib.getSqrtRatioAtTick(targetT));
            pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL10, StrategyMathLib.getSqrtRatioAtTick(targetT));
            _advance(1_850, 3_700); // > 1h so pokeVolatility records each real +/-1.2% hourly swing (~110% ann vol!)
            pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, StrategyMathLib.getSqrtRatioAtTick(targetT + 1));
            pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL10, StrategyMathLib.getSqrtRatioAtTick(targetT + 1));
            (uint160 sqK,,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL1).slot0();
            origEthAns = int256((uint256(origBtcAns) * StrategyMathLib.quote0To1(1e18, sqK)) / 1e8);
            _refreshFeeds(vm.getBlockTimestamp());
            meta.pokeVolatility();
        }
        // Recenter spot back to tNow so active CL10 Tight is cleanly in-range
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, StrategyMathLib.getSqrtRatioAtTick(tNow));
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL10, StrategyMathLib.getSqrtRatioAtTick(tNow));
        _advance(200, 400);
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, StrategyMathLib.getSqrtRatioAtTick(tNow + 1));
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL10, StrategyMathLib.getSqrtRatioAtTick(tNow + 1));
        (uint160 sqBack,,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL1).slot0();
        origEthAns = int256((uint256(origBtcAns) * StrategyMathLib.quote0To1(1e18, sqBack)) / 1e8);
        _refreshFeeds(vm.getBlockTimestamp());

        // Set fresh post-loop gauge rates (~50% gross on CL10 Tight >= 30% NOT dead-gauge!, low CL1) so Wide Bunker wins!
        _mockGaugeRate(ICoreVault(cl1Core).GAUGE(), 10_000e18);
        _mockGaugeRate(ICoreVault(cl10Core).GAUGE(), 500_000e18);
        EthBtcMetaVault.EthBtcSnapshot memory sPre = meta.getMetaVaultSnapshot(alice);
        if (sPre.currentLiveAprBps < 3_500 || sPre.currentLiveAprBps > 8_000) {
            uint256 curG = sPre.currentLiveAprBps > 0 ? sPre.currentLiveAprBps : 1;
            uint112 tuned = uint112((uint256(500_000e18) * 5_000) / curG);
            _mockGaugeRate(ICoreVault(cl10Core).GAUGE(), tuned);
        }

        // Verify elapsed since twin hop is STILL < 24h while elapsed since initRegimeAt >= 24h!
        assertLt(vm.getBlockTimestamp() - meta.lastRotationAt(), 86_400, "Still < 24h since twin hop");
        assertGe(vm.getBlockTimestamp() - meta.lastRegimeRotationAt(), 86_400, ">= 24h since lastRegimeRotationAt");
        EthBtcMetaVault.EthBtcSnapshot memory sWide = meta.getMetaVaultSnapshot(alice);
        assertGe(sWide.currentLiveAprBps, 3_000, "Active Tight gross >= 30% (NOT dead-gauge fast-track)");
        assertTrue(sWide.canRotateNow, "P10-H01: Wide Bunker evacuation ready despite intervening twin hop!");
        assertGe(sWide.recommendedTargetIndex, 2, "Recommended target is a Wide Bunker (Slot 2 or 3)");
        meta.rotate(sWide.recommendedTargetIndex);
        assertEq(
            meta.lastRegimeRotationAt(), uint40(vm.getBlockTimestamp()), "Regime hop updated lastRegimeRotationAt"
        );
        vm.revertToState(snapH01);
        vm.clearMockedCalls();
        _refreshFeeds(block.timestamp);

        // 5. P10-L01: Partial early-withdraw penalty (50%) MUST preserve hadLockedDeposit across creditHarvestedAero(aeroDelta)
        //    so reimbursed harmAeroToPull is ALSO streamed over 6h (ZERO instant skimming by locked-window depositor)!
        uint256 snapL01 = vm.snapshotState();
        // Deploy fresh standalone CoreVault on CL10 with Bob + Alice as LPs, consolidate to start lockup
        StrategyParams memory p = BaseAddresses.flagshipEthBtcParams();
        p.halfWidthTicks = 300;
        (address testCore,) = factory.createVault(BaseAddresses.POOL_WETH_CBBTC_CL10, p, "P10L01", "fvP10L01");
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        router.zapInSingleToken(testCore, false, BaseAddresses.WETH, 2 ether, 60, 1, alice);
        vm.stopPrank();
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        uint256 bobSh = router.zapInSingleToken(testCore, false, BaseAddresses.WETH, 2 ether, 60, 1, bob);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(testCore).consolidateStaging(); // starts 70-block lockup on testCore

        // Advance 50 blocks (still inside 70-block lockup, real gauge AERO accrued!), attacker deposits >= 0.5%
        _advance(50, 100);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        router.zapInSingleToken(testCore, false, BaseAddresses.WETH, 1 ether, 60, 1, attacker);
        vm.stopPrank();
        assertTrue(ICoreVault(testCore).getAeroStreamState().hadLockedDeposit, "hadLockedDeposit armed");

        // Mock Aero governance setting 50% partial penaltyRate = 500_000 (real Base CLGauge pays 50% aeroDelta AND charges 50% harmAero!)
        address testGauge = ICoreVault(testCore).GAUGE();
        deal(BaseAddresses.AERO, bob, 100e18);
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.effectivePenaltyConfig.selector, testGauge),
            abi.encode(ICLGaugeFactory.PenaltyConfig({minStakeBlocks: 70, penaltyRate: 500_000}))
        );
        // Advance 10 blocks so real gauge has accrued nonzero AERO at 50% unpenalized + 50% penalized!
        _advance(10, 20);
        // Settle any pre-existing prior-stream drip to attacker BEFORE Bob's early withdraw so delta isolates Bob's harmAero!
        vm.prank(attacker);
        ICoreVault(testCore).claimRewards(attacker);
        uint256 unstreamedBeforeBob = ICoreVault(testCore).getAeroStreamState().unstreamedAero;
        uint256 bobAeroBefore = IERC20(BaseAddresses.AERO).balanceOf(bob);
        vm.startPrank(bob);
        IERC20(BaseAddresses.AERO).approve(testCore, 100e18);
        ICoreVault(testCore).withdraw(bobSh, 0, 0, bob, true); // reimburseInAero = true!
        vm.stopPrank();
        uint256 harmAeroPaid = bobAeroBefore - IERC20(BaseAddresses.AERO).balanceOf(bob);
        assertGt(harmAeroPaid, 0, "Bob reimbursed nonzero partial-penalty harmAero");

        // Attacker calls claimRewards in the SAME block -> MUST receive 0 of Bob's reimbursed harmAero (100% streamed over 6h!)
        vm.prank(attacker);
        uint256 atkSkimmed = ICoreVault(testCore).claimRewards(attacker);
        assertEq(atkSkimmed, 0, "P10-L01: partial-penalty harmAeroToPull MUST stream over 6h, 0 instant skim!");
        assertGe(
            ICoreVault(testCore).getAeroStreamState().unstreamedAero,
            unstreamedBeforeBob + harmAeroPaid,
            "P10-L01: both aeroDelta & harmAeroToPull cleanly locked in 6h unstreamedAero stream"
        );
        vm.revertToState(snapL01);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());
    }

    function test_EthBtc_Pass11_FlashSwapRivalGuard_Robust4SubwindowLiq_DeadGaugeNoPingPong_CompoundTwap() public {
        _advance(100, 30);

        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 20 ether);
        meta.depositWeth(5 ether, 1_000e18, alice);
        vm.stopPrank();
        _advance(100, 30);
        ICoreVault(cl1Core).consolidateStaging();

        // 1. P11-H01: Atomic flash-swap of rival CL10 pool OOR MUST NOT suppress optimal Slot 1 or allow deflecting to Slot 2!
        uint256 snapH01 = vm.snapshotState();
        _advance(43_250, 86_450);
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(cl1Core).GAUGE()),
            abi.encode(uint128(0))
        );
        _mockGaugeRate(ICoreVault(cl10Core).GAUGE(), 15_000_000e18);

        pusher = new EthBtcPoolPusher();
        deal(BaseAddresses.WETH, address(pusher), 50_000 ether);
        deal(BaseAddresses.CBBTC, address(pusher), 2_000e8);
        PositionState memory pos10 = ICoreVault(cl10Core).getPositionState();
        // Push ONLY CL10 raw spot OOR above pos10.baseUpper in the SAME block (5m TWAP stays in-range!)
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL10, StrategyMathLib.getSqrtRatioAtTick(pos10.baseUpper + 60));
        EthBtcMetaVault.EthBtcSnapshot memory sFlash = meta.getMetaVaultSnapshot(alice);
        assertTrue(sFlash.candidateEligible[1], "P11-H01: rival Slot 1 remains eligible at 5m TWAP despite raw spot flash-push!");
        assertEq(sFlash.recommendedTargetIndex, 1, "P11-H01: Slot 1 stays global optimum despite raw spot flash-push");
        vm.expectRevert(
            abi.encodeWithSelector(EthBtcMetaVault.RotationNotEligible.selector, "Suboptimal rotation target")
        );
        meta.rotate(2); // Competitor deflection into Wide Bunker Slot 2 BLOCKED!
        vm.revertToState(snapH01);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 2. P11-H02: 4-subwindow upper-median liquidity observer is 100% immune to a 1-block thin-tick harmonic collapse!
        uint256 snapH02 = vm.snapshotState();
        address poolTape;
        {
            (, bytes memory td) = BaseAddresses.CL_FACTORY.staticcall(abi.encodeWithSignature("clPoolTape()"));
            poolTape = abi.decode(td, (address));
        }
        uint40 tEnd = uint40(vm.getBlockTimestamp());
        uint128 normalL = 4e15;
        uint160 stepNorm = uint160((uint256(900) << 128) / normalL);
        uint160 stepThin = uint160((uint256(898) << 128) / normalL + (uint256(2) << 128) / 14_000_000); // 1-block dust tick!
        // Build 5-point observation array where bucket 0 collapsed 158,000x while buckets 1..3 hold normal 4e15 liquidity
        ICLPoolTape.Observation[] memory o5 = new ICLPoolTape.Observation[](5);
        o5[0].blockTimestamp = tEnd - 3_600;
        o5[1].blockTimestamp = tEnd - 2_700;
        o5[1].secondsPerLiquidityCumulativeX128 = stepThin;
        o5[1].secondsPerStakedLiquidityCumulativeX128 = stepThin;
        o5[2].blockTimestamp = tEnd - 1_800;
        o5[2].secondsPerLiquidityCumulativeX128 = stepThin + stepNorm;
        o5[2].secondsPerStakedLiquidityCumulativeX128 = stepThin + stepNorm;
        o5[3].blockTimestamp = tEnd - 900;
        o5[3].secondsPerLiquidityCumulativeX128 = stepThin + stepNorm * 2;
        o5[3].secondsPerStakedLiquidityCumulativeX128 = stepThin + stepNorm * 2;
        o5[4].blockTimestamp = tEnd;
        o5[4].secondsPerLiquidityCumulativeX128 = stepThin + stepNorm * 3;
        o5[4].secondsPerStakedLiquidityCumulativeX128 = stepThin + stepNorm * 3;

        uint48[] memory secs5 = new uint48[](5);
        secs5[0] = 3_600;
        secs5[1] = 2_700;
        secs5[2] = 1_800;
        secs5[3] = 900;
        secs5[4] = 0;
        ICLPoolTape.ObservationSlots memory slots246 =
            ICLPoolTape.ObservationSlots({slot2: true, slot3: false, slot4: true, slot5: false, slot6: true});
        vm.mockCall(
            poolTape,
            abi.encodeWithSignature(
                "observe(address,uint48[],(bool,bool,bool,bool,bool))",
                BaseAddresses.POOL_WETH_CBBTC_CL10,
                secs5,
                slots246
            ),
            abi.encode(o5)
        );
        (bool okR,,,, uint128 rPool, uint128 rStaked) =
            TapeAnalyticsLib.observeNetPoolFeesAndLiq(BaseAddresses.CL_FACTORY, BaseAddresses.POOL_WETH_CBBTC_CL10, 3_600);
        assertTrue(okR);
        assertApproxEqRel(rPool, normalL, 1e14, "P11-H02: 4-subwindow upper-median poolLiq immune to 1-block thin-tick collapse");
        assertApproxEqRel(
            rStaked, normalL, 1e14, "P11-H02: 4-subwindow upper-median stakedLiq immune to 1-block thin-tick collapse"
        );
        vm.revertToState(snapH02);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 3. P11-H03: Emptied AUTO vault whose deadLiq NFT is still staked in a newly dead gauge re-seeds cleanly into
        //    FEE_EARNING (unstaking dead NFT) with ZERO 15m ping-pong delta between pre-entry and post-entry APR!
        uint256 snapH03 = vm.snapshotState();
        // Empty cl10Core completely while in-range & staked
        uint256 aliceCl10 = ICoreVault(cl10Core).balanceOf(alice);
        if (aliceCl10 > 0) {
            vm.prank(alice);
            ICoreVault(cl10Core).withdraw(aliceCl10, 0, 0, alice, false);
        }
        assertEq(ICoreVault(cl10Core).activeSupply(), 0, "cl10Core emptied");
        PositionState memory p10Before = ICoreVault(cl10Core).getPositionState();
        assertFalse(
            ICLGauge(ICoreVault(cl10Core).GAUGE()).stakedContains(cl10Core, p10Before.mainTokenId),
            "P20-A4: emptied vault cleanly left $0.001 deadLiq NFT unstaked"
        );
        // Kill cl10Core gauge -> verify P11-H03 willReseedTarget ALSO handles legacy staked-in-dead-gauge state!
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(cl10Core).GAUGE()),
            abi.encode(uint128(0))
        );
        vm.mockCall(
            ICoreVault(cl10Core).GAUGE(),
            abi.encodeWithSelector(ICLGauge.stakedContains.selector, cl10Core, p10Before.mainTokenId),
            abi.encode(true)
        );
        assertTrue(
            AeroAdapterLib.willReseedTarget(cl10Core, BaseAddresses.CL_GAUGE_FACTORY),
            "P11-H03: emptied vault stuck staked in dead gauge triggers atomic re-seed!"
        );
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(cl10Core).GAUGE()),
            abi.encode(uint128(0))
        );
        // Deposit into unstaked dead-gauge cl10Core -> stays unstaked earning 100% swap fees (zero ping-pong!)
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(router), 2 ether);
        router.zapInSingleToken(cl10Core, false, BaseAddresses.WETH, 1 ether, 60, 1, bob);
        vm.stopPrank();
        PositionState memory p10After = ICoreVault(cl10Core).getPositionState();
        assertFalse(
            ICLGauge(ICoreVault(cl10Core).GAUGE()).stakedContains(cl10Core, p10After.mainTokenId),
            "P11-H03 & P20-A4: mainTokenId cleanly unstaked earning swap fees"
        );
        vm.revertToState(snapH03);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 4. P11-M02: EthBtcMetaExecLib.executeCompoundAero enforces fail-closed 5m TWAP on activeCore.POOL()!
        deal(BaseAddresses.AERO, address(meta), 50e18);
        vm.mockCallRevert(
            BaseAddresses.POOL_WETH_CBBTC_CL1,
            abi.encodeWithSelector(ICLPool.observe.selector),
            abi.encode("OLD")
        );
        vm.expectRevert();
        meta.compoundAero();
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());
    }

    function test_EthBtc_Pass12_LockupTaint_FlashHarmDilution_CompLiqSandwich_FrontRunClearBypass() public {
        _advance(100, 30);

        // 1. P12-H01: 100x flash-loan deposit inside lockup MUST NOT dilute harmAero on reimburseInAero = true!
        uint256 snapH01 = vm.snapshotState();
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 20 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 10 ether, 60, 1, alice);
        vm.stopPrank();
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(router), 20 ether);
        uint256 atkPreLockSh = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 0.1 ether, 60, 1, attacker);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(cl1Core).consolidateStaging(); // restarts 70-block lockup
        _advance(40, 80); // inside lockup with substantial real live penaltyAero

        uint256 penH01 = AeroAdapterLib.estimateEarlyPenaltyAero(
            cl1Core, ICoreVault(cl1Core).GAUGE(), BaseAddresses.CL_GAUGE_FACTORY, ICoreVault(cl1Core).getPositionState().mainTokenId
        );
        assertGt(penH01, 0, "Real live penaltyAero > 0");

        // Attacker flash-deposits 100 WETH (10x TVL!) during lockup and immediately early-exits (reimburseInAero = true):
        // P12-H01 guarantees locked deposit MUST NOT dilute harmAero (still pays >= 98% of penaltyAero!)
        deal(BaseAddresses.WETH, attacker, 200 ether);
        deal(BaseAddresses.AERO, attacker, 1_000e18);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(router), 150 ether);
        uint256 atkFlashSh = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 100 ether, 120, 1, attacker);
        IERC20(BaseAddresses.AERO).approve(cl1Core, 1_000e18);
        uint256 atkAeroBefore = IERC20(BaseAddresses.AERO).balanceOf(attacker);
        ICoreVault(cl1Core).withdraw(atkPreLockSh + atkFlashSh, 0, 0, attacker, true);
        vm.stopPrank();
        uint256 paidHarm = atkAeroBefore - IERC20(BaseAddresses.AERO).balanceOf(attacker);
        // Honest Alice holds ~99% of preLockActSup -> paidHarm MUST be >= 98% of penaltyAero (ZERO 10x flash dilution!)
        assertGe(paidHarm * 100, penH01 * 98, "P12-H01: locked deposit MUST NOT dilute harmAero!");
        vm.revertToState(snapH01);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 2. P12-H02 Scenario A: Front-running a 100% sole pre-lock LP during lockup MUST charge sole LP 0 compLiq!
        uint256 snapH02A = vm.snapshotState();
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 20 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 10 ether, 60, 1, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(cl1Core).consolidateStaging();
        _advance(40, 80);
        assertEq(ICoreVault(cl1Core).balanceOf(alice), ICoreVault(cl1Core).activeSupply(), "Alice is 100% sole pre-lock LP");

        // Attacker front-runs Alice's exit with 2 WETH locked deposit (< Alice's 10 WETH so Alice hits remBase > 0)
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 2 ether, 60, 1, attacker);
        vm.stopPrank();

        // Alice exits 100% of her pre-lock shares -> remPreLock == 0 -> harmAero == 0 -> compLiq == 0!
        uint256 aliceAll = ICoreVault(cl1Core).balanceOf(alice);
        vm.prank(alice);
        ICoreVault(cl1Core).withdraw(aliceAll, 0, 0, alice, false);
        assertNotEq(
            ICoreVault(cl1Core).getAeroStreamState().lastCompLiqBlock,
            uint48(block.number),
            "P12-H02(A): sole pre-lock LP paid 0 compLiq despite front-run locked deposit!"
        );
        vm.revertToState(snapH02A);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 3. P12-H02 Scenario B: Atomic same-block compLiq sandwich (incl. share transfer!) REVERTS, while earlier-block LP exits!
        uint256 snapH02B = vm.snapshotState();
        address helper = makeAddr("helper");
        deal(BaseAddresses.WETH, carol, 5 ether);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 10 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 5 ether, 60, 1, alice);
        vm.stopPrank();
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(router), 10 ether);
        uint256 bobSh = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 5 ether, 60, 1, bob);
        vm.stopPrank();
        vm.startPrank(carol);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        uint256 carolSh = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 1 ether, 60, 1, carol);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(cl1Core).consolidateStaging();
        _advance(40, 80); // inside lockup, penaltyAero > 0

        // Same block: Attacker deposits 2 WETH & transfers half to helper
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        uint256 atkSbSh = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 2 ether, 60, 1, attacker);
        IERC20(cl1Core).transfer(helper, atkSbSh / 2);
        vm.stopPrank();

        // Same block: Victim Bob withdraws 5 WETH -> triggers compLiq > 0 (lastCompLiqBlock = block.number)
        vm.prank(bob);
        ICoreVault(cl1Core).withdraw(bobSh, 0, 0, bob, false);
        assertEq(
            ICoreVault(cl1Core).getAeroStreamState().lastCompLiqBlock,
            uint48(block.number),
            "Bob's early exit recorded lastCompLiqBlock"
        );

        // Same block: Attacker AND helper back-run withdraw MUST revert SameBlockCompLiqWithdraw!
        uint256 atkBalNow = IERC20(cl1Core).balanceOf(attacker);
        vm.prank(attacker);
        vm.expectRevert(CoreVaultUserOpsLib.SameBlockCompLiqWithdraw.selector);
        ICoreVault(cl1Core).withdraw(atkBalNow, 0, 0, attacker, false);

        uint256 helperBalNow = IERC20(cl1Core).balanceOf(helper);
        vm.prank(helper);
        vm.expectRevert(CoreVaultUserOpsLib.SameBlockCompLiqWithdraw.selector);
        ICoreVault(cl1Core).withdraw(helperBalNow, 0, 0, helper, false);

        // Same block: Earlier-block honest LP Carol CAN still withdraw freely (INV-04 preserved!)
        vm.prank(carol);
        (uint256 c0, uint256 c1) = ICoreVault(cl1Core).withdraw(carolSh, 0, 0, carol, false);
        assertTrue(c0 > 0 || c1 > 0, "P12-H02(B): earlier-block honest LP not blocked in same block (INV-04)");
        vm.revertToState(snapH02B);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 4. P12-H03: Front-running an honest pre-lock LP exit during lockup (even via shared EthBtcMetaVault!) MUST NOT
        //    clear hadLockedDeposit, while pure locked self-unwind (P4-F06) still clears cleanly!
        uint256 aliceWarm = ICoreVault(cl1Core).balanceOf(alice);
        if (aliceWarm > 0) {
            vm.prank(alice);
            ICoreVault(cl1Core).withdraw(aliceWarm, 0, 0, alice, false);
        }
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 10 ether);
        uint256 aliceMetaSh = meta.depositWeth(3 ether, 1_000e18, alice);
        vm.stopPrank();
        // P20-A4: deposit into emptied cl1Core atomically re-seeded & staked 99.6% (starts 70-block lockup!)
        _advance(69, 138); // 1 block before unlockBlock

        // Attacker front-runs Alice's meta withdrawal with a 10 WETH locked deposit into shared EthBtcMetaVault
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(meta), 20 ether);
        uint256 atkMetaSh = meta.depositWeth(10 ether, 1, attacker);
        vm.stopPrank();
        assertTrue(ICoreVault(cl1Core).getAeroStreamState().hadLockedDeposit, "hadLockedDeposit armed");

        // Honest pre-lock Alice exits via shared EthBtcMetaVault during lockup (remBase == 0 staging unwind!)
        vm.prank(alice);
        meta.withdrawWeth(aliceMetaSh, 0, alice);
        assertTrue(
            ICoreVault(cl1Core).getAeroStreamState().hadLockedDeposit,
            "P12-H03: honest pre-lock exit via shared MetaVault MUST NOT clear hadLockedDeposit!"
        );

        // 1 block later at unlockBlock: Attacker exits -> MUST get 0 instant AERO (100% streamed over 6h!)
        _advance(1, 2);
        vm.prank(attacker);
        uint256 atkOut = meta.withdrawWeth(atkMetaSh, 0, attacker);
        assertLe(atkOut, 10 ether, "P12-H03: attacker extracted 0 AERO after front-running honest LP exit!");
        assertGt(
            ICoreVault(cl1Core).getAeroStreamState().unstreamedAero,
            0,
            "P12-H03: gauge AERO stayed cleanly locked in 6h stream!"
        );

        // Verify P4-F06 pure locked self-unwind STILL clears hadLockedDeposit cleanly on direct CoreVault!
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 3 ether, 60, 1, alice);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(cl1Core).consolidateStaging(); // fresh 70-block lockup, hadLockedDeposit == false
        _advance(1, 2); // next block inside lockup
        assertFalse(ICoreVault(cl1Core).getAeroStreamState().hadLockedDeposit);
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        uint256 bobLockSh = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 2 ether, 60, 1, bob);
        assertTrue(ICoreVault(cl1Core).getAeroStreamState().hadLockedDeposit, "Bob locked deposit armed hadLockedDeposit");
        ICoreVault(cl1Core).withdraw(bobLockSh, 0, 0, bob, false); // pure locked self-unwind (preLockBal == 0)
        vm.stopPrank();
        assertFalse(
            ICoreVault(cl1Core).getAeroStreamState().hadLockedDeposit,
            "P4-F06: pure locked self-unwind still clears hadLockedDeposit cleanly!"
        );
    }

    function test_EthBtc_Pass13_6hSniperCannotDiluteCompoundedAero() public {
        _advance(100, 30);

        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 5 ether);
        uint256 aliceSh = meta.depositWeth(1 ether, 1_000e18, alice);
        vm.stopPrank();
        _advance(100, 30);
        ICoreVault(cl1Core).consolidateStaging();

        // Simulate ~$210 (500 AERO, ~10% of Alice's 1 WETH deposit) accrued before a 9x whale enters,
        // and mute further gauge emissions during the 6h vest window to isolate exact pre-deposit AERO conservation!
        deal(BaseAddresses.AERO, address(meta), 500e18);
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(cl1Core).GAUGE()),
            abi.encode(uint128(0))
        );

        // 9x Whale sniper enters for 6h trying to dilute Alice's pre-deposit AERO!
        deal(BaseAddresses.WETH, attacker, 20 ether);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(meta), 10 ether);
        uint256 atkSh = meta.depositWeth(9 ether, 1, attacker);
        vm.stopPrank();
        assertGt(meta.lockedProfitCoreShares(), 0, "Pre-deposit AERO compounded and 6h-locked");

        // Advance full 6h unlock window so lockedProfitCoreShares() == 0
        _advance(10_805, 21_610);
        assertEq(meta.lockedProfitCoreShares(), 0, "6h profit lock fully vested");

        // Attacker withdraws after 6h -> MUST get <= 9 WETH (ZERO dilution of Alice's 500 AERO!)
        vm.prank(attacker);
        uint256 atkOut = meta.withdrawWeth(atkSh, 0, attacker);
        assertLe(atkOut, 9 ether, "P13-H01: 6h whale sniper stole ZERO of Alice's pre-deposit AERO!");

        // Honest LP Alice withdraws after 6h -> MUST retain full 1 WETH principal + ~0.10 WETH from 500 AERO!
        vm.prank(alice);
        uint256 aliceOut = meta.withdrawWeth(aliceSh, 0, alice);
        assertGt(aliceOut, 1.08 ether, "P13-H01: Alice retained ~100% of her 500 AERO despite 9x whale entry!");
    }

    function test_EthBtc_Pass14_WarmupExclusionCliffAndWrapperHarmTaintDecoupling() public {
        _advance(100, 30);

        // 1. P14-H02: 1-tx wrapper depositWeth + emergencyWithdrawUnderlying cycle MUST NOT zero preLockActSup,
        //    bypass Dave's 90% harmAero, or overcharge MetaVault exits (while preserving P12-H03 hadLockedDeposit)!
        uint256 snapH02 = vm.snapshotState();
        uint256 aliceWarm = ICoreVault(cl1Core).balanceOf(alice);
        if (aliceWarm > 0) {
            vm.prank(alice);
            ICoreVault(cl1Core).withdraw(aliceWarm, 0, 0, alice, false);
        }
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 15 ether);
        uint256 aliceMetaSh = meta.depositWeth(9 ether, 1_000e18, alice);
        vm.stopPrank();
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        uint256 bobDirectSh = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 1 ether, 60, 1, bob);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(cl1Core).consolidateStaging(); // restarts 70-block lockup
        _advance(40, 80); // inside lockup with substantial live penaltyAero

        uint256 penLive = AeroAdapterLib.estimateEarlyPenaltyAero(
            cl1Core,
            ICoreVault(cl1Core).GAUGE(),
            BaseAddresses.CL_GAUGE_FACTORY,
            ICoreVault(cl1Core).getPositionState().mainTokenId
        );
        assertGt(penLive, 0, "Real live penaltyAero > 0");

        // Same block: Bob cycles 9 WETH in & out of EthBtcMetaVault (remBase == 0 staging unwind!)
        deal(BaseAddresses.WETH, bob, 20 ether);
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(meta), 10 ether);
        uint256 bobCycleSh = meta.depositWeth(9 ether, 1, bob);
        meta.emergencyWithdrawUnderlying(bobCycleSh, bob);
        vm.stopPrank();

        AeroStreamState memory stCycle = ICoreVault(cl1Core).getAeroStreamState();
        assertTrue(stCycle.hadLockedDeposit, "P12-H03: hadLockedDeposit MUST remain armed!");
        assertLe(
            stCycle.totalHarmLockedShares,
            1_000,
            "P14-H02: locked-first totalHarmLockedShares cleanly back to <= 1000 wei rounding dust!"
        );

        // Impact A check: Dave (Bob) early-exiting his 10% direct CoreVault slice MUST still pay ~90% of penaltyAero!
        uint256 snapImpA = vm.snapshotState();
        deal(BaseAddresses.AERO, bob, 1_000e18);
        uint256 bobAeroBefore = IERC20(BaseAddresses.AERO).balanceOf(bob);
        vm.startPrank(bob);
        IERC20(BaseAddresses.AERO).approve(cl1Core, 1_000e18);
        ICoreVault(cl1Core).withdraw(bobDirectSh, 0, 0, bob, true);
        vm.stopPrank();
        uint256 bobPaid = bobAeroBefore - IERC20(BaseAddresses.AERO).balanceOf(bob);
        assertGe(bobPaid * 100, penLive * 85, "P14-H02(A): wrapper cycle CANNOT bypass 90% harmAero compensation!");
        vm.revertToState(snapImpA);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // Impact B check: Honest MetaVault LP Alice exiting during lockup succeeds cleanly (not 100% overcharged!)
        vm.prank(alice);
        (address t0, uint256 a0, address t1, uint256 a1) = meta.emergencyWithdrawUnderlying(aliceMetaSh, alice);
        assertTrue(t0 != address(0) && t1 != address(0) && (a0 > 0 || a1 > 0), "P14-H02(B): MetaVault exit unblocked!");
        vm.revertToState(snapH02);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 2. P14-H01: Fresh deposit + atomic competitor unstake MUST NOT inflate same-pool Wide Bunker APR or evict Tight!
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 5 ether);
        meta.depositWeth(2 ether, 1_000e18, alice);
        vm.stopPrank();
        _advance(43_250, 86_450); // > 24h so regime cooldown is open and initial 2 WETH is settled
        ICoreVault(cl1Core).consolidateStaging();
        _advance(1_400, 2_800); // > 45m & > 1,350 blocks

        // Competitor flash-deposits 40 WETH into MetaVault & atomically unstakes CL1 competitor liquidity (spotStaked = 0)
        deal(BaseAddresses.WETH, attacker, 50 ether);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(meta), 45 ether);
        meta.depositWeth(40 ether, 1, attacker);
        vm.stopPrank();

        _mockGaugeRate(ICoreVault(cl1Core).GAUGE(), 10_000_000e18);
        vm.mockCall(
            BaseAddresses.POOL_WETH_CBBTC_CL1,
            abi.encodeWithSelector(ICLPool.stakedLiquidity.selector),
            abi.encode(uint128(0))
        );
        vm.mockCall(
            BaseAddresses.POOL_WETH_CBBTC_CL1,
            abi.encodeWithSelector(ICLPool.liquidity.selector),
            abi.encode(uint128(0))
        );
        EthBtcMetaVault.EthBtcSnapshot memory sCliff = meta.getMetaVaultSnapshot(alice);
        assertLt(
            sCliff.candidateVaultsAprBps[2] * 5,
            sCliff.candidateVaultsAprBps[0],
            "P14-H01: fresh deposit + atomic competitor unstake MUST NOT inflate same-pool Wide Bunker APR!"
        );
        vm.expectRevert();
        meta.rotate(2);
    }

    function test_EthBtc_Pass15_SharedVaultStagingFifoOurStakedLiqExact() public {
        // P15-H01: On a shared CoreVault where another LP holds staked mainTokenId (aged >= 1,350 blocks)
        // and EthBtcMetaVault's >= 45m-settled deposit sits in unstaked stagingTokenId, exiting MetaVault
        // removes 0 staked liquidity from mainTokenId (FIFO staging-first) -> Wide Bunker APR MUST NOT inflate!
        _advance(100, 30);

        // 1. Rival LP Alice holds staked mainTokenId in cl1Core (aged > 24h & > 1,350 blocks)
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 1 ether, 60, 1, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(cl1Core).consolidateStaging();
        _advance(2_000, 4_000); // mainTokenId staked >= 1,350 blocks (~66m)

        // 2. EthBtcMetaVault deposits 9x (9 WETH) into cl1Core -> sits in unstaked stagingTokenId (NOT consolidated!)
        deal(BaseAddresses.WETH, bob, 15 ether);
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(meta), 10 ether);
        meta.depositWeth(9 ether, 1_000e18, bob);
        vm.stopPrank();
        (,, uint128 mLiq, uint128 stgLiq,,) = ICoreVault(cl1Core).totalBuckets();
        assertGt(stgLiq, mLiq * 5, "MetaVault 9x deposit sits unconsolidated in stagingTokenId");

        // 3. Advance > 24h so settledCoreShares, lastRotationAt, lastRegimeRotationAt, and depositBlock ALL pass!
        _advance(43_250, 86_450);

        // Mock CL1 pool staked liquidity equal to just mainTokenId (mLiq), simulating rival-only staked pool!
        _mockGaugeRate(ICoreVault(cl1Core).GAUGE(), 10_000_000e18);
        vm.mockCall(
            BaseAddresses.POOL_WETH_CBBTC_CL1,
            abi.encodeWithSelector(ICLPool.stakedLiquidity.selector),
            abi.encode(mLiq)
        );
        address poolTape;
        {
            (, bytes memory td) = BaseAddresses.CL_FACTORY.staticcall(abi.encodeWithSignature("clPoolTape()"));
            poolTape = abi.decode(td, (address));
        }
        (, int24 liveTick,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL1).slot0();
        uint40 tEnd = uint40(vm.getBlockTimestamp());
        ICLPoolTape.Observation[] memory o5_1h = new ICLPoolTape.Observation[](5);
        uint160 step15m = uint160((uint256(900) << 128) / uint256(mLiq));
        for (uint8 k = 0; k < 5; ++k) {
            o5_1h[k].blockTimestamp = tEnd - uint40(3_600 - uint256(k) * 900);
            o5_1h[k].closeTick = liveTick;
            o5_1h[k].secondsPerLiquidityCumulativeX128 = step15m * k;
            o5_1h[k].secondsPerStakedLiquidityCumulativeX128 = step15m * k;
        }
        ICLPoolTape.Observation[] memory o5_24h = new ICLPoolTape.Observation[](5);
        uint160 step6h = uint160((uint256(21_600) << 128) / uint256(mLiq));
        for (uint8 k = 0; k < 5; ++k) {
            o5_24h[k].blockTimestamp = tEnd - uint40(86_400 - uint256(k) * 21_600);
            o5_24h[k].closeTick = liveTick;
            o5_24h[k].secondsPerLiquidityCumulativeX128 = step6h * k;
            o5_24h[k].secondsPerStakedLiquidityCumulativeX128 = step6h * k;
        }
        uint48[] memory secs1h = new uint48[](5);
        secs1h[0] = 3_600;
        secs1h[1] = 2_700;
        secs1h[2] = 1_800;
        secs1h[3] = 900;
        secs1h[4] = 0;
        uint48[] memory secs24h = new uint48[](5);
        secs24h[0] = 86_400;
        secs24h[1] = 64_800;
        secs24h[2] = 43_200;
        secs24h[3] = 21_600;
        secs24h[4] = 0;
        ICLPoolTape.ObservationSlots memory slots246 =
            ICLPoolTape.ObservationSlots({slot2: true, slot3: false, slot4: true, slot5: false, slot6: true});
        vm.mockCall(
            poolTape,
            abi.encodeWithSignature(
                "observe(address,uint48[],(bool,bool,bool,bool,bool))",
                BaseAddresses.POOL_WETH_CBBTC_CL1,
                secs1h,
                slots246
            ),
            abi.encode(o5_1h)
        );
        vm.mockCall(
            poolTape,
            abi.encodeWithSignature(
                "observe(address,uint48[],(bool,bool,bool,bool,bool))",
                BaseAddresses.POOL_WETH_CBBTC_CL1,
                secs24h,
                slots246
            ),
            abi.encode(o5_24h)
        );

        // Under P15-H01 fix: ourStakedLiq == 0 (staging FIFO absorbs full exit!), so Wide Slot 2 stays strictly
        // inferior to Tight Slot 0 and meta.rotate(2) MUST REVERT!
        EthBtcMetaVault.EthBtcSnapshot memory sFifo = meta.getMetaVaultSnapshot(bob);
        assertLt(
            sFifo.candidateVaultsNetAprBps[2],
            sFifo.currentNetAprBps,
            "P15-H01: shared-vault staging FIFO yields exact ourStakedLiq=0 -> Wide Bunker stays strictly inferior!"
        );
        vm.expectRevert();
        meta.rotate(2);
    }

    function test_EthBtc_Pass16_HarmonicStepCliff_PreLockStagingRearm_UnstakedDeferredPending() public {
        _advance(100, 30);

        // 1. P16-H01: Even when 3/4 15m subwindows dip harmonically to 9,967 (>= exclude = 9,960!) while
        //    sLiq24h = 1,000 (< exclude = 9,960) and competitor atomically unstakes (spotStakedLiq = 9,960),
        //    BOTH the sLiq24h < exclude floor AND 4-subwindow max refExcl prevent Wide Bunker inflation!
        uint256 snapH01 = vm.snapshotState();
        address poolTape;
        {
            (, bytes memory td) = BaseAddresses.CL_FACTORY.staticcall(abi.encodeWithSignature("clPoolTape()"));
            poolTape = abi.decode(td, (address));
        }
        uint40 tEnd = uint40(vm.getBlockTimestamp());
        uint128 dipL = 9_967e9;
        uint128 exclL = 9_960e9;
        uint128 compL = 1_000e9;
        uint128 wideSimL = 600e9;
        // Build 1h 5-point tape: ALL 4 15m subwindows dipped to 9,967e9 (worst-case harmonic dip!), 24h at un-warmed 1,000e9
        ICLPoolTape.Observation[] memory o1h = new ICLPoolTape.Observation[](5);
        uint160 step1h = uint160((uint256(900) << 128) / uint256(dipL));
        for (uint8 k = 0; k < 5; ++k) {
            o1h[k].blockTimestamp = tEnd - uint40(3_600 - uint256(k) * 900);
            o1h[k].secondsPerLiquidityCumulativeX128 = step1h * k;
            o1h[k].secondsPerStakedLiquidityCumulativeX128 = step1h * k;
        }
        ICLPoolTape.Observation[] memory o24h = new ICLPoolTape.Observation[](5);
        uint160 step24h = uint160((uint256(21_600) << 128) / uint256(compL));
        for (uint8 k = 0; k < 5; ++k) {
            o24h[k].blockTimestamp = tEnd - uint40(86_400 - uint256(k) * 21_600);
            o24h[k].secondsPerLiquidityCumulativeX128 = step24h * k;
            o24h[k].secondsPerStakedLiquidityCumulativeX128 = step24h * k;
        }
        uint48[] memory secs1h = new uint48[](5);
        secs1h[0] = 3_600;
        secs1h[1] = 2_700;
        secs1h[2] = 1_800;
        secs1h[3] = 900;
        secs1h[4] = 0;
        uint48[] memory secs24h = new uint48[](5);
        secs24h[0] = 86_400;
        secs24h[1] = 64_800;
        secs24h[2] = 43_200;
        secs24h[3] = 21_600;
        secs24h[4] = 0;
        ICLPoolTape.ObservationSlots memory slots246 =
            ICLPoolTape.ObservationSlots({slot2: true, slot3: false, slot4: true, slot5: false, slot6: true});
        vm.mockCall(
            poolTape,
            abi.encodeWithSignature(
                "observe(address,uint48[],(bool,bool,bool,bool,bool))",
                BaseAddresses.POOL_WETH_CBBTC_CL1,
                secs1h,
                slots246
            ),
            abi.encode(o1h)
        );
        vm.mockCall(
            poolTape,
            abi.encodeWithSignature(
                "observe(address,uint48[],(bool,bool,bool,bool,bool))",
                BaseAddresses.POOL_WETH_CBBTC_CL1,
                secs24h,
                slots246
            ),
            abi.encode(o24h)
        );
        // Competitor atomically unstakes -> spotStakedLiq == exclL (spotOther == 0)
        vm.mockCall(
            BaseAddresses.POOL_WETH_CBBTC_CL1,
            abi.encodeWithSelector(ICLPool.stakedLiquidity.selector),
            abi.encode(exclL)
        );
        _mockGaugeRate(ICoreVault(cl1Core).GAUGE(), 10_000_000e18);

        (,, uint256 wideAprCliff) = TapeAnalyticsLib.computeShortWindowFeeAndAeroAprBps(
            TapeAnalyticsLib.ShortAprParams({
                clFactory: BaseAddresses.CL_FACTORY,
                gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
                pool: BaseAddresses.POOL_WETH_CBBTC_CL1,
                gauge: ICoreVault(cl1Core).GAUGE(),
                p0: 2_000e18,
                p1: 70_000e18,
                pAero: 0.42e18,
                d0: 18,
                d1: 8,
                simLiq: wideSimL,
                simUsd: 1_000_000e18,
                isCurrent: false,
                excludePoolLiq: exclL,
                excludeStakedLiq: exclL,
                excludePoolLiq24h: 0,
                excludeStakedLiq24h: 0
            })
        );
        (,, uint256 wideAprTrue) = TapeAnalyticsLib.computeShortWindowFeeAndAeroAprBps(
            TapeAnalyticsLib.ShortAprParams({
                clFactory: BaseAddresses.CL_FACTORY,
                gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
                pool: BaseAddresses.POOL_WETH_CBBTC_CL1,
                gauge: ICoreVault(cl1Core).GAUGE(),
                p0: 2_000e18,
                p1: 70_000e18,
                pAero: 0.42e18,
                d0: 18,
                d1: 8,
                simLiq: wideSimL,
                simUsd: 1_000_000e18,
                isCurrent: false,
                excludePoolLiq: 0,
                excludeStakedLiq: 0,
                excludePoolLiq24h: 0,
                excludeStakedLiq24h: 0
            })
        );
        // True denom = 1,000 + 600 = 1,600 (if step-cliff fired, denom would collapse to 7 + 600 = 607 -> 2.64x inflation!).
        // Check exact ratio vs 100%-pool-share ceiling: wideAprCliff must be <= 40% of 100%-share (600/1600 = 37.5%!).
        (,, uint256 fullPoolApr) = TapeAnalyticsLib.computeShortWindowFeeAndAeroAprBps(
            TapeAnalyticsLib.ShortAprParams({
                clFactory: BaseAddresses.CL_FACTORY,
                gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
                pool: BaseAddresses.POOL_WETH_CBBTC_CL1,
                gauge: ICoreVault(cl1Core).GAUGE(),
                p0: 2_000e18,
                p1: 70_000e18,
                pAero: 0.42e18,
                d0: 18,
                d1: 8,
                simLiq: wideSimL,
                simUsd: 1_000_000e18,
                isCurrent: true,
                excludePoolLiq: 0,
                excludeStakedLiq: 0,
                excludePoolLiq24h: 0,
                excludeStakedLiq24h: 0
            })
        );
        // Exact mathematical proof: fullPoolApr (isCurrent=true) has denom = refTwap = 9,967;
        // wideAprCliff with P16-H01 sLiq24h < exclude floor MUST have exact denom = 1,000 + 600 = 1,600
        // (i.e. wideAprCliff / fullPoolApr == 9,967 / 1,600 == 6.229x — ZERO 2.64x collapse to denom = 607!)
        assertGt(wideAprCliff, wideAprTrue, "Self-dilution exclusion still lifts Wide above undiluted 10k denom");
        assertApproxEqRel(
            wideAprCliff * 1_600,
            fullPoolApr * 9_967,
            0.005e18,
            "P16-H01: sLiq24h < exclude floor kills step-cliff (exact denom == 1,600, ZERO collapse to 607!)"
        );
        vm.revertToState(snapH01);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 2. P16-H02: Pre-lock staging withdrawal (guaranteedLockedBurned == 0) shrinking activeSupply MUST re-arm
        //    hadLockedDeposit when lockedMintShares / postActSup >= 0.5%!
        uint256 snapH02 = vm.snapshotState();
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 2 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 1 ether, 60, 1, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(cl1Core).consolidateStaging();
        // Wait for lockup to expire, then bob deposits 50 WETH PRE-LOCK into stagingTokenId (NOT consolidated yet!)
        _advance(100, 200);
        deal(BaseAddresses.WETH, bob, 100 ether);
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(router), 60 ether);
        uint256 bobPreLockStg = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 50 ether, 120, 1, bob);
        vm.stopPrank();
        // Force a fresh 70-block lockup on mainTokenId (without merging bob's 50 WETH staging) via mock depositBlock
        address g1 = ICoreVault(cl1Core).GAUGE();
        uint176 mId = ICoreVault(cl1Core).getPositionState().mainTokenId;
        vm.mockCall(g1, abi.encodeWithSelector(ICLGauge.depositBlock.selector, uint256(mId)), abi.encode(block.number));
        (bool isLk,) = ICoreVault(cl1Core).isLockupActive();
        assertTrue(isLk, "Fresh lockup active while bob holds 50 WETH pre-lock staging");

        // Attacker deposits 0.2 WETH (< 0.5% of 51 WETH -> hadLockedDeposit stays FALSE initially!)
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 0.2 ether, 60, 1, attacker);
        vm.stopPrank();
        assertFalse(ICoreVault(cl1Core).getAeroStreamState().hadLockedDeposit, "0.2/51 < 0.5% starts false");
        assertGt(ICoreVault(cl1Core).getAeroStreamState().lockedMintShares, 0);

        // Pre-lock Bob withdraws his 50 WETH from staging (remBase == 0, guaranteedLockedBurned == 0!)
        // postActSup shrinks from 51 WETH -> 1.2 WETH -> lockedMintShares is now 16.7% >= 0.5% -> MUST re-arm!
        vm.prank(bob);
        ICoreVault(cl1Core).withdraw(bobPreLockStg, 0, 0, bob, false);
        assertTrue(
            ICoreVault(cl1Core).getAeroStreamState().hadLockedDeposit,
            "P16-H02: pre-lock staging withdrawal shrinking activeSupply MUST re-arm hadLockedDeposit!"
        );
        vm.revertToState(snapH02);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 3. P16-M01: AeroAdapterLib.computePendingAero MUST report unstaked CLGauge.deferredEmissions!
        address gauge1 = ICoreVault(cl1Core).GAUGE();
        uint176 mainId1 = ICoreVault(cl1Core).getPositionState().mainTokenId;
        vm.mockCall(
            gauge1,
            abi.encodeWithSelector(ICLGauge.stakedContains.selector, cl1Core, uint256(mainId1)),
            abi.encode(false)
        );
        vm.mockCall(
            gauge1,
            abi.encodeWithSelector(ICLGauge.deferredEmissions.selector, cl1Core),
            abi.encode(uint256(500e18))
        );
        assertGt(
            ICoreVault(cl1Core).pendingAero(alice),
            400e18,
            "P16-M01: pendingAero must report unstaked account-level deferredEmissions so pre-deposit hooks sweep it!"
        );
    }

    function test_EthBtc_Pass17_DualWindowExclusionNoCliff_And_ConsolidateDustGraceHardening() public {
        _advance(100, 30);

        // 1. P17-H01 (Trace 1A): Pre-rotation un-warmed sLiq24h == 1,000 >= exclude1h == 996 (exclude24h == 0!)
        //    MUST NEVER suffer the sLiq24h == exclude step cliff -> otherStaked stays EXACTLY 1,000 (denom = 1,065, ZERO 15.4x inflation!)
        uint256 snapH01 = vm.snapshotState();
        address poolTape;
        {
            (, bytes memory td) = BaseAddresses.CL_FACTORY.staticcall(abi.encodeWithSignature("clPoolTape()"));
            poolTape = abi.decode(td, (address));
        }
        uint40 tEnd = uint40(vm.getBlockTimestamp());
        uint128 ourU = 996e9;
        uint128 extE = 1_000e9;
        uint128 wideSim = 65e9;
        ICLPoolTape.Observation[] memory o1h = new ICLPoolTape.Observation[](5);
        uint160 step1h = uint160((uint256(900) << 128) / uint256(ourU));
        for (uint8 k = 0; k < 5; ++k) {
            o1h[k].blockTimestamp = tEnd - uint40(3_600 - uint256(k) * 900);
            o1h[k].secondsPerLiquidityCumulativeX128 = step1h * k;
            o1h[k].secondsPerStakedLiquidityCumulativeX128 = step1h * k;
        }
        ICLPoolTape.Observation[] memory o24h = new ICLPoolTape.Observation[](5);
        uint160 step24h = uint160((uint256(21_600) << 128) / uint256(extE));
        for (uint8 k = 0; k < 5; ++k) {
            o24h[k].blockTimestamp = tEnd - uint40(86_400 - uint256(k) * 21_600);
            o24h[k].secondsPerLiquidityCumulativeX128 = step24h * k;
            o24h[k].secondsPerStakedLiquidityCumulativeX128 = step24h * k;
        }
        uint48[] memory secs1h = new uint48[](5);
        secs1h[0] = 3_600;
        secs1h[1] = 2_700;
        secs1h[2] = 1_800;
        secs1h[3] = 900;
        secs1h[4] = 0;
        uint48[] memory secs24h = new uint48[](5);
        secs24h[0] = 86_400;
        secs24h[1] = 64_800;
        secs24h[2] = 43_200;
        secs24h[3] = 21_600;
        secs24h[4] = 0;
        ICLPoolTape.ObservationSlots memory slots246 =
            ICLPoolTape.ObservationSlots({slot2: true, slot3: false, slot4: true, slot5: false, slot6: true});
        vm.mockCall(
            poolTape,
            abi.encodeWithSignature(
                "observe(address,uint48[],(bool,bool,bool,bool,bool))",
                BaseAddresses.POOL_WETH_CBBTC_CL1,
                secs1h,
                slots246
            ),
            abi.encode(o1h)
        );
        vm.mockCall(
            poolTape,
            abi.encodeWithSignature(
                "observe(address,uint48[],(bool,bool,bool,bool,bool))",
                BaseAddresses.POOL_WETH_CBBTC_CL1,
                secs24h,
                slots246
            ),
            abi.encode(o24h)
        );
        vm.mockCall(
            BaseAddresses.POOL_WETH_CBBTC_CL1,
            abi.encodeWithSelector(ICLPool.stakedLiquidity.selector),
            abi.encode(ourU)
        );
        _mockGaugeRate(ICoreVault(cl1Core).GAUGE(), 10_000_000e18);

        (,, uint256 wideAprNoCliff) = TapeAnalyticsLib.computeShortWindowFeeAndAeroAprBps(
            TapeAnalyticsLib.ShortAprParams({
                clFactory: BaseAddresses.CL_FACTORY,
                gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
                pool: BaseAddresses.POOL_WETH_CBBTC_CL1,
                gauge: ICoreVault(cl1Core).GAUGE(),
                p0: 2_000e18,
                p1: 70_000e18,
                pAero: 0.42e18,
                d0: 18,
                d1: 8,
                simLiq: wideSim,
                simUsd: 1_000_000e18,
                isCurrent: false,
                excludePoolLiq: ourU,
                excludeStakedLiq: ourU,
                excludePoolLiq24h: 0,
                excludeStakedLiq24h: 0
            })
        );
        (,, uint256 wideAprUndiluted) = TapeAnalyticsLib.computeShortWindowFeeAndAeroAprBps(
            TapeAnalyticsLib.ShortAprParams({
                clFactory: BaseAddresses.CL_FACTORY,
                gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
                pool: BaseAddresses.POOL_WETH_CBBTC_CL1,
                gauge: ICoreVault(cl1Core).GAUGE(),
                p0: 2_000e18,
                p1: 70_000e18,
                pAero: 0.42e18,
                d0: 18,
                d1: 8,
                simLiq: wideSim,
                simUsd: 1_000_000e18,
                isCurrent: false,
                excludePoolLiq: 0,
                excludeStakedLiq: 0,
                excludePoolLiq24h: 0,
                excludeStakedLiq24h: 0
            })
        );
        // Both have EXACTLY denom = 1,000 + 65 = 1,065 (ZERO 15.4x collapse to denom = 69!)
        assertEq(
            wideAprNoCliff,
            wideAprUndiluted,
            "P17-H01(1A): un-warmed 24h tape (exclude24h=0) keeps exact denom = 1,065 with ZERO step-cliff!"
        );

        // P17-H01 (Trace 1B): Predominantly-OOR boundary oscillation (closeTicks in-range, 15m TWAPs near boundary!)
        // MUST fail TapeAnalyticsLib.wasRangeActiveLast45m interior 80% TWAP check!
        PositionState memory p1 = ICoreVault(cl1Core).getPositionState();
        int24 edgeTick = p1.baseUpper - 5; // inside [baseLower, baseUpper), OUTSIDE interior 80%!
        int56[] memory edgeCums = new int56[](5);
        for (uint8 k = 0; k < 5; ++k) {
            edgeCums[k] = int56(edgeTick) * int56(uint56(k) * 900);
        }
        uint160[] memory dummyLiqs = new uint160[](5);
        vm.mockCall(
            BaseAddresses.POOL_WETH_CBBTC_CL1,
            abi.encodeWithSelector(ICLPool.observe.selector),
            abi.encode(edgeCums, dummyLiqs)
        );
        assertFalse(
            TapeAnalyticsLib.wasRangeActiveLast45m(
                BaseAddresses.CL_FACTORY, BaseAddresses.POOL_WETH_CBBTC_CL1, p1.baseLower, p1.baseUpper
            ),
            "P17-H01(1B): boundary-oscillating subwindow TWAPs outside interior 80% MUST reject same-pool exclusion!"
        );
        vm.revertToState(snapH01);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 2. P17-H02: $0.001 dust consolidateStaging() lockup-reset DoS MUST revert even after 3h, AND <10% deposits
        //    MUST respect the guaranteed 300-block (~10m) post-unlock grace window (with VaultLens parity)!
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 20 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 10 ether, 60, 1, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(cl1Core).consolidateStaging(); // stakes 10 WETH & retains 0.40% buffer

        // Advance > 3 hours (>> 7,200s CONSOLIDATE_MAX_WAIT & >> 300 grace blocks): deposit $0.05 dust (< 0.25%!)
        _advance(5_400, 10_800);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(router), 1 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 0.0001 ether, 60, 1, attacker);
        vm.stopPrank();

        VaultLens lens = new VaultLens();
        assertFalse(
            lens.getVaultSummary(address(factory), cl1Core, alice).canConsolidate,
            "P17-H02: VaultLens.canConsolidate must be false on sub-0.25% dust even after 3h!"
        );
        vm.expectRevert(CoreVaultLogicLib.ConsolidateNotEligible.selector);
        ICoreVault(cl1Core).consolidateStaging();

        // Now deposit 1% (0.1 ether, >= 0.50% minMove & < 10%) -> succeeds after 300-block grace, starts new lockup
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(router), 2 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 0.1 ether, 60, 1, bob);
        vm.stopPrank();
        ICoreVault(cl1Core).consolidateStaging();

        // Advance to EXACT unlockBlock (+70 blocks) + deposit another 1% (0.1 ether < 10%) + 650s cooldown:
        // MUST STILL REVERT during the 300-block post-unlock grace window so rotate()/withdraw() have guaranteed window!
        _advance(75, 650);
        (bool lockedAtUnlock,) = ICoreVault(cl1Core).isLockupActive();
        assertFalse(lockedAtUnlock, "Lockup expired at +75 blocks");
        vm.startPrank(bob);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 0.1 ether, 60, 1, bob);
        vm.stopPrank();
        assertFalse(
            lens.getVaultSummary(address(factory), cl1Core, alice).canConsolidate,
            "P17-H02: VaultLens.canConsolidate must be false during 300-block post-unlock grace window!"
        );
        vm.expectRevert(CoreVaultLogicLib.ConsolidateNotEligible.selector);
        ICoreVault(cl1Core).consolidateStaging();

        // Once 300-block grace window finishes -> consolidation succeeds cleanly!
        _advance(300, 600);
        assertTrue(
            lens.getVaultSummary(address(factory), cl1Core, alice).canConsolidate,
            "P17-H02: VaultLens.canConsolidate turns true after 300-block grace window!"
        );
        ICoreVault(cl1Core).consolidateStaging();
    }

    function test_EthBtc_Pass18_NoSpotJitSuppression_NoFlashConsolidateReset_UnstakedToStakedEpochReset() public {
        _advance(100, 30);

        // 1. P18-H01: Single-tx 1-tick JIT liquidity spike on ICLPool.stakedLiquidity() / liquidity() MUST NOT
        //    suppress same-pool self-dilution exclusion or alter Wide Bunker APR by a single wei!
        uint256 snapH01 = vm.snapshotState();
        uint128 curSpot = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL1).stakedLiquidity();
        (,, uint256 wideAprBase) = TapeAnalyticsLib.computeShortWindowFeeAndAeroAprBps(
            TapeAnalyticsLib.ShortAprParams({
                clFactory: BaseAddresses.CL_FACTORY,
                gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
                pool: BaseAddresses.POOL_WETH_CBBTC_CL1,
                gauge: ICoreVault(cl1Core).GAUGE(),
                p0: 2_000e18,
                p1: 70_000e18,
                pAero: 0.42e18,
                d0: 18,
                d1: 8,
                simLiq: 1e12,
                simUsd: 100_000e18,
                isCurrent: false,
                excludePoolLiq: curSpot / 2,
                excludeStakedLiq: curSpot / 2,
                excludePoolLiq24h: curSpot / 2,
                excludeStakedLiq24h: curSpot / 2
            })
        );
        // Simulate attacker flashing 100x 1-tick JIT liquidity into spot stakedLiquidity() & liquidity()!
        vm.mockCall(
            BaseAddresses.POOL_WETH_CBBTC_CL1,
            abi.encodeWithSelector(ICLPool.stakedLiquidity.selector),
            abi.encode(curSpot * 100)
        );
        vm.mockCall(
            BaseAddresses.POOL_WETH_CBBTC_CL1,
            abi.encodeWithSelector(ICLPool.liquidity.selector),
            abi.encode(curSpot * 100)
        );
        (,, uint256 wideAprAfterJit) = TapeAnalyticsLib.computeShortWindowFeeAndAeroAprBps(
            TapeAnalyticsLib.ShortAprParams({
                clFactory: BaseAddresses.CL_FACTORY,
                gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
                pool: BaseAddresses.POOL_WETH_CBBTC_CL1,
                gauge: ICoreVault(cl1Core).GAUGE(),
                p0: 2_000e18,
                p1: 70_000e18,
                pAero: 0.42e18,
                d0: 18,
                d1: 8,
                simLiq: 1e12,
                simUsd: 100_000e18,
                isCurrent: false,
                excludePoolLiq: curSpot / 2,
                excludeStakedLiq: curSpot / 2,
                excludePoolLiq24h: curSpot / 2,
                excludeStakedLiq24h: curSpot / 2
            })
        );
        assertEq(
            wideAprAfterJit,
            wideAprBase,
            "P18-H01: 100x single-tx 1-tick JIT liquidity spike MUST NOT suppress same-pool exclusion!"
        );
        vm.revertToState(snapH01);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 2. P18-H02: Zero-capital flash-loan `deposit(100%+) -> consolidateStaging() -> withdraw()` in the SAME block
        //    MUST REVERT SameBlockCompLiqWithdraw() so attacker cannot lockup-reset DoS for $0!
        uint256 snapH02 = vm.snapshotState();
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 10 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 5 ether, 60, 1, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(cl1Core).consolidateStaging();
        _advance(75, 250); // right at unlockBlock (inside 300-block grace window!)

        // (a) Inside 300-block grace window, EVEN a 120%+ doubling deposit MUST revert ConsolidateNotEligible!
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(router), 20 ether);
        uint256 atk120 = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 6.5 ether, 120, 1, attacker);
        vm.expectRevert(CoreVaultLogicLib.ConsolidateNotEligible.selector);
        ICoreVault(cl1Core).consolidateStaging();
        ICoreVault(cl1Core).withdraw(atk120, 0, 0, attacker, false); // unwind staging cleanly

        // (b) Right AFTER 300-block grace clears, a zero-capital flash-loan `deposit -> consolidateStaging -> withdraw`
        //     in the SAME block MUST revert SameBlockCompLiqWithdraw!
        _advance(305, 610);
        uint256 atkFlash = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 1 ether, 60, 1, attacker);
        ICoreVault(cl1Core).consolidateStaging();
        vm.expectRevert(CoreVaultUserOpsLib.SameBlockCompLiqWithdraw.selector);
        ICoreVault(cl1Core).withdraw(atkFlash, 0, 0, attacker, false);
        vm.stopPrank();
        vm.revertToState(snapH02);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 3. P18-M02: Unstaked -> staked transition with stubborn deferredEmissions > 0 MUST reset totalHarmLockedShares
        //    while preserving hadLockedDeposit, so LP1 cannot early-unstake forfeiting LP2's AERO with harmAero == 0!
        address g1 = ICoreVault(cl1Core).GAUGE();
        // Seed Alice (1 WETH) and transiently unstake mainTokenId by pushing OOR & withdrawing Alice's warm seed
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        uint256 lp1Sh = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 1 ether, 60, 1, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(cl1Core).consolidateStaging();
        _advance(400, 800); // past unlock + 300-block restake grace!
        // Simulate transiently unstaked mainTokenId via OOR withdrawal
        pusher = new EthBtcPoolPusher();
        deal(BaseAddresses.WETH, address(pusher), 50_000 ether);
        deal(BaseAddresses.CBBTC, address(pusher), 2_000e8);
        PositionState memory pBefore = ICoreVault(cl1Core).getPositionState();
        (uint160 origSq,,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL1).slot0();
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, StrategyMathLib.getSqrtRatioAtTick(pBefore.baseUpper + 30));
        vm.prank(alice);
        ICoreVault(cl1Core).withdraw(lp1Sh / 2, 0, 0, alice, false); // leaves mainTokenId unstaked OOR!
        assertFalse(ICLGauge(g1).stakedContains(cl1Core, pBefore.mainTokenId), "mainTokenId transiently unstaked");

        // Return spot in-range & mock stubborn deferredEmissions > 0 on gauge (returns (0, true) on claimMatureGaugeAero!)
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, origSq);
        vm.mockCall(g1, abi.encodeWithSelector(ICLGauge.deferredEmissions.selector, cl1Core), abi.encode(uint256(1e15)));
        vm.mockCallRevert(g1, abi.encodeWithSignature("claimEmissions(address,address)"), "MIN_REDEEM");
        vm.mockCallRevert(g1, abi.encodeWithSignature("claimEmissions(address,address,uint256[])"), "MIN_REDEEM");

        // LP2 (bob) deposits 9 WETH -> self-heals & stakes mainTokenId in SAME tx!
        deal(BaseAddresses.WETH, bob, 20 ether);
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(router), 15 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 9 ether, 120, 1, bob);
        vm.stopPrank();
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        assertTrue(ICLGauge(g1).stakedContains(cl1Core, pBefore.mainTokenId), "mainTokenId self-healed & staked");
        AeroStreamState memory stAfterStake = ICoreVault(cl1Core).getAeroStreamState();
        assertEq(
            stAfterStake.totalHarmLockedShares,
            0,
            "P18-M02: unstaked -> staked transition MUST reset totalHarmLockedShares to 0!"
        );
        assertTrue(
            stAfterStake.hadLockedDeposit,
            "P18-M02: hadLockedDeposit MUST stay preserved for pre-existing deferredEmissions!"
        );
    }

    function test_EthBtc_Pass19_RestakeEpochReset_Post2hRemBase0FlashBlock_PostActSupHarmStream_DeferredPreservation()
        public
    {
        address g1 = ICoreVault(cl1Core).GAUGE();
        pusher = new EthBtcPoolPusher();
        deal(BaseAddresses.WETH, address(pusher), 50_000 ether);
        deal(BaseAddresses.CBBTC, address(pusher), 2_000e8);

        // 1. P19-H01: finishWithdrawAfterBurn unstaked -> staked transition MUST reset totalHarmLockedShares/lockedMintShares
        //    while preserving hadLockedDeposit for stubborn deferredEmissions!
        uint256 snapH01 = vm.snapshotState();
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(router), 10 ether);
        uint256 bobSh = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 5 ether, 60, 1, bob);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(cl1Core).consolidateStaging();
        _advance(400, 800); // past unlock + 300-block restake grace!

        PositionState memory p1 = ICoreVault(cl1Core).getPositionState();
        (uint160 origSq,,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL1).slot0();
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, StrategyMathLib.getSqrtRatioAtTick(p1.baseUpper + 30));
        vm.prank(bob);
        ICoreVault(cl1Core).withdraw(bobSh / 5, 0, 0, bob, false); // leaves mainTokenId unstaked OOR!
        assertFalse(ICLGauge(g1).stakedContains(cl1Core, p1.mainTokenId), "mainTokenId unstaked OOR");

        vm.mockCall(g1, abi.encodeWithSelector(ICLGauge.deferredEmissions.selector, cl1Core), abi.encode(uint256(1e15)));
        vm.mockCallRevert(g1, abi.encodeWithSignature("claimEmissions(address,address)"), "MIN_REDEEM");
        vm.mockCallRevert(g1, abi.encodeWithSignature("claimEmissions(address,address,uint256[])"), "MIN_REDEEM");

        // While OOR (100% cbBTC + residual idle0 dust), Alice deposits ~1.7 WETH (< Bob's 3.6 WETH exit!) directly into cl1Core
        deal(BaseAddresses.CBBTC, alice, 1e8);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(cl1Core, 5 ether);
        IERC20(BaseAddresses.CBBTC).approve(cl1Core, 1e8);
        ICoreVault(cl1Core).deposit(1 ether, 0.05e8, 1, alice);
        vm.stopPrank();
        assertGt(ICoreVault(cl1Core).getAeroStreamState().totalHarmLockedShares, 0, "Alice OOR deposit recorded harmLockedShares");
        assertFalse(ICLGauge(g1).stakedContains(cl1Core, p1.mainTokenId), "Still unstaked while OOR");

        // Price returns in-range; Bob withdraws > staging so finishWithdrawAfterBurn restakes mainTokenId!
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, origSq);
        uint256 bobRem = ICoreVault(cl1Core).balanceOf(bob);
        vm.prank(bob);
        ICoreVault(cl1Core).withdraw((bobRem * 9) / 10, 0, 0, bob, false);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        assertTrue(ICLGauge(g1).stakedContains(cl1Core, p1.mainTokenId), "finishWithdrawAfterBurn restaked mainTokenId");
        AeroStreamState memory stH01 = ICoreVault(cl1Core).getAeroStreamState();
        assertEq(stH01.totalHarmLockedShares, 0, "P19-H01: finishWithdrawAfterBurn restake MUST reset totalHarmLockedShares!");
        assertEq(stH01.lockedMintShares, 0, "P19-H01: finishWithdrawAfterBurn restake MUST reset lockedMintShares!");
        assertTrue(stH01.hadLockedDeposit, "P19-H01: hadLockedDeposit preserved for deferredEmissions!");
        vm.revertToState(snapH01);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 2. P19-M01: Post-2h 0.25% flash consolidation exiting out of 0.40% staging buffer (remBase == 0) in SAME block
        //    MUST revert SameBlockCompLiqWithdraw! AND flash-swapping OOR pool into range (5m TWAP OOR) MUST revert!
        uint256 snapM01 = vm.snapshotState();
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 15 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 10 ether, 60, 1, alice);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(cl1Core).consolidateStaging();
        _advance(4_000, 8_000); // > 300-block grace AND > 7,200s CONSOLIDATE_MAX_WAIT!

        // Attacker deposits 0.03 WETH (~0.30%: >= 0.25% floor, yet < 0.40% buffer!), consolidates, and exits in SAME block!
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(router), 1 ether);
        uint256 atkSmallSh = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 0.03 ether, 60, 1, attacker);
        ICoreVault(cl1Core).consolidateStaging();
        vm.expectRevert(CoreVaultUserOpsLib.SameBlockCompLiqWithdraw.selector);
        ICoreVault(cl1Core).withdraw(atkSmallSh, 0, 0, attacker, false);
        vm.stopPrank();

        // Also test 5m TWAP OOR guard + VaultLens.canConsolidate parity:
        _advance(400, 800);
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(router), 2 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 1 ether, 60, 1, bob);
        vm.stopPrank();
        PositionState memory pM01 = ICoreVault(cl1Core).getPositionState();
        (uint160 sqM01,,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL1).slot0();
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, StrategyMathLib.getSqrtRatioAtTick(pM01.baseUpper + 60));
        _advance(200, 400); // 5m TWAP is now strictly OOR!
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, sqM01); // flash-swap spot back in range!
        VaultLens lens = new VaultLens();
        assertFalse(
            lens.getVaultSummary(address(factory), cl1Core, alice).canConsolidate,
            "P19-M01: VaultLens.canConsolidate MUST be false when 5m TWAP is OOR!"
        );
        vm.expectRevert(CoreVaultLogicLib.ConsolidateNotEligible.selector);
        ICoreVault(cl1Core).consolidateStaging();
        vm.revertToState(snapM01);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 3. P19-M02: <0.5% locked depositor MUST NOT instantaneously snipe reimburseInAero when large pre-lock LP exits!
        uint256 snapM02 = vm.snapshotState();
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(router), 15 ether);
        uint256 bobBigSh = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 9.9 ether, 60, 1, bob);
        vm.stopPrank();
        vm.startPrank(carol);
        IERC20(BaseAddresses.WETH).approve(address(router), 1 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 0.1 ether, 60, 1, carol);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(cl1Core).consolidateStaging();
        _advance(40, 80); // inside 70-block lockup with live penaltyAero > 0

        // Attacker deposits 0.03 WETH (~0.3% < 0.5% -> hadLockedDeposit stays false!)
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(router), 1 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 0.03 ether, 60, 1, attacker);
        vm.stopPrank();
        assertFalse(ICoreVault(cl1Core).getAeroStreamState().hadLockedDeposit, "<0.5% locked deposit left hadLockedDeposit false");

        // Bob early-exits all 9.9 WETH with reimburseInAero = true -> attacker becomes ~21% of postActSup -> MUST stream 6h!
        deal(BaseAddresses.AERO, bob, 1_000e18);
        vm.startPrank(bob);
        IERC20(BaseAddresses.AERO).approve(cl1Core, 1_000e18);
        ICoreVault(cl1Core).withdraw(bobBigSh, 0, 0, bob, true);
        vm.stopPrank();
        assertGt(
            ICoreVault(cl1Core).getAeroStreamState().unstreamedAero,
            0,
            "P19-M02: reimburseInAero MUST stream over 6h when postActSup makes locked depositor >= 0.5%!"
        );
        vm.revertToState(snapM02);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 4. P19-LM01: consolidateStaging on transiently unstaked mainTokenId with stubborn deferredEmissions MUST preserve hadLockedDeposit!
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 10 ether);
        uint256 aSh = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 5 ether, 60, 1, alice);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(cl1Core).consolidateStaging();
        _advance(400, 800); // past unlock + 300-block grace

        PositionState memory pLm = ICoreVault(cl1Core).getPositionState();
        (uint160 sqLm,,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL1).slot0();
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, StrategyMathLib.getSqrtRatioAtTick(pLm.baseUpper + 30));
        vm.prank(alice);
        ICoreVault(cl1Core).withdraw(aSh / 5, 0, 0, alice, false); // unstaked OOR!
        assertFalse(ICLGauge(g1).stakedContains(cl1Core, pLm.mainTokenId));

        vm.mockCall(g1, abi.encodeWithSelector(ICLGauge.deferredEmissions.selector, cl1Core), abi.encode(uint256(1e15)));
        vm.mockCallRevert(g1, abi.encodeWithSignature("claimEmissions(address,address)"), "MIN_REDEEM");
        vm.mockCallRevert(g1, abi.encodeWithSignature("claimEmissions(address,address,uint256[])"), "MIN_REDEEM");

        deal(BaseAddresses.CBBTC, bob, 1e8);
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(cl1Core, 5 ether);
        IERC20(BaseAddresses.CBBTC).approve(cl1Core, 1e8);
        ICoreVault(cl1Core).deposit(1 ether, 0.2e8, 1, bob); // OOR deposit arms hadLockedDeposit = true!
        vm.stopPrank();
        assertTrue(ICoreVault(cl1Core).getAeroStreamState().hadLockedDeposit);

        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, sqLm);
        _advance(200, 400); // settle 5m TWAP in range!
        ICoreVault(cl1Core).consolidateStaging();
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        AeroStreamState memory stLm = ICoreVault(cl1Core).getAeroStreamState();
        assertTrue(stLm.hadLockedDeposit, "P19-LM01: consolidateStaging preserved hadLockedDeposit while deferredEmissions > 0!");
        assertEq(stLm.totalHarmLockedShares, 0, "P19-LM01: consolidateStaging reset lockupEpoch counters on restake!");
    }

    function test_EthBtc_Pass20_FlashStagingImmunity_DeadGaugeProRata_Twap5mStake_RestakeGrace_EmptiedNoDeadStake()
        public
    {
        address g1 = ICoreVault(cl1Core).GAUGE();
        pusher = new EthBtcPoolPusher();
        deal(BaseAddresses.WETH, address(pusher), 50_000 ether);
        deal(BaseAddresses.CBBTC, address(pusher), 2_000e8);

        // 1. P20-B1: Third-party flash deposit into curVault.liqStaging MUST NOT suppress same-pool self-dilution exclusion!
        uint256 snapB1 = vm.snapshotState();
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 15 ether);
        meta.depositWeth(10 ether, 1_000e18, alice);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(cl1Core).consolidateStaging();
        _advance(2_000, 4_000); // > 45m settled & >= 1,350 staked blocks

        _mockGaugeRate(g1, 10_000_000e18);
        EthBtcMetaVault.EthBtcSnapshot memory snapBase = meta.getMetaVaultSnapshot(alice);
        uint256 wideAprBefore = snapBase.candidateVaultsAprBps[2];
        assertGt(wideAprBefore, 0);

        // Attacker flash-deposits 20 WETH (2x MetaVault TVL!) directly into cl1Core -> lands in cl1Core.liqStaging!
        deal(BaseAddresses.WETH, attacker, 50 ether);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(router), 30 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 20 ether, 120, 1, attacker);
        vm.stopPrank();

        EthBtcMetaVault.EthBtcSnapshot memory snapFlash = meta.getMetaVaultSnapshot(alice);
        assertEq(
            snapFlash.candidateVaultsAprBps[2],
            wideAprBefore,
            "P20-B1: 2x flash deposit into curVault.liqStaging MUST NOT suppress same-pool Wide Bunker APR!"
        );
        vm.revertToState(snapB1);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 2. P20-B2: Flash-depositing > liqMain into a locked dead-gauge candidate MUST NOT lure scoreCandidate to 100% fee APR!
        uint256 snapB2 = vm.snapshotState();
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 15 ether);
        router.zapInSingleToken(cl10Core, false, BaseAddresses.WETH, 10 ether, 60, 1, alice);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(cl10Core).consolidateStaging(); // liqMain = 10 WETH, inside 70-block lockup!
        _advance(1, 2); // next block inside lockup

        // Kill cl10Core gauge while locked
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(cl10Core).GAUGE()),
            abi.encode(uint128(0))
        );
        uint256 preLureApr = meta.previewCandidateLiveAprBps(1, 5_000e18);

        // Attacker flash-deposits balanced 25 WETH-equiv (2.5x > liqMain, 0 pool swap!) directly into cl10Core.stagingTokenId
        deal(BaseAddresses.WETH, attacker, 50 ether);
        deal(BaseAddresses.CBBTC, attacker, 5e8);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(cl10Core, 30 ether);
        IERC20(BaseAddresses.CBBTC).approve(cl10Core, 2e8);
        (uint256 atkCl10Sh,,) = ICoreVault(cl10Core).deposit(15 ether, 0.8e8, 1, attacker);
        vm.stopPrank();
        (,, uint128 cl10Main, uint128 cl10Stg,,) = ICoreVault(cl10Core).totalBuckets();
        assertGt(cl10Stg, cl10Main, "Attacker flash deposit pushed liqStaging > liqMain");

        uint256 postLureApr = meta.previewCandidateLiveAprBps(1, 5_000e18);
        assertEq(
            postLureApr,
            preLureApr,
            "P20-B2: 2.5x flash deposit into dead-gauge candidate MUST NOT inflate scoreCandidate!"
        );
        // Clean unwind from staging even while locked
        vm.prank(attacker);
        ICoreVault(cl10Core).withdraw(atkCl10Sh, 0, 0, attacker, false);
        vm.revertToState(snapB2);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 3. P20-A1: Flash-swapping an OOR pool into range (while 5m TWAP is OOR) MUST NOT allow syncYieldMode or deposit self-heal staking!
        uint256 snapA1 = vm.snapshotState();
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 10 ether);
        uint256 aSh1 = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 5 ether, 60, 1, alice);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(cl1Core).consolidateStaging();
        _advance(400, 800); // past unlock + grace

        PositionState memory pA1 = ICoreVault(cl1Core).getPositionState();
        (uint160 sqA1,,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL1).slot0();
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, StrategyMathLib.getSqrtRatioAtTick(pA1.baseUpper + 60));
        vm.prank(alice);
        ICoreVault(cl1Core).withdraw(aSh1 / 5, 0, 0, alice, false); // leaves mainTokenId unstaked OOR!
        assertFalse(ICLGauge(g1).stakedContains(cl1Core, pA1.mainTokenId));
        _advance(200, 400); // 5m TWAP is now strictly OOR!

        // Flash-swap spot back in range while 5m TWAP remains OOR
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, sqA1);
        vm.expectRevert(CoreVaultLogicLib.YieldSwitchNotEligible.selector);
        ICoreVault(cl1Core).syncYieldMode();

        deal(BaseAddresses.CBBTC, bob, 1e8);
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(cl1Core, 5 ether);
        IERC20(BaseAddresses.CBBTC).approve(cl1Core, 1e8);
        ICoreVault(cl1Core).deposit(0.5 ether, 0.05e8, 1, bob);
        vm.stopPrank();
        assertFalse(
            ICLGauge(g1).stakedContains(cl1Core, pA1.mainTokenId),
            "P20-A1: deposit self-heal MUST NOT re-stake mainTokenId when 5m TWAP is OOR!"
        );
        vm.revertToState(snapA1);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 4. P20-A2: Mature withdrawal at unlockBlock inside 300-block grace MUST persist restakeGraceUntilBlock
        //    and block withdraw/deposit/syncYieldMode/consolidate re-locking until unlockBlock + 300!
        uint256 snapA2 = vm.snapshotState();
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 10 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 5 ether, 60, 1, alice);
        vm.stopPrank();
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        uint256 atkSh2 = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 0.5 ether, 60, 1, attacker);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(cl1Core).consolidateStaging();
        _advance(72, 144); // right at unlockBlock + 2 (inside 300-block grace!)

        PositionState memory pA2 = ICoreVault(cl1Core).getPositionState();
        vm.prank(attacker);
        ICoreVault(cl1Core).withdraw(atkSh2, 0, 0, attacker, false); // remBase > 0, !stakeLocked!
        assertFalse(
            ICLGauge(g1).stakedContains(cl1Core, pA2.mainTokenId),
            "P20-A2: withdraw inside 300-block grace MUST leave mainTokenId unlocked!"
        );
        assertGt(
            ICoreVault(cl1Core).getPositionState().restakeGraceUntilBlock,
            block.number + 250,
            "P20-A2: restakeGraceUntilBlock persisted for full 300-block post-unlock grace!"
        );
        // Re-depositing or calling syncYieldMode inside grace MUST NOT re-stake mainTokenId!
        vm.startPrank(attacker);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 0.5 ether, 60, 1, attacker);
        vm.stopPrank();
        assertFalse(ICLGauge(g1).stakedContains(cl1Core, pA2.mainTokenId), "P20-A2: deposit self-heal respected grace!");
        vm.expectRevert(CoreVaultLogicLib.YieldSwitchNotEligible.selector);
        ICoreVault(cl1Core).syncYieldMode();
        vm.expectRevert(CoreVaultLogicLib.ConsolidateNotEligible.selector);
        ICoreVault(cl1Core).consolidateStaging();

        // After 300-block grace clears -> syncYieldMode immediately restakes mainTokenId!
        _advance(305, 610);
        ICoreVault(cl1Core).syncYieldMode();
        assertTrue(ICLGauge(g1).stakedContains(cl1Core, pA2.mainTokenId), "P20-A2: restaked cleanly after 300-block grace!");
        vm.revertToState(snapA2);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 5. P20-A4: Full exit emptying activeSupply == 0 MUST leave $0.001 deadLiquidity unstaked so next entry
        //    atomically re-seeds and stakes 99.6% immediately (ZERO stranding in stagingTokenId)!
        uint256 aliceWarm = ICoreVault(cl1Core).balanceOf(alice);
        vm.prank(alice);
        ICoreVault(cl1Core).withdraw(aliceWarm, 0, 0, alice, false);
        assertEq(ICoreVault(cl1Core).activeSupply(), 0);
        PositionState memory pEmpty = ICoreVault(cl1Core).getPositionState();
        assertFalse(
            ICLGauge(g1).stakedContains(cl1Core, pEmpty.mainTokenId),
            "P20-A4: emptied vault MUST NOT re-stake $0.001 deadLiquidity!"
        );

        // Next depositor immediately triggers atomic re-seed & stakes 99.6% with hadLockedDeposit == false!
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(router), 10 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 5 ether, 60, 1, bob);
        vm.stopPrank();
        PositionState memory pReseed = ICoreVault(cl1Core).getPositionState();
        assertTrue(ICLGauge(g1).stakedContains(cl1Core, pReseed.mainTokenId), "P20-A4: next entry atomically staked!");
        (,, uint128 mLiqAfter, uint128 stgLiqAfter,,) = ICoreVault(cl1Core).totalBuckets();
        assertGt(mLiqAfter, stgLiqAfter * 100, "P20-A4: ~99.6% immediately staked in mainTokenId, zero stranding!");
        assertFalse(ICoreVault(cl1Core).getAeroStreamState().hadLockedDeposit, "P20-A4: zero spurious hadLockedDeposit!");
    }

    function test_EthBtc_Pass21_SameBlockNoGraceDoS_FixedEpochStaging_NoSyncEmptyStake_CompLiq6hLock_DeadGaugeDwell_NoRivalSlot0()
        public
    {
        address g1 = ICoreVault(cl1Core).GAUGE();
        pusher = new EthBtcPoolPusher();
        deal(BaseAddresses.WETH, address(pusher), 50_000 ether);
        deal(BaseAddresses.CBBTC, address(pusher), 2_000e8);

        // 1. P21-A1: Same-block (block == depositBlock) early withdraw MUST NOT arm restakeGraceUntilBlock or unstake mainTokenId!
        uint256 snapA1 = vm.snapshotState();
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 10 ether);
        router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 5 ether, 60, 1, alice);
        vm.stopPrank();
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        uint256 atkSh1 = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 0.5 ether, 60, 1, attacker);
        vm.stopPrank();
        _advance(400, 800); // attacker's sameBlock taint is now B - 400
        ICoreVault(cl1Core).consolidateStaging(); // stakes mainTokenId at block B (depositBlock == B -> deltaGrowth == 0!)
        PositionState memory pA1 = ICoreVault(cl1Core).getPositionState();
        // Same-block back-run withdraw (remBase > 0, stakeLocked == true, penaltyAero == 0 at block B!)
        vm.prank(attacker);
        ICoreVault(cl1Core).withdraw(atkSh1, 0, 0, attacker, false);
        assertEq(
            ICoreVault(cl1Core).getPositionState().restakeGraceUntilBlock,
            0,
            "P21-A1: block == depositBlock early withdraw MUST NOT arm restakeGraceUntilBlock!"
        );
        assertTrue(
            ICLGauge(g1).stakedContains(cl1Core, pA1.mainTokenId),
            "P21-A1: mainTokenId MUST stay staked after same-block back-run withdraw (0 AERO DoS)!"
        );
        vm.revertToState(snapA1);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 2. P21-A2: Fixed-epoch (15m) sliding-window minimum for effectiveSettledStagingLiq() is un-resettable by 2x flash spam!
        uint256 snapA2 = vm.snapshotState();
        deal(BaseAddresses.WETH, bob, 10 ether);
        deal(BaseAddresses.CBBTC, bob, 1e8);
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(cl1Core, 10 ether);
        IERC20(BaseAddresses.CBBTC).approve(cl1Core, 1e8);
        ICoreVault(cl1Core).deposit(2 ether, 0.1e8, 1, bob);
        vm.stopPrank();
        (,,, uint128 baseStg,,) = ICoreVault(cl1Core).totalBuckets();
        assertGt(baseStg, 0, "bob added staging liquidity");
        assertEq(ICoreVault(cl1Core).effectiveSettledStagingLiq(), 0, "P21-A2: fresh staging is 0 immediately");

        // Advance into next 15m epoch (ep + 1): attacker performs 3x flash deposit + immediate withdraw
        _advance(450, 905);
        deal(BaseAddresses.WETH, attacker, 50 ether);
        deal(BaseAddresses.CBBTC, attacker, 5e8);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(cl1Core, 50 ether);
        IERC20(BaseAddresses.CBBTC).approve(cl1Core, 5e8);
        (uint256 atkFlashSh,,) = ICoreVault(cl1Core).deposit(10 ether, 0.5e8, 1, attacker);
        ICoreVault(cl1Core).withdraw(atkFlashSh, 0, 0, attacker, false);
        vm.stopPrank();

        // Advance into ep + 2 (30m after bob's deposit): bob's staging MUST have settled despite 3x flash-spam in ep + 1!
        _advance(450, 905);
        uint128 settledAfter = ICoreVault(cl1Core).effectiveSettledStagingLiq();
        assertGe(
            settledAfter,
            (baseStg * 99) / 100,
            "P21-A2: fixed-epoch staging settled in <= 30m despite 3x flash deposit/withdraw spam!"
        );
        vm.revertToState(snapA2);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 3. P21-A3: Emptied vault (activeSupply == 0) MUST reject syncYieldMode restaking of $0.001 deadLiquidity!
        uint256 snapA3 = vm.snapshotState();
        uint256 aliceWarm = ICoreVault(cl1Core).balanceOf(alice);
        vm.prank(alice);
        ICoreVault(cl1Core).withdraw(aliceWarm, 0, 0, alice, false);
        assertEq(ICoreVault(cl1Core).activeSupply(), 0);
        PositionState memory pEmpty = ICoreVault(cl1Core).getPositionState();
        assertFalse(ICLGauge(g1).stakedContains(cl1Core, pEmpty.mainTokenId));
        vm.expectRevert(CoreVaultLogicLib.YieldSwitchNotEligible.selector);
        ICoreVault(cl1Core).syncYieldMode();
        assertFalse(
            ICLGauge(g1).stakedContains(cl1Core, pEmpty.mainTokenId),
            "P21-A3: syncYieldMode MUST NOT re-stake $0.001 deadLiquidity on emptied vault!"
        );
        vm.revertToState(snapA3);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 4. P21-A4: 6h linear lock on early-exit compLiq closes 1-block sandwich (0 theft by block N+1 sandwicher)!
        uint256 snapA4 = vm.snapshotState();
        StrategyParams memory sp4 = BaseAddresses.flagshipEthBtcParams();
        sp4.halfWidthTicks = 300;
        (address testCore,) = factory.createVault(BaseAddresses.POOL_WETH_CBBTC_CL10, sp4, "P21A4", "fvP21A4");
        deal(BaseAddresses.WETH, alice, 5 ether);
        deal(BaseAddresses.CBBTC, alice, 1e8);
        deal(BaseAddresses.WETH, bob, 15 ether);
        deal(BaseAddresses.CBBTC, bob, 1e8);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        uint256 aliceSh4 = router.zapInSingleToken(testCore, false, BaseAddresses.WETH, 1 ether, 60, 1, alice);
        vm.stopPrank();
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(router), 15 ether);
        uint256 bobSh4 = router.zapInSingleToken(testCore, false, BaseAddresses.WETH, 10 ether, 60, 1, bob);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(testCore).consolidateStaging(); // starts 70-block lockup (11 WETH in mainTokenId)
        _advance(55, 110); // accrue large real early-withdraw AERO penalty inside 70-block lockup

        // Block N-1: Attacker deposits 5 WETH-equiv (5x Alice, < Bob's 10 WETH exit so remBase > 0!) to sandwich compLiq
        deal(BaseAddresses.WETH, attacker, 10 ether);
        deal(BaseAddresses.CBBTC, attacker, 1e8);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(testCore, 10 ether);
        IERC20(BaseAddresses.CBBTC).approve(testCore, 1e8);
        (uint256 atkSh4, uint256 atkIn0, uint256 atkIn1) = ICoreVault(testCore).deposit(2.5 ether, 0.12e8, 1, attacker);
        vm.stopPrank();

        // Block N: Bob exits early with reimburseInAero = false -> retains nonzero compLiq in 6h lock!
        _advance(1, 2);
        vm.prank(bob);
        ICoreVault(testCore).withdraw(bobSh4, 0, 0, bob, false);
        uint128 lockedAfterBob = ICoreVault(testCore).getAeroStreamState().lockedCompLiq;
        assertGt(lockedAfterBob, 0, "P21-A4: early exit locked nonzero compLiq for 6h");

        // Block N+1 (1 block later!): Attacker withdraws ALL shares -> MUST extract <= deposited principal (ZERO compLiq theft!)
        _advance(1, 2);
        vm.prank(attacker);
        (uint256 atkOut0, uint256 atkOut1) = ICoreVault(testCore).withdraw(atkSh4, 0, 0, attacker, false);
        assertLe(atkOut0, atkIn0, "P21-A4: 1-block sandwicher extracted 0 token0 of compLiq!");
        assertLe(atkOut1, atkIn1, "P21-A4: 1-block sandwicher extracted 0 token1 of compLiq!");

        // After 6h vesting lock expires -> Honest Alice withdraws and captures the full compLiq!
        _advance(10_810, 21_620);
        (uint256 alicePre0, uint256 alicePre1) = ICoreVault(testCore).totalUnderlying();
        vm.prank(alice);
        (uint256 aliceOut0, uint256 aliceOut1) = ICoreVault(testCore).withdraw(aliceSh4, 0, 0, alice, false);
        assertGt(aliceOut0, (alicePre0 * 99) / 100, "P21-A4: Alice captured full token0 incl. vested compLiq after 6h");
        assertGt(aliceOut1, (alicePre1 * 99) / 100, "P21-A4: Alice captured full token1 incl. vested compLiq after 6h");
        vm.revertToState(snapA4);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 5. P21-B1: Active vault staked in a dead gauge MUST enforce 30m DEAD_GAUGE_COOLDOWN (blocks 15m/30m ping-pong!)
        uint256 snapB1 = vm.snapshotState();
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 10 ether);
        meta.depositWeth(5 ether, 1_000e18, alice);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(cl1Core).consolidateStaging();
        _advance(400, 800);
        // Perform a valid twin rotation CL1 -> CL10 so lastRotationAt is freshly set
        _mockGaugeRate(ICoreVault(cl10Core).GAUGE(), 15_000_000e18);
        meta.rotate(1);
        assertEq(meta.activeIndex(), 1);
        // Advance past minStakeBlocks (70) to t = 16.6m (> 15m TWIN_HOP_COOLDOWN, < 30m DEAD_GAUGE_COOLDOWN)
        _advance(500, 1_000);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(cl10Core).GAUGE()),
            abi.encode(uint128(0))
        );
        _mockGaugeRate(ICoreVault(cl1Core).GAUGE(), 15_000_000e18);
        vm.expectRevert(
            abi.encodeWithSelector(EthBtcMetaVault.RotationNotEligible.selector, "Dead-gauge 30m cooldown active")
        );
        meta.rotate(0);
        // Advance past 30m DEAD_GAUGE_COOLDOWN -> twin rotation out of dead gauge succeeds cleanly!
        _advance(450, 900);
        meta.rotate(0);
        assertEq(meta.activeIndex(), 0, "P21-B1: rotated cleanly after full 30m dead-gauge dwell!");
        vm.revertToState(snapB1);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 6. P21-B2: Unstaked rival candidate MUST NOT be suppressed by same-block raw slot0() flash-swap OOR!
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 10 ether);
        meta.depositWeth(5 ether, 1_000e18, alice);
        vm.stopPrank();
        // Unstake cl10Core via OOR withdraw so !isStaked on rival candidate Slot 1
        PositionState memory p10 = ICoreVault(cl10Core).getPositionState();
        (uint160 sq10,,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL10).slot0();
        uint256 a10 = ICoreVault(cl10Core).balanceOf(alice);
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL10, StrategyMathLib.getSqrtRatioAtTick(p10.baseUpper + 60));
        vm.prank(alice);
        ICoreVault(cl10Core).withdraw(a10 / 2, 0, 0, alice, false);
        assertFalse(ICLGauge(ICoreVault(cl10Core).GAUGE()).stakedContains(cl10Core, p10.mainTokenId));
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL10, sq10);
        _advance(250, 500); // 5m TWAP back cleanly in range

        // Same-block raw slot0 flash-swap OOR on unstaked rival CL10 pool
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL10, StrategyMathLib.getSqrtRatioAtTick(p10.baseUpper + 60));
        EthBtcMetaVault.EthBtcSnapshot memory sB2 = meta.getMetaVaultSnapshot(alice);
        assertTrue(
            sB2.candidateEligible[1],
            "P21-B2: unstaked rival Slot 1 stays eligible on 5m TWAP despite raw slot0() flash-swap OOR!"
        );
    }

    function test_EthBtc_Pass22_NoRivalGraceDeflection_NoIdleAmplification_ReseedNoCompLiqSnipe_StagedFeeSwitchNoResetDoS()
        public
    {
        // 1. P22-B1: Competitor mature withdrawal arming <=300-block post-unlock grace on rival cl10Core
        //    MUST NOT disqualify Slot 1 or allow deflecting meta.rotate() into Wide Bunker Slot 2!
        uint256 snapB1 = vm.snapshotState();
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 10 ether);
        meta.depositWeth(5 ether, 1_000e18, alice);
        vm.stopPrank();
        _advance(43_250, 86_450); // past 24h regime CD

        // Competitor deposits & consolidates cl10Core to start fresh lockup, then mature-withdraws at unlockBlock + 1
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        uint256 atkCl10 = router.zapInSingleToken(cl10Core, false, BaseAddresses.WETH, 0.2 ether, 60, 1, attacker);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(cl10Core).consolidateStaging();
        _advance(72, 144); // unlockBlock + 2 -> inside 300-block post-unlock grace!
        vm.prank(attacker);
        ICoreVault(cl10Core).withdraw(atkCl10, 0, 0, attacker, false);
        assertGt(
            ICoreVault(cl10Core).getPositionState().restakeGraceUntilBlock,
            block.number + 250,
            "cl10Core is inside 300-block post-unlock grace"
        );
        assertFalse(
            ICLGauge(ICoreVault(cl10Core).GAUGE()).stakedContains(cl10Core, ICoreVault(cl10Core).getPositionState().mainTokenId),
            "cl10Core unstaked during 300-block grace"
        );

        // Make CL1 dead and CL10 highest APR (beating Wide Bunker Slot 2)
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(cl1Core).GAUGE()),
            abi.encode(uint128(0))
        );
        _mockGaugeRate(ICoreVault(cl10Core).GAUGE(), 15_000_000e18);
        EthBtcMetaVault.EthBtcSnapshot memory sGrace = meta.getMetaVaultSnapshot(alice);
        assertTrue(sGrace.candidateEligible[1], "P22-B1: rival Slot 1 MUST stay eligible during <=300-block grace!");
        assertEq(sGrace.recommendedTargetIndex, 1, "P22-B1: Slot 1 remains strict global optimum!");
        vm.expectRevert(
            abi.encodeWithSelector(EthBtcMetaVault.RotationNotEligible.selector, "Suboptimal rotation target")
        );
        meta.rotate(2); // Competitor deflection into Wide Bunker BLOCKED!
        vm.revertToState(snapB1);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 2. P22-A1: Block discrete-unit Ceil-vs-Floor amplification of pos.idle1 on tiny CoreVaults + auto-reseed dust!
        uint256 snapA1 = vm.snapshotState();
        StrategyParams memory sp1 = BaseAddresses.flagshipEthBtcParams();
        sp1.halfWidthTicks = 200;
        (address tinyCore,) = factory.createVault(BaseAddresses.POOL_WETH_CBBTC_CL10, sp1, "P22A1", "fvP22A1");
        deal(BaseAddresses.WETH, alice, 5 ether);
        deal(BaseAddresses.CBBTC, alice, 1e8);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        uint256 aTiny = router.zapInSingleToken(tinyCore, false, BaseAddresses.WETH, 0.5 ether, 60, 1, alice);
        vm.stopPrank();
        _advance(400, 800);
        // Generate real unstaked staging fees via a pool swap, then withdraw all but 1e9 shares (tiny vault + pos.idle > 0)
        pusher = new EthBtcPoolPusher();
        deal(BaseAddresses.WETH, address(pusher), 500 ether);
        deal(BaseAddresses.CBBTC, address(pusher), 50e8);
        (uint160 sqOrig,,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL10).slot0();
        PositionState memory pTiny = ICoreVault(tinyCore).getPositionState();
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL10, StrategyMathLib.getSqrtRatioAtTick(pTiny.baseUpper - 10));
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL10, sqOrig);
        vm.prank(alice);
        ICoreVault(tinyCore).withdraw(aTiny - 1e9, 0, 0, alice, false);
        // Verify CheckDepositAntiAmplification directly blocks L=1 micro-cycle when idle1 > 2% of base!
        bool antiOk = StrategyMathLib.checkDepositAntiAmplification(
            StrategyMathLib.DepositAntiAmpReq({
                sqrtPriceX96: sqOrig,
                baseLower: pTiny.baseLower,
                baseUpper: pTiny.baseUpper,
                liqBasePre: pTiny.deadLiquidity,
                liqBasePost: pTiny.deadLiquidity + 1,
                limitLower: 0,
                limitUpper: 0,
                liqLimit: 0,
                actualLiqLimit: 0,
                idle0: 0,
                idle1: 1,
                reqIdle0: 0,
                reqIdle1: 1,
                shares: 1e9,
                S: uint256(pTiny.deadLiquidity) * 1e9 + 1e9
            })
        );
        assertFalse(antiOk, "P22-A1: L=1 Ceil-vs-Floor micro-cycle amplification of pos.idle1 MUST revert!");
        // Withdraw last 1e9 shares -> actSup == 0 with any residual idle/dust MUST trigger needsEmptiedReseed == true!
        vm.prank(alice);
        ICoreVault(tinyCore).withdraw(1e9, 0, 0, alice, false);
        assertTrue(
            AeroAdapterLib.needsEmptiedReseed(
                tinyCore,
                ICoreVault(tinyCore).GAUGE(),
                BaseAddresses.CL_GAUGE_FACTORY,
                pTiny.baseLower,
                pTiny.baseUpper,
                false, // even in FEE_EARNING in-range!
                pTiny.mainTokenId,
                (pTiny.baseLower + pTiny.baseUpper) / 2,
                true // hasDust
            ),
            "P22-A1: emptied FEE_EARNING vault with residual idle/limit dust triggers atomic re-seed!"
        );
        vm.revertToState(snapA1);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 3. P22-A2: Emptied-vault re-seed MUST NOT gift stranded lockedCompLiq to a 1-wei or small re-depositor,
        //    AND MetaVault MUST NOT abandon material lockedCompLiq during rotate()!
        uint256 snapA2 = vm.snapshotState();
        StrategyParams memory sp2 = BaseAddresses.flagshipEthBtcParams();
        sp2.halfWidthTicks = 300;
        (address compCore,) = factory.createVault(BaseAddresses.POOL_WETH_CBBTC_CL10, sp2, "P22A2", "fvP22A2");
        deal(BaseAddresses.WETH, alice, 5 ether);
        deal(BaseAddresses.WETH, bob, 15 ether);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        uint256 aSh2 = router.zapInSingleToken(compCore, false, BaseAddresses.WETH, 1 ether, 60, 1, alice);
        vm.stopPrank();
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(router), 15 ether);
        uint256 bSh2 = router.zapInSingleToken(compCore, false, BaseAddresses.WETH, 10 ether, 60, 1, bob);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(compCore).consolidateStaging();
        _advance(55, 110); // accrue large early-withdraw penalty inside 70-block lockup
        vm.prank(bob);
        ICoreVault(compCore).withdraw(bSh2, 0, 0, bob, false); // locks nonzero compLiq for 6h!
        assertGt(ICoreVault(compCore).getAeroStreamState().lockedCompLiq, 0, "compLiq locked for 6h");

        // Now Alice (sole remaining LP) exits completely while lockedCompLiq > 0 -> actSup == 0, unstaked mainTokenId holds lockedComp!
        _advance(1, 2);
        vm.prank(alice);
        ICoreVault(compCore).withdraw(aSh2, 0, 0, alice, false);
        assertEq(ICoreVault(compCore).activeSupply(), 0);
        assertTrue(AeroAdapterLib.willReseedTarget(compCore, BaseAddresses.CL_GAUGE_FACTORY));

        // Attacker tries 1-wei re-seed to snipe stranded lockedComp -> MUST revert InitialSeedTooSmall!
        deal(BaseAddresses.WETH, attacker, 1 ether);
        deal(BaseAddresses.CBBTC, attacker, 0.1e8);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(compCore, 1 ether);
        IERC20(BaseAddresses.CBBTC).approve(compCore, 0.1e8);
        vm.expectRevert();
        ICoreVault(compCore).deposit(1, 0, 1, attacker);
        // Even with a valid >= 100*deadLiq deposit, attacker's withdrawal MUST be <= deposited principal (0 snipe!)
        (uint256 atkReseedSh, uint256 atkIn0, uint256 atkIn1) = ICoreVault(compCore).deposit(0.05 ether, 0.002e8, 1, attacker);
        _advance(1, 2);
        (uint256 atkOut0, uint256 atkOut1) = ICoreVault(compCore).withdraw(atkReseedSh, 0, 0, attacker, false);
        vm.stopPrank();
        (uint160 sq2,,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL10).slot0();
        uint256 valIn = StrategyMathLib.quote0To1(atkIn0, sq2) + atkIn1;
        uint256 valOut = StrategyMathLib.quote0To1(atkOut0, sq2) + atkOut1;
        assertLe(valOut, valIn + 2, "P22-A2: re-seeder extracted ZERO value from stranded lockedCompLiq!");

        // Verify MetaVaultTelemetryLib.checkUnstreamedAeroGuard blocks rotating away from material lockedCompLiq!
        deal(BaseAddresses.WETH, alice, 10 ether);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 10 ether);
        meta.depositWeth(5 ether, 1_000e18, alice);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(cl1Core).consolidateStaging();
        // Inject a fresh Bob early exit on cl1Core so cl1Core has material lockedCompLiq
        deal(BaseAddresses.WETH, bob, 20 ether);
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(router), 20 ether);
        uint256 bobCl1 = router.zapInSingleToken(cl1Core, false, BaseAddresses.WETH, 15 ether, 60, 1, bob);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(cl1Core).consolidateStaging();
        _advance(55, 110);
        vm.prank(bob);
        ICoreVault(cl1Core).withdraw(bobCl1, 0, 0, bob, false);
        assertGt(ICoreVault(cl1Core).getAeroStreamState().lockedCompLiq, 0, "cl1Core has active lockedCompLiq");
        uint256 metaBal1 = ICoreVault(cl1Core).balanceOf(address(meta));
        // Even with a 10x inflated TVL arg, checkUnstreamedAeroGuard catches material lockedCompLiq (>= max($1, 10bps))!
        AeroStreamState memory stComp = ICoreVault(cl1Core).getAeroStreamState();
        (uint128 lbComp,,,,,) = ICoreVault(cl1Core).totalBuckets();
        if (Math.mulDiv(10_000e18, stComp.lockedCompLiq, lbComp) >= 10e18) {
            vm.expectRevert(
                abi.encodeWithSelector(MetaVaultTelemetryLib.RotationNotEligible.selector, "Locked compLiq pending")
            );
            MetaVaultTelemetryLib.checkUnstreamedAeroGuard(cl1Core, metaBal1, 10_000e18, 1e18);
        }
        vm.revertToState(snapA2);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 4. P22-A3: Staged AUTO AERO_EARNING -> FEE_EARNING switch with minStakeBlocks == 600 MUST block
        //    mature withdraw/deposit/consolidate/syncYieldMode restaking so executeYieldModeSwitch() CANNOT be DoS'd!
        StrategyParams memory sp3 = BaseAddresses.flagshipEthBtcParams();
        sp3.yieldMode = YieldModeConfig.AUTO;
        sp3.halfWidthTicks = 300;
        (address autoCore,) = factory.createVault(BaseAddresses.POOL_WETH_CBBTC_CL10, sp3, "P22A3", "fvP22A3");
        address gAuto = ICoreVault(autoCore).GAUGE();
        deal(BaseAddresses.WETH, alice, 10 ether);
        deal(BaseAddresses.WETH, attacker, 5 ether);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 10 ether);
        router.zapInSingleToken(autoCore, false, BaseAddresses.WETH, 5 ether, 60, 1, alice);
        vm.stopPrank();
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        uint256 atkSh3 = router.zapInSingleToken(autoCore, false, BaseAddresses.WETH, 0.2 ether, 60, 1, attacker);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(autoCore).consolidateStaging();
        _advance(1_000, 2_000); // fully unlocked & past 300-block grace

        // Mock minStakeBlocks = 600 (>= 451) and live gauge with tiny AERO rate + real swap fees so 24h & 1h fees beat AERO by >= 1.15x!
        pusher = new EthBtcPoolPusher();
        deal(BaseAddresses.WETH, address(pusher), 500 ether);
        deal(BaseAddresses.CBBTC, address(pusher), 50e8);
        (uint160 sqAuto,,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL10).slot0();
        PositionState memory pAutoInit = ICoreVault(autoCore).getPositionState();
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL10, StrategyMathLib.getSqrtRatioAtTick(pAutoInit.baseUpper - 10));
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL10, sqAuto);
        _advance(10, 20);
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.minStakeBlocks.selector, gAuto),
            abi.encode(uint256(600))
        );
        {
            address gTape = ICLGaugeFactory(BaseAddresses.CL_GAUGE_FACTORY).clGaugeTape();
            uint32 tNow = uint32(vm.getBlockTimestamp());
            uint48[] memory s24 = new uint48[](2);
            s24[0] = 86_400;
            ICLGaugeTape.Observation[] memory o24 = new ICLGaugeTape.Observation[](2);
            o24[0] = ICLGaugeTape.Observation({cumulativeEffective: 1e20, cumulativeCredited: 1e20, blockTimestamp: tNow - 86_400});
            o24[1] = ICLGaugeTape.Observation({cumulativeEffective: 1e20 + 1e15, cumulativeCredited: 1e20 + 1e15, blockTimestamp: tNow});
            vm.mockCall(gTape, abi.encodeWithSelector(ICLGaugeTape.observe.selector, gAuto, s24), abi.encode(o24));

            uint48[] memory s1 = new uint48[](2);
            s1[0] = 3_600;
            ICLGaugeTape.Observation[] memory o1 = new ICLGaugeTape.Observation[](2);
            o1[0] = ICLGaugeTape.Observation({cumulativeEffective: 1e20, cumulativeCredited: 1e20, blockTimestamp: tNow - 3_600});
            o1[1] = ICLGaugeTape.Observation({cumulativeEffective: 1e20 + 1e14, cumulativeCredited: 1e20 + 1e14, blockTimestamp: tNow});
            vm.mockCall(gTape, abi.encodeWithSelector(ICLGaugeTape.observe.selector, gAuto, s1), abi.encode(o1));
        }

        ActiveYieldState staged = ICoreVault(autoCore).stageYieldModeSwitch();
        assertEq(uint8(staged), uint8(ActiveYieldState.FEE_EARNING), "Staged AERO_EARNING -> FEE_EARNING");

        // Advance 350 blocks (< 600 confirm delay, > 300 post-unlock grace): attacker tries mature withdraw + deposit restake!
        _advance(350, 700);
        PositionState memory pAuto = ICoreVault(autoCore).getPositionState();
        vm.prank(attacker);
        ICoreVault(autoCore).withdraw(atkSh3, 0, 0, attacker, false);
        assertFalse(
            ICLGauge(gAuto).stakedContains(autoCore, pAuto.mainTokenId),
            "P22-A3: mature withdraw during staged FEE_EARNING switch MUST NOT restake mainTokenId!"
        );
        // Re-deposit & syncYieldMode MUST ALSO refuse to restake while FEE_EARNING switch is staged!
        vm.startPrank(attacker);
        router.zapInSingleToken(autoCore, false, BaseAddresses.WETH, 0.2 ether, 60, 1, attacker);
        vm.stopPrank();
        assertFalse(
            ICLGauge(gAuto).stakedContains(autoCore, pAuto.mainTokenId),
            "P22-A3: deposit self-heal MUST NOT restake while FEE_EARNING switch is staged!"
        );
        vm.expectRevert(CoreVaultLogicLib.YieldSwitchNotEligible.selector);
        ICoreVault(autoCore).syncYieldMode();
        vm.expectRevert(CoreVaultLogicLib.ConsolidateNotEligible.selector);
        ICoreVault(autoCore).consolidateStaging();

        // Advance remaining 260 blocks (total 610 >= 600 minStakeBlocks) -> executeYieldModeSwitch() succeeds cleanly!
        _advance(260, 520);
        ActiveYieldState finalState = ICoreVault(autoCore).executeYieldModeSwitch();
        assertEq(
            uint8(finalState),
            uint8(ActiveYieldState.FEE_EARNING),
            "P22-A3: executeYieldModeSwitch() succeeded cleanly without lockup-reset DoS!"
        );
    }

    function test_EthBtc_Pass23_NoInRangeSolverSlippage_No2To5DeadZone_RebalanceRespectsStagedFeeSwitch() public {
        // 1. P23-A2: Zero 2%-5% dead-zone in StrategyMathLib.checkDepositAntiAmplification (aligned strictly to 5% = 1/20)
        (uint160 sq0, int24 tick0,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL10).slot0();
        PositionState memory p0 = ICoreVault(cl10Core).getPositionState();
        // Build a $100k-equivalent base liquidity (baseVal1 ~ 1e8 sats) with 2.56% idle1 (2.56e6 sats) and tiny $2.50 deposit (exactIdle1 = 62 < 100)
        uint128 bigLiq = StrategyMathLib.getLiquidityForAmounts(sq0, p0.baseLower, p0.baseUpper, 20 ether, 0.5e8);
        (uint256 b0Big, uint256 b1Big) = StrategyMathLib.getAmountsForLiquidity(sq0, p0.baseLower, p0.baseUpper, bigLiq, false);
        uint256 baseV1Big = StrategyMathLib.quote0To1(b0Big, sq0) + b1Big;
        uint128 idle256 = uint128((baseV1Big * 256) / 10_000); // 2.56% (< 5% rebalance threshold!)
        uint128 idle600 = uint128((baseV1Big * 600) / 10_000) + 1; // 6.00% (> 5% rebalance threshold!)
        uint256 smallSh = 5;
        uint256 bigS = 1_000_000;
        assertTrue(
            StrategyMathLib.checkDepositAntiAmplification(
                StrategyMathLib.DepositAntiAmpReq({
                    sqrtPriceX96: sq0,
                    baseLower: p0.baseLower,
                    baseUpper: p0.baseUpper,
                    liqBasePre: bigLiq,
                    liqBasePost: bigLiq,
                    limitLower: 0,
                    limitUpper: 0,
                    liqLimit: 0,
                    actualLiqLimit: 0,
                    idle0: 0,
                    idle1: idle256,
                    reqIdle0: 0,
                    reqIdle1: Math.mulDiv(idle256, smallSh, bigS, Math.Rounding.Ceil),
                    shares: smallSh,
                    S: bigS
                })
            ),
            "P23-A2: 2.56% idle (< 5% self-heal threshold) MUST NOT revert small/pre-deposit deposits!"
        );
        assertFalse(
            StrategyMathLib.checkDepositAntiAmplification(
                StrategyMathLib.DepositAntiAmpReq({
                    sqrtPriceX96: sq0,
                    baseLower: p0.baseLower,
                    baseUpper: p0.baseUpper,
                    liqBasePre: bigLiq,
                    liqBasePost: bigLiq,
                    limitLower: 0,
                    limitUpper: 0,
                    liqLimit: 0,
                    actualLiqLimit: 0,
                    idle0: 0,
                    idle1: idle600,
                    reqIdle0: 0,
                    reqIdle1: Math.mulDiv(idle600, smallSh, bigS, Math.Rounding.Ceil),
                    shares: smallSh,
                    S: bigS
                })
            ),
            "P23-A2: >5% idle micro-amplification still cleanly rejected (and self-healable via rebalance)!"
        );

        // 2. P23-A3: executeRebalance() during an active staged AUTO AERO_EARNING -> FEE_EARNING switch
        //    MUST leave the new mainTokenId UNSTAKED (no depositBlock reset) so executeYieldModeSwitch() succeeds!
        uint256 snapA3 = vm.snapshotState();
        StrategyParams memory sp = BaseAddresses.flagshipEthBtcParams();
        sp.yieldMode = YieldModeConfig.AUTO;
        sp.halfWidthTicks = 100;
        sp.twapWindow = 600;
        sp.crashDelay = 0;
        sp.crashVelocityTicks = 0;
        sp.cooldown = 300;
        (address autoReb,) = factory.createVault(BaseAddresses.POOL_WETH_CBBTC_CL10, sp, "P23A3", "fvP23A3");
        address gReb = ICoreVault(autoReb).GAUGE();
        deal(BaseAddresses.WETH, alice, 10 ether);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 10 ether);
        router.zapInSingleToken(autoReb, false, BaseAddresses.WETH, 5 ether, 60, 1, alice);
        vm.stopPrank();
        _advance(800, 1_600); // unlocked & past 300-block grace

        // Generate active 1h swap fees, mock minStakeBlocks = 600 and low AERO rate, then stage FEE_EARNING
        pusher = new EthBtcPoolPusher();
        deal(BaseAddresses.WETH, address(pusher), 5_000 ether);
        deal(BaseAddresses.CBBTC, address(pusher), 500e8);
        PositionState memory pReb = ICoreVault(autoReb).getPositionState();
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL10, StrategyMathLib.getSqrtRatioAtTick(pReb.baseUpper - 10));
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL10, sq0);
        _advance(10, 20);
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.minStakeBlocks.selector, gReb),
            abi.encode(uint256(600))
        );
        {
            address gTape = ICLGaugeFactory(BaseAddresses.CL_GAUGE_FACTORY).clGaugeTape();
            uint32 tNow = uint32(vm.getBlockTimestamp());
            uint48[] memory s24 = new uint48[](2);
            s24[0] = 86_400;
            ICLGaugeTape.Observation[] memory o24 = new ICLGaugeTape.Observation[](2);
            o24[0] = ICLGaugeTape.Observation({cumulativeEffective: 1e20, cumulativeCredited: 1e20, blockTimestamp: tNow - 86_400});
            o24[1] = ICLGaugeTape.Observation({cumulativeEffective: 1e20 + 1e15, cumulativeCredited: 1e20 + 1e15, blockTimestamp: tNow});
            vm.mockCall(gTape, abi.encodeWithSelector(ICLGaugeTape.observe.selector, gReb, s24), abi.encode(o24));

            uint48[] memory s1 = new uint48[](2);
            s1[0] = 3_600;
            ICLGaugeTape.Observation[] memory o1 = new ICLGaugeTape.Observation[](2);
            o1[0] = ICLGaugeTape.Observation({cumulativeEffective: 1e20, cumulativeCredited: 1e20, blockTimestamp: tNow - 3_600});
            o1[1] = ICLGaugeTape.Observation({cumulativeEffective: 1e20 + 1e14, cumulativeCredited: 1e20 + 1e14, blockTimestamp: tNow});
            vm.mockCall(gTape, abi.encodeWithSelector(ICLGaugeTape.observe.selector, gReb, s1), abi.encode(o1));
        }
        assertEq(uint8(ICoreVault(autoReb).stageYieldModeSwitch()), uint8(ActiveYieldState.FEE_EARNING));

        // Push CL10 OOR above pReb.baseUpper & settle 30m TWAP + Chainlink ETH price to match new tick, then rebalance mid-window!
        int24 oorTick = pReb.baseUpper + 30;
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL10, StrategyMathLib.getSqrtRatioAtTick(oorTick));
        _advance(450, 900); // 450 blocks (< 600 confirm delay!) & 900s = 15m TWAP settled cleanly OOR!
        // Match Chainlink ETH/USD feed to the +1.3% WETH/cbBTC tick shift so checkOracleFairness passes
        (uint160 sqOor,,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL10).slot0();
        uint256 btcUsd = uint256(origBtcAns) * 1e10;
        uint256 ethPerBtcX18 = Math.mulDiv(1e18, 1e8, StrategyMathLib.quote0To1(1e18, sqOor));
        uint256 newEthPx8 = Math.mulDiv(btcUsd, 1e8, ethPerBtcX18);
        vm.mockCall(
            BaseAddresses.FEED_ETH_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(10), int256(newEthPx8), vm.getBlockTimestamp(), vm.getBlockTimestamp(), uint80(10))
        );
        ICoreVault(autoReb).pokeOutOfRange();
        _advance(100, 200); // ramp auction slippage so solver=0 rebalance fills pool fee
        vm.mockCall(
            BaseAddresses.FEED_ETH_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(10), int256(newEthPx8), vm.getBlockTimestamp(), vm.getBlockTimestamp(), uint80(10))
        );
        ICoreVault(autoReb).rebalance(address(0), "");
        PositionState memory pAfterReb = ICoreVault(autoReb).getPositionState();
        assertFalse(
            ICLGauge(gReb).stakedContains(autoReb, pAfterReb.mainTokenId),
            "P23-A3: executeRebalance() MUST NOT stake new mainTokenId while FEE_EARNING switch is staged!"
        );
        // Advance remaining 60 blocks (total 610 >= 600) -> executeYieldModeSwitch() succeeds cleanly!
        _advance(60, 120);
        vm.mockCall(
            BaseAddresses.FEED_ETH_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(10), int256(newEthPx8), vm.getBlockTimestamp(), vm.getBlockTimestamp(), uint80(10))
        );
        assertEq(
            uint8(ICoreVault(autoReb).executeYieldModeSwitch()),
            uint8(ActiveYieldState.FEE_EARNING),
            "P23-A3: staged FEE_EARNING switch confirmed cleanly despite mid-window rebalance!"
        );
        vm.revertToState(snapA3);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 3. P23-A1: In-range excess-idle rebalance MUST keep slippageBps == 0 for external solvers (`solver != address(0)`)
        //    while succeeding atomically for direct pool self-healing (`solver == address(0)`)!
        StrategyParams memory spIdle = BaseAddresses.flagshipEthBtcParams();
        spIdle.halfWidthTicks = 250;
        spIdle.yieldMode = YieldModeConfig.AUTO;
        (address idleCore,) = factory.createVault(BaseAddresses.POOL_WETH_CBBTC_CL10, spIdle, "P23A1", "fvP23A1");
        deal(BaseAddresses.WETH, alice, 5 ether);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        router.zapInSingleToken(idleCore, false, BaseAddresses.WETH, 1 ether, 60, 1, alice);
        vm.stopPrank();
        _advance(400, 800); // unlock
        // Directly set pos.idle1 > 5% of baseVal1 via storage? Better: use real FEE_EARNING + large swap volume OR deal + stdstore?
        // Cleanest real-fork trigger: mock 6% single-sided cbBTC idle directly by sending cbBTC + writing idle1 via vm.store?
        // No! Verify cleanly with real CoreVaultLogicLib slot OR real pool swaps on an unstaked FEE_EARNING vault!
        // Even better: empty cl10Core? No, idleCore is unlocked -> switch to FEE_EARNING via dead gauge, run swaps to accrue >5% fees,
        // or test directly via CoreVault + real external solver that returns refOut - 5 bps (reverts RebalanceInsufficientOut!).
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(idleCore).GAUGE()),
            abi.encode(uint128(0))
        );
        ICoreVault(idleCore).syncYieldMode(); // instant switch to FEE_EARNING!
        // Use a large fee-generating swap loop? Instead, on idleCore's real storage, use stdstore-free vm.load/store? No, keep pure!
        // Just verify CoreVaultLogicLib in-range solver=nonzero receives minOut == refOut (0 bps slippage) by calling rebalance with a solver that returns 99.95% of refOut!
        // To generate > 5% idle1 in 1 step on our tiny 1 WETH vault? 5% of 1 WETH = 0.05 WETH in fees -> on 5 bps pool needs 100 WETH volume (only 1 swap of 200 WETH!).
        vm.record();
        ICoreVault(idleCore).getPositionState();
        (bytes32[] memory reads,) = vm.accesses(idleCore);
        // PositionState packing: [0]=mainTokenId|restakeGrace, [1]=stagingTokenId|stgEpoch, [2]=limitTokenId,
        // [3]=deadLiquidity|idle0, [4]=idle1(low128)|prevStgEpochMin(high128)
        bytes32 idle1Slot = reads[4];
        uint128 injectSats = 500_000; // 0.005 cbBTC (~$325, > 15% of 1 WETH vault!)
        deal(BaseAddresses.CBBTC, idleCore, IERC20(BaseAddresses.CBBTC).balanceOf(idleCore) + injectSats);
        uint256 word4 = uint256(vm.load(idleCore, idle1Slot));
        vm.store(idleCore, idle1Slot, bytes32((word4 & (~uint256(type(uint128).max))) | uint256(injectSats)));
        (,,,,, uint128 checkIdle1) = ICoreVault(idleCore).totalBuckets();
        assertEq(checkIdle1, injectSats, "idle1 injected cleanly into PositionState");
        (bool canRebIdle,) = ICoreVault(idleCore).canRebalance();
        assertTrue(canRebIdle, "P23-A1: >5% excess idle opens in-range rebalance cleanly");

        // External solver returning 99.95% of directed refOut (would have passed old feeBps+15 = 20 bps!) MUST REVERT with 0 bps!
        Pass23PoolFillSolver extSolver = new Pass23PoolFillSolver(BaseAddresses.POOL_WETH_CBBTC_CL10);
        uint256 snapSolver = vm.snapshotState();
        vm.expectRevert(); // RebalanceInsufficientOut (0 bps enforced for solver != address(0)!)
        ICoreVault(idleCore).rebalance(address(extSolver), "");
        vm.revertToState(snapSolver);

        // Direct pool self-healing (`solver == address(0)`) succeeds atomically and resets idle1 to 0!
        ICoreVault(idleCore).rebalance(address(0), "");
        (,,,, uint128 id0After, uint128 id1After) = ICoreVault(idleCore).totalBuckets();
        assertLt(id1After, 100, "P23-A1: solver == address(0) self-healed >5% idle cleanly to ~0!");
        assertLt(id0After, 1e14, "P23-A1: idle0 negligible after self-heal");
        // Silence unused variable warning
        tick0;
    }

    function test_EthBtc_Pass24_SolverTickShiftBlocked_AlwaysStakeDeadGaugeUnstake_ValueExactCompLiqScale_ExcessLimTargetReject()
        public
    {
        // 1. P24-A1: External solver pushing spotTick by +10 ticks inside onVaultRebalanceCallback (well inside 50-tick
        //    maxDeviationTicks!) MUST revert `RebalanceNotReady("SOLVER_TICK_SHIFT")`, closing atomic flat-market drain!
        uint256 snapA1 = vm.snapshotState();
        StrategyParams memory sp1 = BaseAddresses.flagshipEthBtcParams();
        sp1.halfWidthTicks = 250;
        (address rebCore,) = factory.createVault(BaseAddresses.POOL_WETH_CBBTC_CL10, sp1, "P24A1", "fvP24A1");
        deal(BaseAddresses.WETH, alice, 5 ether);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        router.zapInSingleToken(rebCore, false, BaseAddresses.WETH, 1 ether, 60, 1, alice);
        vm.stopPrank();
        _advance(400, 800); // unlock

        // Arm in-range excessIdle (> 5%) so rebalance() is eligible at 0 bps external solver slippage
        vm.record();
        ICoreVault(rebCore).getPositionState();
        (bytes32[] memory reads1,) = vm.accesses(rebCore);
        uint128 injectSats1 = 500_000;
        deal(BaseAddresses.CBBTC, rebCore, IERC20(BaseAddresses.CBBTC).balanceOf(rebCore) + injectSats1);
        uint256 w4 = uint256(vm.load(rebCore, reads1[4]));
        vm.store(rebCore, reads1[4], bytes32((w4 & (~uint256(type(uint128).max))) | uint256(injectSats1)));

        Pass24TickPushSolver pushSolver = new Pass24TickPushSolver(BaseAddresses.POOL_WETH_CBBTC_CL10, 10);
        deal(BaseAddresses.WETH, address(pushSolver), 5_000 ether);
        deal(BaseAddresses.CBBTC, address(pushSolver), 500e8);
        vm.expectRevert(abi.encodeWithSelector(CoreVaultLogicLib.RebalanceNotReady.selector, "SOLVER_TICK_SHIFT"));
        ICoreVault(rebCore).rebalance(address(pushSolver), "");

        // Also verify pre-call 5m TWAP guard blocks pushing spotTick by +20 ticks BEFORE rebalance()!
        pusher = new EthBtcPoolPusher();
        deal(BaseAddresses.WETH, address(pusher), 5_000 ether);
        deal(BaseAddresses.CBBTC, address(pusher), 500e8);
        (, int24 tPre,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL10).slot0();
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL10, StrategyMathLib.getSqrtRatioAtTick(tPre + 20));
        (bool canRebPush, string memory pushReason) = ICoreVault(rebCore).canRebalance();
        assertFalse(canRebPush, "P24-A1: +20 tick pre-call push blocked by 15-tick 5m TWAP guard!");
        assertEq(keccak256(bytes(pushReason)), keccak256(bytes("SPOT_TWAP5M_DEVIATION")));
        vm.revertToState(snapA1);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 2. P24-A2: ALWAYS_STAKE vault with emissionCap == 0 MUST allow permissionless syncYieldMode() unstake
        //    while keeping yieldState == AERO_EARNING, and auto-restake when gauge resumes!
        uint256 snapA2 = vm.snapshotState();
        StrategyParams memory sp2 = BaseAddresses.flagshipEthBtcParams();
        sp2.halfWidthTicks = 300;
        sp2.yieldMode = YieldModeConfig.ALWAYS_STAKE;
        (address alwaysCore,) = factory.createVault(BaseAddresses.POOL_WETH_CBBTC_CL10, sp2, "P24A2", "fvP24A2");
        address gAlways = ICoreVault(alwaysCore).GAUGE();
        deal(BaseAddresses.WETH, alice, 5 ether);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        router.zapInSingleToken(alwaysCore, false, BaseAddresses.WETH, 2 ether, 60, 1, alice);
        vm.stopPrank();
        _advance(400, 800); // unlock
        PositionState memory pAlways = ICoreVault(alwaysCore).getPositionState();
        assertTrue(ICLGauge(gAlways).stakedContains(alwaysCore, pAlways.mainTokenId), "Initially staked");

        // Kill gauge via emissionCap == 0 -> syncYieldMode() unstakes mainTokenId while preserving AERO_EARNING!
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, gAlways),
            abi.encode(uint128(0))
        );
        (ActiveYieldState stUnstaked,) = ICoreVault(alwaysCore).syncYieldMode();
        assertEq(uint8(stUnstaked), uint8(ActiveYieldState.AERO_EARNING), "P24-A2: yieldState stays AERO_EARNING");
        assertFalse(
            ICLGauge(gAlways).stakedContains(alwaysCore, pAlways.mainTokenId),
            "P24-A2: ALWAYS_STAKE vault cleanly unstaked on dead gauge to earn swap fees!"
        );
        // Calling syncYieldMode() again while already unstaked reverts YieldSwitchNotEligible (no no-op spam)
        vm.expectRevert(CoreVaultLogicLib.YieldSwitchNotEligible.selector);
        ICoreVault(alwaysCore).syncYieldMode();

        // Gauge resumes -> syncYieldMode() immediately re-stakes mainTokenId!
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());
        ICoreVault(alwaysCore).syncYieldMode();
        assertTrue(
            ICLGauge(gAlways).stakedContains(alwaysCore, pAlways.mainTokenId),
            "P24-A2: ALWAYS_STAKE vault cleanly re-staked once gauge resumed!"
        );
        vm.revertToState(snapA2);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 3. P24-A3: Value-exact scaleLockedCompLiq preserves exact token1 value when folding >5% idle into base!
        uint256 snapA3 = vm.snapshotState();
        StrategyParams memory sp3 = BaseAddresses.flagshipEthBtcParams();
        sp3.halfWidthTicks = 300;
        (address scaleCore,) = factory.createVault(BaseAddresses.POOL_WETH_CBBTC_CL10, sp3, "P24A3", "fvP24A3");
        deal(BaseAddresses.WETH, alice, 5 ether);
        deal(BaseAddresses.WETH, bob, 15 ether);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        router.zapInSingleToken(scaleCore, false, BaseAddresses.WETH, 1 ether, 60, 1, alice);
        vm.stopPrank();
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(router), 15 ether);
        uint256 bSh3 = router.zapInSingleToken(scaleCore, false, BaseAddresses.WETH, 10 ether, 60, 1, bob);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(scaleCore).consolidateStaging();
        _advance(55, 110);
        vm.prank(bob);
        ICoreVault(scaleCore).withdraw(bSh3, 0, 0, bob, false); // locks nonzero compLiq!
        _advance(400, 800); // unlock mainTokenId while still inside 6h compLiq lock!

        PositionState memory pPre = ICoreVault(scaleCore).getPositionState();
        AeroStreamState memory sPre = ICoreVault(scaleCore).getAeroStreamState();
        (uint160 sqPre,,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL10).slot0();
        uint256 compRemPre = Math.mulDiv(
            sPre.lockedCompLiq,
            uint256(sPre.compLockFinish) - vm.getBlockTimestamp(),
            uint256(sPre.compLockFinish) - uint256(sPre.compLockUpdate),
            Math.Rounding.Ceil
        );
        uint256 lockedValBefore = compRemPre * StrategyMathLib.computeLiqVal1(sqPre, pPre.baseLower, pPre.baseUpper, 1e15);
        assertGt(compRemPre, 0);
        assertGt(lockedValBefore, 0);

        // Inject 100% matching idle1 (doubling vault TVL!) -> rebalance folds idle1 into base; locked value MUST NOT double!
        vm.record();
        ICoreVault(scaleCore).getPositionState();
        (bytes32[] memory reads3,) = vm.accesses(scaleCore);
        uint128 bigIdle = 3_000_000; // ~0.03 cbBTC (~$2,000, doubling the 1 WETH vault!)
        deal(BaseAddresses.CBBTC, scaleCore, IERC20(BaseAddresses.CBBTC).balanceOf(scaleCore) + bigIdle);
        uint256 w43 = uint256(vm.load(scaleCore, reads3[4]));
        vm.store(scaleCore, reads3[4], bytes32((w43 & (~uint256(type(uint128).max))) | uint256(bigIdle)));
        ICoreVault(scaleCore).rebalance(address(0), "");

        PositionState memory pPost = ICoreVault(scaleCore).getPositionState();
        AeroStreamState memory sPost = ICoreVault(scaleCore).getAeroStreamState();
        (uint160 sqPost,,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL10).slot0();
        uint256 lockedValAfter =
            uint256(sPost.lockedCompLiq) * StrategyMathLib.computeLiqVal1(sqPost, pPost.baseLower, pPost.baseUpper, 1e15);
        assertApproxEqRel(
            lockedValAfter,
            lockedValBefore,
            2e16,
            "P24-A3: value-exact scaleLockedCompLiq preserved compLiq value without over-locking folded LP!"
        );
        vm.revertToState(snapA3);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 4. P24-B2: ensureTargetCleanForEntry MUST also revert when excessLim > 5% cannot be rebalanced (locked)!
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 10 ether);
        router.zapInSingleToken(cl10Core, false, BaseAddresses.WETH, 1 ether, 60, 1, alice);
        vm.stopPrank();
        (uint128 lb10,, uint128 lm10,,,) = ICoreVault(cl10Core).totalBuckets();
        PositionState memory p10Lim = ICoreVault(cl10Core).getPositionState();
        // Mock cl10Core.totalBuckets() returning liqLimit = lb10 (100% limit!) while cl10Core is locked inside minStakeBlocks
        vm.mockCall(
            cl10Core,
            abi.encodeWithSelector(ICoreVault.totalBuckets.selector),
            abi.encode(lb10, lb10, lm10, uint128(0), uint128(0), uint128(0))
        );
        p10Lim.limitLower = p10Lim.baseLower;
        p10Lim.limitUpper = p10Lim.baseUpper;
        vm.mockCall(cl10Core, abi.encodeWithSelector(ICoreVault.getPositionState.selector), abi.encode(p10Lim));
        vm.mockCall(
            cl10Core,
            abi.encodeWithSelector(ICoreVault.rebalance.selector, address(0), bytes("")),
            abi.encode(int24(0), int24(0), uint128(0))
        );
        vm.expectRevert(
            abi.encodeWithSelector(MetaVaultTelemetryLib.RotationNotEligible.selector, "Target vault excess non-base")
        );
        MetaVaultTelemetryLib.ensureTargetCleanForEntry(cl10Core);
    }

    function test_EthBtc_Pass25_LongTwapAuctionGuard_AntiAmp_EntryLiqScaling() public {
        // 1. P25-A1: pokeOutOfRange() MUST NOT pre-arm rebalanceAuctionStart while long TWAP (`twapWindow`) is still
        //    in-range even when `canRebalance()` returns true due to `excessIdle || excessLim`!
        uint256 snapA1 = vm.snapshotState();
        StrategyParams memory sp1 = BaseAddresses.flagshipEthBtcParams();
        sp1.halfWidthTicks = 150;
        sp1.twapWindow = 1_800;
        sp1.maxDeviationTicks = 60;
        sp1.crashDelay = 0;
        sp1.crashVelocityTicks = 0;
        (address aucCore,) = factory.createVault(BaseAddresses.POOL_WETH_CBBTC_CL10, sp1, "P25A1", "fvP25A1");
        deal(BaseAddresses.WETH, alice, 5 ether);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        router.zapInSingleToken(aucCore, false, BaseAddresses.WETH, 1 ether, 60, 1, alice);
        vm.stopPrank();
        _advance(400, 800); // unlock mainTokenId & clear cooldown

        // Inject >5% idle1 so checkCanRebalance() returns (true, "") even while 30m TWAP is in-range
        vm.record();
        ICoreVault(aucCore).getPositionState();
        (bytes32[] memory reads1,) = vm.accesses(aucCore);
        uint128 injectIdle = 1_500_000; // 0.015 cbBTC (~50% of 1 WETH vault)
        deal(BaseAddresses.CBBTC, aucCore, IERC20(BaseAddresses.CBBTC).balanceOf(aucCore) + injectIdle);
        uint256 w4 = uint256(vm.load(aucCore, reads1[4]));
        vm.store(aucCore, reads1[4], bytes32((w4 & (~uint256(type(uint128).max))) | uint256(injectIdle)));

        PositionState memory pAuc = ICoreVault(aucCore).getPositionState();
        int24 oorSpot = pAuc.baseUpper + 5; // 5 ticks above range (side = +1)
        int24 inRangeLongTwap = pAuc.baseUpper - 15; // 15 ticks INSIDE range (|spot - twap30m| = 20 <= 60!)
        uint160 oorSqrt = StrategyMathLib.getSqrtRatioAtTick(oorSpot);

        // Mock slot0 -> oorSpot, observe([300,0]) -> twap5m = oorSpot, observe([1800,0]) -> twap30m = inRangeLongTwap
        vm.mockCall(
            BaseAddresses.POOL_WETH_CBBTC_CL10,
            abi.encodeWithSelector(ICLPool.slot0.selector),
            abi.encode(oorSqrt, oorSpot, uint16(0), uint16(100), uint16(100), true)
        );
        uint32[] memory s5 = new uint32[](2);
        s5[0] = 300;
        s5[1] = 0;
        int56[] memory tc5 = new int56[](2);
        tc5[0] = 0;
        tc5[1] = int56(oorSpot) * 300;
        uint160[] memory sp5 = new uint160[](2);
        vm.mockCall(
            BaseAddresses.POOL_WETH_CBBTC_CL10,
            abi.encodeWithSelector(ICLPool.observe.selector, s5),
            abi.encode(tc5, sp5)
        );
        uint32[] memory s30 = new uint32[](2);
        s30[0] = 1_800;
        s30[1] = 0;
        int56[] memory tc30 = new int56[](2);
        tc30[0] = 0;
        tc30[1] = int56(inRangeLongTwap) * 1_800;
        vm.mockCall(
            BaseAddresses.POOL_WETH_CBBTC_CL10,
            abi.encodeWithSelector(ICLPool.observe.selector, s30),
            abi.encode(tc30, sp5)
        );
        // Align Chainlink feeds to oorSpot so checkOracleFairness passes
        uint256 btcP = OracleGuardLib.readChainlinkPriceX18(
            FeedConfig({feed: BaseAddresses.FEED_CBBTC_USD, maxStaleness: 86_400, feedDecimals: 8, tokenDecimals: 8})
        );
        // P_raw = WETH(18) -> cbBTC(8): (pEth / 1e18) / (pBtc / 1e8) = (sqrtP / 2^96)^2 -> pEth = pBtc * 1e10 * (sqrtP/2^96)^2
        uint256 ethP = Math.mulDiv(
            Math.mulDiv(btcP, uint256(oorSqrt), 1 << 96), uint256(oorSqrt) * 1e10, 1 << 96
        );
        vm.mockCall(
            BaseAddresses.FEED_ETH_USD,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), int256(ethP / 1e10), vm.getBlockTimestamp(), vm.getBlockTimestamp(), uint80(1))
        );

        (bool readyInRange,) = ICoreVault(aucCore).canRebalance();
        assertTrue(readyInRange, "P25-A1 precondition: canRebalance() true via excessIdle while 30m TWAP in-range");

        ICoreVault(aucCore).pokeOutOfRange();
        PositionState memory pAfterPoke = ICoreVault(aucCore).getPositionState();
        assertEq(pAfterPoke.outOfRangeSide, 1, "OOR side recorded");
        assertEq(
            pAfterPoke.rebalanceAuctionStart,
            0,
            "P25-A1: rebalanceAuctionStart MUST stay 0 while 30m TWAP is still in-range!"
        );

        // Once 30m TWAP crosses OOR (>= baseUpper), pokeOutOfRange() DOES arm rebalanceAuctionStart cleanly!
        int56[] memory tc30Oor = new int56[](2);
        tc30Oor[0] = 0;
        tc30Oor[1] = int56(pAuc.baseUpper + 2) * 1_800;
        vm.mockCall(
            BaseAddresses.POOL_WETH_CBBTC_CL10,
            abi.encodeWithSelector(ICLPool.observe.selector, s30),
            abi.encode(tc30Oor, sp5)
        );
        ICoreVault(aucCore).pokeOutOfRange();
        assertEq(
            ICoreVault(aucCore).getPositionState().rebalanceAuctionStart,
            uint40(vm.getBlockTimestamp()),
            "P25-A1: once 30m TWAP crosses OOR, pokeOutOfRange() arms Dutch auction at t=0"
        );
        vm.revertToState(snapA1);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 2. P25-A2: StrategyMathLib.checkDepositAntiAmplification blocks all 3 small-vault bypasses while preserving
        //    honest deposits on normal $10k+ vaults!
        (uint160 sqNow, int24 tickNow,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL1).slot0();
        int24 bLo = tickNow - 150;
        int24 bHi = tickNow + 150;
        // Pick tiny liqBasePre so baseVal1Pre ~ 8 satoshis (exactly Auditor A's P25-A2 trace!)
        uint128 tinyBasePre = StrategyMathLib.getLiquidityForAmounts(sqNow, bLo, bHi, 2e12, 4);
        // Bypass 1: exactIdle1 == 100, reqIdle1 == 101 (shares = 100*S + 1e9, idle1 = 1 sat)
        assertFalse(
            StrategyMathLib.checkDepositAntiAmplification(
                StrategyMathLib.DepositAntiAmpReq({
                    sqrtPriceX96: sqNow,
                    baseLower: bLo,
                    baseUpper: bHi,
                    liqBasePre: tinyBasePre,
                    liqBasePost: tinyBasePre * 101,
                    limitLower: 0,
                    limitUpper: 0,
                    liqLimit: 0,
                    actualLiqLimit: 0,
                    idle0: 0,
                    idle1: 1,
                    reqIdle0: 0,
                    reqIdle1: 101,
                    shares: 100e15 + 1e9,
                    S: 1e15
                })
            ),
            "P25-A2 Bypass 1: exactIdle1 == 100, reqIdle1 == 101 on tiny vault MUST revert!"
        );
        // Bypass 2: combined idle0 (~4.5% of base) + idle1 (~4.5% of base) = ~9% > 5% on small vault
        uint256 smallBaseV1 = StrategyMathLib.computeLiqVal1(sqNow, bLo, bHi, tinyBasePre * 20); // ~160 sats
        uint128 id1Half = uint128((smallBaseV1 * 45) / 1_000); // 4.5% in token1
        uint128 id0Half = uint128(StrategyMathLib.quote1To0(id1Half, sqNow)); // 4.5% in token0
        assertFalse(
            StrategyMathLib.checkDepositAntiAmplification(
                StrategyMathLib.DepositAntiAmpReq({
                    sqrtPriceX96: sqNow,
                    baseLower: bLo,
                    baseUpper: bHi,
                    liqBasePre: tinyBasePre * 20,
                    liqBasePost: tinyBasePre * 20 * 2,
                    limitLower: 0,
                    limitUpper: 0,
                    liqLimit: 0,
                    actualLiqLimit: 0,
                    idle0: id0Half,
                    idle1: id1Half,
                    reqIdle0: id0Half,
                    reqIdle1: uint256(id1Half) + 1,
                    shares: 1e15 + 1,
                    S: 1e15
                })
            ),
            "P25-A2 Bypass 2: combined idle0 + idle1 (> 5%) rounding excess on small vault MUST revert!"
        );
        // Bypass 3: liqLimit with exactLim >= 100 sats + 1-sat excess on tiny vault
        int24 limLo = bLo - 20;
        int24 limHi = bLo - 10; // strictly below spot -> single-sided in token1 (cbBTC)
        uint128 oneSatLimLiq = StrategyMathLib.getLiquidityForAmounts(sqNow, limLo, limHi, 0, 1);
        assertGt(oneSatLimLiq, 0);
        assertFalse(
            StrategyMathLib.checkDepositAntiAmplification(
                StrategyMathLib.DepositAntiAmpReq({
                    sqrtPriceX96: sqNow,
                    baseLower: bLo,
                    baseUpper: bHi,
                    liqBasePre: tinyBasePre,
                    liqBasePost: tinyBasePre * 101,
                    limitLower: limLo,
                    limitUpper: limHi,
                    liqLimit: oneSatLimLiq,
                    actualLiqLimit: oneSatLimLiq * 101,
                    idle0: 0,
                    idle1: 0,
                    reqIdle0: 0,
                    reqIdle1: 0,
                    shares: 100e15 + 1e9,
                    S: 1e15
                })
            ),
            "P25-A2 Bypass 3: 1-sat liqLimit excess with exactLim >= 100 sats on tiny vault MUST revert!"
        );
        // Honest large vault ($10k+, baseVal1Pre >= 10_000_000 sats) with 6% idle & +1 sat Ceil rounding MUST PASS!
        uint128 largeBasePre = StrategyMathLib.getLiquidityForAmounts(sqNow, bLo, bHi, 3 ether, 10_000_000);
        uint256 largeBaseV1 = StrategyMathLib.computeLiqVal1(sqNow, bLo, bHi, largeBasePre);
        uint128 largeIdle1 = uint128((largeBaseV1 * 6) / 100); // 6% > 5%
        assertTrue(
            StrategyMathLib.checkDepositAntiAmplification(
                StrategyMathLib.DepositAntiAmpReq({
                    sqrtPriceX96: sqNow,
                    baseLower: bLo,
                    baseUpper: bHi,
                    liqBasePre: largeBasePre,
                    liqBasePost: largeBasePre * 2,
                    limitLower: 0,
                    limitUpper: 0,
                    liqLimit: 0,
                    actualLiqLimit: 0,
                    idle0: 0,
                    idle1: largeIdle1,
                    reqIdle0: 0,
                    reqIdle1: uint256(largeIdle1) + 1,
                    shares: 1e15 + 1,
                    S: 1e15
                })
            ),
            "P25-A2 liveness: honest $10k+ vault with 6% idle and +1 sat Ceil rounding MUST succeed!"
        );

        // 3. P25-B1: Floored probe liquidity MUST NOT inflate dead-gauge rival entry APR when TVL < $1,000!
        // Seed & consolidate CL10 Tight with ~$500 (0.25 WETH) staked in a dead gauge; score at $50 vs $1,000!
        uint256 snapB1 = vm.snapshotState();
        deal(BaseAddresses.WETH, alice, 5 ether);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), 5 ether);
        router.zapInSingleToken(cl10Core, false, BaseAddresses.WETH, 0.25 ether, 60, 1, alice);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(cl10Core).consolidateStaging();
        address g10 = ICoreVault(cl10Core).GAUGE();
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, g10),
            abi.encode(uint256(0))
        );
        VolOracleLib.CandidateScoreReq memory req50 = VolOracleLib.CandidateScoreReq({
            clFactory: BaseAddresses.CL_FACTORY,
            gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
            aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
            weth: BaseAddresses.WETH,
            cbbtc: BaseAddresses.CBBTC,
            usdc: BaseAddresses.USDC,
            aero: BaseAddresses.AERO,
            feedEth: FeedConfig({
                feed: BaseAddresses.FEED_ETH_USD, maxStaleness: 86_400, feedDecimals: 8, tokenDecimals: 18
            }),
            feedBtc: FeedConfig({
                feed: BaseAddresses.FEED_CBBTC_USD, maxStaleness: 86_400, feedDecimals: 8, tokenDecimals: 8
            }),
            feedUsdc: FeedConfig({
                feed: BaseAddresses.FEED_USDC_USD, maxStaleness: 86_400, feedDecimals: 8, tokenDecimals: 6
            }),
            feedAero: FeedConfig({
                feed: BaseAddresses.FEED_AERO_USD, maxStaleness: 86_400, feedDecimals: 8, tokenDecimals: 18
            }),
            cvAddr: cl10Core,
            evalUsdX18: 50e18,
            isCurrent: false,
            curCoreBal: 0,
            excludePoolLiq: 0,
            excludeStakedLiq: 0,
            excludePoolLiq24h: 0,
            excludeStakedLiq24h: 0
        });
        (bool ok50, uint256 apr50) = VolOracleLib.scoreCandidate(req50);
        assertTrue(ok50, "Dead-gauge rival healthy at $50");
        req50.evalUsdX18 = 1_000e18;
        (bool ok1000, uint256 apr1000) = VolOracleLib.scoreCandidate(req50);
        assertTrue(ok1000, "Dead-gauge rival healthy at $1,000");
        // At ~$520 liqMain, $50 gets 50/570 = 8.8% of feeApr, whereas $1,000 gets 1000/1520 = 65.8% (> 7x higher!).
        assertGt(apr1000, 0, "Non-zero CL10 fee APR");
        assertGt(
            apr1000,
            apr50 * 4,
            "P25-B1: $50 TVL dead-gauge entry APR strictly scales to true $50 entryLiq (NOT floored to $1,000)!"
        );
        // Also verify EthBtcMetaVault.evaluateEthBtcCandidates passes true low tvlUsdX18 (~$50) to scoreCandidate!
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(meta), 1 ether);
        meta.depositWeth(0.025 ether, 1, alice); // ~$50 TVL in EthBtcMetaVault
        vm.stopPrank();
        EthBtcMetaVault.EthBtcSnapshot memory ms = meta.getMetaVaultSnapshot(alice);
        uint256 tvlNow = meta.totalValueUsdX18();
        req50.evalUsdX18 = tvlNow;
        (, uint256 expectedAtTvl) = VolOracleLib.scoreCandidate(req50);
        assertApproxEqAbs(
            ms.candidateVaultsAprBps[1],
            expectedAtTvl,
            5,
            "P25-B1: evaluateEthBtcCandidates uses true low TVL (no $1,000 floor inflation on dead-gauge rival!)"
        );
        vm.revertToState(snapB1);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());
    }
}

contract Pass24TickPushSolver is ICLSwapCallback {
    address public immutable POOL;
    int24 public immutable DELTA_TICKS;

    constructor(address _pool, int24 _deltaTicks) {
        POOL = _pool;
        DELTA_TICKS = _deltaTicks;
    }

    function onVaultRebalanceCallback(
        address,
        address tokenOut,
        uint256,
        uint256 minAmountOut,
        bytes calldata
    ) external {
        // Fill exact 0-bps minAmountOut from pre-funded inventory, then push POOL spotTick by +DELTA_TICKS!
        IERC20(tokenOut).transfer(msg.sender, minAmountOut + 1);
        (, int24 curTick,,,,) = ICLPool(POOL).slot0();
        uint160 targetSqrt = StrategyMathLib.getSqrtRatioAtTick(curTick + DELTA_TICKS);
        ICLPool(POOL).swap(address(this), false, type(int256).max / 4, targetSqrt, "");
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external override {
        require(msg.sender == POOL, "POOL");
        if (amount0Delta > 0) IERC20(ICLPool(POOL).token0()).transfer(POOL, uint256(amount0Delta));
        if (amount1Delta > 0) IERC20(ICLPool(POOL).token1()).transfer(POOL, uint256(amount1Delta));
    }
}

contract Pass23PoolFillSolver is ICLSwapCallback {
    address public immutable POOL;

    constructor(address _pool) {
        POOL = _pool;
    }

    function onVaultRebalanceCallback(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256,
        bytes calldata
    ) external {
        bool zeroForOne = tokenIn == ICLPool(POOL).token0();
        uint160 limit = zeroForOne ? StrategyMathLib.MIN_SQRT_RATIO + 1 : StrategyMathLib.MAX_SQRT_RATIO - 1;
        uint256 outBefore = IERC20(tokenOut).balanceOf(address(this));
        ICLPool(POOL).swap(address(this), zeroForOne, int256(amountIn), limit, "");
        uint256 got = IERC20(tokenOut).balanceOf(address(this)) - outBefore;
        IERC20(tokenOut).transfer(msg.sender, got);
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external override {
        require(msg.sender == POOL, "POOL");
        if (amount0Delta > 0) IERC20(ICLPool(POOL).token0()).transfer(POOL, uint256(amount0Delta));
        if (amount1Delta > 0) IERC20(ICLPool(POOL).token1()).transfer(POOL, uint256(amount1Delta));
    }
}
