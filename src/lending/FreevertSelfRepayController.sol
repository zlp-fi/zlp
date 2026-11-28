// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {
    Id,
    IMorpho,
    IMorphoFlashLoanCallback,
    Market,
    MarketParams,
    MorphoBaseAddresses,
    Position
} from "./IMorphoBlue.sol";
import {FreevertMetaOracle} from "./FreevertMetaOracle.sol";
import {SelfRepayMathLib} from "./SelfRepayMathLib.sol";

interface IFreevertMetaVault {
    function CBBTC() external view returns (address);
    function activeCoreVault() external view returns (address);
    function depositUsdc(uint256 usdcAmount, uint256 minMetaSharesOut, address receiver)
        external
        returns (uint256 metaSharesOut);
    function depositWeth(uint256 wethAmount, uint256 minMetaSharesOut, address receiver)
        external
        returns (uint256 metaSharesOut);
    function withdrawUsdc(uint256 metaShares, uint256 minUsdcOut, address receiver)
        external
        returns (uint256 usdcOut);
    function withdrawWeth(uint256 metaShares, uint256 minWethOut, address receiver)
        external
        returns (uint256 wethOut);
    function quoteBestRotation()
        external
        view
        returns (
            bool shouldRotate,
            uint8 bestTargetIndex,
            int256 currentNetAprBps,
            int256 bestNetAprBps,
            string memory reason
        );
}

