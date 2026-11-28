// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {Id, IMorpho, IMorphoFlashLoanCallback, IOracle, Market, MarketParams, Position} from "../src/lending/IMorphoBlue.sol";
import {SelfRepayMathLib} from "../src/lending/SelfRepayMathLib.sol";
import {FreevertSelfRepayController} from "../src/lending/FreevertSelfRepayController.sol";

/// @dev Lightweight deterministic ERC20 for fast local stateful fuzzing.
contract SimToken is ERC20 {
    uint8 private immutable _dec;

    constructor(string memory n, string memory s, uint8 d) ERC20(n, s) {
        _dec = d;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amt) external {
        _mint(to, amt);
    }
}

contract SimCoreStub {
    function isLockupActive() external pure returns (bool, uint256) {
        return (false, 0);
    }
}

/// @dev Deterministic local MetaVault mock that tracks share appreciation and mirrors Freevert v3 interface.
contract SimMetaVault is ERC20 {
    SimToken public immutable USDC;
    SimToken public immutable WETH;
    address public immutable CBBTC;
    address public immutable ACTIVE_CORE;
    uint256 public shareUsdX18 = 1e18;
    int256 public netAprBps = 12_000; // +120%

    constructor(SimToken usdc_, SimToken weth_, address cbbtc_, address activeCore_, string memory n, string memory s)
        ERC20(n, s)
    {
        USDC = usdc_;
        WETH = weth_;
        CBBTC = cbbtc_;
        ACTIVE_CORE = activeCore_;
    }

    function activeCoreVault() external view returns (address) {
        return ACTIVE_CORE;
    }

    function setShareUsdX18(uint256 p) external {
        shareUsdX18 = p;
    }

    function setNetAprBps(int256 apr) external {
        netAprBps = apr;
    }

    function depositUsdc(uint256 usdcAmount, uint256 minOut, address receiver) external returns (uint256 shares) {
        USDC.transferFrom(msg.sender, address(this), usdcAmount);
        // 1e6 USDC = $1e18
        shares = Math.mulDiv(usdcAmount * 1e12, 1e18, shareUsdX18);
        require(shares >= minOut, "SLIP");
        _mint(receiver, shares);
    }

    function withdrawUsdc(uint256 shares, uint256 minOut, address receiver) external returns (uint256 out) {
        _burn(msg.sender, shares);
        // Simulate 15 bps real DEX exit slippage
        out = Math.mulDiv(shares, shareUsdX18 * 9985, 1e18 * 1e12 * 10_000);
        require(out >= minOut, "SLIP");
        USDC.mint(receiver, out);
    }

    function depositWeth(uint256 wethAmount, uint256 minOut, address receiver) external returns (uint256 shares) {
        WETH.transferFrom(msg.sender, address(this), wethAmount);
        // Assume $2,500/ETH
        shares = Math.mulDiv(wethAmount * 2500, 1e18, shareUsdX18);
        require(shares >= minOut, "SLIP");
        _mint(receiver, shares);
    }

    function withdrawWeth(uint256 shares, uint256 minOut, address receiver) external returns (uint256 out) {
        _burn(msg.sender, shares);
        out = Math.mulDiv(shares, shareUsdX18 * 9985, 2500 * 1e18 * 10_000);
        require(out >= minOut, "SLIP");
        WETH.mint(receiver, out);
    }

    function quoteBestRotation() external view returns (bool, uint8, int256, int256, string memory) {
        return (false, 0, netAprBps, netAprBps, "OK");
    }
}

