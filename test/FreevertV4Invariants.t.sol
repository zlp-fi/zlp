// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {BaseAddresses} from "../src/BaseAddresses.sol";
import {ICLPool} from "../src/interfaces/IAeroCL.sol";
import {FeedConfig, OracleTier, StrategyParams, VaultDeploymentArgs, YieldModeConfig} from "../src/interfaces/IAeroALM.sol";
import {CoreVaultLogicV4Lib} from "../src/v4/CoreVaultLogicV4Lib.sol";
import {CoreVaultV4} from "../src/v4/CoreVaultV4.sol";
import {EthBtcMetaVaultV4} from "../src/v4/EthBtcMetaVaultV4.sol";
import {UsdcMetaVaultV4} from "../src/v4/UsdcMetaVaultV4.sol";
import {FreevertMetaOracle} from "../src/lending/FreevertMetaOracle.sol";

contract FreevertV4Handler is Test {
    EthBtcMetaVaultV4 public ebMeta;
    UsdcMetaVaultV4 public uMeta;
    address[] public actors;
    uint256 public donatedWeth;
    uint256 public donatedUsdc;

    constructor(EthBtcMetaVaultV4 _eb, UsdcMetaVaultV4 _u) {
        ebMeta = _eb;
        uMeta = _u;
        actors.push(makeAddr("actor0"));
        actors.push(makeAddr("actor1"));
        actors.push(makeAddr("actor2"));
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function depositEbWeth(uint256 actorSeed, uint256 amt) external {
        address a = _actor(actorSeed);
        amt = bound(amt, 0.05 ether, 2 ether);
        deal(BaseAddresses.WETH, a, amt);
        vm.startPrank(a);
        IERC20(BaseAddresses.WETH).approve(address(ebMeta), amt);
        try ebMeta.depositWeth(amt, 1, a) {} catch {}
        vm.stopPrank();
    }

    function depositEbUsdc(uint256 actorSeed, uint256 amt) external {
        address a = _actor(actorSeed);
        amt = bound(amt, 100e6, 5_000e6);
        deal(BaseAddresses.USDC, a, amt);
        vm.startPrank(a);
        IERC20(BaseAddresses.USDC).approve(address(ebMeta), amt);
        try ebMeta.depositUsdc(amt, 1, a) {} catch {}
        vm.stopPrank();
    }

    function withdrawEbWeth(uint256 actorSeed, uint256 pctBps) external {
        address a = _actor(actorSeed);
        uint256 bal = ebMeta.balanceOf(a);
        if (bal < 1e15) return;
        uint256 sh = (bal * bound(pctBps, 1_000, 8_000)) / 10_000;
        vm.prank(a);
        try ebMeta.withdrawWeth(sh, 1, a) {} catch {}
    }

    function emergencyWithdrawEb(uint256 actorSeed, uint256 pctBps) external {
        address a = _actor(actorSeed);
        uint256 bal = ebMeta.balanceOf(a);
        if (bal < 1e15) return;
        uint256 sh = (bal * bound(pctBps, 1_000, 5_000)) / 10_000;
        vm.prank(a);
        try ebMeta.emergencyWithdrawUnderlying(sh, a) {} catch {}
    }

    function depositUsdcMeta(uint256 actorSeed, uint256 amt) external {
        address a = _actor(actorSeed);
        amt = bound(amt, 100e6, 10_000e6);
        deal(BaseAddresses.USDC, a, amt);
        vm.startPrank(a);
        IERC20(BaseAddresses.USDC).approve(address(uMeta), amt);
        try uMeta.depositUsdc(amt, 1, a) {} catch {}
        vm.stopPrank();
    }

    function withdrawUsdcMeta(uint256 actorSeed, uint256 pctBps) external {
        address a = _actor(actorSeed);
        uint256 bal = uMeta.balanceOf(a);
        if (bal < 1e15) return;
        uint256 sh = (bal * bound(pctBps, 1_000, 8_000)) / 10_000;
        vm.prank(a);
        try uMeta.withdrawUsdc(sh, 1, a) {} catch {}
    }

    function donateTokens(uint256 wAmt, uint256 uAmt) external {
        wAmt = bound(wAmt, 0.01 ether, 2 ether);
        uAmt = bound(uAmt, 10e6, 2_000e6);
        deal(BaseAddresses.WETH, address(ebMeta), IERC20(BaseAddresses.WETH).balanceOf(address(ebMeta)) + wAmt);
        deal(BaseAddresses.USDC, address(uMeta), IERC20(BaseAddresses.USDC).balanceOf(address(uMeta)) + uAmt);
        donatedWeth += wAmt;
        donatedUsdc += uAmt;
    }

    function warpAndRefresh(uint256 dt) external {
        dt = bound(dt, 60, 2_400);
        vm.warp(block.timestamp + dt);
        vm.roll(block.number + dt);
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
            abi.encode(uint80(1), ans, block.timestamp, block.timestamp, uint80(1))
        );
    }
}

