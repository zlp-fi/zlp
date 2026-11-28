// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IAggregatorV3} from "../src/interfaces/IExternalInfra.sol";
import {BaseAddresses} from "../src/BaseAddresses.sol";
import {ICoreVault, IAutoCompoundVault} from "../src/interfaces/IAeroALM.sol";
import {CoreVaultDeployer, AutoVaultDeployer} from "../src/Deployers.sol";
import {VaultFactory} from "../src/VaultFactory.sol";
import {VaultRouter} from "../src/VaultRouter.sol";

/// @notice Regression suite verifying v2.1 closes H-1(v2) gas-griefing, M-5 preDepositHarvestGuard gas-starvation,
///         and M-1 multi-call locked-deposit split bypass.
contract V2GasGriefPoC is Test {
    VaultFactory internal factory;
    VaultRouter internal router;
    address internal core;
    address internal autoV;

    address internal alice = makeAddr("alice");
    address internal attacker = makeAddr("griefer");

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

        (core, autoV) = factory.createVault(
            BaseAddresses.POOL_WETH_USDC_CL100,
            BaseAddresses.flagshipEthUsdcParams(),
            "AeroALM v2.1 ETH/USDC",
            "almV21-ETH-USDC"
        );

        deal(BaseAddresses.USDC, alice, 50_000e6);
        deal(BaseAddresses.USDC, attacker, 50_000e6);

        _advance(10, 1805);

        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(router), 1_000e6);
        router.zapInSingleToken(core, true, BaseAddresses.USDC, 1_000e6, 35, 1, alice);
        vm.stopPrank();
    }

    function _advance(uint256 blocks, uint256 secs) internal {
        uint256 nextBlock = vm.getBlockNumber() + blocks;
        uint256 nextTs = vm.getBlockTimestamp() + secs;
        vm.roll(nextBlock);
        vm.warp(nextTs);
        _refreshFeed(BaseAddresses.FEED_ETH_USD, nextTs);
        _refreshFeed(BaseAddresses.FEED_USDC_USD, nextTs);
        _refreshFeed(BaseAddresses.FEED_AERO_USD, nextTs);
        vm.mockCall(
            BaseAddresses.SEQ_UPTIME_FEED,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(0), nextTs - 7 days, nextTs, uint80(1))
        );
    }

    function _refreshFeed(address feed, uint256 nowTs) internal {
        (uint80 rid, int256 ans, uint256 started,, uint80 ansIn) = IAggregatorV3(feed).latestRoundData();
        vm.mockCall(
            feed,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(rid, ans, started, nowTs, ansIn)
        );
    }

    function test_V21_BlocksGasGriefingAcrossAllGasLimits() public {
        _advance(100, 25);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.USDC).approve(address(router), 50e6);
        router.zapInSingleToken(core, false, BaseAddresses.USDC, 50e6, 35, 1, attacker);
        vm.stopPrank();

        _advance(400, 1_820);
        ICoreVault(core).consolidateStaging();
        _advance(100, 30);

        assertEq(uint8(ICoreVault(core).getPositionState().yieldState), 0, "starts AERO_EARNING");
        uint256 dust = ICoreVault(core).balanceOf(attacker) / 20;

        bool sawSuccess = false;
        for (uint256 g = 250_000; g <= 3_500_000; g += 25_000) {
            uint256 snap = vm.snapshotState();
            vm.prank(attacker);
            (bool ok,) = core.call{gas: g}(
                abi.encodeWithSelector(ICoreVault.withdraw.selector, dust, 0, 0, attacker, false)
            );
            uint8 ys = uint8(ICoreVault(core).getPositionState().yieldState);
            // Whether call succeeded or ran out of gas, yieldState MUST NEVER flip to FEE_EARNING(1)!
            assertEq(ys, 0, "H-1(v2) regression: yieldState must NEVER flip to FEE_EARNING on active gauge");
            if (ok) sawSuccess = true;
            vm.revertToState(snap);
        }
        assertTrue(sawSuccess, "Sufficient gas withdraws succeed while keeping AERO_EARNING");
    }

    function test_V21_BlocksLowGasPreDepositHarvestBypassAndSplitDepositBypass() public {
        // 1. M-1 Split-Deposit Test: small 0.14% deposits inside lockup (>= 0.5% cumulative) MUST set hadLockedDeposit = true!
        _advance(100, 25);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.USDC).approve(address(router), 500e6);
        router.zapInSingleToken(core, false, BaseAddresses.USDC, 20e6, 35, 1, attacker);
        vm.stopPrank();
        _advance(400, 1_820);
        ICoreVault(core).consolidateStaging();
        // Now inside minStakeBlocks lockup! Split 6 tiny $1.50 deposits (each ~0.14% < 0.5%, cumulative ~0.84% >= 0.5%)
        (bool lockedNow,) = ICoreVault(core).isLockupActive();
        assertTrue(lockedNow);

        vm.startPrank(attacker);
        for (uint256 i = 0; i < 6; ++i) {
            router.zapInSingleToken(core, false, BaseAddresses.USDC, 1_500_000, 35, 1, attacker);
        }
        vm.stopPrank();
        assertTrue(ICoreVault(core).getAeroStreamState().hadLockedDeposit, "Cumulative split deposits armed stream lock");

        // 2. M-5 Gas-Starvation Test on AutoCompoundVault.deposit when harvestableAero >= $2.00 USD (v3 BTC-safe floor)
        _advance(75_000, 18_000);
        deal(BaseAddresses.AERO, autoV, 10e18); // ~$4.20 (> $2.00 PRE_DEPOSIT_HARVEST_MIN_USD_X18)
        assertGt(IAutoCompoundVault(autoV).harvestableAero(), 5e18);

        uint256 coreBal = ICoreVault(core).balanceOf(attacker);
        vm.prank(attacker);
        ICoreVault(core).approve(autoV, coreBal);

        // Sweep gas from 400k to 3.2M across the entire eth_estimateGas binary-search range:
        // NO gas limit may ever let deposit() succeed without harvesting & locking pre-existing AERO!
        bool sawDepositSuccess = false;
        for (uint256 g = 400_000; g <= 3_200_000; g += 100_000) {
            uint256 snap = vm.snapshotState();
            vm.prank(attacker);
            (bool ok,) = autoV.call{gas: g}(
                abi.encodeWithSelector(IERC4626.deposit.selector, coreBal / 2, attacker)
            );
            if (ok) {
                assertLt(
                    IAutoCompoundVault(autoV).harvestableAero(),
                    5e16,
                    "M-5 regression: deposit succeeded without harvesting pre-existing AERO"
                );
                sawDepositSuccess = true;
            }
            vm.revertToState(snap);
        }
        assertTrue(sawDepositSuccess, "Full-gas deposit harvests & mints shares cleanly");
    }
}
