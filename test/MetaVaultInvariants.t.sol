// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {ICLPool} from "../src/interfaces/IAeroCL.sol";
import {ICLGaugeFactory} from "../src/interfaces/IAeroGaugeAndTape.sol";
import {IAggregatorV3} from "../src/interfaces/IExternalInfra.sol";
import {AeroStreamState, ICoreVault, PositionState} from "../src/interfaces/IAeroALM.sol";
import {BaseAddresses} from "../src/BaseAddresses.sol";
import {StrategyMathLib} from "../src/libraries/StrategyMathLib.sol";
import {CoreVaultDeployer, AutoVaultDeployer} from "../src/Deployers.sol";
import {VaultFactory} from "../src/VaultFactory.sol";
import {VaultRouter} from "../src/VaultRouter.sol";
import {UsdcMetaVault} from "../src/UsdcMetaVault.sol";
import {PoolPusher} from "./V21RotationOrphanPoC.t.sol";

contract MetaVaultInvariantHandler is Test {
    UsdcMetaVault public immutable meta;
    VaultRouter public immutable router;
    PoolPusher public immutable pusher;
    address[5] public vaults;
    address[] public actors;
    int24 public immutable initEthTick;
    int24 public immutable initBtcTick;

    uint256 public successfulDeposits;
    uint256 public successfulWithdrawals;
    uint256 public successfulEmergencyWithdrawals;
    uint256 public successfulCompounds;
    uint256 public successfulRotations;
    uint256 public successfulVolUpdates;
    uint256 public successfulRebalances;

    constructor(UsdcMetaVault _meta, VaultRouter _router, address[5] memory _vaults, address _seeder) {
        meta = _meta;
        router = _router;
        vaults = _vaults;

        pusher = new PoolPusher();
        deal(BaseAddresses.WETH, address(pusher), 100_000 ether);
        deal(BaseAddresses.USDC, address(pusher), 500_000_000e6);
        deal(BaseAddresses.CBBTC, address(pusher), 5_000e8);
        (, initEthTick,,,,) = ICLPool(BaseAddresses.POOL_WETH_USDC_CL50).slot0();
        (, initBtcTick,,,,) = ICLPool(BaseAddresses.POOL_USDC_CBBTC_CL50).slot0();

        actors.push(_seeder);
        actors.push(address(0xA11CE));
        actors.push(address(0xB0B));
        actors.push(address(0xCA501));
        actors.push(address(0xD00D));

        for (uint256 i = 1; i < actors.length; ++i) {
            address a = actors[i];
            deal(BaseAddresses.USDC, a, 500_000e6);
            vm.prank(a);
            IERC20(BaseAddresses.USDC).approve(address(meta), type(uint256).max);
        }
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    function actorAt(uint256 i) external view returns (address) {
        return actors[i];
    }

    function _actor(uint256 seed) internal view returns (address) {
        // Keep seeder (index 0) mostly passive so genesis + multi-actor flows stay rich,
        // while still allowing all actors including seeder to interact.
        return actors[seed % actors.length];
    }

    function _refreshFeeds() internal {
        uint256 ts = block.timestamp;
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
                abi.encode(rId, ans, sAt, ts, ansInR)
            );
        }
        vm.mockCall(
            BaseAddresses.SEQ_UPTIME_FEED,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(0), ts > 7 days ? ts - 7 days : 1, ts, uint80(1))
        );
    }

    function depositUsdc(uint256 actorSeed, uint256 usdcAmt) external {
        address a = _actor(actorSeed);
        // Exercise small ($2), medium ($200), and whale ($20,000) USDC deposits
        usdcAmt = bound(usdcAmt, 2e6, 20_000e6);
        if (IERC20(BaseAddresses.USDC).balanceOf(a) < usdcAmt) {
            deal(BaseAddresses.USDC, a, usdcAmt);
        }
        _refreshFeeds();

        vm.prank(a);
        try meta.depositUsdc(usdcAmt, 1, a) returns (uint256 shares) {
            if (shares > 0) ++successfulDeposits;
        } catch {}
    }

    function withdrawUsdc(uint256 actorSeed, uint256 bps) external {
        address a = _actor(actorSeed);
        uint256 bal = meta.balanceOf(a);
        if (bal == 0) return;

        // Include full 100% exits (bps == 10_000) as well as partial exits (5%..95%)
        bps = (bps % 5 == 0) ? 10_000 : bound(bps, 500, 9_500);
        uint256 sharesToBurn = (bal * bps) / 10_000;
        if (sharesToBurn == 0) return;

        _refreshFeeds();
        vm.prank(a);
        try meta.withdrawUsdc(sharesToBurn, 0, a) returns (uint256 usdcOut) {
            if (usdcOut > 0) ++successfulWithdrawals;
        } catch {}
    }

    function emergencyWithdraw(uint256 actorSeed, uint256 bps) external {
        address a = _actor(actorSeed);
        uint256 bal = meta.balanceOf(a);
        if (bal == 0) return;

        bps = bound(bps, 500, 10_000);
        uint256 sharesToBurn = (bal * bps) / 10_000;
        if (sharesToBurn == 0) return;

        _refreshFeeds();
        vm.prank(a);
        try meta.emergencyWithdrawUnderlying(sharesToBurn, a) returns (address, uint256 a0, address, uint256 a1) {
            if (a0 > 0 || a1 > 0) ++successfulEmergencyWithdrawals;
        } catch {}
    }

    function compoundAero() external {
        _refreshFeeds();
        try meta.compoundAero() returns (uint256 spent, uint256 added) {
            if (spent > 0 && added > 0) ++successfulCompounds;
        } catch {}
    }

    function pokeVolatility() external {
        _refreshFeeds();
        try meta.pokeVolatility() returns (bool uEth, bool uBtc) {
            if (uEth || uBtc) ++successfulVolUpdates;
        } catch {}
    }

    function donateTokens(uint256 tokenSeed, uint256 amtSeed, bool toMeta) external {
        address target = toMeta ? address(meta) : meta.activeCoreVault();
        uint256 choice = tokenSeed % 4;
        if (choice == 0) {
            // Exercise $0.02 dust, $0.50 sub-threshold, $2.00 threshold-crossing, and $50 AERO donations
            uint256 amt = bound(amtSeed, 2e16, 100e18);
            deal(BaseAddresses.AERO, target, IERC20(BaseAddresses.AERO).balanceOf(target) + amt);
        } else if (choice == 1) {
            uint256 amt = bound(amtSeed, 1e3, 25e6); // $0.001 .. $25 USDC
            deal(BaseAddresses.USDC, target, IERC20(BaseAddresses.USDC).balanceOf(target) + amt);
        } else if (choice == 2) {
            uint256 amt = bound(amtSeed, 1e12, 5e15); // dust .. ~$10 WETH
            deal(BaseAddresses.WETH, target, IERC20(BaseAddresses.WETH).balanceOf(target) + amt);
        } else {
            uint256 amt = bound(amtSeed, 1, 2e4); // 1 sat .. ~$15 cbBTC
            deal(BaseAddresses.CBBTC, target, IERC20(BaseAddresses.CBBTC).balanceOf(target) + amt);
        }
    }

    function tryRotate(uint256 targetSeed, bool simulateDeadActiveGauge) external {
        uint8 curIdx = meta.activeIndex();
        uint8 targetIdx = uint8(targetSeed % 5);
        if (targetIdx == curIdx) targetIdx = (curIdx + 1) % 5;

        _refreshFeeds();

        // Advance past 30m dead-gauge cooldown or try immediately to test rejection & execution paths
        if (simulateDeadActiveGauge) {
            address activeGauge = ICoreVault(meta.coreVaultAt(curIdx)).GAUGE();
            vm.mockCall(
                BaseAddresses.CL_GAUGE_FACTORY,
                abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, activeGauge),
                abi.encode(uint128(0))
            );
        }

        try meta.rotate(targetIdx) returns (uint256 newShares, uint256) {
            if (newShares > 0) ++successfulRotations;
        } catch {}

        if (simulateDeadActiveGauge) {
            vm.clearMockedCalls();
            _refreshFeeds();
        }
    }

    function advanceAndMaintain(uint256 blocksDelta, uint256 secDelta) external {
        blocksDelta = bound(blocksDelta, 50, 15_000);
        secDelta = bound(secDelta, 120, 30_000); // 2m to ~8.3h (exercises 1h EWMA, 6h lock decay, 30m dead-gauge)
        vm.roll(block.number + blocksDelta);
        vm.warp(block.timestamp + secDelta);
        _refreshFeeds();

        address activeCore = meta.activeCoreVault();
        try ICoreVault(activeCore).consolidateStaging() {} catch {}
        try ICoreVault(activeCore).pokeFees() {} catch {}
        try ICoreVault(activeCore).pokeOutOfRange() {} catch {}
        try ICoreVault(activeCore).rebalance(address(0), "") returns (int24, int24, uint128) {
            ++successfulRebalances;
        } catch {}
    }

    function pushMarketPrice(uint256 assetSeed, int256 tickDeltaSeed) external {
        int24 delta = int24(bound(tickDeltaSeed, -350, 350));
        if (delta == 0) delta = 120;

        bool isEth = (assetSeed % 2 == 0);
        if (isEth) {
            (, int24 cur,,,,) = ICLPool(BaseAddresses.POOL_WETH_USDC_CL50).slot0();
            int24 nextTick = cur + delta;
            if (nextTick > initEthTick + 750) nextTick = initEthTick + 750;
            if (nextTick < initEthTick - 750) nextTick = initEthTick - 750;
            uint160 targetSqrt = StrategyMathLib.getSqrtRatioAtTick(nextTick);
            try pusher.pushToSqrt(BaseAddresses.POOL_WETH_USDC_CL100, targetSqrt) {} catch {}
            try pusher.pushToSqrt(BaseAddresses.POOL_WETH_USDC_CL50, targetSqrt) {} catch {}
        } else {
            (, int24 cur,,,,) = ICLPool(BaseAddresses.POOL_USDC_CBBTC_CL50).slot0();
            int24 nextTick = cur + delta;
            if (nextTick > initBtcTick + 750) nextTick = initBtcTick + 750;
            if (nextTick < initBtcTick - 750) nextTick = initBtcTick - 750;
            uint160 targetSqrt = StrategyMathLib.getSqrtRatioAtTick(nextTick);
            try pusher.pushToSqrt(BaseAddresses.POOL_USDC_CBBTC_CL100, targetSqrt) {} catch {}
            try pusher.pushToSqrt(BaseAddresses.POOL_USDC_CBBTC_CL50, targetSqrt) {} catch {}
        }

        // Advance 6m so 5m TWAP reflects the genuine market move and sync Chainlink feeds to live pool prices
        vm.roll(block.number + 180);
        vm.warp(block.timestamp + 360);
        _refreshFeeds();

        if (isEth) {
            (uint160 sqE,,,,,) = ICLPool(BaseAddresses.POOL_WETH_USDC_CL50).slot0();
            uint256 usdcPerEth = StrategyMathLib.quote0To1(1e18, sqE); // 6 dec
            if (usdcPerEth > 0) {
                vm.mockCall(
                    BaseAddresses.FEED_ETH_USD,
                    abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
                    abi.encode(uint80(99), int256(usdcPerEth * 100), block.timestamp, block.timestamp, uint80(99))
                );
            }
        } else {
            (uint160 sqB,,,,,) = ICLPool(BaseAddresses.POOL_USDC_CBBTC_CL50).slot0();
            uint256 usdcPerBtc = StrategyMathLib.quote1To0(1e8, sqB); // 6 dec
            if (usdcPerBtc > 0) {
                vm.mockCall(
                    BaseAddresses.FEED_CBBTC_USD,
                    abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
                    abi.encode(uint80(99), int256(usdcPerBtc * 100), block.timestamp, block.timestamp, uint80(99))
                );
            }
        }

        address activeCore = meta.activeCoreVault();
        try ICoreVault(activeCore).pokeOutOfRange() {} catch {}
        try meta.pokeVolatility() returns (bool uEth, bool uBtc) {
            if (uEth || uBtc) ++successfulVolUpdates;
        } catch {}
    }
}

