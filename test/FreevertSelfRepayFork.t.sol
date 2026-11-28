// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {FeedConfig, ICoreVault} from "../src/interfaces/IAeroALM.sol";
import {ICLPool, ICLSwapCallback} from "../src/interfaces/IAeroCL.sol";
import {IAggregatorV3} from "../src/interfaces/IExternalInfra.sol";
import {BaseAddresses} from "../src/BaseAddresses.sol";
import {
    Id,
    IMetaMorpho,
    IMetaMorphoFactory,
    IMorpho,
    IOracle,
    MarketParams,
    MorphoBaseAddresses,
    Position
} from "../src/lending/IMorphoBlue.sol";
import {FreevertMetaOracle} from "../src/lending/FreevertMetaOracle.sol";
import {SelfRepayMathLib} from "../src/lending/SelfRepayMathLib.sol";
import {FreevertSelfRepayController, IFreevertMetaVault} from "../src/lending/FreevertSelfRepayController.sol";

/// @dev Minimal helper to push a live CL pool's spot tick on fork to verify flash-swap immunity.
contract SelfRepayPoolPusher is ICLSwapCallback {
    function pushSpot(address pool, bool zeroForOne, uint256 amountIn) external {
        address tokenIn = zeroForOne ? ICLPool(pool).token0() : ICLPool(pool).token1();
        IERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn);
        uint160 limit = zeroForOne ? 4295128740 : 1461446703485210103287273052203988822378723970341;
        ICLPool(pool).swap(address(this), zeroForOne, int256(amountIn), limit, abi.encode(pool));
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external override {
        address pool = abi.decode(data, (address));
        require(msg.sender == pool, "ONLY_POOL");
        if (amount0Delta > 0) IERC20(ICLPool(pool).token0()).transfer(pool, uint256(amount0Delta));
        if (amount1Delta > 0) IERC20(ICLPool(pool).token1()).transfer(pool, uint256(amount1Delta));
    }
}

/// @dev Mock Chainlink aggregator for price-move & staleness tests without mutating live Base contracts.
contract MockChainlinkFeed {
    int256 public answer;
    uint256 public updatedAt;
    uint8 public immutable decimals;

    constructor(int256 ans_, uint8 dec_) {
        answer = ans_;
        decimals = dec_;
        updatedAt = block.timestamp;
    }

    function setAnswer(int256 ans_) external {
        answer = ans_;
        updatedAt = block.timestamp;
    }

    function setUpdatedAt(uint256 ts_) external {
        updatedAt = ts_;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, updatedAt, updatedAt, 1);
    }
}

