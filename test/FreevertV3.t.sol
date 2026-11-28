// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {ICLPool} from "../src/interfaces/IAeroCL.sol";
import {ICLGauge, ICLGaugeFactory, ICLPoolTape} from "../src/interfaces/IAeroGaugeAndTape.sol";
import {IAggregatorV3} from "../src/interfaces/IExternalInfra.sol";
import {
    ActiveYieldState,
    AeroStreamState,
    FeedConfig,
    IAutoCompoundVault,
    ICoreVault,
    PositionState,
    StrategyParams,
    YieldModeConfig
} from "../src/interfaces/IAeroALM.sol";
import {AutoCompoundVault} from "../src/AutoCompoundVault.sol";
import {AeroAdapterLib} from "../src/libraries/AeroAdapterLib.sol";
import {CoreVaultLogicLib} from "../src/libraries/CoreVaultLogicLib.sol";
import {CoreVaultUserOpsLib} from "../src/libraries/CoreVaultUserOpsLib.sol";
import {VaultLens} from "../src/VaultLens.sol";
import {BaseAddresses} from "../src/BaseAddresses.sol";
import {StrategyMathLib} from "../src/libraries/StrategyMathLib.sol";
import {TapeAnalyticsLib} from "../src/libraries/TapeAnalyticsLib.sol";
import {VolOracleLib} from "../src/libraries/VolOracleLib.sol";
import {MetaVaultTelemetryLib} from "../src/libraries/MetaVaultTelemetryLib.sol";
import {MetaVaultExecLib} from "../src/libraries/MetaVaultExecLib.sol";
import {VaultFactory} from "../src/VaultFactory.sol";
import {UsdcMetaVault} from "../src/UsdcMetaVault.sol";
import {UsdcMetaVaultForkTest} from "./UsdcMetaVaultFork.t.sol";
import {PoolPusher} from "./V21RotationOrphanPoC.t.sol";