/// @dev Deterministic Oracle mirroring `FreevertMetaOracle` API (`price()`, `prices()`, `navPerShareUsdX18()`, `META_VAULT`, `LOAN_TOKEN`).
contract SimMetaOracle is IOracle {
    address public immutable META_VAULT;
    address public immutable LOAN_TOKEN;
    uint256 public immutable LOAN_PRICE_USD_X18;
    uint8 public immutable LOAN_DECIMALS;

    constructor(address meta_, address loan_, uint256 loanPriceUsdX18_, uint8 loanDec_) {
        META_VAULT = meta_;
        LOAN_TOKEN = loan_;
        LOAN_PRICE_USD_X18 = loanPriceUsdX18_;
        LOAN_DECIMALS = loanDec_;
    }

    function navPerShareUsdX18() external view returns (uint256 consUsdX18, uint256 rawUsdX18) {
        rawUsdX18 = SimMetaVault(META_VAULT).shareUsdX18();
        consUsdX18 = Math.mulDiv(rawUsdX18, 9900, 10_000);
    }

    function prices() public view returns (uint256 consPrice, uint256 rawPrice) {
        uint256 rawUsdX18 = SimMetaVault(META_VAULT).shareUsdX18();
        uint256 consUsdX18 = Math.mulDiv(rawUsdX18, 9900, 10_000);
        uint256 scale = 10 ** uint256(18 + LOAN_DECIMALS);
        consPrice = Math.mulDiv(consUsdX18, scale, LOAN_PRICE_USD_X18);
        rawPrice = Math.mulDiv(rawUsdX18, scale, LOAN_PRICE_USD_X18);
    }

    function price() external view override returns (uint256) {
        (uint256 c,) = prices();
        return c;
    }
}

/// @dev Minimal faithful Morpho Blue simulator for fast 1000-step stateful fuzzing without RPC latency.
contract SimMorpho {
    uint256 internal constant VIRTUAL_SHARES = 1e6;
    uint256 internal constant VIRTUAL_ASSETS = 1;

    mapping(address => mapping(address => bool)) public isAuthorized;
    mapping(Id => Market) public markets;
    mapping(Id => mapping(address => Position)) public positions;

    function isIrmEnabled(address) external pure returns (bool) {
        return true;
    }

    function isLltvEnabled(uint256) external pure returns (bool) {
        return true;
    }

    function setAuthorization(address authorized, bool newIsAuthorized) external {
        isAuthorized[msg.sender][authorized] = newIsAuthorized;
    }

    function accrueInterest(MarketParams memory) external {}

    function position(Id id, address user) external view returns (Position memory) {
        return positions[id][user];
    }

    function market(Id id) external view returns (Market memory) {
        return markets[id];
    }

    function supplyLiquidity(Id id, MarketParams memory mp, uint256 amt) external {
        IERC20(mp.loanToken).transferFrom(msg.sender, address(this), amt);
        markets[id].totalSupplyAssets += uint128(amt);
        markets[id].totalSupplyShares += uint128(amt * VIRTUAL_SHARES);
    }

    function supplyCollateral(MarketParams memory mp, uint256 assets, address onBehalf, bytes memory) external {
        Id id = Id.wrap(keccak256(abi.encode(mp)));
        IERC20(mp.collateralToken).transferFrom(msg.sender, address(this), assets);
        positions[id][onBehalf].collateral += uint128(assets);
    }

    function withdrawCollateral(MarketParams memory mp, uint256 assets, address onBehalf, address receiver) external {
        require(msg.sender == onBehalf || isAuthorized[onBehalf][msg.sender], "UNAUTH");
        Id id = Id.wrap(keccak256(abi.encode(mp)));
        positions[id][onBehalf].collateral -= uint128(assets);
        _requireHealthy(id, mp, onBehalf);
        IERC20(mp.collateralToken).transfer(receiver, assets);
    }

    function borrow(MarketParams memory mp, uint256 assets, uint256, address onBehalf, address receiver)
        external
        returns (uint256, uint256)
    {
        require(msg.sender == onBehalf || isAuthorized[onBehalf][msg.sender], "UNAUTH");
        Id id = Id.wrap(keccak256(abi.encode(mp)));
        Market storage m = markets[id];
        uint256 shares = Math.mulDiv(
            assets, uint256(m.totalBorrowShares) + VIRTUAL_SHARES, uint256(m.totalBorrowAssets) + VIRTUAL_ASSETS, Math.Rounding.Ceil
        );
        m.totalBorrowAssets += uint128(assets);
        m.totalBorrowShares += uint128(shares);
        positions[id][onBehalf].borrowShares += uint128(shares);
        _requireHealthy(id, mp, onBehalf);
        IERC20(mp.loanToken).transfer(receiver, assets);
        return (assets, shares);
    }

    function repay(MarketParams memory mp, uint256 assets, uint256 shares, address onBehalf, bytes memory)
        external
        returns (uint256, uint256)
    {
        Id id = Id.wrap(keccak256(abi.encode(mp)));
        Market storage m = markets[id];
        if (assets > 0) {
            shares = Math.mulDiv(
                assets, uint256(m.totalBorrowShares) + VIRTUAL_SHARES, uint256(m.totalBorrowAssets) + VIRTUAL_ASSETS, Math.Rounding.Floor
            );
        } else {
            assets = Math.mulDiv(
                shares, uint256(m.totalBorrowAssets) + VIRTUAL_ASSETS, uint256(m.totalBorrowShares) + VIRTUAL_SHARES, Math.Rounding.Ceil
            );
        }
        if (shares > positions[id][onBehalf].borrowShares) shares = positions[id][onBehalf].borrowShares;
        positions[id][onBehalf].borrowShares -= uint128(shares);
        m.totalBorrowShares -= uint128(shares);
        m.totalBorrowAssets = m.totalBorrowAssets > assets ? m.totalBorrowAssets - uint128(assets) : 0;
        IERC20(mp.loanToken).transferFrom(msg.sender, address(this), assets);
        return (assets, shares);
    }

    function flashLoan(address token, uint256 assets, bytes calldata data) external {
        IERC20(token).transfer(msg.sender, assets);
        IMorphoFlashLoanCallback(msg.sender).onMorphoFlashLoan(assets, data);
        IERC20(token).transferFrom(msg.sender, address(this), assets);
    }

    function _requireHealthy(Id id, MarketParams memory mp, address user) internal view {
        Position memory p = positions[id][user];
        if (p.borrowShares == 0) return;
        Market memory m = markets[id];
        uint256 debt = Math.mulDiv(
            p.borrowShares, uint256(m.totalBorrowAssets) + VIRTUAL_ASSETS, uint256(m.totalBorrowShares) + VIRTUAL_SHARES, Math.Rounding.Ceil
        );
        uint256 colVal = Math.mulDiv(p.collateral, IOracle(mp.oracle).price(), 1e36);
        uint256 maxBorrow = Math.mulDiv(colVal, mp.lltv, 1e18);
        require(debt <= maxBorrow, "UNHEALTHY");
    }
}

