// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ICLPool} from "../src/interfaces/IAeroCL.sol";
import {IAggregatorV3} from "../src/interfaces/IExternalInfra.sol";
import {ICoreVault as ICoreVaultV3, ActiveYieldState} from "../src/interfaces/IAeroALM.sol";
import {BaseAddresses} from "../src/BaseAddresses.sol";
import {StrategyMathLib} from "../src/libraries/StrategyMathLib.sol";
import {UsdcMetaVault} from "../src/UsdcMetaVault.sol";
import {MetaForkPoolTrader} from "./UsdcMetaVaultFork.t.sol";
import {PoolPusher} from "./V21RotationOrphanPoC.t.sol";

interface ICoreVault {
    struct PositionStateV221 {
        uint176 mainTokenId;
        uint176 stagingTokenId;
        uint176 limitTokenId;
        uint128 deadLiquidity;
        uint128 idle0;
        uint128 idle1;
        int24 baseLower;
        int24 baseUpper;
        int24 limitLower;
        int24 limitUpper;
        ActiveYieldState yieldState;
        ActiveYieldState stagedMode;
        int8 outOfRangeSide;
        uint40 outOfRangeSince;
        uint40 lastRebalanceAt;
        uint40 lastModeSwitchAt;
        uint40 stagedModeAt;
        uint40 lastConsolidateAt;
    }

    function POOL() external view returns (address);
    function getPositionState() external view returns (PositionStateV221 memory);
    function consolidateStaging() external;
    function pokeOutOfRange() external;
    function canRebalance() external view returns (bool, string memory);
    function rebalance(address solver, bytes calldata solverData) external returns (int24, int24, uint128);
}

