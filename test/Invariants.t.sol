// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IAggregatorV3} from "../src/interfaces/IExternalInfra.sol";
import {
    AeroStreamState,
    IAutoCompoundVault,
    ICoreVault,
    PositionState
} from "../src/interfaces/IAeroALM.sol";

import {BaseAddresses} from "../src/BaseAddresses.sol";
import {CoreVaultDeployer, AutoVaultDeployer} from "../src/Deployers.sol";
import {VaultFactory} from "../src/VaultFactory.sol";
import {VaultRouter} from "../src/VaultRouter.sol";

contract VaultInvariantHandler is Test {
    VaultRouter public immutable router;
    ICoreVault public immutable core;
    IAutoCompoundVault public immutable autoVault;

    address[] public actors;

    constructor(VaultRouter _router, address _core, address _auto) {
        router = _router;
        core = ICoreVault(_core);
        autoVault = IAutoCompoundVault(_auto);

        actors.push(address(0xA11CE));
        actors.push(address(0xB0B));
        actors.push(address(0xCA501));

        for (uint256 i = 0; i < actors.length; ++i) {
            address a = actors[i];
            vm.deal(a, 100 ether);
            deal(BaseAddresses.AERO, a, 1_000_000e18);
            deal(BaseAddresses.USDC, a, 1_000_000e6);
            vm.startPrank(a);
            IERC20(BaseAddresses.AERO).approve(address(router), type(uint256).max);
            IERC20(BaseAddresses.USDC).approve(address(router), type(uint256).max);
            IERC20(_core).approve(address(router), type(uint256).max);
            IERC20(_auto).approve(address(router), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function _refreshFeeds() internal {
        address[4] memory feeds = [
            BaseAddresses.FEED_ETH_USD,
            BaseAddresses.FEED_CBBTC_USD,
            BaseAddresses.FEED_USDC_USD,
            BaseAddresses.FEED_AERO_USD
        ];
        for (uint256 i = 0; i < 4; ++i) {
            (uint80 rId, int256 ans, uint256 sAt,, uint80 ansInR) = IAggregatorV3(feeds[i]).latestRoundData();
            vm.mockCall(
                feeds[i],
                abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
                abi.encode(rId, ans, sAt, block.timestamp, ansInR)
            );
        }
        vm.mockCall(
            BaseAddresses.SEQ_UPTIME_FEED,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(0), block.timestamp - 7 days, block.timestamp, uint80(1))
        );
    }

    function depositDual(uint256 actorSeed, uint256 amtAero, uint256 amtUsdc, bool autoComp) external {
        address a = _actor(actorSeed);
        amtAero = bound(amtAero, 50e18, 5_000e18);
        amtUsdc = bound(amtUsdc, 50e6, 5_000e6);
        _refreshFeeds();

        vm.prank(a);
        try router.depositDual(address(core), autoComp, amtAero, amtUsdc, 0, a) {} catch {}
    }

    function zapSingle(uint256 actorSeed, uint256 amtUsdc, bool autoComp) external {
        address a = _actor(actorSeed);
        amtUsdc = bound(amtUsdc, 100e6, 2_000e6);
        _refreshFeeds();

        vm.prank(a);
        try router.zapInSingleToken(address(core), autoComp, BaseAddresses.USDC, amtUsdc, 75, 0, a) {} catch {}
    }

    function withdrawShares(uint256 actorSeed, uint256 bps, bool fromAuto) external {
        address a = _actor(actorSeed);
        bps = bound(bps, 500, 9_000);
        _refreshFeeds();

        uint256 bal = fromAuto ? autoVault.balanceOf(a) : core.balanceOf(a);
        uint256 toWithdraw = (bal * bps) / 10_000;
        if (toWithdraw == 0) return;

        vm.prank(a);
        try router.withdrawToTokens(address(core), fromAuto, toWithdraw, 0, 0, false, false, a) {} catch {}
    }

    function toggleMode(uint256 actorSeed, bool enableAuto) external {
        address a = _actor(actorSeed);
        uint256 bal = enableAuto ? core.balanceOf(a) : autoVault.balanceOf(a);
        if (bal < 1e12) return;

        vm.prank(a);
        try router.toggleAutoCompound(address(core), enableAuto, bal / 2, a) {} catch {}
    }

    function claimAero(uint256 actorSeed) external {
        address a = _actor(actorSeed);
        vm.prank(a);
        try core.claimRewards(a) {} catch {}
    }

    function donateTokens(uint256 rawAero, uint256 rawUsdc) external {
        rawAero = bound(rawAero, 1e15, 10e18);
        rawUsdc = bound(rawUsdc, 1e4, 10e6);
        deal(BaseAddresses.AERO, address(core), IERC20(BaseAddresses.AERO).balanceOf(address(core)) + rawAero);
        deal(BaseAddresses.USDC, address(core), IERC20(BaseAddresses.USDC).balanceOf(address(core)) + rawUsdc);
    }

    function advanceBlocksAndHarvest(uint256 blocksDelta, uint256 secDelta) external {
        blocksDelta = bound(blocksDelta, 50, 10_000);
        secDelta = bound(secDelta, 100, 7_200);
        vm.roll(block.number + blocksDelta);
        vm.warp(block.timestamp + secDelta);
        _refreshFeeds();

        try core.consolidateStaging() {} catch {}
        try autoVault.harvestAero(address(0), "") {} catch {}
    }
}

contract ProtocolInvariantsTest is StdInvariant, Test {
    VaultFactory internal factory;
    VaultRouter internal router;
    address internal aeroUsdcCore;
    address internal aeroUsdcAuto;
    VaultInvariantHandler internal handler;

    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    function setUp() public {
        vm.createSelectFork("https://mainnet.base.org", 57_548_640);

        CoreVaultDeployer cd = new CoreVaultDeployer();
        AutoVaultDeployer ad = new AutoVaultDeployer();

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
                coreDeployer: address(cd),
                autoDeployer: address(ad),
                flagshipPoolEthUsdc: BaseAddresses.POOL_WETH_USDC_CL100,
                flagshipPoolBtcUsdc: BaseAddresses.POOL_USDC_CBBTC_CL100,
                flagshipPoolEthBtc: BaseAddresses.POOL_WETH_CBBTC_CL10,
                feeds: BaseAddresses.canonicalFeedsArray()
            })
        );

        router = new VaultRouter(address(factory), BaseAddresses.WETH, BaseAddresses.PERMIT2);
        (aeroUsdcCore, aeroUsdcAuto) = factory.createVault(
            BaseAddresses.POOL_AERO_USDC_CL100, BaseAddresses.flagshipEthUsdcParams(), "AeroALM AERO/USDC", "almAERO-USDC"
        );

        handler = new VaultInvariantHandler(router, aeroUsdcCore, aeroUsdcAuto);

        // Settle 30m TWAP window at forked block's spot price before initial seed
        vm.warp(block.timestamp + 1801);
        address[4] memory feeds = [
            BaseAddresses.FEED_ETH_USD,
            BaseAddresses.FEED_CBBTC_USD,
            BaseAddresses.FEED_USDC_USD,
            BaseAddresses.FEED_AERO_USD
        ];
        for (uint256 i = 0; i < 4; ++i) {
            (uint80 rId, int256 ans, uint256 sAt,, uint80 ansInR) = IAggregatorV3(feeds[i]).latestRoundData();
            vm.mockCall(
                feeds[i],
                abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
                abi.encode(rId, ans, sAt, block.timestamp, ansInR)
            );
        }
        vm.mockCall(
            BaseAddresses.SEQ_UPTIME_FEED,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(0), block.timestamp - 7 days, block.timestamp, uint80(1))
        );

        // Seed initial position
        address seeder = makeAddr("aeroAlmInvariantSeeder_v4");
        deal(BaseAddresses.AERO, seeder, 10_000e18);
        deal(BaseAddresses.USDC, seeder, 10_000e6);
        vm.startPrank(seeder);
        IERC20(BaseAddresses.AERO).approve(address(router), type(uint256).max);
        IERC20(BaseAddresses.USDC).approve(address(router), type(uint256).max);
        router.depositDual(aeroUsdcCore, false, 2_000e18, 2_000e6, 1, seeder);
        vm.stopPrank();

        targetContract(address(handler));
    }

    function invariant_CoreAndAutoVaultSolvencyAndZeroLeakage() public view {
        ICoreVault cv = ICoreVault(aeroUsdcCore);
        IAutoCompoundVault av = IAutoCompoundVault(aeroUsdcAuto);

        PositionState memory pos = cv.getPositionState();
        AeroStreamState memory st = cv.getAeroStreamState();

        // INV-01 & INV-02: Permanent dead share floor & 0% emission leakage to 0xdead
        assertGe(cv.balanceOf(DEAD), uint256(pos.deadLiquidity) * 1e9, "Dead share floor violated");
        assertEq(cv.pendingAero(DEAD), 0, "0xdead must never accrue AERO");

        // INV-07: On AERO/USDC (TOKEN0 == AERO), physical AERO balance >= idle0 + accountedAeroBal
        assertGe(
            IERC20(BaseAddresses.AERO).balanceOf(aeroUsdcCore),
            uint256(pos.idle0) + uint256(st.accountedAeroBal),
            "INV-07 AERO isolation violated"
        );
        assertGe(
            IERC20(BaseAddresses.USDC).balanceOf(aeroUsdcCore),
            uint256(pos.idle1),
            "USDC idle balance violated"
        );
        assertGe(st.accountedAeroBal, st.unstreamedAero, "Stream solvency violated");

        // INV-08: AutoCompoundVault tracked shares <= physical CoreVault shares
        assertGe(
            cv.balanceOf(aeroUsdcAuto),
            av.accountedCoreShares(),
            "AutoVault accountedCoreShares exceeds physical balance"
        );
        assertLe(av.totalAssets(), av.accountedCoreShares(), "AutoVault totalAssets exceeds accountedCoreShares");

        // INV-09: Zero residual custody on VaultRouter
        assertEq(IERC20(BaseAddresses.AERO).balanceOf(address(router)), 0, "Router residual AERO");
        assertEq(IERC20(BaseAddresses.USDC).balanceOf(address(router)), 0, "Router residual USDC");
        assertEq(IERC20(BaseAddresses.WETH).balanceOf(address(router)), 0, "Router residual WETH");
        assertEq(address(router).balance, 0, "Router residual ETH");
    }
}
