// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Id, IMorpho, Market, MarketParams, Position} from "../src/lending/IMorphoBlue.sol";
import {FreevertSelfRepayController} from "../src/lending/FreevertSelfRepayController.sol";
import {SelfRepayMathLib} from "../src/lending/SelfRepayMathLib.sol";

interface IUsdcMetaV4 {
    function depositUsdc(uint256 usdcAmount, uint256 minMetaSharesOut, address receiver) external returns (uint256);
    function withdrawUsdc(uint256 metaShares, uint256 minUsdcOut, address receiver) external returns (uint256);
    function bunkerUsdc() external view returns (uint256);
    function activeIndex() external view returns (uint8);
    function totalSupply() external view returns (uint256);
    function balanceOf(address) external view returns (uint256);
}

contract SelfRepayLiveMainnetForkTest is Test {
    address constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant ZLP_USDC = 0x7AFB6443859Db39E42139657B30846089097016b;
    address constant CONTROLLER = 0x3f81DdE24c32631AF6b494DF0681C27A2EF615c6;
    bytes32 constant MKT_ID_BYTES = 0xb0fb6f2124ed3c0ce94a698b1efaeffd01a27770965f279be0b85c2000717acf;

    address user = makeAddr("liveDemoUser");
    address keeper = makeAddr("gcpKeeper");

    function setUp() public {
        vm.createSelectFork("https://base-rpc.publicnode.com");
    }

    function test_LiveBase_Supply600_PledgeShares_Borrow495_Payoff_Reclaim100Pct() public {
        Id mId = Id.wrap(MKT_ID_BYTES);
        MarketParams memory mp = IMorpho(MORPHO).idToMarketParams(mId);
        assertEq(mp.loanToken, USDC, "loanToken must be USDC");
        assertEq(mp.collateralToken, ZLP_USDC, "collateralToken must be zlpUSDC");

        // Give user $5,000 USDC to mint zlpUSDC shares + $650 USDC to supply Morpho & test manual repay
        deal(USDC, user, 5_650e6);

        vm.startPrank(user);
        // 0. Mint ~5,000 zlpUSDC shares cleanly (mirrors user's existing wallet zlpUSDC)
        IERC20(USDC).approve(ZLP_USDC, 5_000e6);
        uint256 sharesMinted = IUsdcMetaV4(ZLP_USDC).depositUsdc(5_000e6, 1, user);
        assertGt(sharesMinted, 0, "minted zlpUSDC shares");

        // 1. Supply $600 USDC to Morpho Blue market (exact Lend & Earn UI flow)
        IERC20(USDC).approve(MORPHO, 600e6);
        (uint256 supAssets, uint256 supShares) = IMorpho(MORPHO).supply(mp, 600e6, 0, user, "");
        assertEq(supAssets, 600e6, "supplied 600 USDC");
        assertGt(supShares, 0, "received supplyShares");

        // 2. Authorize FreevertSelfRepayController on Morpho Blue
        IMorpho(MORPHO).setAuthorization(CONTROLLER, true);
        assertTrue(IMorpho(MORPHO).isAuthorized(user, CONTROLLER));

        // 3. Pledge existing zlpUSDC shares + Borrow $495 USDC in Principal-Protected mode (100 bps slip)
        SelfRepayMathLib.UserConfigInput memory cfg = SelfRepayMathLib.UserConfigInput({
            mode: SelfRepayMathLib.RepayMode.PRINCIPAL_PROTECTED,
            allowNegativeNetSweep: false,
            maxWeeklyTrimBps: 0,
            preLiqTriggerLtvBps: 6800,
            preLiqTargetLtvBps: 6000,
            preLiqBonusBps: 75,
            maxRepaySlippageBps: 100,
            minRepayInterval: 86400,
            principalFloorLoanAssets: 0
        });
        IERC20(ZLP_USDC).approve(CONTROLLER, sharesMinted);
        uint256 usdcBeforeBorrow = IERC20(USDC).balanceOf(user);
        uint256 colSupplied = FreevertSelfRepayController(CONTROLLER).openSelfRepayingLoan(
            mId, ZLP_USDC, sharesMinted, 495e6, sharesMinted, cfg
        );
        assertEq(colSupplied, sharesMinted, "exact zlpUSDC shares pledged");
        assertEq(IERC20(USDC).balanceOf(user) - usdcBeforeBorrow, 495e6, "received $495 real USDC");
        vm.stopPrank();

        // 4. Verify healthy live PositionView (LTV ~10%, utilization 82.5% -> low borrow rate!)
        SelfRepayMathLib.PositionView memory pv =
            FreevertSelfRepayController(CONTROLLER).getPositionView(mId, user);
        assertApproxEqAbs(pv.ltvBps, 1000, 30, "LTV should be ~10.0%");
        assertLt(pv.borrowAprBps, 600, "borrow APR stays clean < 6% at 82.5% util");
        console2.log("Opened Loan -> LTV bps:", pv.ltvBps, "Borrow APR bps:", pv.borrowAprBps);

        // 5. Simulate 1 day passing -> Test tight MEV-guarded Flash-Close on a sub-branch,
        //    AND test Disarm + Revoke Auth + Manual Repay (100% share burn) + Reclaim 100% Collateral + Reclaim 100% Lender Supply!
        vm.warp(block.timestamp + 2 hours); // keep Chainlink feeds fresh (<24h)!

        // Branch A: Test Flash-Close (0 outside cash, returns remaining zlpUSDC + surplus)
        uint256 snap = vm.snapshotState();
        vm.startPrank(user);
        (uint256 fcRepaid, uint256 fcTrimmed, uint256 fcRemCol, uint256 fcSurplus) =
            FreevertSelfRepayController(CONTROLLER).flashCloseLoan(mId, 0, 0, true, 0);
        assertGe(fcRepaid, 495e6, "flash-closed full debt");
        assertGt(fcTrimmed, 0, "trimmed collateral to repay");
        assertGt(fcRemCol, sharesMinted * 88 / 100, "returned ~90% remaining zlpUSDC collateral");
        assertEq(IMorpho(MORPHO).position(mId, user).borrowShares, 0, "zero debt after flash-close");
        assertEq(IMorpho(MORPHO).position(mId, user).collateral, 0, "zero stranded collateral");
        // Lender withdraws 100% of supplyShares -> gets >= $600 + interest with ZERO dust!
        (uint256 wAssets,) = IMorpho(MORPHO).withdraw(mp, 0, supShares, user, user);
        assertGe(wAssets, 600e6, "lender reclaimed >= $600 + interest");
        assertEq(IMorpho(MORPHO).position(mId, user).supplyShares, 0, "zero lender dust shares");
        console2.log("Branch A Flash-Close OK -> repaid:", fcRepaid, "surplus:", fcSurplus);
        console2.log("Branch A Lender Out:", wAssets);
        vm.stopPrank();
        vm.revertToState(snap);

        // Branch B: Test Unconditional Disarm + Revoke Auth + Sovereign Manual Repay (100% share burn)
        //           + Reclaim 100% zlpUSDC Collateral + Reclaim 100% Lender Supply!
        vm.startPrank(user);
        SelfRepayMathLib.UserConfigInput memory disarmCfg = SelfRepayMathLib.UserConfigInput({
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
        FreevertSelfRepayController(CONTROLLER).configurePosition(mId, disarmCfg);
        IMorpho(MORPHO).setAuthorization(CONTROLLER, false);
        assertFalse(IMorpho(MORPHO).isAuthorized(user, CONTROLLER), "auth revoked");

        // Manual 100% debt repay via Morpho Blue directly (exact UI Manual Repay MAX flow!)
        Position memory pos = IMorpho(MORPHO).position(mId, user);
        IERC20(USDC).approve(MORPHO, 505e6); // 100.5%+ buffer
        (uint256 manRepaid,) = IMorpho(MORPHO).repay(mp, 0, pos.borrowShares, user, "");
        assertGe(manRepaid, 495e6, "manual repaid full debt");
        assertEq(IMorpho(MORPHO).position(mId, user).borrowShares, 0, "zero debt after manual repay");

        // Reclaim 100% zlpUSDC collateral directly via Morpho Blue (`Reclaim 100% Collateral` button!)
        uint256 colBalBefore = IERC20(ZLP_USDC).balanceOf(user);
        IMorpho(MORPHO).withdrawCollateral(mp, pos.collateral, user, user);
        assertEq(IERC20(ZLP_USDC).balanceOf(user) - colBalBefore, sharesMinted, "reclaimed 100.000% zlpUSDC");
        assertEq(IMorpho(MORPHO).position(mId, user).collateral, 0, "zero collateral left in Morpho");

        // Reclaim 100% Lender Supply (`Withdraw 100% USDC (+ Interest)` button!)
        (uint256 lendOut,) = IMorpho(MORPHO).withdraw(mp, 0, supShares, user, user);
        assertGe(lendOut, 600e6, "lender reclaimed 100% principal + interest");
        assertEq(IMorpho(MORPHO).position(mId, user).supplyShares, 0, "zero supplyShares left");

        // Even redeem zlpUSDC shares back to native USDC cleanly (0% slippage in Cash Shelter!)
        uint256 cashOut = IUsdcMetaV4(ZLP_USDC).withdrawUsdc(sharesMinted, 4_999e6, user);
        assertGe(cashOut, 4_999e6, "redeemed zlpUSDC back to native USDC cleanly");
        console2.log("Branch B Sovereign Reclaim OK -> manRepaid:", manRepaid, "lendOut:", lendOut);
        console2.log("Branch B Cash Out:", cashOut);
        vm.stopPrank();
    }
}
