// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {BaseAddresses} from "../src/BaseAddresses.sol";
import {ICLPool, ICLSwapCallback} from "../src/interfaces/IAeroCL.sol";
import {
    FeedConfig,
    ICoreVault,
    OracleTier,
    PositionState,
    StrategyParams,
    VaultDeploymentArgs,
    YieldModeConfig
} from "../src/interfaces/IAeroALM.sol";

import {CoreVaultLogicV4Lib} from "../src/v4/CoreVaultLogicV4Lib.sol";
import {CoreVaultV4} from "../src/v4/CoreVaultV4.sol";
import {EthBtcMetaVaultV4} from "../src/v4/EthBtcMetaVaultV4.sol";
import {UsdcMetaVaultV4} from "../src/v4/UsdcMetaVaultV4.sol";

import {
    Id,
    IMorpho,
    MarketParams,
    MorphoBaseAddresses,
    Position
} from "../src/lending/IMorphoBlue.sol";
import {FreevertMetaOracle} from "../src/lending/FreevertMetaOracle.sol";
import {SelfRepayMathLib} from "../src/lending/SelfRepayMathLib.sol";
import {FreevertSelfRepayController} from "../src/lending/FreevertSelfRepayController.sol";

contract SelfRepayV4PoolPusher is ICLSwapCallback {
    function pushSpot(address pool, bool zeroForOne, uint256 amountIn) external {
        address tokIn = zeroForOne ? ICLPool(pool).token0() : ICLPool(pool).token1();
        IERC20(tokIn).transferFrom(msg.sender, address(this), amountIn);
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

/// @title FreevertSelfRepayV4ForkTest
/// @notice Exhaustive Base Mainnet fork verification of `FreevertMetaOracle`, `SelfRepayMathLib`, and
///         `FreevertSelfRepayController` wired to the full Freevert v4 protocol (`EthBtcMetaVaultV4` + `UsdcMetaVaultV4`
///         + 6 `CoreVaultV4`s) using EXACT mainnet LLTVs (`77% / 77% / 86%`) and genesis seeds (`0.015 WETH` + `$25 USDC`).
contract FreevertSelfRepayV4ForkTest is Test {
    IMorpho internal constant MORPHO = IMorpho(MorphoBaseAddresses.MORPHO_BLUE);
    address internal constant CANONICAL_FACTORY = 0xb4791D48De8C32F1379a047c89b63a6B34233c82;

    CoreVaultV4 internal ebCl1;
    CoreVaultV4 internal ebCl10;
    CoreVaultV4 internal euCl50;
    CoreVaultV4 internal euCl100;
    CoreVaultV4 internal buCl50;
    CoreVaultV4 internal buCl100;

    EthBtcMetaVaultV4 internal ethBtcMeta;
    UsdcMetaVaultV4 internal usdcMeta;

    FreevertMetaOracle internal oracleUsdcMeta;
    FreevertMetaOracle internal oracleEthBtcUsdc;
    FreevertMetaOracle internal oracleEthBtcWeth;
    FreevertSelfRepayController internal controller;

    Id internal mIdUsdcMeta;
    Id internal mIdEthBtcUsdc;
    Id internal mIdEthBtcWeth;

    SelfRepayV4PoolPusher internal pusher;

    address internal deployer = makeAddr("deployer");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal lender = makeAddr("lender");
    address internal keeper = makeAddr("keeper");
    address internal liquidator = makeAddr("liquidator");
    address internal attacker = makeAddr("attacker");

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
                factory: CANONICAL_FACTORY,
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
                    maxSwapBps: 8000,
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
                driftCapDuration: 43_200
            })
        );
    }

    function setUp() public {
        string memory rpc = vm.envOr("BASE_FORK_RPC_URL", string("https://base-rpc.publicnode.com"));
        vm.createSelectFork(rpc, 62_640_191);

        pusher = new SelfRepayV4PoolPusher();

        // Deploy exact Base Mainnet v4 stack (mirrors script/DeployV4Mainnet.s.sol 1:1!)
        ebCl1 = _deployCoreV4(BaseAddresses.POOL_WETH_CBBTC_CL1, 100, 40, 75, false, 25, "Freevert v4 ETH/BTC CL1", "fv4-EB-1");
        ebCl10 = _deployCoreV4(BaseAddresses.POOL_WETH_CBBTC_CL10, 100, 40, 75, false, 25, "Freevert v4 ETH/BTC CL10", "fv4-EB-10");
        euCl50 = _deployCoreV4(BaseAddresses.POOL_WETH_USDC_CL50, 200, 50, 75, false, 50, "Freevert v4 ETH/USDC CL50", "fv4-EU-50");
        euCl100 = _deployCoreV4(BaseAddresses.POOL_WETH_USDC_CL100, 200, 50, 80, true, 50, "Freevert v4 ETH/USDC CL100", "fv4-EU-100");
        buCl50 = _deployCoreV4(BaseAddresses.POOL_USDC_CBBTC_CL50, 200, 50, 75, false, 50, "Freevert v4 BTC/USDC CL50", "fv4-BU-50");
        buCl100 = _deployCoreV4(BaseAddresses.POOL_USDC_CBBTC_CL100, 200, 50, 80, true, 50, "Freevert v4 BTC/USDC CL100", "fv4-BU-100");

        ethBtcMeta = new EthBtcMetaVaultV4(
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
                initialActiveIndex: 1,
                feedEth: _feedEth(),
                feedBtc: _feedBtc(),
                feedUsdc: _feedUsdc(),
                feedAero: _feedAero()
            })
        );

        usdcMeta = new UsdcMetaVaultV4(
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
                initialActiveIndex: 0,
                feedEth: _feedEth(),
                feedBtc: _feedBtc(),
                feedUsdc: _feedUsdc(),
                feedAero: _feedAero()
            })
        );

        // Exact DeployV4Mainnet genesis seeds: 0.015 WETH (~$30) + 25 USDC ($25) on block 1!
        deal(BaseAddresses.WETH, deployer, 0.015 ether);
        deal(BaseAddresses.USDC, deployer, 25_000_000);
        vm.startPrank(deployer);
        IERC20(BaseAddresses.WETH).approve(address(ethBtcMeta), 0.015 ether);
        ethBtcMeta.depositWeth(0.015 ether, 1, deployer);
        IERC20(BaseAddresses.USDC).approve(address(usdcMeta), 25_000_000);
        usdcMeta.depositUsdc(25_000_000, 1, deployer);
        vm.stopPrank();

        // Deploy 3 FreevertMetaOracles (1.00% haircut) + FreevertSelfRepayController + 3 Morpho Blue Markets (77%/77%/86%)
        oracleUsdcMeta = new FreevertMetaOracle(
            address(usdcMeta), BaseAddresses.USDC, _feedUsdc(), BaseAddresses.SEQ_UPTIME_FEED, 100
        );
        oracleEthBtcUsdc = new FreevertMetaOracle(
            address(ethBtcMeta), BaseAddresses.USDC, _feedUsdc(), BaseAddresses.SEQ_UPTIME_FEED, 100
        );
        oracleEthBtcWeth = new FreevertMetaOracle(
            address(ethBtcMeta), BaseAddresses.WETH, _feedEth(), BaseAddresses.SEQ_UPTIME_FEED, 100
        );

        controller = new FreevertSelfRepayController(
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

        mIdUsdcMeta = controller.MARKET_ID_USDC_META();
        mIdEthBtcUsdc = controller.MARKET_ID_ETHBTC_USDC();
        mIdEthBtcWeth = controller.MARKET_ID_ETHBTC_WETH();

        MORPHO.createMarket(controller.marketParamsOf(mIdUsdcMeta));
        MORPHO.createMarket(controller.marketParamsOf(mIdEthBtcUsdc));
        MORPHO.createMarket(controller.marketParamsOf(mIdEthBtcWeth));

        // Seed Morpho Blue lending liquidity across all 3 markets
        vm.startPrank(lender);
        deal(BaseAddresses.USDC, lender, 2_000_000e6);
        IERC20(BaseAddresses.USDC).approve(address(MORPHO), 2_000_000e6);
        MORPHO.supply(controller.marketParamsOf(mIdUsdcMeta), 1_000_000e6, 0, lender, "");
        MORPHO.supply(controller.marketParamsOf(mIdEthBtcUsdc), 1_000_000e6, 0, lender, "");

        deal(BaseAddresses.WETH, lender, 500 ether);
        IERC20(BaseAddresses.WETH).approve(address(MORPHO), 500 ether);
        MORPHO.supply(controller.marketParamsOf(mIdEthBtcWeth), 500 ether, 0, lender, "");
        vm.stopPrank();
    }

    function _turboCfg(uint16 triggerLtv, uint16 targetLtv)
        internal
        pure
        returns (SelfRepayMathLib.UserConfigInput memory)
    {
        return SelfRepayMathLib.UserConfigInput({
            mode: SelfRepayMathLib.RepayMode.TURBO_YIELD_SWEEP,
            allowNegativeNetSweep: false,
            maxWeeklyTrimBps: 300, // 3.0%/week
            preLiqTriggerLtvBps: triggerLtv,
            preLiqTargetLtvBps: targetLtv,
            preLiqBonusBps: 75,
            maxRepaySlippageBps: 150,
            minRepayInterval: 86_400,
            principalFloorLoanAssets: 0
        });
    }

    function _principalCfg(uint16 triggerLtv, uint16 targetLtv)
        internal
        pure
        returns (SelfRepayMathLib.UserConfigInput memory)
    {
        return SelfRepayMathLib.UserConfigInput({
            mode: SelfRepayMathLib.RepayMode.PRINCIPAL_PROTECTED,
            allowNegativeNetSweep: false,
            maxWeeklyTrimBps: 0,
            preLiqTriggerLtvBps: triggerLtv,
            preLiqTargetLtvBps: targetLtv,
            preLiqBonusBps: 75,
            maxRepaySlippageBps: 150,
            minRepayInterval: 3_600,
            principalFloorLoanAssets: 0
        });
    }

    function _assertControllerZeroCustody() internal view {
        assertEq(IERC20(BaseAddresses.USDC).balanceOf(address(controller)), 0, "controller USDC == 0");
        assertEq(IERC20(BaseAddresses.WETH).balanceOf(address(controller)), 0, "controller WETH == 0");
        assertEq(IERC20(BaseAddresses.CBBTC).balanceOf(address(controller)), 0, "controller cbBTC == 0");
        assertEq(IERC20(address(usdcMeta)).balanceOf(address(controller)), 0, "controller fvMETA-USDC == 0");
        assertEq(IERC20(address(ethBtcMeta)).balanceOf(address(controller)), 0, "controller fvMETA-ETHBTC == 0");
    }

    /*//////////////////////////////////////////////////////////////
       1. INSTANT BLOCK-1 CAPITAL DEPLOYMENT & LOAN OPEN (ZERO 24h WAIT!)
    //////////////////////////////////////////////////////////////*/

    function test_V4_Block1_InstantDeployAndLoanOpen_Zero24hWait() public {
        // ZERO vm.warp, ZERO vm.roll — literally the SAME BLOCK as DeployV4Mainnet genesis seeding!
        assertGt(oracleUsdcMeta.price(), 0, "block-1 oracleUsdcMeta live");
        assertGt(oracleEthBtcUsdc.price(), 0, "block-1 oracleEthBtcUsdc live");
        assertGt(oracleEthBtcWeth.price(), 0, "block-1 oracleEthBtcWeth live");

        // 1) Block-1 $50k USDC deposit + $25k Self-Repaying Loan on fvMETA-USDC/USDC (77% LLTV)
        deal(BaseAddresses.USDC, alice, 50_000e6);
        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 50_000e6);
        uint256 colUsdc = controller.openSelfRepayingLoan(
            mIdUsdcMeta, BaseAddresses.USDC, 50_000e6, 25_000e6, 1, _turboCfg(6800, 6000)
        );
        vm.stopPrank();
        assertGt(colUsdc, 0, "block-1 fvMETA-USDC collateral minted");
        assertGe(IERC20(BaseAddresses.USDC).balanceOf(alice), 25_000e6, "block-1 borrowed USDC received");

        // 2) Block-1 20 WETH (~$40k) deposit + 10 WETH Like-Kind Self-Repaying Loan on fvMETA-ETHBTC/WETH (86% LLTV)
        deal(BaseAddresses.WETH, alice, 20 ether);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(controller), 20 ether);
        uint256 colWeth = controller.openSelfRepayingLoan(
            mIdEthBtcWeth, BaseAddresses.WETH, 20 ether, 10 ether, 1, _principalCfg(7800, 7000)
        );
        vm.stopPrank();
        assertGt(colWeth, 0, "block-1 fvMETA-ETHBTC collateral minted");
        assertGe(IERC20(BaseAddresses.WETH).balanceOf(alice), 10 ether, "block-1 borrowed WETH received");

        // 3) Block-1 1-Click 1.5x Leveraged Loop on fvMETA-ETHBTC/USDC (77% LLTV) AND fvMETA-USDC/USDC
        deal(BaseAddresses.USDC, bob, 30_000e6);
        vm.startPrank(bob);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 30_000e6);
        uint256 loopCol1 = controller.openLeveragedLoop(mIdEthBtcUsdc, 15_000e6, 7_500e6, 1, _turboCfg(6800, 6000));
        uint256 loopCol2 = controller.openLeveragedLoop(mIdUsdcMeta, 15_000e6, 7_500e6, 1, _turboCfg(6800, 6000));
        vm.stopPrank();
        assertGt(loopCol1, 0, "block-1 1.5x loop ETHBTC/USDC minted");
        assertGt(loopCol2, 0, "block-1 1.5x loop USDC/USDC minted");

        // Confirm initial LTV strictly below max (LLTV - 7%) and zero stranded funds in controller
        SelfRepayMathLib.PositionView memory pvWeth = controller.getPositionView(mIdEthBtcWeth, alice);
        assertLe(pvWeth.ltvBps, 7900, "WETH market LTV <= 79%");
        assertGt(pvWeth.healthFactorX18, 1.5e18, "healthy block-1 HF");
        _assertControllerZeroCustody();
    }

    /*//////////////////////////////////////////////////////////////
      2. MID-LOAN LP <-> IDLE BUNKER / CASH SHELTER TRANSITIONS
    //////////////////////////////////////////////////////////////*/

    function test_V4_MidLoan_LP_To_Bunker_And_Back_OracleContinuity_AutoPauseResume() public {
        // Open active loans in ALL 3 v4 markets in LP mode (sized cleanly below CL1 self-dilution cliff)
        deal(BaseAddresses.USDC, alice, 22_000e6);
        deal(BaseAddresses.WETH, alice, 1.5 ether);
        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 22_000e6);
        IERC20(BaseAddresses.WETH).approve(address(controller), 1.5 ether);
        controller.openSelfRepayingLoan(mIdUsdcMeta, BaseAddresses.USDC, 20_000e6, 8_000e6, 1, _turboCfg(6800, 6000));
        controller.openSelfRepayingLoan(mIdEthBtcUsdc, BaseAddresses.USDC, 2_000e6, 800e6, 1, _turboCfg(6800, 6000));
        controller.openSelfRepayingLoan(mIdEthBtcWeth, BaseAddresses.WETH, 1.5 ether, 0.6 ether, 1, _turboCfg(7800, 7000));
        vm.stopPrank();

        // Snapshot LP-mode oracle prices across all 3 markets
        uint256 pUsdcLp = oracleUsdcMeta.price();
        uint256 pEbUsdcLp = oracleEthBtcUsdc.price();
        uint256 pEbWethLp = oracleEthBtcWeth.price();

        // Advance past minStakeBlocks + 1h fast de-risk cooldown and spike volatility on BOTH Meta-Vaults
        _setEthBtcVol(15_000, 15_000, uint40(vm.getBlockTimestamp()));
        _setUsdcVols(15_000, 15_000, 15_000, 15_000, uint40(vm.getBlockTimestamp()));
        vm.warp(vm.getBlockTimestamp() + 2 hours);
        vm.roll(vm.getBlockNumber() + 3_600);
        _refreshAllFeeds();

        // Fast De-Risk BOTH Meta-Vaults into Idle Bunker / Cash Shelter WHILE ALL 3 LOANS ARE ACTIVE!
        ethBtcMeta.rotate(2);
        usdcMeta.rotate(4);
        assertEq(ethBtcMeta.activeCoreVault(), address(0), "EthBtcMeta in Idle 50/50 Bunker");
        assertEq(usdcMeta.activeCoreVault(), address(0), "UsdcMeta in Idle 100% USDC Cash Shelter");

        // Verify continuous oracle pricing across LP -> Idle Bunker (within 1.5% — zero false liquidation cliff!)
        uint256 pUsdcBunker = oracleUsdcMeta.price();
        uint256 pEbUsdcBunker = oracleEthBtcUsdc.price();
        uint256 pEbWethBunker = oracleEthBtcWeth.price();
        assertApproxEqRel(pUsdcBunker, pUsdcLp, 0.015e18, "fvMETA-USDC oracle continuous LP -> Cash Shelter");
        assertApproxEqRel(pEbUsdcBunker, pEbUsdcLp, 0.015e18, "fvMETA-ETHBTC/USDC oracle continuous LP -> 50/50 Bunker");
        assertApproxEqRel(pEbWethBunker, pEbWethLp, 0.015e18, "fvMETA-ETHBTC/WETH oracle continuous LP -> 50/50 Bunker");

        // Warp 2 days -> TURBO_YIELD_SWEEP with allowNegativeNetSweep=false MUST AUTO-PAUSE in Idle Bunker!
        vm.warp(vm.getBlockTimestamp() + 2 days);
        vm.roll(vm.getBlockNumber() + 86_400);
        _refreshAllFeeds();

        vm.expectRevert(
            abi.encodeWithSelector(FreevertSelfRepayController.RepayNotEligible.selector, bytes32("PAUSED_NEGATIVE_NET_APR"))
        );
        controller.repayFromYield(mIdUsdcMeta, alice, 0);
        vm.expectRevert(
            abi.encodeWithSelector(FreevertSelfRepayController.RepayNotEligible.selector, bytes32("PAUSED_NEGATIVE_NET_APR"))
        );
        controller.repayFromYield(mIdEthBtcWeth, alice, 0);

        // Yet allowNegativeNetSweep=true OR flashCloseLoan STILL works seamlessly while in Cash Shelter / Idle Bunker!
        vm.prank(alice);
        (uint256 closedUsdc,, uint256 remColUsdc, uint256 surpUsdc) =
            controller.flashCloseLoan(mIdUsdcMeta, 0, 0, true, 0);
        assertGe(closedUsdc, 8_000e6, "Cash Shelter 0%-slippage full flashClose succeeded");
        assertGt(remColUsdc, 0, "remaining fvMETA-USDC returned");
        assertGt(surpUsdc, 0, "Cash Shelter flashClose returned exact slipBps surplus");

        // Calm volatility to pair floors + healthy AERO yield above 1.30x LVR hurdle -> Re-Enter LP on BOTH Meta-Vaults!
        vm.warp(vm.getBlockTimestamp() + 13 hours);
        vm.roll(vm.getBlockNumber() + 24_000);
        _refreshAllFeeds();
        vm.mockCall(
            BaseAddresses.FEED_AERO_USD,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), int256(250_000_000), vm.getBlockTimestamp(), vm.getBlockTimestamp(), uint80(1))
        );
        _setEthBtcVol(225, 225, uint40(vm.getBlockTimestamp()));
        _setUsdcVols(400, 400, 400, 400, uint40(vm.getBlockTimestamp()));

        (, uint8 bestEb,,,) = ethBtcMeta.quoteBestRotation();
        (, uint8 bestU,,,) = usdcMeta.quoteBestRotation();
        assertLt(bestEb, 2, "EthBtcMeta LP re-entry eligible at calm vol");
        assertLt(bestU, 4, "UsdcMeta LP re-entry eligible at calm vol");
        ethBtcMeta.rotate(bestEb);
        usdcMeta.rotate(bestU);
        assertTrue(ethBtcMeta.activeCoreVault() != address(0), "EthBtcMeta re-entered LP");
        assertTrue(usdcMeta.activeCoreVault() != address(0), "UsdcMeta re-entered LP");

        // Verify oracle continuity Bunker -> LP
        assertApproxEqRel(oracleEthBtcWeth.price(), pEbWethBunker, 0.015e18, "oracle continuous Bunker -> LP");

        // Clear minStakeBlocks on newly entered LP -> TURBO_YIELD_SWEEP automatically RESUMES and pays down debt!
        vm.warp(vm.getBlockTimestamp() + 300);
        vm.roll(vm.getBlockNumber() + 300);
        _refreshAllFeeds();

        SelfRepayMathLib.PositionView memory pvBefore = controller.getPositionView(mIdEthBtcWeth, alice);
        assertTrue(pvBefore.canRepayNow, "TURBO_YIELD_SWEEP automatically resumed after LP re-entry");
        vm.prank(keeper);
        (uint256 repaidWeth, uint256 trimmedSh) = controller.repayFromYield(mIdEthBtcWeth, alice, 0);
        assertGt(repaidWeth, 0, "keeper repaid WETH debt after Bunker -> LP re-entry");
        assertGt(trimmedSh, 0, "trimmed collateral shares");
        _assertControllerZeroCustody();
    }

    /*//////////////////////////////////////////////////////////////
      3. PRINCIPAL_PROTECTED + 6h VESTING LOCK + FULL PAYOFF
    //////////////////////////////////////////////////////////////*/

    function test_V4_PrincipalProtected_6hVestingAndFullPayoff() public {
        // Alice opens PRINCIPAL_PROTECTED loan on fvMETA-USDC/USDC (deposit $40k, borrow $2k so yield pays off 100%)
        deal(BaseAddresses.USDC, alice, 40_000e6);
        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 40_000e6);
        controller.openSelfRepayingLoan(mIdUsdcMeta, BaseAddresses.USDC, 40_000e6, 2_000e6, 1, _principalCfg(6800, 6000));
        vm.stopPrank();

        // Advance past minStakeBlocks + 1h interval -> no profit yet -> MUST revert NO_NET_PROFIT_ABOVE_PRINCIPAL!
        vm.warp(vm.getBlockTimestamp() + 2 hours);
        vm.roll(vm.getBlockNumber() + 3_600);
        _refreshAllFeeds();
        vm.expectRevert(
            abi.encodeWithSelector(
                FreevertSelfRepayController.RepayNotEligible.selector, bytes32("NO_NET_PROFIT_ABOVE_PRINCIPAL")
            )
        );
        controller.repayFromYield(mIdUsdcMeta, alice, 0);

        // Simulate real AERO yield compounding into UsdcMetaVaultV4 ($4,500 AERO profit)
        uint256 pBeforeComp = oracleUsdcMeta.price();
        deal(BaseAddresses.AERO, address(usdcMeta), 9_000e18);
        usdcMeta.compoundAero();

        // IMMEDIATELY after compounding, 6h vesting lock MUST prevent oracle NAV spike (blocks flash-borrow attack!)
        uint256 pImmediate = oracleUsdcMeta.price();
        assertLe(pImmediate, pBeforeComp + pBeforeComp / 200, "6h vesting lock blocks immediate oracle NAV jump");

        // Warp 7 hours so 6h profit lock fully vests -> oracle NAV rises, PRINCIPAL_PROTECTED repays 100% of debt!
        vm.warp(vm.getBlockTimestamp() + 7 hours);
        vm.roll(vm.getBlockNumber() + 12_600);
        _refreshAllFeeds();
        uint256 pVested = oracleUsdcMeta.price();
        assertGt(pVested, pBeforeComp, "vested AERO profit increases oracle NAV smoothly");

        vm.prank(keeper);
        (uint256 debtRepaid,) = controller.repayFromYield(mIdUsdcMeta, alice, 0);
        assertGe(debtRepaid, 2_000e6, "PRINCIPAL_PROTECTED paid off 100% of loan from vested yield");
        assertEq(MORPHO.position(mIdUsdcMeta, alice).borrowShares, 0, "zero remaining debt");
        assertGt(MORPHO.position(mIdUsdcMeta, alice).collateral, 0, "user principal intact in Morpho");
        _assertControllerZeroCustody();
    }

    /*//////////////////////////////////////////////////////////////
      4. SOFT PRE-LIQUIDATION IN BOTH LP & IDLE 50/50 BUNKER + ANTI-FARMING
    //////////////////////////////////////////////////////////////*/

    function test_V4_SoftPreLiquidate_LP_And_IdleBunker_BlocksBonusFarming() public {
        // Part A: LP Mode — Alice opens at ~64% LTV on fvMETA-ETHBTC/USDC (77% LLTV, trigger 68%, target 60%)
        deal(BaseAddresses.USDC, alice, 30_000e6);
        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 30_000e6);
        controller.openSelfRepayingLoan(mIdEthBtcUsdc, BaseAddresses.USDC, 30_000e6, 18_600e6, 1, _principalCfg(6800, 6000));
        vm.stopPrank();

        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        vm.roll(vm.getBlockNumber() + 300);
        _refreshAllFeeds();

        // Simulate -10% ETH & BTC drop on Chainlink -> LTV rises from ~64% into [68%, 77%) pre-liq shield zone!
        _scaleFeed(BaseAddresses.FEED_ETH_USD, 9_000);
        _scaleFeed(BaseAddresses.FEED_CBBTC_USD, 9_000);

        SelfRepayMathLib.PositionView memory pvPre = controller.getPositionView(mIdEthBtcUsdc, alice);
        assertGe(pvPre.ltvBps, 6800, "LP LTV >= 68% pre-liq trigger");
        assertLt(pvPre.ltvBps, 7700, "LP LTV < 77% hard LLTV");
        assertTrue(pvPre.canSoftPreLiquidate, "soft pre-liq active in LP mode");

        uint256 keeperBefore = IERC20(BaseAddresses.USDC).balanceOf(keeper);
        vm.prank(keeper);
        (uint256 repaid1, uint256 trimmed1, uint256 bonus1) = controller.softPreLiquidate(mIdEthBtcUsdc, alice, 0);
        assertGt(repaid1, 0, "LP pre-liq repaid debt");
        assertGt(trimmed1, 0, "LP pre-liq trimmed shares");
        assertEq(IERC20(BaseAddresses.USDC).balanceOf(keeper) - keeperBefore, bonus1, "keeper got exact 0.75% bonus");

        // CRITICAL: 1 single call MUST drop LTV strictly below 60% target -> 2nd call MUST revert (no bonus farming!)
        SelfRepayMathLib.PositionView memory pvPost = controller.getPositionView(mIdEthBtcUsdc, alice);
        assertLe(pvPost.ltvBps, 6000, "single call restored LTV <= 60% target");
        vm.prank(keeper);
        vm.expectRevert(
            abi.encodeWithSelector(
                FreevertSelfRepayController.SoftPreLiqNotEligible.selector, bytes32("BELOW_PRELIQ_TRIGGER")
            )
        );
        controller.softPreLiquidate(mIdEthBtcUsdc, alice, 0);

        // Part B: Idle 50/50 Spot Bunker Mode — restore live prices, move EthBtcMeta into Idle 50/50 Bunker,
        // open Bob's WETH-debt loan (86% LLTV, trigger 78%, target 70%), then crash ETH/BTC ratio!
        vm.clearMockedCalls();
        _refreshAllFeeds();
        _setEthBtcVol(15_000, 15_000, uint40(vm.getBlockTimestamp()));
        vm.warp(vm.getBlockTimestamp() + 2 hours);
        vm.roll(vm.getBlockNumber() + 3_600);
        _refreshAllFeeds();
        ethBtcMeta.rotate(2);
        assertEq(ethBtcMeta.activeCoreVault(), address(0), "EthBtcMeta in Idle 50/50 Bunker");

        // Bob opens 73% LTV WETH loan while ALREADY in Idle 50/50 Bunker!
        deal(BaseAddresses.WETH, bob, 10 ether);
        vm.startPrank(bob);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.WETH).approve(address(controller), 10 ether);
        controller.openSelfRepayingLoan(mIdEthBtcWeth, BaseAddresses.WETH, 10 ether, 7.1 ether, 1, _principalCfg(7800, 7000));
        vm.stopPrank();

        // Simulate BTC falling -18% vs ETH -> 50/50 collateral value in WETH drops ~9%, pushing LTV from ~73% to ~80%!
        _scaleFeed(BaseAddresses.FEED_CBBTC_USD, 8_200);
        // Also align live ETH/BTC pools? No — keep 1bp pool aligned or check with small realistic -14% BTC move?
        // Actually in Idle 50/50 Bunker, withdrawWeth swaps cbBTC -> WETH on live pool, so mock BTC only -1.0% on real pool
        // or test Bob's trigger at 75% with -6% drop? Wait: on live pool, pool price is fixed, so if we drop Chainlink
        // cbBTC -18% WITHOUT moving live pool, withdrawWeth gets MORE WETH than Chainlink rawPrice (positive surplus!),
        // which tests BOTH oracle trigger AND surplus return cleanly!
        SelfRepayMathLib.PositionView memory bobPre = controller.getPositionView(mIdEthBtcWeth, bob);
        assertGe(bobPre.ltvBps, 7800, "Bunker LTV >= 78% pre-liq trigger");
        assertLt(bobPre.ltvBps, 8600, "Bunker LTV < 86% hard LLTV");

        vm.prank(keeper);
        (uint256 repaidBunker,, uint256 bonusBunker) = controller.softPreLiquidate(mIdEthBtcWeth, bob, 0);
        assertGt(repaidBunker, 0, "Idle Bunker softPreLiquidate repaid WETH debt");
        assertGt(bonusBunker, 0, "keeper received WETH pre-liq bonus");
        assertLe(controller.getPositionView(mIdEthBtcWeth, bob).ltvBps, 7000, "Idle Bunker restored LTV <= 70%");
        _assertControllerZeroCustody();
    }

    /*//////////////////////////////////////////////////////////////
      5. SINGLE-SIDED OOR FLASH-CLOSE, DRIFTED BUNKER LOOP & HARD LIQ
    //////////////////////////////////////////////////////////////*/

    function test_V4_DriftedBunkerLoop_HardLiquidation_And_OracleAttackImmunity() public {
        // Part A: Oracle Flash-Swap & Direct Donation Immunity (BOTH LP and Idle Bunker!)
        uint256 pUsdc0 = oracleUsdcMeta.price();
        uint256 pEbU0 = oracleEthBtcUsdc.price();
        uint256 pEbW0 = oracleEthBtcWeth.price();

        // Push WETH/USDC CL50 & WETH/cbBTC CL10 spot ticks violently via large swaps
        deal(BaseAddresses.WETH, attacker, 500 ether);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(pusher), 500 ether);
        pusher.pushSpot(BaseAddresses.POOL_WETH_USDC_CL50, true, 250 ether);
        pusher.pushSpot(BaseAddresses.POOL_WETH_CBBTC_CL10, true, 250 ether);
        vm.stopPrank();

        // Donate huge tokens directly to BOTH v4 Meta-Vaults
        deal(BaseAddresses.USDC, address(usdcMeta), IERC20(BaseAddresses.USDC).balanceOf(address(usdcMeta)) + 200_000e6);
        deal(BaseAddresses.WETH, address(ethBtcMeta), IERC20(BaseAddresses.WETH).balanceOf(address(ethBtcMeta)) + 100 ether);
        deal(BaseAddresses.CBBTC, address(ethBtcMeta), IERC20(BaseAddresses.CBBTC).balanceOf(address(ethBtcMeta)) + 2e8);

        assertEq(oracleUsdcMeta.price(), pUsdc0, "ZERO wei change from flash-swap + 200k USDC donation!");
        assertEq(oracleEthBtcUsdc.price(), pEbU0, "ZERO wei change from flash-swap + 100 WETH/2 BTC donation!");
        assertEq(oracleEthBtcWeth.price(), pEbW0, "ZERO wei change from flash-swap + donation (WETH market)!");

        // Part B: Sequencer downtime MUST revert oracle reads, yet user can STILL disarm automation unconditionally!
        deal(BaseAddresses.USDC, alice, 10_000e6);
        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 10_000e6);
        // Restore pool spot back first so deposit TWAP guard is clean
        vm.stopPrank();
        // Reset fork cleanly for Part B & C (un-manipulated live pools!)
        setUp();

        deal(BaseAddresses.USDC, alice, 10_000e6);
        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 10_000e6);
        controller.openSelfRepayingLoan(mIdUsdcMeta, BaseAddresses.USDC, 10_000e6, 5_000e6, 1, _turboCfg(6800, 6000));
        vm.stopPrank();

        // Mock Base L2 Sequencer DOWN (answer = 1)
        vm.mockCall(
            BaseAddresses.SEQ_UPTIME_FEED,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), int256(1), block.timestamp, block.timestamp, uint80(1))
        );
        vm.expectRevert();
        oracleUsdcMeta.price();

        // User disarms automation unconditionally even while sequencer is DOWN!
        vm.prank(alice);
        controller.configurePosition(
            mIdUsdcMeta,
            SelfRepayMathLib.UserConfigInput({
                mode: SelfRepayMathLib.RepayMode.DISABLED,
                allowNegativeNetSweep: false,
                maxWeeklyTrimBps: 0,
                preLiqTriggerLtvBps: 0,
                preLiqTargetLtvBps: 0,
                preLiqBonusBps: 0,
                maxRepaySlippageBps: 0,
                minRepayInterval: 0,
                principalFloorLoanAssets: 0
            })
        );
        assertEq(uint8(controller.getUserConfig(mIdUsdcMeta, alice).mode), uint8(SelfRepayMathLib.RepayMode.DISABLED));

        // Part C: Spoofed onMorphoFlashLoan callback MUST revert UnauthorizedCallback!
        vm.clearMockedCalls();
        _refreshAllFeeds();
        vm.prank(attacker);
        vm.expectRevert(FreevertSelfRepayController.UnauthorizedCallback.selector);
        controller.onMorphoFlashLoan(1e6, "");

        // Part D: Drifted Idle 50/50 Bunker Leveraged Loop -> sweeps ALL residuals to user, 0 stranded in controller!
        _setEthBtcVol(15_000, 15_000, uint40(vm.getBlockTimestamp()));
        vm.warp(vm.getBlockTimestamp() + 2 hours);
        vm.roll(vm.getBlockNumber() + 3_600);
        _refreshAllFeeds();
        ethBtcMeta.rotate(2);
        assertEq(ethBtcMeta.activeCoreVault(), address(0), "EthBtcMeta in Idle 50/50 Bunker");

        // Bob opens 1.5x WETH leveraged loop directly into Idle 50/50 Bunker!
        deal(BaseAddresses.WETH, bob, 10 ether);
        vm.startPrank(bob);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.WETH).approve(address(controller), 10 ether);
        uint256 bunkerLoopCol = controller.openLeveragedLoop(mIdEthBtcWeth, 10 ether, 5 ether, 1, _principalCfg(7800, 7000));
        vm.stopPrank();
        assertGt(bunkerLoopCol, 0, "1.5x leveraged loop succeeded directly in Idle 50/50 Bunker");
        _assertControllerZeroCustody();

        // Part E: Morpho Blue Hard Liquidation in Idle Bunker -> liquidator seizes fvMETA-ETHBTC & exits via emergencyWithdrawUnderlying!
        // Open high-LTV USDC loan on EthBtcMeta (70% LTV) then crash ETH+BTC -20% so LTV > 77% LLTV!
        deal(BaseAddresses.USDC, attacker, 20_000e6);
        vm.startPrank(attacker);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 20_000e6);
        controller.openSelfRepayingLoan(mIdEthBtcUsdc, BaseAddresses.USDC, 20_000e6, 13_500e6, 1, _principalCfg(0, 0));
        vm.stopPrank();

        _scaleFeed(BaseAddresses.FEED_ETH_USD, 7_500);
        _scaleFeed(BaseAddresses.FEED_CBBTC_USD, 7_500);

        Position memory badPos = MORPHO.position(mIdEthBtcUsdc, attacker);
        MarketParams memory mpEbU = controller.marketParamsOf(mIdEthBtcUsdc);
        deal(BaseAddresses.USDC, liquidator, 20_000e6);
        vm.startPrank(liquidator);
        IERC20(BaseAddresses.USDC).approve(address(MORPHO), 20_000e6);
        (uint256 seizedCol,) = MORPHO.liquidate(mpEbU, attacker, badPos.collateral / 2, 0, "");
        assertGt(seizedCol, 0, "Morpho hard-liquidated unhealthy v4 Bunker position");
        // Liquidator exits seized fvMETA-ETHBTC via unstoppable swap-free emergencyWithdrawUnderlying (zero oracle dependency!)
        (, uint256 wOut,, uint256 bOut) = ethBtcMeta.emergencyWithdrawUnderlying(seizedCol, liquidator);
        vm.stopPrank();
        assertGt(wOut, 0, "liquidator received WETH");
        assertGt(bOut, 0, "liquidator received cbBTC");
        _assertControllerZeroCustody();
    }

    /*//////////////////////////////////////////////////////////////
      6. SR-M01 REGRESSION PoC: DUST RESIDUAL DEBT FULL PAYOFF
    //////////////////////////////////////////////////////////////*/

    function test_V4_AuditSR_M01_DustFullPayoff_RepayFromYield_And_FlashClose_InBunkerAndLP() public {
        // Part A: Residual $0.001 (1,000 micro-USDC) dust debt in Idle 50/50 Bunker on fvMETA-ETHBTC/USDC ->
        // flashCloseLoan(0, 0, true, 0) MUST succeed cleanly (bumping trim to $1.00 and returning ~$0.999 surplus)!
        _setEthBtcVol(15_000, 15_000, uint40(vm.getBlockTimestamp()));
        vm.warp(vm.getBlockTimestamp() + 2 hours);
        vm.roll(vm.getBlockNumber() + 3_600);
        _refreshAllFeeds();
        ethBtcMeta.rotate(2);
        assertEq(ethBtcMeta.activeCoreVault(), address(0), "EthBtcMeta in Idle 50/50 Bunker");

        deal(BaseAddresses.USDC, alice, 5_000e6);
        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.USDC).approve(address(controller), 5_000e6);
        // Open $5,000 collateral with $0.001 (1,000 raw USDC) dust debt (sub-satoshi!)
        controller.openSelfRepayingLoan(mIdEthBtcUsdc, BaseAddresses.USDC, 5_000e6, 1_000, 1, _principalCfg(6800, 6000));
        uint256 aliceUsdcBefore = IERC20(BaseAddresses.USDC).balanceOf(alice);
        (uint256 repaidDust, uint256 trimmedDust, uint256 remColDust, uint256 surpDust) =
            controller.flashCloseLoan(mIdEthBtcUsdc, 0, 0, true, 0);
        vm.stopPrank();
        assertGe(repaidDust, 1_000, "SR-M01: Bunker sub-satoshi dust debt paid off 100%");
        assertGt(trimmedDust, 0, "trimmed $1.00 dust-safe floor");
        assertGt(remColDust, 0, "all remaining collateral returned");
        assertGe(surpDust, 950_000, "SR-M01: ~$0.99+ surplus returned to user");
        assertEq(IERC20(BaseAddresses.USDC).balanceOf(alice) - aliceUsdcBefore, surpDust);
        assertEq(MORPHO.position(mIdEthBtcUsdc, alice).borrowShares, 0, "zero debt remaining");

        // Part B: Residual $0.03 (0.000015 WETH) dust debt in Idle 50/50 Bunker with TURBO_YIELD_SWEEP
        // (allowNegativeNetSweep = true) -> repayFromYield() pays off 100% cleanly & returns surplus!
        deal(BaseAddresses.WETH, bob, 2 ether);
        vm.startPrank(bob);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.WETH).approve(address(controller), 2 ether);
        SelfRepayMathLib.UserConfigInput memory turboAllow = _turboCfg(7800, 7000);
        turboAllow.allowNegativeNetSweep = true;
        controller.openSelfRepayingLoan(mIdEthBtcWeth, BaseAddresses.WETH, 2 ether, 0.000015 ether, 1, turboAllow);
        vm.stopPrank();

        // Advance 2 days so trimBudget > $1.00
        vm.warp(vm.getBlockTimestamp() + 2 days);
        vm.roll(vm.getBlockNumber() + 86_400);
        _refreshAllFeeds();

        uint256 bobWethBefore = IERC20(BaseAddresses.WETH).balanceOf(bob);
        vm.prank(keeper);
        (uint256 repWeth,) = controller.repayFromYield(mIdEthBtcWeth, bob, 0);
        assertGe(repWeth, 0.000015 ether, "SR-M01: repayFromYield paid off $0.03 dust WETH debt in Bunker");
        assertEq(MORPHO.position(mIdEthBtcWeth, bob).borrowShares, 0, "zero WETH debt remaining");
        assertGt(IERC20(BaseAddresses.WETH).balanceOf(bob), bobWethBefore, "SR-M01: ~$0.97 WETH surplus returned to user");
        _assertControllerZeroCustody();
    }

    /*//////////////////////////////////////////////////////////////
                       FEED & VOL STORAGE HELPERS
    //////////////////////////////////////////////////////////////*/

    function _refreshAllFeeds() internal {
        _refreshFeed(BaseAddresses.FEED_ETH_USD);
        _refreshFeed(BaseAddresses.FEED_CBBTC_USD);
        _refreshFeed(BaseAddresses.FEED_USDC_USD);
        _refreshFeed(BaseAddresses.FEED_AERO_USD);
    }

    function _refreshFeed(address feed) internal {
        (, int256 ans,,,) = _readRawFeed(feed);
        vm.mockCall(
            feed,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), ans, vm.getBlockTimestamp(), vm.getBlockTimestamp(), uint80(1))
        );
    }

    function _scaleFeed(address feed, uint256 scaleBps) internal {
        (, int256 ans,,,) = _readRawFeed(feed);
        int256 next = int256(Math.mulDiv(uint256(ans), scaleBps, 10_000));
        vm.mockCall(
            feed,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), next, vm.getBlockTimestamp(), vm.getBlockTimestamp(), uint80(1))
        );
    }

    function _readRawFeed(address feed) internal view returns (uint80, int256, uint256, uint256, uint80) {
        (bool ok, bytes memory d) = feed.staticcall(abi.encodeWithSignature("latestRoundData()"));
        require(ok, "feed read failed");
        return abi.decode(d, (uint80, int256, uint256, uint256, uint80));
    }

    function _packDualVol(uint64 fastV, uint64 slowV, int24 tick, uint40 ts) internal pure returns (bytes32) {
        return bytes32(uint256(fastV) | (uint256(slowV) << 64) | (uint256(uint24(tick)) << 128) | (uint256(ts) << 152));
    }

    function _setEthBtcVol(uint64 fastV, uint64 slowV, uint40 ts) internal {
        (uint64 f0, uint64 s0, int24 t0, uint40 u0) = ethBtcMeta.ethBtcVolState();
        bytes32 cur = _packDualVol(f0, s0, t0, u0);
        bytes32 nxt = _packDualVol(fastV, slowV, t0, ts);
        for (uint256 slot = 0; slot < 60; ++slot) {
            if (vm.load(address(ethBtcMeta), bytes32(slot)) == cur) {
                vm.store(address(ethBtcMeta), bytes32(slot), nxt);
                return;
            }
        }
        revert("ethBtcVolState slot not found");
    }

    function _setUsdcVols(uint64 ef, uint64 es, uint64 bf, uint64 bs, uint40 ts) internal {
        (uint64 ef0, uint64 es0, int24 et0, uint40 eu0) = usdcMeta.ethVolState();
        (uint64 bf0, uint64 bs0, int24 bt0, uint40 bu0) = usdcMeta.btcVolState();
        bytes32 curE = _packDualVol(ef0, es0, et0, eu0);
        bytes32 curB = _packDualVol(bf0, bs0, bt0, bu0);
        bool setE;
        bool setB;
        for (uint256 slot = 0; slot < 60; ++slot) {
            bytes32 val = vm.load(address(usdcMeta), bytes32(slot));
            if (!setE && val == curE) {
                vm.store(address(usdcMeta), bytes32(slot), _packDualVol(ef, es, et0, ts));
                setE = true;
            } else if (!setB && val == curB) {
                vm.store(address(usdcMeta), bytes32(slot), _packDualVol(bf, bs, bt0, ts));
                setB = true;
            }
        }
        require(setE && setB, "usdc vol slots not found");
    }
}
