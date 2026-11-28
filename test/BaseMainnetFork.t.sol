// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {ICLPool, ICLSwapCallback} from "../src/interfaces/IAeroCL.sol";
import {ICLGauge} from "../src/interfaces/IAeroGaugeAndTape.sol";
import {IAggregatorV3} from "../src/interfaces/IExternalInfra.sol";
import {
    ActiveYieldState,
    AeroStreamState,
    IAutoCompoundVault,
    ICoreVault,
    IVaultRebalanceCallback,
    OracleTier,
    PositionState,
    StrategyParams,
    YieldModeConfig
} from "../src/interfaces/IAeroALM.sol";

import {BaseAddresses} from "../src/BaseAddresses.sol";
import {StrategyMathLib} from "../src/libraries/StrategyMathLib.sol";
import {CoreVaultDeployer, AutoVaultDeployer} from "../src/Deployers.sol";
import {VaultFactory} from "../src/VaultFactory.sol";
import {VaultRouter} from "../src/VaultRouter.sol";
import {VaultLens} from "../src/VaultLens.sol";

contract PoolMover is ICLSwapCallback {
    function movePool(address pool, bool zeroForOne, int256 amountSpecified) external {
        uint160 limit = zeroForOne ? StrategyMathLib.MIN_SQRT_RATIO + 1 : StrategyMathLib.MAX_SQRT_RATIO - 1;
        ICLPool(pool).swap(address(this), zeroForOne, amountSpecified, limit, "");
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external override {
        if (amount0Delta > 0) IERC20(ICLPool(msg.sender).token0()).transfer(msg.sender, uint256(amount0Delta));
        if (amount1Delta > 0) IERC20(ICLPool(msg.sender).token1()).transfer(msg.sender, uint256(amount1Delta));
    }
}

contract MockRebalanceSolver is IVaultRebalanceCallback {
    function onVaultRebalanceCallback(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        bytes calldata
    ) external override {
        // Fill directly from pre-funded solver inventory at minAmountOut + 1 unit surplus
        IERC20(tokenIn).balanceOf(address(this));
        amountIn;
        IERC20(tokenOut).transfer(msg.sender, minAmountOut + 1);
    }
}

contract BaseMainnetForkTest is Test {
    VaultFactory internal factory;
    VaultRouter internal router;
    VaultLens internal lens;

    address internal ethUsdcCore;
    address internal ethUsdcAuto;
    address internal btcUsdcCore;
    address internal btcUsdcAuto;
    address internal ethBtcCore;
    address internal ethBtcAuto;
    address internal aeroUsdcCore;
    address internal aeroUsdcAuto;

    address internal alice = makeAddr("aeroAlmTestUser_Alice_v4");
    address internal bob = makeAddr("aeroAlmTestUser_Bob_v4");
    address internal whale = makeAddr("aeroAlmTestUser_Whale_v4");

    function setUp() public {
        vm.createSelectFork("https://mainnet.base.org", 57_548_640);

        CoreVaultDeployer coreDeployer = new CoreVaultDeployer();
        AutoVaultDeployer autoDeployer = new AutoVaultDeployer();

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
                coreDeployer: address(coreDeployer),
                autoDeployer: address(autoDeployer),
                flagshipPoolEthUsdc: BaseAddresses.POOL_WETH_USDC_CL100,
                flagshipPoolBtcUsdc: BaseAddresses.POOL_USDC_CBBTC_CL100,
                flagshipPoolEthBtc: BaseAddresses.POOL_WETH_CBBTC_CL10,
                feeds: BaseAddresses.canonicalFeedsArray()
            })
        );

        router = new VaultRouter(address(factory), BaseAddresses.WETH, BaseAddresses.PERMIT2);
        lens = new VaultLens();

        // Deploy 3 Flagships + AERO/USDC Vault
        (ethUsdcCore, ethUsdcAuto) = factory.createVault(
            BaseAddresses.POOL_WETH_USDC_CL100, BaseAddresses.flagshipEthUsdcParams(), "AeroALM ETH/USDC", "almETH-USDC"
        );
        (btcUsdcCore, btcUsdcAuto) = factory.createVault(
            BaseAddresses.POOL_USDC_CBBTC_CL100, BaseAddresses.flagshipBtcUsdcParams(), "AeroALM BTC/USDC", "almBTC-USDC"
        );
        (ethBtcCore, ethBtcAuto) = factory.createVault(
            BaseAddresses.POOL_WETH_CBBTC_CL10, BaseAddresses.flagshipEthBtcParams(), "AeroALM ETH/BTC", "almETH-BTC"
        );
        (aeroUsdcCore, aeroUsdcAuto) = factory.createVault(
            BaseAddresses.POOL_AERO_USDC_CL100, BaseAddresses.flagshipEthUsdcParams(), "AeroALM AERO/USDC", "almAERO-USDC"
        );

        // Fund test actors
        vm.deal(alice, 100 ether);
        vm.deal(bob, 100 ether);
        vm.deal(whale, 1_000 ether);

        deal(BaseAddresses.WETH, alice, 50 ether);
        deal(BaseAddresses.USDC, alice, 200_000e6);
        deal(BaseAddresses.CBBTC, alice, 5e8);
        deal(BaseAddresses.AERO, alice, 50_000e18);

        deal(BaseAddresses.WETH, bob, 50 ether);
        deal(BaseAddresses.USDC, bob, 200_000e6);
        deal(BaseAddresses.AERO, bob, 10_000e18);

        deal(BaseAddresses.WETH, whale, 500 ether);
        deal(BaseAddresses.USDC, whale, 2_000_000e6);

        // Settle 30m TWAP window at forked block's spot price so intraday candles don't trip SPOT_TWAP_DEVIATION
        vm.warp(block.timestamp + 1801);
        _refreshChainlinkFeeds();
    }

    function _refreshChainlinkFeeds() internal {
        _refreshSingleFeed(BaseAddresses.FEED_ETH_USD);
        _refreshSingleFeed(BaseAddresses.FEED_CBBTC_USD);
        _refreshSingleFeed(BaseAddresses.FEED_USDC_USD);
        _refreshSingleFeed(BaseAddresses.FEED_AERO_USD);
        // Keep sequencer up (answer = 0, startedAt = 7 days ago)
        vm.mockCall(
            BaseAddresses.SEQ_UPTIME_FEED,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(0), block.timestamp - 7 days, block.timestamp, uint80(1))
        );
    }

    function _refreshSingleFeed(address feed) internal {
        (uint80 rId, int256 ans, uint256 sAt,, uint80 ansInR) = IAggregatorV3(feed).latestRoundData();
        vm.mockCall(
            feed,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(rId, ans, sAt, block.timestamp, ansInR)
        );
    }

    function _seedEthUsdcByAlice() internal {
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), type(uint256).max);
        IERC20(BaseAddresses.USDC).approve(address(router), type(uint256).max);
        router.depositDual(ethUsdcCore, false, 2 ether, 8_000e6, 1, alice);
        vm.stopPrank();
    }

    function test_FlagshipRegistryAndLowDecimalDeadLiq() public {
        assertEq(factory.allVaultsLength(), 4);
        assertTrue(factory.getVaultRecord(0).isFlagship);
        assertTrue(factory.getVaultRecord(1).isFlagship);
        assertTrue(factory.getVaultRecord(2).isFlagship);
        assertFalse(factory.getVaultRecord(3).isFlagship);

        // Seed low-decimal USDC (6) / cbBTC (8) vault and verify deadLiquidity raw token floor >= 1000
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), type(uint256).max);
        IERC20(BaseAddresses.CBBTC).approve(address(router), type(uint256).max);
        (uint256 shares,,) = router.depositDual(btcUsdcCore, false, 25_000e6, 0.5e8, 1, alice);
        vm.stopPrank();

        assertGt(shares, 0);
        PositionState memory pos = ICoreVault(btcUsdcCore).getPositionState();
        (uint160 sqrtP,,,,,) = ICLPool(BaseAddresses.POOL_USDC_CBBTC_CL100).slot0();
        (uint256 d0, uint256 d1) =
            StrategyMathLib.getAmountsForLiquidity(sqrtP, pos.baseLower, pos.baseUpper, pos.deadLiquidity, false);
        assertGe(d0 + d1, 1000, "Low-decimal deadLiquidity must lock >= 1000 raw units");
        assertEq(ICoreVault(btcUsdcCore).pendingAero(0x000000000000000000000000000000000000dEaD), 0);
    }

    function test_SingleTokenZapETHZapAndZeroCustody() public {
        _seedEthUsdcByAlice();

        // Single-token USDC zap (Auto-Compound: OFF)
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(router), 5_000e6);
        uint256 coreShares = router.zapInSingleToken(ethUsdcCore, false, BaseAddresses.USDC, 5_000e6, 50, 1, bob);
        assertGt(coreShares, 0);
        assertEq(ICoreVault(ethUsdcCore).balanceOf(bob), coreShares);

        // Native ETH zap (Auto-Compound: ON)
        uint256 autoShares = router.zapInETH{value: 1 ether}(ethUsdcCore, true, 50, 1, bob);
        assertGt(autoShares, 0);
        assertEq(IAutoCompoundVault(ethUsdcAuto).balanceOf(bob), autoShares);
        vm.stopPrank();

        // INV-09: Zero residual router custody
        assertEq(IERC20(BaseAddresses.USDC).balanceOf(address(router)), 0);
        assertEq(IERC20(BaseAddresses.WETH).balanceOf(address(router)), 0);
        assertEq(address(router).balance, 0);

        // Staging consolidation after minStakeBlocks + 30m (P5-M01: moves 99.6% into mainTokenId, retains 0.40% buffer)
        PositionState memory posBefore = ICoreVault(ethUsdcCore).getPositionState();
        assertGt(posBefore.stagingTokenId, 0);
        (,, uint128 liqMainBefore, uint128 liqStgBefore,,) = ICoreVault(ethUsdcCore).totalBuckets();

        vm.roll(block.number + 20_000);
        vm.warp(block.timestamp + 2_000);
        _refreshChainlinkFeeds();

        ICoreVault(ethUsdcCore).consolidateStaging();
        (,, uint128 liqMainAfter, uint128 liqStgAfter,,) = ICoreVault(ethUsdcCore).totalBuckets();
        assertGt(liqMainAfter, liqMainBefore, "Consolidation must move staging liquidity into mainTokenId");
        assertLt(liqStgAfter, liqStgBefore, "Staging liquidity must drop to <= 0.40% buffer");
        assertLe(liqStgAfter, (liqMainAfter + liqStgAfter) / 200, "Staging buffer capped at 0.40%");
    }

    function test_AeroAccrualWhaleNonDilutionAndToggle() public {
        _seedEthUsdcByAlice();

        // Advance past minStakeBlocks so gauge emissions mature
        vm.roll(block.number + 20_000);
        vm.warp(block.timestamp + 6 hours);
        _refreshChainlinkFeeds();

        uint256 alicePendingBefore = ICoreVault(ethUsdcCore).pendingAero(alice);
        assertGt(alicePendingBefore, 0, "Alice should accrue real gauge AERO");

        // Whale deposits 20x TVL -> must NOT dilute Alice's already-earned AERO (INV-02)
        vm.startPrank(whale);
        IERC20(BaseAddresses.WETH).approve(address(router), type(uint256).max);
        IERC20(BaseAddresses.USDC).approve(address(router), type(uint256).max);
        router.depositDual(ethUsdcCore, false, 40 ether, 160_000e6, 1, whale);
        vm.stopPrank();

        uint256 alicePendingAfter = ICoreVault(ethUsdcCore).pendingAero(alice);
        assertApproxEqAbs(alicePendingAfter, alicePendingBefore, 1e12, "Zero whale dilution on pre-accrued AERO");
        assertEq(ICoreVault(ethUsdcCore).pendingAero(whale), 0, "Whale starts with 0 past AERO");

        // 1-Click Toggle ON -> OFF preserves Alice's pre-toggle AERO
        vm.startPrank(alice);
        uint256 aliceCoreBal = ICoreVault(ethUsdcCore).balanceOf(alice);
        ICoreVault(ethUsdcCore).approve(address(router), aliceCoreBal);
        uint256 acShares = router.toggleAutoCompound(ethUsdcCore, true, aliceCoreBal, alice);
        assertGt(acShares, 0);

        uint256 claimed = ICoreVault(ethUsdcCore).claimRewards(alice);
        assertApproxEqAbs(claimed, alicePendingAfter, 1e12, "Pre-toggle AERO claimed cleanly");

        IAutoCompoundVault(ethUsdcAuto).approve(address(router), acShares);
        uint256 unwrappedCore = router.toggleAutoCompound(ethUsdcCore, false, acShares, alice);
        assertGt(unwrappedCore, 0);
        vm.stopPrank();
    }

    function test_AeroPairedPoolIsolation_INV07() public {
        // AERO is token0 on POOL_AERO_USDC_CL100
        assertEq(ICoreVault(aeroUsdcCore).TOKEN0(), BaseAddresses.AERO);

        vm.startPrank(alice);
        IERC20(BaseAddresses.AERO).approve(address(router), type(uint256).max);
        IERC20(BaseAddresses.USDC).approve(address(router), type(uint256).max);
        router.depositDual(aeroUsdcCore, false, 5_000e18, 5_000e6, 1, alice);
        vm.stopPrank();

        // Donate 100 AERO directly to CoreVault -> must NOT corrupt idle0 or accountedAeroBal
        deal(BaseAddresses.AERO, aeroUsdcCore, IERC20(BaseAddresses.AERO).balanceOf(aeroUsdcCore) + 100e18);

        vm.roll(block.number + 20_000);
        vm.warp(block.timestamp + 4 hours);
        _refreshChainlinkFeeds();

        vm.prank(alice);
        uint256 claimed = ICoreVault(aeroUsdcCore).claimRewards(alice);
        assertGt(claimed, 0);

        PositionState memory pos = ICoreVault(aeroUsdcCore).getPositionState();
        AeroStreamState memory st = ICoreVault(aeroUsdcCore).getAeroStreamState();
        assertGe(
            IERC20(BaseAddresses.AERO).balanceOf(aeroUsdcCore),
            uint256(pos.idle0) + uint256(st.accountedAeroBal),
            "INV-07: physical AERO balance covers isolated idle0 + accountedAeroBal"
        );
    }

    function test_AutoCompoundSelfHarvestAndValueWeightedUnlock() public {
        // Alice deposits into AutoCompoundVault (ON)
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(router), type(uint256).max);
        IERC20(BaseAddresses.USDC).approve(address(router), type(uint256).max);
        router.depositDual(ethUsdcCore, true, 4 ether, 16_000e6, 1, alice);
        vm.stopPrank();

        vm.roll(block.number + 20_000);
        vm.warp(block.timestamp + 8 hours);
        _refreshChainlinkFeeds();

        // Add 50 AERO to gauge emissions so initial harvest is sizeable relative to 0.002 AERO dust test
        deal(BaseAddresses.AERO, ethUsdcAuto, 50e18);

        uint256 harvestable = IAutoCompoundVault(ethUsdcAuto).harvestableAero();
        assertGt(harvestable, 50e18);

        uint256 assetsBefore = IAutoCompoundVault(ethUsdcAuto).totalAssets();
        (uint256 aeroSpent, uint256 coreAdded) = IAutoCompoundVault(ethUsdcAuto).harvestAero(address(0), "");
        assertGt(aeroSpent, 50e18);
        assertGt(coreAdded, 0);

        // INV-08: Same-block totalAssets does NOT jump (anti-sandwich)
        uint256 assetsSameBlock = IAutoCompoundVault(ethUsdcAuto).totalAssets();
        assertEq(assetsSameBlock, assetsBefore, "INV-08: 0 same-block share-price jump");

        // Advance 3h (50% unlocked)
        vm.warp(block.timestamp + 3 hours);
        _refreshChainlinkFeeds();
        uint256 assetsHalf = IAutoCompoundVault(ethUsdcAuto).totalAssets();
        assertApproxEqAbs(assetsHalf, assetsBefore + (coreAdded / 2), 2);

        // Harvest the 3h of newly accrued gauge emissions first, then test a pure 0.002 AERO dust harvest 1s later!
        IAutoCompoundVault(ethUsdcAuto).harvestAero(address(0), "");
        vm.warp(block.timestamp + 1);
        _refreshChainlinkFeeds();

        deal(BaseAddresses.AERO, ethUsdcAuto, 2e15);
        uint40 finishBeforeDust = IAutoCompoundVault(ethUsdcAuto).unlockFinish();
        IAutoCompoundVault(ethUsdcAuto).harvestAero(address(0), "");
        uint40 finishAfterDust = IAutoCompoundVault(ethUsdcAuto).unlockFinish();
        assertLt(finishAfterDust - finishBeforeDust, 60, "Dust harvest cannot freeze large profit for 6h");

        // Advance past unlockFinish -> 100% unlocked
        vm.warp(finishAfterDust + 1);
        assertEq(IAutoCompoundVault(ethUsdcAuto).lockedProfitShares(), 0);
        assertGt(IAutoCompoundVault(ethUsdcAuto).totalAssets(), assetsBefore + coreAdded);
    }

    function test_AlwaysOpenWithdrawalsInsideLockupAndOracleOutage() public {
        // 1. Sole LP exits inside minStakeBlocks -> 0 penalty!
        _seedEthUsdcByAlice();
        vm.roll(block.number + 10);
        vm.warp(block.timestamp + 20);
        _refreshChainlinkFeeds();

        (bool locked,) = ICoreVault(ethUsdcCore).isLockupActive();
        assertTrue(locked);

        vm.startPrank(alice);
        uint256 halfAlice = ICoreVault(ethUsdcCore).balanceOf(alice) / 2;
        ICoreVault(ethUsdcCore).approve(address(router), halfAlice);
        uint256 ethBefore = alice.balance;
        (uint256 out0, uint256 out1) =
            router.withdrawToTokens(ethUsdcCore, false, halfAlice, 0, 0, true, false, alice);
        assertGt(out0 + out1, 0);
        assertGt(alice.balance, ethBefore, "Native ETH unwrapped cleanly");
        vm.stopPrank();

        // 2. Multi-LP early exit during simulated Sequencer/Chainlink outage -> non-reverting TWAP fallback!
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(router), type(uint256).max);
        IERC20(BaseAddresses.USDC).approve(address(router), type(uint256).max);
        router.depositDual(ethUsdcCore, false, 1 ether, 4_000e6, 1, bob);
        vm.stopPrank();

        vm.roll(block.number + 20);
        vm.warp(block.timestamp + 40);
        // Simulate Sequencer DOWN (answer = 1) -> withdraw() MUST STILL SUCCEED (INV-04)!
        vm.mockCall(
            BaseAddresses.SEQ_UPTIME_FEED,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(1), block.timestamp, block.timestamp, uint80(1))
        );

        vm.startPrank(alice);
        uint256 remAlice = ICoreVault(ethUsdcCore).balanceOf(alice);
        (uint256 w0, uint256 w1) = ICoreVault(ethUsdcCore).withdraw(remAlice / 2, 0, 0, alice, false);
        assertGt(w0 + w1, 0, "INV-04: Withdraw succeeded despite Sequencer outage");
        vm.stopPrank();
    }

    function test_OutOfRangeRebalanceAndLensSummaries() public {
        _seedEthUsdcByAlice();

        PositionState memory posInit = ICoreVault(ethUsdcCore).getPositionState();

        // Push pool price above baseUpper via real swap on WETH/USDC CL100
        PoolMover mover = new PoolMover();
        deal(BaseAddresses.WETH, address(mover), 50_000 ether);
        deal(BaseAddresses.USDC, address(mover), 150_000_000e6);

        // Determine which swap direction raises tick above baseUpper
        // In WETH (0x4200...) / USDC (0x8335...), token0 = WETH, token1 = USDC.
        // zeroForOne = false (buying WETH with USDC) increases sqrtPriceX96 and tick!
        while (true) {
            (, int24 tickNow,,,,) = ICLPool(BaseAddresses.POOL_WETH_USDC_CL100).slot0();
            if (tickNow > posInit.baseUpper + 260) break;
            mover.movePool(BaseAddresses.POOL_WETH_USDC_CL100, false, 2_000_000e6);
        }

        ICoreVault(ethUsdcCore).pokeOutOfRange();

        // Advance past minStakeBlocks + 30m TWAP window + 15m auction
        vm.roll(block.number + 20_000);
        vm.warp(block.timestamp + 2_400);

        // Sync Chainlink ETH/USD feed to the new post-move spot price so Tier-1 cross-check passes
        (uint160 newSqrtP, int24 newSpotTick,,,,) = ICLPool(BaseAddresses.POOL_WETH_USDC_CL100).slot0();
        // 1 WETH (1e18) in USDC (1e6) -> Chainlink ETH/USD has 8 decimals (1e2 * USDC raw)
        uint256 usdcPerEth = StrategyMathLib.quote0To1(1e18, newSqrtP);
        int256 syncedEthUsd8 = int256(usdcPerEth * 100);
        vm.mockCall(
            BaseAddresses.FEED_ETH_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(2), syncedEthUsd8, block.timestamp, block.timestamp, uint80(2))
        );
        _refreshSingleFeed(BaseAddresses.FEED_USDC_USD);
        _refreshSingleFeed(BaseAddresses.FEED_CBBTC_USD);
        _refreshSingleFeed(BaseAddresses.FEED_AERO_USD);
        vm.mockCall(
            BaseAddresses.SEQ_UPTIME_FEED,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(0), block.timestamp - 7 days, block.timestamp, uint80(1))
        );

        // Do a tiny 1-wei swap to write a fresh observation at current timestamp
        mover.movePool(BaseAddresses.POOL_WETH_USDC_CL100, false, 100);

        // v3 Velocity-Gated 6h Crash-Delay: +3.8% spike within 4h MUST block immediate rebalance!
        (bool readyEarly, string memory reasonEarly) = ICoreVault(ethUsdcCore).canRebalance();
        assertFalse(readyEarly, "v3 crash delay should hold during fast >3% spike");
        assertEq(keccak256(bytes(reasonEarly)), keccak256(bytes("CRASH_DELAY_ACTIVE")));

        // Advance past 4h velocity window so market stabilizes (4h move drops below 3%)
        vm.roll(block.number + 8_000);
        vm.warp(block.timestamp + 14_500);
        vm.mockCall(
            BaseAddresses.FEED_ETH_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(3), syncedEthUsd8, block.timestamp, block.timestamp, uint80(3))
        );
        _refreshSingleFeed(BaseAddresses.FEED_USDC_USD);
        _refreshSingleFeed(BaseAddresses.FEED_CBBTC_USD);
        _refreshSingleFeed(BaseAddresses.FEED_AERO_USD);
        vm.mockCall(
            BaseAddresses.SEQ_UPTIME_FEED,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(0), block.timestamp - 7 days, block.timestamp, uint80(1))
        );
        mover.movePool(BaseAddresses.POOL_WETH_USDC_CL100, false, 100);

        (bool ready, string memory reason) = ICoreVault(ethUsdcCore).canRebalance();
        assertTrue(ready, reason);

        // v3 Post-Unlock 0-bps Auction: starts at 0 bps on unlock, then ramps linearly over 900s
        (uint16 slipBeforePoke,) = ICoreVault(ethUsdcCore).currentAuctionSlippageBps();
        assertEq(slipBeforePoke, 0, "v3 auction must start at 0 bps before start");
        ICoreVault(ethUsdcCore).pokeOutOfRange();
        vm.roll(block.number + 450);
        vm.warp(block.timestamp + 900);
        vm.mockCall(
            BaseAddresses.FEED_ETH_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(4), syncedEthUsd8, block.timestamp, block.timestamp, uint80(4))
        );
        _refreshSingleFeed(BaseAddresses.FEED_USDC_USD);
        _refreshSingleFeed(BaseAddresses.FEED_CBBTC_USD);
        _refreshSingleFeed(BaseAddresses.FEED_AERO_USD);
        vm.mockCall(
            BaseAddresses.SEQ_UPTIME_FEED,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(0), block.timestamp - 7 days, block.timestamp, uint80(1))
        );
        mover.movePool(BaseAddresses.POOL_WETH_USDC_CL100, false, 100);

        (int24 newLower, int24 newUpper, uint128 newLiq) = ICoreVault(ethUsdcCore).rebalance(address(0), "");
        assertGt(newLiq, 0);
        assertLt(newLower, newSpotTick);
        assertGt(newUpper, newSpotTick);

        // Verify 1-call VaultLens summary aggregation
        VaultLens.VaultSummary[] memory summaries = lens.getAllVaultSummaries(address(factory), alice);
        assertEq(summaries.length, 4);
        assertGt(summaries[0].tvlUsdX18, 0);
        assertGt(summaries[0].price0UsdX18, 0);
        assertGt(summaries[0].userPositionUsdX18, 0);
        assertTrue(summaries[0].inRange);
    }

    function test_RebalanceViaExternalSolverCallback() public {
        _seedEthUsdcByAlice();
        PositionState memory posInit = ICoreVault(ethUsdcCore).getPositionState();

        PoolMover mover = new PoolMover();
        deal(BaseAddresses.USDC, address(mover), 150_000_000e6);
        while (true) {
            (, int24 tickNow,,,,) = ICLPool(BaseAddresses.POOL_WETH_USDC_CL100).slot0();
            if (tickNow > posInit.baseUpper + 80) break;
            mover.movePool(BaseAddresses.POOL_WETH_USDC_CL100, false, 2_000_000e6);
        }

        // Advance past 4h velocity window so v3 crash-delay clears cleanly for solver rebalance test
        vm.roll(block.number + 28_000);
        vm.warp(block.timestamp + 16_900);

        (uint160 newSqrtP,,,,,) = ICLPool(BaseAddresses.POOL_WETH_USDC_CL100).slot0();
        uint256 usdcPerEth = StrategyMathLib.quote0To1(1e18, newSqrtP);
        vm.mockCall(
            BaseAddresses.FEED_ETH_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(2), int256(usdcPerEth * 100), block.timestamp, block.timestamp, uint80(2))
        );
        _refreshSingleFeed(BaseAddresses.FEED_USDC_USD);
        _refreshSingleFeed(BaseAddresses.FEED_AERO_USD);
        vm.mockCall(
            BaseAddresses.SEQ_UPTIME_FEED,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(0), block.timestamp - 7 days, block.timestamp, uint80(1))
        );
        mover.movePool(BaseAddresses.POOL_WETH_USDC_CL100, false, 100);

        MockRebalanceSolver solver = new MockRebalanceSolver();
        deal(BaseAddresses.WETH, address(solver), 20 ether);
        deal(BaseAddresses.USDC, address(solver), 100_000e6);

        // H-1 Security Regression: malicious solver that manipulates postSwapTick > maxDeviationTicks MUST revert!
        EvilSandwichSolver evil = new EvilSandwichSolver(BaseAddresses.POOL_WETH_USDC_CL100, mover);
        deal(BaseAddresses.WETH, address(evil), 20 ether);
        deal(BaseAddresses.USDC, address(evil), 100_000e6);
        vm.expectRevert();
        ICoreVault(ethUsdcCore).rebalance(address(evil), "");

        // Honest solver succeeds cleanly
        (int24 newLower, int24 newUpper, uint128 newLiq) = ICoreVault(ethUsdcCore).rebalance(address(solver), "");
        assertGt(newLiq, 0);
        assertLt(newLower, newUpper);
    }
}

contract EvilSandwichSolver is IVaultRebalanceCallback {
    address public immutable pool;
    PoolMover public immutable mover;

    constructor(address _pool, PoolMover _mover) {
        pool = _pool;
        mover = _mover;
    }

    function onVaultRebalanceCallback(
        address,
        address tokenOut,
        uint256,
        uint256 minAmountOut,
        bytes calldata
    ) external override {
        IERC20(tokenOut).transfer(msg.sender, minAmountOut + 1);
        // Attempt H-1 exploit: push spot tick near range boundary (~200 ticks) right before vault mints!
        (, int24 startTick,,,,) = ICLPool(pool).slot0();
        while (true) {
            (, int24 t,,,,) = ICLPool(pool).slot0();
            if (t > startTick + 120) break;
            mover.movePool(pool, false, 2_500_000e6);
        }
    }
}