contract MetaVaultInvariantsTest is StdInvariant, Test {
    VaultFactory internal factory;
    VaultRouter internal router;
    UsdcMetaVault internal meta;
    MetaVaultInvariantHandler internal handler;

    address[5] internal vaults;
    address internal seeder = makeAddr("fvMetaInvariantSeeder");
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    function _refreshFeeds(uint256 ts) internal {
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
                abi.encode(rId, ans, sAt, ts, ansInR)
            );
        }
        vm.mockCall(
            BaseAddresses.SEQ_UPTIME_FEED,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(0), ts - 7 days, ts, uint80(1))
        );
    }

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

        (vaults[0],) = factory.createVault(
            BaseAddresses.POOL_WETH_USDC_CL100, BaseAddresses.flagshipEthUsdcParams(), "", ""
        );
        (vaults[1],) = factory.createVault(
            BaseAddresses.POOL_WETH_USDC_CL50, BaseAddresses.flagshipEthUsdcParams(), "", ""
        );
        (vaults[2],) = factory.createVault(
            BaseAddresses.POOL_USDC_CBBTC_CL100, BaseAddresses.flagshipBtcUsdcParams(), "", ""
        );
        (vaults[3],) = factory.createVault(
            BaseAddresses.POOL_USDC_CBBTC_CL50, BaseAddresses.flagshipBtcUsdcParams(), "", ""
        );
        (vaults[4],) = factory.createVault(
            BaseAddresses.POOL_USDC_CBBTC_CL50, BaseAddresses.wideBtcUsdcBunkerParams(), "", ""
        );

        // Settle 30m TWAP and warm-seed all 5 CoreVaults just like DeployFreevertV3Mainnet
        vm.roll(block.number + 10);
        vm.warp(block.timestamp + 1805);
        _refreshFeeds(block.timestamp);

        deal(BaseAddresses.USDC, seeder, 50_000e6);
        vm.startPrank(seeder);
        IERC20(BaseAddresses.USDC).approve(address(router), type(uint256).max);
        router.zapInSingleToken(vaults[0], false, BaseAddresses.USDC, 1e6, 50, 1, seeder);
        router.zapInSingleToken(vaults[1], false, BaseAddresses.USDC, 1e6, 50, 1, seeder);
        router.zapInSingleToken(vaults[2], false, BaseAddresses.USDC, 2e6, 50, 1, seeder);
        router.zapInSingleToken(vaults[3], false, BaseAddresses.USDC, 2e6, 50, 1, seeder);
        router.zapInSingleToken(vaults[4], false, BaseAddresses.USDC, 3e6, 60, 1, seeder);
        vm.stopPrank();

        meta = new UsdcMetaVault(
            UsdcMetaVault.InitParams({
                factory: address(factory),
                router: address(router),
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                bridgeWethCbBtc: BaseAddresses.POOL_WETH_CBBTC_CL1,
                bridgeWethCbBtcAlt: BaseAddresses.POOL_WETH_CBBTC_CL10,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: vaults,
                initialActiveIndex: 0
            })
        );

        vm.startPrank(seeder);
        IERC20(BaseAddresses.USDC).approve(address(meta), type(uint256).max);
        meta.depositUsdc(100e6, 95e18, seeder);
        vm.stopPrank();

        handler = new MetaVaultInvariantHandler(meta, router, vaults, seeder);
        targetContract(address(handler));
    }

    function invariant_MetaVaultSolvencyLockingAndZeroOrphans() public view {
        uint8 idx = meta.activeIndex();
        assertLt(idx, 5, "INV-MV-00: activeIndex out of bounds");

        // INV-MV-01 & 02: Dead share floor & exact ERC-20 share conservation
        assertEq(meta.balanceOf(DEAD), meta.DEAD_SHARES(), "INV-MV-01: dead shares mutated");
        uint256 sumBalances = meta.balanceOf(DEAD);
        uint256 n = handler.actorCount();
        for (uint256 i = 0; i < n; ++i) {
            sumBalances += meta.balanceOf(handler.actorAt(i));
        }
        assertEq(meta.totalSupply(), sumBalances, "INV-MV-02: totalSupply != sum(balances)");

        // INV-MV-03 & 04: Zero orphaned CoreVault shares on inactive slots + active solvency
        for (uint8 i = 0; i < 5; ++i) {
            uint256 bal = IERC20(vaults[i]).balanceOf(address(meta));
            if (i == idx) {
                assertGe(bal, meta.accountedCoreShares(), "INV-MV-04: physical CoreVault balance < accountedCoreShares");
            } else {
                assertEq(bal, 0, "INV-MV-03: orphaned CoreVault shares on inactive pool");
            }

            // INV-MV-06: Underlying CoreVault stream & dead-share invariants hold on all 4 vaults
            ICoreVault cv = ICoreVault(vaults[i]);
            PositionState memory pos = cv.getPositionState();
            AeroStreamState memory st = cv.getAeroStreamState();
            assertGe(cv.balanceOf(DEAD), uint256(pos.deadLiquidity) * 1e9, "INV-MV-06a: CoreVault dead floor");
            assertEq(cv.pendingAero(DEAD), 0, "INV-MV-06b: CoreVault 0xdead accrued AERO");
            assertGe(st.accountedAeroBal, st.unstreamedAero, "INV-MV-06c: CoreVault stream solvency");
            assertGe(
                IERC20(BaseAddresses.AERO).balanceOf(vaults[i]),
                uint256(st.accountedAeroBal),
                "INV-MV-06d: CoreVault AERO balance < accountedAeroBal"
            );
        }

        // INV-MV-05: Lock partition safety — locked <= accounted AND unlocked >= 1 whenever accounted > 1
        uint256 acct = meta.accountedCoreShares();
        uint256 locked = meta.lockedProfitCoreShares();
        uint256 unlocked = meta.unlockedCoreShares();
        assertLe(locked, acct, "INV-MV-05a: lockedProfitCoreShares > accountedCoreShares");
        assertEq(unlocked + locked, acct, "INV-MV-05b: unlocked + locked != accountedCoreShares");
        if (acct > 1) {
            assertGe(unlocked, 1, "INV-MV-05c: unlockedCoreShares froze at 0");
        }

        // INV-MV-07: EWMA24 realized variance always within safe clamps [400, 40_000]
        (uint64 ethVar,,) = meta.ethVolState();
        (uint64 btcVar,,) = meta.btcVolState();
        assertGe(ethVar, 400, "INV-MV-07a: ethVar below floor");
        assertLe(ethVar, 40_000, "INV-MV-07b: ethVar above ceiling");
        assertGe(btcVar, 400, "INV-MV-07c: btcVar below floor");
        assertLe(btcVar, 40_000, "INV-MV-07d: btcVar above ceiling");

        // INV-MV-08: Telemetry & snapshot views never revert under any reachable state
        meta.totalValueUsdX18();
        meta.quoteBestRotation();
        meta.getMetaVaultSnapshot(handler.actorAt(1));

        // INV-MV-09: VaultRouter holds zero residual custody
        assertEq(IERC20(BaseAddresses.USDC).balanceOf(address(router)), 0, "INV-MV-09a: Router residual USDC");
        assertEq(IERC20(BaseAddresses.WETH).balanceOf(address(router)), 0, "INV-MV-09b: Router residual WETH");
        assertEq(IERC20(BaseAddresses.CBBTC).balanceOf(address(router)), 0, "INV-MV-09c: Router residual cbBTC");
        assertEq(IERC20(BaseAddresses.AERO).balanceOf(address(router)), 0, "INV-MV-09d: Router residual AERO");
        assertEq(address(router).balance, 0, "INV-MV-09e: Router residual ETH");
    }
}