/// @notice Live-fork stress test against the DEPLOYED v2.2.1 UsdcMetaVault at the latest Base block (no mocks of
///         protocol contracts; only Chainlink `updatedAt` freshness + sequencer feed are refreshed after time warps).
contract LiveV221ForkStress is Test {
    UsdcMetaVault internal constant META = UsdcMetaVault(0x473fac20a5dbab6EB0FA79D676F936709C73d9Ec);
    address internal constant LIVE_USER = 0xAe2bfd764167c3be8C7C85A0cAb1683D06126EC2;

    address internal whale = makeAddr("whale40k");
    MetaForkPoolTrader internal trader;
    PoolPusher internal pusher;

    function setUp() public {
        vm.createSelectFork("https://mainnet.base.org");
        trader = new MetaForkPoolTrader();
        pusher = new PoolPusher();
        deal(BaseAddresses.WETH, address(trader), 200_000 ether);
        deal(BaseAddresses.USDC, address(trader), 500_000_000e6);
        deal(BaseAddresses.CBBTC, address(trader), 10_000e8);
        deal(BaseAddresses.WETH, address(pusher), 200_000 ether);
        deal(BaseAddresses.USDC, address(pusher), 900_000_000e6);
        deal(BaseAddresses.CBBTC, address(pusher), 10_000e8);
        deal(BaseAddresses.USDC, whale, 40_000e6);
        _advance(5, 10);
    }

    // ----------------------------------------------------------------- helpers
    function _advance(uint256 blocks, uint256 secs) internal {
        vm.roll(vm.getBlockNumber() + blocks);
        vm.warp(vm.getBlockTimestamp() + secs);
        uint256 nowTs = vm.getBlockTimestamp();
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
        (uint80 rid, int256 ans, uint256 sAt,, uint80 ansIn) = IAggregatorV3(feed).latestRoundData();
        vm.mockCall(
            feed,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(rid, ans, sAt, nowTs, ansIn)
        );
    }

    function _syncEthFeedToPool(address pool) internal {
        (uint160 sqrtP,,,,,) = ICLPool(pool).slot0();
        uint256 usdcPerEth = StrategyMathLib.quote0To1(1e18, sqrtP); // WETH=token0, USDC=token1
        uint256 nowTs = vm.getBlockTimestamp();
        vm.mockCall(
            BaseAddresses.FEED_ETH_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(9), int256(usdcPerEth * 100), nowTs, nowTs, uint80(9))
        );
    }

    function _val(address who) internal view returns (uint256) {
        uint256 sup = META.totalSupply();
        return sup == 0 ? 0 : (META.totalValueUsdX18() * META.balanceOf(who)) / sup;
    }

    function _heldUsd() internal view returns (uint256) {
        (, int256 eth,,,) = IAggregatorV3(BaseAddresses.FEED_ETH_USD).latestRoundData();
        (, int256 btc,,,) = IAggregatorV3(BaseAddresses.FEED_CBBTC_USD).latestRoundData();
        return (IERC20(BaseAddresses.WETH).balanceOf(address(META)) * uint256(eth)) / 1e8
            + (IERC20(BaseAddresses.CBBTC).balanceOf(address(META)) * uint256(btc) * 1e2)
            + IERC20(BaseAddresses.USDC).balanceOf(address(META)) * 1e12;
    }

    function _activePool() internal view returns (address) {
        return ICoreVault(META.coreVaultAt(META.activeIndex())).POOL();
    }

    function _depositWhale() internal returns (uint256 shares) {
        vm.startPrank(whale);
        IERC20(BaseAddresses.USDC).approve(address(META), 40_000e6);
        shares = META.depositUsdc(40_000e6, 0, whale);
        vm.stopPrank();
    }

    function _bps(uint256 got, uint256 ref) internal pure returns (int256) {
        return (int256(got) - int256(ref)) * 10_000 / int256(ref);
    }

    // ------------------------------------------------------------------ (a)+(e) deposit & normal exits
    function test_A_Deposit40kAndRoundTripExits() public {
        console2.log("active index", META.activeIndex());
        console2.log("live user shares", META.balanceOf(LIVE_USER));
        uint256 liveBefore = _val(LIVE_USER);
        console2.log("live user value before ($1e18)", liveBefore);

        _depositWhale();
        uint256 whaleVal = _val(whale);
        console2.log("whale value right after $40k deposit ($1e18)", whaleVal);
        console2.logInt(_bps(whaleVal, 40_000e18));
        uint256 liveAfter = _val(LIVE_USER);
        console2.log("live user value after whale deposit ($1e18)", liveAfter);
        assertGe(liveAfter * 10_000, liveBefore * 9_995, "whale entry diluted live user > 5 bps");

        _advance(30, 60);
        uint256 snap = vm.snapshotState();

        // USDC exit for both
        uint256 wSh = META.balanceOf(whale); vm.prank(whale); uint256 wOut = META.withdrawUsdc(wSh, 0, whale);
        console2.log("whale withdrawUsdc out (USDC 1e6)", wOut);
        console2.logInt(_bps(wOut * 1e12, 40_000e18));
        uint256 liveVal = _val(LIVE_USER);
        uint256 lSh = META.balanceOf(LIVE_USER); vm.prank(LIVE_USER); uint256 lOut = META.withdrawUsdc(lSh, 0, LIVE_USER);
        console2.log("live user withdrawUsdc out (USDC 1e6)", lOut, "vs value", liveVal / 1e12);
        assertGe(wOut, 39_600e6, "whale round trip lost > 1%");
        assertGe(lOut * 1e12 * 10_000, liveVal * 9_900, "live user USDC exit lost > 1% vs NAV");

        vm.revertToState(snap);
        // Emergency raw exit for both
        uint256 wSh2 = META.balanceOf(whale); vm.prank(whale); (, uint256 a0, , uint256 a1) = META.emergencyWithdrawUnderlying(wSh2, whale);
        console2.log("whale emergency raw exit amounts", a0, a1);
        uint256 lSh2 = META.balanceOf(LIVE_USER); vm.prank(LIVE_USER); (, uint256 b0, , uint256 b1) = META.emergencyWithdrawUnderlying(lSh2, LIVE_USER);
        console2.log("live user emergency raw exit amounts", b0, b1);
        assertTrue(a0 + a1 > 0 && b0 + b1 > 0);
    }

    // ------------------------------------------------------------------ (b) compound + 6h lock
    function test_B_CompoundAeroAndProfitLock() public {
        _depositWhale();
        _advance(40, 80);
        deal(BaseAddresses.AERO, address(META), 40e18); // ~40 AERO accrued
        uint256 tvlBefore = META.totalValueUsdX18();
        (uint256 spent, uint256 added) = META.compoundAero();
        uint256 tvlAfter = META.totalValueUsdX18();
        console2.log("compound spent AERO / core shares added", spent, added);
        console2.log("locked profit core shares", META.lockedProfitCoreShares());
        console2.log("tvl before / right after", tvlBefore, tvlAfter);
        assertGt(META.lockedProfitCoreShares(), 0, "profit not locked");
        _advance(3_000, 21_700);
        assertEq(META.lockedProfitCoreShares(), 0, "lock not fully released after 6h");
        console2.log("tvl after 6h unlock", META.totalValueUsdX18());
    }

    // ------------------------------------------------------------------ (c) twin + cross rotations with AERO
    function test_C_TwinThenCrossRotationWithAero() public {
        _depositWhale();
        uint8 cur = META.activeIndex();
        uint8 twin = cur == 1 ? 0 : 1;
        address twinPool = ICoreVault(META.coreVaultAt(twin)).POOL();

        _advance(200, 1_000);
        trader.generatePoolVolume(twinPool, 40, 60 ether, 110_000e6); _advance(40, 320);
        trader.generatePoolVolume(twinPool, 1, 0.01 ether, 18e6);
        deal(BaseAddresses.AERO, address(META), 30e18);

        uint256 navBefore = META.totalValueUsdX18();
        (bool okTwin, bytes memory errTwin) = address(META).call(abi.encodeWithSignature("rotate(uint8)", twin));
        console2.log("twin rotation ok?", okTwin);
        if (!okTwin) console2.logBytes(errTwin);
        if (okTwin) {
            console2.log("twin NAV before/after", navBefore, META.totalValueUsdX18());
            console2.log("held after twin ($1e18)", _heldUsd());
            assertLe(_heldUsd(), META.totalValueUsdX18() * 5 / 10_000 + 5e16, "H-01/M-01: orphaned > 5 bps");
        }

        // Cross-asset: -> BTC/USDC CL50 (index 3)
        _advance(400, 7_300);
        (uint160 sqrtBtc,,,,,) = ICLPool(BaseAddresses.POOL_USDC_CBBTC_CL50).slot0();
        uint256 eqBtc = StrategyMathLib.quote0To1(350_000e6, sqrtBtc);
        trader.generatePoolVolume(BaseAddresses.POOL_USDC_CBBTC_CL50, 90, 350_000e6, int256(eqBtc));
        _advance(40, 320);
        trader.generatePoolVolume(BaseAddresses.POOL_USDC_CBBTC_CL50, 1, 100e6, 0.0015e8);
        deal(BaseAddresses.AERO, address(META), 30e18);

        uint256 navBeforeX = META.totalValueUsdX18();
        (bool okX, bytes memory errX) = address(META).call(abi.encodeWithSignature("rotate(uint8)", uint8(3)));
        console2.log("cross rotation ok?", okX);
        if (!okX) console2.logBytes(errX);
        if (okX) {
            console2.log("cross NAV before/after", navBeforeX, META.totalValueUsdX18());
            console2.log("held after cross ($1e18)", _heldUsd());
            assertLe(_heldUsd(), META.totalValueUsdX18() * 5 / 10_000 + 5e16, "orphaned > 5 bps after cross");
        }

        // Everyone can still fully exit afterwards
        _advance(30, 60);
        uint256 wSh3 = META.balanceOf(whale); vm.prank(whale); uint256 out = META.withdrawUsdc(wSh3, 0, whale);
        console2.log("whale exit after rotations (USDC)", out);
        assertGe(out, 39_000e6);
    }

    // ------------------------------------------------------------------ (d) out-of-range rebalance at $40k
    function test_D_RebalanceCostAt40k() public {
        _depositWhale();
        address core = META.coreVaultAt(META.activeIndex());
        address pool = ICoreVault(core).POOL();
        _advance(30, 40);
        if (ICoreVault(core).getPositionState().stagingTokenId != 0) {
            try ICoreVault(core).consolidateStaging() {} catch {}
        }

        int24 upper = ICoreVault(core).getPositionState().baseUpper;
        pusher.pushToSqrt(pool, StrategyMathLib.getSqrtRatioAtTick(upper + 120));
        ICoreVault(core).pokeOutOfRange();
        _advance(20_000, 2_400);
        pusher.pushToSqrt(pool, StrategyMathLib.getSqrtRatioAtTick(upper + 121)); // fresh observation
        _syncEthFeedToPool(pool);

        (bool ready, string memory why) = ICoreVault(core).canRebalance();
        console2.log("canRebalance", ready, why);
        assertTrue(ready, why);

        uint256 navBefore = META.totalValueUsdX18();
        ICoreVault(core).rebalance(address(0), "");
        uint256 navAfter = META.totalValueUsdX18();
        console2.log("NAV before / after rebalance ($1e18)", navBefore, navAfter);
        console2.logInt(_bps(navAfter, navBefore));
        assertGe(navAfter * 10_000, navBefore * 9_950, "rebalance cost > 50 bps of NAV");
    }

    // ------------------------------------------------------------------ (e) fast -2% crash exits
    function test_E_FastCrashExits() public {
        _depositWhale();
        address pool = _activePool();
        _advance(30, 60);
        (, int24 t0,,,,) = ICLPool(pool).slot0();
        pusher.pushToSqrt(pool, StrategyMathLib.getSqrtRatioAtTick(t0 - 200)); // ~-2% ETH
        _advance(3, 60); // 1 minute later, 5m TWAP still lagging
        _syncEthFeedToPool(pool);

        uint256 snap = vm.snapshotState();
        uint256 wSh4 = META.balanceOf(whale); vm.prank(whale); (bool okUsdc,) = address(META).call(abi.encodeWithSignature("withdrawUsdc(uint256,uint256,address)", wSh4, 0, whale));
        console2.log("withdrawUsdc 60s into -2% crash ok?", okUsdc);
        vm.revertToState(snap);

        uint256 wSh5 = META.balanceOf(whale); vm.prank(whale); (, uint256 a0,, uint256 a1) = META.emergencyWithdrawUnderlying(wSh5, whale);
        console2.log("emergency exit during crash amounts", a0, a1);
        assertTrue(a0 + a1 > 0, "emergency exit failed during crash");
        uint256 lSh5 = META.balanceOf(LIVE_USER); vm.prank(LIVE_USER); (, uint256 b0,, uint256 b1) = META.emergencyWithdrawUnderlying(lSh5, LIVE_USER);
        assertTrue(b0 + b1 > 0, "live user emergency exit failed during crash");

        vm.revertToState(snap);
        _advance(30, 330); // TWAP catches up after ~5.5 min
        uint256 wSh3 = META.balanceOf(whale); vm.prank(whale); uint256 out = META.withdrawUsdc(wSh3, 0, whale);
        console2.log("withdrawUsdc 5.5 min after crash (USDC)", out);
        assertGt(out, 0);
    }

    // ------------------------------------------------------------------ (f) keeper gap: rotation into a STALE idle candidate
    /// Idle candidate vaults hold ~$0.45 so the keeper (MIN_ACTIVE_TVL_USD=20) never rebalances them, while telemetry
    /// scores candidates on a fresh spot-centred simulated range. After a >3% market move, the Meta-Vault can rotate
    /// $40k into a vault whose real range is out-of-range.
    function test_F_RotationIntoStaleIdleTwin() public {
        _depositWhale();
        uint8 cur = META.activeIndex();
        uint8 twin = cur == 1 ? 0 : 1;
        address activeCore = META.coreVaultAt(cur);
        address twinCore = META.coreVaultAt(twin);
        address activePool = ICoreVault(activeCore).POOL();
        address twinPool = ICoreVault(twinCore).POOL();
        _advance(30, 40);

        // Market moves ~+4% on BOTH ETH/USDC pools (arbitrage keeps them aligned)
        int24 twinUpper = ICoreVault(twinCore).getPositionState().baseUpper;
        int24 target = twinUpper + 200;
        pusher.pushToSqrt(activePool, StrategyMathLib.getSqrtRatioAtTick(target));
        pusher.pushToSqrt(twinPool, StrategyMathLib.getSqrtRatioAtTick(target));
        try ICoreVault(activeCore).pokeOutOfRange() {} catch {}
        _advance(20_000, 2_400);
        pusher.pushToSqrt(activePool, StrategyMathLib.getSqrtRatioAtTick(target + 1));
        pusher.pushToSqrt(twinPool, StrategyMathLib.getSqrtRatioAtTick(target + 1));
        _syncEthFeedToPool(activePool);

        // Keeper behaviour: rebalances the ACTIVE vault only (idle twin TVL < $20 is skipped)
        ICoreVault(activeCore).rebalance(address(0), "");
        _advance(1_000, 1_000);
        _syncEthFeedToPool(activePool);

        // Fee spike on the twin pool makes it the rotation target
        trader.generatePoolVolume(twinPool, 40, 60 ether, 110_000e6);
        _advance(40, 320);
        trader.generatePoolVolume(twinPool, 1, 0.01 ether, 18e6);
        _syncEthFeedToPool(activePool);

        (, int24 spotTwin,,,,) = ICLPool(twinPool).slot0();
        console2.log("twin baseUpper / spot (stale range?)");
        console2.logInt(ICoreVault(twinCore).getPositionState().baseUpper);
        console2.logInt(spotTwin);

        uint256 navBefore = META.totalValueUsdX18();
        (bool ok, bytes memory err) = address(META).call(abi.encodeWithSignature("rotate(uint8)", twin));
        console2.log("rotation into stale twin ok?", ok);
        if (!ok) {
            console2.logBytes(err);
            return;
        }
        uint256 navAfterRot = META.totalValueUsdX18();
        console2.log("NAV before / after rotation", navBefore, navAfterRot);
        console2.logInt(_bps(navAfterRot, navBefore));
        console2.log("twin in range after rotation?", ICoreVault(twinCore).getPositionState().baseUpper > spotTwin);

        // Keeper now sees twin TVL >= $20 and rebalances it
        _advance(20_000, 2_400);
        _syncEthFeedToPool(twinPool);
        pusher.pushToSqrt(twinPool, StrategyMathLib.getSqrtRatioAtTick(target + 2));
        (bool ready, string memory why) = ICoreVault(twinCore).canRebalance();
        console2.log("twin canRebalance", ready, why);
        if (ready) {
            ICoreVault(twinCore).rebalance(address(0), "");
            uint256 navAfterReb = META.totalValueUsdX18();
            console2.log("NAV after twin rebalance", navAfterReb);
            console2.logInt(_bps(navAfterReb, navBefore));
        }
    }

    // ------------------------------------------------------------------ (g) K-1 fix verification: rebalancing ~$0.45 idle candidate unblocks $40k rotation
    function test_G_K1FixIdleTwinRebalanceUnblocks40kRotation() public {
        _depositWhale();
        uint8 cur = META.activeIndex();
        uint8 twin = cur == 1 ? 0 : 1;
        address activeCore = META.coreVaultAt(cur);
        address twinCore = META.coreVaultAt(twin);
        address activePool = ICoreVault(activeCore).POOL();
        address twinPool = ICoreVault(twinCore).POOL();
        _advance(30, 40);

        // Market moves ~+4% on BOTH ETH/USDC pools
        int24 twinUpper = ICoreVault(twinCore).getPositionState().baseUpper;
        int24 target = twinUpper + 200;
        pusher.pushToSqrt(activePool, StrategyMathLib.getSqrtRatioAtTick(target));
        pusher.pushToSqrt(twinPool, StrategyMathLib.getSqrtRatioAtTick(target));
        try ICoreVault(activeCore).pokeOutOfRange() {} catch {}
        try ICoreVault(twinCore).pokeOutOfRange() {} catch {}
        _advance(20_000, 2_400);
        pusher.pushToSqrt(activePool, StrategyMathLib.getSqrtRatioAtTick(target + 1));
        pusher.pushToSqrt(twinPool, StrategyMathLib.getSqrtRatioAtTick(target + 1));
        _syncEthFeedToPool(activePool);

        // K-1 Fixed Keeper: rebalances BOTH active vault AND ~$0.45 idle Meta-Vault candidate!
        ICoreVault(activeCore).rebalance(address(0), "");
        ICoreVault(twinCore).rebalance(address(0), "");
        _advance(1_000, 1_000);
        _syncEthFeedToPool(activePool);

        // Fee spike on the twin pool makes it the rotation target
        trader.generatePoolVolume(twinPool, 40, 60 ether, 110_000e6);
        _advance(40, 320);
        trader.generatePoolVolume(twinPool, 1, 0.01 ether, 18e6);
        _syncEthFeedToPool(activePool);

        uint256 navBefore = META.totalValueUsdX18();
        META.rotate(twin);
        uint256 navAfter = META.totalValueUsdX18();
        console2.log("K-1 fixed rotation NAV before / after ($1e18)", navBefore, navAfter);
        console2.logInt(_bps(navAfter, navBefore));
        assertEq(META.activeIndex(), twin, "should rotate into rebalanced twin");
        assertGe(navAfter * 10_000, navBefore * 9_990, "K-1 fixed twin rotation lost > 10 bps");
    }
}
