// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICLFactory, ICLPool} from "./interfaces/IAeroCL.sol";
import {ICLGauge, ICLGaugeFactory} from "./interfaces/IAeroGaugeAndTape.sol";
import {
    ActiveYieldState,
    FeedConfig,
    IAutoCompoundVault,
    ICoreVault,
    IVaultFactory,
    OracleTier,
    PositionState,
    StrategyParams,
    YieldModeConfig
} from "./interfaces/IAeroALM.sol";

import {StrategyMathLib} from "./libraries/StrategyMathLib.sol";
import {OracleGuardLib} from "./libraries/OracleGuardLib.sol";
import {TapeAnalyticsLib} from "./libraries/TapeAnalyticsLib.sol";
import {AeroAdapterLib} from "./libraries/AeroAdapterLib.sol";

/// @title VaultLens
/// @notice Zero-custody, zero-admin stateless read aggregator enabling a 100% serverless IPFS/ENS frontend & stateless keeper.
/// @dev Computes real on-chain TVL, 24h Pool Volume, 24h Swap Fee APR, 24h `$AERO` APR, Range Health, and User Positions
///      in a single `eth_call` directly from `VaultFactory`, `CoreVault`, `AutoCompoundVault`, `CLPoolTape`, and `CLGaugeTape`.
contract VaultLens {
    struct VaultSummary {
        // Identity
        address coreVault;
        address autoVault;
        address pool;
        address gauge;
        address token0;
        address token1;
        string vaultName;
        string vaultSymbol;
        string symbol0;
        string symbol1;
        uint8 decimals0;
        uint8 decimals1;
        int24 tickSpacing;
        OracleTier oracleTier;
        bool isFlagship;
        // Strategy & Pool Live State
        int24 spotTick;
        int24 twapTick;
        uint160 sqrtPriceX96;
        uint24 poolFeePips;
        uint24 unstakedFeePips;
        int24 baseLower;
        int24 baseUpper;
        int24 limitLower;
        int24 limitUpper;
        int24 halfWidthTicks;
        uint32 twapWindow;
        uint32 cooldown;
        uint16 maxSwapBps;
        uint16 maxSlippageBps;
        YieldModeConfig yieldModeConfig;
        ActiveYieldState yieldState;
        bool inRange;
        bool isSeeded;
        bool isLockupActive;
        uint256 unlockBlock;
        // Liquidity & USD TVL
        uint128 liqBase;
        uint128 liqMain;
        uint128 liqStaging;
        uint128 liqLimit;
        uint256 total0;
        uint256 total1;
        uint256 coreTotalSupply;
        uint256 autoTotalSupply;
        uint256 autoSharePriceX18;
        uint256 price0UsdX18;
        uint256 price1UsdX18;
        uint256 aeroPriceUsdX18;
        uint256 tvlUsdX18;
        // Real 24h On-Chain Tape APRs & Volume
        uint256 poolVolume24hUsdX18;
        uint256 poolFees24hUsdX18;
        uint256 feeAprBps;
        uint256 aeroAprBps;
        uint256 netAprBps;
        // Keeper / Self-Keeper Actionability
        bool canRebalance;
        string rebalanceReason;
        uint16 auctionSlippageBps;
        uint256 harvestableAero;
        bool canHarvest;
        bool canConsolidate;
        // Connected User Portfolio
        uint256 userCoreShares;
        uint256 userAutoShares;
        uint256 userEffectiveCoreShares;
        uint256 userAmount0;
        uint256 userAmount1;
        uint256 userPositionUsdX18;
        uint256 userPendingAero;
        uint256 userWallet0;
        uint256 userWallet1;
        uint256 userWalletAero;
        uint256 userWalletEth;
    }

    struct PoolPreview {
        address pool;
        address gauge;
        address token0;
        address token1;
        string symbol0;
        string symbol1;
        uint8 decimals0;
        uint8 decimals1;
        int24 tickSpacing;
        uint24 poolFeePips;
        OracleTier oracleTier;
        bool hasDirectQuoteLeg;
        int24 spotTick;
        uint160 sqrtPriceX96;
    }

    function getAllVaultSummaries(address factory, address user)
        external
        view
        returns (VaultSummary[] memory summaries)
    {
        uint256 total = IVaultFactory(factory).allVaultsLength();
        summaries = new VaultSummary[](total);
        for (uint256 i = 0; i < total; ++i) {
            IVaultFactory.VaultRecord memory rec = IVaultFactory(factory).getVaultRecord(i);
            summaries[i] = _getVaultSummary(factory, rec.coreVault, user, rec.isFlagship);
        }
    }

    /// @notice Paginated vault summary reader (MEDIUM-04 Fix: immune to unbounded factory-spam eth_call OOG DoS).
    function getVaultSummaries(address factory, uint256 offset, uint256 limit, address user)
        external
        view
        returns (VaultSummary[] memory summaries)
    {
        IVaultFactory.VaultRecord[] memory recs = IVaultFactory(factory).getVaultRecords(offset, limit);
        summaries = new VaultSummary[](recs.length);
        for (uint256 i = 0; i < recs.length; ++i) {
            summaries[i] = _getVaultSummary(factory, recs[i].coreVault, user, recs[i].isFlagship);
        }
    }

    function getVaultSummary(address factory, address coreVaultAddr, address user)
        public
        view
        returns (VaultSummary memory s)
    {
        return _getVaultSummary(factory, coreVaultAddr, user, _isFlagship(factory, coreVaultAddr));
    }

    function _getVaultSummary(address factory, address coreVaultAddr, address user, bool flagship)
        internal
        view
        returns (VaultSummary memory s)
    {
        ICoreVault cv = ICoreVault(coreVaultAddr);
        address autoAddr = IVaultFactory(factory).autoVaultForCore(coreVaultAddr);
        IAutoCompoundVault acv = IAutoCompoundVault(autoAddr);

        s.coreVault = coreVaultAddr;
        s.autoVault = autoAddr;
        s.pool = cv.POOL();
        s.gauge = cv.GAUGE();
        s.token0 = cv.TOKEN0();
        s.token1 = cv.TOKEN1();
        s.vaultName = IERC20Metadata(coreVaultAddr).name();
        s.vaultSymbol = IERC20Metadata(coreVaultAddr).symbol();
        s.symbol0 = _safeSymbol(s.token0);
        s.symbol1 = _safeSymbol(s.token1);
        s.decimals0 = IERC20Metadata(s.token0).decimals();
        s.decimals1 = IERC20Metadata(s.token1).decimals();
        s.tickSpacing = cv.TICK_SPACING();
        s.oracleTier = cv.ORACLE_TIER();
        s.isFlagship = flagship;

        (s.sqrtPriceX96, s.spotTick,,,,) = ICLPool(s.pool).slot0();
        s.poolFeePips = ICLPool(s.pool).fee();
        s.unstakedFeePips = ICLPool(s.pool).unstakedFee();

        StrategyParams memory params = cv.strategyParams();
        PositionState memory pos = cv.getPositionState();

        (bool twapOk, int24 tTick) = OracleGuardLib.tryConsultTwapTick(s.pool, params.twapWindow);
        s.twapTick = twapOk ? tTick : s.spotTick;

        s.halfWidthTicks = params.halfWidthTicks;
        s.twapWindow = params.twapWindow;
        s.cooldown = params.cooldown;
        s.maxSwapBps = params.maxSwapBps;
        s.maxSlippageBps = params.maxSlippageBps;
        s.yieldModeConfig = params.yieldMode;
        s.yieldState = pos.yieldState;

        s.coreTotalSupply = cv.totalSupply();
        s.isSeeded = s.coreTotalSupply > 0;

        if (s.isSeeded) {
            s.baseLower = pos.baseLower;
            s.baseUpper = pos.baseUpper;
            s.limitLower = pos.limitLower;
            s.limitUpper = pos.limitUpper;
            s.inRange = s.spotTick >= pos.baseLower && s.spotTick < pos.baseUpper;
        } else {
            (s.baseLower, s.baseUpper) = StrategyMathLib.computeTargetRange(
                s.twapTick, s.spotTick, s.tickSpacing, params.halfWidthTicks, params.skewK
            );
            s.inRange = true;
        }

        (s.isLockupActive, s.unlockBlock) = cv.isLockupActive();
        (s.liqBase, s.liqLimit, s.liqMain, s.liqStaging,,) = cv.totalBuckets();
        (s.total0, s.total1) = cv.totalUnderlying();

        s.autoTotalSupply = acv.totalSupply();
        s.autoSharePriceX18 = s.autoTotalSupply > 0
            ? Math.mulDiv(acv.totalAssets(), 1e18, s.autoTotalSupply)
            : 1e18;

        // USD Pricing (Chainlink + TWAP fallback)
        _populatePricesAndTvl(factory, cv, params, s);
        _populateTapeAprs(factory, params, pos, s);
        _populateActionability(factory, cv, acv, pos, s);

        if (user != address(0)) {
            _populateUserPortfolio(cv, acv, user, s);
        }
    }

    function previewPoolForFactory(address factory, address pool) external view returns (PoolPreview memory p) {
        IVaultFactory vf = IVaultFactory(factory);
        if (!ICLFactory(vf.CL_FACTORY()).isPool(pool)) return p;

        p.pool = pool;
        p.gauge = ICLPool(pool).gauge();
        p.token0 = ICLPool(pool).token0();
        p.token1 = ICLPool(pool).token1();
        p.symbol0 = _safeSymbol(p.token0);
        p.symbol1 = _safeSymbol(p.token1);
        p.decimals0 = IERC20Metadata(p.token0).decimals();
        p.decimals1 = IERC20Metadata(p.token1).decimals();
        p.tickSpacing = ICLPool(pool).tickSpacing();
        p.poolFeePips = ICLPool(pool).fee();
        (p.sqrtPriceX96, p.spotTick,,,,) = ICLPool(pool).slot0();

        FeedConfig memory f0 = vf.canonicalFeeds(p.token0);
        FeedConfig memory f1 = vf.canonicalFeeds(p.token1);
        p.oracleTier = (f0.feed != address(0) && f1.feed != address(0))
            ? OracleTier.TIER_1_DUAL_ORACLE
            : OracleTier.TIER_2_TWAP_GUARDED;
        address aero = vf.AERO();
        address weth = vf.WETH();
        address usdc = vf.USDC();
        // Pass-6 F-03 Fix: match VaultFactory._validateParamsAndHop (only AERO/WETH/USDC are direct self-compound legs)
        p.hasDirectQuoteLeg = (
            p.token0 == aero || p.token1 == aero || p.token0 == weth || p.token1 == weth || p.token0 == usdc
                || p.token1 == usdc
        );
    }

    function _isFlagship(address factory, address coreVault) internal view returns (bool) {
        uint256 len = IVaultFactory(factory).allVaultsLength();
        for (uint256 i = 0; i < len; ++i) {
            IVaultFactory.VaultRecord memory r = IVaultFactory(factory).getVaultRecord(i);
            if (r.coreVault == coreVault) return r.isFlagship;
        }
        return false;
    }

    function _populatePricesAndTvl(
        address,
        ICoreVault cv,
        StrategyParams memory,
        VaultSummary memory s
    ) internal view {
        (FeedConfig memory f0, FeedConfig memory f1, FeedConfig memory fAero,) = cv.getFeeds();
        // P9-F01 Fix: use Chainlink -> AERO/WETH dual-TWAP fallback so telemetry never zeroes aeroPriceUsdX18/aeroAprBps
        uint256 pAero = OracleGuardLib.tryReadAeroPriceFromVault(address(cv), fAero);
        s.aeroPriceUsdX18 = pAero;

        (, uint256 p0) = OracleGuardLib.tryReadChainlinkPriceX18(f0);
        (, uint256 p1) = OracleGuardLib.tryReadChainlinkPriceX18(f1);

        address aero = cv.AERO();
        if (p0 == 0 && s.token0 == aero) p0 = pAero;
        if (p1 == 0 && s.token1 == aero) p1 = pAero;

        if (p0 > 0 && p1 == 0) {
            // 1 whole token1 in token0 raw units
            uint256 one1In0 = StrategyMathLib.quote1To0(10 ** uint256(s.decimals1), s.sqrtPriceX96);
            p1 = Math.mulDiv(one1In0, p0, 10 ** uint256(s.decimals0));
        } else if (p1 > 0 && p0 == 0) {
            uint256 one0In1 = StrategyMathLib.quote0To1(10 ** uint256(s.decimals0), s.sqrtPriceX96);
            p0 = Math.mulDiv(one0In1, p1, 10 ** uint256(s.decimals1));
        }

        s.price0UsdX18 = p0;
        s.price1UsdX18 = p1;

        uint256 usd0 = p0 > 0 ? Math.mulDiv(s.total0, p0, 10 ** uint256(s.decimals0)) : 0;
        uint256 usd1 = p1 > 0 ? Math.mulDiv(s.total1, p1, 10 ** uint256(s.decimals1)) : 0;
        s.tvlUsdX18 = usd0 + usd1;
    }

    function _populateTapeAprs(
        address factory,
        StrategyParams memory,
        PositionState memory pos,
        VaultSummary memory s
    ) internal view {
        address clFactory = IVaultFactory(factory).CL_FACTORY();
        address gaugeFactory = IVaultFactory(factory).GAUGE_FACTORY();

        uint128 simLiq = s.liqBase > 0
            ? s.liqBase
            : StrategyMathLib.getLiquidityForAmounts(
                s.sqrtPriceX96,
                s.baseLower,
                s.baseUpper,
                s.price0UsdX18 > 0 ? Math.mulDiv(5_000e18, 10 ** uint256(s.decimals0), s.price0UsdX18) : 10 ** uint256(s.decimals0),
                s.price1UsdX18 > 0 ? Math.mulDiv(5_000e18, 10 ** uint256(s.decimals1), s.price1UsdX18) : 10 ** uint256(s.decimals1)
            );
        (uint256 sim0, uint256 sim1) =
            StrategyMathLib.getAmountsForLiquidity(s.sqrtPriceX96, s.baseLower, s.baseUpper, simLiq, false);
        uint256 simUsd = (s.price0UsdX18 > 0 ? Math.mulDiv(sim0, s.price0UsdX18, 10 ** uint256(s.decimals0)) : 0)
            + (s.price1UsdX18 > 0 ? Math.mulDiv(sim1, s.price1UsdX18, 10 ** uint256(s.decimals1)) : 0);

        uint128 poolLiq = ICLPool(s.pool).liquidity();
        uint128 stakedLiq = ICLPool(s.pool).stakedLiquidity();

        // 1. 24h Pool Volume & Fee APR from CLPoolTape
        (bool poolOk, uint256 dt, uint256 fee0, uint256 fee1, uint256 vol0, uint256 vol1) =
            TapeAnalyticsLib.readPoolTape24h(clFactory, s.pool);
        if (poolOk && dt > 0) {
            uint256 rawVolUsd = (s.price0UsdX18 > 0 ? Math.mulDiv(vol0, s.price0UsdX18, 10 ** uint256(s.decimals0)) : 0)
                + (s.price1UsdX18 > 0 ? Math.mulDiv(vol1, s.price1UsdX18, 10 ** uint256(s.decimals1)) : 0);
            uint256 rawFeeUsd = (s.price0UsdX18 > 0 ? Math.mulDiv(fee0, s.price0UsdX18, 10 ** uint256(s.decimals0)) : 0)
                + (s.price1UsdX18 > 0 ? Math.mulDiv(fee1, s.price1UsdX18, 10 ** uint256(s.decimals1)) : 0);

            s.poolVolume24hUsdX18 = Math.mulDiv(rawVolUsd, 86_400, dt);
            s.poolFees24hUsdX18 = Math.mulDiv(rawFeeUsd, 86_400, dt);

            if (simUsd > 0 && (poolLiq > 0 || simLiq > 0)) {
                uint256 denomLiq = s.isSeeded && s.inRange
                    ? (poolLiq > simLiq ? uint256(poolLiq) : uint256(simLiq))
                    : (uint256(poolLiq) + uint256(simLiq));
                uint256 retention = s.unstakedFeePips < 1_000_000 ? (1_000_000 - s.unstakedFeePips) : 0;
                uint256 annualNetPoolFeeUsd = Math.mulDiv(s.poolFees24hUsdX18 * 365, retention, 1_000_000);
                uint256 vaultAnnualFeeUsd = Math.mulDiv(annualNetPoolFeeUsd, simLiq, denomLiq);
                s.feeAprBps = Math.mulDiv(vaultAnnualFeeUsd, 10_000, simUsd);
            }
        }

        // 2. 24h AERO APR from CLGaugeTape
        (bool gaugeOk, uint256 aeroRatePerSec) = TapeAnalyticsLib.readGaugeTapeRatePerSec(gaugeFactory, s.gauge);
        if (gaugeOk && aeroRatePerSec > 0 && simUsd > 0 && s.aeroPriceUsdX18 > 0) {
            uint256 denomStaked = (s.isSeeded && s.inRange && s.yieldState == ActiveYieldState.AERO_EARNING)
                ? (stakedLiq > simLiq ? uint256(stakedLiq) : uint256(simLiq))
                : (uint256(stakedLiq) + uint256(simLiq));
            if (denomStaked > 0) {
                uint256 annualGaugeUsd = Math.mulDiv(aeroRatePerSec * 365 days, s.aeroPriceUsdX18, 1e18);
                uint256 vaultAnnualAeroUsd = Math.mulDiv(annualGaugeUsd, simLiq, denomStaked);
                s.aeroAprBps = Math.mulDiv(vaultAnnualAeroUsd, 10_000, simUsd);
            }
        }

        bool stakedMain = !s.isSeeded
            || (pos.mainTokenId != 0 && s.gauge != address(0) && ICLGauge(s.gauge).stakedContains(s.coreVault, pos.mainTokenId));
        if (!s.inRange) {
            s.netAprBps = 0;
        } else if (s.yieldState == ActiveYieldState.AERO_EARNING) {
            s.netAprBps = stakedMain ? s.aeroAprBps : s.feeAprBps;
        } else {
            s.netAprBps = s.feeAprBps;
        }
    }

    function _populateActionability(
        address factory,
        ICoreVault cv,
        IAutoCompoundVault acv,
        PositionState memory pos,
        VaultSummary memory s
    ) internal view {
        (s.canRebalance, s.rebalanceReason) = cv.canRebalance();
        (s.auctionSlippageBps,) = cv.currentAuctionSlippageBps();
        s.harvestableAero = acv.harvestableAero();
        uint256 walletAero = IERC20(IVaultFactory(factory).AERO()).balanceOf(s.autoVault);
        s.canHarvest = s.coreTotalSupply > 0 && s.autoTotalSupply > 0
            && (walletAero >= 1e15 || (s.harvestableAero >= 1e15 && !s.isLockupActive));

        address gaugeFactory = IVaultFactory(factory).GAUGE_FACTORY();
        // P5-L04 & P17-H02 Fix: match exact CoreVaultLogicLib.executeConsolidateStaging buffer, grace, batch & cooldown thresholds
        uint128 totalBase = s.liqMain + s.liqStaging;
        uint128 targetBuf = uint256(totalBase) > uint256(pos.deadLiquidity) * 500 ? totalBase / 250 : 0;
        uint128 moveLiq = s.liqStaging > targetBuf ? s.liqStaging - targetBuf : 0;
        uint256 elapsed = block.timestamp > pos.lastConsolidateAt ? block.timestamp - pos.lastConsolidateAt : 0;
        uint256 minCooldown = moveLiq >= s.liqMain / 20 ? 200 : 600;
        uint128 minMove = s.liqMain / 200 > 1_000 ? s.liqMain / 200 : 1_000;
        uint128 minRelaxed = s.liqMain / 400 > 1_000 ? s.liqMain / 400 : 1_000;
        bool graceOk = block.number >= s.unlockBlock + 300 && block.number >= pos.restakeGraceUntilBlock;
        bool feeSwitchStaged;
        if (
            s.yieldState == ActiveYieldState.AERO_EARNING && pos.stagedMode == ActiveYieldState.FEE_EARNING
                && pos.stagedModeAt != 0
        ) {
            uint256 minBlk = s.gauge != address(0) ? ICLGaugeFactory(gaugeFactory).minStakeBlocks(s.gauge) : 0;
            uint256 maxWin = 1_800 > (minBlk * 2 + 600) ? 1_800 : (minBlk * 2 + 600);
            feeSwitchStaged = block.timestamp <= uint256(pos.stagedModeAt) + maxWin;
        }
        bool batchReady = moveLiq >= minMove || (elapsed >= 7_200 && moveLiq >= minRelaxed);
        bool twapInRange = OracleGuardLib.isTwap5mInRange(s.pool, pos.baseLower, pos.baseUpper);
        s.canConsolidate = s.yieldState == ActiveYieldState.AERO_EARNING && moveLiq > 0 && s.inRange && twapInRange
            && !s.isLockupActive && graceOk && !feeSwitchStaged
            && !TapeAnalyticsLib.isGaugeZeroCapOrInactive(s.gauge, gaugeFactory)
            && (pos.lastConsolidateAt == 0 || elapsed >= minCooldown) && batchReady
            && AeroAdapterLib.canMigrateLiquidity(s.sqrtPriceX96, pos.baseLower, pos.baseUpper, moveLiq);
    }

    function _safeSymbol(address token) internal view returns (string memory) {
        try IERC20Metadata(token).symbol() returns (string memory sym) {
            return sym;
        } catch {
            return "TOKEN";
        }
    }

    function _populateUserPortfolio(
        ICoreVault cv,
        IAutoCompoundVault acv,
        address user,
        VaultSummary memory s
    ) internal view {
        s.userCoreShares = cv.balanceOf(user);
        s.userAutoShares = acv.balanceOf(user);
        uint256 autoAsCore = s.userAutoShares > 0 ? acv.convertToAssets(s.userAutoShares) : 0;
        s.userEffectiveCoreShares = s.userCoreShares + autoAsCore;

        if (s.coreTotalSupply > 0 && s.userEffectiveCoreShares > 0) {
            s.userAmount0 = Math.mulDiv(s.total0, s.userEffectiveCoreShares, s.coreTotalSupply);
            s.userAmount1 = Math.mulDiv(s.total1, s.userEffectiveCoreShares, s.coreTotalSupply);
            uint256 u0 = s.price0UsdX18 > 0
                ? Math.mulDiv(s.userAmount0, s.price0UsdX18, 10 ** uint256(s.decimals0))
                : 0;
            uint256 u1 = s.price1UsdX18 > 0
                ? Math.mulDiv(s.userAmount1, s.price1UsdX18, 10 ** uint256(s.decimals1))
                : 0;
            s.userPositionUsdX18 = u0 + u1;
        }

        s.userPendingAero = cv.pendingAero(user);
        s.userWallet0 = IERC20(s.token0).balanceOf(user);
        s.userWallet1 = IERC20(s.token1).balanceOf(user);
        s.userWalletAero = IERC20(cv.AERO()).balanceOf(user);
        s.userWalletEth = user.balance;
    }
}