contract SelfRepayHandler is Test {
    SimToken public usdc;
    SimToken public weth;
    SimMetaVault public usdcMeta;
    SimMetaVault public ethBtcMeta;
    SimMorpho public morpho;
    FreevertSelfRepayController public ctrl;

    Id public mUsdc;
    Id public mEbWeth;
    address[] public actors;
    mapping(address => uint256) public lastCumulativeRepaid;

    constructor(
        SimToken usdc_,
        SimToken weth_,
        SimMetaVault usdcMeta_,
        SimMetaVault ethBtcMeta_,
        SimMorpho morpho_,
        FreevertSelfRepayController ctrl_
    ) {
        usdc = usdc_;
        weth = weth_;
        usdcMeta = usdcMeta_;
        ethBtcMeta = ethBtcMeta_;
        morpho = morpho_;
        ctrl = ctrl_;
        mUsdc = ctrl.MARKET_ID_USDC_META();
        mEbWeth = ctrl.MARKET_ID_ETHBTC_WETH();

        actors.push(address(0xA11CE));
        actors.push(address(0xB0B));
        actors.push(address(0xCA5E));
        for (uint256 i = 0; i < actors.length; i++) {
            vm.prank(actors[i]);
            morpho.setAuthorization(address(ctrl), true);
        }
    }

    function actOpenLoan(uint256 actorSeed, uint256 depAmt, uint256 ltvPct, bool principalProtected) external {
        address a = actors[actorSeed % actors.length];
        depAmt = bound(depAmt, 500e6, 50_000e6);
        ltvPct = bound(ltvPct, 10, 55);
        uint256 borAmt = (depAmt * ltvPct) / 100;

        usdc.mint(a, depAmt);
        vm.startPrank(a);
        usdc.approve(address(ctrl), depAmt);
        SelfRepayMathLib.UserConfigInput memory cfg = SelfRepayMathLib.UserConfigInput({
            mode: principalProtected
                ? SelfRepayMathLib.RepayMode.PRINCIPAL_PROTECTED
                : SelfRepayMathLib.RepayMode.TURBO_YIELD_SWEEP,
            allowNegativeNetSweep: false,
            maxWeeklyTrimBps: 250,
            preLiqTriggerLtvBps: 6800,
            preLiqTargetLtvBps: 6000,
            preLiqBonusBps: 75,
            maxRepaySlippageBps: 150,
            minRepayInterval: 3_600,
            principalFloorLoanAssets: 0
        });
        try ctrl.openSelfRepayingLoan(mUsdc, address(usdc), depAmt, borAmt, 1, cfg) {} catch {}
        vm.stopPrank();
    }

    function actLoop(uint256 actorSeed, uint256 equity) external {
        address a = actors[actorSeed % actors.length];
        equity = bound(equity, 1_000e6, 20_000e6);
        uint256 flash = equity / 2; // 1.5x loop
        usdc.mint(a, equity);
        vm.startPrank(a);
        usdc.approve(address(ctrl), equity);
        SelfRepayMathLib.UserConfigInput memory cfg = SelfRepayMathLib.UserConfigInput({
            mode: SelfRepayMathLib.RepayMode.TURBO_YIELD_SWEEP,
            allowNegativeNetSweep: false,
            maxWeeklyTrimBps: 250,
            preLiqTriggerLtvBps: 6800,
            preLiqTargetLtvBps: 6000,
            preLiqBonusBps: 75,
            maxRepaySlippageBps: 150,
            minRepayInterval: 3_600,
            principalFloorLoanAssets: 0
        });
        try ctrl.openLeveragedLoop(mUsdc, equity, flash, 1, cfg) {} catch {}
        vm.stopPrank();
    }

    function actAdvanceAndPriceMove(uint256 dt, uint256 newPricePct) external {
        dt = bound(dt, 1 hours, 10 days);
        vm.warp(block.timestamp + dt);
        uint256 cur = usdcMeta.shareUsdX18();
        newPricePct = bound(newPricePct, 75, 130);
        uint256 next = Math.mulDiv(cur, newPricePct, 100);
        next = bound(next, 0.40e18, 5.00e18);
        usdcMeta.setShareUsdX18(next);
    }

    function actRepayYield(uint256 actorSeed) external {
        address a = actors[actorSeed % actors.length];
        try ctrl.repayFromYield(mUsdc, a, 0) {
            uint256 cum = ctrl.getUserConfig(mUsdc, a).cumulativeDebtRepaid;
            assertGe(cum, lastCumulativeRepaid[a], "cumulativeDebtRepaid must be monotonic");
            lastCumulativeRepaid[a] = cum;
        } catch {}
    }

    function actSoftPreLiq(uint256 actorSeed) external {
        address a = actors[actorSeed % actors.length];
        try ctrl.softPreLiquidate(mUsdc, a, 0) {} catch {}
    }

    function actFlashClose(uint256 actorSeed, bool full) external {
        address a = actors[actorSeed % actors.length];
        Position memory pos = morpho.position(mUsdc, a);
        if (pos.borrowShares == 0) return;
        uint256 shares = full ? 0 : pos.borrowShares / 2;
        vm.prank(a);
        try ctrl.flashCloseLoan(mUsdc, shares, 0, full, 0) {} catch {}
    }
}

