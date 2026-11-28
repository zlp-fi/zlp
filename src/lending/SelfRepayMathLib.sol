// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICoreVault} from "../interfaces/IAeroALM.sol";
import {Id, IIrm, IMorpho, IOracle, Market, MarketParams, Position} from "./IMorphoBlue.sol";
import {FreevertMetaOracle} from "./FreevertMetaOracle.sol";

interface IMetaVaultTelemetryView {
    function activeCoreVault() external view returns (address);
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

/// @title SelfRepayMathLib
/// @notice External pure/view math, eligibility, Soft Pre-Liquidation solver, and telemetry library for
///         `FreevertSelfRepayController` (keeps the immutable controller well below EIP-170 with 7+ KB headroom).
library SelfRepayMathLib {
    enum RepayMode {
        DISABLED,
        PRINCIPAL_PROTECTED,
        TURBO_YIELD_SWEEP
    }

    struct UserConfigInput {
        RepayMode mode;
        bool allowNegativeNetSweep;
        uint16 maxWeeklyTrimBps;
        uint16 preLiqTriggerLtvBps;
        uint16 preLiqTargetLtvBps;
        uint16 preLiqBonusBps;
        uint16 maxRepaySlippageBps;
        uint32 minRepayInterval;
        uint128 principalFloorLoanAssets;
    }

    struct UserLoanState {
        RepayMode mode;
        bool allowNegativeNetSweep;
        uint16 maxWeeklyTrimBps;
        uint16 preLiqTriggerLtvBps;
        uint16 preLiqTargetLtvBps;
        uint16 preLiqBonusBps;
        uint16 maxRepaySlippageBps;
        uint32 minRepayInterval;
        uint40 lastRepayAt;
        uint128 principalFloorLoanAssets;
        uint128 lastTrackedCollateralShares;
        uint128 initialDebtSnapshot;
        uint128 cumulativeDebtRepaid;
    }

    struct PositionView {
        uint256 collateralShares;
        uint256 collateralUsdX18;
        uint256 collateralInLoanToken;
        uint256 debtAssets;
        uint256 debtShares;
        uint256 ltvBps;
        uint256 lltvBps;
        uint256 healthFactorX18;
        uint256 borrowAprBps;
        int256 activeNetAprBps;
        uint256 oraclePrice;
        bool isAuthorized;
        bool canRepayNow;
        uint256 repayableLoanAmount;
        bool canSoftPreLiquidate;
        uint256 preLiqRepayAmount;
        UserLoanState config;
    }

    uint256 internal constant BPS = 10_000;
    uint256 internal constant ORACLE_PRICE_SCALE = 1e36;
    uint256 internal constant VIRTUAL_SHARES = 1e6;
    uint256 internal constant VIRTUAL_ASSETS = 1;
    uint256 internal constant WEEK = 7 days;
    uint256 internal constant MAX_ACCRUAL_WINDOW = 14 days;
    uint256 internal constant PRELIQ_LLTV_BUFFER_BPS = 400;
    uint256 internal constant PRELIQ_MIN_GAP_BPS = 300;
    uint256 internal constant MAX_PRELIQ_BONUS_BPS = 200;
    uint256 internal constant MAX_WEEKLY_TRIM_BPS = 500;
    uint256 internal constant MIN_SLIPPAGE_BPS = 50;
    uint256 internal constant MAX_SLIPPAGE_BPS = 300;
    uint256 internal constant MIN_REPAY_INTERVAL = 3_600;
    uint256 internal constant MIN_REPAY_USD_X18 = 5e18;
    uint256 internal constant MIN_FULL_PAYOFF_TRIM_USD_X18 = 1e18; // SR-M01: clears 8-dec cbBTC satoshi & Slipstream rounding

    error InvalidUserConfig(bytes32 reason);

    function toAssetsUp(uint256 shares, uint256 totalAssets, uint256 totalShares) internal pure returns (uint256) {
        if (shares == 0) return 0;
        return Math.mulDiv(shares, totalAssets + VIRTUAL_ASSETS, totalShares + VIRTUAL_SHARES, Math.Rounding.Ceil);
    }

    function lltvBpsOf(uint256 lltv) internal pure returns (uint256) {
        return lltv / 1e14;
    }

    function validateConfig(uint256 lltv, UserConfigInput calldata input) public pure {
        uint256 lltvBps = lltvBpsOf(lltv);
        if (input.preLiqTriggerLtvBps != 0) {
            if (input.preLiqTriggerLtvBps > lltvBps - PRELIQ_LLTV_BUFFER_BPS) {
                revert InvalidUserConfig("PRELIQ_TRIGGER_TOO_HIGH");
            }
            if (
                input.preLiqTargetLtvBps == 0
                    || input.preLiqTriggerLtvBps < input.preLiqTargetLtvBps + PRELIQ_MIN_GAP_BPS
            ) {
                revert InvalidUserConfig("PRELIQ_TARGET_INVALID");
            }
            if (input.preLiqBonusBps > MAX_PRELIQ_BONUS_BPS) {
                revert InvalidUserConfig("PRELIQ_BONUS_TOO_HIGH");
            }
        }
        if (input.mode != RepayMode.DISABLED || input.preLiqTriggerLtvBps != 0 || input.maxRepaySlippageBps != 0) {
            if (input.maxRepaySlippageBps < MIN_SLIPPAGE_BPS || input.maxRepaySlippageBps > MAX_SLIPPAGE_BPS) {
                revert InvalidUserConfig("SLIPPAGE_OUT_OF_RANGE");
            }
        }
        if (input.mode != RepayMode.DISABLED) {
            if (input.minRepayInterval < MIN_REPAY_INTERVAL) revert InvalidUserConfig("INTERVAL_TOO_SHORT");
            if (input.mode == RepayMode.TURBO_YIELD_SWEEP) {
                if (input.maxWeeklyTrimBps == 0 || input.maxWeeklyTrimBps > MAX_WEEKLY_TRIM_BPS) {
                    revert InvalidUserConfig("WEEKLY_TRIM_OUT_OF_RANGE");
                }
            }
        }
    }

    function isMaterialForFloor(uint256 curCol, uint256 rawPrice, uint256 rawShareUsdX18, uint256 floorLoan)
        public
        pure
        returns (bool)
    {
        if (curCol == 0 || floorLoan == 0) return false;
        uint256 curColInLoan = Math.mulDiv(curCol, rawPrice, ORACLE_PRICE_SCALE);
        if (curColInLoan >= floorLoan) return true;
        uint256 curColUsd = Math.mulDiv(curCol, rawShareUsdX18, 1e18);
        return curColUsd >= MIN_REPAY_USD_X18 && curColInLoan * 2 >= floorLoan;
    }

    function previewSyncedFloor(UserLoanState memory st, uint256 curCol, uint256 rawPrice)
        public
        pure
        returns (uint128)
    {
        if (curCol == 0) {
            return st.lastTrackedCollateralShares == 0 ? st.principalFloorLoanAssets : 0;
        }
        if (st.lastTrackedCollateralShares == 0 || st.principalFloorLoanAssets == 0) {
            if (st.principalFloorLoanAssets > 0) return st.principalFloorLoanAssets;
            return uint128(Math.min(Math.mulDiv(curCol, rawPrice, ORACLE_PRICE_SCALE), type(uint128).max));
        }
        if (curCol > st.lastTrackedCollateralShares) {
            uint256 added = Math.mulDiv(curCol - uint256(st.lastTrackedCollateralShares), rawPrice, ORACLE_PRICE_SCALE);
            return uint128(Math.min(uint256(st.principalFloorLoanAssets) + added, type(uint128).max));
        }
        if (curCol < st.lastTrackedCollateralShares) {
            return uint128(Math.mulDiv(st.principalFloorLoanAssets, curCol, st.lastTrackedCollateralShares));
        }
        return st.principalFloorLoanAssets;
    }

    function syncPrincipalFloorStorage(
        IMorpho morpho,
        Id marketId,
        MarketParams memory mp,
        address user,
        UserLoanState storage st,
        uint256 rawPrice
    ) public {
        Position memory pos = morpho.position(marketId, user);
        uint256 curCol = pos.collateral;
        if (st.principalFloorLoanAssets == 0 && st.lastTrackedCollateralShares == 0 && pos.borrowShares == 0) {
            if (curCol == 0) return;
            (, uint256 rawShareUsdX18Init) = FreevertMetaOracle(mp.oracle).navPerShareUsdX18();
            if (Math.mulDiv(curCol, rawShareUsdX18Init, 1e18) < MIN_REPAY_USD_X18) return;
        }
        uint128 nextFloor = previewSyncedFloor(st, curCol, rawPrice);
        st.principalFloorLoanAssets = nextFloor;
        if (curCol == 0 || nextFloor == 0) {
            st.lastTrackedCollateralShares = 0;
            return;
        }
        if (st.lastTrackedCollateralShares == 0 && pos.borrowShares == 0) {
            (, uint256 rawShareUsdX18) = FreevertMetaOracle(mp.oracle).navPerShareUsdX18();
            if (!isMaterialForFloor(curCol, rawPrice, rawShareUsdX18, nextFloor)) {
                return;
            }
        }
        st.lastTrackedCollateralShares = uint128(Math.min(curCol, type(uint128).max));
    }

    function preSyncFloorBeforeDeposit(
        IMorpho morpho,
        Id marketId,
        MarketParams memory mp,
        address user,
        UserLoanState storage st,
        UserConfigInput calldata config,
        bool willDeposit
    ) public {
        if (!willDeposit || config.mode != RepayMode.PRINCIPAL_PROTECTED || config.principalFloorLoanAssets > 0) {
            return;
        }
        Position memory posPre = morpho.position(marketId, user);
        uint256 curColPre = posPre.collateral;
        if (curColPre == 0) {
            st.principalFloorLoanAssets = 0;
            st.lastTrackedCollateralShares = 0;
        } else if (st.principalFloorLoanAssets > 0) {
            (, uint256 rawPricePre) = FreevertMetaOracle(mp.oracle).prices();
            if (st.lastTrackedCollateralShares == 0 && posPre.borrowShares == 0) {
                (, uint256 rawShareUsdX18) = FreevertMetaOracle(mp.oracle).navPerShareUsdX18();
                if (!isMaterialForFloor(curColPre, rawPricePre, rawShareUsdX18, st.principalFloorLoanAssets)) {
                    st.principalFloorLoanAssets = 0;
                    return;
                }
            }
            syncPrincipalFloorStorage(morpho, marketId, mp, user, st, rawPricePre);
        }
    }

    function saveConfig(
        IMorpho morpho,
        Id marketId,
        MarketParams memory mp,
        address user,
        UserLoanState storage st,
        UserConfigInput calldata input,
        bool isFreshDebt,
        bool resetTurboClock,
        bool depositedNow
    ) public {
        validateConfig(mp.lltv, input);

        RepayMode prevMode = st.mode;
        uint128 prevTracked = st.lastTrackedCollateralShares;
        uint128 prevFloor = st.principalFloorLoanAssets;

        st.mode = input.mode;
        st.allowNegativeNetSweep = input.allowNegativeNetSweep;
        st.maxWeeklyTrimBps = input.maxWeeklyTrimBps;
        st.preLiqTriggerLtvBps = input.preLiqTriggerLtvBps;
        st.preLiqTargetLtvBps = input.preLiqTargetLtvBps;
        st.preLiqBonusBps = input.preLiqBonusBps;
        st.maxRepaySlippageBps = input.maxRepaySlippageBps;
        st.minRepayInterval = input.minRepayInterval;

        Position memory posNow = morpho.position(marketId, user);
        uint256 curCol = posNow.collateral;
        if (input.mode != RepayMode.PRINCIPAL_PROTECTED) {
            st.principalFloorLoanAssets = 0;
            st.lastTrackedCollateralShares = 0;
        } else if (input.principalFloorLoanAssets > 0) {
            st.principalFloorLoanAssets = input.principalFloorLoanAssets;
            if (curCol > 0) {
                if (
                    depositedNow || posNow.borrowShares > 0
                        || (
                            prevTracked > 0 && curCol * 2 >= uint256(prevTracked)
                                && uint256(prevFloor) * 2 >= uint256(input.principalFloorLoanAssets)
                        )
                ) {
                    st.lastTrackedCollateralShares = uint128(Math.min(curCol, type(uint128).max));
                } else {
                    (, uint256 rawPrice) = FreevertMetaOracle(mp.oracle).prices();
                    (, uint256 rawShareUsdX18) = FreevertMetaOracle(mp.oracle).navPerShareUsdX18();
                    st.lastTrackedCollateralShares =
                        isMaterialForFloor(curCol, rawPrice, rawShareUsdX18, input.principalFloorLoanAssets)
                        ? uint128(Math.min(curCol, type(uint128).max))
                        : 0;
                }
            } else {
                st.lastTrackedCollateralShares = 0;
            }
        } else {
            (, uint256 rawPrice) = FreevertMetaOracle(mp.oracle).prices();
            syncPrincipalFloorStorage(morpho, marketId, mp, user, st, rawPrice);
        }

        if (
            input.mode == RepayMode.TURBO_YIELD_SWEEP
                && (
                    st.lastRepayAt == 0 || prevMode != RepayMode.TURBO_YIELD_SWEEP
                        || resetTurboClock || posNow.borrowShares == 0
                )
        ) {
            st.lastRepayAt = uint40(block.timestamp);
        } else if (isFreshDebt) {
            st.lastRepayAt = uint40(block.timestamp);
        }
    }

    /// @dev Mirrors Morpho Blue's exact `wTaylorCompounded` interest accrual for view parity; incurs 0 IRM calls on-chain
    ///      immediately after `MORPHO.accrueInterest(mp)` when `block.timestamp == mkt.lastUpdate`.
    function _expectedTotalBorrowAssets(MarketParams memory mp, Market memory mkt)
        internal
        view
        returns (uint256 totalBorrowAssets, uint256 borrowRate)
    {
        totalBorrowAssets = mkt.totalBorrowAssets;
        if (mp.irm == address(0)) return (totalBorrowAssets, 0);
        uint256 elapsed = block.timestamp > mkt.lastUpdate ? block.timestamp - mkt.lastUpdate : 0;
        if (elapsed == 0 && totalBorrowAssets == 0) return (0, 0);
        try IIrm(mp.irm).borrowRateView(mp, mkt) returns (uint256 ratePerSec) {
            borrowRate = ratePerSec;
            if (elapsed > 0 && ratePerSec > 0 && totalBorrowAssets > 0) {
                uint256 firstTerm = ratePerSec * elapsed;
                uint256 secondTerm = Math.mulDiv(firstTerm, firstTerm, 2e18);
                uint256 thirdTerm = Math.mulDiv(secondTerm, firstTerm, 3e18);
                uint256 interest = Math.mulDiv(totalBorrowAssets, firstTerm + secondTerm + thirdTerm, 1e18);
                totalBorrowAssets += interest;
            }
        } catch {}
    }

    function positionMetrics(IMorpho morpho, Id marketId, MarketParams memory mp, address user)
        public
        view
        returns (uint256 ltvBps, uint256 colInLoan, uint256 debtAssets, uint256 oraclePrice)
    {
        Position memory pos = morpho.position(marketId, user);
        Market memory mkt = morpho.market(marketId);
        oraclePrice = IOracle(mp.oracle).price();
        colInLoan = Math.mulDiv(pos.collateral, oraclePrice, ORACLE_PRICE_SCALE);
        uint256 expBorrow = mkt.totalBorrowAssets;
        if (pos.borrowShares > 0 && block.timestamp > mkt.lastUpdate) {
            (expBorrow,) = _expectedTotalBorrowAssets(mp, mkt);
        }
        debtAssets = toAssetsUp(pos.borrowShares, expBorrow, mkt.totalBorrowShares);
        ltvBps = colInLoan > 0 ? Math.mulDiv(debtAssets, BPS, colInLoan) : (debtAssets > 0 ? BPS : 0);
    }

    function evaluateRepayEligibility(
        IMorpho morpho,
        address controller,
        Id marketId,
        MarketParams memory mp,
        address user,
        UserLoanState memory st
    ) public view returns (bool eligible, uint256 repayAmount, bool isFullPayoff, bytes32 why) {
        if (st.mode == RepayMode.DISABLED) return (false, 0, false, "AUTO_REPAY_DISABLED");
        if (!morpho.isAuthorized(user, controller)) return (false, 0, false, "NOT_AUTHORIZED");
        if (st.lastRepayAt != 0 && block.timestamp < uint256(st.lastRepayAt) + st.minRepayInterval) {
            return (false, 0, false, "INTERVAL_ACTIVE");
        }
        if (st.mode == RepayMode.TURBO_YIELD_SWEEP && st.lastRepayAt == 0) {
            return (false, 0, false, "INTERVAL_ACTIVE");
        }

        // Gate routine automated yield harvesting when active CoreVault is inside Aerodrome's 70-block gauge lockup
        // (v4 Idle Bunker returns `activeCore == address(0)` and has zero gauge lockup!)
        address activeCore = IMetaVaultTelemetryView(mp.collateralToken).activeCoreVault();
        if (activeCore != address(0)) {
            (bool gaugeLocked,) = ICoreVault(activeCore).isLockupActive();
            if (gaugeLocked) return (false, 0, false, "GAUGE_LOCKUP_ACTIVE");
        }

        (uint256 ltvBps, uint256 colInLoan, uint256 debtAssets,) = positionMetrics(morpho, marketId, mp, user);
        if (debtAssets == 0) return (false, 0, false, "DEBT_PAID_OFF");
        if (colInLoan == 0 || ltvBps >= lltvBpsOf(mp.lltv)) return (false, 0, false, "UNHEALTHY_POSITION");

        (, uint256 rawShareUsdX18) = FreevertMetaOracle(mp.oracle).navPerShareUsdX18();
        (, uint256 rawPrice) = FreevertMetaOracle(mp.oracle).prices();
        uint256 colShares = morpho.position(marketId, user).collateral;
        uint256 rawColUsdX18 = Math.mulDiv(colShares, rawShareUsdX18, 1e18);
        uint256 rawColInLoan = Math.mulDiv(colShares, rawPrice, ORACLE_PRICE_SCALE);

        if (st.mode == RepayMode.PRINCIPAL_PROTECTED) {
            uint256 floorLoan = uint256(previewSyncedFloor(st, colShares, rawPrice));
            if (rawColInLoan <= floorLoan) return (false, 0, false, "NO_NET_PROFIT_ABOVE_PRINCIPAL");
            uint256 excessInLoan = rawColInLoan - floorLoan;
            uint256 safeExcessRepay = Math.mulDiv(excessInLoan, BPS - uint256(st.maxRepaySlippageBps), BPS);
            if (safeExcessRepay == 0) return (false, 0, false, "NO_NET_PROFIT_ABOVE_PRINCIPAL");

            repayAmount = safeExcessRepay < debtAssets ? safeExcessRepay : debtAssets;
            if (repayAmount < debtAssets) {
                uint256 repayUsdX18 = Math.mulDiv(repayAmount, rawColUsdX18, rawColInLoan);
                if (repayUsdX18 < MIN_REPAY_USD_X18) return (false, 0, false, "BELOW_MIN_REPAY");
            } else if (rawColUsdX18 > MIN_FULL_PAYOFF_TRIM_USD_X18) {
                // SR-M01 Fix: ensure bumping dust full-payoff trim to $1.00 never dips below principalFloorLoanAssets
                uint256 excessUsdX18 = Math.mulDiv(excessInLoan, rawColUsdX18, rawColInLoan);
                if (excessUsdX18 < MIN_FULL_PAYOFF_TRIM_USD_X18) return (false, 0, false, "BELOW_MIN_REPAY");
            }
        } else {
            if (!st.allowNegativeNetSweep) {
                (,, int256 netAprBps,,) = IMetaVaultTelemetryView(mp.collateralToken).quoteBestRotation();
                if (netAprBps <= 0) return (false, 0, false, "PAUSED_NEGATIVE_NET_APR");
            }
            uint256 dt = block.timestamp > st.lastRepayAt ? block.timestamp - uint256(st.lastRepayAt) : 0;
            if (dt > MAX_ACCRUAL_WINDOW) dt = MAX_ACCRUAL_WINDOW;

            uint256 trimBudget = Math.mulDiv(rawColInLoan, uint256(st.maxWeeklyTrimBps) * dt, BPS * WEEK);
            uint256 maxSingleCap = rawColInLoan / 10;
            if (trimBudget > maxSingleCap) trimBudget = maxSingleCap;
            repayAmount = trimBudget < debtAssets ? trimBudget : debtAssets;

            if (repayAmount < debtAssets) {
                uint256 repayUsdX18 = Math.mulDiv(repayAmount, rawColUsdX18, rawColInLoan);
                if (repayUsdX18 < MIN_REPAY_USD_X18) return (false, 0, false, "BELOW_MIN_REPAY");
            } else if (rawColUsdX18 > MIN_FULL_PAYOFF_TRIM_USD_X18) {
                // SR-M01 Fix: require accrued trimBudget to cover the dust-safe $1.00 full-payoff floor (<= 10% col)
                uint256 minReqUsd = rawColUsdX18 >= MIN_FULL_PAYOFF_TRIM_USD_X18 * 10
                    ? MIN_FULL_PAYOFF_TRIM_USD_X18
                    : rawColUsdX18 / 10;
                uint256 budgetUsdX18 = Math.mulDiv(trimBudget, rawColUsdX18, rawColInLoan);
                if (budgetUsdX18 < minReqUsd) return (false, 0, false, "BELOW_MIN_REPAY");
            }
        }

        if (repayAmount == 0) return (false, 0, false, "ZERO_REPAY");
        isFullPayoff = (repayAmount >= debtAssets);
        return (true, repayAmount, isFullPayoff, bytes32(0));
    }

    function evaluatePreLiqEligibility(
        IMorpho morpho,
        address controller,
        Id marketId,
        MarketParams memory mp,
        address user,
        UserLoanState memory st
    ) public view returns (bool eligible, uint256 repayAmount, bool isFullPayoff, bytes32 why) {
        if (st.preLiqTriggerLtvBps == 0) return (false, 0, false, "PRELIQ_DISABLED");
        if (!morpho.isAuthorized(user, controller)) return (false, 0, false, "NOT_AUTHORIZED");

        (uint256 ltvBps, uint256 colInLoan, uint256 debtAssets,) = positionMetrics(morpho, marketId, mp, user);
        if (debtAssets == 0) return (false, 0, false, "NO_DEBT");
        if (ltvBps < st.preLiqTriggerLtvBps) return (false, 0, false, "BELOW_PRELIQ_TRIGGER");
        if (ltvBps >= lltvBpsOf(mp.lltv)) return (false, 0, false, "ALREADY_LIQUIDATABLE");

        // Exact conservative-collateral removal multiplier per unit of debt repaid:
        //   M = (1 + bonus) * (conservativePrice / rawPrice) / (1 - slipBps)
        (uint256 consPrice, uint256 rawPrice) = FreevertMetaOracle(mp.oracle).prices();
        uint256 slipScaledCons =
            Math.mulDiv(consPrice, BPS, BPS - uint256(st.maxRepaySlippageBps), Math.Rounding.Ceil);
        uint256 effFactorBps =
            Math.mulDiv(BPS + uint256(st.preLiqBonusBps), slipScaledCons, rawPrice, Math.Rounding.Ceil);

        uint256 targetCol = Math.mulDiv(colInLoan, st.preLiqTargetLtvBps, BPS);
        if (debtAssets <= targetCol) return (false, 0, false, "ALREADY_AT_TARGET");

        uint256 targetWeighted = Math.mulDiv(uint256(st.preLiqTargetLtvBps), effFactorBps, BPS, Math.Rounding.Ceil);
        if (targetWeighted >= BPS || ltvBps * effFactorBps >= BPS * BPS) {
            repayAmount = debtAssets;
        } else {
            uint256 num = (debtAssets - targetCol) * BPS;
            repayAmount = Math.mulDiv(num, 1, BPS - targetWeighted, Math.Rounding.Ceil);
        }
        if (repayAmount >= debtAssets) {
            repayAmount = debtAssets;
            isFullPayoff = true;
        }
        return (true, repayAmount, isFullPayoff, bytes32(0));
    }

    function buildPositionView(
        IMorpho morpho,
        address controller,
        Id marketId,
        MarketParams memory mp,
        address user,
        UserLoanState memory st
    ) public view returns (PositionView memory v) {
        Position memory pos = morpho.position(marketId, user);
        Market memory mkt = morpho.market(marketId);

        (uint256 oraclePrice, uint256 rawPrice) = FreevertMetaOracle(mp.oracle).prices();
        (uint256 colShareUsdX18, uint256 rawShareUsdX18) = FreevertMetaOracle(mp.oracle).navPerShareUsdX18();
        uint256 colInLoan = Math.mulDiv(pos.collateral, oraclePrice, ORACLE_PRICE_SCALE);
        (uint256 expBorrowAssets, uint256 ratePerSec) = _expectedTotalBorrowAssets(mp, mkt);
        uint256 debtAssets = toAssetsUp(pos.borrowShares, expBorrowAssets, mkt.totalBorrowShares);
        uint256 ltvBps = colInLoan > 0 ? Math.mulDiv(debtAssets, BPS, colInLoan) : (debtAssets > 0 ? BPS : 0);
        uint256 lltvBps = lltvBpsOf(mp.lltv);
        uint256 hfX18 = debtAssets > 0
            ? Math.mulDiv(Math.mulDiv(colInLoan, mp.lltv, 1e18), 1e18, debtAssets)
            : type(uint256).max;
        uint256 borrowAprBps = Math.mulDiv(ratePerSec, 365 days * BPS, 1e18);

        if (st.mode == RepayMode.PRINCIPAL_PROTECTED) {
            bool skipUnborrowedDust = st.principalFloorLoanAssets == 0 && st.lastTrackedCollateralShares == 0
                && pos.borrowShares == 0 && Math.mulDiv(pos.collateral, rawShareUsdX18, 1e18) < MIN_REPAY_USD_X18;
            if (!skipUnborrowedDust) {
                uint128 nextFloor = previewSyncedFloor(st, pos.collateral, rawPrice);
                st.principalFloorLoanAssets = nextFloor;
                if (pos.collateral == 0 || nextFloor == 0) {
                    st.lastTrackedCollateralShares = 0;
                } else if (
                    st.lastTrackedCollateralShares > 0 || pos.borrowShares > 0
                        || isMaterialForFloor(pos.collateral, rawPrice, rawShareUsdX18, nextFloor)
                ) {
                    st.lastTrackedCollateralShares = uint128(Math.min(pos.collateral, type(uint128).max));
                }
            }
        }

        (bool repOk, uint256 repAmt,,) = evaluateRepayEligibility(morpho, controller, marketId, mp, user, st);
        (bool preOk, uint256 preAmt,,) = evaluatePreLiqEligibility(morpho, controller, marketId, mp, user, st);
        (,, int256 activeNetAprBps,,) = IMetaVaultTelemetryView(mp.collateralToken).quoteBestRotation();

        v = PositionView({
            collateralShares: pos.collateral,
            collateralUsdX18: Math.mulDiv(pos.collateral, colShareUsdX18, 1e18),
            collateralInLoanToken: colInLoan,
            debtAssets: debtAssets,
            debtShares: pos.borrowShares,
            ltvBps: ltvBps,
            lltvBps: lltvBps,
            healthFactorX18: hfX18,
            borrowAprBps: borrowAprBps,
            activeNetAprBps: activeNetAprBps,
            oraclePrice: oraclePrice,
            isAuthorized: morpho.isAuthorized(user, controller),
            canRepayNow: repOk,
            repayableLoanAmount: repAmt,
            canSoftPreLiquidate: preOk,
            preLiqRepayAmount: preAmt,
            config: st
        });
    }
}
