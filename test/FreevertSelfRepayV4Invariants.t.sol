// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {BaseAddresses} from "../src/BaseAddresses.sol";
import {ICLPool} from "../src/interfaces/IAeroCL.sol";
import {
    FeedConfig,
    OracleTier,
    StrategyParams,
    VaultDeploymentArgs,
    YieldModeConfig
} from "../src/interfaces/IAeroALM.sol";

import {CoreVaultLogicV4Lib} from "../src/v4/CoreVaultLogicV4Lib.sol";
import {CoreVaultV4} from "../src/v4/CoreVaultV4.sol";
import {EthBtcMetaVaultV4} from "../src/v4/EthBtcMetaVaultV4.sol";
import {UsdcMetaVaultV4} from "../src/v4/UsdcMetaVaultV4.sol";

import {Id, IMorpho, MarketParams, MorphoBaseAddresses, Position} from "../src/lending/IMorphoBlue.sol";
import {FreevertMetaOracle} from "../src/lending/FreevertMetaOracle.sol";
import {SelfRepayMathLib} from "../src/lending/SelfRepayMathLib.sol";
import {FreevertSelfRepayController} from "../src/lending/FreevertSelfRepayController.sol";

contract SelfRepayV4Handler is Test {
    IMorpho public constant MORPHO = IMorpho(MorphoBaseAddresses.MORPHO_BLUE);

    EthBtcMetaVaultV4 public ebMeta;
    UsdcMetaVaultV4 public uMeta;
    FreevertSelfRepayController public ctrl;
    Id public mIdU;
    Id public mIdEbU;
    Id public mIdEbW;

    address[] public users;
    uint256 public donatedCtrlUsdc;
    uint256 public donatedCtrlWeth;

    constructor(EthBtcMetaVaultV4 _eb, UsdcMetaVaultV4 _u, FreevertSelfRepayController _ctrl) {
        ebMeta = _eb;
        uMeta = _u;
        ctrl = _ctrl;
        mIdU = _ctrl.MARKET_ID_USDC_META();
        mIdEbU = _ctrl.MARKET_ID_ETHBTC_USDC();
        mIdEbW = _ctrl.MARKET_ID_ETHBTC_WETH();

        users.push(makeAddr("srUser0"));
        users.push(makeAddr("srUser1"));
        users.push(makeAddr("srUser2"));
        for (uint256 i = 0; i < users.length; ++i) {
            vm.prank(users[i]);
            MORPHO.setAuthorization(address(ctrl), true);
        }
    }

    function _user(uint256 seed) internal view returns (address) {
        return users[seed % users.length];
    }

    function openUsdcLoan(uint256 uSeed, uint256 depAmt, uint256 ltvPct, bool turbo) external {
        address u = _user(uSeed);
        depAmt = bound(depAmt, 500e6, 20_000e6);
        ltvPct = bound(ltvPct, 10, 55);
        uint256 borrowAmt = (depAmt * ltvPct) / 100;
        deal(BaseAddresses.USDC, u, depAmt);
        vm.startPrank(u);
        IERC20(BaseAddresses.USDC).approve(address(ctrl), depAmt);
        SelfRepayMathLib.UserConfigInput memory cfg = SelfRepayMathLib.UserConfigInput({
            mode: turbo ? SelfRepayMathLib.RepayMode.TURBO_YIELD_SWEEP : SelfRepayMathLib.RepayMode.PRINCIPAL_PROTECTED,
            allowNegativeNetSweep: true,
            maxWeeklyTrimBps: turbo ? 250 : 0,
            preLiqTriggerLtvBps: 6800,
            preLiqTargetLtvBps: 6000,
            preLiqBonusBps: 75,
            maxRepaySlippageBps: 150,
            minRepayInterval: 3_600,
            principalFloorLoanAssets: 0
        });
        try ctrl.openSelfRepayingLoan(mIdU, BaseAddresses.USDC, depAmt, borrowAmt, 1, cfg) {} catch {}
        vm.stopPrank();
    }

    function openWethLoan(uint256 uSeed, uint256 depAmt, uint256 ltvPct, bool turbo) external {
        address u = _user(uSeed);
        depAmt = bound(depAmt, 0.5 ether, 5 ether);
        ltvPct = bound(ltvPct, 10, 60);
        uint256 borrowAmt = (depAmt * ltvPct) / 100;
        deal(BaseAddresses.WETH, u, depAmt);
        vm.startPrank(u);
        IERC20(BaseAddresses.WETH).approve(address(ctrl), depAmt);
        SelfRepayMathLib.UserConfigInput memory cfg = SelfRepayMathLib.UserConfigInput({
            mode: turbo ? SelfRepayMathLib.RepayMode.TURBO_YIELD_SWEEP : SelfRepayMathLib.RepayMode.PRINCIPAL_PROTECTED,
            allowNegativeNetSweep: true,
            maxWeeklyTrimBps: turbo ? 250 : 0,
            preLiqTriggerLtvBps: 7800,
            preLiqTargetLtvBps: 7000,
            preLiqBonusBps: 75,
            maxRepaySlippageBps: 150,
            minRepayInterval: 3_600,
            principalFloorLoanAssets: 0
        });
        try ctrl.openSelfRepayingLoan(mIdEbW, BaseAddresses.WETH, depAmt, borrowAmt, 1, cfg) {} catch {}
        vm.stopPrank();
    }

    function openLoopUsdc(uint256 uSeed, uint256 depAmt) external {
        address u = _user(uSeed);
        depAmt = bound(depAmt, 1_000e6, 10_000e6);
        uint256 flashAmt = depAmt / 2;
        deal(BaseAddresses.USDC, u, depAmt);
        vm.startPrank(u);
        IERC20(BaseAddresses.USDC).approve(address(ctrl), depAmt);
        SelfRepayMathLib.UserConfigInput memory cfg = SelfRepayMathLib.UserConfigInput({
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
        try ctrl.openLeveragedLoop(mIdEbU, depAmt, flashAmt, 1, cfg) {} catch {}
        vm.stopPrank();
    }

    function tryRepay(uint256 uSeed, uint8 mSel) external {
        address u = _user(uSeed);
        Id mid = mSel % 3 == 0 ? mIdU : (mSel % 3 == 1 ? mIdEbU : mIdEbW);
        try ctrl.repayFromYield(mid, u, 0) {} catch {}
    }

    function tryFlashClose(uint256 uSeed, uint8 mSel, bool full) external {
        address u = _user(uSeed);
        Id mid = mSel % 3 == 0 ? mIdU : (mSel % 3 == 1 ? mIdEbU : mIdEbW);
        Position memory pos = MORPHO.position(mid, u);
        if (pos.borrowShares == 0) return;
        uint256 repSh = full ? 0 : pos.borrowShares / 2;
        vm.prank(u);
        try ctrl.flashCloseLoan(mid, repSh, 0, full, 0) {} catch {}
    }

    function syncFloor(uint256 uSeed, uint8 mSel) external {
        address u = _user(uSeed);
        Id mid = mSel % 3 == 0 ? mIdU : (mSel % 3 == 1 ? mIdEbU : mIdEbW);
        try ctrl.syncPrincipalFloor(mid, u) {} catch {}
    }

    function donateToVaultsAndWarp(uint256 dt, uint256 wDon, uint256 uDon) external {
        dt = bound(dt, 120, 7_200);
        wDon = bound(wDon, 0.01 ether, 1 ether);
        uDon = bound(uDon, 10e6, 1_000e6);
        deal(BaseAddresses.WETH, address(ebMeta), IERC20(BaseAddresses.WETH).balanceOf(address(ebMeta)) + wDon);
        deal(BaseAddresses.USDC, address(uMeta), IERC20(BaseAddresses.USDC).balanceOf(address(uMeta)) + uDon);

        vm.warp(vm.getBlockTimestamp() + dt);
        vm.roll(vm.getBlockNumber() + dt);
        _refresh(BaseAddresses.FEED_ETH_USD);
        _refresh(BaseAddresses.FEED_CBBTC_USD);
        _refresh(BaseAddresses.FEED_USDC_USD);
        _refresh(BaseAddresses.FEED_AERO_USD);
    }

    function _refresh(address feed) internal {
        (bool ok, bytes memory d) = feed.staticcall(abi.encodeWithSignature("latestRoundData()"));
        if (!ok) return;
        (, int256 ans,,,) = abi.decode(d, (uint80, int256, uint256, uint256, uint80));
        vm.mockCall(
            feed,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), ans, vm.getBlockTimestamp(), vm.getBlockTimestamp(), uint80(1))
        );
    }

    function userCount() external view returns (uint256) {
        return users.length;
    }
}