/// @title FreevertV4InvariantsTest
/// @notice Stateful fuzz invariants across Freevert v4 `EthBtcMetaVaultV4`, `UsdcMetaVaultV4`, & `FreevertMetaOracle`.
contract FreevertV4InvariantsTest is StdInvariant, Test {
    EthBtcMetaVaultV4 internal ebMeta;
    UsdcMetaVaultV4 internal uMeta;
    FreevertMetaOracle internal ebOracle;
    FreevertMetaOracle internal uOracle;
    FreevertV4Handler internal handler;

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
                    factory: 0xb4791D48De8C32F1379a047c89b63a6B34233c82, // Live immutable Base VaultFactory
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
                        maxSlippageBps: 60,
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
        vm.roll(block.number + 75);
        vm.warp(block.timestamp + 150);

        address eb1 = _deployCore(BaseAddresses.POOL_WETH_CBBTC_CL1, 100, false, 25);
        address eb10 = _deployCore(BaseAddresses.POOL_WETH_CBBTC_CL10, 100, false, 25);
        address eu50 = _deployCore(BaseAddresses.POOL_WETH_USDC_CL50, 200, false, 50);
        address eu100 = _deployCore(BaseAddresses.POOL_WETH_USDC_CL100, 200, true, 50);
        address bu50 = _deployCore(BaseAddresses.POOL_USDC_CBBTC_CL50, 200, false, 50);
        address bu100 = _deployCore(BaseAddresses.POOL_USDC_CBBTC_CL100, 200, true, 50);

        // Start ebMeta in Idle 50/50 Bunker and uMeta in Idle 100% Cash Shelter to fuzz both Bunker + LP accounting!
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
                initialActiveIndex: 4, // Idle 100% USDC Cash Shelter
                feedEth: _feedEth(),
                feedBtc: _feedBtc(),
                feedUsdc: _feedUsdc(),
                feedAero: _feedAero()
            })
        );

        // Genesis seeds
        address seeder = makeAddr("seeder");
        deal(BaseAddresses.WETH, seeder, 2 ether);
        deal(BaseAddresses.USDC, seeder, 2_000e6);
        vm.startPrank(seeder);
        IERC20(BaseAddresses.WETH).approve(address(ebMeta), 2 ether);
        ebMeta.depositWeth(2 ether, 1, seeder);
        IERC20(BaseAddresses.USDC).approve(address(uMeta), 2_000e6);
        uMeta.depositUsdc(2_000e6, 1, seeder);
        vm.stopPrank();

        ebOracle = new FreevertMetaOracle(address(ebMeta), BaseAddresses.USDC, _feedUsdc(), BaseAddresses.SEQ_UPTIME_FEED, 100);
        uOracle = new FreevertMetaOracle(address(uMeta), BaseAddresses.USDC, _feedUsdc(), BaseAddresses.SEQ_UPTIME_FEED, 100);

        handler = new FreevertV4Handler(ebMeta, uMeta);
        targetContract(address(handler));
    }

    function invariant_BunkerAccountingNeverExceedsRealBalances() public view {
        assertLe(ebMeta.bunkerWeth(), IERC20(BaseAddresses.WETH).balanceOf(address(ebMeta)), "eb bunkerWeth <= bal");
        assertLe(ebMeta.bunkerBtc(), IERC20(BaseAddresses.CBBTC).balanceOf(address(ebMeta)), "eb bunkerBtc <= bal");
        assertLe(uMeta.bunkerUsdc(), IERC20(BaseAddresses.USDC).balanceOf(address(uMeta)), "u bunkerUsdc <= bal");
    }

    function invariant_DeadSharesPermanentAndOracleAlwaysLive() public view {
        assertEq(ebMeta.balanceOf(ebMeta.DEAD_ADDRESS()), ebMeta.DEAD_SHARES(), "eb dead shares");
        assertEq(uMeta.balanceOf(uMeta.DEAD_ADDRESS()), uMeta.DEAD_SHARES(), "u dead shares");
        assertGt(ebOracle.price(), 0, "eb oracle positive");
        assertGt(uOracle.price(), 0, "u oracle positive");
        assertFalse(ebMeta.isLocked(), "eb unlocked");
        assertFalse(uMeta.isLocked(), "u unlocked");
    }

    function invariant_UnlockedNeverExceedsTotalAccounted() public view {
        (uint256 uW, uint256 uB) = ebMeta.unlockedBunkerBalances();
        assertLe(uW, ebMeta.bunkerWeth(), "eb unlockedW <= bunkerW");
        assertLe(uB, ebMeta.bunkerBtc(), "eb unlockedB <= bunkerB");
        assertLe(uMeta.unlockedBunkerUsdc(), uMeta.bunkerUsdc(), "u unlockedU <= bunkerU");
        assertLe(ebMeta.unlockedCoreShares(), ebMeta.accountedCoreShares(), "eb unlockedCore <= accounted");
        assertLe(uMeta.unlockedCoreShares(), uMeta.accountedCoreShares(), "u unlockedCore <= accounted");
    }
}