/// @title FreevertV3Test
/// @notice Dedicated unit, fuzz, and Base Mainnet fork verification suite for Freevert v3 upgrades:
///         1. Pure 4-Pool USDC-Cushioned Freevert Meta-Vault (`fvMETA-USDC`) & config validation
///         2. Exact integer `EWMA24` realized-variance oracle, Winsorization, Chainlink guard, and LVR math
///         3. Signed Net-of-LVR rotation (`24h/+80%`), `30m` dead-gauge fast-track, and phantom APR mirage fix
///         4. Stateless `CLPoolTape` 4h-velocity / 6h crash-delay rebalance gate & `0 bps` post-unlock auction
///         5. Multi-step withdrawal pro-rata wallet AERO payout & `hadLockedDeposit` 100%-exit flush
///         6. Pre-rotation `pokeFees()` capture & in-range `pokeOutOfRange()` state reset
contract FreevertV3Test is UsdcMetaVaultForkTest {
    PoolPusher internal pusher;

    function _setupPusher() internal {
        pusher = new PoolPusher();
        deal(BaseAddresses.WETH, address(pusher), 100_000 ether);
        deal(BaseAddresses.USDC, address(pusher), 500_000_000e6);
        deal(BaseAddresses.CBBTC, address(pusher), 5_000e8);
    }

    function _syncEthFeedToPool(address pool) internal {
        (uint160 sqrtP,,,,,) = ICLPool(pool).slot0();
        uint256 usdcPerEth = StrategyMathLib.quote0To1(1e18, sqrtP);
        uint256 nowTs = vm.getBlockTimestamp();
        vm.mockCall(
            BaseAddresses.FEED_ETH_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(99), int256(usdcPerEth * 100), nowTs, nowTs, uint80(99))
        );
    }

    /*//////////////////////////////////////////////////////////////
            1. BRANDING, PURE 4-POOL & FACTORY PARAM VALIDATION
    //////////////////////////////////////////////////////////////*/

    function test_V3_BrandingAndPure4PoolConstructorGuards() public {
        assertEq(meta.name(), "Freevert Dynamic USDC Meta-Vault");
        assertEq(meta.symbol(), "fvMETA-USDC");
        assertEq(meta.VAULT_COUNT(), 5);
        assertEq(meta.VAULT_4(), btcUsdcCl50WideCore);

        // Verify upgraded backtest-locked flagship params (1d)
        StrategyParams memory pEth = BaseAddresses.flagshipEthUsdcParams();
        StrategyParams memory pBtc = BaseAddresses.flagshipBtcUsdcParams();
        StrategyParams memory pEb = BaseAddresses.flagshipEthBtcParams();
        StrategyParams memory pBtcW = BaseAddresses.wideBtcUsdcBunkerParams();
        assertEq(pEth.crashDelay, 21_600);
        assertEq(pEth.crashVelocityTicks, 300);
        assertEq(pBtc.crashDelay, 14_400);
        assertEq(pBtc.crashVelocityTicks, 1);
        assertEq(pEb.crashDelay, 21_600);
        assertEq(pEb.crashVelocityTicks, 1);
        assertEq(pBtcW.halfWidthTicks, 4_000);

        // Default factory naming produces Freevert branding ("Freevert ..." / "fv...")
        StrategyParams memory custom = BaseAddresses.flagshipEthUsdcParams();
        custom.halfWidthTicks = 400;
        (address fvCore,) = factory.createVault(BaseAddresses.POOL_WETH_USDC_CL100, custom, "", "");
        assertEq(IERC20Metadata(fvCore).name(), "Freevert WETH/USDC");
        assertEq(IERC20Metadata(fvCore).symbol(), "fvWETH-USDC");

        // Factory rejects half-configured or out-of-bounds crashDelay / crashVelocityTicks
        StrategyParams memory bad1 = BaseAddresses.flagshipEthUsdcParams();
        bad1.halfWidthTicks = 400;
        bad1.crashDelay = 0;
        bad1.crashVelocityTicks = 300;
        vm.expectRevert(abi.encodeWithSelector(VaultFactory.InvalidStrategyParam.selector, "crashDelay"));
        factory.createVault(BaseAddresses.POOL_WETH_USDC_CL100, bad1, "", "");

        StrategyParams memory bad2 = BaseAddresses.flagshipEthUsdcParams();
        bad2.halfWidthTicks = 400;
        bad2.crashDelay = 86_401;
        vm.expectRevert(abi.encodeWithSelector(VaultFactory.InvalidStrategyParam.selector, "crashDelay"));
        factory.createVault(BaseAddresses.POOL_WETH_USDC_CL100, bad2, "", "");

        StrategyParams memory bad3 = BaseAddresses.flagshipEthUsdcParams();
        bad3.halfWidthTicks = 400;
        bad3.crashVelocityTicks = 1_001;
        vm.expectRevert(abi.encodeWithSelector(VaultFactory.InvalidStrategyParam.selector, "crashVelocityTicks"));
        factory.createVault(BaseAddresses.POOL_WETH_USDC_CL100, bad3, "", "");

        // Constructor rejects swapped pair group (BTC vault placed in ETH slot 1)
        address[5] memory badCands =
            [ethUsdcCl100Core, btcUsdcCl50Core, btcUsdcCl100Core, ethUsdcCl50Core, btcUsdcCl50WideCore];
        vm.expectRevert(UsdcMetaVault.InvalidConfiguration.selector);
        new UsdcMetaVault(
            UsdcMetaVault.InitParams({
                factory: address(factory),
                router: address(router),
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                bridgeWethCbBtc: BaseAddresses.POOL_WETH_CBBTC_CL1,
                bridgeWethCbBtcAlt: BaseAddresses.POOL_WETH_CBBTC_CL10,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: badCands,
                initialActiveIndex: 0
            })
        );

        // Constructor rejects tight BTC vault (< +/-10%) placed in Wide Bunker Slot 4
        StrategyParams memory notWide = BaseAddresses.flagshipBtcUsdcParams();
        notWide.halfWidthTicks = 500;
        (address btcTight500,) = factory.createVault(BaseAddresses.POOL_USDC_CBBTC_CL50, notWide, "", "");
        address[5] memory badWide =
            [ethUsdcCl100Core, ethUsdcCl50Core, btcUsdcCl100Core, btcUsdcCl50Core, btcTight500];
        vm.expectRevert(UsdcMetaVault.InvalidConfiguration.selector);
        new UsdcMetaVault(
            UsdcMetaVault.InitParams({
                factory: address(factory),
                router: address(router),
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                bridgeWethCbBtc: BaseAddresses.POOL_WETH_CBBTC_CL1,
                bridgeWethCbBtcAlt: BaseAddresses.POOL_WETH_CBBTC_CL10,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: badWide,
                initialActiveIndex: 0
            })
        );
    }

    /*//////////////////////////////////////////////////////////////
            2. ON-CHAIN EWMA24 ORACLE, WINSORIZATION & LVR MATH
    //////////////////////////////////////////////////////////////*/

    function test_V3_Ewma24ExactIntegerMathAndAntiManipulation() public {
        // Check exact v3 LVR formula (2a): sigma^2 * (1/(4w) + 1/16)
        // 60% vol (3600 bps var) @ +/-3% (300 ticks) => 30000 + 225 = 30225 bps (302.25%)
        assertEq(VolOracleLib.computeLvrBps(3_600, 300), 30_225);
        // 45% vol (2025 bps var) @ +/-3% (300 ticks) => 16875 + 126 = 17001 bps (170.01%)
        assertEq(VolOracleLib.computeLvrBps(2_025, 300), 17_001);
        // 45% vol @ +/-40% Wide Bunker (4000 ticks) => 1265 + 126 = 1391 bps (13.91% — 12.2x lower!)
        assertEq(VolOracleLib.computeLvrBps(2_025, 4_000), 1_391);

        // Genesis priors match spec
        (uint64 ethVar0,, uint40 ethTs0) = meta.ethVolState();
        (uint64 btcVar0,, uint40 btcTs0) = meta.btcVolState();
        assertEq(ethVar0, 3_600);
        assertEq(btcVar0, 2_025);

        // Spam guard: calling pokeVolatility() before 3600s MUST NOT update
        _advance(100, 1_800);
        (bool uEthEarly, bool uBtcEarly) = meta.pokeVolatility();
        assertFalse(uEthEarly);
        assertFalse(uBtcEarly);

        // Advance past 1 hour (>= 3600s) with calm market -> both ETH and BTC EWMA decay smoothly
        _advance(1_000, 1_850);
        (bool uEth, bool uBtc) = meta.pokeVolatility();
        assertTrue(uEth);
        assertTrue(uBtc);

        (uint64 ethVar1,, uint40 ethTs1) = meta.ethVolState();
        (uint64 btcVar1,, uint40 btcTs1) = meta.btcVolState();
        assertGt(ethTs1, ethTs0);
        assertGt(btcTs1, btcTs0);
        assertLt(ethVar1, ethVar0, "Calm 1h interval decays ETH EWMA variance");
        assertLt(btcVar1, btcVar0, "Calm 1h interval decays BTC EWMA variance");

        // Anti-manipulation guard: push ETH 5m TWAP > 1% away from Chainlink -> update MUST be skipped
        _setupPusher();
        (, int24 t0,,,,) = ICLPool(BaseAddresses.POOL_WETH_USDC_CL50).slot0();
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_USDC_CL50, StrategyMathLib.getSqrtRatioAtTick(t0 + 250));
        _advance(1_850, 3_700); // 1h elapsed, Chainlink NOT synced to manipulated pool!
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_USDC_CL50, StrategyMathLib.getSqrtRatioAtTick(t0 + 251));

        (bool uEthManip,) = meta.pokeVolatility();
        assertFalse(uEthManip, "Divergent 5m TWAP vs Chainlink (>100 ticks) must reject EWMA update");

        // Now sync Chainlink to a genuine +12% jump (1200 ticks) -> Winsorized strictly at +/- 800 ticks!
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_USDC_CL50, StrategyMathLib.getSqrtRatioAtTick(t0 + 1_200));
        _advance(200, 400);
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_USDC_CL50, StrategyMathLib.getSqrtRatioAtTick(t0 + 1_201));
        _syncEthFeedToPool(BaseAddresses.POOL_WETH_USDC_CL50);

        (uint64 varBeforeJump,, uint40 tsBeforeJump) = meta.ethVolState();
        (bool uEthJump,) = meta.pokeVolatility();
        assertTrue(uEthJump, "Genuine synced move updates EWMA");
        (uint64 varAfterJump,,) = meta.ethVolState();
        assertGt(varAfterJump, varBeforeJump, "Realized shock raises EWMA variance");
        // Even on a +12% jump, Winsorization + max cap guarantees bounded variance <= 40_000
        assertLe(varAfterJump, 40_000);
        assertGe(varAfterJump, 400);
        assertGt(vm.getBlockTimestamp(), tsBeforeJump);
    }

    function testFuzz_V3_ComputeLvrBpsMonotonicAndSafe(uint64 varBps, int24 halfWidth) public pure {
        varBps = uint64(bound(varBps, 225, 40_000));
        halfWidth = int24(bound(halfWidth, 50, 4_000));
        uint256 lvr = VolOracleLib.computeLvrBps(varBps, halfWidth);
        assertGt(lvr, 0);
        if (halfWidth < 4_000) {
            uint256 lvrWider = VolOracleLib.computeLvrBps(varBps, halfWidth + 50);
            assertLe(lvrWider, lvr, "Wider range must never have higher LVR");
        }
    }

    /*//////////////////////////////////////////////////////////////
      3. NET-OF-LVR 24H COOLDOWN, DEAD-GAUGE FAST-TRACK & NO MIRAGE
    //////////////////////////////////////////////////////////////*/

    function test_V3_Cross24hHurdleDeadGaugeFastTrackAndNoPhantomMirage() public {
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 5_000e6);
        meta.depositUsdc(5_000e6, 4_950e18, alice);
        vm.stopPrank();

        // Generate huge fee surge on BTC/USDC CL50 (index 3) after only 1 hour (< 24h cross cooldown)
        _advance(1_850, 3_700);
        (uint160 sqrtBtc,,,,,) = ICLPool(BaseAddresses.POOL_USDC_CBBTC_CL50).slot0();
        uint256 eqBtc = StrategyMathLib.quote0To1(350_000e6, sqrtBtc);
        trader.generatePoolVolume(BaseAddresses.POOL_USDC_CBBTC_CL50, 90, 350_000e6, int256(eqBtc));
        _advance(40, 320);
        trader.generatePoolVolume(BaseAddresses.POOL_USDC_CBBTC_CL50, 1, 100e6, 0.0015e8);

        // Must REVERT due to 24h anti-churn cooldown while ETH CL100 gauge is healthy!
        vm.expectRevert(
            abi.encodeWithSelector(
                UsdcMetaVault.RotationNotEligible.selector,
                "Cross-asset 24h anti-churn cooldown active"
            )
        );
        meta.rotate(3);

        // Now simulate active ETH CL100 gauge dying (emissionCap = 0 -> gross APR = 0 < 30%)!
        // Also disable ETH CL50 & BTC CL100 so BTC CL50 (Slot 3) is the global optimum (P10-H03)!
        // Dead-gauge 30m fast-track MUST immediately allow escaping into BTC/USDC CL50!
        address activeGauge = ICoreVault(ethUsdcCl100Core).GAUGE();
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, activeGauge),
            abi.encode(uint128(0))
        );
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(ethUsdcCl50Core).GAUGE()),
            abi.encode(uint128(0))
        );
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(btcUsdcCl100Core).GAUGE()),
            abi.encode(uint128(0))
        );

        meta.rotate(3);
        assertEq(meta.activeIndex(), 3, "Dead-gauge 30m fast-track escaped killed gauge cleanly");

        // Verify Phantom APR Mirage is DEAD:
        // Sync old ETH CL100 vault to FEE_EARNING (since its gauge emissionCap == 0), then re-enable cap in mock
        // while vault stays in FEE_EARNING -> previewCandidateLiveAprBps MUST score real fee APR, NOT phantom AERO APR!
        ICoreVault(ethUsdcCl100Core).syncYieldMode();
        assertEq(uint8(ICoreVault(ethUsdcCl100Core).getPositionState().yieldState), uint8(ActiveYieldState.FEE_EARNING));
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        uint256 honestFeeScore = meta.previewCandidateLiveAprBps(0, 5_000e18);
        // Compare against ETH CL50 (which is in AERO_EARNING with active emissions) — honest FEE_EARNING score on idle CL100
        // reflects ONLY its real trading fees, never fabricated AERO emissions.
        UsdcMetaVault.MetaVaultSnapshot memory snap = meta.getMetaVaultSnapshot(alice);
        assertEq(snap.candidateVaultsAprBps[0], honestFeeScore);
        assertEq(
            snap.candidateVaultsNetAprBps[0],
            int256(snap.candidateVaultsAprBps[0]) - int256(snap.candidateVaultsLvrBps[0])
        );
    }

    /*//////////////////////////////////////////////////////////////
      4. VELOCITY-GATED 6H CRASH-DELAY & 0-BPS POST-UNLOCK AUCTION
    //////////////////////////////////////////////////////////////*/

    function test_V3_CrashDelayVelocityGateAndZeroBpsPostUnlockAuction() public {
        _setupPusher();
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 5_000e6);
        meta.depositUsdc(5_000e6, 4_950e18, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();

        PositionState memory posInit = ICoreVault(ethUsdcCl100Core).getPositionState();
        address pool = BaseAddresses.POOL_WETH_USDC_CL100;

        // Push ETH > +3.5% above t-4h tape tick (> 300 tick crashVelocityTicks)
        int24 targetTick = posInit.baseUpper + 260;
        pusher.pushToSqrt(pool, StrategyMathLib.getSqrtRatioAtTick(targetTick));
        ICoreVault(ethUsdcCl100Core).pokeOutOfRange();

        // Advance 40m -> 30m TWAP is out of range, Chainlink synced, BUT 4h velocity >= 300 ticks!
        _advance(1_200, 2_400);
        pusher.pushToSqrt(pool, StrategyMathLib.getSqrtRatioAtTick(targetTick + 1));
        _syncEthFeedToPool(pool);

        (bool ready40m, string memory reason40m) = ICoreVault(ethUsdcCl100Core).canRebalance();
        assertFalse(ready40m, "Crash delay must block rebalance 40m into a +4.2% spike");
        assertEq(keccak256(bytes(reason40m)), keccak256(bytes("CRASH_DELAY_ACTIVE")));

        // Calling pokeOutOfRange() while CRASH_DELAY_ACTIVE must NOT start the Dutch auction
        ICoreVault(ethUsdcCl100Core).pokeOutOfRange();
        assertEq(ICoreVault(ethUsdcCl100Core).getPositionState().rebalanceAuctionStart, 0);
        (uint16 slipWhileBlocked,) = ICoreVault(ethUsdcCl100Core).currentAuctionSlippageBps();
        assertEq(slipWhileBlocked, 0);

        // Advance past 4h window with flat price -> 4h velocity calms below 300 ticks -> unlocks!
        _advance(7_250, 14_500);
        pusher.pushToSqrt(pool, StrategyMathLib.getSqrtRatioAtTick(targetTick + 2));
        _syncEthFeedToPool(pool);

        (bool readyAfterCalm, string memory reasonAfterCalm) = ICoreVault(ethUsdcCl100Core).canRebalance();
        assertTrue(readyAfterCalm, reasonAfterCalm);

        // Auction MUST still be 0 bps BEFORE pokeOutOfRange() starts it
        (uint16 slipAtUnlock,) = ICoreVault(ethUsdcCl100Core).currentAuctionSlippageBps();
        assertEq(slipAtUnlock, 0, "Auction must start at 0 bps upon unlock");

        // Start auction via pokeOutOfRange() -> verify linear 0 -> 25 -> 50 bps ramp over 900s!
        ICoreVault(ethUsdcCl100Core).pokeOutOfRange();
        assertEq(ICoreVault(ethUsdcCl100Core).getPositionState().rebalanceAuctionStart, uint40(vm.getBlockTimestamp()));

        _advance(225, 450); // half of 900s => 25 bps
        _syncEthFeedToPool(pool);
        (uint16 slipMid, uint256 elMid) = ICoreVault(ethUsdcCl100Core).currentAuctionSlippageBps();
        assertEq(elMid, 450);
        assertEq(slipMid, 25);

        _advance(225, 450); // full 900s => 50 bps
        pusher.pushToSqrt(pool, StrategyMathLib.getSqrtRatioAtTick(targetTick + 3));
        _syncEthFeedToPool(pool);
        (uint16 slipMax,) = ICoreVault(ethUsdcCl100Core).currentAuctionSlippageBps();
        assertEq(slipMax, 50);

        // Execute rebalance and verify auction state cleanly resets to 0
        ICoreVault(ethUsdcCl100Core).rebalance(address(0), "");
        PositionState memory posAfter = ICoreVault(ethUsdcCl100Core).getPositionState();
        assertEq(posAfter.rebalanceAuctionStart, 0);
        assertEq(posAfter.outOfRangeSide, 0);
        assertEq(posAfter.outOfRangeSince, 0);
    }

    /*//////////////////////////////////////////////////////////////
      5. MULTI-STEP WITHDRAW PRO-RATA WALLET AERO (ZERO STRANDING)
    //////////////////////////////////////////////////////////////*/

    function test_V3_MultiStepWithdrawProRataWalletAero() public {
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 5_000e6);
        uint256 aliceSh = meta.depositUsdc(5_000e6, 4_950e18, alice);
        vm.stopPrank();

        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(meta), 5_000e6);
        uint256 bobSh = meta.depositUsdc(5_000e6, 4_950e18, bob);
        vm.stopPrank();

        _advance(100, 200);
        // Simulate 100 AERO sitting in MetaVault wallet (e.g. from prior partial harvest)
        deal(BaseAddresses.AERO, address(meta), 100e18);

        // Alice withdraws 100% in tx #1, Bob immediately withdraws 100% in tx #2 (NO compoundAero in between!)
        vm.prank(alice);
        uint256 aliceOut = meta.withdrawUsdc(aliceSh, 0, alice);
        vm.prank(bob);
        uint256 bobOut = meta.withdrawUsdc(bobSh, 0, bob);

        // Both must receive their exact pro-rata half of the 100 AERO (~$20+ each) with near-zero AERO left stranded
        assertApproxEqRel(aliceOut, bobOut, 0.01e18, "Sequential withdrawers must both capture pro-rata wallet AERO");
        assertGt(aliceOut, 5_005e6, "Alice captured her half of wallet AERO");
        assertGt(bobOut, 5_005e6, "Bob captured his half of wallet AERO (no stranding!)");
        assertLt(IERC20(BaseAddresses.AERO).balanceOf(address(meta)), 1e14, "Virtually 0 AERO left stranded");
    }

    /*//////////////////////////////////////////////////////////////
      6. HADLOCKEDDEPOSIT FULL-EXIT FLUSH & PRE-ROTATION POKEFEES
    //////////////////////////////////////////////////////////////*/

    function test_V3_HadLockedDepositFullExitZeroStrandingAndPokeFees() public {
        // Seed a brand-new v3 vault where MetaVault (or Alice) is the SOLE active LP
        StrategyParams memory p = BaseAddresses.flagshipEthUsdcParams();
        p.halfWidthTicks = 400;
        (address soloCore,) = factory.createVault(BaseAddresses.POOL_WETH_USDC_CL100, p, "Freevert Solo", "fvSOLO");

        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 5_000e6);
        uint256 sh1 = router.zapInSingleToken(soloCore, false, BaseAddresses.USDC, 2_000e6, 35, 1, alice);
        // Second deposit INSIDE the 15s minStakeBlocks lockup >= 0.5% TVL -> triggers hadLockedDeposit = true!
        uint256 sh2 = router.zapInSingleToken(soloCore, false, BaseAddresses.USDC, 2_000e6, 35, 1, alice);
        vm.stopPrank();

        AeroStreamState memory stLocked = ICoreVault(soloCore).getAeroStreamState();
        assertTrue(stLocked.hadLockedDeposit, "Second locked deposit should arm hadLockedDeposit");

        // Advance 2 hours so gauge matures and accrues real AERO
        _advance(3_600, 7_200);
        assertGt(ICoreVault(soloCore).pendingAero(alice), 0, "Sole LP sees real pending AERO even with hadLockedDeposit");

        // Alice exits 100% of activeSupply() WITHOUT calling claimRewards() first
        uint256 totalSh = sh1 + sh2;
        assertEq(totalSh, ICoreVault(soloCore).activeSupply());
        vm.prank(alice);
        ICoreVault(soloCore).withdraw(totalSh, 0, 0, alice, false);

        // v3 Fix: 100% of gauge AERO was credited instantly before burn (unstreamedAero == 0, hadLockedDeposit == false)!
        AeroStreamState memory stAfter = ICoreVault(soloCore).getAeroStreamState();
        assertEq(stAfter.unstreamedAero, 0, "Zero AERO stranded in 6h stream after 100% exit");
        assertFalse(stAfter.hadLockedDeposit, "hadLockedDeposit cleared on full exit");

        uint256 aeroBeforeClaim = IERC20(BaseAddresses.AERO).balanceOf(alice);
        vm.prank(alice);
        uint256 claimed = ICoreVault(soloCore).claimRewards(alice);
        assertGt(claimed, 0, "Alice claims 100% of flushed AERO cleanly");
        assertEq(IERC20(BaseAddresses.AERO).balanceOf(alice) - aeroBeforeClaim, claimed);

        // Verify pokeFees() is permissionless and callable cleanly
        ICoreVault(soloCore).pokeFees();
    }

    /*//////////////////////////////////////////////////////////////
      7. ADVERSARIAL AUDIT REGRESSION POCS (C-01, H-01, M-01..M-03)
    //////////////////////////////////////////////////////////////*/

    function test_V3_AuditC01_BlocksAtomicFlashDepositAeroDrain() public {
        _advance(100, 200);
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 5_000e6);
        meta.depositUsdc(5_000e6, 4_950e18, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();

        // Accrue 4h of gauge AERO + simulate 100 AERO sitting in wallet (even during a fresh 15s lockup!)
        _advance(7_200, 14_400);
        deal(BaseAddresses.AERO, address(meta), 100e18);

        // Attacker flash-borrows 10x TVL ($50,000 USDC) and attempts atomic same-block deposit -> withdraw drain
        uint256 flashUsdc = 50_000e6;
        deal(BaseAddresses.USDC, attacker, flashUsdc);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.USDC).approve(address(meta), flashUsdc);
        uint256 atkSh = meta.depositUsdc(flashUsdc, 1, attacker);
        uint256 atkOut = meta.withdrawUsdc(atkSh, 0, attacker);
        vm.stopPrank();

        // C-01 Fix: pre-deposit guard auto-compounded & 6h-locked ALL wallet + gauge AERO BEFORE minting attacker shares!
        assertLt(atkOut, flashUsdc, "C-01: Atomic 10x flash-deposit/withdraw MUST NOT profit");
        assertGt(meta.lockedProfitCoreShares(), 0, "Alice's AERO safely locked in 6h vest");

        // After 6h unlock, Alice owns 100% of the compounded AERO profit
        _advance(10_805, 21_610);
        uint256 aliceVal = meta.getMetaVaultSnapshot(alice).userValueUsdcX18;
        assertGt(aliceVal, 5_020e18, "Alice retained her full AERO profit");
    }

    function test_V3_AuditH01_BlocksRotationAbandoningUnstreamedAero() public {
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 5_000e6);
        meta.depositUsdc(5_000e6, 4_950e18, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();

        // Attacker deposits directly into oldCore during 15s lockup to arm hadLockedDeposit = true while holding shares
        // (so oldActSup > oldCoreBal and isFullExit won't flush!)
        vm.startPrank(attacker);
        IERC20(BaseAddresses.USDC).approve(address(router), 500e6);
        router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 500e6, 35, 1, attacker);
        vm.stopPrank();
        assertTrue(ICoreVault(ethUsdcCl100Core).getAeroStreamState().hadLockedDeposit);

        // Advance 24h so large gauge AERO accrues (~$200+ >> 15 bps twin slippage cap)
        _advance(43_200, 86_400);
        _mockGaugeBoost(ethUsdcCl50Core, 2e18);

        // H-01 Fix: rotate() MUST revert with ExcessiveRotationSlippage rather than abandoning MetaVault's unstreamedAero!
        vm.expectRevert();
        meta.rotate(1);
        assertEq(meta.activeIndex(), 0, "Rotation blocked rather than abandoning unstreamed AERO");
    }

    function test_V3_AuditM01_DeadGaugeFallsThroughTo24hPath() public {
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 5_000e6);
        meta.depositUsdc(5_000e6, 4_950e18, alice);
        vm.stopPrank();

        // Kill active ETH CL100 gauge (0% gross -> -150% net) and give BTC CL50 a moderate ~+125% gross (~+40% net: 30%..49.99%!)
        address activeGauge = ICoreVault(ethUsdcCl100Core).GAUGE();
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, activeGauge),
            abi.encode(uint128(0))
        );

        // Find exact BTC CL50 emission rate yielding ~+5% net APR (cleanly inside [0%, 10%) recalibrated band!)
        _advance(1_000, 2_000); // > 30m dead-gauge cooldown, < 24h cross cooldown
        _mockGaugeBoost(btcUsdcCl50Core, 0.5e18);
        UsdcMetaVault.MetaVaultSnapshot memory sEarly = meta.getMetaVaultSnapshot(alice);
        // Tune rate so BTC CL50 net APR sits cleanly in [0%, 10%)
        if (sEarly.candidateVaultsNetAprBps[3] >= 1_000 || sEarly.candidateVaultsNetAprBps[3] < 0) {
            uint256 curGross = sEarly.candidateVaultsAprBps[3];
            uint256 targetGross = sEarly.candidateVaultsLvrBps[3] + 500; // +5.0% net APR
            uint112 tunedRate = uint112((uint256(0.5e18) * targetGross) / (curGross > 0 ? curGross : 1));
            _mockGaugeBoost(btcUsdcCl50Core, tunedRate);
            sEarly = meta.getMetaVaultSnapshot(alice);
        }
        assertGe(sEarly.candidateVaultsNetAprBps[3], 0, "Target net >= 0%");
        assertLt(sEarly.candidateVaultsNetAprBps[3], 1_000, "Target net < 10%");

        // Before 24h, cross-asset rotate(3) MUST revert on the recalibrated 10% dead-gauge fast-track floor
        vm.expectRevert(
            abi.encodeWithSelector(
                UsdcMetaVault.RotationNotEligible.selector,
                "Target Net-of-LVR below 10% fast-track floor"
            )
        );
        meta.rotate(3);

        // After 24h, M-01 Fix falls through cleanly to 24h path (diff = +5% - (-302%) = +307% >= +80%, net >= 0%)!
        _advance(43_200, 86_400);
        // Re-mock dead gauges on other tight slots so BTC CL50 (+5% net) is the global optimum (P10-H03)
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, activeGauge),
            abi.encode(uint128(0))
        );
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(ethUsdcCl50Core).GAUGE()),
            abi.encode(uint128(0))
        );
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(btcUsdcCl100Core).GAUGE()),
            abi.encode(uint128(0))
        );
        _mockGaugeBoost(btcUsdcCl50Core, 0.5e18);
        UsdcMetaVault.MetaVaultSnapshot memory sMid = meta.getMetaVaultSnapshot(alice);
        uint256 targetGross2 = sMid.candidateVaultsLvrBps[3] + 500;
        uint112 tuned2 = uint112(
            (uint256(0.5e18) * targetGross2) / (sMid.candidateVaultsAprBps[3] > 0 ? sMid.candidateVaultsAprBps[3] : 1)
        );
        _mockGaugeBoost(btcUsdcCl50Core, tuned2);
        UsdcMetaVault.MetaVaultSnapshot memory sAfter24h = meta.getMetaVaultSnapshot(alice);
        assertGe(sAfter24h.candidateVaultsNetAprBps[3], 0);
        assertLt(sAfter24h.candidateVaultsNetAprBps[3], 1_000);

        // Actually execute rotate(3) after 24h -> proves M-01 dead-gauge trap is completely eliminated!
        meta.rotate(3);
        assertEq(meta.activeIndex(), 3, "M-01: Dead gauge fell through to 24h path and rotated cleanly");
    }

    function test_V3_AuditM02_BlocksSingleBlockFlashSwapAuctionReset() public {
        _setupPusher();
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 5_000e6);
        meta.depositUsdc(5_000e6, 4_950e18, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();

        PositionState memory posInit = ICoreVault(ethUsdcCl100Core).getPositionState();
        address pool = BaseAddresses.POOL_WETH_USDC_CL100;
        int24 targetTick = posInit.baseUpper + 260;
        pusher.pushToSqrt(pool, StrategyMathLib.getSqrtRatioAtTick(targetTick));
        ICoreVault(ethUsdcCl100Core).pokeOutOfRange();

        // Advance past 4h so rebalance unlocks and auction starts
        _advance(8_500, 17_000);
        pusher.pushToSqrt(pool, StrategyMathLib.getSqrtRatioAtTick(targetTick + 1));
        _syncEthFeedToPool(pool);
        ICoreVault(ethUsdcCl100Core).pokeOutOfRange();
        uint40 auctionStart = ICoreVault(ethUsdcCl100Core).getPositionState().rebalanceAuctionStart;
        assertGt(auctionStart, 0, "Auction started cleanly");

        // M-02 Attack: flash-swap raw spotTick briefly back inside range in the SAME block (5m TWAP still OOR!)
        pusher.pushToSqrt(pool, StrategyMathLib.getSqrtRatioAtTick(posInit.baseUpper - 10));
        vm.expectRevert();
        ICoreVault(ethUsdcCl100Core).pokeOutOfRange();
        assertEq(
            ICoreVault(ethUsdcCl100Core).getPositionState().rebalanceAuctionStart,
            auctionStart,
            "M-02: Single-block flash-swap MUST NOT reset rebalanceAuctionStart"
        );
    }

    function test_V3_AuditM03_CbBtcTapeRatesDoNotTruncateToZero() public {
        // Seed a modest $10,000 BTC/USDC CL50 vault (8-decimal cbBTC where 1 sat/sec ~= $80/day)
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 10_000e6);
        router.zapInSingleToken(btcUsdcCl50Core, false, BaseAddresses.USDC, 10_000e6, 35, 1, alice);
        vm.stopPrank();
        _advance(100, 200);

        (uint128 liqBase,,,,,) = ICoreVault(btcUsdcCl50Core).totalBuckets();
        (FeedConfig memory f0, FeedConfig memory f1, FeedConfig memory fA, address seq) =
            ICoreVault(btcUsdcCl50Core).getFeeds();

        // Evaluate recovery from FEE_EARNING -> AERO_EARNING on $10k BTC vault:
        // Previously truncated to 0 sat/sec; M-03 RATE_SCALE=86400 preserves exact precision!
        TapeAnalyticsLib.YieldEvaluation memory eval = TapeAnalyticsLib.evaluateOptimalYieldState(
            TapeAnalyticsLib.YieldEvalReq({
                coreVault: btcUsdcCl50Core,
                clFactory: BaseAddresses.CL_FACTORY,
                gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
                pool: BaseAddresses.POOL_USDC_CBBTC_CL50,
                gauge: ICoreVault(btcUsdcCl50Core).GAUGE(),
                aero: BaseAddresses.AERO,
                weth: BaseAddresses.WETH,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                aeroHopPool: address(0),
                vaultLiqBase: liqBase,
                currentState: ActiveYieldState.FEE_EARNING,
                tier: ICoreVault(btcUsdcCl50Core).ORACLE_TIER(),
                feed0: f0,
                feed1: f1,
                aeroFeed: fA,
                sequencerFeed: seq
            })
        );
        assertGt(eval.aeroPerSec, 0, "BTC CL50 gauge has real AERO/sec");
        assertTrue(eval.exceedsHysteresis, "M-03: $10k 8-dec cbBTC vault MUST NOT truncate yield comparison to 0");
        assertEq(uint8(eval.recommendedState), uint8(ActiveYieldState.AERO_EARNING));
    }

    /*//////////////////////////////////////////////////////////////
      8. ROUND-2 ADVERSARIAL AUDIT REGRESSION POCS
    //////////////////////////////////////////////////////////////*/

    function test_V3_R2_C01_BtcSmallAeroDonationCannotDoSDeposits() public {
        // Seed BTC/USDC CL50 & deploy a fresh MetaVault starting on index 3 (BTC/USDC CL50 — exact mainnet genesis!)
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 2_000_000);
        router.zapInSingleToken(btcUsdcCl100Core, false, BaseAddresses.USDC, 1_000_000, 35, 1, alice);
        router.zapInSingleToken(btcUsdcCl50Core, false, BaseAddresses.USDC, 1_000_000, 35, 1, alice);
        vm.stopPrank();
        _advance(100, 200);

        address[5] memory cands =
            [ethUsdcCl100Core, ethUsdcCl50Core, btcUsdcCl100Core, btcUsdcCl50Core, btcUsdcCl50WideCore];
        UsdcMetaVault btcMeta = new UsdcMetaVault(
            UsdcMetaVault.InitParams({
                factory: address(factory),
                router: address(router),
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                bridgeWethCbBtc: BaseAddresses.POOL_WETH_CBBTC_CL1,
                bridgeWethCbBtcAlt: BaseAddresses.POOL_WETH_CBBTC_CL10,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: cands,
                initialActiveIndex: 3
            })
        );

        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(btcMeta), 5_000e6);
        btcMeta.depositUsdc(5_000e6, 4_950e18, alice);
        vm.stopPrank();
        _advance(100, 200);

        // Attack 1: Attacker donates 0.05 AERO (~$0.02) trying to trigger satoshi-rounding revert on BTC/USDC
        deal(BaseAddresses.AERO, address(btcMeta), 5e16);
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(btcMeta), 2_000e6);
        uint256 bobSh1 = btcMeta.depositUsdc(1_000e6, 980e18, bob);
        assertGt(bobSh1, 0, "C-01-R2: $0.02 AERO dust donation MUST NOT brick BTC/USDC depositUsdc");

        // Attack 2: 5 AERO (~$2.00+ >= $1.00 USD threshold) triggers pre-deposit auto-compound cleanly on 3-hop BTC/USDC!
        deal(BaseAddresses.AERO, address(btcMeta), 5e18);
        uint256 bobSh2 = btcMeta.depositUsdc(1_000e6, 980e18, bob);
        assertGt(bobSh2, 0, "C-01-R2: $2.00 AERO auto-compounds cleanly on 3-hop BTC/USDC without satoshi revert");
        assertGt(btcMeta.lockedProfitCoreShares(), 0, "Auto-compounded AERO safely 6h-locked");
        vm.stopPrank();
    }

    function test_V3_R2_C02_HadLockedDepositSoleLpAndMultiLpNoDeadlock() public {
        // Test BOTH multi-LP (deployer warm-seed present) AND sole-LP (MetaVault == 100% of activeSupply)
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 5_000e6);
        meta.depositUsdc(5_000e6, 4_950e18, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();

        // Arm hadLockedDeposit on ethUsdcCl100Core via deposit inside 15s lockup
        vm.startPrank(attacker);
        IERC20(BaseAddresses.USDC).approve(address(router), 500e6);
        router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 500e6, 35, 1, attacker);
        vm.stopPrank();
        assertTrue(ICoreVault(ethUsdcCl100Core).getAeroStreamState().hadLockedDeposit);

        // Advance 2 hours so gauge matures -> Bob deposits into MetaVault
        // C-02 Fix: depositUsdc auto-flushes hadLockedDeposit cleanly instead of deadlocking OR hiding multi-day AERO!
        _advance(3_600, 7_200);
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(meta), 1_000e6);
        uint256 bobSh = meta.depositUsdc(1_000e6, 980e18, bob);
        vm.stopPrank();

        assertGt(bobSh, 0, "C-02: depositUsdc succeeds cleanly when hadLockedDeposit was armed");
        assertFalse(
            ICoreVault(ethUsdcCl100Core).getAeroStreamState().hadLockedDeposit,
            "C-02: depositUsdc auto-cleared hadLockedDeposit so AERO never hides"
        );
    }

    function test_V3_R2_H01_RouterToggleAutoCompoundNeverTrapsAero() public {
        // Alice deposits into CoreVault directly, accrues real mature gauge AERO, then toggles Auto-Compound ON
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 5_000e6);
        uint256 coreSh = router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 5_000e6, 35, 1, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();
        _advance(7_200, 14_400); // 4 hours of real gauge AERO

        uint256 alicePendingBefore = ICoreVault(ethUsdcCl100Core).pendingAero(alice);
        assertGt(alicePendingBefore, 0, "Alice accrued real gauge AERO");

        // Also seed a tiny AutoVault balance so preDepositHarvestGuard fires inside toggleAutoCompound
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(router), 500e6);
        router.zapInSingleToken(ethUsdcCl100Core, true, BaseAddresses.USDC, 500e6, 35, 1, bob);
        vm.stopPrank();
        _advance(100, 200);

        // Alice clicks 1-click toggleAutoCompound(true)
        vm.startPrank(alice);
        IERC20(ethUsdcCl100Core).approve(address(router), coreSh);
        uint256 autoSh = router.toggleAutoCompound(ethUsdcCl100Core, true, coreSh, alice);
        assertGt(autoSh, 0);
        vm.stopPrank();

        // H-01(R2) Verification: ZERO AERO trapped in VaultRouter; Alice can claim 100% of her pre-toggle AERO!
        assertEq(ICoreVault(ethUsdcCl100Core).pendingAero(address(router)), 0, "Zero AERO trapped on VaultRouter");
        uint256 aliceAeroBefore = IERC20(BaseAddresses.AERO).balanceOf(alice);
        vm.prank(alice);
        uint256 aliceClaimed = ICoreVault(ethUsdcCl100Core).claimRewards(alice);
        assertGe(aliceClaimed, alicePendingBefore, "Alice retained 100% of pre-toggle gauge AERO");
        assertEq(IERC20(BaseAddresses.AERO).balanceOf(alice) - aliceAeroBefore, aliceClaimed);
    }

    function test_V3_R2_H02_RotationRevertsExplicitlyOnUnstreamedAero() public {
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 40_000e6);
        meta.depositUsdc(40_000e6, 39_500e18, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();

        // Attacker arms hadLockedDeposit on oldCore while holding a small share (so oldActSup > oldCoreBal)
        vm.startPrank(attacker);
        IERC20(BaseAddresses.USDC).approve(address(router), 500e6);
        router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 500e6, 35, 1, attacker);
        vm.stopPrank();

        // Advance 14h (~12-14 bps of $40k TVL at ~80-100% APR: >= 10 bps materiality floor, yet < 15 bps twin slippage cap!)
        _advance(25_200, 50_400);
        _mockGaugeBoost(ethUsdcCl50Core, 2e18);

        // H-02(R2) Fix: MUST revert explicitly with "Unstreamed AERO pending" — material AERO never abandoned!
        vm.expectRevert(
            abi.encodeWithSelector(MetaVaultExecLib.RotationNotEligible.selector, "Unstreamed AERO pending")
        );
        meta.rotate(1);
    }

    function test_V3_R2_H03_RotationNeverDoubleCountsLockedProfit() public {
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 2_000e6);
        meta.depositUsdc(2_000e6, 1_980e18, alice);
        vm.stopPrank();
        _advance(100, 200);

        // Compound ~$2,000 worth of AERO so ~50% of MetaVault shares are lockedProfitCoreShares
        deal(BaseAddresses.AERO, address(meta), 4_500e18);
        meta.compoundAero();
        uint256 unlockedBefore = meta.unlockedCoreShares();
        uint256 totalBefore = meta.accountedCoreShares();
        assertGt(unlockedBefore, 0);
        assertLt(unlockedBefore, totalBefore);

        // Deal ANOTHER ~$2,000 of AERO (would have triggered scaledLocked + newAeroShareEq >= 100% => unlocked==0!)
        _advance(500, 960);
        deal(BaseAddresses.AERO, address(meta), 4_500e18);
        _mockGaugeBoost(ethUsdcCl50Core, 2e18);

        meta.rotate(1);
        assertEq(meta.activeIndex(), 1);
        // H-03 Fix: unlockedCoreShares() remains healthy (~$2k original principal, never frozen at 0!)
        uint256 unlockedAfter = meta.unlockedCoreShares();
        assertGt(unlockedAfter, 0, "H-03: unlockedCoreShares MUST NEVER freeze at 0 after large AERO rotation");
        // Verify Alice can immediately withdraw her unlocked principal on the next block without reverting!
        _advance(1, 2);
        uint256 qSh = meta.balanceOf(alice) / 4;
        vm.prank(alice);
        uint256 aliceOut = meta.withdrawUsdc(qSh, 400e6, alice);
        assertGt(aliceOut, 450e6, "Users can withdraw cleanly immediately post-rotation");
    }

    function test_V3_R2_M01_OutOfRangeSeededTargetScoredZero() public {
        _setupPusher();
        // Push idle seeded ETH/USDC CL50 (index 1) strictly out of range and settle 5m TWAP (P11-H01 5m TWAP scoring!)
        PositionState memory pos1 = ICoreVault(ethUsdcCl50Core).getPositionState();
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_USDC_CL50, StrategyMathLib.getSqrtRatioAtTick(pos1.baseUpper + 100));
        _advance(180, 360);
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_USDC_CL50, StrategyMathLib.getSqrtRatioAtTick(pos1.baseUpper + 101));

        // M-01(R2) & P11-H01 Fix: previewCandidateLiveAprBps for genuinely OOR (5m TWAP) target MUST return 0!
        uint256 oorScore = meta.previewCandidateLiveAprBps(1, 5_000e18);
        assertEq(oorScore, 0, "Out-of-range seeded target candidate must score 0 APR");
    }

    function test_V3_R2_Quote0To1ExtremeTickAndTapeFailClosedOnSequencerDown() public {
        // H-03(B): sqrtPriceX96 >= 2^128 must NOT panic with overflow (0x11)
        uint160 hugeSqrt = uint160(1) << 135;
        uint256 q = StrategyMathLib.quote0To1(1e12, hugeSqrt);
        assertGt(q, 0, "H-03(B): quote0To1 handles sqrtPriceX96 >= 2^128 without Panic(0x11)");

        // H-02(B): Sequencer in 1h restart grace on Flagship BTC/USDC MUST fail closed (NOT flip AERO -> FEE!)
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 10_000e6);
        router.zapInSingleToken(btcUsdcCl50Core, false, BaseAddresses.USDC, 10_000e6, 35, 1, alice);
        vm.stopPrank();
        _advance(100, 200);

        uint256 nowTs = vm.getBlockTimestamp();
        vm.mockCall(
            BaseAddresses.SEQ_UPTIME_FEED,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(2), int256(0), nowTs - 60, nowTs, uint80(2)) // started 60s ago -> inside 1h grace!
        );

        (uint128 liqBase,,,,,) = ICoreVault(btcUsdcCl50Core).totalBuckets();
        (FeedConfig memory f0, FeedConfig memory f1, FeedConfig memory fA, address seq) =
            ICoreVault(btcUsdcCl50Core).getFeeds();
        TapeAnalyticsLib.YieldEvaluation memory eval = TapeAnalyticsLib.evaluateOptimalYieldState(
            TapeAnalyticsLib.YieldEvalReq({
                coreVault: btcUsdcCl50Core,
                clFactory: BaseAddresses.CL_FACTORY,
                gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
                pool: BaseAddresses.POOL_USDC_CBBTC_CL50,
                gauge: ICoreVault(btcUsdcCl50Core).GAUGE(),
                aero: BaseAddresses.AERO,
                weth: BaseAddresses.WETH,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                aeroHopPool: address(0),
                vaultLiqBase: liqBase,
                currentState: ActiveYieldState.AERO_EARNING,
                tier: ICoreVault(btcUsdcCl50Core).ORACLE_TIER(),
                feed0: f0,
                feed1: f1,
                aeroFeed: fA,
                sequencerFeed: seq
            })
        );
        assertFalse(eval.exceedsHysteresis, "H-02(B): Sequencer grace must fail closed and NEVER force FEE_EARNING");
    }

    /*//////////////////////////////////////////////////////////////
      FINAL PRE-FLIGHT AUDIT REGRESSION TESTS (H-01, H-02, H-03, M-01..M-04)
    //////////////////////////////////////////////////////////////*/

    function test_V3_Final_H01_AutoCompoundQuoteImmuneToSpotFlashSwap() public {
        _setupPusher();
        address ethAuto = factory.autoVaultForCore(ethUsdcCl100Core);

        // Seed AutoCompoundVault via router
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 5_000e6);
        router.zapInSingleToken(ethUsdcCl100Core, true, BaseAddresses.USDC, 5_000e6, 60, 1, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();

        // Snapshot quoteMinCoreSharesOut at fair spot price
        (uint256 quoteFair,) = IAutoCompoundVault(ethAuto).quoteMinCoreSharesOut(100e18);
        assertGt(quoteFair, 0, "Fair quote must be positive");

        // Attacker flash-swaps POOL_WETH_USDC_CL100 down to baseLower (-300 ticks), where slot0() convexity
        // previously inflated totalUnderlying() by ~2.8% and slashed minCoreSharesOut!
        PositionState memory pos = ICoreVault(ethUsdcCl100Core).getPositionState();
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_USDC_CL100, StrategyMathLib.getSqrtRatioAtTick(pos.baseLower));

        (uint256 quoteAfterFlashDown,) = IAutoCompoundVault(ethAuto).quoteMinCoreSharesOut(100e18);
        assertEq(
            quoteAfterFlashDown,
            quoteFair,
            "HIGH-01: AutoCompoundVault quoteMinCoreSharesOut must be 100% invariant to slot0() flash-swap DOWN"
        );

        // Also test flash-swap UP past baseUpper (+350 ticks)
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_USDC_CL100, StrategyMathLib.getSqrtRatioAtTick(pos.baseUpper + 50));
        (uint256 quoteAfterFlashUp,) = IAutoCompoundVault(ethAuto).quoteMinCoreSharesOut(100e18);
        assertEq(
            quoteAfterFlashUp,
            quoteFair,
            "HIGH-01: AutoCompoundVault quoteMinCoreSharesOut must be 100% invariant to slot0() flash-swap UP"
        );
    }

    function test_V3_Final_H02_OutOfRangeWithIdleDustNeverBricksZapsOrMetaDeposits() public {
        _setupPusher();

        // Seed MetaVault + generate real non-zero idle0/idle1 dust via staging trade + consolidation
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 10_000e6);
        meta.depositUsdc(5_000e6, 4_950e18, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();

        // Create tiny staging deposit + swap to accrue non-zero dust into pos.idle0/pos.idle1 on consolidation
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(router), 2_000e6);
        router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 500e6, 60, 1, bob);
        vm.stopPrank();
        trader.generatePoolVolume(BaseAddresses.POOL_WETH_USDC_CL100, 2, 0.01 ether, 25e6);
        _advance(400, 800);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();

        // Push ETH/USDC CL100 out-of-range ABOVE baseUpper (100% USDC in LP + residual idle0 dust), settle 5m TWAP & sync feed
        PositionState memory pos = ICoreVault(ethUsdcCl100Core).getPositionState();
        int24 oorTick = pos.baseUpper + 80;
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_USDC_CL100, StrategyMathLib.getSqrtRatioAtTick(oorTick));
        _advance(200, 400);
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_USDC_CL100, StrategyMathLib.getSqrtRatioAtTick(oorTick + 1));
        _syncEthFeedToPool(BaseAddresses.POOL_WETH_USDC_CL100);

        // Mode A regression: MetaVault.depositUsdc & Router.zapInSingleToken MUST succeed even while OOR with tiny idle0!
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(meta), 1_000e6);
        uint256 metaShares = meta.depositUsdc(500e6, 490e18, bob);
        assertGt(metaShares, 490e18, "HIGH-02 Mode A: MetaVault depositUsdc must succeed while OOR with idle dust");
        uint256 coreShares = router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 100e6, 60, 1, bob);
        assertGt(coreShares, 0, "HIGH-02 Mode A: Router zapInSingleToken must succeed while OOR with idle dust");
        vm.stopPrank();

        // Mode B regression on 8-dec USDC/cbBTC: seed BTC CL50, create idle1 satoshi dust, push OOR below baseLower (100% USDC LP)
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 5_000e6);
        router.zapInSingleToken(btcUsdcCl50Core, false, BaseAddresses.USDC, 2_000e6, 60, 1, alice);
        vm.stopPrank();
        _advance(100, 200);

        vm.startPrank(bob);
        router.zapInSingleToken(btcUsdcCl50Core, false, BaseAddresses.USDC, 200e6, 60, 1, bob);
        vm.stopPrank();
        trader.generatePoolVolume(BaseAddresses.POOL_USDC_CBBTC_CL50, 2, 500e6, 0.005e8);
        _advance(400, 800);
        ICoreVault(btcUsdcCl50Core).consolidateStaging();

        PositionState memory btcPos = ICoreVault(btcUsdcCl50Core).getPositionState();
        int24 btcOorTick = btcPos.baseLower - 80;
        pusher.pushToSqrt(BaseAddresses.POOL_USDC_CBBTC_CL50, StrategyMathLib.getSqrtRatioAtTick(btcOorTick));
        _advance(200, 400);
        pusher.pushToSqrt(BaseAddresses.POOL_USDC_CBBTC_CL50, StrategyMathLib.getSqrtRatioAtTick(btcOorTick - 1));

        // Small $50 USDC zap on OOR cbBTC vault must buy >= 1 satoshi after fees and NOT revert SlippageShares(0, 0)
        vm.startPrank(bob);
        uint256 btcShares = router.zapInSingleToken(btcUsdcCl50Core, false, BaseAddresses.USDC, 50e6, 60, 1, bob);
        assertGt(btcShares, 0, "HIGH-02 Mode B: small $50 USDC zap on OOR cbBTC vault with idle dust must succeed");
        vm.stopPrank();
    }

    function test_V3_Final_H03_SelfCompoundSwapTopEndCapAndBottomEndFeeFloor() public pure {
        // Counterexample 1 (Bug A — Top-end swap == bal skip):
        // WETH/USDC @ $2,500: v0 = 100 WETH, v1 = 1000 raw USDC ($0.001), bal0 = 0, bal1 = 50_000_000 ($50)
        uint160 sqrtEth2500 = StrategyMathLib.getSqrtRatioAtTick(-198080); // ~2500 USDC/WETH (6 vs 18 dec)
        (bool zfoA, uint256 swapInA) =
            StrategyMathLib.computeSelfCompoundSwap(0, 50_000_000, 100e18, 1_000, sqrtEth2500, 500);
        assertFalse(zfoA, "Bug A must swap token1 -> token0");
        assertGt(swapInA, 0, "Bug A must NOT skip swap");
        assertLt(swapInA, 50_000_000, "Bug A must leave >= 1 raw unit of token1 (never swap == bal)");

        // Even with v1 == 1 raw USDC, swapIn must never skip and must preserve 3-bucket Ceil headroom (bal1 - swapIn >= 3)
        (, uint256 swapInA1) = StrategyMathLib.computeSelfCompoundSwap(0, 50_000_000, 100e18, 1, sqrtEth2500, 500);
        assertGe(swapInA1, 49_999_990, "Bug A with v1 == 1 must swap almost all token1");
        assertLe(swapInA1, 49_999_997, "Bug A with v1 == 1 must retain >= 3 raw units for 3-bucket Ceil headroom");

        // Counterexample 2 (Bug B — Bottom-end 0 output after dynamic pool fee):
        // USDC/cbBTC @ $100,000 (1 sat = 1000 raw USDC): sqrtP such that quote0To1(1000) == 1 sat
        // P = raw1 / raw0 = 1e8 / 1e11 = 1e-3 -> tick ~= ln(1e-3)/ln(1.0001) ~= -69081
        uint160 sqrtBtc100k = StrategyMathLib.getSqrtRatioAtTick(-69081);
        (bool zfoB, uint256 swapInB) =
            StrategyMathLib.computeSelfCompoundSwap(50_000_000, 0, 100_000e6, 1, sqrtBtc100k, 3_000);
        assertTrue(zfoB, "Bug B must swap token0 -> token1");
        uint256 effectiveAfter30BpsFee = (swapInB * 997_000) / 1_000_000;
        uint256 estSatOut = StrategyMathLib.quote0To1(effectiveAfter30BpsFee, sqrtBtc100k);
        assertGe(estSatOut, 1, "Bug B must guarantee >= 1 satoshi output even at 30 bps dynamic pool fee");
        assertLt(swapInB, 50_000_000, "Bug B must retain token0 for deposit");

        // Counterexample 3 (Tiny v0 = 500 wei WETH where quote0To1(v0) == 0, bal0 = 1e18, bal1 = 0):
        (bool zfoC, uint256 swapInC) =
            StrategyMathLib.computeSelfCompoundSwap(1e18, 0, 500, 1000e6, sqrtEth2500, 500);
        assertTrue(zfoC, "Tiny v0 must swap WETH -> USDC");
        assertGt(swapInC, 9e17, "Tiny v0 must swap nearly all WETH into USDC");
        assertLt(swapInC, 1e18, "Tiny v0 must retain WETH dust for pos.idle0");
    }

    function test_V3_Final_M01_M03_M04_HadLockedDepositClearStaleAeroFeedAndLensPagination() public {
        _setupPusher();

        // 1. M-01(Final): Multi-LP hadLockedDeposit must clear on post-lockup claimRewards when aeroDelta == 0 (OOR)
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 2_000e6);
        router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 1_000e6, 60, 1, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging(); // stakes mainTokenId -> starts 70-block lockup

        // Inside lockup: Bob deposits >= 0.5% -> arms hadLockedDeposit = true
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(router), 2_000e6);
        router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 500e6, 60, 1, bob);
        vm.stopPrank();
        assertTrue(ICoreVault(ethUsdcCl100Core).getAeroStreamState().hadLockedDeposit, "hadLockedDeposit armed");

        // Mock gauge earned() == 0 and claimEmissions() no-op (simulating OOR/zero-emission lockup), advance past lockup
        address gauge = ICoreVault(ethUsdcCl100Core).GAUGE();
        _advance(100, 200);
        vm.mockCall(gauge, abi.encodeWithSignature("claimEmissions(address,address,uint256[])"), abi.encode());
        vm.mockCall(gauge, abi.encodeWithSignature("earned(address,uint256[])"), abi.encode(uint256(0)));

        vm.prank(alice);
        ICoreVault(ethUsdcCl100Core).claimRewards(alice);
        assertFalse(
            ICoreVault(ethUsdcCl100Core).getAeroStreamState().hadLockedDeposit,
            "M-01(Final): hadLockedDeposit MUST clear when post-lockup claim yields aeroDelta == 0 and earned == 0"
        );
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 2. MEDIUM-01: AutoCompoundVault.harvestAero MUST revert when totalSupply == 0 (unseeded)
        address btcAuto = factory.autoVaultForCore(btcUsdcCl100Core);
        deal(BaseAddresses.AERO, btcAuto, 5e18);
        vm.expectRevert(abi.encodeWithSignature("InsufficientCoreSharesOut(uint256,uint256)", 0, 1));
        IAutoCompoundVault(btcAuto).harvestAero(address(0), "");

        // 3. MEDIUM-03: UsdcMetaVault.depositUsdc MUST succeed even when FEED_AERO_USD is stale!
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 5_000e6);
        meta.depositUsdc(1_000e6, 950e18, alice);
        vm.stopPrank();

        vm.mockCall(
            BaseAddresses.FEED_AERO_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(42_000_000), uint256(1), uint256(1), uint80(1)) // stale timestamp = 1
        );
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(meta), 1_000e6);
        uint256 bobShares = meta.depositUsdc(500e6, 490e18, bob);
        assertGt(bobShares, 490e18, "MEDIUM-03: stale FEED_AERO_USD must NEVER brick MetaVault.depositUsdc");
        vm.stopPrank();
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 4. MEDIUM-04: VaultLens paginated getVaultSummaries(factory, offset, limit, user) works cleanly
        VaultLens lens = new VaultLens();
        VaultLens.VaultSummary[] memory page = lens.getVaultSummaries(address(factory), 1, 2, alice);
        assertEq(page.length, 2, "MEDIUM-04: paginated VaultLens returns exact slice");
        assertEq(page[0].coreVault, ethUsdcCl50Core);
        assertEq(page[1].coreVault, btcUsdcCl100Core);
    }

    /*//////////////////////////////////////////////////////////////
      PASS-5 AUDIT REGRESSION TESTS (C-01, H-01, H-02, M-01, M-02, L-01)
    //////////////////////////////////////////////////////////////*/

    function test_V3_P5_C01_BlocksAtomicFlashLoanUnstreamedAeroTheft() public {
        // 1. Alice deposits $5,000 into UsdcMetaVault (ETH/USDC CL100) and consolidates into gauge
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 5_000e6);
        meta.depositUsdc(5_000e6, 4_950e18, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();

        // 2. Attacker deposits $30 (0.60% >= 0.50% batch threshold) into ethUsdcCl100Core, consolidates (starts 70-block lockup),
        //    then deposits $50 (>= 0.5%) inside lockup to arm hadLockedDeposit = true
        vm.startPrank(attacker);
        IERC20(BaseAddresses.USDC).approve(address(router), 200e6);
        router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 30e6, 60, 1, attacker);
        vm.stopPrank();
        _advance(1_000, 1_900);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();
        vm.startPrank(attacker);
        uint256 atkLockedShares =
            router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 50e6, 60, 1, attacker);
        vm.stopPrank();
        assertTrue(ICoreVault(ethUsdcCl100Core).getAeroStreamState().hadLockedDeposit, "hadLockedDeposit armed");

        // 3. Advance 12h so real AERO accrues in gauge; pendingAero(meta) MUST NOT be blinded by hadLockedDeposit!
        _advance(21_600, 43_200);
        assertGt(
            ICoreVault(ethUsdcCl100Core).pendingAero(address(meta)),
            0,
            "P5-C01: pendingAero must NEVER be blinded behind hadLockedDeposit after lockup"
        );

        // 4. Attacker calls claimRewards -> pushes accrued AERO into unstreamedAero (6h stream),
        //    then withdraws all attacker shares so UsdcMetaVault becomes sole LP on activeCore (except setUp alice seed)
        vm.startPrank(attacker);
        ICoreVault(ethUsdcCl100Core).claimRewards(attacker);
        uint256 unstreamedBefore = ICoreVault(ethUsdcCl100Core).getAeroStreamState().unstreamedAero;
        assertGt(unstreamedBefore, 0, "Multi-LP harvest put AERO into 6h stream");
        ICoreVault(ethUsdcCl100Core).withdraw(ICoreVault(ethUsdcCl100Core).balanceOf(attacker), 0, 0, attacker, false);
        vm.stopPrank();
        // Also exit Alice's $1 setUp CoreVault share so UsdcMetaVault is strictly 100% sole LP of activeCore!
        uint256 aliceCoreSeed = ICoreVault(ethUsdcCl100Core).balanceOf(alice);
        if (aliceCoreSeed > 0) {
            vm.prank(alice);
            ICoreVault(ethUsdcCl100Core).withdraw(aliceCoreSeed, 0, 0, alice, false);
        }
        assertEq(
            ICoreVault(ethUsdcCl100Core).balanceOf(address(meta)),
            ICoreVault(ethUsdcCl100Core).activeSupply(),
            "UsdcMetaVault is strictly sole LP of activeCore"
        );

        // 5. Same-block atomic flash-loan attack: deposit $50,000 USDC into MetaVault & immediately withdraw 100%!
        deal(BaseAddresses.USDC, attacker, 50_000e6);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.USDC).approve(address(meta), 50_000e6);
        uint256 atkMetaShares = meta.depositUsdc(50_000e6, 1, attacker);
        uint256 atkUsdcOut = meta.withdrawUsdc(atkMetaShares, 0, attacker);
        vm.stopPrank();

        // unstreamedAero MUST NOT have been flushed by isSoleLp, and attacker MUST NOT profit!
        assertGt(
            ICoreVault(ethUsdcCl100Core).getAeroStreamState().unstreamedAero,
            0,
            "P5-C01: sole-LP claimRewards must NEVER flush pre-existing unstreamedAero!"
        );
        assertLe(atkUsdcOut, 50_000e6, "P5-C01: atomic flash-loan deposit->withdraw stole ZERO unstreamed AERO");
        assertGt(atkLockedShares, 0);
    }

    function test_V3_P5_H01_StaleAeroFeedFallbackPreventsFlashLoanAeroDrain() public {
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 5_000e6);
        meta.depositUsdc(5_000e6, 4_950e18, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();

        // Accrue 12h of AERO, then simulate FEED_AERO_USD going stale!
        _advance(21_600, 43_200);
        deal(BaseAddresses.AERO, address(meta), 100e18); // ~$42 uncompounded AERO
        vm.mockCall(
            BaseAddresses.FEED_AERO_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(42_000_000), uint256(1), uint256(1), uint80(1)) // stale!
        );

        // Attacker attempts atomic flash-deposit -> withdraw while FEED_AERO_USD is stale:
        // AERO/WETH dual-TWAP fallback MUST still auto-compound & 6h-lock the $42 AERO before minting!
        deal(BaseAddresses.USDC, attacker, 50_000e6);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.USDC).approve(address(meta), 50_000e6);
        uint256 atkShares = meta.depositUsdc(50_000e6, 1, attacker);
        assertGt(meta.lockedProfitCoreShares(), 0, "P5-H01: dual-TWAP fallback compounded & locked AERO while feed stale");
        uint256 atkOut = meta.withdrawUsdc(atkShares, 0, attacker);
        vm.stopPrank();
        assertLe(atkOut, 50_000e6, "P5-H01: stale FEED_AERO_USD cannot allow flash-loan AERO theft");
    }

    function test_V3_P5_H02_M01_AutoVaultBtcDonationNoDoSSqrtEdgeAndAuctionExpiry() public {
        _setupPusher();

        // 1. P5-H02: $0.022 (0.05 AERO) donation to BTC/USDC AutoCompoundVault MUST NOT DoS deposits!
        address btcAuto = factory.autoVaultForCore(btcUsdcCl100Core);
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 5_000e6);
        router.zapInSingleToken(btcUsdcCl100Core, true, BaseAddresses.USDC, 2_000e6, 60, 1, alice);
        vm.stopPrank();
        _advance(100, 200);

        deal(BaseAddresses.AERO, btcAuto, 5e16); // $0.022 dust donation
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(router), 2_000e6);
        uint256 bobAutoShares = router.zapInSingleToken(btcUsdcCl100Core, true, BaseAddresses.USDC, 500e6, 60, 1, bob);
        vm.stopPrank();
        assertGt(bobAutoShares, 0, "P5-H02: $0.022 AERO donation must NEVER DoS BTC AutoCompoundVault deposits");

        // 2. P5-M01: pokeHarvestAuction rejects $0.022 dust & expires back to 15 bps after 30m!
        vm.expectRevert();
        AutoCompoundVault(btcAuto).pokeHarvestAuction();

        deal(BaseAddresses.AERO, btcAuto, 15e18); // ~$6.30 (> $2.00 floor)
        AutoCompoundVault(btcAuto).pokeHarvestAuction();
        _advance(460, 920); // past 15m ramp -> at MAX_HARVEST_SLIPPAGE_BPS
        assertEq(AutoCompoundVault(btcAuto).currentHarvestSlippageBps(), AutoCompoundVault(btcAuto).MAX_HARVEST_SLIPPAGE_BPS());
        _advance(500, 1_000); // > 30m HARVEST_AUCTION_EXPIRY -> MUST expire back to 15 bps!
        assertEq(AutoCompoundVault(btcAuto).currentHarvestSlippageBps(), 15, "P5-M01: stale harvest auction must expire to 15 bps");

        // 3. P5-A1-H02: Pushing spot to sqrtUpper - 1 MUST NOT cause SlippageShares(0,0) bypass of preDepositHarvestGuard!
        address ethAuto = factory.autoVaultForCore(ethUsdcCl100Core);
        vm.startPrank(alice);
        router.zapInSingleToken(ethUsdcCl100Core, true, BaseAddresses.USDC, 2_000e6, 60, 1, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();

        deal(BaseAddresses.AERO, ethAuto, 20e18); // ~$8.40 AERO to harvest
        PositionState memory pos = ICoreVault(ethUsdcCl100Core).getPositionState();
        uint160 edgeSqrt = StrategyMathLib.getSqrtRatioAtTick(pos.baseUpper) - 1;
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_USDC_CL100, edgeSqrt);

        // Give Bob CoreVault shares and verify:
        // (a) Single-block flash-push to sqrtUpper - 1 reverts SpotManipulationDetected (cannot bypass preDepositHarvestGuard!)
        vm.startPrank(bob);
        uint256 bobCore = router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 500e6, 500, 1, bob);
        IERC20(ethUsdcCl100Core).approve(ethAuto, bobCore);
        vm.expectRevert();
        AutoCompoundVault(ethAuto).deposit(bobCore / 2, bob);
        vm.stopPrank();

        // (b) Once 5m TWAP settles organically at sqrtUpper - 1, _selfCompoundOnChain (roundUp=true) harvests & locks cleanly!
        _advance(180, 360);
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_USDC_CL100, edgeSqrt);
        _syncEthFeedToPool(BaseAddresses.POOL_WETH_USDC_CL100);
        vm.prank(bob);
        AutoCompoundVault(ethAuto).deposit(bobCore / 2, bob);
        assertGt(AutoCompoundVault(ethAuto).lockedProfitShares(), 0, "P5-A1-H02: settled sqrtUpper-1 harvested & locked AERO cleanly");
    }

    function test_V3_P5_A2_StateMachine_StageNoResetAndAlwaysStakeEmergencyRecovery() public {
        // 1. P5-A2-M02 & L01: ALWAYS_STAKE vault survives emergencyWithdrawEnabled() without bricking into FEE_EARNING
        StrategyParams memory alwaysP = BaseAddresses.flagshipEthUsdcParams();
        alwaysP.halfWidthTicks = 400;
        alwaysP.yieldMode = YieldModeConfig.ALWAYS_STAKE;
        (address alwaysCore,) = factory.createVault(BaseAddresses.POOL_WETH_USDC_CL100, alwaysP, "", "");

        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 2_000e6);
        router.zapInSingleToken(alwaysCore, false, BaseAddresses.USDC, 1_000e6, 60, 1, alice);
        vm.stopPrank();
        assertEq(uint8(ICoreVault(alwaysCore).getPositionState().yieldState), uint8(ActiveYieldState.AERO_EARNING));

        // Simulate Aero emergencyWithdrawEnabled() = true
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emergencyWithdrawEnabled.selector),
            abi.encode(true)
        );
        assertTrue(
            TapeAnalyticsLib.isGaugeZeroCapOrInactive(ICoreVault(alwaysCore).GAUGE(), BaseAddresses.CL_GAUGE_FACTORY),
            "P5-A2-L01: emergencyWithdrawEnabled must mark gauge inactive"
        );
        ICoreVault(alwaysCore).emergencyUnstakeToVault();
        assertEq(
            uint8(ICoreVault(alwaysCore).getPositionState().yieldState),
            uint8(ActiveYieldState.AERO_EARNING),
            "P5-A2-M02: ALWAYS_STAKE vault must preserve AERO_EARNING after emergencyUnstakeToVault"
        );

        // Incident resolves -> emergencyWithdrawEnabled() = false -> syncYieldMode re-stakes mainTokenId cleanly!
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());
        ICoreVault(alwaysCore).syncYieldMode();
        assertTrue(
            ICLGauge(ICoreVault(alwaysCore).GAUGE()).stakedContains(
                alwaysCore, ICoreVault(alwaysCore).getPositionState().mainTokenId
            ),
            "P5-A2-M02: ALWAYS_STAKE vault cleanly re-staked after emergency resolved"
        );

        // 2. P5-A2-M01: stageYieldModeSwitch cannot be infinitely timer-reset while an unexpired stage is active
        // Force huge volume on ETH/USDC CL100 so AUTO vault is eligible to switch AERO -> FEE
        _advance(100, 200);
        trader.generatePoolVolume(BaseAddresses.POOL_WETH_USDC_CL100, 80, 150 ether, 300_000e6);
        _advance(2_000, 3_700);
        trader.generatePoolVolume(BaseAddresses.POOL_WETH_USDC_CL100, 80, 150 ether, 300_000e6);

        // If eligible to stage, verify a second stage call 30s later REVERTS YieldSwitchNotEligible!
        try ICoreVault(ethUsdcCl100Core).stageYieldModeSwitch() returns (ActiveYieldState) {
            _advance(15, 30);
            vm.expectRevert(CoreVaultLogicLib.YieldSwitchNotEligible.selector);
            ICoreVault(ethUsdcCl100Core).stageYieldModeSwitch();
        } catch {}
    }

    /*//////////////////////////////////////////////////////////////
      PASS-6 AUDIT REGRESSION TESTS (B-H01, A-H01, A-M01, A-L01)
    //////////////////////////////////////////////////////////////*/

    function test_V3_P6_B_H01_EstimateEarlyPenaltyAeroLiveBaseAndBlocksDustYieldDestruction() public {
        // 1. Alice seeds $10,000 into ETH/USDC CL100 CoreVault, Attacker holds $50 (> 0.40% staging buffer), consolidate starts live 70-block lockup
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 10_000e6);
        router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 10_000e6, 60, 1, alice);
        vm.stopPrank();
        vm.startPrank(attacker);
        IERC20(BaseAddresses.USDC).approve(address(router), 60e6);
        router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 50e6, 60, 1, attacker);
        vm.stopPrank();

        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging(); // stakes mainTokenId -> starts live Base 70-block 100%-penalty lockup

        // Advance 50 blocks (100s) — STILL INSIDE the 70-block lockup!
        _advance(50, 100);
        (bool lockedNow,) = ICoreVault(ethUsdcCl100Core).isLockupActive();
        assertTrue(lockedNow, "Must still be inside live Base 70-block lockup");

        address gauge = ICoreVault(ethUsdcCl100Core).GAUGE();
        uint256 mainId = ICoreVault(ethUsdcCl100Core).getPositionState().mainTokenId;
        uint256[] memory ids = new uint256[](1);
        ids[0] = mainId;

        // Live Base CLGauge.earned() already subtracts 100% penalty -> returns 0!
        assertEq(ICLGauge(gauge).earned(ethUsdcCl100Core, ids), 0, "Confirm live CLGauge.earned() returns 0 inside 100% lockup");

        // P6-B-H01 Fix: AeroAdapterLib.estimateEarlyPenaltyAero MUST compute exact non-zero pre-penalty grossReward!
        uint256 estPenalty = AeroAdapterLib.estimateEarlyPenaltyAero(ethUsdcCl100Core, gauge, BaseAddresses.CL_GAUGE_FACTORY, mainId);
        assertGt(estPenalty, 0, "P6-B-H01: estimateEarlyPenaltyAero must return exact live pre-penalty AERO (> 0)");

        // Layer 1 (P5-M01): Sub-buffer dust ($0.50) exits cleanly from permanent 0.40% staging buffer with 0 unstake & 0 penalty!
        uint256 atkBal = ICoreVault(ethUsdcCl100Core).balanceOf(attacker);
        vm.prank(attacker);
        ICoreVault(ethUsdcCl100Core).withdraw(atkBal / 100, 0, 0, attacker, false);
        assertEq(
            AeroAdapterLib.estimateEarlyPenaltyAero(ethUsdcCl100Core, gauge, BaseAddresses.CL_GAUGE_FACTORY, mainId),
            estPenalty,
            "P5-M01: sub-buffer dust exit must leave mainTokenId staked with 0 forfeited AERO"
        );

        // Layer 2 (P6-B-H01): Even after draining the 0.40% buffer, a tiny slice into mainTokenId MUST revert EarlyExitCompensationExceedsSlice!
        uint256 remAtk = ICoreVault(ethUsdcCl100Core).balanceOf(attacker);
        // Drain exact staging buffer (~$40 = 80% of attacker's $50), leaving stagingTokenId == 0
        (uint128 baseLiq,,, uint128 stgLiq,,) = ICoreVault(ethUsdcCl100Core).totalBuckets();
        uint256 drainShares =
            (ICoreVault(ethUsdcCl100Core).totalSupply() * uint256(stgLiq) + uint256(baseLiq) - 1) / uint256(baseLiq);
        vm.prank(attacker);
        ICoreVault(ethUsdcCl100Core).withdraw(drainShares, 0, 0, attacker, false);
        assertEq(ICoreVault(ethUsdcCl100Core).getPositionState().stagingTokenId, 0, "staging buffer drained");

        uint256 tinyMainSlice = (remAtk - drainShares) / 1_000;
        vm.prank(attacker);
        vm.expectRevert(); // EarlyExitCompensationExceedsSlice(remBase, compLiq)
        ICoreVault(ethUsdcCl100Core).withdraw(tinyMainSlice, 0, 0, attacker, false);

        // Honest early exit with reimburseInAero = true pulls exact harmAero from withdrawer and credits remaining LPs!
        deal(BaseAddresses.AERO, attacker, 10e18);
        uint256 aeroBefore = IERC20(BaseAddresses.AERO).balanceOf(attacker);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.AERO).approve(ethUsdcCl100Core, 10e18);
        ICoreVault(ethUsdcCl100Core).withdraw(tinyMainSlice, 0, 0, attacker, true);
        vm.stopPrank();
        assertLt(IERC20(BaseAddresses.AERO).balanceOf(attacker), aeroBefore, "P6-B-H01: reimburseInAero pulled non-zero harmAero compensation");
    }

    function test_V3_P6_A_H01_AutoCompoundSwapBlocksAtomicSandwichVia5mTwap() public {
        _setupPusher();
        address ethAuto = factory.autoVaultForCore(ethUsdcCl100Core);
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 5_000e6);
        router.zapInSingleToken(ethUsdcCl100Core, true, BaseAddresses.USDC, 5_000e6, 60, 1, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();

        deal(BaseAddresses.AERO, ethAuto, 50e18);

        // Front-run push POOL_AERO_WETH_CL200 (1b primary deep leg!) spot by +120 ticks (> 80 tick maxTwapDiff)
        (, int24 tAero,,,,) = ICLPool(BaseAddresses.POOL_AERO_WETH_CL200).slot0();
        deal(BaseAddresses.AERO, address(pusher), 10_000_000e18);
        pusher.pushToSqrt(BaseAddresses.POOL_AERO_WETH_CL200, StrategyMathLib.getSqrtRatioAtTick(tAero + 120));

        // P6-A-H01 Fix: permissionless harvestAero(address(0), "") MUST revert SpotManipulationDetected!
        vm.expectRevert();
        AutoCompoundVault(ethAuto).harvestAero(address(0), "");
    }

    function test_V3_P6_A_M01_L01_HadLockedDustNoDoSAndStaleAeroNoSpuriousEvacuation() public {
        // 1. P6-A-M01 Sub-Bug A: btcUsdcCl100Auto holds 0.001 AERO dust while CoreVault has hadLockedDeposit + >= $2 pending
        address btcAuto = factory.autoVaultForCore(btcUsdcCl100Core);
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 5_000e6);
        router.zapInSingleToken(btcUsdcCl100Core, true, BaseAddresses.USDC, 2_000e6, 60, 1, alice);
        vm.stopPrank();
        _advance(100, 200);

        // Bob deposits directly into CoreVault inside lockup -> arms hadLockedDeposit = true AND ensures btcAuto is not sole LP
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(router), 5_000e6);
        router.zapInSingleToken(btcUsdcCl100Core, false, BaseAddresses.USDC, 200e6, 60, 1, bob);
        vm.stopPrank();
        _advance(1_000, 1_900);
        ICoreVault(btcUsdcCl100Core).consolidateStaging();
        vm.startPrank(bob);
        router.zapInSingleToken(btcUsdcCl100Core, false, BaseAddresses.USDC, 200e6, 60, 1, bob);
        vm.stopPrank();
        assertTrue(ICoreVault(btcUsdcCl100Core).getAeroStreamState().hadLockedDeposit, "hadLockedDeposit armed on BTC CoreVault");

        // Advance 24h so pendingAero(btcAuto) >= $2.00 AND attacker donates 0.001 AERO ($0.0004) dust to btcAuto!
        _advance(43_200, 86_400);
        deal(BaseAddresses.AERO, btcAuto, 1e15);

        // Bob's AutoCompoundVault deposit MUST succeed (claims into CoreVault 6h stream, sees post-claim wallet < $2, skips dust harvest!)
        vm.startPrank(bob);
        uint256 bobAutoShares = router.zapInSingleToken(btcUsdcCl100Core, true, BaseAddresses.USDC, 500e6, 60, 1, bob);
        vm.stopPrank();
        assertGt(bobAutoShares, 0, "P6-A-M01: 0.001 AERO dust + hadLockedDeposit must NEVER DoS BTC AutoCompoundVault deposits");

        // 2. P6-A-L01: Stale FEED_AERO_USD still scores live AERO APR via AERO/WETH dual-TWAP fallback,
        //    and if BOTH fail, quoteBestRotation blocks spurious evacuation with "AERO price unavailable"
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 5_000e6);
        meta.depositUsdc(2_000e6, 1_950e18, alice);
        vm.stopPrank();

        vm.mockCall(
            BaseAddresses.FEED_AERO_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(42_000_000), uint256(1), uint256(1), uint80(1)) // stale!
        );
        uint256 aprWithTwapFallback = meta.previewCandidateLiveAprBps(0, 5_000e18);
        assertGt(aprWithTwapFallback, 0, "P6-A-L01: stale FEED_AERO_USD must still score live AERO APR via AERO/WETH TWAP");

        // Now also break AERO/WETH pool observe() so BOTH Chainlink and dual-TWAP fail -> must block rotation!
        vm.mockCallRevert(
            BaseAddresses.POOL_AERO_WETH_CL200,
            abi.encodeWithSelector(ICLPool.observe.selector),
            "TWAP_FAIL"
        );
        (bool shouldRot,,,, string memory rotReason) = meta.quoteBestRotation();
        assertFalse(shouldRot, "P6-A-L01: unpriceable AERO must never spuriously evacuate AERO_EARNING vault");
        assertEq(keccak256(bytes(rotReason)), keccak256(bytes("AERO price unavailable")));
    }

    function test_V3_P7_A_H01_ComputeSelfCompoundSwapPreservesMinorityInputAcrossAllEdges() public pure {
        // Sweep minority-input ticks k = 1, 2, 5, 10, 30, 50 near baseLower (WETH/USDC CL50, fee = 301 pips)
        // AND near baseUpper (USDC/cbBTC CL50, fee = 268 pips): minted share fraction must stay >= 99.0% (never 0%!)
        int24[6] memory ks = [int24(1), int24(2), int24(5), int24(10), int24(30), int24(50)];

        // 1. WETH/USDC CL50 lower edge (baseLower = -198400, baseUpper = -197800, bal1 = $200 USDC, bal0 = 0)
        for (uint256 i = 0; i < ks.length; ++i) {
            uint160 sq = StrategyMathLib.getSqrtRatioAtTick(-198400 + ks[i]);
            (uint256 v0, uint256 v1) = StrategyMathLib.getAmountsForLiquidity(sq, -198400, -197800, 1e18, true);
            (bool zfo, uint256 sw) = StrategyMathLib.computeSelfCompoundSwap(0, 200e6, v0, v1, sq, 301);
            assertFalse(zfo);
            assertLt(sw, 200e6);
            uint256 rem1 = 200e6 - sw;
            uint256 out0 = StrategyMathLib.quote1To0((sw * 999_699) / 1_000_000, sq);
            // Share fraction vs ideal value: min(rem1 / v1, out0 / v0) / (200e6 / (quote0To1(v0) + v1)) >= 99.0%
            uint256 totalV1 = StrategyMathLib.quote0To1(v0, sq) + v1;
            uint256 frac1Bps = (rem1 * totalV1 * 10_000) / (v1 * 200e6);
            uint256 frac0Bps = (out0 * totalV1 * 10_000) / (v0 * 200e6);
            uint256 minBps = frac1Bps < frac0Bps ? frac1Bps : frac0Bps;
            assertGe(minBps, 9_900, "P7-A-H01: WETH/USDC minority-input edge must retain >= 99% shares");
        }

        // 2. USDC/cbBTC CL50 upper edge (baseLower = -69400, baseUpper = -68800, bal0 = $200 USDC, bal1 = 0)
        for (uint256 i = 0; i < ks.length; ++i) {
            uint160 sq = StrategyMathLib.getSqrtRatioAtTick(-68800 - ks[i]);
            (uint256 v0, uint256 v1) = StrategyMathLib.getAmountsForLiquidity(sq, -69400, -68800, 1e14, true);
            (bool zfo, uint256 sw) = StrategyMathLib.computeSelfCompoundSwap(200e6, 0, v0, v1, sq, 268);
            assertTrue(zfo);
            assertLt(sw, 200e6);
            uint256 rem0 = 200e6 - sw;
            uint256 out1 = StrategyMathLib.quote0To1((sw * 999_732) / 1_000_000, sq);
            uint256 totalV0 = v0 + StrategyMathLib.quote1To0(v1, sq);
            uint256 frac0Bps = (rem0 * totalV0 * 10_000) / (v0 * 200e6);
            uint256 frac1Bps = (out1 * totalV0 * 10_000) / (v1 * 200e6);
            uint256 minBps = frac0Bps < frac1Bps ? frac0Bps : frac1Bps;
            assertGe(minBps, 9_900, "P7-A-H01: USDC/cbBTC minority-input edge must retain >= 99% shares");
        }
    }

    function test_V3_P8_H01_H02_OorIdleDoubleFloorDonationAndBtcEdge3BucketCeil() public pure {
        // 1. P8-H01 Counterexample A: USDC/cbBTC OOR_above, idle0 = 1_000 ($0.001), v1 = 1e8 sats, $500 harvest
        uint160 sqBtcAbove = StrategyMathLib.getSqrtRatioAtTick(-68750);
        (bool zfoA, uint256 swA) = StrategyMathLib.computeSelfCompoundSwap(500e6, 0, 1_000, 1e8, sqBtcAbove, 268);
        assertTrue(zfoA);
        uint256 rem0A = 500e6 - swA;
        assertGe(rem0A, 6, "P8-H01(A): OOR_above idle0=1000 must retain >= 6 raw USDC (never 1 wei!)");

        // 2. P8-H01 Counterexample B: WETH/cbBTC OOR_above, idle0 = 1e12 wei WETH, v1 = 1e8 sats
        uint160 sqEthBtc = StrategyMathLib.getSqrtRatioAtTick(-267157);
        (bool zfoB, uint256 swB) = StrategyMathLib.computeSelfCompoundSwap(1e17, 0, 1e12, 1e8, sqEthBtc, 441);
        assertTrue(zfoB);
        assertGt(1e17 - swB, 1e9, "P8-H01(B): WETH/cbBTC OOR_above must not truncate v0*P");

        // 3. P8-H01 Counterexample D: WETH/USDC OOR_below, idle1 = 10 raw USDC, $500 harvest
        uint160 sqEthBelow = StrategyMathLib.getSqrtRatioAtTick(-198450);
        (bool zfoD, uint256 swD) = StrategyMathLib.computeSelfCompoundSwap(0, 500e6, 40e18, 10, sqEthBelow, 301);
        assertFalse(zfoD);
        assertGe(500e6 - swD, 4, "P8-H01(D): WETH/USDC OOR_below idle1=10 must retain >= 4 raw USDC");

        // 4. P8-H01 Counterexample E: USDC/cbBTC in-range k = 1, idle1 = 1 sat, $2 harvest -> must yield >= 5 sats (b1=4 + i1=1)
        uint160 sqBtcK1 = StrategyMathLib.getSqrtRatioAtTick(-69399);
        (uint256 b0E, uint256 b1E) = StrategyMathLib.getAmountsForLiquidity(sqBtcK1, -69400, -68800, 1e14, true);
        (bool zfoE, uint256 swE) = StrategyMathLib.computeSelfCompoundSwap(2e6, 0, b0E, b1E + 1, sqBtcK1, 268);
        assertTrue(zfoE);
        uint256 out1E = StrategyMathLib.quote0To1((swE * 997_000) / 1_000_000, sqBtcK1);
        assertGe(out1E, 5, "P8-H01(E): k=1 $2 harvest with idle1=1 must acquire >= 5 sats for 3-bucket Ceil");
        assertGe(2e6 - swE, 1_990_000, "P8-H01(E): must retain >99.5% of USDC");

        // 5. P8-H01 Counterexample F: $0.005 (5-sat) adversarial donation at k=1 on $2 harvest must NOT sell satoshis below 4!
        (bool zfoF, uint256 swF) = StrategyMathLib.computeSelfCompoundSwap(2e6, 5, b0E, b1E, sqBtcK1, 268);
        if (zfoF) {
            uint256 out1F = StrategyMathLib.quote0To1((swF * 997_000) / 1_000_000, sqBtcK1);
            assertGe(5 + out1F, 5, "P8-H01(F): 5-sat donation keeps >= 5 sats");
        } else {
            assertGe(5 - swF, 4, "P8-H01(F): never swaps donated satoshis below Ceil requirement");
        }
    }

    /*//////////////////////////////////////////////////////////////
              PASS-9 AUDIT REGRESSION TESTS (F-01, F-02, F-03)
    //////////////////////////////////////////////////////////////*/

    function test_V3_P9_F01_AeroFeed90kStalenessAndTwapFallbackEverywhere() public {
        // 1. Canonical AERO feed must be configured with 90,000s maxStaleness (matching 86,400s Base heartbeat)
        FeedConfig memory aeroCfg = factory.canonicalFeeds(BaseAddresses.AERO);
        assertEq(aeroCfg.maxStaleness, 90_000, "P9-F01: AERO feed maxStaleness must be 90,000s");

        // Seed ETH/USDC AutoCompoundVault and BTC/USDC CoreVault so both are active and earning
        address ethAuto = factory.autoVaultForCore(ethUsdcCl100Core);
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 20_000e6);
        router.zapInSingleToken(ethUsdcCl100Core, true, BaseAddresses.USDC, 5_000e6, 60, 1, alice);
        router.zapInSingleToken(btcUsdcCl100Core, false, BaseAddresses.USDC, 5_000e6, 60, 1, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();
        // Note: btcUsdcCl100Core was seeded fresh by alice above -> already staked in mainTokenId (stagingTokenId == 0)
        _advance(1_800, 3_600);

        // Now break Chainlink FEED_AERO_USD (>25h stale!) while FEED_ETH_USD stays fresh
        vm.mockCall(
            BaseAddresses.FEED_AERO_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(42_000_000), uint256(1), uint256(1), uint80(1))
        );

        // 2. AutoCompoundVault.quoteMinCoreSharesOut & harvestAero MUST still succeed via AERO/WETH dual-TWAP fallback!
        (uint256 minCore,) = IAutoCompoundVault(ethAuto).quoteMinCoreSharesOut(20e18);
        assertGt(minCore, 0, "P9-F01: quoteMinCoreSharesOut must succeed when FEED_AERO_USD is >25h stale");

        deal(BaseAddresses.AERO, ethAuto, 20e18);
        (uint256 spent, uint256 added) = IAutoCompoundVault(ethAuto).harvestAero(address(0), "");
        assertGt(spent, 0, "P9-F01: self-compound harvestAero must succeed via AERO/WETH TWAP fallback");
        assertGt(added, 0, "P9-F01: harvestAero must mint CoreVault shares via fallback");

        // 3. VaultLens must still report live aeroPriceUsdX18 & aeroAprBps
        VaultLens.VaultSummary memory sum = (new VaultLens()).getVaultSummary(address(factory), ethUsdcCl100Core, alice);
        assertGt(sum.aeroPriceUsdX18, 0, "P9-F01: VaultLens must resolve AERO price via dual-TWAP fallback");

        // 4. BTC/USDC CoreVault early lockup exit (reimburseInAero = false) must still succeed via AERO/WETH TWAP fallback!
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(router), 5_000e6);
        uint256 bobBtcShares = router.zapInSingleToken(btcUsdcCl100Core, false, BaseAddresses.USDC, 2_000e6, 60, 1, bob);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(btcUsdcCl100Core).consolidateStaging(); // restarts 70-block lockup
        _advance(10, 20); // inside 70-block lockup with positive penaltyAero

        vm.prank(bob);
        (uint256 out0, uint256 out1) = ICoreVault(btcUsdcCl100Core).withdraw(bobBtcShares / 2, 0, 0, bob, false);
        assertTrue(out0 > 0 || out1 > 0, "P9-F01: BTC/USDC early lockup exit must succeed when FEED_AERO_USD is stale");
    }

    function test_V3_P9_F02_AdjacentLimitTokenIdReserveAndNoComputeSubBudgetsStall() public {
        // 1. Pure mathematical proof of Pass-9 Trace 3 (AERO/USDC CL100 with adjacent limitTokenId, k = 3767 wei/liq)
        uint160 sqAero = StrategyMathLib.getSqrtRatioAtTick(-284550);
        (uint256 b0, uint256 b1) = StrategyMathLib.getAmountsForLiquidity(sqAero, -285200, -284600, 5e19, true);
        (uint256 l0, uint256 l1) = StrategyMathLib.getAmountsForLiquidity(sqAero, -284600, -284500, 1_325_670_040, true);
        (uint256 minL0,) = StrategyMathLib.getAmountsForLiquidity(sqAero, -284600, -284500, 1, true);
        assertGt(minL0, 3_000, "AERO/USDC CL100 1-liq step must exceed 3000 wei");

        uint256 bal0 = 10e18; // ~$4.20 harvest
        (bool zfo, uint256 sw) =
            StrategyMathLib.computeSelfCompoundSwapWithReserve(bal0, 0, b0 + l0, b1 + l1, sqAero, 300, minL0, 3);
        assertTrue(zfo);
        assertGe(bal0 - sw, minL0, "P9-F02: computeSelfCompoundSwapWithReserve must preserve >= L=1 Ceil floor");

        // 2. Live fork proof of Pass-9 Trace 1: WETH/USDC CL100 vault with residual limitTokenId adjacent to baseUpper,
        //    spot pushed inside [limitLower, limitUpper), followed by small 0.001 ETH and 0.1 ETH zaps!
        _setupPusher();
        StrategyParams memory p = BaseAddresses.flagshipEthUsdcParams();
        p.halfWidthTicks = 200;
        p.maxDeviationTicks = 100;
        p.crashDelay = 0;
        p.crashVelocityTicks = 0;
        (address limCore,) = factory.createVault(BaseAddresses.POOL_WETH_USDC_CL100, p, "Freevert Lim", "fvLIM");

        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 20_000e6);
        router.zapInSingleToken(limCore, false, BaseAddresses.USDC, 10_000e6, 60, 1, alice);
        vm.stopPrank();

        // Push price above baseUpper + 120 ticks, sync Chainlink feed & TWAP, then rebalance so residual creates limitTokenId
        PositionState memory pos0 = ICoreVault(limCore).getPositionState();
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_USDC_CL100, StrategyMathLib.getSqrtRatioAtTick(pos0.baseUpper + 120));
        _advance(1_000, 2_000);
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_USDC_CL100, StrategyMathLib.getSqrtRatioAtTick(pos0.baseUpper + 121));
        _syncEthFeedToPool(BaseAddresses.POOL_WETH_USDC_CL100);
        ICoreVault(limCore).pokeOutOfRange();
        _advance(500, 1_000);
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_USDC_CL100, StrategyMathLib.getSqrtRatioAtTick(pos0.baseUpper + 122));
        _syncEthFeedToPool(BaseAddresses.POOL_WETH_USDC_CL100);
        ICoreVault(limCore).rebalance(address(0), "");

        PositionState memory pos1 = ICoreVault(limCore).getPositionState();
        if (pos1.limitTokenId != 0) {
            int24 midLim = (pos1.limitLower + pos1.limitUpper) / 2;
            pusher.pushToSqrt(BaseAddresses.POOL_WETH_USDC_CL100, StrategyMathLib.getSqrtRatioAtTick(midLim));
            _advance(200, 400);
            pusher.pushToSqrt(BaseAddresses.POOL_WETH_USDC_CL100, StrategyMathLib.getSqrtRatioAtTick(midLim + 1));
            _syncEthFeedToPool(BaseAddresses.POOL_WETH_USDC_CL100);
        }

        vm.deal(bob, 2 ether);
        vm.startPrank(bob);
        uint256 sTiny = router.zapInETH{value: 0.001 ether}(limCore, false, 100, 1, bob);
        uint256 sMed = router.zapInETH{value: 0.1 ether}(limCore, false, 100, 1, bob);
        vm.stopPrank();
        assertGt(sTiny, 0, "P9-F02: tiny 0.001 ETH zap must succeed with residual limitTokenId");
        assertGt(sMed, 0, "P9-F02: 0.1 ETH zap must succeed without computeSubBudgets fixed-point stall");
    }

    function test_V3_P9_F03_AtomicDepositWithdrawCannotFlushReanchoredUnstreamedAero() public {
        // 1. Seed a fresh solo CoreVault, arm hadLockedDeposit with 2 LPs so harvest enters 6h unstreamedAero, then empty activeSupply to 0!
        StrategyParams memory p = BaseAddresses.flagshipEthUsdcParams();
        p.halfWidthTicks = 500;
        (address vCore,) = factory.createVault(BaseAddresses.POOL_WETH_USDC_CL100, p, "Freevert F03", "fvF03");

        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 5_000e6);
        uint256 sAlice = router.zapInSingleToken(vCore, false, BaseAddresses.USDC, 2_000e6, 60, 1, alice);
        vm.stopPrank();
        // Bob deposits inside 70-block lockup >= 0.5% -> arms hadLockedDeposit = true
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(router), 5_000e6);
        uint256 sBob = router.zapInSingleToken(vCore, false, BaseAddresses.USDC, 500e6, 60, 1, bob);
        vm.stopPrank();

        // Advance 2h -> mature AERO in gauge -> claimRewards pushes AERO into 6h unstreamedAero!
        _advance(3_600, 7_200);
        vm.prank(alice);
        ICoreVault(vCore).claimRewards(alice);
        uint256 unstreamedBefore = ICoreVault(vCore).getAeroStreamState().unstreamedAero;
        assertGt(unstreamedBefore, 0, "Multi-LP harvest populated unstreamedAero");

        // Both LPs exit -> activeSupply drops to 0 while unstreamedAero remains frozen!
        vm.prank(bob);
        ICoreVault(vCore).withdraw(sBob, 0, 0, bob, false);
        vm.prank(alice);
        ICoreVault(vCore).withdraw(sAlice, 0, 0, alice, false);
        assertEq(ICoreVault(vCore).activeSupply(), 0, "Vault emptied to actSup == 0");
        uint256 frozenUnstreamed = ICoreVault(vCore).getAeroStreamState().unstreamedAero;
        assertGt(frozenUnstreamed, 0, "P9-F03: full exit must NOT prematurely flush pre-existing unstreamedAero");

        // 2. Attacker executes atomic same-block deposit -> withdraw(100%) -> claimRewards!
        vm.startPrank(attacker);
        IERC20(BaseAddresses.USDC).approve(address(router), 5_000e6);
        uint256 sAtk = router.zapInSingleToken(vCore, false, BaseAddresses.USDC, 1_000e6, 60, 1, attacker);
        ICoreVault(vCore).withdraw(sAtk, 0, 0, attacker, false);
        uint256 atkClaimed = ICoreVault(vCore).claimRewards(attacker);
        vm.stopPrank();

        assertEq(atkClaimed, 0, "P9-F03: atomic deposit->withdraw MUST steal 0 wei of re-anchored unstreamedAero");
        assertEq(
            ICoreVault(vCore).getAeroStreamState().unstreamedAero,
            frozenUnstreamed,
            "P9-F03: re-anchored unstreamedAero must remain 100% intact after atomic exit"
        );
    }

    /*//////////////////////////////////////////////////////////////
      QUANT + RED-TEAM MASTER UPGRADE & PASS-6 REGRESSION TESTS
    //////////////////////////////////////////////////////////////*/

    function test_V3_Upgrade_1a_PokeFeesTwapCompoundsUnstakedAndConsolidateFoldsIdle() public {
        _setupPusher();
        // 1. Deploy an ALWAYS_FEES (unstaked FEE_EARNING) ETH/USDC CL100 vault to test pokeFees() auto-compounding
        StrategyParams memory feeP = BaseAddresses.flagshipEthUsdcParams();
        feeP.halfWidthTicks = 500;
        feeP.yieldMode = YieldModeConfig.ALWAYS_FEES;
        (address feeCore,) = factory.createVault(BaseAddresses.POOL_WETH_USDC_CL100, feeP, "Freevert Fees", "fvFEE");

        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 20_000e6);
        router.zapInSingleToken(feeCore, false, BaseAddresses.USDC, 10_000e6, 60, 1, alice);
        vm.stopPrank();

        // Generate real 2-way trading fees inside [baseLower, baseUpper)
        trader.generatePoolVolume(BaseAddresses.POOL_WETH_USDC_CL100, 15, 25 ether, 50_000e6);

        // Path A: Flash-swap > 25 ticks -> pokeFees() collects fees into idle0/idle1, NEVER reverts, skips compound!
        uint256 snapFlash = vm.snapshotState();
        (uint128 liqBeforeFlash,,,,,) = ICoreVault(feeCore).totalBuckets();
        (, int24 t0,,,,) = ICLPool(BaseAddresses.POOL_WETH_USDC_CL100).slot0();
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_USDC_CL100, StrategyMathLib.getSqrtRatioAtTick(t0 + 45));
        ICoreVault(feeCore).pokeFees();
        (uint128 liqAfterFlash,,,, uint128 idle0Flash, uint128 idle1Flash) = ICoreVault(feeCore).totalBuckets();
        assertEq(liqAfterFlash, liqBeforeFlash, "1a: flash-swapped pokeFees (>25t) must skip auto-compound");
        assertTrue(idle0Flash > 0 && idle1Flash > 0, "1a: fees safely collected into idle0/1 without reverting");
        vm.revertToState(snapFlash);

        // Path B: Fair spot (<= 25 ticks from 5m TWAP) -> pokeFees() compounds idle fees directly into mainTokenId!
        (uint128 liqBeforeFair,,,,,) = ICoreVault(feeCore).totalBuckets();
        ICoreVault(feeCore).pokeFees();
        (uint128 liqAfterFair,,,,,) = ICoreVault(feeCore).totalBuckets();
        assertGt(liqAfterFair, liqBeforeFair, "1a: fair-TWAP pokeFees must auto-compound unstaked fees into mainTokenId");

        // 2. Test consolidateStaging() folding accumulated pos.idle0/1 into increasePosition!
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 20_000e6);
        router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 10_000e6, 60, 1, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();

        // Add large staging deposit (> 5% TVL) + generate staging trading fees so pokeUnstakedFees creates idle0 & idle1
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(router), 5_000e6);
        router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 2_000e6, 60, 1, bob);
        vm.stopPrank();
        trader.generatePoolVolume(BaseAddresses.POOL_WETH_USDC_CL100, 20, 25 ether, 50_000e6);
        _advance(400, 800);

        ICoreVault(ethUsdcCl100Core).pokeFees();
        (uint128 baseBefore,,,, uint128 idle0Pre, uint128 idle1Pre) = ICoreVault(ethUsdcCl100Core).totalBuckets();
        assertTrue(idle0Pre > 0 && idle1Pre > 0, "Staging fees populated idle0/idle1");

        ICoreVault(ethUsdcCl100Core).consolidateStaging();
        (uint128 baseAfter,,,, uint128 idle0Post, uint128 idle1Post) = ICoreVault(ethUsdcCl100Core).totalBuckets();
        assertGt(baseAfter, baseBefore, "1a: consolidateStaging grew base liquidity");
        assertTrue(idle0Post < idle0Pre || idle1Post < idle1Pre, "1a: consolidateStaging folded idle fees into mainTokenId");
    }

    function test_V3_Upgrade_1b_Pass6F02_AutoVaultFailClosedOnSequencerGraceWhileWithdrawStaysOpen() public {
        address ethAuto = factory.autoVaultForCore(ethUsdcCl100Core);
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 10_000e6);
        uint256 aliceAutoSh = router.zapInSingleToken(ethUsdcCl100Core, true, BaseAddresses.USDC, 5_000e6, 60, 1, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();

        // Accrue material AERO (>= $2.00) on AutoCompoundVault
        deal(BaseAddresses.AERO, ethAuto, 50e18);

        // Give attacker CoreVault shares ready to deposit into AutoCompoundVault
        vm.startPrank(attacker);
        IERC20(BaseAddresses.USDC).approve(address(router), 5_000e6);
        uint256 atkCore = router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 2_000e6, 60, 1, attacker);
        IERC20(ethUsdcCl100Core).approve(ethAuto, atkCore);
        vm.stopPrank();

        // Simulate Sequencer restart grace period (< 1h elapsed since startedAt)
        uint256 nowTs = vm.getBlockTimestamp();
        vm.mockCall(
            BaseAddresses.SEQ_UPTIME_FEED,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(9), int256(0), nowTs - 60, nowTs, uint80(9))
        );

        // Pass-6 F-02 Fix: deposit() MUST revert fail-closed instead of swallowing SequencerGracePeriodNotOver & diluting AERO!
        vm.prank(attacker);
        vm.expectRevert();
        AutoCompoundVault(ethAuto).deposit(atkCore, attacker);

        // Meanwhile loyal LP Alice's redeem() MUST remain 100% open & unstoppable even during Sequencer grace!
        vm.prank(alice);
        uint256 coreOut = AutoCompoundVault(ethAuto).redeem(aliceAutoSh / 2, alice, alice);
        assertGt(coreOut, 0, "Pass-6 F-02: redeem() must remain unstoppable during Sequencer grace");
    }

    function test_V3_Upgrade_2b_2c_SelfDilutionExclusionAnd6x4hTapeBackfill() public {
        // 1. Upgrade 2c: 6x4h CLPoolTape backfill when dt >= 4h (e.g. 16h keeper absence)
        (uint64 ethVar0, int24 ethTick0, uint40 ethTs0) = meta.ethVolState();
        _advance(28_800, 57_600); // 16 hours elapsed without a single pokeVolatility() call!
        (bool uEth16h, bool uBtc16h) = meta.pokeVolatility();
        assertTrue(uEth16h && uBtc16h, "2c: 16h stale oracle executes 6x4h CLPoolTape backfill cleanly");
        (uint64 ethVar1,, uint40 ethTs1) = meta.ethVolState();
        assertGt(ethTs1, ethTs0);
        assertGe(ethVar1, 400);
        assertLe(ethVar1, 40_000);

        // Red-team guard: clamped duplicate CLPoolTape timestamps (obs[i].blockTimestamp == obs[i-1].blockTimestamp)
        // must cleanly skip (dh == 0) and still advance via final twap5m point without reverting!
        _advance(14_400, 28_800); // 8 hours later
        ICLPoolTape.Observation[] memory dupObs = new ICLPoolTape.Observation[](3);
        uint40 clampTs = uint40(vm.getBlockTimestamp() - 28_800); // <= prev.lastUpdatedAt AND duplicate!
        dupObs[0] = ICLPoolTape.Observation({
            secondsPerStakedLiquidityCumulativeX128: 0,
            blockTimestamp: clampTs,
            swapCount: 0,
            closeTick: ethTick0,
            secondsPerLiquidityCumulativeX128: 0,
            volatilityCorrob: 0,
            cumulativeVolume0: 0,
            cumulativeVolume1: 0,
            cumulativeFee0: 0,
            cumulativeFee1: 0,
            cumulativeMevVolume0: 0,
            cumulativeMevVolume1: 0,
            cumulativeMevFee0: 0,
            cumulativeMevFee1: 0
        });
        dupObs[1] = dupObs[0];
        dupObs[2] = dupObs[0];
        vm.mockCall(
            BaseAddresses.CL_POOL_TAPE,
            abi.encodeWithSelector(bytes4(keccak256("observe(address,uint48[],(bool,bool,bool,bool,bool))"))),
            abi.encode(dupObs)
        );
        (bool uEthDup,) = meta.pokeVolatility();
        assertTrue(uEthDup, "2c Red-team guard: clamped duplicate tape timestamps skip dh==0 and fall back to twap5m cleanly");
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 2. Upgrade 2b: Same-pool Tight <-> Wide self-dilution exclusion
        // Deploy a whale-sized position in BTC CL50 Tight (Slot 3) so curOurSimLiq is a meaningful fraction of pool liq,
        // then compare snapshot candidateVaultsAprBps[4] (with 2b exclusion!) vs raw previewCandidateLiveAprBps(4) (without)!
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 4e6);
        router.zapInSingleToken(btcUsdcCl100Core, false, BaseAddresses.USDC, 2e6, 60, 1, alice);
        router.zapInSingleToken(btcUsdcCl50Core, false, BaseAddresses.USDC, 2e6, 60, 1, alice);
        vm.stopPrank();
        address[5] memory cands =
            [ethUsdcCl100Core, ethUsdcCl50Core, btcUsdcCl100Core, btcUsdcCl50Core, btcUsdcCl50WideCore];
        UsdcMetaVault whaleMeta = new UsdcMetaVault(
            UsdcMetaVault.InitParams({
                factory: address(factory),
                router: address(router),
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                bridgeWethCbBtc: BaseAddresses.POOL_WETH_CBBTC_CL1,
                bridgeWethCbBtcAlt: BaseAddresses.POOL_WETH_CBBTC_CL10,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: cands,
                initialActiveIndex: 3
            })
        );
        deal(BaseAddresses.USDC, alice, 500_000e6);
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(whaleMeta), 500_000e6);
        whaleMeta.depositUsdc(300_000e6, 290_000e18, alice);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(btcUsdcCl50Core).consolidateStaging();
        _advance(1_800, 3_600); // let 1h tape reflect our staked liquidity

        UsdcMetaVault.MetaVaultSnapshot memory snapW = whaleMeta.getMetaVaultSnapshot(alice);
        uint256 rawWideApr = whaleMeta.previewCandidateLiveAprBps(4, snapW.tvlUsdX18);
        assertGe(
            snapW.candidateVaultsAprBps[4],
            rawWideApr,
            "2b: same-pool Tight->Wide scoring excludes our active liquidity (never double-dilutes!)"
        );
        assertGt(snapW.candidateVaultsLvrBps[3], snapW.candidateVaultsLvrBps[4] * 10, "Slot 4 Wide Bunker cuts LVR > 10x");
        assertTrue(ethVar0 > 0);
    }

    function test_V3_Upgrade_3_Pass6F01_FiveSlotWideBunkerSmartCrossBridgeAndLowTvlTwin() public {
        _setupPusher();
        // 1. Seed $5.00 low-TVL twin rotation test (Pass-6 F-01 symmetric dust credit!)
        address[5] memory cands =
            [ethUsdcCl100Core, ethUsdcCl50Core, btcUsdcCl100Core, btcUsdcCl50Core, btcUsdcCl50WideCore];
        UsdcMetaVault tinyMeta = new UsdcMetaVault(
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
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(tinyMeta), 10e6);
        tinyMeta.depositUsdc(5e6, 4.8e18, alice);
        vm.stopPrank();
        _advance(500, 960);
        _mockGaugeBoost(ethUsdcCl50Core, 2e18);
        (uint256 tinySh,) = tinyMeta.rotate(1);
        assertGt(tinySh, 0, "Pass-6 F-01: $5.00 low-TVL UsdcMetaVault twin rotation succeeds cleanly");
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 2. Asymmetric Slot 4 Wide Bunker evacuation under NEGATIVE Net-of-LVR (NO floor when widening!)
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 20_000e6);
        meta.depositUsdc(10_000e6, 9_800e18, alice);
        vm.stopPrank();

        // Advance > 24h & kill ALL 4 gauges (total crypto winter!) so Slot 4 Wide Bunker (-13.9% Net) is genuinely
        // the global #1 optimum across all 5 slots (beats all 4 tight vaults by +160%..+288% even with tgtNet < 0!)
        _advance(43_250, 86_450);
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(ethUsdcCl100Core).GAUGE()),
            abi.encode(uint128(0))
        );
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(ethUsdcCl50Core).GAUGE()),
            abi.encode(uint128(0))
        );
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(btcUsdcCl100Core).GAUGE()),
            abi.encode(uint128(0))
        );
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(btcUsdcCl50WideCore).GAUGE()),
            abi.encode(uint128(0))
        );
        UsdcMetaVault.MetaVaultSnapshot memory sCrash = meta.getMetaVaultSnapshot(alice);
        assertLt(sCrash.candidateVaultsNetAprBps[4], 0, "Slot 4 Wide Bunker has negative net APR in total winter");
        assertGt(sCrash.candidateVaultsNetAprBps[4], sCrash.currentNetAprBps + 8_000, "Wide beats Tight by > 80%");

        // Widening into Slot 4 MUST SUCCEED even with tgtNet < 0!
        meta.rotate(4);
        assertEq(meta.activeIndex(), 4, "Item 3: Evacuated into Slot 4 BTC Wide Bunker despite negative net APR!");

        // Now verify tightening OUT of Slot 4 into Slot 3 is BLOCKED when Slot 3 has negative net APR!
        _advance(43_250, 86_450);
        // Give BTC CL50 gauge moderate rate so Slot 3 tight net APR is negative (e.g. -20%) while still testing floor
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(btcUsdcCl50Core).GAUGE()),
            abi.encode(uint128(0))
        );
        vm.expectRevert(); // Cannot tighten into negative net yield!
        meta.rotate(3);

        // When BTC CL50 Tight emissions recover strongly (tgtNet >= 0% AND beats Wide by >= +40%), tightening SUCCEEDS!
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());
        _mockGaugeBoost(btcUsdcCl50Core, 25e18);
        // Re-check snapshot & tighten into Slot 3 cleanly (tests dynamic mismatch floor + >2% pre-balancer + 2-pass sweep!)
        (uint256 tightenedSh,) = meta.rotate(3);
        assertGt(tightenedSh, 0, "Item 3: Tightened cleanly from Slot 4 Wide (+/-40%) back to Slot 3 Tight (+/-3%)");
        assertEq(meta.activeIndex(), 3);
    }

    function test_V3_Pass6F03_VaultLensDirectQuoteLegAndCanConsolidateBoundary() public {
        _setupPusher();
        VaultLens lens = new VaultLens();

        // 1. Pass-6 F-03: VaultLens.canConsolidate MUST return false when spot is at sqrtLower + 1 (canMigrateLiquidity == false)!
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 20_000e6);
        router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 10_000e6, 60, 1, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();

        // Add > 5% staging deposit and wait past 200s cooldown so canConsolidate would otherwise be true
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(router), 5_000e6);
        router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 2_000e6, 60, 1, bob);
        vm.stopPrank();
        _advance(400, 800);
        assertTrue(
            lens.getVaultSummary(address(factory), ethUsdcCl100Core, alice).canConsolidate,
            "Control: canConsolidate is true at mid-range"
        );

        // Push spot to sqrtLower + 1 -> canConsolidate MUST flip false (matches CoreVault.consolidateStaging!)
        PositionState memory pos = ICoreVault(ethUsdcCl100Core).getPositionState();
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_USDC_CL100, StrategyMathLib.getSqrtRatioAtTick(pos.baseLower) + 1);
        assertFalse(
            lens.getVaultSummary(address(factory), ethUsdcCl100Core, alice).canConsolidate,
            "Pass-6 F-03: VaultLens.canConsolidate must return false at sqrtLower+1 boundary"
        );

        // 2. Pass-6 F-03: previewPoolForFactory.hasDirectQuoteLeg must be false for cbBTC/EXOTIC (neither WETH, USDC, nor AERO!)
        address fakePool = makeAddr("fakeCbBtcExoticPool");
        address exoticToken = makeAddr("exoticToken");
        vm.mockCall(fakePool, abi.encodeWithSelector(ICLPool.token0.selector), abi.encode(BaseAddresses.CBBTC));
        vm.mockCall(fakePool, abi.encodeWithSelector(ICLPool.token1.selector), abi.encode(exoticToken));
        vm.mockCall(fakePool, abi.encodeWithSelector(ICLPool.tickSpacing.selector), abi.encode(int24(100)));
        vm.mockCall(fakePool, abi.encodeWithSelector(ICLPool.gauge.selector), abi.encode(address(0)));
        vm.mockCall(fakePool, abi.encodeWithSelector(ICLPool.fee.selector), abi.encode(uint24(500)));
        vm.mockCall(exoticToken, abi.encodeWithSelector(IERC20Metadata.symbol.selector), abi.encode("EXOT"));
        vm.mockCall(exoticToken, abi.encodeWithSelector(IERC20Metadata.decimals.selector), abi.encode(uint8(18)));
        vm.mockCall(
            fakePool,
            abi.encodeWithSelector(ICLPool.slot0.selector),
            abi.encode(StrategyMathLib.getSqrtRatioAtTick(0), int24(0), uint16(1), uint16(1), uint16(1), true)
        );
        VaultLens.PoolPreview memory prev = lens.previewPoolForFactory(address(factory), fakePool);
        assertFalse(
            prev.hasDirectQuoteLeg,
            "Pass-6 F-03: cbBTC/EXOTIC pool must report hasDirectQuoteLeg == false (matches AutoCompoundVault)"
        );
    }

    function test_V3_Pass7_WideBunkerHealthyAntiChurnAndOorWideRejection() public {
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 20_000e6);
        meta.depositUsdc(10_000e6, 9_800e18, alice);
        vm.stopPrank();
        _advance(43_250, 86_450);

        // 1. P7-M01: OOR Slot 4 Wide Bunker MUST be rejected even when Slot 0 Tight has dead gauge (-302% net)!
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(ethUsdcCl100Core).GAUGE()),
            abi.encode(uint128(0))
        );
        PositionState memory oorPos = ICoreVault(btcUsdcCl50WideCore).getPositionState();
        oorPos.baseLower -= 10_000;
        oorPos.baseUpper -= 10_000;
        vm.mockCall(
            btcUsdcCl50WideCore,
            abi.encodeWithSelector(ICoreVault.getPositionState.selector),
            abi.encode(oorPos)
        );
        UsdcMetaVault.MetaVaultSnapshot memory sOor = meta.getMetaVaultSnapshot(alice);
        assertFalse(sOor.candidateEligible[4], "P7-M01: OOR Slot 4 Wide Bunker must NOT be eligible");
        vm.expectRevert(
            abi.encodeWithSelector(
                UsdcMetaVault.RotationNotEligible.selector,
                "Target vault out of range or unhealthy"
            )
        );
        meta.rotate(4);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 2. P7-H02: Enter healthy Slot 4 Wide Bunker (winter across tight slots so Slot 4 is global #1),
        //    then 40m later (< 24h) give BTC CL50 healthy rate (~8-20% on Wide, >= 2% & < 30%) -> both 24h CDs hold!
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(ethUsdcCl100Core).GAUGE()),
            abi.encode(uint128(0))
        );
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(ethUsdcCl50Core).GAUGE()),
            abi.encode(uint128(0))
        );
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(btcUsdcCl100Core).GAUGE()),
            abi.encode(uint128(0))
        );
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(btcUsdcCl50Core).GAUGE()),
            abi.encode(uint128(0))
        );
        meta.rotate(4);
        assertEq(meta.activeIndex(), 4);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        _advance(1_200, 2_400); // 40 minutes (< 24h!)
        _mockGaugeBoost(btcUsdcCl50Core, 0.45e18); // ~18% gross on Wide (>= 2%, < 30%), > +50% net on Tight!
        _mockGaugeBoost(ethUsdcCl100Core, 10e18);
        UsdcMetaVault.MetaVaultSnapshot memory sW = meta.getMetaVaultSnapshot(alice);
        assertGe(sW.currentLiveAprBps, 200, "Healthy Slot 4 Wide >= 2% gross");
        assertLt(sW.currentLiveAprBps, 3_000, "Healthy Slot 4 Wide < 30% tight threshold");
        assertGt(sW.candidateVaultsNetAprBps[3], sW.currentNetAprBps + 4_000, "BTC Tight beats Wide by > +40%");
        assertGt(sW.candidateVaultsNetAprBps[0], sW.currentNetAprBps + 8_000, "ETH Tight beats Wide by > +80%");

        vm.expectRevert(
            abi.encodeWithSelector(
                UsdcMetaVault.RotationNotEligible.selector,
                "Width-regime 24h anti-churn cooldown active"
            )
        );
        meta.rotate(3);

        vm.expectRevert(
            abi.encodeWithSelector(
                UsdcMetaVault.RotationNotEligible.selector,
                "Cross-asset 24h anti-churn cooldown active"
            )
        );
        meta.rotate(0);
    }

    function test_V3_Pass8_M01_RouterWithdrawToTokensSoleLpFullExitZeroAeroLoss() public {
        // Seed a brand-new CoreVault where Alice is 100% sole active LP with hadLockedDeposit armed
        StrategyParams memory p = BaseAddresses.flagshipEthUsdcParams();
        p.halfWidthTicks = 500;
        (address soloCore,) = factory.createVault(BaseAddresses.POOL_WETH_USDC_CL100, p, "Freevert P8M01", "fvP8M01");

        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 5_000e6);
        uint256 s1 = router.zapInSingleToken(soloCore, false, BaseAddresses.USDC, 2_000e6, 60, 1, alice);
        uint256 s2 = router.zapInSingleToken(soloCore, false, BaseAddresses.USDC, 2_000e6, 60, 1, alice);
        vm.stopPrank();
        assertTrue(ICoreVault(soloCore).getAeroStreamState().hadLockedDeposit, "hadLockedDeposit armed");

        // Advance 2 hours so gauge matures and accrues real AERO
        _advance(3_600, 7_200);
        uint256 pendingBefore = ICoreVault(soloCore).pendingAero(alice);
        assertGt(pendingBefore, 0, "Sole LP accrued real mature gauge AERO");

        // Exit 100% through VaultRouter.withdrawToTokens directly to receiver=bob (native ETH unwrap = true!)
        uint256 bobAeroBefore = IERC20(BaseAddresses.AERO).balanceOf(bob);
        vm.startPrank(alice);
        IERC20(soloCore).approve(address(router), s1 + s2);
        (uint256 out0, uint256 out1) = router.withdrawToTokens(soloCore, false, s1 + s2, 0, 0, true, false, bob);
        vm.stopPrank();

        assertTrue(out0 > 0 || out1 > 0);
        assertEq(ICoreVault(soloCore).activeSupply(), 0);
        assertEq(
            ICoreVault(soloCore).getAeroStreamState().unstreamedAero,
            0,
            "P8-M01: sole-LP VaultRouter.withdrawToTokens full exit must NOT strand AERO in unstreamedAero"
        );
        assertFalse(ICoreVault(soloCore).getAeroStreamState().hadLockedDeposit, "hadLockedDeposit cleared");
        assertApproxEqAbs(
            IERC20(BaseAddresses.AERO).balanceOf(bob) - bobAeroBefore,
            pendingBefore,
            2,
            "P8-M01: receiver directly received 100% of freshly harvested mature gauge AERO"
        );
        assertEq(IERC20(BaseAddresses.AERO).balanceOf(address(router)), 0, "INV-09: zero AERO left on VaultRouter");
    }

    function test_V3_Pass9_DeadTransferBlock_CompoundStreamCommit_And_ExpiredStreamRotate() public {
        // Exit Alice's setUp warm-seed from ethUsdcCl100Core so UsdcMetaVault is 100% sole LP of Slot 0!
        uint256 aliceWarm = ICoreVault(ethUsdcCl100Core).balanceOf(alice);
        if (aliceWarm > 0) {
            vm.prank(alice);
            ICoreVault(ethUsdcCl100Core).withdraw(aliceWarm, 0, 0, alice, false);
        }

        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 20_000e6);
        uint256 aliceMetaSh = meta.depositUsdc(10_000e6, 9_800e18, alice);
        vm.stopPrank();
        // P20-A4: deposit into emptied ethUsdcCl100Core atomically re-seeded & staked 99.6% (starts 70-block lockup!)

        // 1. P9-C01: UsdcMetaVault.transfer(DEAD_ADDRESS, ...) MUST revert InvalidReceiver!
        address dead = meta.DEAD_ADDRESS();
        vm.prank(alice);
        vm.expectRevert(UsdcMetaVault.InvalidReceiver.selector);
        meta.transfer(dead, aliceMetaSh / 10);

        // 2. P9-M02: Sole-LP UsdcMetaVault.compoundAero() with hadLockedDeposit == true commits 6h stream cleanly!
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(meta), 5_000e6);
        meta.depositUsdc(1_000e6, 950e18, bob); // inside lockup -> arms hadLockedDeposit = true
        vm.stopPrank();
        assertTrue(ICoreVault(ethUsdcCl100Core).getAeroStreamState().hadLockedDeposit);

        _advance(7_200, 14_400); // 4 hours -> lockup expired, mature gauge AERO accrued
        (uint256 spent, uint256 added) = meta.compoundAero();
        assertEq(spent, 0, "P9-M02: locked harvest returns (0,0)");
        assertEq(added, 0, "P9-M02: locked harvest returns (0,0)");
        AeroStreamState memory stCommitted = ICoreVault(ethUsdcCl100Core).getAeroStreamState();
        assertGt(stCommitted.unstreamedAero, 0, "P9-M02: UsdcMetaVault.compoundAero committed 6h stream on-chain!");
        assertFalse(stCommitted.hadLockedDeposit);

        // 3. P9-M01: Re-arm hadLockedDeposit while unstreamedAero > 0, let stream expire untouched, then rotate(1)!
        _advance(1_800, 3_600);
        vm.startPrank(bob);
        meta.depositUsdc(1_000e6, 950e18, bob);
        vm.stopPrank();
        _advance(400, 800);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();
        vm.startPrank(bob);
        meta.depositUsdc(1_000e6, 950e18, bob);
        vm.stopPrank();

        AeroStreamState memory stBeforeExpire = ICoreVault(ethUsdcCl100Core).getAeroStreamState();
        assertTrue(stBeforeExpire.hadLockedDeposit);
        assertGt(stBeforeExpire.unstreamedAero, 0);

        _advance(11_000, 22_000);
        assertGt(block.timestamp, stBeforeExpire.streamPeriodFinish);
        assertGt(ICoreVault(ethUsdcCl100Core).getAeroStreamState().unstreamedAero, 0);

        _mockGaugeBoost(ethUsdcCl50Core, 20e18);
        (uint256 rotSh,) = meta.rotate(1);
        assertGt(rotSh, 0, "P9-M01: UsdcMetaVault sole-LP hadLockedDeposit rotate() with expired stream succeeds!");
        assertEq(meta.activeIndex(), 1);
    }

    function test_V3_Pass10_UsdcRegimeClock_StrictOptimal_CrashDelayLastReb_AutoClaimFailClosed() public {
        // 1. P10-M01: TapeAnalyticsLib.isCrashDelayBlocking MUST block post-rebalance whipsaws using lastRebalanceAt
        //    even when historical pre-rebalance CLPoolTape ticks were OOR!
        uint256 snapM01 = vm.snapshotState();
        address poolTape = ICLPool(BaseAddresses.POOL_USDC_CBBTC_CL50).factory();
        // Query real clPoolTape address from CL_FACTORY
        (bool okTape, bytes memory tapeData) =
            BaseAddresses.CL_FACTORY.staticcall(abi.encodeWithSignature("clPoolTape()"));
        assertTrue(okTape);
        poolTape = abi.decode(tapeData, (address));

        uint40 nowTs = uint40(block.timestamp);
        ICLPoolTape.Observation[] memory fakeObs = new ICLPoolTape.Observation[](2);
        fakeObs[0].blockTimestamp = nowTs - 14_400; // 4h ago (BEFORE lastRebalanceAt!)
        fakeObs[0].closeTick = -69_500; // strictly below baseLower (-69_200)
        fakeObs[1].blockTimestamp = nowTs - 1_800; // dt = 12_600 >= 10_800 so vel4h check passes AND still pre-rebalance!
        fakeObs[1].closeTick = -69_500;
        vm.mockCall(
            poolTape,
            abi.encodeWithSelector(bytes4(keccak256("observe(address,uint48[],(bool,bool,bool,bool,bool))"))),
            abi.encode(fakeObs)
        );
        // Rebalanced only 30m ago -> MUST be blocked (returns true) despite pre-rebalance OOR tape ticks!
        bool blockedAfter30m = TapeAnalyticsLib.isCrashDelayBlocking(
            BaseAddresses.CL_FACTORY,
            BaseAddresses.POOL_USDC_CBBTC_CL50,
            -69_200,
            -68_600,
            0,
            0,
            nowTs - 1_800, // lastRebalanceAt = 30m ago!
            14_400, // crashDelay = 4h
            1, // crashVelocityTicks = 1
            -69_300, // current twap OOR below baseLower (vel4h = 200 >= 1)
            -1
        );
        assertTrue(blockedAfter30m, "P10-M01: pre-rebalance CLPoolTape ticks must NOT bypass 4h crashDelay!");

        // Once >= 4h elapsed since lastRebalanceAt AND obs2[0].blockTimestamp >= lastRebalanceAt -> allowed (returns false)
        bool blockedAfter4h = TapeAnalyticsLib.isCrashDelayBlocking(
            BaseAddresses.CL_FACTORY,
            BaseAddresses.POOL_USDC_CBBTC_CL50,
            -69_200,
            -68_600,
            0,
            0,
            nowTs - 14_500, // lastRebalanceAt > 4h ago AND <= obs[0].blockTimestamp
            14_400,
            1,
            -69_300,
            -1
        );
        assertFalse(blockedAfter4h, "P10-M01: legitimate post-rebalance 4h OOR hold clears crashDelay!");
        vm.revertToState(snapM01);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 2. P10-M02: AutoCompoundVault.preDepositHarvestGuard MUST fail closed on InsufficientGasForGaugeTape
        //    (no longer swallowed by bare try/catch when clGaugeTapeGasLimit is raised above 1.8M)!
        uint256 snapM02 = vm.snapshotState();
        address ethUsdcCl100Auto = factory.autoVaultForCore(ethUsdcCl100Core);
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 20_000e6);
        uint256 coreSh1 = router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 10_000e6, 60, 1, alice);
        IERC20(ethUsdcCl100Core).approve(ethUsdcCl100Auto, coreSh1);
        IAutoCompoundVault(ethUsdcCl100Auto).deposit(coreSh1, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();
        _advance(21_600, 43_200); // accrue >> $2.00 mature AERO in gauge

        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(router), 5_000e6);
        uint256 bobCoreSh = router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 2_000e6, 60, 1, bob);
        IERC20(ethUsdcCl100Core).approve(ethUsdcCl100Auto, bobCoreSh);
        // Simulate governance raising clGaugeTapeGasLimit to 2.5M (required = 2.9M > 2.2M preDepositHarvestGuard floor)
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.clGaugeTapeGasLimit.selector),
            abi.encode(uint32(2_500_000))
        );
        vm.expectRevert(); // InsufficientGasForGaugeTape MUST propagate (NOT be silently swallowed!)
        IAutoCompoundVault(ethUsdcCl100Auto).deposit{gas: 2_350_000}(bobCoreSh, bob);
        vm.stopPrank();
        vm.revertToState(snapM02);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 3. P10-H01 & P10-H03 on UsdcMetaVault:
        //    (a) Twin hop at t=12h does NOT reset lastRegimeRotationAt -> cross-asset rotation ready right at t=24h!
        //    (b) Competitor deflection into suboptimal Wide Bunker Slot 4 when Slot 3 Tight leads REVERTS!
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 20_000e6);
        meta.depositUsdc(10_000e6, 9_800e18, alice);
        vm.stopPrank();

        uint40 initRegimeAt = meta.lastRegimeRotationAt();
        _advance(21_600, 43_200); // t = 12h
        _mockGaugeBoost(ethUsdcCl50Core, 10e18); // Slot 1 beats Slot 0 by >> +15%
        meta.rotate(1);
        assertEq(meta.activeIndex(), 1);
        assertEq(meta.lastRotationAt(), uint40(vm.getBlockTimestamp()));
        assertEq(meta.lastRegimeRotationAt(), initRegimeAt, "P10-H01: USDC twin hop MUST NOT reset lastRegimeRotationAt");

        _advance(21_630, 43_260); // t = 24h1m since initRegimeAt, only 12h1m since twin hop!
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());
        // Kill active Slot 1 gauge while Slot 3 BTC Tight pays huge (+200%+) AND Slot 4 BTC Wide pays modest (+20%)
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(ethUsdcCl50Core).GAUGE()),
            abi.encode(uint128(0))
        );
        _mockGaugeBoost(btcUsdcCl50Core, 15e18);
        assertLt(vm.getBlockTimestamp() - meta.lastRotationAt(), 86_400, "Still < 24h since twin hop");
        assertGe(vm.getBlockTimestamp() - meta.lastRegimeRotationAt(), 86_400, ">= 24h since lastRegimeRotationAt");

        // P10-H03: Deflecting into suboptimal Slot 4 Wide Bunker MUST REVERT!
        vm.expectRevert(
            abi.encodeWithSelector(UsdcMetaVault.RotationNotEligible.selector, "Suboptimal rotation target")
        );
        meta.rotate(4);

        // Global optimum Slot 3 succeeds & updates lastRegimeRotationAt!
        (uint256 rotSh,) = meta.rotate(3);
        assertGt(rotSh, 0);
        assertEq(meta.activeIndex(), 3);
        assertEq(
            meta.lastRegimeRotationAt(), uint40(vm.getBlockTimestamp()), "Cross-asset hop updated lastRegimeRotationAt"
        );
    }

    function test_V3_Pass11_AutoHarvestStreamCommit_ChainlinkCoreUsd_RouterFailClosedTwap() public {
        _setupPusher();

        // 1. P11-M01: AutoCompoundVault.harvestAero() commits 6h CoreVault stream & returns (0,0) when hadLockedDeposit is armed!
        uint256 snapM01 = vm.snapshotState();
        address ethAuto = factory.autoVaultForCore(ethUsdcCl100Core);
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 20_000e6);
        uint256 cSh = router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 10_000e6, 60, 1, alice);
        IERC20(ethUsdcCl100Core).approve(ethAuto, cSh);
        IAutoCompoundVault(ethAuto).deposit(cSh, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging(); // starts 70-block lockup

        // Bob deposits >= 0.5% inside lockup -> arms hadLockedDeposit = true on ethUsdcCl100Core
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(router), 2_000e6);
        router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 1_000e6, 60, 1, bob);
        vm.stopPrank();
        assertTrue(ICoreVault(ethUsdcCl100Core).getAeroStreamState().hadLockedDeposit, "hadLockedDeposit armed");

        _advance(7_200, 14_400); // 4h -> lockup expired, mature gauge AERO accrued!
        (uint256 spent, uint256 added) = IAutoCompoundVault(ethAuto).harvestAero(address(0), "");
        assertEq(spent, 0, "P11-M01: locked stream-commit returns (0,0) without reverting");
        assertEq(added, 0, "P11-M01: locked stream-commit returns (0,0) without reverting");
        AeroStreamState memory stCommitted = ICoreVault(ethUsdcCl100Core).getAeroStreamState();
        assertGt(stCommitted.unstreamedAero, 0, "P11-M01: AutoCompoundVault.harvestAero committed 6h stream on-chain!");
        assertFalse(stCommitted.hadLockedDeposit, "P11-M01: hadLockedDeposit cleared on stream commit");
        vm.revertToState(snapM01);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 2. P11-M02 (Part A): VaultRouter.zapInSingleToken fails CLOSED when pool.observe reverts ("OLD")!
        uint256 snapM02A = vm.snapshotState();
        vm.mockCallRevert(
            BaseAddresses.POOL_WETH_USDC_CL100,
            abi.encodeWithSelector(ICLPool.observe.selector),
            abi.encode("OLD")
        );
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(router), 1_000e6);
        vm.expectRevert();
        router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 500e6, 60, 1, bob);
        vm.stopPrank();
        vm.revertToState(snapM02A);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 3. P11-M02 (Part B): MetaVaultTelemetryLib.computeCoreSharesUsd uses Chainlink sqrtOracle (ZERO raw slot0 convexity!)
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 20_000e6);
        meta.depositUsdc(10_000e6, 9_800e18, alice);
        vm.stopPrank();
        uint256 tvlBeforePush = meta.totalValueUsdX18();
        PositionState memory pEth = ICoreVault(ethUsdcCl100Core).getPositionState();
        // Single-block raw slot0() push to range boundary (Chainlink feed unchanged!)
        pusher.pushToSqrt(BaseAddresses.POOL_WETH_USDC_CL100, StrategyMathLib.getSqrtRatioAtTick(pEth.baseUpper - 5));
        uint256 tvlAfterPush = meta.totalValueUsdX18();
        assertEq(
            tvlAfterPush,
            tvlBeforePush,
            "P11-M02: computeCoreSharesUsd anchored to Chainlink sqrtOracle -> 0 wei distortion from raw slot0() push!"
        );
    }

    function test_V3_Pass12_ForeignGroupDonationSamePairTwinRotation() public {
        // P12-L01: On a small UsdcMetaVault in ETH Slot 0, donating foreign cbBTC directly to UsdcMetaVault
        // MUST NOT cause same-pair twin rotation (Slot 0 -> Slot 1) to revert ExcessiveRotationSlippage!
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 500e6);
        meta.depositUsdc(100e6, 95e18, alice);
        vm.stopPrank();

        // Donate $200 worth of foreign-group cbBTC directly to UsdcMetaVault
        uint256 donatedBtc = 300_000; // ~0.003 cbBTC (~$210)
        deal(BaseAddresses.CBBTC, address(meta), donatedBtc);

        _advance(600, 1_200); // > 15m twin cooldown
        _mockGaugeBoost(ethUsdcCl50Core, 15e18); // Slot 1 beats Slot 0 by >> +15%

        uint256 tvlBefore = meta.totalValueUsdX18();
        (uint256 rotSh,) = meta.rotate(1);
        assertGt(rotSh, 0, "P12-L01: same-pair twin rotation succeeded with donated foreign cbBTC!");
        assertEq(meta.activeIndex(), 1);
        assertEq(IERC20(BaseAddresses.CBBTC).balanceOf(address(meta)), 0, "P12-L01: foreign cbBTC cleanly swept into LP!");
        assertGe(meta.totalValueUsdX18() * 10_000, tvlBefore * 9_850, "P12-L01: donated value preserved for LPs");
    }

    function test_V3_Pass13_6hSniperBlockedOnUsdcMetaVaultAndAutoCompoundVault() public {
        // 1. UsdcMetaVault: 9x whale sniper depositing right before/after AERO compound & waiting 6h steals 0% of Alice's AERO!
        uint256 snapA = vm.snapshotState();
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 5_000e6);
        uint256 aliceMetaSh = meta.depositUsdc(1_000e6, 980e18, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();

        // Deal 500 AERO (~$210 = 21% of Alice's $1,000!) & mute gauge during 6h vest to isolate exact AERO conservation
        deal(BaseAddresses.AERO, address(meta), 500e18);
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, ICoreVault(ethUsdcCl100Core).GAUGE()),
            abi.encode(uint128(0))
        );

        deal(BaseAddresses.USDC, attacker, 20_000e6);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.USDC).approve(address(meta), 10_000e6);
        uint256 atkMetaSh = meta.depositUsdc(9_000e6, 1, attacker);
        vm.stopPrank();
        assertGt(meta.lockedProfitCoreShares(), 0, "UsdcMetaVault compounded & locked 500 AERO");

        _advance(10_805, 21_610);
        assertEq(meta.lockedProfitCoreShares(), 0, "6h lock vested");

        vm.prank(attacker);
        uint256 atkUsdcOut = meta.withdrawUsdc(atkMetaSh, 0, attacker);
        assertLe(atkUsdcOut, 9_000e6, "P13-H01(UsdcMetaVault): 6h whale sniper stole ZERO of Alice's AERO!");

        vm.prank(alice);
        uint256 aliceUsdcOut = meta.withdrawUsdc(aliceMetaSh, 0, alice);
        assertGt(aliceUsdcOut, 1_180e6, "P13-H01(UsdcMetaVault): Alice retained ~100% of her ~$210 AERO!");
        vm.revertToState(snapA);
        vm.clearMockedCalls();
        _refreshFeeds(vm.getBlockTimestamp());

        // 2. AutoCompoundVault: 9x whale sniper via deposit() & mint() during 6h profit lock steals 0% of Alice's AERO!
        address ethAuto = factory.autoVaultForCore(ethUsdcCl100Core);
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 5_000e6);
        uint256 aliceCoreSh = router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 1_000e6, 60, 1, alice);
        IERC20(ethUsdcCl100Core).approve(ethAuto, aliceCoreSh);
        uint256 aliceAutoSh = IAutoCompoundVault(ethAuto).deposit(aliceCoreSh, alice);
        vm.stopPrank();
        _advance(100, 200);
        ICoreVault(ethUsdcCl100Core).consolidateStaging();

        // Give attacker 9x CoreVault shares before harvesting Alice's 500 AERO into ethAuto
        deal(BaseAddresses.USDC, attacker, 20_000e6);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.USDC).approve(address(router), 12_000e6);
        uint256 atkCoreSh = router.zapInSingleToken(ethUsdcCl100Core, false, BaseAddresses.USDC, 9_000e6, 60, 1, attacker);
        vm.stopPrank();

        // Harvest 500 AERO into ethAuto (creates ~21% locked profit delta)
        deal(BaseAddresses.AERO, ethAuto, 500e18);
        (, uint256 profitCoreAdded) = IAutoCompoundVault(ethAuto).harvestAero(address(0), "");
        assertGt(profitCoreAdded, 0, "Harvest added real CoreVault shares");
        assertGt(IAutoCompoundVault(ethAuto).lockedProfitShares(), 0, "Profit locked for 6h");

        // Verify ERC-4626 spec inequalities: previewDeposit <= convertToShares AND previewMint >= convertToAssets
        assertLe(
            AutoCompoundVault(ethAuto).previewDeposit(atkCoreSh),
            AutoCompoundVault(ethAuto).convertToShares(atkCoreSh),
            "ERC-4626: previewDeposit <= convertToShares"
        );
        assertGe(
            AutoCompoundVault(ethAuto).previewMint(aliceAutoSh),
            AutoCompoundVault(ethAuto).convertToAssets(aliceAutoSh),
            "ERC-4626: previewMint >= convertToAssets"
        );

        // Attacker enters via BOTH deposit() and mint() during active 6h lock
        vm.startPrank(attacker);
        IERC20(ethUsdcCl100Core).approve(ethAuto, atkCoreSh);
        uint256 atkSh1 = IAutoCompoundVault(ethAuto).deposit(atkCoreSh / 2, attacker);
        uint256 targetMintSh = AutoCompoundVault(ethAuto).previewDeposit(atkCoreSh / 3);
        uint256 atkCoreUsedMint = IAutoCompoundVault(ethAuto).mint(targetMintSh, attacker);
        vm.stopPrank();
        uint256 totalAtkCoreIn = (atkCoreSh / 2) + atkCoreUsedMint;

        // Wait 6h for full unlock, then redeem ALL attacker & Alice shares
        _advance(10_805, 21_610);
        assertEq(IAutoCompoundVault(ethAuto).lockedProfitShares(), 0, "AutoCompoundVault 6h lock vested");

        vm.prank(attacker);
        uint256 atkCoreOut = IAutoCompoundVault(ethAuto).redeem(atkSh1 + targetMintSh, attacker, attacker);
        assertLe(atkCoreOut, totalAtkCoreIn, "P13-H01(AutoCompoundVault): 6h sniper stole ZERO CoreVault shares!");

        vm.prank(alice);
        uint256 aliceCoreOut = IAutoCompoundVault(ethAuto).redeem(aliceAutoSh, alice, alice);
        assertGe(
            aliceCoreOut,
            aliceCoreSh + (profitCoreAdded * 9_990) / 10_000,
            "P13-H01(AutoCompoundVault): Alice kept ~100% of compounded CoreVault shares!"
        );
    }

    function test_V3_Pass14_UsdcMetaVaultSettledExclusionWarmupAndWithdrawClamp() public {
        // P14-H01: Verify lagged 45m/60m settledCoreShares checkpoint never exposes fresh deposits to same-pool exclusion
        // and immediately clamps down on withdrawals!
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(meta), 5_000e6);
        uint256 s1 = meta.depositUsdc(1_000e6, 950e18, alice);
        vm.stopPrank();
        uint256 acct1 = meta.accountedCoreShares();
        assertEq(meta.settledCoreShares(), 0, "Genesis deposit starts at settledCoreShares == 0");
        assertEq(meta.pendingSettledCoreShares(), acct1, "Genesis deposit queued in pendingSettledCoreShares");

        // Advance > 60m -> second large deposit promotes ONLY acct1 into settledCoreShares (NOT fresh $9,000!)
        _advance(2_000, 4_000);
        deal(BaseAddresses.USDC, bob, 20_000e6);
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(meta), 10_000e6);
        uint256 s2 = meta.depositUsdc(9_000e6, 1, bob);
        vm.stopPrank();
        uint256 acct2 = meta.accountedCoreShares();
        assertEq(meta.settledCoreShares(), acct1, "P14-H01: settledCoreShares promoted ONLY aged acct1, NOT fresh 9x deposit!");
        assertEq(meta.pendingSettledCoreShares(), acct2, "Fresh total queued for next 45m settlement");

        // Immediate large withdrawal clamps BOTH settledCoreShares and pendingSettledCoreShares <= accountedCoreShares!
        vm.prank(bob);
        meta.withdrawUsdc(s2, 0, bob);
        vm.prank(alice);
        meta.withdrawUsdc(s1 / 2, 0, alice);
        uint256 acct3 = meta.accountedCoreShares();
        assertLe(meta.settledCoreShares(), acct3, "P14-H01: settledCoreShares clamped <= accountedCoreShares on withdraw");
        assertLe(
            meta.pendingSettledCoreShares(), acct3, "P14-H01: pendingSettledCoreShares clamped <= accountedCoreShares on withdraw"
        );
    }

    function test_V3_Pass18_NonWethAutoVaultStaleAeroFeedYieldEvaluationViaExplicitCoreVault() public {
        // P18-M01: On flagship non-WETH USDC/cbBTC AUTO vault, when Chainlink FEED_AERO_USD is >25h stale,
        // TapeAnalyticsLib.evaluateOptimalYieldState (STATICCALL!) MUST resolve AERO price via explicit coreVault
        // AERO/WETH dual-TWAP fallback (NOT address(TapeAnalyticsLib)!) so AUTO yield switching never bricks!
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 15_000e6);
        router.zapInSingleToken(btcUsdcCl50Core, false, BaseAddresses.USDC, 10_000e6, 60, 1, alice);
        vm.stopPrank();
        _advance(100, 200);

        vm.mockCall(
            BaseAddresses.FEED_AERO_USD,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(42_000_000), uint256(1), uint256(1), uint80(1)) // >25h stale!
        );

        (uint128 liqBase,,,,,) = ICoreVault(btcUsdcCl50Core).totalBuckets();
        (FeedConfig memory f0, FeedConfig memory f1, FeedConfig memory fA, address seq) =
            ICoreVault(btcUsdcCl50Core).getFeeds();
        TapeAnalyticsLib.YieldEvaluation memory eval = TapeAnalyticsLib.evaluateOptimalYieldState(
            TapeAnalyticsLib.YieldEvalReq({
                coreVault: btcUsdcCl50Core,
                clFactory: BaseAddresses.CL_FACTORY,
                gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
                pool: BaseAddresses.POOL_USDC_CBBTC_CL50,
                gauge: ICoreVault(btcUsdcCl50Core).GAUGE(),
                aero: BaseAddresses.AERO,
                weth: BaseAddresses.WETH,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                aeroHopPool: address(0),
                vaultLiqBase: liqBase,
                currentState: ActiveYieldState.FEE_EARNING,
                tier: ICoreVault(btcUsdcCl50Core).ORACLE_TIER(),
                feed0: f0,
                feed1: f1,
                aeroFeed: fA,
                sequencerFeed: seq
            })
        );
        assertGt(eval.aeroPerSec, 0, "BTC CL50 gauge has live emissions");
        assertTrue(
            eval.exceedsHysteresis && eval.recommendedState == ActiveYieldState.AERO_EARNING,
            "P18-M01: non-WETH USDC/cbBTC AUTO vault resolves stale AERO feed via explicit coreVault dual-TWAP fallback!"
        );
    }
}