/// @title FreevertSelfRepayController
/// @notice 100% Immutable, Ownerless, Non-Custodial Morpho Blue Self-Repaying Loan, Soft Pre-Liquidation,
///         1-Click Yield Loop, and 1-Click Flash-Close Controller for Freevert v3 / v4 (`fvMETA-USDC` & `fvMETA-ETHBTC`).
/// @dev Collateral and debt ALWAYS remain directly in the user's sovereign Morpho Blue position.
///      Users opt in via standard `IMorpho.setAuthorization(address(this), true)` and configure personal rules.
///      Uses Morpho Blue's 0%-fee `flashLoan` with EIP-1153 transient callback authentication for atomic execution.
contract FreevertSelfRepayController is IMorphoFlashLoanCallback {
    using SafeERC20 for IERC20;

    enum FlashOp {
        LEVERAGED_LOOP,
        REPAY_FROM_YIELD,
        SOFT_PRE_LIQUIDATE,
        FLASH_CLOSE
    }

    /*//////////////////////////////////////////////////////////////
                                CONSTANTS
    //////////////////////////////////////////////////////////////*/

    uint256 internal constant BPS = 10_000;
    uint256 internal constant ORACLE_PRICE_SCALE = 1e36;
    uint256 internal constant INITIAL_LTV_BUFFER_BPS = 700; // Max initial borrow LTV = LLTV - 7%
    uint256 internal constant MIN_SLIPPAGE_BPS = 50;
    uint256 internal constant DEFAULT_CLOSE_SLIPPAGE_BPS = 150;

    bytes32 private constant REENTRANCY_SLOT =
        0x5f3c8e7a2b1d9f0c4a6e8d2b1f3a5c7e9d0b2a4f6c8e0a2d4b6f8a0c2e4d6a01;
    bytes32 private constant CALLBACK_HASH_SLOT =
        0x5f3c8e7a2b1d9f0c4a6e8d2b1f3a5c7e9d0b2a4f6c8e0a2d4b6f8a0c2e4d6a02;
    bytes32 private constant LAST_ACTUAL_REPAID_SLOT =
        0x5f3c8e7a2b1d9f0c4a6e8d2b1f3a5c7e9d0b2a4f6c8e0a2d4b6f8a0c2e4d6a03;

    /*//////////////////////////////////////////////////////////////
                                IMMUTABLES
    //////////////////////////////////////////////////////////////*/

    IMorpho public immutable MORPHO;
    address public immutable USDC;
    address public immutable WETH;
    address public immutable CBBTC;
    address public immutable USDC_META;
    address public immutable ETHBTC_META;
    address public immutable IRM;

    address public immutable ORACLE_USDC_META;
    address public immutable ORACLE_ETHBTC_USDC;
    address public immutable ORACLE_ETHBTC_WETH;

    uint256 public immutable LLTV_USDC_META;
    uint256 public immutable LLTV_ETHBTC_USDC;
    uint256 public immutable LLTV_ETHBTC_WETH;

    Id public immutable MARKET_ID_USDC_META;
    Id public immutable MARKET_ID_ETHBTC_USDC;
    Id public immutable MARKET_ID_ETHBTC_WETH;

    /*//////////////////////////////////////////////////////////////
                                STORAGE
    //////////////////////////////////////////////////////////////*/

    mapping(Id => mapping(address => SelfRepayMathLib.UserLoanState)) internal _userState;

    /*//////////////////////////////////////////////////////////////
                            EVENTS & ERRORS
    //////////////////////////////////////////////////////////////*/

    event LoanConfigured(
        Id indexed marketId, address indexed user, SelfRepayMathLib.RepayMode mode, uint16 preLiqTriggerLtvBps
    );
    event SelfRepayingLoanOpened(
        Id indexed marketId,
        address indexed user,
        address depositToken,
        uint256 depositAmount,
        uint256 collateralShares,
        uint256 borrowedAmount
    );
    event LeveragedLoopOpened(
        Id indexed marketId,
        address indexed user,
        uint256 userDepositAmount,
        uint256 flashBorrowAmount,
        uint256 totalCollateralShares
    );
    event YieldRepaid(
        Id indexed marketId,
        address indexed user,
        address indexed caller,
        uint256 sharesTrimmed,
        uint256 debtRepaid,
        uint256 userSurplus
    );
    event SoftPreLiquidated(
        Id indexed marketId,
        address indexed user,
        address indexed caller,
        uint256 sharesTrimmed,
        uint256 debtRepaid,
        uint256 callerBonus,
        uint256 userSurplus
    );
    event LoanFlashClosed(
        Id indexed marketId,
        address indexed user,
        uint256 sharesTrimmed,
        uint256 debtRepaid,
        uint256 remainingCollateralReturned,
        uint256 loanSurplusReturned
    );

    error InvalidConfiguration();
    error UnsupportedMarket(Id marketId);
    error UnsupportedDepositToken(address token);
    error ReentrancyLocked();
    error UnauthorizedCallback();
    error NotAuthorizedOnMorpho(address user);
    error ZeroAmount();
    error InitialLtvTooHigh(uint256 ltvBps, uint256 maxLtvBps);
    error ExceedsMaxSharesToTrim(uint256 requiredShares, uint256 maxSharesToTrim);
    error RepayNotEligible(bytes32 reason);
    error SoftPreLiqNotEligible(bytes32 reason);
    error InsufficientLoanOutput(uint256 received, uint256 required);
    error InsufficientSurplus(uint256 actual, uint256 minRequired);

    /*//////////////////////////////////////////////////////////////
                                MODIFIERS
    //////////////////////////////////////////////////////////////*/

    modifier nonReentrant() {
        bool locked;
        assembly {
            locked := tload(REENTRANCY_SLOT)
        }
        if (locked) revert ReentrancyLocked();
        assembly {
            tstore(REENTRANCY_SLOT, 1)
        }
        _;
        assembly {
            tstore(REENTRANCY_SLOT, 0)
        }
    }

    /*//////////////////////////////////////////////////////////////
                               CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    constructor(
        address morpho_,
        address usdc_,
        address weth_,
        address usdcMeta_,
        address ethBtcMeta_,
        address irm_,
        address oracleUsdcMeta_,
        address oracleEthBtcUsdc_,
        address oracleEthBtcWeth_,
        uint256 lltvUsdcMeta_,
        uint256 lltvEthBtcUsdc_,
        uint256 lltvEthBtcWeth_
    ) {
        if (
            morpho_ == address(0) || usdc_ == address(0) || weth_ == address(0) || usdcMeta_ == address(0)
                || ethBtcMeta_ == address(0) || irm_ == address(0) || oracleUsdcMeta_ == address(0)
                || oracleEthBtcUsdc_ == address(0) || oracleEthBtcWeth_ == address(0)
        ) {
            revert InvalidConfiguration();
        }
        if (
            !IMorpho(morpho_).isIrmEnabled(irm_) || !IMorpho(morpho_).isLltvEnabled(lltvUsdcMeta_)
                || !IMorpho(morpho_).isLltvEnabled(lltvEthBtcUsdc_) || !IMorpho(morpho_).isLltvEnabled(lltvEthBtcWeth_)
        ) {
            revert InvalidConfiguration();
        }
        if (
            FreevertMetaOracle(oracleUsdcMeta_).META_VAULT() != usdcMeta_
                || FreevertMetaOracle(oracleUsdcMeta_).LOAN_TOKEN() != usdc_
                || FreevertMetaOracle(oracleEthBtcUsdc_).META_VAULT() != ethBtcMeta_
                || FreevertMetaOracle(oracleEthBtcUsdc_).LOAN_TOKEN() != usdc_
                || FreevertMetaOracle(oracleEthBtcWeth_).META_VAULT() != ethBtcMeta_
                || FreevertMetaOracle(oracleEthBtcWeth_).LOAN_TOKEN() != weth_
        ) {
            revert InvalidConfiguration();
        }
        address cbbtcAddr = IFreevertMetaVault(usdcMeta_).CBBTC();
        if (cbbtcAddr == address(0) || IFreevertMetaVault(ethBtcMeta_).CBBTC() != cbbtcAddr) {
            revert InvalidConfiguration();
        }

        MORPHO = IMorpho(morpho_);
        USDC = usdc_;
        WETH = weth_;
        CBBTC = cbbtcAddr;
        USDC_META = usdcMeta_;
        ETHBTC_META = ethBtcMeta_;
        IRM = irm_;

        ORACLE_USDC_META = oracleUsdcMeta_;
        ORACLE_ETHBTC_USDC = oracleEthBtcUsdc_;
        ORACLE_ETHBTC_WETH = oracleEthBtcWeth_;

        LLTV_USDC_META = lltvUsdcMeta_;
        LLTV_ETHBTC_USDC = lltvEthBtcUsdc_;
        LLTV_ETHBTC_WETH = lltvEthBtcWeth_;

        MARKET_ID_USDC_META = MorphoBaseAddresses.marketId(
            MarketParams({
                loanToken: usdc_,
                collateralToken: usdcMeta_,
                oracle: oracleUsdcMeta_,
                irm: irm_,
                lltv: lltvUsdcMeta_
            })
        );
        MARKET_ID_ETHBTC_USDC = MorphoBaseAddresses.marketId(
            MarketParams({
                loanToken: usdc_,
                collateralToken: ethBtcMeta_,
                oracle: oracleEthBtcUsdc_,
                irm: irm_,
                lltv: lltvEthBtcUsdc_
            })
        );
        MARKET_ID_ETHBTC_WETH = MorphoBaseAddresses.marketId(
            MarketParams({
                loanToken: weth_,
                collateralToken: ethBtcMeta_,
                oracle: oracleEthBtcWeth_,
                irm: irm_,
                lltv: lltvEthBtcWeth_
            })
        );
    }

    /*//////////////////////////////////////////////////////////////
                        CANONICAL MARKET RESOLVERS
    //////////////////////////////////////////////////////////////*/

    function marketParamsOf(Id marketId) public view returns (MarketParams memory mp) {
        if (Id.unwrap(marketId) == Id.unwrap(MARKET_ID_USDC_META)) {
            return MarketParams({
                loanToken: USDC,
                collateralToken: USDC_META,
                oracle: ORACLE_USDC_META,
                irm: IRM,
                lltv: LLTV_USDC_META
            });
        }
        if (Id.unwrap(marketId) == Id.unwrap(MARKET_ID_ETHBTC_USDC)) {
            return MarketParams({
                loanToken: USDC,
                collateralToken: ETHBTC_META,
                oracle: ORACLE_ETHBTC_USDC,
                irm: IRM,
                lltv: LLTV_ETHBTC_USDC
            });
        }
        if (Id.unwrap(marketId) == Id.unwrap(MARKET_ID_ETHBTC_WETH)) {
            return MarketParams({
                loanToken: WETH,
                collateralToken: ETHBTC_META,
                oracle: ORACLE_ETHBTC_WETH,
                irm: IRM,
                lltv: LLTV_ETHBTC_WETH
            });
        }
        revert UnsupportedMarket(marketId);
    }

    function getUserConfig(Id marketId, address user) external view returns (SelfRepayMathLib.UserLoanState memory) {
        return _userState[marketId][user];
    }

    function getPositionView(Id marketId, address user) external view returns (SelfRepayMathLib.PositionView memory) {
        MarketParams memory mp = marketParamsOf(marketId);
        return SelfRepayMathLib.buildPositionView(MORPHO, address(this), marketId, mp, user, _userState[marketId][user]);
    }

    /*//////////////////////////////////////////////////////////////
                        USER CONFIGURATION
    //////////////////////////////////////////////////////////////*/

    /// @notice Configure (or disable) automated self-repayment and Soft Pre-Liquidation for `msg.sender`.
    /// @dev Disabling rules (`mode == DISABLED && preLiqTriggerLtvBps == 0`) makes zero oracle calls, so users
    ///      can always disarm automation unconditionally even during Base sequencer / Chainlink downtime.
    function configurePosition(Id marketId, SelfRepayMathLib.UserConfigInput calldata input) external nonReentrant {
        MarketParams memory mp = marketParamsOf(marketId);
        MORPHO.accrueInterest(mp);
        _saveConfig(marketId, mp, msg.sender, input, false, false, false);
    }

    /// @notice Permissionlessly anchors `principalFloorLoanAssets` & `lastTrackedCollateralShares` after direct
    ///         Morpho Blue `supplyCollateral`/`withdrawCollateral` actions without requiring `repayFromYield` eligibility.
    function syncPrincipalFloor(Id marketId, address user) external nonReentrant {
        MarketParams memory mp = marketParamsOf(marketId);
        SelfRepayMathLib.UserLoanState storage st = _userState[marketId][user];
        if (st.mode != SelfRepayMathLib.RepayMode.PRINCIPAL_PROTECTED) return;
        (, uint256 rawPrice) = FreevertMetaOracle(mp.oracle).prices();
        _syncPrincipalFloorStorage(marketId, mp, user, st, rawPrice);
    }

    /*//////////////////////////////////////////////////////////////
                    1-CLICK OPEN SELF-REPAYING LOAN
    //////////////////////////////////////////////////////////////*/

    function openSelfRepayingLoan(
        Id marketId,
        address depositToken,
        uint256 depositAmount,
        uint256 borrowAmount,
        uint256 minMetaSharesOut,
        SelfRepayMathLib.UserConfigInput calldata config
    ) external nonReentrant returns (uint256 collateralSharesSupplied) {
        if (depositAmount == 0 && borrowAmount == 0) revert ZeroAmount();
        MarketParams memory mp = marketParamsOf(marketId);
        MORPHO.accrueInterest(mp);

        uint256 debtBefore = MORPHO.position(marketId, msg.sender).borrowShares;
        _preSyncFloorBeforeDeposit(marketId, mp, msg.sender, config, depositAmount > 0);

        if (depositAmount > 0) {
            collateralSharesSupplied = _acquireMetaShares(mp.collateralToken, depositToken, depositAmount, minMetaSharesOut);
            IERC20(mp.collateralToken).forceApprove(address(MORPHO), collateralSharesSupplied);
            MORPHO.supplyCollateral(mp, collateralSharesSupplied, msg.sender, "");
        }

        if (borrowAmount > 0) {
            if (!MORPHO.isAuthorized(msg.sender, address(this))) revert NotAuthorizedOnMorpho(msg.sender);
            MORPHO.borrow(mp, borrowAmount, 0, msg.sender, msg.sender);

            (uint256 ltvBps,,,) = SelfRepayMathLib.positionMetrics(MORPHO, marketId, mp, msg.sender);
            uint256 maxInitLtvBps = SelfRepayMathLib.lltvBpsOf(mp.lltv) - INITIAL_LTV_BUFFER_BPS;
            if (ltvBps > maxInitLtvBps) revert InitialLtvTooHigh(ltvBps, maxInitLtvBps);
            if (config.preLiqTriggerLtvBps != 0 && ltvBps >= config.preLiqTriggerLtvBps) {
                revert InitialLtvTooHigh(ltvBps, uint256(config.preLiqTriggerLtvBps) - 1);
            }
        }

        bool isFreshDebt = borrowAmount > 0 && debtBefore == 0;
        _saveConfig(marketId, mp, msg.sender, config, isFreshDebt, isFreshDebt || depositAmount > 0, depositAmount > 0);
        if (borrowAmount > 0) {
            SelfRepayMathLib.UserLoanState storage st = _userState[marketId][msg.sender];
            uint256 nextSnap = debtBefore == 0 ? borrowAmount : uint256(st.initialDebtSnapshot) + borrowAmount;
            st.initialDebtSnapshot = uint128(Math.min(nextSnap, type(uint128).max));
        }

        emit SelfRepayingLoanOpened(marketId, msg.sender, depositToken, depositAmount, collateralSharesSupplied, borrowAmount);
    }

    /*//////////////////////////////////////////////////////////////
                    1-CLICK LEVERAGED YIELD LOOP (0% FLASH)
    //////////////////////////////////////////////////////////////*/

    function openLeveragedLoop(
        Id marketId,
        uint256 userDepositAmount,
        uint256 flashBorrowAmount,
        uint256 minMetaSharesOut,
        SelfRepayMathLib.UserConfigInput calldata config
    ) external nonReentrant returns (uint256 totalCollateralShares) {
        if (userDepositAmount == 0 || flashBorrowAmount == 0) revert ZeroAmount();
        if (!MORPHO.isAuthorized(msg.sender, address(this))) revert NotAuthorizedOnMorpho(msg.sender);

        MarketParams memory mp = marketParamsOf(marketId);
        MORPHO.accrueInterest(mp);

        uint256 debtBefore = MORPHO.position(marketId, msg.sender).borrowShares;
        _preSyncFloorBeforeDeposit(marketId, mp, msg.sender, config, true);
        IERC20(mp.loanToken).safeTransferFrom(msg.sender, address(this), userDepositAmount);

        uint256 colBefore = MORPHO.position(marketId, msg.sender).collateral;
        bytes memory cbData = abi.encode(
            FlashOp.LEVERAGED_LOOP,
            marketId,
            msg.sender,
            userDepositAmount,
            flashBorrowAmount,
            minMetaSharesOut,
            uint256(0),
            false
        );
        _executeMorphoFlash(mp.loanToken, flashBorrowAmount, cbData);

        uint256 colAfter = MORPHO.position(marketId, msg.sender).collateral;
        totalCollateralShares = colAfter - colBefore;

        (uint256 ltvBps,,,) = SelfRepayMathLib.positionMetrics(MORPHO, marketId, mp, msg.sender);
        uint256 maxInitLtvBps = SelfRepayMathLib.lltvBpsOf(mp.lltv) - INITIAL_LTV_BUFFER_BPS;
        if (ltvBps > maxInitLtvBps) revert InitialLtvTooHigh(ltvBps, maxInitLtvBps);
        if (config.preLiqTriggerLtvBps != 0 && ltvBps >= config.preLiqTriggerLtvBps) {
            revert InitialLtvTooHigh(ltvBps, uint256(config.preLiqTriggerLtvBps) - 1);
        }

        _saveConfig(marketId, mp, msg.sender, config, debtBefore == 0, true, true);
        SelfRepayMathLib.UserLoanState storage st = _userState[marketId][msg.sender];
        uint256 nextSnap = debtBefore == 0 ? flashBorrowAmount : uint256(st.initialDebtSnapshot) + flashBorrowAmount;
        st.initialDebtSnapshot = uint128(Math.min(nextSnap, type(uint128).max));

        emit LeveragedLoopOpened(marketId, msg.sender, userDepositAmount, flashBorrowAmount, totalCollateralShares);
    }

    /*//////////////////////////////////////////////////////////////
                PERMISSIONLESS AUTOMATED YIELD REPAYMENT
    //////////////////////////////////////////////////////////////*/

    function repayFromYield(Id marketId, address user, uint256 minLoanOut)
        external
        nonReentrant
        returns (uint256 debtRepaid, uint256 sharesTrimmed)
    {
        MarketParams memory mp = marketParamsOf(marketId);
        MORPHO.accrueInterest(mp);

        SelfRepayMathLib.UserLoanState storage st = _userState[marketId][user];
        if (st.mode == SelfRepayMathLib.RepayMode.DISABLED) revert RepayNotEligible("AUTO_REPAY_DISABLED");
        if (!MORPHO.isAuthorized(user, address(this))) revert NotAuthorizedOnMorpho(user);

        (, uint256 rawPrice) = FreevertMetaOracle(mp.oracle).prices();
        if (st.mode == SelfRepayMathLib.RepayMode.PRINCIPAL_PROTECTED || st.principalFloorLoanAssets > 0) {
            _syncPrincipalFloorStorage(marketId, mp, user, st, rawPrice);
        }

        (bool eligible, uint256 repayAmount, bool isFullPayoff, bytes32 why) =
            SelfRepayMathLib.evaluateRepayEligibility(MORPHO, address(this), marketId, mp, user, st);
        if (!eligible || repayAmount == 0) revert RepayNotEligible(why);

        Position memory pos = MORPHO.position(marketId, user);
        uint256 slipBps = st.maxRepaySlippageBps;

        sharesTrimmed = Math.mulDiv(
            repayAmount, ORACLE_PRICE_SCALE * BPS, rawPrice * (BPS - slipBps), Math.Rounding.Ceil
        );
        if (isFullPayoff) {
            sharesTrimmed = _applyDustSafeFullPayoffFloor(mp.oracle, sharesTrimmed, pos.collateral);
        } else if (sharesTrimmed > pos.collateral) {
            sharesTrimmed = pos.collateral;
        }
        if (sharesTrimmed == 0) revert RepayNotEligible("ZERO_SHARES");

        uint256 expectedRawVal = Math.mulDiv(sharesTrimmed, rawPrice, ORACLE_PRICE_SCALE);
        uint256 oracleMinOut = Math.mulDiv(expectedRawVal, BPS - slipBps, BPS);
        uint256 effectiveMinOut = minLoanOut > oracleMinOut ? minLoanOut : oracleMinOut;
        if (effectiveMinOut < repayAmount) effectiveMinOut = repayAmount;

        uint256 userLoanBefore = IERC20(mp.loanToken).balanceOf(user);
        bytes memory cbData = abi.encode(
            FlashOp.REPAY_FROM_YIELD,
            marketId,
            user,
            sharesTrimmed,
            isFullPayoff ? uint256(pos.borrowShares) : uint256(0),
            effectiveMinOut,
            uint256(0),
            isFullPayoff
        );
        _executeMorphoFlash(mp.loanToken, repayAmount, cbData);

        uint256 userSurplus = IERC20(mp.loanToken).balanceOf(user) - userLoanBefore;
        debtRepaid = _consumeLastActualRepaid();

        Position memory posAfter = MORPHO.position(marketId, user);
        if (st.mode == SelfRepayMathLib.RepayMode.PRINCIPAL_PROTECTED) {
            if (posAfter.collateral == 0) {
                st.principalFloorLoanAssets = 0;
                st.lastTrackedCollateralShares = 0;
            } else {
                st.lastTrackedCollateralShares = uint128(Math.min(posAfter.collateral, type(uint128).max));
            }
        } else {
            _scaleFloorOnCollateralReduction(st, pos.collateral, posAfter.collateral);
        }
        st.cumulativeDebtRepaid = uint128(Math.min(uint256(st.cumulativeDebtRepaid) + debtRepaid, type(uint128).max));

        if (posAfter.borrowShares == 0) {
            st.lastRepayAt = 0;
            st.initialDebtSnapshot = 0;
        } else {
            st.lastRepayAt = uint40(block.timestamp);
        }

        emit YieldRepaid(marketId, user, msg.sender, sharesTrimmed, debtRepaid, userSurplus);
    }

    /*//////////////////////////////////////////////////////////////
                PERMISSIONLESS SOFT PRE-LIQUIDATION SHIELD
    //////////////////////////////////////////////////////////////*/

    function softPreLiquidate(Id marketId, address user, uint256 minLoanOut)
        external
        nonReentrant
        returns (uint256 debtRepaid, uint256 sharesTrimmed, uint256 callerBonus)
    {
        MarketParams memory mp = marketParamsOf(marketId);
        MORPHO.accrueInterest(mp);

        SelfRepayMathLib.UserLoanState storage st = _userState[marketId][user];
        if (st.preLiqTriggerLtvBps == 0) revert SoftPreLiqNotEligible("PRELIQ_DISABLED");
        if (!MORPHO.isAuthorized(user, address(this))) revert NotAuthorizedOnMorpho(user);

        (bool eligible, uint256 repayAmount, bool isFullPayoff, bytes32 why) =
            SelfRepayMathLib.evaluatePreLiqEligibility(MORPHO, address(this), marketId, mp, user, st);
        if (!eligible || repayAmount == 0) revert SoftPreLiqNotEligible(why);

        Position memory pos = MORPHO.position(marketId, user);
        (, uint256 rawPrice) = FreevertMetaOracle(mp.oracle).prices();
        // Sync floor against prior direct Morpho actions BEFORE trimming collateral
        if (st.mode == SelfRepayMathLib.RepayMode.PRINCIPAL_PROTECTED || st.principalFloorLoanAssets > 0) {
            _syncPrincipalFloorStorage(marketId, mp, user, st, rawPrice);
        }

        uint256 slipBps = st.maxRepaySlippageBps;
        callerBonus = Math.mulDiv(repayAmount, st.preLiqBonusBps, BPS);
        uint256 totalNeeded = repayAmount + callerBonus;

        sharesTrimmed = Math.mulDiv(
            totalNeeded, ORACLE_PRICE_SCALE * BPS, rawPrice * (BPS - slipBps), Math.Rounding.Ceil
        );
        if (!isFullPayoff && sharesTrimmed >= pos.collateral) {
            Market memory mkt = MORPHO.market(marketId);
            repayAmount = SelfRepayMathLib.toAssetsUp(pos.borrowShares, mkt.totalBorrowAssets, mkt.totalBorrowShares);
            callerBonus = Math.mulDiv(repayAmount, st.preLiqBonusBps, BPS);
            totalNeeded = repayAmount + callerBonus;
            isFullPayoff = true;
            sharesTrimmed = pos.collateral;
        } else if (isFullPayoff) {
            sharesTrimmed = _applyDustSafeFullPayoffFloor(mp.oracle, sharesTrimmed, pos.collateral);
        } else if (sharesTrimmed > pos.collateral) {
            sharesTrimmed = pos.collateral;
        }
        if (sharesTrimmed == 0) revert SoftPreLiqNotEligible("ZERO_SHARES");

        uint256 expectedRawVal = Math.mulDiv(sharesTrimmed, rawPrice, ORACLE_PRICE_SCALE);
        uint256 oracleMinOut = Math.mulDiv(expectedRawVal, BPS - slipBps, BPS);
        uint256 effectiveMinOut = minLoanOut > oracleMinOut ? minLoanOut : oracleMinOut;
        if (effectiveMinOut < totalNeeded) effectiveMinOut = totalNeeded;

        uint256 userLoanBefore = IERC20(mp.loanToken).balanceOf(user);
        bytes memory cbData = abi.encode(
            FlashOp.SOFT_PRE_LIQUIDATE,
            marketId,
            user,
            sharesTrimmed,
            isFullPayoff ? uint256(pos.borrowShares) : uint256(0),
            effectiveMinOut,
            callerBonus,
            isFullPayoff
        );
        _executeMorphoFlash(mp.loanToken, repayAmount, cbData);

        uint256 userSurplus = IERC20(mp.loanToken).balanceOf(user) - userLoanBefore;
        if (callerBonus > 0) {
            IERC20(mp.loanToken).safeTransfer(msg.sender, callerBonus);
        }
        debtRepaid = _consumeLastActualRepaid();

        Position memory posAfter = MORPHO.position(marketId, user);
        _scaleFloorOnCollateralReduction(st, pos.collateral, posAfter.collateral);
        if (posAfter.borrowShares == 0) {
            st.lastRepayAt = 0;
            st.initialDebtSnapshot = 0;
        }

        emit SoftPreLiquidated(marketId, user, msg.sender, sharesTrimmed, debtRepaid, callerBonus, userSurplus);
    }

    /*//////////////////////////////////////////////////////////////
                    1-CLICK SOVEREIGN FLASH-CLOSE
    //////////////////////////////////////////////////////////////*/

    function flashCloseLoan(
        Id marketId,
        uint256 repayShares,
        uint256 maxSharesToTrim,
        bool withdrawAllRemainingCollateral,
        uint256 minLoanSurplusOut
    )
        external
        nonReentrant
        returns (uint256 debtRepaid, uint256 sharesTrimmed, uint256 remainingColReturned, uint256 loanSurplus)
    {
        if (!MORPHO.isAuthorized(msg.sender, address(this))) revert NotAuthorizedOnMorpho(msg.sender);

        MarketParams memory mp = marketParamsOf(marketId);
        MORPHO.accrueInterest(mp);

        Position memory pos = MORPHO.position(marketId, msg.sender);
        if (pos.borrowShares == 0) revert ZeroAmount();

        bool isFull = (repayShares == 0 || repayShares >= pos.borrowShares);
        uint256 targetBorrowShares = isFull ? uint256(pos.borrowShares) : repayShares;

        Market memory mkt = MORPHO.market(marketId);
        uint256 repayAssets = SelfRepayMathLib.toAssetsUp(targetBorrowShares, mkt.totalBorrowAssets, mkt.totalBorrowShares);
        (, uint256 rawPrice) = FreevertMetaOracle(mp.oracle).prices();

        SelfRepayMathLib.UserLoanState storage st = _userState[marketId][msg.sender];
        // Sync floor against prior direct Morpho actions BEFORE trimming collateral
        if (st.mode == SelfRepayMathLib.RepayMode.PRINCIPAL_PROTECTED || st.principalFloorLoanAssets > 0) {
            _syncPrincipalFloorStorage(marketId, mp, msg.sender, st, rawPrice);
        }

        uint256 slipBps = (
            st.maxRepaySlippageBps >= MIN_SLIPPAGE_BPS && st.maxRepaySlippageBps <= SelfRepayMathLib.MAX_SLIPPAGE_BPS
        ) ? uint256(st.maxRepaySlippageBps) : DEFAULT_CLOSE_SLIPPAGE_BPS;

        sharesTrimmed = Math.mulDiv(
            repayAssets, ORACLE_PRICE_SCALE * BPS, rawPrice * (BPS - slipBps), Math.Rounding.Ceil
        );
        if (isFull) {
            sharesTrimmed = _applyDustSafeFullPayoffFloor(mp.oracle, sharesTrimmed, pos.collateral);
        } else if (sharesTrimmed > pos.collateral) {
            sharesTrimmed = pos.collateral;
        }
        if (sharesTrimmed == 0) revert ZeroAmount();
        if (maxSharesToTrim > 0 && sharesTrimmed > maxSharesToTrim) {
            revert ExceedsMaxSharesToTrim(sharesTrimmed, maxSharesToTrim);
        }

        uint256 expectedRawVal = Math.mulDiv(sharesTrimmed, rawPrice, ORACLE_PRICE_SCALE);
        uint256 oracleMinOut = Math.mulDiv(expectedRawVal, BPS - slipBps, BPS);
        uint256 effectiveMinOut = oracleMinOut > repayAssets ? oracleMinOut : repayAssets;

        uint256 userLoanBefore = IERC20(mp.loanToken).balanceOf(msg.sender);
        bytes memory cbData = abi.encode(
            FlashOp.FLASH_CLOSE,
            marketId,
            msg.sender,
            sharesTrimmed,
            targetBorrowShares,
            effectiveMinOut,
            uint256(0),
            isFull
        );
        _executeMorphoFlash(mp.loanToken, repayAssets, cbData);

        if (isFull && withdrawAllRemainingCollateral) {
            uint256 remCol = MORPHO.position(marketId, msg.sender).collateral;
            if (remCol > 0) {
                MORPHO.withdrawCollateral(mp, remCol, msg.sender, msg.sender);
                remainingColReturned = remCol;
            }
        }

        loanSurplus = IERC20(mp.loanToken).balanceOf(msg.sender) - userLoanBefore;
        if (loanSurplus < minLoanSurplusOut) revert InsufficientSurplus(loanSurplus, minLoanSurplusOut);
        debtRepaid = _consumeLastActualRepaid();

        Position memory posAfter = MORPHO.position(marketId, msg.sender);
        _scaleFloorOnCollateralReduction(st, pos.collateral, posAfter.collateral);
        if (posAfter.borrowShares == 0) {
            st.lastRepayAt = 0;
            st.initialDebtSnapshot = 0;
        }

        emit LoanFlashClosed(marketId, msg.sender, sharesTrimmed, debtRepaid, remainingColReturned, loanSurplus);
    }

    /*//////////////////////////////////////////////////////////////
                    MORPHO BLUE 0%-FEE FLASH CALLBACK
    //////////////////////////////////////////////////////////////*/

    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external override {
        bytes32 expectedHash;
        assembly {
            expectedHash := tload(CALLBACK_HASH_SLOT)
        }
        if (msg.sender != address(MORPHO) || expectedHash == bytes32(0) || keccak256(data) != expectedHash) {
            revert UnauthorizedCallback();
        }
        assembly {
            tstore(CALLBACK_HASH_SLOT, 0)
        }

        (
            FlashOp op,
            Id marketId,
            address user,
            uint256 paramA,
            uint256 paramB,
            uint256 minOut,
            uint256 callerBonus,
            bool isFullPayoff
        ) = abi.decode(data, (FlashOp, Id, address, uint256, uint256, uint256, uint256, bool));

        MarketParams memory mp = marketParamsOf(marketId);

        if (op == FlashOp.LEVERAGED_LOOP) {
            uint256 totalLoanDeposit = paramA + assets;
            uint256 mintedMeta = _depositIntoMetaAndSweepAllResiduals(
                mp.collateralToken, mp.loanToken, totalLoanDeposit, minOut, user
            );
            IERC20(mp.collateralToken).forceApprove(address(MORPHO), mintedMeta);
            MORPHO.supplyCollateral(mp, mintedMeta, user, "");
            MORPHO.borrow(mp, assets, 0, user, address(this));
            IERC20(mp.loanToken).forceApprove(address(MORPHO), assets);
            return;
        }

        uint256 loanBalBefore = IERC20(mp.loanToken).balanceOf(address(this));
        IERC20(mp.loanToken).forceApprove(address(MORPHO), assets);
        uint256 actualRepaid;
        if (isFullPayoff || op == FlashOp.FLASH_CLOSE) {
            (actualRepaid,) = MORPHO.repay(mp, 0, paramB, user, "");
        } else {
            (actualRepaid,) = MORPHO.repay(mp, assets, 0, user, "");
        }
        assembly {
            tstore(LAST_ACTUAL_REPAID_SLOT, actualRepaid)
        }

        MORPHO.withdrawCollateral(mp, paramA, user, address(this));

        uint256 effectiveMin = minOut;
        if (actualRepaid < assets && effectiveMin == assets + callerBonus) {
            effectiveMin = actualRepaid + callerBonus;
        }
        uint256 received = _withdrawLoanTokenFromMeta(mp.collateralToken, mp.loanToken, paramA, effectiveMin);
        if (received < actualRepaid + callerBonus) revert InsufficientLoanOutput(received, actualRepaid + callerBonus);

        uint256 loanBalNow = IERC20(mp.loanToken).balanceOf(address(this));
        uint256 reserve = assets + callerBonus;
        uint256 preFlash = loanBalBefore > assets ? loanBalBefore - assets : 0;
        if (loanBalNow > preFlash + reserve) {
            uint256 surplus = loanBalNow - preFlash - reserve;
            IERC20(mp.loanToken).safeTransfer(user, surplus);
        }
        IERC20(mp.loanToken).forceApprove(address(MORPHO), assets);
    }

    /*//////////////////////////////////////////////////////////////
                            INTERNAL HELPERS
    //////////////////////////////////////////////////////////////*/

    function _executeMorphoFlash(address loanToken, uint256 assets, bytes memory cbData) internal {
        bytes32 h = keccak256(cbData);
        assembly {
            tstore(CALLBACK_HASH_SLOT, h)
        }
        MORPHO.flashLoan(loanToken, assets, cbData);
        bytes32 rem;
        assembly {
            rem := tload(CALLBACK_HASH_SLOT)
        }
        if (rem != bytes32(0)) revert UnauthorizedCallback();
    }

    function _consumeLastActualRepaid() internal returns (uint256 actualRepaid) {
        assembly {
            actualRepaid := tload(LAST_ACTUAL_REPAID_SLOT)
            tstore(LAST_ACTUAL_REPAID_SLOT, 0)
        }
    }

    function _preSyncFloorBeforeDeposit(
        Id marketId,
        MarketParams memory mp,
        address user,
        SelfRepayMathLib.UserConfigInput calldata config,
        bool willDeposit
    ) internal {
        SelfRepayMathLib.preSyncFloorBeforeDeposit(
            MORPHO, marketId, mp, user, _userState[marketId][user], config, willDeposit
        );
    }

    function _saveConfig(
        Id marketId,
        MarketParams memory mp,
        address user,
        SelfRepayMathLib.UserConfigInput calldata input,
        bool isFreshDebt,
        bool resetTurboClock,
        bool depositedNow
    ) internal {
        SelfRepayMathLib.saveConfig(
            MORPHO, marketId, mp, user, _userState[marketId][user], input, isFreshDebt, resetTurboClock, depositedNow
        );
        emit LoanConfigured(marketId, user, input.mode, input.preLiqTriggerLtvBps);
    }

    function _syncPrincipalFloorStorage(
        Id marketId,
        MarketParams memory mp,
        address user,
        SelfRepayMathLib.UserLoanState storage st,
        uint256 rawPrice
    ) internal {
        SelfRepayMathLib.syncPrincipalFloorStorage(MORPHO, marketId, mp, user, st, rawPrice);
    }

    function _scaleFloorOnCollateralReduction(
        SelfRepayMathLib.UserLoanState storage st,
        uint256 colBefore,
        uint256 colAfter
    ) internal {
        if (colAfter == 0 || st.principalFloorLoanAssets == 0) {
            st.principalFloorLoanAssets = 0;
            st.lastTrackedCollateralShares = 0;
            return;
        }
        if (colBefore > 0 && colAfter < colBefore) {
            st.principalFloorLoanAssets = uint128(Math.mulDiv(st.principalFloorLoanAssets, colAfter, colBefore));
        }
        st.lastTrackedCollateralShares =
            st.principalFloorLoanAssets > 0 ? uint128(Math.min(colAfter, type(uint128).max)) : 0;
    }

    function _acquireMetaShares(address metaVault, address depositToken, uint256 amount, uint256 minMetaSharesOut)
        internal
        returns (uint256 shares)
    {
        if (depositToken == metaVault) {
            IERC20(metaVault).safeTransferFrom(msg.sender, address(this), amount);
            if (amount < minMetaSharesOut) revert InsufficientLoanOutput(amount, minMetaSharesOut);
            return amount;
        }
        IERC20(depositToken).safeTransferFrom(msg.sender, address(this), amount);
        return _depositIntoMetaAndSweepAllResiduals(metaVault, depositToken, amount, minMetaSharesOut, msg.sender);
    }

    function _depositIntoMetaAndSweepAllResiduals(
        address metaVault,
        address token,
        uint256 amount,
        uint256 minMetaSharesOut,
        address recipient
    ) internal returns (uint256 shares) {
        uint256 usdcBase = IERC20(USDC).balanceOf(address(this));
        uint256 wethBase = IERC20(WETH).balanceOf(address(this));
        uint256 cbbtcBase = IERC20(CBBTC).balanceOf(address(this));
        if (token == USDC) usdcBase = usdcBase > amount ? usdcBase - amount : 0;
        else if (token == WETH) wethBase = wethBase > amount ? wethBase - amount : 0;

        IERC20(token).forceApprove(metaVault, amount);
        if (metaVault == USDC_META) {
            if (token != USDC) revert UnsupportedDepositToken(token);
            shares = IFreevertMetaVault(metaVault).depositUsdc(amount, minMetaSharesOut, address(this));
        } else if (token == USDC) {
            shares = IFreevertMetaVault(metaVault).depositUsdc(amount, minMetaSharesOut, address(this));
        } else if (token == WETH) {
            shares = IFreevertMetaVault(metaVault).depositWeth(amount, minMetaSharesOut, address(this));
        } else {
            revert UnsupportedDepositToken(token);
        }

        _sweepDelta(USDC, usdcBase, recipient);
        _sweepDelta(WETH, wethBase, recipient);
        _sweepDelta(CBBTC, cbbtcBase, recipient);
    }

    function _sweepDelta(address token, uint256 baseline, address recipient) internal {
        uint256 nowBal = IERC20(token).balanceOf(address(this));
        if (nowBal > baseline) {
            IERC20(token).safeTransfer(recipient, nowBal - baseline);
        }
    }

    /// @dev SR-M01 Fix: floors full-payoff collateral trim at $1.00 (capped at `maxCol`) so dust residual debts
    ///      (< $0.20) clear 8-decimal cbBTC satoshi thresholds & Slipstream fee rounding cleanly; excess returns to `user`.
    function _applyDustSafeFullPayoffFloor(address oracle, uint256 sharesTrimmed, uint256 maxCol)
        internal
        view
        returns (uint256)
    {
        (, uint256 rawShareUsdX18) = FreevertMetaOracle(oracle).navPerShareUsdX18();
        if (rawShareUsdX18 > 0) {
            uint256 minFullShares = Math.mulDiv(1e18, 1e18, rawShareUsdX18, Math.Rounding.Ceil);
            if (minFullShares > sharesTrimmed) sharesTrimmed = minFullShares;
        }
        return sharesTrimmed > maxCol ? maxCol : sharesTrimmed;
    }

    function _withdrawLoanTokenFromMeta(address metaVault, address loanToken, uint256 metaShares, uint256 minLoanOut)
        internal
        returns (uint256 out)
    {
        if (metaVault == USDC_META || loanToken == USDC) {
            return IFreevertMetaVault(metaVault).withdrawUsdc(metaShares, minLoanOut, address(this));
        }
        return IFreevertMetaVault(metaVault).withdrawWeth(metaShares, minLoanOut, address(this));
    }
}
