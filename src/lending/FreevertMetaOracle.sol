// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {AeroStreamState, FeedConfig, ICoreVault, PositionState} from "../interfaces/IAeroALM.sol";
import {OracleGuardLib} from "../libraries/OracleGuardLib.sol";
import {StrategyMathLib} from "../libraries/StrategyMathLib.sol";
import {IOracle} from "./IMorphoBlue.sol";

interface IFreevertMetaVaultView {
    function activeCoreVault() external view returns (address);
    function unlockedCoreShares() external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function decimals() external view returns (uint8);
}

interface IFreevertMetaVaultV4View {
    function isLocked() external view returns (bool);
    function bunkerOracleState()
        external
        view
        returns (
            address tokA,
            uint256 unlockedA,
            address tokB,
            uint256 unlockedB,
            FeedConfig memory feedA,
            FeedConfig memory feedB
        );
}

/// @title FreevertMetaOracle
/// @notice 100% Immutable, Ownerless, Flash-Loan-Proof Morpho Blue `IOracle` for Freevert v3 / v4 Meta-Vaults
///         (`fvMETA-USDC` and `fvMETA-ETHBTC`, across both active CL LP and v4 Built-In Idle Bunker modes).
/// @dev Eliminates CL pool spot-price manipulation completely by:
///      1. Enforcing Base L2 Sequencer uptime (+1h grace) and Chainlink feed freshness on all legs.
///      2. Enforcing `!ICoreVault(activeCore).isLocked()` (blocks EIP-1153 read-only reentrancy).
///      3. Using ONLY `metaVault.unlockedCoreShares()` (excludes 6h vesting AERO profit) and subtracting
///         `CoreVault`'s 6h vesting `lockedCompLiq` so donations or early-exit comp spikes cannot inflate NAV.
///      4. Evaluating `CoreVault`'s base & limit CL liquidity strictly at `sqrtPriceChainlinkX96` (ZERO `pool.slot0()`
///         dependence!), then applying an immutable conservative safety `haircutBps` (e.g. 100 bps = 1.0%).
contract FreevertMetaOracle is IOracle {
    uint256 public constant MAX_HAIRCUT_BPS = 500; // Max 5.0% safety haircut
    uint256 internal constant BPS = 10_000;

    address public immutable META_VAULT;
    address public immutable LOAN_TOKEN;
    address public immutable SEQUENCER_FEED;

    uint8 public immutable COLLATERAL_DECIMALS;
    uint8 public immutable LOAN_DECIMALS;
    uint16 public immutable HAIRCUT_BPS;

    FeedConfig internal _loanFeed;

    error InvalidConfiguration();
    error CoreVaultLocked();
    error UnseededVault();

    constructor(
        address metaVault_,
        address loanToken_,
        FeedConfig memory loanFeed_,
        address sequencerFeed_,
        uint16 haircutBps_
    ) {
        if (
            metaVault_ == address(0) || loanToken_ == address(0) || loanFeed_.feed == address(0)
                || loanFeed_.maxStaleness == 0 || haircutBps_ > MAX_HAIRCUT_BPS
        ) {
            revert InvalidConfiguration();
        }
        uint8 colDec = IFreevertMetaVaultView(metaVault_).decimals();
        uint8 loanDec = IERC20Metadata(loanToken_).decimals();
        if (colDec != 18 || loanDec < 6 || loanDec > 18 || loanFeed_.tokenDecimals != loanDec) {
            revert InvalidConfiguration();
        }

        META_VAULT = metaVault_;
        LOAN_TOKEN = loanToken_;
        SEQUENCER_FEED = sequencerFeed_;
        COLLATERAL_DECIMALS = colDec;
        LOAN_DECIMALS = loanDec;
        HAIRCUT_BPS = haircutBps_;
        _loanFeed = loanFeed_;
    }

    function loanFeed() external view returns (FeedConfig memory) {
        return _loanFeed;
    }

    /// @notice Morpho Blue `IOracle` price: raw loanToken units per 1 raw collateralToken unit, scaled by 1e36.
    function price() external view override returns (uint256) {
        (uint256 conservativePrice,) = _computePrices();
        return conservativePrice;
    }

    /// @notice Returns both the Morpho conservative price (after `HAIRCUT_BPS`) and raw Chainlink unlocked NAV price.
    function prices() external view returns (uint256 conservativePrice, uint256 rawPrice) {
        return _computePrices();
    }

    /// @notice Returns conservative Chainlink-anchored USD NAV (1e18) per 1 whole `fvMETA` share (1e18 raw),
    ///         after applying `HAIRCUT_BPS` and excluding all 6h vesting locks.
    function navPerShareUsdX18() external view returns (uint256 conservativeUsdX18, uint256 rawUnlockedUsdX18) {
        return _computeConservativeShareUsdX18();
    }

    function _computePrices() internal view returns (uint256 conservativePrice, uint256 rawPrice) {
        (uint256 shareUsdX18, uint256 rawShareUsdX18) = _computeConservativeShareUsdX18();
        uint256 loanPriceUsdX18 = OracleGuardLib.readChainlinkPriceX18(_loanFeed);

        // Morpho spec: price = (shareUsdX18 / loanPriceUsdX18) * 10^(36 + LOAN_DECIMALS - COLLATERAL_DECIMALS)
        // Since COLLATERAL_DECIMALS == 18: 36 + LOAN_DECIMALS - 18 = 18 + LOAN_DECIMALS.
        uint256 scale = 10 ** uint256(18 + LOAN_DECIMALS);
        conservativePrice = Math.mulDiv(shareUsdX18, scale, loanPriceUsdX18);
        rawPrice = Math.mulDiv(rawShareUsdX18, scale, loanPriceUsdX18);
        if (conservativePrice == 0) revert UnseededVault();
    }

    function _computeConservativeShareUsdX18()
        internal
        view
        returns (uint256 conservativeUsdX18, uint256 rawUnlockedUsdX18)
    {
        OracleGuardLib.verifySequencerUp(SEQUENCER_FEED);

        IFreevertMetaVaultView meta = IFreevertMetaVaultView(META_VAULT);
        try IFreevertMetaVaultV4View(META_VAULT).isLocked() returns (bool metaLocked) {
            if (metaLocked) revert CoreVaultLocked();
        } catch {}

        uint256 metaSupply = meta.totalSupply();
        if (metaSupply == 0) revert UnseededVault();

        address activeCore = meta.activeCoreVault();
        if (activeCore == address(0)) {
            // Freevert v4 Built-In Idle Bunker mode (Idle 50/50 WETH+cbBTC or Idle 100% USDC Cash Shelter)
            (
                address tokA,
                uint256 unlockedA,
                address tokB,
                uint256 unlockedB,
                FeedConfig memory feedA,
                FeedConfig memory feedB
            ) = IFreevertMetaVaultV4View(META_VAULT).bunkerOracleState();

            uint256 bunkerUsdX18;
            if (tokA != address(0) && unlockedA > 0) {
                uint256 pA = OracleGuardLib.readChainlinkPriceX18(feedA);
                bunkerUsdX18 += Math.mulDiv(unlockedA, pA, 10 ** uint256(feedA.tokenDecimals));
            }
            if (tokB != address(0) && unlockedB > 0) {
                uint256 pB = OracleGuardLib.readChainlinkPriceX18(feedB);
                bunkerUsdX18 += Math.mulDiv(unlockedB, pB, 10 ** uint256(feedB.tokenDecimals));
            }
            if (bunkerUsdX18 == 0) revert UnseededVault();

            rawUnlockedUsdX18 = Math.mulDiv(bunkerUsdX18, 1e18, metaSupply);
            conservativeUsdX18 = Math.mulDiv(rawUnlockedUsdX18, BPS - HAIRCUT_BPS, BPS);
            if (conservativeUsdX18 == 0) revert UnseededVault();
            return (conservativeUsdX18, rawUnlockedUsdX18);
        }

        uint256 unlockedCore = meta.unlockedCoreShares();
        if (unlockedCore == 0) revert UnseededVault();

        ICoreVault core = ICoreVault(activeCore);
        if (core.isLocked()) revert CoreVaultLocked();

        uint256 coreSupply = core.totalSupply();
        if (coreSupply == 0) revert UnseededVault();

        (FeedConfig memory feed0, FeedConfig memory feed1,, address coreSeqFeed) = core.getFeeds();
        if (coreSeqFeed != address(0) && coreSeqFeed != SEQUENCER_FEED) {
            OracleGuardLib.verifySequencerUp(coreSeqFeed);
        }

        uint256 p0UsdX18 = OracleGuardLib.readChainlinkPriceX18(feed0);
        uint256 p1UsdX18 = OracleGuardLib.readChainlinkPriceX18(feed1);

        // Compute Q64.96 sqrtPrice strictly from Chainlink USD feeds (ZERO pool.slot0() dependence!)
        uint160 sqrtClX96 = OracleGuardLib.computeNormalizedSqrtPriceX96(
            p0UsdX18 * (10 ** uint256(feed1.tokenDecimals)),
            p1UsdX18 * (10 ** uint256(feed0.tokenDecimals))
        );

        PositionState memory pos = core.getPositionState();
        AeroStreamState memory st = core.getAeroStreamState();
        // `totalBuckets()` is `notLockedView` and reads exact NPM main + staging + limit liquidity + idle
        (uint128 liqBase, uint128 liqLimit,,, uint128 idle0, uint128 idle1) = core.totalBuckets();

        // Mirror `CoreVaultUserOpsLib.prepareWithdrawBeforeBurn`: exclude 6h vesting early-exit `lockedCompLiq`
        uint128 lockedComp = _lockedCompLiqRemaining(st);
        uint128 unlockedBase = liqBase > lockedComp ? liqBase - lockedComp : 0;

        (uint256 base0, uint256 base1) = unlockedBase > 0 && pos.baseLower < pos.baseUpper
            ? StrategyMathLib.getAmountsForLiquidity(sqrtClX96, pos.baseLower, pos.baseUpper, unlockedBase, false)
            : (0, 0);
        (uint256 lim0, uint256 lim1) = liqLimit > 0 && pos.limitLower < pos.limitUpper
            ? StrategyMathLib.getAmountsForLiquidity(sqrtClX96, pos.limitLower, pos.limitUpper, liqLimit, false)
            : (0, 0);

        uint256 total0 = base0 + lim0 + uint256(idle0);
        uint256 total1 = base1 + lim1 + uint256(idle1);

        uint256 coreNavUsdX18 = Math.mulDiv(total0, p0UsdX18, 10 ** uint256(feed0.tokenDecimals))
            + Math.mulDiv(total1, p1UsdX18, 10 ** uint256(feed1.tokenDecimals));

        // MetaVault's unlocked proportional claim on CoreVault NAV, divided by metaSupply
        uint256 metaUnlockedUsdX18 = Math.mulDiv(coreNavUsdX18, unlockedCore, coreSupply);
        rawUnlockedUsdX18 = Math.mulDiv(metaUnlockedUsdX18, 1e18, metaSupply);
        conservativeUsdX18 = Math.mulDiv(rawUnlockedUsdX18, BPS - HAIRCUT_BPS, BPS);
        if (conservativeUsdX18 == 0) revert UnseededVault();
    }

    function _lockedCompLiqRemaining(AeroStreamState memory st) internal view returns (uint128) {
        uint128 rem = st.lockedCompLiq;
        if (rem == 0 || block.timestamp >= st.compLockFinish) return 0;
        uint256 dur = uint256(st.compLockFinish) - uint256(st.compLockUpdate);
        if (dur == 0) return 0;
        uint256 left = uint256(st.compLockFinish) - block.timestamp;
        return uint128(Math.mulDiv(rem, left, dur, Math.Rounding.Ceil));
    }
}
