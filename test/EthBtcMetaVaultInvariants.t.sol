// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {ICLPool} from "../src/interfaces/IAeroCL.sol";
import {ICLGaugeFactory, ICLGaugeTape} from "../src/interfaces/IAeroGaugeAndTape.sol";
import {IAggregatorV3} from "../src/interfaces/IExternalInfra.sol";
import {AeroStreamState, ICoreVault, PositionState} from "../src/interfaces/IAeroALM.sol";
import {BaseAddresses} from "../src/BaseAddresses.sol";
import {StrategyMathLib} from "../src/libraries/StrategyMathLib.sol";
import {CoreVaultDeployer, AutoVaultDeployer} from "../src/Deployers.sol";
import {VaultFactory} from "../src/VaultFactory.sol";
import {VaultRouter} from "../src/VaultRouter.sol";
import {EthBtcMetaVault} from "../src/EthBtcMetaVault.sol";
import {EthBtcPoolPusher} from "./EthBtcMetaVault.t.sol";

contract EthBtcInvariantHandler is Test {
    EthBtcMetaVault public immutable meta;
    VaultRouter public immutable router;
    EthBtcPoolPusher public immutable pusher;
    address[4] public vaults;
    address[] public actors;
    int24 public immutable initEthBtcTick;

    int256 internal origEthAns;
    int256 internal origBtcAns;
    int256 internal origUsdcAns;
    int256 internal origAeroAns;

    uint256 public okDepositWeth;
    uint256 public okDepositUsdc;
    uint256 public okWithdrawWeth;
    uint256 public okWithdrawUsdc;
    uint256 public okEmergency;
    uint256 public okCompound;
    uint256 public okRotate;
    uint256 public okVolUpdate;

    constructor(EthBtcMetaVault _meta, VaultRouter _router, address[4] memory _vaults, address _seeder) {
        meta = _meta;
        router = _router;
        vaults = _vaults;

        (, origEthAns,,,) = IAggregatorV3(BaseAddresses.FEED_ETH_USD).latestRoundData();
        (, origBtcAns,,,) = IAggregatorV3(BaseAddresses.FEED_CBBTC_USD).latestRoundData();
        (, origUsdcAns,,,) = IAggregatorV3(BaseAddresses.FEED_USDC_USD).latestRoundData();
        (, origAeroAns,,,) = IAggregatorV3(BaseAddresses.FEED_AERO_USD).latestRoundData();

        pusher = new EthBtcPoolPusher();
        deal(BaseAddresses.WETH, address(pusher), 50_000 ether);
        deal(BaseAddresses.CBBTC, address(pusher), 2_000e8);
        (, initEthBtcTick,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL1).slot0();

        actors.push(_seeder);
        actors.push(address(0xE11CE));
        actors.push(address(0xEB0B));
        actors.push(address(0xECA50));
        actors.push(address(0xED00D));

        for (uint256 i = 1; i < actors.length; ++i) {
            address a = actors[i];
            deal(BaseAddresses.WETH, a, 100 ether);
            deal(BaseAddresses.USDC, a, 200_000e6);
            vm.startPrank(a);
            IERC20(BaseAddresses.WETH).approve(address(meta), type(uint256).max);
            IERC20(BaseAddresses.USDC).approve(address(meta), type(uint256).max);
            vm.stopPrank();
        }
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    function actorAt(uint256 i) external view returns (address) {
        return actors[i];
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function _refreshFeeds() internal {
        uint256 ts = block.timestamp;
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
            abi.encode(uint80(10), int256(0), ts > 7 days ? ts - 7 days : 1, ts, uint80(10))
        );
    }

    function depositWeth(uint256 actorSeed, uint256 wethAmt) external {
        address a = _actor(actorSeed);
        wethAmt = bound(wethAmt, 0.002 ether, 5 ether);
        if (IERC20(BaseAddresses.WETH).balanceOf(a) < wethAmt) deal(BaseAddresses.WETH, a, wethAmt);
        _refreshFeeds();

        vm.prank(a);
        try meta.depositWeth(wethAmt, 1, a) returns (uint256 sh) {
            if (sh > 0) ++okDepositWeth;
        } catch {}
    }

    function depositUsdc(uint256 actorSeed, uint256 usdcAmt) external {
        address a = _actor(actorSeed);
        usdcAmt = bound(usdcAmt, 3e6, 10_000e6);
        if (IERC20(BaseAddresses.USDC).balanceOf(a) < usdcAmt) deal(BaseAddresses.USDC, a, usdcAmt);
        _refreshFeeds();

        vm.prank(a);
        try meta.depositUsdc(usdcAmt, 1, a) returns (uint256 sh) {
            if (sh > 0) ++okDepositUsdc;
        } catch {}
    }

    function withdrawWeth(uint256 actorSeed, uint256 bps) external {
        address a = _actor(actorSeed);
        uint256 bal = meta.balanceOf(a);
        if (bal == 0) return;
        bps = bound(bps, 500, 10_000);
        uint256 shares = (bal * bps) / 10_000;
        if (shares == 0) return;
        _refreshFeeds();

        vm.prank(a);
        try meta.withdrawWeth(shares, 0, a) returns (uint256 outW) {
            if (outW > 0) ++okWithdrawWeth;
        } catch {}
    }

    function withdrawUsdc(uint256 actorSeed, uint256 bps) external {
        address a = _actor(actorSeed);
        uint256 bal = meta.balanceOf(a);
        if (bal == 0) return;
        bps = bound(bps, 500, 10_000);
        uint256 shares = (bal * bps) / 10_000;
        if (shares == 0) return;
        _refreshFeeds();

        vm.prank(a);
        try meta.withdrawUsdc(shares, 0, a) returns (uint256 outU) {
            if (outU > 0) ++okWithdrawUsdc;
        } catch {}
    }

    function emergencyWithdraw(uint256 actorSeed, uint256 bps) external {
        address a = _actor(actorSeed);
        uint256 bal = meta.balanceOf(a);
        if (bal == 0) return;
        bps = bound(bps, 500, 5_000);
        uint256 shares = (bal * bps) / 10_000;
        if (shares == 0) return;
        _refreshFeeds();

        vm.prank(a);
        try meta.emergencyWithdrawUnderlying(shares, a) {
            ++okEmergency;
        } catch {}
    }

    function compoundAero() external {
        _refreshFeeds();
        try meta.compoundAero() returns (uint256 spent, uint256) {
            if (spent > 0) ++okCompound;
        } catch {}
    }

    function pokeVolatility() external {
        _refreshFeeds();
        try meta.pokeVolatility() returns (bool updated) {
            if (updated) ++okVolUpdate;
        } catch {}
    }

    function tryRotate(uint256 targetSeed, uint256 boostSeed) external {
        _refreshFeeds();
        uint8 cur = meta.activeIndex();
        uint8 tgt = uint8(targetSeed % 4);
        if (tgt == cur) tgt = (cur + 1) % 4;

        // Randomly flip gauge APR lead to stress-test all 4-slot Tight <-> Wide & CL1 <-> CL10 rotations!
        if (boostSeed % 2 == 0) {
            address gCur = ICoreVault(vaults[cur]).GAUGE();
            address gTgt = ICoreVault(vaults[tgt]).GAUGE();
            if (gCur != gTgt) {
                _mockRate(gCur, 10_000e18);
                _mockRate(gTgt, 5_000_000e18);
            } else {
                // Same-pool width hop: kill gauge so widening into Wide Bunker triggers
                vm.mockCall(
                    BaseAddresses.CL_GAUGE_FACTORY,
                    abi.encodeWithSelector(ICLGaugeFactory.emissionCap.selector, gCur),
                    abi.encode(uint128(0))
                );
            }
        }

        try meta.rotate(tgt) returns (uint256 newSh, uint256) {
            if (newSh > 0) ++okRotate;
        } catch {}

        if (boostSeed % 2 == 0) {
            vm.clearMockedCalls();
            _refreshFeeds();
        }
    }

    function donateTokens(uint256 kind, uint256 amt) external {
        uint256 k = kind % 4;
        if (k == 0) {
            // Direct USDC donation (must NEVER affect sharePrice, deposit, withdraw, or rotate!)
            amt = bound(amt, 1, 5_000e6);
            deal(BaseAddresses.USDC, address(meta), IERC20(BaseAddresses.USDC).balanceOf(address(meta)) + amt);
        } else if (k == 1) {
            amt = bound(amt, 1, 0.05 ether);
            deal(BaseAddresses.WETH, address(meta), IERC20(BaseAddresses.WETH).balanceOf(address(meta)) + amt);
        } else if (k == 2) {
            amt = bound(amt, 1, 2_000); // 1..2000 satoshis
            deal(BaseAddresses.CBBTC, address(meta), IERC20(BaseAddresses.CBBTC).balanceOf(address(meta)) + amt);
        } else {
            amt = bound(amt, 1e15, 50e18);
            deal(BaseAddresses.AERO, address(meta), IERC20(BaseAddresses.AERO).balanceOf(address(meta)) + amt);
        }
    }

    function pushMarketPrice(int256 deltaTicks) external {
        // Real ETH/BTC price swings within +/-250 ticks (~+/-2.5%, pushing ranges near edges & OOR!)
        int24 d = int24(bound(deltaTicks, -250, 250));
        int24 targetTick = initEthBtcTick + d;
        uint160 targetSqrt = StrategyMathLib.getSqrtRatioAtTick(targetTick);

        try pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, targetSqrt) {} catch {}
        try pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL10, targetSqrt) {} catch {}

        // Advance 20m & poke 1 tick so 5m TWAP converges cleanly and sync Chainlink ETH price to match new ETH/BTC ratio
        vm.roll(block.number + 600);
        vm.warp(block.timestamp + 1_200);
        uint160 pokeSqrt = StrategyMathLib.getSqrtRatioAtTick(targetTick + 1);
        try pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL1, pokeSqrt) {} catch {}
        try pusher.pushToSqrt(BaseAddresses.POOL_WETH_CBBTC_CL10, pokeSqrt) {} catch {}

        // Update origEthAns proportionally to ETH/BTC ratio move so Chainlink matches pool spot
        (uint160 curSqrt,,,,,) = ICLPool(BaseAddresses.POOL_WETH_CBBTC_CL1).slot0();
        uint256 satsPerEth = StrategyMathLib.quote0To1(1e18, curSqrt);
        if (satsPerEth > 0) {
            origEthAns = int256((uint256(origBtcAns) * satsPerEth) / 1e8);
        }
        _refreshFeeds();
    }

    function advanceAndMaintain(uint256 secs) external {
        secs = bound(secs, 30, 7_200);
        uint256 blocks = secs / 2;
        if (blocks == 0) blocks = 1;
        vm.roll(block.number + blocks);
        vm.warp(block.timestamp + secs);
        _refreshFeeds();

        for (uint256 i = 0; i < 4; ++i) {
            try ICoreVault(vaults[i]).consolidateStaging() {} catch {}
            try ICoreVault(vaults[i]).pokeFees() {} catch {}
            try ICoreVault(vaults[i]).pokeOutOfRange() {} catch {}
            try ICoreVault(vaults[i]).rebalance(address(0), "") {} catch {}
        }
        try meta.pokeVolatility() returns (bool updated) {
            if (updated) ++okVolUpdate;
        } catch {}
    }

    function _mockRate(address gauge, uint256 aeroPerDay) internal {
        address gaugeTape = ICLGaugeFactory(BaseAddresses.CL_GAUGE_FACTORY).clGaugeTape();
        uint112 aeroPerSec = uint112(aeroPerDay / 86_400);
        uint48[] memory secs = new uint48[](2);
        secs[0] = 900;
        secs[1] = 0;
        uint32 t1 = uint32(block.timestamp);
        ICLGaugeTape.Observation[] memory obs = new ICLGaugeTape.Observation[](2);
        obs[0] = ICLGaugeTape.Observation({cumulativeEffective: 1e20, cumulativeCredited: 1e20, blockTimestamp: t1 - 900});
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
}