/// @title FreevertSelfRepayV4InvariantsTest
/// @notice Stateful fuzz invariants across Freevert v4 Meta-Vaults, `FreevertMetaOracle`s, and `FreevertSelfRepayController`.
contract FreevertSelfRepayV4InvariantsTest is StdInvariant, Test {
    IMorpho internal constant MORPHO = IMorpho(MorphoBaseAddresses.MORPHO_BLUE);

    EthBtcMetaVaultV4 internal ebMeta;
    UsdcMetaVaultV4 internal uMeta;
    FreevertMetaOracle internal oUsdc;
    FreevertMetaOracle internal oEbU;
    FreevertMetaOracle internal oEbW;
    FreevertSelfRepayController internal ctrl;
    SelfRepayV4Handler internal handler;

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

    function _deployCore(address pool, int24 hw, bool straddle, int24 db) internal returns (address) {
        address t0 = ICLPool(pool).token0();
        address t1 = ICLPool(pool).token1();
        FeedConfig memory f0 = t0 == BaseAddresses.WETH ? _feedEth() : (t0 == BaseAddresses.CBBTC ? _feedBtc() : _feedUsdc());
        FeedConfig memory f1 = t1 == BaseAddresses.WETH ? _feedEth() : (t1 == BaseAddresses.CBBTC ? _feedBtc() : _feedUsdc());
        return address(
            new CoreVaultV4(
                VaultDeploymentArgs({
                    factory: 0xb4791D48De8C32F1379a047c89b63a6B34233c82,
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
                        halfWidthTicks: hw,
                        twapWindow: 1800,
                        maxDeviationTicks: 50,
                        cooldown: 900,
                        maxSwapBps: 8000,
                        maxSlippageBps: 75,
                        skewK: 0,
                        yieldMode: YieldModeConfig.AUTO,
                        aeroHopPool: address(0),
                        crashDelay: 0,
                        crashVelocityTicks: 0
                    }),
                    name: "CoreV4",
                    symbol: "CV4"
                }),
                CoreVaultLogicV4Lib.V4Config({
                    singleSidedTrailing: true,
                    straddleSingleTick: straddle,
                    trailDeadbandTicks: db,
                    driftCapDuration: 43_200
                })
            )
        );
    }

    function setUp() public {
        string memory rpc = vm.envOr("BASE_FORK_RPC_URL", string("https://base-rpc.publicnode.com"));
        vm.createSelectFork(rpc, 62_640_191);
        vm.roll(block.number + 100);
        vm.warp(block.timestamp + 200);

        address eb1 = _deployCore(BaseAddresses.POOL_WETH_CBBTC_CL1, 100, false, 25);
        address eb10 = _deployCore(BaseAddresses.POOL_WETH_CBBTC_CL10, 100, false, 25);
        address eu50 = _deployCore(BaseAddresses.POOL_WETH_USDC_CL50, 200, false, 50);
        address eu100 = _deployCore(BaseAddresses.POOL_WETH_USDC_CL100, 200, true, 50);
        address bu50 = _deployCore(BaseAddresses.POOL_USDC_CBBTC_CL50, 200, false, 50);
        address bu100 = _deployCore(BaseAddresses.POOL_USDC_CBBTC_CL100, 200, true, 50);

        // Mix one Meta-Vault in Idle 50/50 Bunker (`ebMeta`) and one in active LP (`uMeta`) to fuzz BOTH regimes!
        ebMeta = new EthBtcMetaVaultV4(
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
                candidateCoreVaults: [eb1, eb10],
                initialActiveIndex: 2, // Idle 50/50 Bunker
                feedEth: _feedEth(),
                feedBtc: _feedBtc(),
                feedUsdc: _feedUsdc(),
                feedAero: _feedAero()
            })
        );
        uMeta = new UsdcMetaVaultV4(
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
                candidateCoreVaults: [eu50, eu100, bu50, bu100],
                initialActiveIndex: 0, // Active ETH/USDC CL50 LP
                feedEth: _feedEth(),
                feedBtc: _feedBtc(),
                feedUsdc: _feedUsdc(),
                feedAero: _feedAero()
            })
        );

        address seeder = makeAddr("seeder");
        deal(BaseAddresses.WETH, seeder, 2 ether);
        deal(BaseAddresses.USDC, seeder, 5_000e6);
        vm.startPrank(seeder);
        IERC20(BaseAddresses.WETH).approve(address(ebMeta), 2 ether);
        ebMeta.depositWeth(2 ether, 1, seeder);
        IERC20(BaseAddresses.USDC).approve(address(uMeta), 5_000e6);
        uMeta.depositUsdc(5_000e6, 1, seeder);
        vm.stopPrank();

        oUsdc = new FreevertMetaOracle(address(uMeta), BaseAddresses.USDC, _feedUsdc(), BaseAddresses.SEQ_UPTIME_FEED, 100);
        oEbU = new FreevertMetaOracle(address(ebMeta), BaseAddresses.USDC, _feedUsdc(), BaseAddresses.SEQ_UPTIME_FEED, 100);
        oEbW = new FreevertMetaOracle(address(ebMeta), BaseAddresses.WETH, _feedEth(), BaseAddresses.SEQ_UPTIME_FEED, 100);

        ctrl = new FreevertSelfRepayController(
            MorphoBaseAddresses.MORPHO_BLUE,
            BaseAddresses.USDC,
            BaseAddresses.WETH,
            address(uMeta),
            address(ebMeta),
            MorphoBaseAddresses.ADAPTIVE_CURVE_IRM,
            address(oUsdc),
            address(oEbU),
            address(oEbW),
            MorphoBaseAddresses.LLTV_770,
            MorphoBaseAddresses.LLTV_770,
            MorphoBaseAddresses.LLTV_860
        );

        MORPHO.createMarket(ctrl.marketParamsOf(ctrl.MARKET_ID_USDC_META()));
        MORPHO.createMarket(ctrl.marketParamsOf(ctrl.MARKET_ID_ETHBTC_USDC()));
        MORPHO.createMarket(ctrl.marketParamsOf(ctrl.MARKET_ID_ETHBTC_WETH()));

        address lender = makeAddr("lender");
        vm.startPrank(lender);
        deal(BaseAddresses.USDC, lender, 2_000_000e6);
        IERC20(BaseAddresses.USDC).approve(address(MORPHO), 2_000_000e6);
        MORPHO.supply(ctrl.marketParamsOf(ctrl.MARKET_ID_USDC_META()), 1_000_000e6, 0, lender, "");
        MORPHO.supply(ctrl.marketParamsOf(ctrl.MARKET_ID_ETHBTC_USDC()), 1_000_000e6, 0, lender, "");
        deal(BaseAddresses.WETH, lender, 500 ether);
        IERC20(BaseAddresses.WETH).approve(address(MORPHO), 500 ether);
        MORPHO.supply(ctrl.marketParamsOf(ctrl.MARKET_ID_ETHBTC_WETH()), 500 ether, 0, lender, "");
        vm.stopPrank();

        handler = new SelfRepayV4Handler(ebMeta, uMeta, ctrl);
        targetContract(address(handler));
    }

    function invariant_ControllerZeroCustody() public view {
        assertEq(IERC20(BaseAddresses.USDC).balanceOf(address(ctrl)), 0, "ctrl holds 0 USDC");
        assertEq(IERC20(BaseAddresses.WETH).balanceOf(address(ctrl)), 0, "ctrl holds 0 WETH");
        assertEq(IERC20(BaseAddresses.CBBTC).balanceOf(address(ctrl)), 0, "ctrl holds 0 cbBTC");
        assertEq(IERC20(address(uMeta)).balanceOf(address(ctrl)), 0, "ctrl holds 0 fvMETA-USDC");
        assertEq(IERC20(address(ebMeta)).balanceOf(address(ctrl)), 0, "ctrl holds 0 fvMETA-ETHBTC");
    }

    function invariant_OraclesAlwaysLiveAndHaircutExact() public view {
        (uint256 c1, uint256 r1) = oUsdc.prices();
        (uint256 c2, uint256 r2) = oEbU.prices();
        (uint256 c3, uint256 r3) = oEbW.prices();
        assertGt(c1, 0, "oUsdc > 0");
        assertGt(c2, 0, "oEbU > 0");
        assertGt(c3, 0, "oEbW > 0");
        assertLt(c1, r1, "oUsdc haircut applied");
        assertLt(c2, r2, "oEbU haircut applied");
        assertLt(c3, r3, "oEbW haircut applied");
        assertApproxEqRel(c1, Math.mulDiv(r1, 9_900, 10_000), 1e6, "oUsdc exact 100 bps haircut");
        assertApproxEqRel(c2, Math.mulDiv(r2, 9_900, 10_000), 1e6, "oEbU exact 100 bps haircut");
        assertApproxEqRel(c3, Math.mulDiv(r3, 9_900, 10_000), 1e6, "oEbW exact 100 bps haircut");
    }

    function invariant_FloorConfigConsistency() public view {
        Id[3] memory mids = [ctrl.MARKET_ID_USDC_META(), ctrl.MARKET_ID_ETHBTC_USDC(), ctrl.MARKET_ID_ETHBTC_WETH()];
        uint256 n = handler.userCount();
        for (uint256 i = 0; i < n; ++i) {
            address u = handler.users(i);
            for (uint256 m = 0; m < 3; ++m) {
                SelfRepayMathLib.UserLoanState memory st = ctrl.getUserConfig(mids[m], u);
                if (st.mode != SelfRepayMathLib.RepayMode.PRINCIPAL_PROTECTED) {
                    assertEq(st.principalFloorLoanAssets, 0, "non-PP mode floor == 0");
                    assertEq(st.lastTrackedCollateralShares, 0, "non-PP mode tracked == 0");
                }
                if (st.principalFloorLoanAssets == 0) {
                    assertEq(st.lastTrackedCollateralShares, 0, "zero floor -> zero tracked");
                }
            }
        }
    }
}