/// @title FreevertSelfRepayInvariantsTest
/// @notice Stateful invariant tests ensuring zero stranded tokens, monotonic debt repayment, and LTV discipline.
contract FreevertSelfRepayInvariantsTest is StdInvariant, Test {
    SimToken internal usdc;
    SimToken internal weth;
    SimToken internal cbbtc;
    SimMetaVault internal usdcMeta;
    SimMetaVault internal ethBtcMeta;
    SimMorpho internal morpho;
    FreevertSelfRepayController internal ctrl;
    SelfRepayHandler internal handler;

    function setUp() public {
        usdc = new SimToken("USDC", "USDC", 6);
        weth = new SimToken("WETH", "WETH", 18);
        cbbtc = new SimToken("cbBTC", "cbBTC", 8);
        SimCoreStub coreStub = new SimCoreStub();
        usdcMeta = new SimMetaVault(usdc, weth, address(cbbtc), address(coreStub), "fvMETA-USDC", "fvMETA-USDC");
        ethBtcMeta = new SimMetaVault(usdc, weth, address(cbbtc), address(coreStub), "fvMETA-ETHBTC", "fvMETA-ETHBTC");
        morpho = new SimMorpho();

        SimMetaOracle o1 = new SimMetaOracle(address(usdcMeta), address(usdc), 1e18, 6);
        SimMetaOracle o2 = new SimMetaOracle(address(ethBtcMeta), address(usdc), 1e18, 6);
        SimMetaOracle o3 = new SimMetaOracle(address(ethBtcMeta), address(weth), 2500e18, 18);

        ctrl = new FreevertSelfRepayController(
            address(morpho),
            address(usdc),
            address(weth),
            address(usdcMeta),
            address(ethBtcMeta),
            address(0x1111),
            address(o1),
            address(o2),
            address(o3),
            770_000_000_000_000_000,
            770_000_000_000_000_000,
            860_000_000_000_000_000
        );

        // Seed Morpho lending liquidity
        usdc.mint(address(this), 50_000_000e6);
        usdc.approve(address(morpho), 50_000_000e6);
        morpho.supplyLiquidity(ctrl.MARKET_ID_USDC_META(), ctrl.marketParamsOf(ctrl.MARKET_ID_USDC_META()), 50_000_000e6);

        handler = new SelfRepayHandler(usdc, weth, usdcMeta, ethBtcMeta, morpho, ctrl);
        targetContract(address(handler));
    }

    function invariant_ControllerHoldsZeroStrandedTokens() public view {
        assertEq(usdc.balanceOf(address(ctrl)), 0, "controller must never hold stranded USDC");
        assertEq(weth.balanceOf(address(ctrl)), 0, "controller must never hold stranded WETH");
        assertEq(cbbtc.balanceOf(address(ctrl)), 0, "controller must never hold stranded cbBTC");
        assertEq(usdcMeta.balanceOf(address(ctrl)), 0, "controller must never hold stranded fvMETA-USDC");
        assertEq(ethBtcMeta.balanceOf(address(ctrl)), 0, "controller must never hold stranded fvMETA-ETHBTC");
    }

    function invariant_UserConfigsAlwaysRespectSafetyCaps() public view {
        Id mId = ctrl.MARKET_ID_USDC_META();
        address[3] memory actors = [address(0xA11CE), address(0xB0B), address(0xCA5E)];
        for (uint256 i = 0; i < 3; i++) {
            SelfRepayMathLib.UserLoanState memory st = ctrl.getUserConfig(mId, actors[i]);
            assertLe(st.preLiqBonusBps, 200, "bonus cap <= 2%");
            assertLe(st.maxWeeklyTrimBps, 500, "weekly trim cap <= 5%");
            if (st.preLiqTriggerLtvBps > 0) {
                assertLe(st.preLiqTriggerLtvBps, 7300, "trigger <= LLTV - 4%");
                assertGe(st.preLiqTriggerLtvBps, st.preLiqTargetLtvBps + 300, "gap >= 3%");
            }
        }
    }
}