/// @title FreevertSelfRepayForkTest
/// @notice End-to-end Base Mainnet fork verification against LIVE Morpho Blue + LIVE Freevert v3 Meta-Vaults.
contract FreevertSelfRepayForkTest is Test {
    // Live deployed Freevert v3 Base Mainnet Meta-Vaults (deployments/base-mainnet-v3-8453.json)
    address internal constant LIVE_USDC_META = 0xdd767c01Af81e8c7ebB0b54694a0b7828AF65563;
    address internal constant LIVE_ETHBTC_META = 0x772253108aAEF02e40fbC5fB099aE327F2c896dE;

    IMorpho internal constant MORPHO = IMorpho(MorphoBaseAddresses.MORPHO_BLUE);
    IMetaMorphoFactory internal constant MM_FACTORY = IMetaMorphoFactory(MorphoBaseAddresses.META_MORPHO_FACTORY);

    FreevertMetaOracle internal oracleUsdcMeta;
    FreevertMetaOracle internal oracleEthBtcUsdc;
    FreevertMetaOracle internal oracleEthBtcWeth;
    FreevertSelfRepayController internal controller;
    IMetaMorpho internal curatorVaultUsdc;

    Id internal mIdUsdcMeta;
    Id internal mIdEthBtcUsdc;
    Id internal mIdEthBtcWeth;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal lender = makeAddr("lender");
    address internal keeper = makeAddr("keeper");
    address internal liquidator = makeAddr("liquidator");

    function setUp() public {
        string memory rpc = vm.envOr("BASE_FORK_RPC_URL", string("https://base-rpc.publicnode.com"));
        // Pin deterministic recent Base Mainnet block so Foundry caches RPC storage across all fork tests
        vm.createSelectFork(rpc, 62_640_191);

        // Advance past any live 70-block Aero stake lockup while keeping live Chainlink feeds fresh (~150s << 4500s)
        vm.roll(block.number + 75);
        vm.warp(block.timestamp + 150);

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

        oracleUsdcMeta = new FreevertMetaOracle(
            LIVE_USDC_META, BaseAddresses.USDC, usdcFeed, BaseAddresses.SEQ_UPTIME_FEED, 100
        );
        oracleEthBtcUsdc = new FreevertMetaOracle(
            LIVE_ETHBTC_META, BaseAddresses.USDC, usdcFeed, BaseAddresses.SEQ_UPTIME_FEED, 100
        );
        oracleEthBtcWeth = new FreevertMetaOracle(
            LIVE_ETHBTC_META, BaseAddresses.WETH, ethFeed, BaseAddresses.SEQ_UPTIME_FEED, 100
        );

        controller = new FreevertSelfRepayController(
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

        mIdUsdcMeta = controller.MARKET_ID_USDC_META();
        mIdEthBtcUsdc = controller.MARKET_ID_ETHBTC_USDC();
        mIdEthBtcWeth = controller.MARKET_ID_ETHBTC_WETH();

        // Create all 3 permissionless Morpho Blue markets on live Base Morpho Blue
        MORPHO.createMarket(controller.marketParamsOf(mIdUsdcMeta));
        MORPHO.createMarket(controller.marketParamsOf(mIdEthBtcUsdc));
        MORPHO.createMarket(controller.marketParamsOf(mIdEthBtcWeth));

        // Seed live Morpho Blue liquidity directly across all 3 markets (real-time timestamp, zero mocked feeds!)
        vm.startPrank(lender);
        MarketParams memory mpUsdc = controller.marketParamsOf(mIdUsdcMeta);
        MarketParams memory mpEthBtcUsdc = controller.marketParamsOf(mIdEthBtcUsdc);
        deal(BaseAddresses.USDC, lender, 600_000e6);
        IERC20(BaseAddresses.USDC).approve(address(MORPHO), 600_000e6);
        MORPHO.supply(mpUsdc, 300_000e6, 0, lender, "");
        MORPHO.supply(mpEthBtcUsdc, 250_000e6, 0, lender, "");

        deal(BaseAddresses.WETH, lender, 250e18);
        IERC20(BaseAddresses.WETH).approve(address(MORPHO), 250e18);
        MORPHO.supply(controller.marketParamsOf(mIdEthBtcWeth), 200e18, 0, lender, "");
        vm.stopPrank();
    }

    function _defaultTurboConfig() internal pure returns (SelfRepayMathLib.UserConfigInput memory) {
        return SelfRepayMathLib.UserConfigInput({
            mode: SelfRepayMathLib.RepayMode.TURBO_YIELD_SWEEP,
            allowNegativeNetSweep: false,
            maxWeeklyTrimBps: 250, // 2.5%/week
            preLiqTriggerLtvBps: 6800,
            preLiqTargetLtvBps: 6000,
            preLiqBonusBps: 75, // 0.75%
            maxRepaySlippageBps: 150, // 1.5%
            minRepayInterval: 86_400, // 1 day
            principalFloorLoanAssets: 0
        });
    }

    function _defaultPrincipalProtectedConfig()
        internal
        pure
        returns (SelfRepayMathLib.UserConfigInput memory)
    {
        return SelfRepayMathLib.UserConfigInput({
            mode: SelfRepayMathLib.RepayMode.PRINCIPAL_PROTECTED,
            allowNegativeNetSweep: false,
            maxWeeklyTrimBps: 0,
            preLiqTriggerLtvBps: 6800,
            preLiqTargetLtvBps: 6000,
            preLiqBonusBps: 75,
            maxRepaySlippageBps: 150,
            minRepayInterval: 3_600,
            principalFloorLoanAssets: 0
        });
    }

    function _refreshAllFeeds() internal {
        // Keep Chainlink feeds fresh across time-warp tests by mocking updatedAt on canonical feeds
        _mockFreshFeed(BaseAddresses.FEED_USDC_USD);
        _mockFreshFeed(BaseAddresses.FEED_ETH_USD);
        _mockFreshFeed(BaseAddresses.FEED_CBBTC_USD);
        _mockFreshFeed(BaseAddresses.FEED_AERO_USD);
    }

    function _mockFreshFeed(address feed) internal {
        (uint80 rid, int256 ans, uint256 startedAt,, uint80 air) = IAggregatorV3(feed).latestRoundData();
        vm.mockCall(
            feed,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(rid, ans, startedAt, block.timestamp, air)
        );
    }

    /*//////////////////////////////////////////////////////////////
                1. ORACLE ACCURACY & FLASH-LOAN IMMUNITY
    //////////////////////////////////////////////////////////////*/

    function test_OraclePricesAccurateAcrossAll3Markets() public view {
        (uint256 pUsdcCons, uint256 pUsdcRaw) = oracleUsdcMeta.prices();
        (uint256 pEbUsdcCons, uint256 pEbUsdcRaw) = oracleEthBtcUsdc.prices();
        (uint256 pEbWethCons, uint256 pEbWethRaw) = oracleEthBtcWeth.prices();

        // fvMETA-USDC share is ~$1 -> price in USDC (6 dec) scaled by 1e24 should sit around 0.90e24 .. 1.50e24
        assertGt(pUsdcCons, 0.85e24, "fvMETA-USDC price too low");
        assertLt(pUsdcCons, 1.50e24, "fvMETA-USDC price too high");
        assertApproxEqRel(pUsdcCons, Math.mulDiv(pUsdcRaw, 9900, 10_000), 1e14, "1% haircut mismatch");

        // fvMETA-ETHBTC share in USDC (~$1.00)
        assertGt(pEbUsdcCons, 0.80e24, "fvMETA-ETHBTC/USDC price too low");
        assertLt(pEbUsdcCons, 2.00e24, "fvMETA-ETHBTC/USDC price too high");
        assertApproxEqRel(pEbUsdcCons, Math.mulDiv(pEbUsdcRaw, 9900, 10_000), 1e14, "1% haircut mismatch");

        // fvMETA-ETHBTC share in WETH (18 dec): price = (shareUsd / ethUsd) * 1e36
        (, int256 ethAns,,,) = IAggregatorV3(BaseAddresses.FEED_ETH_USD).latestRoundData();
        uint256 ethUsdX18 = uint256(ethAns) * 1e10;
        (uint256 ebNavConsUsd,) = oracleEthBtcWeth.navPerShareUsdX18();
        uint256 expectedWethPrice = Math.mulDiv(ebNavConsUsd, 1e36, ethUsdX18);
        assertApproxEqRel(pEbWethCons, expectedWethPrice, 1e14, "WETH oracle scaling mismatch");
        assertApproxEqRel(pEbWethCons, Math.mulDiv(pEbWethRaw, 9900, 10_000), 1e14, "WETH haircut mismatch");
    }

    function test_OracleFlashSwapImmunityAndSecurityChecks() public {
        uint256 priceBefore = oracleUsdcMeta.price();

        // Push underlying active CL pool spot price massively with a flash-swap style trade
        (bool ok, bytes memory ret) = LIVE_USDC_META.staticcall(abi.encodeWithSignature("activeCoreVault()"));
        require(ok);
        address activeCore = abi.decode(ret, (address));
        address pool = ICoreVault(activeCore).POOL();
        (, int24 tickBefore,,,,) = ICLPool(pool).slot0();

        SelfRepayPoolPusher pusher = new SelfRepayPoolPusher();
        address token1 = ICLPool(pool).token1();
        deal(token1, address(this), 2_000_000e6);
        IERC20(token1).approve(address(pusher), 2_000_000e6);
        pusher.pushSpot(pool, false, 1_500_000e6);

        (, int24 tickAfter,,,,) = ICLPool(pool).slot0();
        assertTrue(tickAfter != tickBefore, "pool spot tick should have moved");

        // Oracle price MUST change by literally 0 wei (100% Chainlink-anchored, ZERO pool.slot0() dependence!)
        uint256 priceAfter = oracleUsdcMeta.price();
        assertEq(priceAfter, priceBefore, "ORACLE MUST BE 100% IMMUNE TO SPOT MANIPULATION");

        // Read-only reentrancy lock check: if core.isLocked() == true -> MUST revert CoreVaultLocked
        vm.mockCall(activeCore, abi.encodeWithSelector(ICoreVault.isLocked.selector), abi.encode(true));
        vm.expectRevert(FreevertMetaOracle.CoreVaultLocked.selector);
        oracleUsdcMeta.price();
        vm.clearMockedCalls();

        // Sequencer down check -> MUST revert
        vm.mockCall(
            BaseAddresses.SEQ_UPTIME_FEED,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(1), block.timestamp, block.timestamp, uint80(1))
        );
        vm.expectRevert();
        oracleUsdcMeta.price();
        vm.clearMockedCalls();

        // Stale Chainlink loan feed -> MUST revert
        vm.mockCall(
            BaseAddresses.FEED_USDC_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(1e8), block.timestamp - 200_000, block.timestamp - 200_000, uint80(1))
        );
        vm.expectRevert();
        oracleUsdcMeta.price();
        vm.clearMockedCalls();
    }

    /*//////////////////////////////////////////////////////////////
            2. 1-CLICK OPEN SELF-REPAYING LOANS (ALL 3 MARKETS)
    //////////////////////////////////////////////////////////////*/

    function test_OpenSelfRepayingLoan_All3Markets_AndRawMetaShares() public {
        // --- Market 1: fvMETA-USDC / USDC ---
        deal(BaseAddresses.USDC, alice, 25_000e6);
        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 25_000e6);

        uint256 shares1 = controller.openSelfRepayingLoan(
            mIdUsdcMeta, BaseAddresses.USDC, 20_000e6, 7_000e6, 1, _defaultTurboConfig()
        );
        assertGt(shares1, 0, "should mint fvMETA-USDC collateral");
        // Alice had $25k, deposited $20k (plus tiny <1000 wei rounding dust refunded), borrowed $7k -> ~$12k
        assertApproxEqAbs(IERC20(BaseAddresses.USDC).balanceOf(alice), 12_000e6, 1_000, "alice should receive $7k real USDC");

        SelfRepayMathLib.PositionView memory v1 = controller.getPositionView(mIdUsdcMeta, alice);
        assertEq(v1.collateralShares, shares1);
        assertApproxEqAbs(v1.debtAssets, 7_000e6, 2);
        assertGt(v1.ltvBps, 3400);
        assertLt(v1.ltvBps, 3700);
        assertTrue(v1.isAuthorized);
        assertEq(v1.lltvBps, 7700);
        assertEq(IERC20(BaseAddresses.USDC).balanceOf(address(controller)), 0, "zero controller USDC dust");
        assertEq(IERC20(LIVE_USDC_META).balanceOf(address(controller)), 0, "zero controller share dust");

        // --- Market 2: fvMETA-ETHBTC / USDC ---
        deal(BaseAddresses.USDC, alice, 20_000e6);
        IERC20(BaseAddresses.USDC).approve(address(controller), 20_000e6);
        uint256 shares2 = controller.openSelfRepayingLoan(
            mIdEthBtcUsdc, BaseAddresses.USDC, 20_000e6, 7_000e6, 1, _defaultPrincipalProtectedConfig()
        );
        assertGt(shares2, 0);
        assertApproxEqAbs(IERC20(BaseAddresses.USDC).balanceOf(alice), 7_000e6, 1_000);

        // --- Market 3: fvMETA-ETHBTC / WETH (Like-Kind Crash-Resistant Market, 86% LLTV!) ---
        deal(BaseAddresses.WETH, alice, 10e18);
        IERC20(BaseAddresses.WETH).approve(address(controller), 10e18);
        SelfRepayMathLib.UserConfigInput memory wethCfg = _defaultPrincipalProtectedConfig();
        wethCfg.preLiqTriggerLtvBps = 7800; // Valid up to 86% - 4% = 82%!
        wethCfg.preLiqTargetLtvBps = 6800;
        uint256 shares3 = controller.openSelfRepayingLoan(
            mIdEthBtcWeth, BaseAddresses.WETH, 10e18, 4e18, 1, wethCfg
        );
        assertGt(shares3, 0);
        assertApproxEqAbs(IERC20(BaseAddresses.WETH).balanceOf(alice), 4e18, 1e14, "alice receives 4 real WETH");
        SelfRepayMathLib.PositionView memory v3 = controller.getPositionView(mIdEthBtcWeth, alice);
        assertEq(v3.lltvBps, 8600);
        assertGt(v3.ltvBps, 3900);
        assertLt(v3.ltvBps, 4300);

        // --- Raw pre-existing fvMETA shares deposit ---
        deal(BaseAddresses.USDC, bob, 5_000e6);
        vm.stopPrank();

        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(LIVE_USDC_META, 5_000e6);
        uint256 bobMeta = IFreevertMetaVault(LIVE_USDC_META).depositUsdc(5_000e6, 1, bob);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(LIVE_USDC_META).approve(address(controller), bobMeta);
        uint256 sup = controller.openSelfRepayingLoan(
            mIdUsdcMeta, LIVE_USDC_META, bobMeta, 1_500e6, bobMeta, _defaultTurboConfig()
        );
        assertEq(sup, bobMeta);
        assertEq(IERC20(BaseAddresses.USDC).balanceOf(bob), 1_500e6);
        vm.stopPrank();
    }

    function test_OpenLoan_RevertsIfInitialLtvTooHigh() public {
        deal(BaseAddresses.USDC, alice, 10_000e6);
        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 10_000e6);

        // Max initial LTV on 77% LLTV market is 70% (`LLTV - 7%`); borrowing $7,200 on $10k (~73% LTV) MUST revert
        vm.expectRevert();
        controller.openSelfRepayingLoan(
            mIdUsdcMeta, BaseAddresses.USDC, 10_000e6, 7_200e6, 1, _defaultTurboConfig()
        );
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
            3. 1-CLICK ATOMIC 1.5x LEVERAGED YIELD LOOP (0% FLASH)
    //////////////////////////////////////////////////////////////*/

    function test_OpenLeveragedLoop_1_5x_UsdcAndLikeKindWeth() public {
        // 1.5x loop on fvMETA-USDC / USDC: $10,000 user USDC + $5,000 0%-fee flash = $15,000 collateral (~33.8% LTV)
        deal(BaseAddresses.USDC, alice, 10_000e6);
        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 10_000e6);

        uint256 loopShares = controller.openLeveragedLoop(
            mIdUsdcMeta, 10_000e6, 5_000e6, 1, _defaultTurboConfig()
        );
        assertGt(loopShares, 0);
        assertLt(IERC20(BaseAddresses.USDC).balanceOf(alice), 1_000, "only tiny MetaVault dust refunded to alice");
        assertEq(IERC20(BaseAddresses.USDC).balanceOf(address(controller)), 0, "zero controller USDC left");

        SelfRepayMathLib.PositionView memory v = controller.getPositionView(mIdUsdcMeta, alice);
        assertGt(v.collateralUsdX18, 14_500e18, "loop collateral should be ~$15k");
        assertApproxEqAbs(v.debtAssets, 5_000e6, 5);
        assertGt(v.ltvBps, 3200);
        assertLt(v.ltvBps, 3600);

        // 1.5x Like-Kind Loop on fvMETA-ETHBTC / WETH: 6 WETH equity + 3 WETH flash = 9 WETH collateral!
        deal(BaseAddresses.WETH, alice, 6e18);
        IERC20(BaseAddresses.WETH).approve(address(controller), 6e18);
        SelfRepayMathLib.UserConfigInput memory wethCfg = _defaultTurboConfig();
        wethCfg.preLiqTriggerLtvBps = 7800;
        wethCfg.preLiqTargetLtvBps = 6800;
        uint256 loopWethShares = controller.openLeveragedLoop(
            mIdEthBtcWeth, 6e18, 3e18, 1, wethCfg
        );
        assertGt(loopWethShares, 0);
        assertEq(IERC20(BaseAddresses.WETH).balanceOf(address(controller)), 0);
        SelfRepayMathLib.PositionView memory vw = controller.getPositionView(mIdEthBtcWeth, alice);
        assertApproxEqAbs(vw.debtAssets, 3e18, 5);
        assertLt(vw.ltvBps, 3600);
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
        4. PERMISSIONLESS AUTOMATED YIELD REPAYMENT (BOTH MODES)
    //////////////////////////////////////////////////////////////*/

    function test_RepayFromYield_TurboYieldSweep_AndAutoPause() public {
        deal(BaseAddresses.USDC, alice, 20_000e6);
        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 20_000e6);
        controller.openSelfRepayingLoan(
            mIdUsdcMeta, BaseAddresses.USDC, 20_000e6, 6_000e6, 1, _defaultTurboConfig()
        );
        vm.stopPrank();

        // Immediate call reverts INTERVAL_ACTIVE
        vm.prank(keeper);
        vm.expectRevert(
            abi.encodeWithSelector(FreevertSelfRepayController.RepayNotEligible.selector, bytes32("INTERVAL_ACTIVE"))
        );
        controller.repayFromYield(mIdUsdcMeta, alice, 0);

        // Warp 7 days + roll past Aero 70-block stake lockup & keep feeds fresh
        vm.warp(block.timestamp + 7 days);
        vm.roll(block.number + 100);
        _refreshAllFeeds();

        // First verify negative Net-of-LVR auto-pause when active Net APR <= 0
        vm.mockCall(
            LIVE_USDC_META,
            abi.encodeWithSelector(IFreevertMetaVault.quoteBestRotation.selector),
            abi.encode(false, uint8(4), int256(-250), int256(-250), "NEGATIVE_NET")
        );
        vm.prank(keeper);
        vm.expectRevert(
            abi.encodeWithSelector(
                FreevertSelfRepayController.RepayNotEligible.selector, bytes32("PAUSED_NEGATIVE_NET_APR")
            )
        );
        controller.repayFromYield(mIdUsdcMeta, alice, 0);

        // Now restore positive Net APR (+150% = 15_000 bps) -> permissionless keeper repays debt via 0%-fee flash loan!
        vm.mockCall(
            LIVE_USDC_META,
            abi.encodeWithSelector(IFreevertMetaVault.quoteBestRotation.selector),
            abi.encode(false, uint8(4), int256(15_000), int256(15_000), "ACTIVE_OK")
        );

        SelfRepayMathLib.PositionView memory beforeV = controller.getPositionView(mIdUsdcMeta, alice);
        assertTrue(beforeV.canRepayNow, "should be eligible after 7 days");
        assertGt(beforeV.repayableLoanAmount, 450e6, "should repay ~2.5% of $20k (~$500)");

        uint256 aliceUsdcBefore = IERC20(BaseAddresses.USDC).balanceOf(alice);
        vm.prank(keeper);
        (uint256 debtRepaid, uint256 sharesTrimmed) = controller.repayFromYield(mIdUsdcMeta, alice, 0);

        assertGt(debtRepaid, 450e6);
        assertGt(sharesTrimmed, 0);
        SelfRepayMathLib.PositionView memory afterV = controller.getPositionView(mIdUsdcMeta, alice);
        assertLt(afterV.debtAssets, beforeV.debtAssets - 450e6, "Morpho debt must drop");
        assertEq(afterV.config.cumulativeDebtRepaid, debtRepaid);
        assertGe(IERC20(BaseAddresses.USDC).balanceOf(alice), aliceUsdcBefore, "any surplus goes to alice");
        assertEq(IERC20(BaseAddresses.USDC).balanceOf(address(controller)), 0, "zero controller USDC left");
        assertEq(IERC20(LIVE_USDC_META).balanceOf(address(controller)), 0, "zero controller share left");
    }

    function test_RepayFromYield_PrincipalProtected_FloorAndFullPayoff() public {
        deal(BaseAddresses.USDC, alice, 25_000e6);
        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 25_000e6);
        controller.openSelfRepayingLoan(
            mIdUsdcMeta, BaseAddresses.USDC, 20_000e6, 500e6, 1, _defaultPrincipalProtectedConfig()
        );
        uint128 floorInitial = controller.getUserConfig(mIdUsdcMeta, alice).principalFloorLoanAssets;
        assertGt(floorInitial, 19_000e6);

        // Adding $5,000 more collateral MUST raise principalFloorLoanAssets so top-up isn't falsely trimmed as yield!
        controller.openSelfRepayingLoan(
            mIdUsdcMeta, BaseAddresses.USDC, 5_000e6, 0, 1, _defaultPrincipalProtectedConfig()
        );
        uint128 floorAfterTopUp = controller.getUserConfig(mIdUsdcMeta, alice).principalFloorLoanAssets;
        assertGt(floorAfterTopUp, floorInitial + 4_800e6, "top-up must raise principal floor");
        vm.stopPrank();

        vm.warp(block.timestamp + 2 hours);
        vm.roll(block.number + 100);
        _refreshAllFeeds();

        // Without meaningful net profit (> $5) above principal floor, repayFromYield MUST revert
        vm.prank(keeper);
        vm.expectRevert();
        controller.repayFromYield(mIdUsdcMeta, alice, 0);

        // Now user lowers principalFloorLoanAssets by $1,000 (simulating $1,000 net profit accrued above floor)
        // Debt is $500 -> full payoff to $0 debt while keeping collateral strictly above floor!
        vm.startPrank(alice);
        SelfRepayMathLib.UserConfigInput memory adj = _defaultPrincipalProtectedConfig();
        adj.principalFloorLoanAssets = floorAfterTopUp - 1_000e6;
        controller.configurePosition(mIdUsdcMeta, adj);
        vm.stopPrank();

        vm.prank(keeper);
        (uint256 repaid,) = controller.repayFromYield(mIdUsdcMeta, alice, 0);
        assertApproxEqAbs(repaid, 500e6, 10_000, "should pay off full ~$500 debt + tiny interest");

        Position memory posAfter = MORPHO.position(mIdUsdcMeta, alice);
        assertEq(posAfter.borrowShares, 0, "FULL PAYOFF MUST ZERO BORROW SHARES!");

        (, uint256 rawPrice) = oracleUsdcMeta.prices();
        uint256 remColVal = Math.mulDiv(posAfter.collateral, rawPrice, 1e36);
        assertGe(remColVal, adj.principalFloorLoanAssets, "PRINCIPAL FLOOR MUST NEVER BE BREACHED");
    }

    /*//////////////////////////////////////////////////////////////
            5. SOFT PRE-LIQUIDATION CRASH SHIELD (68% -> 60% LTV)
    //////////////////////////////////////////////////////////////*/

    function test_SoftPreLiquidate_Restores60PctLtv_AndSelfCallAccounting() public {
        // Alice opens a 50% LTV loan ($20,000 collateral, $10,000 debt) with Soft Pre-Liq armed (68% -> 60%, 0.75% bonus)
        deal(BaseAddresses.USDC, alice, 20_000e6);
        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 20_000e6);
        controller.openSelfRepayingLoan(
            mIdUsdcMeta, BaseAddresses.USDC, 20_000e6, 10_000e6, 1, _defaultTurboConfig()
        );
        vm.stopPrank();

        // Advance past lockup
        vm.roll(block.number + 100);
        vm.warp(block.timestamp + 200);
        _refreshAllFeeds();

        // Before crash (50% LTV < 68% trigger), softPreLiquidate reverts
        vm.prank(keeper);
        vm.expectRevert(
            abi.encodeWithSelector(
                FreevertSelfRepayController.SoftPreLiqNotEligible.selector, bytes32("BELOW_PRELIQ_TRIGGER")
            )
        );
        controller.softPreLiquidate(mIdUsdcMeta, alice, 0);

        // Simulate severe crash pushing oracle price down 29% -> LTV jumps from ~50% to ~70.5% (> 68% trigger, < 77% LLTV!)
        // We mock ONLY oracleUsdcMeta.price() & prices() for LTV trigger while keeping realistic withdrawal value?
        // Even better: mock underlying activeCore's BTC/USD Chainlink feed down ~50% so BOTH oracle AND pool pricing
        // reflect real drawdown — or mock oracle price AND give alice enough collateral that withdrawal covers repayment.
        // Wait: on fork, pool spot wouldn't have moved if we only mock Chainlink, so `withdrawUsdc` yields REAL USDC
        // (even MORE USDC per share than the crashed oracle, simulating keeper execution cleanly with zero revert!).
        (uint256 origCons, uint256 origRaw) = oracleUsdcMeta.prices();
        uint256 crashedCons = Math.mulDiv(origCons, 71, 100); // -29% drop -> LTV ~70.8%
        uint256 crashedRaw = Math.mulDiv(origRaw, 71, 100);
        vm.mockCall(
            address(oracleUsdcMeta),
            abi.encodeWithSelector(IOracle.price.selector),
            abi.encode(crashedCons)
        );
        vm.mockCall(
            address(oracleUsdcMeta),
            abi.encodeWithSelector(FreevertMetaOracle.prices.selector),
            abi.encode(crashedCons, crashedRaw)
        );

        SelfRepayMathLib.PositionView memory vPre = controller.getPositionView(mIdUsdcMeta, alice);
        assertTrue(vPre.canSoftPreLiquidate, "LTV ~71% must arm Soft Pre-Liquidation shield");
        assertGt(vPre.ltvBps, 6800);
        assertLt(vPre.ltvBps, 7700);

        uint256 keeperBefore = IERC20(BaseAddresses.USDC).balanceOf(keeper);
        vm.prank(keeper);
        (uint256 repaid, uint256 trimmed, uint256 bonus) = controller.softPreLiquidate(mIdUsdcMeta, alice, 0);

        assertGt(repaid, 3_000e6, "should repay meaningful debt slice");
        assertGt(trimmed, 0);
        assertEq(bonus, Math.mulDiv(repaid, 75, 10_000), "exact 0.75% keeper bonus");
        assertEq(IERC20(BaseAddresses.USDC).balanceOf(keeper) - keeperBefore, bonus, "keeper receives bonus");

        SelfRepayMathLib.PositionView memory vPost = controller.getPositionView(mIdUsdcMeta, alice);
        assertLe(vPost.ltvBps, 6200, "LTV must drop safely near ~60% target!");
        assertFalse(vPost.canSoftPreLiquidate, "should no longer be in danger zone");
        assertEq(IERC20(BaseAddresses.USDC).balanceOf(address(controller)), 0, "zero dust in controller");
    }

    /*//////////////////////////////////////////////////////////////
            6. 1-CLICK SOVEREIGN FLASH-CLOSE (ZERO OUTSIDE CASH)
    //////////////////////////////////////////////////////////////*/

    function test_FlashCloseLoan_PartialAndFull_ZeroOutsideCash() public {
        deal(BaseAddresses.USDC, alice, 20_000e6);
        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 20_000e6);
        controller.openSelfRepayingLoan(
            mIdUsdcMeta, BaseAddresses.USDC, 20_000e6, 8_000e6, 1, _defaultTurboConfig()
        );
        // Alice spends all borrowed USDC (+ any tiny deposit dust refund -> literally $0 USDC left in wallet!)
        IERC20(BaseAddresses.USDC).transfer(bob, IERC20(BaseAddresses.USDC).balanceOf(alice));
        assertEq(IERC20(BaseAddresses.USDC).balanceOf(alice), 0);
        vm.stopPrank();

        vm.roll(block.number + 100);
        vm.warp(block.timestamp + 300);
        _refreshAllFeeds();

        // Step A: Partial flash-close (50% of borrow shares) with $0 USDC in wallet!
        Position memory pos0 = MORPHO.position(mIdUsdcMeta, alice);
        vm.prank(alice);
        (uint256 repaid1,,, uint256 surplus1) = controller.flashCloseLoan(mIdUsdcMeta, pos0.borrowShares / 2, 0, false, 0);
        assertApproxEqAbs(repaid1, 4_000e6, 5_000);
        assertGt(MORPHO.position(mIdUsdcMeta, alice).borrowShares, 0);

        // Step B: Full flash-close (repayShares = 0) + withdraw ALL remaining fvMETA collateral to alice!
        vm.prank(alice);
        (uint256 repaid2,, uint256 remCol, uint256 surplus2) =
            controller.flashCloseLoan(mIdUsdcMeta, 0, 0, true, 0);
        assertApproxEqAbs(repaid2, 4_000e6, 5_000);
        assertGt(remCol, 10_000e18, "alice keeps ~$12k remaining fvMETA shares");
        assertEq(MORPHO.position(mIdUsdcMeta, alice).borrowShares, 0, "debt fully zeroed");
        assertEq(MORPHO.position(mIdUsdcMeta, alice).collateral, 0, "all collateral withdrawn");
        assertEq(IERC20(LIVE_USDC_META).balanceOf(alice), remCol);
        assertEq(IERC20(BaseAddresses.USDC).balanceOf(alice), surplus1 + surplus2);
        assertEq(IERC20(BaseAddresses.USDC).balanceOf(address(controller)), 0);
    }

    /*//////////////////////////////////////////////////////////////
            7. MORPHO HARD LIQUIDATION -> CLEAN LIQUIDATOR EXIT
    //////////////////////////////////////////////////////////////*/

    function test_MorphoHardLiquidation_LiquidatorExitsToUsdc() public {
        deal(BaseAddresses.USDC, alice, 20_000e6);
        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 20_000e6);
        SelfRepayMathLib.UserConfigInput memory noPreLiq = _defaultTurboConfig();
        noPreLiq.preLiqTriggerLtvBps = 0;
        controller.openSelfRepayingLoan(mIdUsdcMeta, BaseAddresses.USDC, 20_000e6, 12_000e6, 1, noPreLiq);
        vm.stopPrank();

        vm.roll(block.number + 100);
        vm.warp(block.timestamp + 300);
        _refreshAllFeeds();

        // Crash oracle by 25% -> LTV ~80% > 77% LLTV -> hard liquidatable on Morpho Blue!
        uint256 origP = oracleUsdcMeta.price();
        vm.mockCall(
            address(oracleUsdcMeta),
            abi.encodeWithSelector(IOracle.price.selector),
            abi.encode(Math.mulDiv(origP, 75, 100))
        );

        MarketParams memory mp = controller.marketParamsOf(mIdUsdcMeta);
        Position memory pos = MORPHO.position(mIdUsdcMeta, alice);

        deal(BaseAddresses.USDC, liquidator, 20_000e6);
        vm.startPrank(liquidator);
        IERC20(BaseAddresses.USDC).approve(address(MORPHO), 20_000e6);
        (uint256 seizedAssets, uint256 repaidAssets) = MORPHO.liquidate(mp, alice, 0, pos.borrowShares / 2, "");
        assertGt(seizedAssets, 0, "liquidator seizes fvMETA shares");
        assertGt(repaidAssets, 0);

        // Prove liquidator can redeem seized fvMETA shares directly into native USDC!
        uint256 redeemedUsdc = IFreevertMetaVault(LIVE_USDC_META).withdrawUsdc(seizedAssets, 1, liquidator);
        assertGt(redeemedUsdc, repaidAssets, "liquidator exits profitably into real USDC");
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
            8. SECURITY NEGATIVES (SPOOF, AUTH, CONFIG BOUNDS)
    //////////////////////////////////////////////////////////////*/

    function test_SecurityNegatives() public {
        // 1. Direct spoof of onMorphoFlashLoan MUST revert UnauthorizedCallback
        vm.expectRevert(FreevertSelfRepayController.UnauthorizedCallback.selector);
        controller.onMorphoFlashLoan(1000e6, "");

        // 2. Spoof even when msg.sender == MORPHO without active transient callback hash MUST revert
        vm.prank(address(MORPHO));
        vm.expectRevert(FreevertSelfRepayController.UnauthorizedCallback.selector);
        controller.onMorphoFlashLoan(1000e6, "");

        // 3. Invalid configs MUST revert InvalidUserConfig
        SelfRepayMathLib.UserConfigInput memory bad = _defaultTurboConfig();
        bad.preLiqTriggerLtvBps = 7500; // > 7700 - 400 = 7300
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                SelfRepayMathLib.InvalidUserConfig.selector, bytes32("PRELIQ_TRIGGER_TOO_HIGH")
            )
        );
        controller.configurePosition(mIdUsdcMeta, bad);

        bad = _defaultTurboConfig();
        bad.preLiqBonusBps = 250; // > 200 bps cap
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                SelfRepayMathLib.InvalidUserConfig.selector, bytes32("PRELIQ_BONUS_TOO_HIGH")
            )
        );
        controller.configurePosition(mIdUsdcMeta, bad);

        bad = _defaultTurboConfig();
        bad.maxWeeklyTrimBps = 600; // > 500 bps cap
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                SelfRepayMathLib.InvalidUserConfig.selector, bytes32("WEEKLY_TRIM_OUT_OF_RANGE")
            )
        );
        controller.configurePosition(mIdUsdcMeta, bad);

        bad = _defaultTurboConfig();
        bad.minRepayInterval = 600; // < 3600s
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                SelfRepayMathLib.InvalidUserConfig.selector, bytes32("INTERVAL_TOO_SHORT")
            )
        );
        controller.configurePosition(mIdUsdcMeta, bad);

        // 4. Missing Morpho authorization reverts NotAuthorizedOnMorpho
        deal(BaseAddresses.USDC, bob, 5_000e6);
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(controller), 5_000e6);
        vm.expectRevert(abi.encodeWithSelector(FreevertSelfRepayController.NotAuthorizedOnMorpho.selector, bob));
        controller.openSelfRepayingLoan(
            mIdUsdcMeta, BaseAddresses.USDC, 5_000e6, 1_000e6, 1, _defaultTurboConfig()
        );
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
            9. LIVE METAMORPHO MULTI-MARKET CURATOR VAULT
    //////////////////////////////////////////////////////////////*/

    function test_MetaMorphoMultiMarketCuratorVault() public {
        vm.startPrank(lender);
        address mm = MM_FACTORY.createMetaMorpho(
            lender,
            1 days,
            BaseAddresses.USDC,
            "Freevert Curated USDC Vault",
            "fvMorphoUSDC",
            keccak256("freevert-self-repay-curator-v1")
        );
        curatorVaultUsdc = IMetaMorpho(mm);
        curatorVaultUsdc.setCurator(lender);
        curatorVaultUsdc.setIsAllocator(lender, true);

        MarketParams memory mpUsdc = controller.marketParamsOf(mIdUsdcMeta);
        MarketParams memory mpEthBtcUsdc = controller.marketParamsOf(mIdEthBtcUsdc);
        curatorVaultUsdc.submitCap(mpUsdc, 5_000_000e6);
        curatorVaultUsdc.submitCap(mpEthBtcUsdc, 5_000_000e6);
        vm.stopPrank();

        // Respect MetaMorpho 1-day timelock
        vm.warp(block.timestamp + 1 days + 1);
        _refreshAllFeeds();

        vm.startPrank(lender);
        curatorVaultUsdc.acceptCap(mpUsdc);
        curatorVaultUsdc.acceptCap(mpEthBtcUsdc);

        Id[] memory queue = new Id[](2);
        queue[0] = mIdUsdcMeta;
        queue[1] = mIdEthBtcUsdc;
        curatorVaultUsdc.setSupplyQueue(queue);

        deal(BaseAddresses.USDC, lender, 250_000e6);
        IERC20(BaseAddresses.USDC).approve(address(curatorVaultUsdc), 250_000e6);
        uint256 shares = curatorVaultUsdc.deposit(250_000e6, lender);
        assertGt(shares, 0, "lender receives ERC-4626 MetaMorpho curator vault shares");
        assertApproxEqAbs(curatorVaultUsdc.totalAssets(), 250_000e6, 2);
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
            10. PASS-1 AUDIT REGRESSION PoC TESTS (ALL 7 FIXES)
    //////////////////////////////////////////////////////////////*/

    /// @notice PoC H-01: Zero stranded USDC, WETH, or cbBTC residuals on openSelfRepayingLoan & openLeveragedLoop
    function test_AuditPoC_H01_SweepsAllZapResidualsUsdcWethCbBtc() public {
        deal(BaseAddresses.USDC, alice, 30_000e6);
        deal(BaseAddresses.WETH, alice, 10e18);
        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 30_000e6);
        IERC20(BaseAddresses.WETH).approve(address(controller), 10e18);

        // Open loan on USDC_META (active BTC/USDC pool refunds cbBTC residual!)
        controller.openSelfRepayingLoan(
            mIdUsdcMeta, BaseAddresses.USDC, 15_000e6, 5_000e6, 1, _defaultTurboConfig()
        );
        // Open 1.5x loop on USDC_META
        controller.openLeveragedLoop(mIdUsdcMeta, 10_000e6, 5_000e6, 1, _defaultTurboConfig());
        // Open 1.5x loop on ETHBTC_WETH (refunds cbBTC residual!)
        SelfRepayMathLib.UserConfigInput memory wCfg = _defaultTurboConfig();
        wCfg.preLiqTriggerLtvBps = 7800;
        wCfg.preLiqTargetLtvBps = 6800;
        controller.openLeveragedLoop(mIdEthBtcWeth, 6e18, 3e18, 1, wCfg);
        vm.stopPrank();

        assertEq(IERC20(BaseAddresses.USDC).balanceOf(address(controller)), 0, "H-01: zero stranded USDC");
        assertEq(IERC20(BaseAddresses.WETH).balanceOf(address(controller)), 0, "H-01: zero stranded WETH");
        assertEq(IERC20(BaseAddresses.CBBTC).balanceOf(address(controller)), 0, "H-01: zero stranded cbBTC");
        assertGt(IERC20(BaseAddresses.CBBTC).balanceOf(alice), 0, "H-01: alice receives refunded cbBTC zap residual");
    }

    /// @notice PoC M-01 / HIGH-02: Soft Pre-Liquidate restores <= target in 1 call, blocking same-block bonus farming
    function test_AuditPoC_M01_SoftPreLiqSingleCallBlocksBonusFarming() public {
        deal(BaseAddresses.USDC, alice, 20_000e6);
        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 20_000e6);
        SelfRepayMathLib.UserConfigInput memory maxSlipCfg = SelfRepayMathLib.UserConfigInput({
            mode: SelfRepayMathLib.RepayMode.TURBO_YIELD_SWEEP,
            allowNegativeNetSweep: false,
            maxWeeklyTrimBps: 250,
            preLiqTriggerLtvBps: 7300, // Max allowed (77% - 4%)
            preLiqTargetLtvBps: 7000,  // Minimum 3% gap
            preLiqBonusBps: 200,       // Max 2% bonus
            maxRepaySlippageBps: 300,  // Max 3% slippage
            minRepayInterval: 86_400,
            principalFloorLoanAssets: 0
        });
        controller.openSelfRepayingLoan(mIdUsdcMeta, BaseAddresses.USDC, 20_000e6, 13_000e6, 1, maxSlipCfg);
        vm.stopPrank();

        vm.roll(block.number + 100);
        vm.warp(block.timestamp + 200);
        _refreshAllFeeds();

        // Crash oracle so LTV = ~75.8% (right under 77% LLTV!)
        (uint256 origCons, uint256 origRaw) = oracleUsdcMeta.prices();
        uint256 cCons = Math.mulDiv(origCons, 87, 100);
        uint256 cRaw = Math.mulDiv(origRaw, 87, 100);
        vm.mockCall(address(oracleUsdcMeta), abi.encodeWithSelector(IOracle.price.selector), abi.encode(cCons));
        vm.mockCall(
            address(oracleUsdcMeta), abi.encodeWithSelector(FreevertMetaOracle.prices.selector), abi.encode(cCons, cRaw)
        );

        vm.prank(keeper);
        controller.softPreLiquidate(mIdUsdcMeta, alice, 0);

        // Post-call LTV MUST be strictly <= target (7000 bps), blocking any 2nd same-block bonus farm call!
        SelfRepayMathLib.PositionView memory vAfter = controller.getPositionView(mIdUsdcMeta, alice);
        assertLe(vAfter.ltvBps, 7000, "M-01: post-call LTV must be <= target");
        assertFalse(vAfter.canSoftPreLiquidate, "M-01: cannot re-trigger in same block");

        vm.prank(keeper);
        vm.expectRevert(
            abi.encodeWithSelector(
                FreevertSelfRepayController.SoftPreLiqNotEligible.selector, bytes32("BELOW_PRELIQ_TRIGGER")
            )
        );
        controller.softPreLiquidate(mIdUsdcMeta, alice, 0);
    }

    /// @notice PoC M-02 / MEDIUM-01 & 02 + M-03 + MEDIUM-03 + L-01
    function test_AuditPoC_StateSync_CloseCap_LockupGate_AndSequencerDownDisarm() public {
        deal(BaseAddresses.USDC, alice, 40_000e6);
        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 40_000e6);

        // 1. Open loan in PRINCIPAL_PROTECTED ($10k collateral, $3k debt)
        controller.openSelfRepayingLoan(
            mIdUsdcMeta, BaseAddresses.USDC, 10_000e6, 3_000e6, 1, _defaultPrincipalProtectedConfig()
        );

        // 2. Direct Morpho collateral top-up (+$10k fvMETA bypassing controller!)
        IERC20(BaseAddresses.USDC).approve(LIVE_USDC_META, 10_000e6);
        uint256 extraShares = IFreevertMetaVault(LIVE_USDC_META).depositUsdc(10_000e6, 1, alice);
        IERC20(LIVE_USDC_META).approve(address(MORPHO), extraShares);
        MORPHO.supplyCollateral(controller.marketParamsOf(mIdUsdcMeta), extraShares, alice, "");
        vm.stopPrank();

        vm.roll(block.number + 100);
        vm.warp(block.timestamp + 2 hours);
        _refreshAllFeeds();

        // MEDIUM-01: Keeper MUST NOT be able to liquidate direct Morpho top-up as "profit"!
        vm.prank(keeper);
        vm.expectRevert();
        controller.repayFromYield(mIdUsdcMeta, alice, 0);

        // MEDIUM-02: Switching into TURBO_YIELD_SWEEP resets lastRepayAt -> blocks instant same-block 10% sweep!
        vm.prank(alice);
        controller.configurePosition(mIdUsdcMeta, _defaultTurboConfig());
        vm.prank(keeper);
        vm.expectRevert(
            abi.encodeWithSelector(FreevertSelfRepayController.RepayNotEligible.selector, bytes32("INTERVAL_ACTIVE"))
        );
        controller.repayFromYield(mIdUsdcMeta, alice, 0);

        // MEDIUM-03: After interval passes, activeCore gauge lockup MUST block routine repayFromYield!
        vm.warp(block.timestamp + 2 days);
        vm.roll(block.number + 100);
        _refreshAllFeeds();
        address activeCore = IFreevertMetaVault(LIVE_USDC_META).activeCoreVault();
        vm.mockCall(
            activeCore, abi.encodeWithSelector(ICoreVault.isLockupActive.selector), abi.encode(true, uint256(50))
        );
        vm.prank(keeper);
        vm.expectRevert(
            abi.encodeWithSelector(
                FreevertSelfRepayController.RepayNotEligible.selector, bytes32("GAUGE_LOCKUP_ACTIVE")
            )
        );
        controller.repayFromYield(mIdUsdcMeta, alice, 0);
        vm.clearMockedCalls();
        _refreshAllFeeds();

        // M-03: flashCloseLoan enforces maxSharesToTrim strictly as an UPPER CAP (never over-burns!)
        Position memory posBefore = MORPHO.position(mIdUsdcMeta, alice);
        vm.prank(alice);
        vm.expectRevert();
        controller.flashCloseLoan(mIdUsdcMeta, 0, 100e18, true, 0); // way too low -> reverts ExceedsMaxSharesToTrim

        // Generous cap = full collateral MUST still only burn ~$3k needed shares and return ~$17k fvMETA!
        vm.prank(alice);
        (, uint256 burned, uint256 remCol,) = controller.flashCloseLoan(mIdUsdcMeta, 0, posBefore.collateral, true, 0);
        assertLt(burned, 4_000e18, "M-03: must only burn shares needed for $3k debt, not entire collateral");
        assertGt(remCol, 15_000e18, "M-03: remaining ~$17k fvMETA shares returned intact");

        // M-02: Floor and lastRepayAt cleared after full close!
        SelfRepayMathLib.UserLoanState memory cleared = controller.getUserConfig(mIdUsdcMeta, alice);
        assertEq(cleared.principalFloorLoanAssets, 0, "M-02: floor reset after full close");
        assertEq(cleared.lastRepayAt, 0, "M-02: lastRepayAt reset after full close");

        // L-01: User can STILL disable rules via configurePosition even when Base Sequencer is DOWN!
        vm.mockCall(
            BaseAddresses.SEQ_UPTIME_FEED,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(1), block.timestamp, block.timestamp, uint80(1))
        );
        SelfRepayMathLib.UserConfigInput memory disableCfg = SelfRepayMathLib.UserConfigInput({
            mode: SelfRepayMathLib.RepayMode.DISABLED,
            allowNegativeNetSweep: false,
            maxWeeklyTrimBps: 0,
            preLiqTriggerLtvBps: 0,
            preLiqTargetLtvBps: 0,
            preLiqBonusBps: 0,
            maxRepaySlippageBps: 0,
            minRepayInterval: 0,
            principalFloorLoanAssets: 0
        });
        vm.prank(alice);
        controller.configurePosition(mIdUsdcMeta, disableCfg);
        assertEq(uint8(controller.getUserConfig(mIdUsdcMeta, alice).mode), 0, "L-01: disarmed during sequencer outage");
    }

    /// @notice Pass-2 Audit Regression PoC: mode-switch floor safety, direct-Morpho pre-sync, 1-wei front-run,
    ///         buildPositionView parity, Turbo scale-up cooldown reset, and disabled-mode slippage validation.
    function test_AuditPass2_PoC_AllStateSyncAndFrontrunDefenses() public {
        deal(BaseAddresses.USDC, alice, 50_000e6);
        deal(BaseAddresses.USDC, bob, 5_000e6);

        // 1. B-02 (1-wei MORPHO.supplyCollateral front-run on configurePosition with custom floor)
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(LIVE_USDC_META, 1_000e6);
        uint256 dustShare = IFreevertMetaVault(LIVE_USDC_META).depositUsdc(1_000e6, 1, bob);
        IERC20(LIVE_USDC_META).approve(address(MORPHO), 1);
        MORPHO.supplyCollateral(controller.marketParamsOf(mIdUsdcMeta), 1, alice, ""); // 1-wei front-run!
        vm.stopPrank();

        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        SelfRepayMathLib.UserConfigInput memory customFloorCfg = _defaultPrincipalProtectedConfig();
        customFloorCfg.principalFloorLoanAssets = 10_000e6;
        controller.configurePosition(mIdUsdcMeta, customFloorCfg);
        // Must ignore 1-wei dust (<$5) and keep lastTrackedCollateralShares == 0 so floor isn't doubled!
        assertEq(controller.getUserConfig(mIdUsdcMeta, alice).lastTrackedCollateralShares, 0, "B-02: 1-wei ignored");

        // 2. B-05 / L-01: Out-of-range slippage when DISABLED must revert
        SelfRepayMathLib.UserConfigInput memory badDisabled = SelfRepayMathLib.UserConfigInput({
            mode: SelfRepayMathLib.RepayMode.DISABLED,
            allowNegativeNetSweep: false,
            maxWeeklyTrimBps: 0,
            preLiqTriggerLtvBps: 0,
            preLiqTargetLtvBps: 0,
            preLiqBonusBps: 0,
            maxRepaySlippageBps: 10_000,
            minRepayInterval: 0,
            principalFloorLoanAssets: 0
        });
        vm.expectRevert(
            abi.encodeWithSelector(SelfRepayMathLib.InvalidUserConfig.selector, bytes32("SLIPPAGE_OUT_OF_RANGE"))
        );
        controller.configurePosition(mIdUsdcMeta, badDisabled);

        // 3. H-01 / B-01: Open in TURBO -> repayFromYield -> switch to PRINCIPAL_PROTECTED (floor must NOT be 0!)
        IERC20(BaseAddresses.USDC).approve(address(controller), 40_000e6);
        controller.openSelfRepayingLoan(
            mIdUsdcMeta, BaseAddresses.USDC, 10_000e6, 4_000e6, 1, _defaultTurboConfig()
        );
        vm.stopPrank();

        vm.warp(block.timestamp + 7 days);
        vm.roll(block.number + 100);
        _refreshAllFeeds();
        vm.mockCall(
            LIVE_USDC_META,
            abi.encodeWithSelector(IFreevertMetaVault.quoteBestRotation.selector),
            abi.encode(false, uint8(4), int256(12_000), int256(12_000), "OK")
        );
        vm.prank(keeper);
        controller.repayFromYield(mIdUsdcMeta, alice, 0);

        // Switch to PRINCIPAL_PROTECTED with principalFloorLoanAssets = 0 -> MUST anchor to live ~$9.7k, NOT 0!
        vm.prank(alice);
        controller.configurePosition(mIdUsdcMeta, _defaultPrincipalProtectedConfig());
        uint128 anchoredFloor = controller.getUserConfig(mIdUsdcMeta, alice).principalFloorLoanAssets;
        assertGt(anchoredFloor, 9_000e6, "H-01: switching Turbo -> Principal-Protected must anchor real floor");

        // 4. H-02 & M-01 / B-03: Direct Morpho supplyCollateral -> getPositionView MUST match exact synced floor (no double-count!)
        //    AND partial flashCloseLoan MUST preserve the synced top-up floor!
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(LIVE_USDC_META, 10_000e6);
        uint256 topUpShares = IFreevertMetaVault(LIVE_USDC_META).depositUsdc(10_000e6, 1, alice);
        IERC20(LIVE_USDC_META).approve(address(MORPHO), topUpShares);
        MORPHO.supplyCollateral(controller.marketParamsOf(mIdUsdcMeta), topUpShares, alice, "");
        vm.stopPrank();

        SelfRepayMathLib.PositionView memory pv = controller.getPositionView(mIdUsdcMeta, alice);
        assertGt(pv.config.principalFloorLoanAssets, 19_000e6, "M-01: synced floor includes $10k direct top-up");
        assertLt(pv.config.principalFloorLoanAssets, 21_000e6, "M-01: must NOT double-count $10k top-up");
        assertEq(pv.config.lastTrackedCollateralShares, pv.collateralShares, "M-01: tracked shares match view");

        // Partial flashCloseLoan (25% of debt) MUST pre-sync before scaling so the $10k top-up is preserved!
        vm.roll(block.number + 100);
        vm.warp(block.timestamp + 200);
        _refreshAllFeeds();
        Position memory posMid = MORPHO.position(mIdUsdcMeta, alice);
        vm.prank(alice);
        controller.flashCloseLoan(mIdUsdcMeta, posMid.borrowShares / 4, 0, false, 0);
        uint128 floorPostClose = controller.getUserConfig(mIdUsdcMeta, alice).principalFloorLoanAssets;
        assertGt(floorPostClose, 18_000e6, "H-02: partial flashClose preserved synced $10k direct top-up!");

        // 5. B-04: Scaling up an existing TURBO_YIELD_SWEEP loan after 14 days MUST reset lastRepayAt (blocks same-block 10% trim!)
        vm.prank(alice);
        controller.configurePosition(mIdUsdcMeta, _defaultTurboConfig());
        vm.warp(block.timestamp + 14 days);
        vm.roll(block.number + 100);
        _refreshAllFeeds();

        vm.prank(alice);
        controller.openSelfRepayingLoan(
            mIdUsdcMeta, BaseAddresses.USDC, 10_000e6, 2_000e6, 1, _defaultTurboConfig()
        );
        vm.prank(keeper);
        vm.expectRevert(
            abi.encodeWithSelector(FreevertSelfRepayController.RepayNotEligible.selector, bytes32("INTERVAL_ACTIVE"))
        );
        controller.repayFromYield(mIdUsdcMeta, alice, 0);

        // Silence unused var warning
        assertGt(dustShare, 0);
    }

    /// @notice Pass-3 Audit Regression PoC: 0-wei erasure & 1-wei/dust doubling via syncPrincipalFloor,
    ///         mode-switch clearing stale custom floor, zero-debt Turbo clock reset, and accrued-interest view parity.
    function test_AuditPass3_PoC_CustomFloorAnchoringAndAccruedInterestView() public {
        deal(BaseAddresses.USDC, alice, 30_000e6);
        deal(BaseAddresses.USDC, bob, 5_000e6);

        // 1. Pre-configure $15,000 custom floor while curCol == 0 -> permissionless syncPrincipalFloor MUST NOT erase it!
        SelfRepayMathLib.UserConfigInput memory customCfg = _defaultPrincipalProtectedConfig();
        customCfg.principalFloorLoanAssets = 15_000e6;
        vm.prank(alice);
        controller.configurePosition(mIdUsdcMeta, customCfg);

        vm.prank(keeper);
        controller.syncPrincipalFloor(mIdUsdcMeta, alice);
        assertEq(controller.getUserConfig(mIdUsdcMeta, alice).principalFloorLoanAssets, 15_000e6, "P3-F1: 0-wei preserved");

        // 2. Attacker supplies 1-wei + calls syncPrincipalFloor -> MUST NOT anchor lastTracked=1 or double floor!
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(LIVE_USDC_META, 1_000e6);
        IFreevertMetaVault(LIVE_USDC_META).depositUsdc(1_000e6, 1, bob);
        IERC20(LIVE_USDC_META).approve(address(MORPHO), 1);
        MORPHO.supplyCollateral(controller.marketParamsOf(mIdUsdcMeta), 1, alice, "");
        controller.syncPrincipalFloor(mIdUsdcMeta, alice);
        vm.stopPrank();
        assertEq(controller.getUserConfig(mIdUsdcMeta, alice).lastTrackedCollateralShares, 0, "P3-F1: dust not anchored");

        // Now Alice opens a fresh $10k loan with principalFloorLoanAssets=0 -> MUST NOT double to $25k!
        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 30_000e6);
        controller.openSelfRepayingLoan(
            mIdUsdcMeta, BaseAddresses.USDC, 10_000e6, 4_000e6, 1, _defaultPrincipalProtectedConfig()
        );
        uint128 freshFloor = controller.getUserConfig(mIdUsdcMeta, alice).principalFloorLoanAssets;
        assertGt(freshFloor, 9_500e6);
        assertLt(freshFloor, 10_500e6, "P3-F1: no 1-wei floor doubling on openSelfRepayingLoan");

        // 3. Switching to TURBO_YIELD_SWEEP while passing stale principalFloorLoanAssets > 0 MUST clear floor cleanly
        SelfRepayMathLib.UserConfigInput memory turboWithStaleFloor = _defaultTurboConfig();
        turboWithStaleFloor.principalFloorLoanAssets = 10_000e6;
        controller.configurePosition(mIdUsdcMeta, turboWithStaleFloor);
        assertEq(controller.getUserConfig(mIdUsdcMeta, alice).principalFloorLoanAssets, 0, "P3-F2: non-PP clears floor");
        assertEq(controller.getUserConfig(mIdUsdcMeta, alice).lastTrackedCollateralShares, 0, "P3-F2: non-PP clears tracked");

        // 4. Accrued-interest view parity: warp 30 days without calling accrueInterest -> getPositionView MUST match post-accrue debt!
        vm.warp(block.timestamp + 30 days);
        vm.roll(block.number + 100);
        _refreshAllFeeds();
        SelfRepayMathLib.PositionView memory viewBeforeAccrue = controller.getPositionView(mIdUsdcMeta, alice);
        MORPHO.accrueInterest(controller.marketParamsOf(mIdUsdcMeta));
        SelfRepayMathLib.PositionView memory viewAfterAccrue = controller.getPositionView(mIdUsdcMeta, alice);
        assertApproxEqAbs(viewBeforeAccrue.debtAssets, viewAfterAccrue.debtAssets, 2, "P3-B2: view predicts exact accrued Morpho debt");
        vm.stopPrank();
    }

    /// @notice Pass-4 Audit Regression PoC: >50% bear-market drawdown reconfiguration & >2x custom profit-take floor
    ///         MUST keep `lastTrackedCollateralShares` anchored so subsequent dip top-ups add to floor properly!
    function test_AuditPass4_PoC_BearDrawdownAndHighCustomFloorRetainAnchor() public {
        deal(BaseAddresses.USDC, alice, 30_000e6);
        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 30_000e6);

        // 1. Open $10k loan with >2x custom profit-take floor ($25,000) -> MUST anchor lastTracked > 0 immediately!
        SelfRepayMathLib.UserConfigInput memory highFloor = _defaultPrincipalProtectedConfig();
        highFloor.principalFloorLoanAssets = 25_000e6;
        uint256 initShares = controller.openSelfRepayingLoan(
            mIdUsdcMeta, BaseAddresses.USDC, 10_000e6, 2_000e6, 1, highFloor
        );
        assertEq(
            controller.getUserConfig(mIdUsdcMeta, alice).lastTrackedCollateralShares,
            initShares,
            "P4: >2x custom floor on fresh deposit must stay anchored"
        );

        // 2. Simulate 55% bear drawdown ($0.45/share) & user re-configures preLiq passing existing $25k floor
        (uint256 oCons, uint256 oRaw) = oracleUsdcMeta.prices();
        (uint256 oNavCons, uint256 oNavRaw) = oracleUsdcMeta.navPerShareUsdX18();
        vm.mockCall(
            address(oracleUsdcMeta),
            abi.encodeWithSelector(FreevertMetaOracle.prices.selector),
            abi.encode(Math.mulDiv(oCons, 45, 100), Math.mulDiv(oRaw, 45, 100))
        );
        vm.mockCall(
            address(oracleUsdcMeta),
            abi.encodeWithSelector(FreevertMetaOracle.navPerShareUsdX18.selector),
            abi.encode(Math.mulDiv(oNavCons, 45, 100), Math.mulDiv(oNavRaw, 45, 100))
        );
        highFloor.preLiqTriggerLtvBps = 6500;
        controller.configurePosition(mIdUsdcMeta, highFloor);
        assertEq(
            controller.getUserConfig(mIdUsdcMeta, alice).lastTrackedCollateralShares,
            initShares,
            "P4: >50% drawdown reconfiguration MUST retain tracked collateral anchor"
        );
        vm.stopPrank();
    }

    /// @notice Pass-5 Audit Regression PoC: $0.000001 dust + syncPrincipalFloor cannot poison empty account or double
    ///         future custom floor, and openSelfRepayingLoan/openLeveragedLoop revert if LTV >= preLiqTriggerLtvBps.
    function test_AuditPass5_PoC_DustSyncDefenseAndOpenBelowPreLiqTrigger() public {
        deal(BaseAddresses.USDC, alice, 20_000e6);
        deal(BaseAddresses.USDC, bob, 5_000e6);

        // 1. M-01: Empty PRINCIPAL_PROTECTED account griefed with $0.000001 (1e12 shares) + syncPrincipalFloor
        vm.prank(alice);
        controller.configurePosition(mIdUsdcMeta, _defaultPrincipalProtectedConfig());

        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(LIVE_USDC_META, 1_000e6);
        IFreevertMetaVault(LIVE_USDC_META).depositUsdc(1_000e6, 1, bob);
        IERC20(LIVE_USDC_META).approve(address(MORPHO), 1e12);
        MORPHO.supplyCollateral(controller.marketParamsOf(mIdUsdcMeta), 1e12, alice, "");
        controller.syncPrincipalFloor(mIdUsdcMeta, alice);
        vm.stopPrank();

        assertEq(controller.getUserConfig(mIdUsdcMeta, alice).principalFloorLoanAssets, 0, "P5-M01: dust not synced");
        assertEq(controller.getUserConfig(mIdUsdcMeta, alice).lastTrackedCollateralShares, 0, "P5-M01: dust not tracked");

        // Even if victim configures $100k custom floor before supplying, lastTracked stays 0 (no doubling!)
        SelfRepayMathLib.UserConfigInput memory whaleCfg = _defaultPrincipalProtectedConfig();
        whaleCfg.principalFloorLoanAssets = 100_000e6;
        vm.prank(alice);
        controller.configurePosition(mIdUsdcMeta, whaleCfg);
        assertEq(controller.getUserConfig(mIdUsdcMeta, alice).lastTrackedCollateralShares, 0, "P5-M01: custom floor unpoisoned");

        // 2. L-01: Opening a loan at LTV >= preLiqTriggerLtvBps MUST revert InitialLtvTooHigh (blocks same-block MEV back-run!)
        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 20_000e6);
        SelfRepayMathLib.UserConfigInput memory tightPreLiq = _defaultTurboConfig();
        tightPreLiq.preLiqTriggerLtvBps = 5000; // 50% trigger
        tightPreLiq.preLiqTargetLtvBps = 4500;
        vm.expectRevert();
        controller.openSelfRepayingLoan(
            mIdUsdcMeta, BaseAddresses.USDC, 10_000e6, 5_100e6, 1, tightPreLiq // ~51.5% >= 50% trigger!
        );
        vm.stopPrank();
    }
}