contract EthBtcMetaVaultInvariantsTest is StdInvariant, Test {
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    VaultFactory internal factory;
    VaultRouter internal router;
    EthBtcMetaVault internal meta;
    EthBtcInvariantHandler internal handler;
    address[4] internal vaults;
    address internal seeder = makeAddr("ebInvSeeder");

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

        (vaults[0],) = factory.createVault(BaseAddresses.POOL_WETH_CBBTC_CL1, BaseAddresses.flagshipEthBtcParams(), "", "");
        (vaults[1],) = factory.createVault(BaseAddresses.POOL_WETH_CBBTC_CL10, BaseAddresses.flagshipEthBtcParams(), "", "");
        (vaults[2],) = factory.createVault(BaseAddresses.POOL_WETH_CBBTC_CL1, BaseAddresses.wideEthBtcBunkerParams(), "", "");
        (vaults[3],) = factory.createVault(BaseAddresses.POOL_WETH_CBBTC_CL10, BaseAddresses.wideEthBtcBunkerParams(), "", "");

        vm.deal(seeder, 10 ether);
        vm.startPrank(seeder);
        router.zapInETH{value: 0.01 ether}(vaults[0], false, 60, 1, seeder);
        router.zapInETH{value: 0.01 ether}(vaults[1], false, 60, 1, seeder);
        router.zapInETH{value: 0.01 ether}(vaults[2], false, 60, 1, seeder);
        router.zapInETH{value: 0.01 ether}(vaults[3], false, 60, 1, seeder);
        vm.stopPrank();

        meta = new EthBtcMetaVault(
            EthBtcMetaVault.InitParams({
                factory: address(factory),
                router: address(router),
                usdc: BaseAddresses.USDC,
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                bridgeWethCbBtc: BaseAddresses.POOL_WETH_CBBTC_CL1,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: vaults,
                initialActiveIndex: 0
            })
        );

        deal(BaseAddresses.WETH, seeder, 10 ether);
        deal(BaseAddresses.USDC, seeder, 20_000e6);
        vm.startPrank(seeder);
        IERC20(BaseAddresses.WETH).approve(address(meta), type(uint256).max);
        IERC20(BaseAddresses.USDC).approve(address(meta), type(uint256).max);
        meta.depositWeth(0.2 ether, 100e18, seeder);
        vm.stopPrank();

        handler = new EthBtcInvariantHandler(meta, router, vaults, seeder);
        targetContract(address(handler));
    }

    function invariant_EthBtcMetaVaultSolvencyLockingAndZeroOrphans() public view {
        uint8 idx = meta.activeIndex();
        assertLt(idx, 4, "INV-EB-00: activeIndex out of bounds");

        // INV-EB-01 & 02: Dead share floor & exact ERC-20 share conservation
        assertEq(meta.balanceOf(DEAD), meta.DEAD_SHARES(), "INV-EB-01: dead shares mutated");
        uint256 sumBal = meta.balanceOf(DEAD);
        uint256 n = handler.actorCount();
        for (uint256 i = 0; i < n; ++i) {
            sumBal += meta.balanceOf(handler.actorAt(i));
        }
        assertEq(meta.totalSupply(), sumBal, "INV-EB-02: totalSupply != sum(balances)");

        // INV-EB-03 & 04: Zero orphaned CoreVault shares on inactive slots + active solvency + CoreVault invariants
        for (uint8 i = 0; i < 4; ++i) {
            uint256 bal = IERC20(vaults[i]).balanceOf(address(meta));
            if (i == idx) {
                assertGe(bal, meta.accountedCoreShares(), "INV-EB-04: physical CoreVault balance < accountedCoreShares");
            } else {
                assertEq(bal, 0, "INV-EB-03: orphaned CoreVault shares on inactive slot");
            }

            ICoreVault cv = ICoreVault(vaults[i]);
            PositionState memory pos = cv.getPositionState();
            AeroStreamState memory st = cv.getAeroStreamState();
            assertGe(cv.balanceOf(DEAD), uint256(pos.deadLiquidity) * 1e9, "INV-EB-06a: CoreVault dead floor");
            assertEq(cv.pendingAero(DEAD), 0, "INV-EB-06b: CoreVault 0xdead accrued AERO");
            assertGe(st.accountedAeroBal, st.unstreamedAero, "INV-EB-06c: CoreVault stream solvency");
            assertGe(
                IERC20(BaseAddresses.AERO).balanceOf(vaults[i]),
                uint256(st.accountedAeroBal),
                "INV-EB-06d: CoreVault AERO balance < accountedAeroBal"
            );
        }

        // INV-EB-05: Profit-lock solvency & unlockedCoreShares >= 1 whenever accounted > 1
        uint256 acct = meta.accountedCoreShares();
        uint256 locked = meta.lockedProfitCoreShares();
        uint256 unlocked = meta.unlockedCoreShares();
        assertLe(locked, acct, "INV-EB-05a: lockedProfitCoreShares > accountedCoreShares");
        assertEq(unlocked + locked, acct, "INV-EB-05b: unlocked + locked != accountedCoreShares");
        if (acct > 1) {
            assertGe(unlocked, 1, "INV-EB-05c: unlockedCoreShares hit 0!");
        }
        assertEq(meta.activeSupply() + meta.DEAD_SHARES(), meta.totalSupply(), "INV-EB-07: activeSupply mismatch");

        // INV-EB-08: EWMA48 ETH/BTC variance always clamped inside [225, 40_000] & views never revert
        (uint64 ebVar,,) = meta.ethBtcVolState();
        assertGe(ebVar, 225, "INV-EB-08a: ethBtcVar below floor");
        assertLe(ebVar, 40_000, "INV-EB-08b: ethBtcVar above ceiling");
        meta.totalValueUsdX18();
        meta.quoteBestRotation();
        meta.getMetaVaultSnapshot(handler.actorAt(1));
    }
}
