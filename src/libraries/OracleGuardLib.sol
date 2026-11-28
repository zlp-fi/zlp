// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ICLPool} from "../interfaces/IAeroCL.sol";
import {IAggregatorV3} from "../interfaces/IExternalInfra.sol";
import {
    AeroStreamState,
    FeedConfig,
    ICoreVault,
    IVaultFactory,
    LockTaint,
    OracleTier,
    PositionState
} from "../interfaces/IAeroALM.sol";
import {StrategyMathLib} from "./StrategyMathLib.sol";

/// @title OracleGuardLib
/// @notice Base L2 Sequencer Uptime checks, Chainlink freshness, 254-bit MSB-normalized sqrtPriceX96,
///         unchecked modular TWAPs with floor-toward--inf negative-tick division, directed auction rates,
///         and 3-Class (Tier-1, Tier-2 Quote-Leg, Tier-2 Custom-Hop) AutoCompoundVault share valuation.
library OracleGuardLib {
    uint256 internal constant SEQUENCER_GRACE_PERIOD = 3600; // 1 hour post-restart grace
    int24 internal constant TIER1_MAX_ORACLE_DEVIATION_TICKS = 100; // ~1.0%
    int24 internal constant TIER2_MAX_TWAP_DIVERGENCE_TICKS = 150; // ~1.5%
    uint32 internal constant TIER2_LONG_TWAP_WINDOW = 7200; // 2 hours
    uint32 internal constant AUCTION_SHORT_TWAP_WINDOW = 300; // 5 minutes

    error SequencerDown();
    error SequencerGracePeriodNotOver();
    error StaleOrInvalidChainlinkFeed(address feed);
    error OraclePriceDeviationTooHigh(int24 spotTick, int24 refTick);
    error SpotTwapDeviationTooHigh(address pool, int24 spotTick, int24 twapTick);
    error TwapObservationFailed(address pool, uint32 window);
    error UnpriceableExoticVault();

    /*//////////////////////////////////////////////////////////////
                    SEQUENCER & CHAINLINK PRIMITIVES
    //////////////////////////////////////////////////////////////*/

    function verifySequencerUp(address sequencerFeed) internal view {
        if (sequencerFeed == address(0)) return;
        (, int256 answer, uint256 startedAt,,) = IAggregatorV3(sequencerFeed).latestRoundData();
        if (answer != 0) revert SequencerDown();
        if (startedAt == 0 || block.timestamp <= startedAt || block.timestamp - startedAt <= SEQUENCER_GRACE_PERIOD) {
            revert SequencerGracePeriodNotOver();
        }
    }

    function tryVerifySequencerUp(address sequencerFeed) internal view returns (bool) {
        if (sequencerFeed == address(0)) return true;
        try IAggregatorV3(sequencerFeed).latestRoundData() returns (
            uint80, int256 answer, uint256 startedAt, uint256, uint80
        ) {
            if (answer != 0) return false;
            if (startedAt == 0 || block.timestamp <= startedAt || block.timestamp - startedAt <= SEQUENCER_GRACE_PERIOD)
            {
                return false;
            }
            return true;
        } catch {
            return false;
        }
    }

    /// @notice Reads a Chainlink USD feed and returns USD value (1e18) per 1 whole token (`10^tokenDecimals` raw units).
    function readChainlinkPriceX18(FeedConfig memory cfg) internal view returns (uint256 priceX18) {
        (bool ok, uint256 p) = tryReadChainlinkPriceX18(cfg);
        if (!ok) revert StaleOrInvalidChainlinkFeed(cfg.feed);
        return p;
    }

    function tryReadChainlinkPriceX18(FeedConfig memory cfg) internal view returns (bool ok, uint256 priceX18) {
        if (cfg.feed == address(0)) return (false, 0);
        try IAggregatorV3(cfg.feed).latestRoundData() returns (
            uint80 roundId, int256 answer, uint256, uint256 updatedAt, uint80 answeredInRound
        ) {
            if (roundId == 0 || answer <= 0 || updatedAt == 0 || answeredInRound < roundId) return (false, 0);
            if (block.timestamp < updatedAt || block.timestamp - updatedAt > cfg.maxStaleness) return (false, 0);

            uint256 ans = uint256(answer);
            if (cfg.feedDecimals < 18) {
                priceX18 = ans * (10 ** (18 - cfg.feedDecimals));
            } else if (cfg.feedDecimals > 18) {
                priceX18 = ans / (10 ** (cfg.feedDecimals - 18));
            } else {
                priceX18 = ans;
            }
            return (priceX18 > 0, priceX18);
        } catch {
            return (false, 0);
        }
    }

    /// @notice Overflow-free 254-bit MSB-normalized conversion of two Chainlink USD feeds into Q64.96 `sqrtPriceX96` & tick.
    /// @dev Computes `sqrt((P0 / P1) * 10^(dec1 - dec0) * 2^192)` across any `[6, 18]` token decimals without uint256 overflow.
    function getChainlinkSqrtPriceAndTick(
        FeedConfig memory feed0,
        FeedConfig memory feed1,
        address sequencerFeed
    ) internal view returns (uint160 sqrtPriceX96, int24 tick) {
        verifySequencerUp(sequencerFeed);
        uint256 p0X18 = readChainlinkPriceX18(feed0);
        uint256 p1X18 = readChainlinkPriceX18(feed1);

        // Raw unit ratio: raw1 / raw0 = (p0X18 * 10^dec1) / (p1X18 * 10^dec0)
        uint256 num = p0X18 * (10 ** uint256(feed1.tokenDecimals));
        uint256 den = p1X18 * (10 ** uint256(feed0.tokenDecimals));

        sqrtPriceX96 = computeNormalizedSqrtPriceX96(num, den);
        tick = StrategyMathLib.getTickAtSqrtRatio(sqrtPriceX96);
    }

    /// @notice Computes `floor(sqrt((num / den) * 2^192))` using even-bit MSB normalization to 252..255 bits.
    function computeNormalizedSqrtPriceX96(uint256 num, uint256 den) public pure returns (uint160 sqrtPriceX96) {
        (uint256 normNum, int256 halfShiftNum) = _normalizeEvenBits(num);
        (uint256 normDen, int256 halfShiftDen) = _normalizeEvenBits(den);

        uint256 sqrtNum = Math.sqrt(normNum);
        uint256 sqrtDen = Math.sqrt(normDen);

        // sqrt(num / den) * 2^96 = (sqrtNum / sqrtDen) * 2^(96 + halfShiftDen - halfShiftNum)
        int256 exp2 = 96 + halfShiftDen - halfShiftNum;
        uint256 rawSqrt;
        if (exp2 >= 0) {
            uint256 shift = uint256(exp2);
            if (shift >= 160) {
                rawSqrt = StrategyMathLib.MAX_SQRT_RATIO - 1;
            } else {
                rawSqrt = Math.mulDiv(sqrtNum, uint256(1) << shift, sqrtDen);
            }
        } else {
            uint256 rshift = uint256(-exp2);
            if (rshift >= 256) {
                rawSqrt = StrategyMathLib.MIN_SQRT_RATIO;
            } else {
                rawSqrt = Math.mulDiv(sqrtNum, 1, sqrtDen << rshift);
            }
        }

        if (rawSqrt < StrategyMathLib.MIN_SQRT_RATIO) rawSqrt = StrategyMathLib.MIN_SQRT_RATIO;
        if (rawSqrt >= StrategyMathLib.MAX_SQRT_RATIO) rawSqrt = StrategyMathLib.MAX_SQRT_RATIO - 1;
        sqrtPriceX96 = uint160(rawSqrt);
    }

    function _normalizeEvenBits(uint256 x) private pure returns (uint256 norm, int256 halfShift) {
        if (x == 0) return (0, 0);
        uint256 msb = Math.log2(x);
        if (msb < 252) {
            uint256 shift = ((253 - msb) / 2) * 2;
            norm = x << shift;
            halfShift = int256(shift / 2);
        } else if (msb > 253) {
            uint256 shift = ((msb - 252) / 2) * 2;
            norm = x >> shift;
            halfShift = -int256(shift / 2);
        } else {
            norm = x;
            halfShift = 0;
        }
    }

    /*//////////////////////////////////////////////////////////////
                    MODULAR TWAP CONSULTATION
    //////////////////////////////////////////////////////////////*/

    function consultTwapTick(address pool, uint32 window) public view returns (int24 twapTick) {
        (bool ok, int24 t) = tryConsultTwapTick(pool, window);
        if (!ok) revert TwapObservationFailed(pool, window);
        return t;
    }

    function tryConsultTwapTick(address pool, uint32 window) public view returns (bool ok, int24 twapTick) {
        if (window == 0) {
            (, int24 spotTick,,,,) = ICLPool(pool).slot0();
            return (true, spotTick);
        }
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = window;
        secondsAgos[1] = 0;

        try ICLPool(pool).observe(secondsAgos) returns (int56[] memory tickCumulatives, uint160[] memory) {
            int56 delta;
            unchecked {
                delta = tickCumulatives[1] - tickCumulatives[0];
            }
            int56 w = int56(uint56(window));
            int24 mean = int24(delta / w);
            if (delta < 0 && (delta % w != 0)) {
                mean--;
            }
            return (true, mean);
        } catch {
            return (false, 0);
        }
    }

    function absTickDiff(int24 a, int24 b) internal pure returns (int24) {
        int256 d = int256(a) - int256(b);
        return int24(d < 0 ? -d : d);
    }

    /*//////////////////////////////////////////////////////////////
                REBALANCE & SEED ORACLE GATES
    //////////////////////////////////////////////////////////////*/

    function checkOracleFairness(
        address pool,
        OracleTier tier,
        uint32 twapWindow,
        int24 maxDeviationTicks,
        FeedConfig memory feed0,
        FeedConfig memory feed1,
        address sequencerFeed
    ) public view returns (bool ok, int24 spotTick, int24 twapTick, string memory reason) {
        (, spotTick,,,,) = ICLPool(pool).slot0();
        (bool twapOk, int24 tTick) = tryConsultTwapTick(pool, twapWindow);
        if (!twapOk) return (false, spotTick, 0, "TWAP_HISTORY_SHORT");
        twapTick = tTick;

        if (absTickDiff(spotTick, twapTick) > maxDeviationTicks) {
            return (false, spotTick, twapTick, "SPOT_TWAP_DEVIATION");
        }

        if (tier == OracleTier.TIER_1_DUAL_ORACLE) {
            if (!tryVerifySequencerUp(sequencerFeed)) {
                return (false, spotTick, twapTick, "SEQUENCER_UNAVAILABLE");
            }
            (bool ok0, uint256 p0) = tryReadChainlinkPriceX18(feed0);
            (bool ok1, uint256 p1) = tryReadChainlinkPriceX18(feed1);
            if (!ok0 || !ok1) {
                return (false, spotTick, twapTick, "CHAINLINK_STALE");
            }
            uint256 num = p0 * (10 ** uint256(feed1.tokenDecimals));
            uint256 den = p1 * (10 ** uint256(feed0.tokenDecimals));
            uint160 clSqrt = computeNormalizedSqrtPriceX96(num, den);
            int24 clTick = StrategyMathLib.getTickAtSqrtRatio(clSqrt);
            if (absTickDiff(spotTick, clTick) > TIER1_MAX_ORACLE_DEVIATION_TICKS) {
                return (false, spotTick, twapTick, "SPOT_CHAINLINK_DEVIATION");
            }
        } else {
            (bool longOk, int24 twap2h) = tryConsultTwapTick(pool, TIER2_LONG_TWAP_WINDOW);
            if (!longOk) return (false, spotTick, twapTick, "TWAP_2H_SHORT");
            if (absTickDiff(twapTick, twap2h) > TIER2_MAX_TWAP_DIVERGENCE_TICKS) {
                return (false, spotTick, twapTick, "TWAP_30M_2H_DIVERGENCE");
            }
        }
        return (true, spotTick, twapTick, "");
    }

    /*//////////////////////////////////////////////////////////////
        DIRECTED EXCHANGE RATE E_ref (ANTI-MEMPOOL-DOS & TREND-SAFE)
    //////////////////////////////////////////////////////////////*/

    /// @notice Computes reference output tokens (`E_ref * swapAmountIn`) for the rebalance Dutch auction.
    /// @dev Tier 1: `max(outChainlink, min(outPreSwapSpot, outTwap5m))`.
    ///      Tier 2: `outTwap5m`.
    function computeDirectedReferenceOut(
        address pool,
        OracleTier tier,
        bool zeroForOne,
        uint256 swapAmountIn,
        uint160 preSwapSqrtPriceX96,
        FeedConfig memory feed0,
        FeedConfig memory feed1,
        address sequencerFeed
    ) public view returns (uint256 refAmountOut) {
        if (swapAmountIn == 0) return 0;

        uint256 outSpot = zeroForOne
            ? StrategyMathLib.quote0To1(swapAmountIn, preSwapSqrtPriceX96)
            : StrategyMathLib.quote1To0(swapAmountIn, preSwapSqrtPriceX96);

        (bool ok5m, int24 tick5m) = tryConsultTwapTick(pool, AUCTION_SHORT_TWAP_WINDOW);
        uint160 sqrt5m = ok5m ? StrategyMathLib.getSqrtRatioAtTick(tick5m) : preSwapSqrtPriceX96;
        uint256 outTwap5m = zeroForOne
            ? StrategyMathLib.quote0To1(swapAmountIn, sqrt5m)
            : StrategyMathLib.quote1To0(swapAmountIn, sqrt5m);

        if (tier == OracleTier.TIER_1_DUAL_ORACLE) {
            verifySequencerUp(sequencerFeed);
            uint256 p0X18 = readChainlinkPriceX18(feed0);
            uint256 p1X18 = readChainlinkPriceX18(feed1);
            uint256 outChainlink;
            if (zeroForOne) {
                // amountOut1 = swapAmountIn0 * (p0 / 10^dec0) * (10^dec1 / p1)
                uint256 usdX18 = Math.mulDiv(swapAmountIn, p0X18, 10 ** uint256(feed0.tokenDecimals));
                outChainlink = Math.mulDiv(usdX18, 10 ** uint256(feed1.tokenDecimals), p1X18);
            } else {
                uint256 usdX18 = Math.mulDiv(swapAmountIn, p1X18, 10 ** uint256(feed1.tokenDecimals));
                outChainlink = Math.mulDiv(usdX18, 10 ** uint256(feed0.tokenDecimals), p0X18);
            }
            uint256 cappedSpot = outSpot < outTwap5m ? outSpot : outTwap5m;
            refAmountOut = outChainlink > cappedSpot ? outChainlink : cappedSpot;
        } else {
            refAmountOut = outTwap5m;
        }
    }

    /*//////////////////////////////////////////////////////////////
            3-CLASS AUTOCOMPOUNDVAULT AERO -> CORE SHARES
    //////////////////////////////////////////////////////////////*/

    /// @notice Strict 5m-TWAP spot-manipulation guard (external library call keeps callers under EIP-170).
    function requireSpotWithinTwap5m(address pool, uint16 maxTwapDiff) public view {
        int24 twap5m = consultTwapTick(pool, AUCTION_SHORT_TWAP_WINDOW);
        (, int24 spotTick,,,,) = ICLPool(pool).slot0();
        if (absTickDiff(spotTick, twap5m) > int24(uint24(maxTwapDiff))) {
            revert SpotTwapDeviationTooHigh(pool, spotTick, twap5m);
        }
    }

    /// @notice Reads AERO/USD price from Chainlink, falling back to dual-TWAP (30m vs 2h) `AERO/WETH * pEth` if Chainlink is stale.
    function tryReadAeroPriceWithFallback(
        FeedConfig memory feedAero,
        address aero,
        address aeroWethPool,
        uint256 pEth
    ) public view returns (uint256 pAero) {
        bool ok;
        (ok, pAero) = tryReadChainlinkPriceX18(feedAero);
        if (ok && pAero > 0) return pAero;

        if (pEth == 0 || aeroWethPool == address(0)) return 0;
        // P7-A-M01 Fix: live Base POOL_AERO_WETH_CL200 has card=1000 (~1.35h < 2h); use 30m TWAP verified by 2h when available, else 5m TWAP
        (bool ok30, int24 twap30m) = tryConsultTwapTick(aeroWethPool, 1_800);
        if (!ok30) return 0;
        (bool ok2h, int24 twap2h) = tryConsultTwapTick(aeroWethPool, TIER2_LONG_TWAP_WINDOW);
        if (ok2h) {
            if (absTickDiff(twap30m, twap2h) > TIER2_MAX_TWAP_DIVERGENCE_TICKS) return 0;
        } else {
            (bool ok5m, int24 twap5m) = tryConsultTwapTick(aeroWethPool, AUCTION_SHORT_TWAP_WINDOW);
            if (!ok5m || absTickDiff(twap30m, twap5m) > TIER1_MAX_ORACLE_DEVIATION_TICKS) return 0;
        }

        uint160 sqrtAW = StrategyMathLib.getSqrtRatioAtTick(twap30m);
        uint256 wethPerAero = ICLPool(aeroWethPool).token0() == aero
            ? StrategyMathLib.quote0To1(1e18, sqrtAW)
            : StrategyMathLib.quote1To0(1e18, sqrtAW);
        if (wethPerAero == 0) return 0;
        return Math.mulDiv(wethPerAero, pEth, 1e18);
    }

    /// @notice P9-F01 Fix: reads AERO/USD from Chainlink first, falling back to `AERO/WETH` dual-TWAP * `FEED_ETH_USD`
    ///         resolved via `coreVault.FACTORY().canonicalFeeds(coreVault.WETH())` if Chainlink AERO/USD is ever stale.
    function tryReadAeroPriceFromVault(address coreVault, FeedConfig memory aeroFeed)
        public
        view
        returns (uint256 pAero)
    {
        bool ok;
        (ok, pAero) = tryReadChainlinkPriceX18(aeroFeed);
        if (ok && pAero > 0) return pAero;

        if (coreVault == address(0) || coreVault.code.length == 0) return 0;
        try ICoreVault(coreVault).FACTORY() returns (address factory) {
            if (factory == address(0)) return 0;
            address weth = ICoreVault(coreVault).WETH();
            address aero = ICoreVault(coreVault).AERO();
            address awPool = ICoreVault(coreVault).AERO_WETH_POOL();
            FeedConfig memory wethFeed = IVaultFactory(factory).canonicalFeeds(weth);
            (bool okEth, uint256 pEth) = tryReadChainlinkPriceX18(wethFeed);
            if (!okEth || pEth == 0) return 0;
            return tryReadAeroPriceWithFallback(aeroFeed, aero, awPool, pEth);
        } catch {
            return 0;
        }
    }

    function _readAeroPriceFromVaultOrRevert(address coreVault, FeedConfig memory aeroFeed)
        private
        view
        returns (uint256 pAero)
    {
        pAero = tryReadAeroPriceFromVault(coreVault, aeroFeed);
        if (pAero == 0) revert StaleOrInvalidChainlinkFeed(aeroFeed.feed);
    }

    /// @notice Evaluates `coreVault`'s 4 liquidity/idle buckets at `sqrtPriceX96` (Floor for valuation, Ceil for deposit sizing).
    function underlyingAtSqrtPrice(address coreVault, uint160 sqrtPriceX96, bool roundUp)
        public
        view
        returns (uint256 total0, uint256 total1)
    {
        ICoreVault cv = ICoreVault(coreVault);
        PositionState memory pos = cv.getPositionState();
        (uint128 liqBase, uint128 liqLimit,,, uint128 idle0, uint128 idle1) = cv.totalBuckets();

        uint256 base0;
        uint256 base1;
        if (liqBase > 0) {
            (base0, base1) =
                StrategyMathLib.getAmountsForLiquidity(sqrtPriceX96, pos.baseLower, pos.baseUpper, liqBase, roundUp);
        }
        uint256 lim0;
        uint256 lim1;
        if (liqLimit > 0) {
            (lim0, lim1) =
                StrategyMathLib.getAmountsForLiquidity(sqrtPriceX96, pos.limitLower, pos.limitUpper, liqLimit, roundUp);
        }
        total0 = base0 + lim0 + uint256(idle0);
        total1 = base1 + lim1 + uint256(idle1);
    }

    /// @notice P9-F02 Fix: returns `roundUp = true` bucket totals AND exact `L = 1` per-bucket Ceil floor reserves `(min0, min1)`.
    function underlyingAndMinUnitAtSqrtPrice(address coreVault, uint160 sqrtPriceX96)
        public
        view
        returns (uint256 total0, uint256 total1, uint256 min0, uint256 min1)
    {
        ICoreVault cv = ICoreVault(coreVault);
        PositionState memory pos = cv.getPositionState();
        (uint128 liqBase, uint128 liqLimit,,, uint128 idle0, uint128 idle1) = cv.totalBuckets();

        if (liqBase > 0) {
            (uint256 b0, uint256 b1) =
                StrategyMathLib.getAmountsForLiquidity(sqrtPriceX96, pos.baseLower, pos.baseUpper, liqBase, true);
            (uint256 u0, uint256 u1) =
                StrategyMathLib.getAmountsForLiquidity(sqrtPriceX96, pos.baseLower, pos.baseUpper, 1, true);
            total0 += b0;
            total1 += b1;
            min0 += u0;
            min1 += u1;
        }
        if (liqLimit > 0) {
            (uint256 l0, uint256 l1) =
                StrategyMathLib.getAmountsForLiquidity(sqrtPriceX96, pos.limitLower, pos.limitUpper, liqLimit, true);
            (uint256 u0, uint256 u1) =
                StrategyMathLib.getAmountsForLiquidity(sqrtPriceX96, pos.limitLower, pos.limitUpper, 1, true);
            total0 += l0;
            total1 += l1;
            min0 += u0;
            min1 += u1;
        }
        if (idle0 > 0) {
            total0 += uint256(idle0);
            min0 += 1;
        }
        if (idle1 > 0) {
            total1 += uint256(idle1);
            min1 += 1;
        }
    }

    /// @notice Quotes fair `CoreVault` shares equivalent to `aeroAmount` (18 dec) across Class A, B, and C vaults.
    /// @dev HIGH-01 Fix: evaluates underlying buckets at the oracle/TWAP `sqrtPriceX96` (never raw `slot0()`),
    ///      eliminating flash-swap convexity inflation of `totalUsd` during `AutoCompoundVault.harvestAero`.
    function quoteFairCoreSharesForAero(
        uint256 aeroAmount,
        uint256 coreTotalSupply,
        address coreVault,
        address pool,
        address token0,
        address token1,
        uint8 dec0,
        uint8 dec1,
        address aero,
        OracleTier tier,
        FeedConfig memory feed0,
        FeedConfig memory feed1,
        FeedConfig memory aeroFeed,
        address sequencerFeed,
        address aeroHopPool,
        FeedConfig memory hopPartnerFeed
    ) public view returns (uint256 fairCoreShares) {
        if (aeroAmount == 0 || coreTotalSupply == 0) return 0;

        // Class A: TIER_1 (both legs + AERO have canonical Chainlink USD feeds)
        if (tier == OracleTier.TIER_1_DUAL_ORACLE) {
            verifySequencerUp(sequencerFeed);
            uint256 p0 = readChainlinkPriceX18(feed0);
            uint256 p1 = readChainlinkPriceX18(feed1);
            uint256 pAero = _readAeroPriceFromVaultOrRevert(coreVault, aeroFeed);

            uint160 sqrtOracle = computeNormalizedSqrtPriceX96(
                p0 * (10 ** uint256(dec1)), p1 * (10 ** uint256(dec0))
            );
            (uint256 vaultTotal0, uint256 vaultTotal1) = underlyingAtSqrtPrice(coreVault, sqrtOracle, false);

            uint256 val0Usd = Math.mulDiv(vaultTotal0, p0, 10 ** uint256(dec0));
            uint256 val1Usd = Math.mulDiv(vaultTotal1, p1, 10 ** uint256(dec1));
            uint256 totalUsd = val0Usd + val1Usd;
            if (totalUsd == 0) return 0;

            uint256 aeroUsd = Math.mulDiv(aeroAmount, pAero, 1e18);
            return Math.mulDiv(aeroUsd, coreTotalSupply, totalUsd);
        }

        // Verify Tier-2 pool dual-TWAP stability (30m vs 2h)
        int24 twap30m = consultTwapTick(pool, 1800);
        int24 twap2h = consultTwapTick(pool, TIER2_LONG_TWAP_WINDOW);
        if (absTickDiff(twap30m, twap2h) > TIER2_MAX_TWAP_DIVERGENCE_TICKS) {
            revert OraclePriceDeviationTooHigh(twap30m, twap2h);
        }
        uint160 sqrtPoolTwap = StrategyMathLib.getSqrtRatioAtTick(twap30m);
        (uint256 vaultTotal0T2, uint256 vaultTotal1T2) = underlyingAtSqrtPrice(coreVault, sqrtPoolTwap, false);

        // Class B1: One leg IS AERO directly (zero external oracle dependency needed!)
        if (token0 == aero) {
            uint256 val1In0 = StrategyMathLib.quote1To0(vaultTotal1T2, sqrtPoolTwap);
            uint256 totalInAero = vaultTotal0T2 + val1In0;
            return totalInAero > 0 ? Math.mulDiv(aeroAmount, coreTotalSupply, totalInAero) : 0;
        }
        if (token1 == aero) {
            uint256 val0In1 = StrategyMathLib.quote0To1(vaultTotal0T2, sqrtPoolTwap);
            uint256 totalInAero = val0In1 + vaultTotal1T2;
            return totalInAero > 0 ? Math.mulDiv(aeroAmount, coreTotalSupply, totalInAero) : 0;
        }

        // Class B2: One leg has a canonical Chainlink USD feed (WETH, USDC, cbBTC)
        if (feed0.feed != address(0)) {
            verifySequencerUp(sequencerFeed);
            uint256 p0 = readChainlinkPriceX18(feed0);
            uint256 pAero = _readAeroPriceFromVaultOrRevert(coreVault, aeroFeed);
            uint256 totalIn0 = vaultTotal0T2 + StrategyMathLib.quote1To0(vaultTotal1T2, sqrtPoolTwap);
            uint256 totalUsd = Math.mulDiv(totalIn0, p0, 10 ** uint256(dec0));
            if (totalUsd == 0) return 0;
            uint256 aeroUsd = Math.mulDiv(aeroAmount, pAero, 1e18);
            return Math.mulDiv(aeroUsd, coreTotalSupply, totalUsd);
        }
        if (feed1.feed != address(0)) {
            verifySequencerUp(sequencerFeed);
            uint256 p1 = readChainlinkPriceX18(feed1);
            uint256 pAero = _readAeroPriceFromVaultOrRevert(coreVault, aeroFeed);
            uint256 totalIn1 = StrategyMathLib.quote0To1(vaultTotal0T2, sqrtPoolTwap) + vaultTotal1T2;
            uint256 totalUsd = Math.mulDiv(totalIn1, p1, 10 ** uint256(dec1));
            if (totalUsd == 0) return 0;
            uint256 aeroUsd = Math.mulDiv(aeroAmount, pAero, 1e18);
            return Math.mulDiv(aeroUsd, coreTotalSupply, totalUsd);
        }

        // Class C: Exotic pair with constructor-validated aeroHopPool bridging token0 or token1 to AERO or a Chainlink-fed bridge asset
        if (aeroHopPool == address(0)) revert UnpriceableExoticVault();
        int24 hopTwap30m = consultTwapTick(aeroHopPool, 1800);
        int24 hopTwap2h = consultTwapTick(aeroHopPool, TIER2_LONG_TWAP_WINDOW);
        if (absTickDiff(hopTwap30m, hopTwap2h) > TIER2_MAX_TWAP_DIVERGENCE_TICKS) {
            revert OraclePriceDeviationTooHigh(hopTwap30m, hopTwap2h);
        }
        uint160 sqrtHop = StrategyMathLib.getSqrtRatioAtTick(hopTwap30m);
        address hopT0 = ICLPool(aeroHopPool).token0();
        address hopT1 = ICLPool(aeroHopPool).token1();

        // Express entire vault in terms of whichever vault leg sits in aeroHopPool
        bool legIs0 = (hopT0 == token0 || hopT1 == token0);
        uint256 totalInLeg = legIs0
            ? (vaultTotal0T2 + StrategyMathLib.quote1To0(vaultTotal1T2, sqrtPoolTwap))
            : (StrategyMathLib.quote0To1(vaultTotal0T2, sqrtPoolTwap) + vaultTotal1T2);
        address legToken = legIs0 ? token0 : token1;

        // Convert totalInLeg -> hopPartner raw units
        uint256 totalInPartner = (hopT0 == legToken)
            ? StrategyMathLib.quote0To1(totalInLeg, sqrtHop)
            : StrategyMathLib.quote1To0(totalInLeg, sqrtHop);
        address partnerToken = (hopT0 == legToken) ? hopT1 : hopT0;

        if (partnerToken == aero) {
            return totalInPartner > 0 ? Math.mulDiv(aeroAmount, coreTotalSupply, totalInPartner) : 0;
        }
        if (hopPartnerFeed.feed == address(0)) revert UnpriceableExoticVault();
        verifySequencerUp(sequencerFeed);
        uint256 pPartner = readChainlinkPriceX18(hopPartnerFeed);
        uint256 pAeroC = _readAeroPriceFromVaultOrRevert(coreVault, aeroFeed);
        uint256 vaultUsd = Math.mulDiv(totalInPartner, pPartner, 10 ** uint256(hopPartnerFeed.tokenDecimals));
        if (vaultUsd == 0) return 0;
        uint256 aeroUsdC = Math.mulDiv(aeroAmount, pAeroC, 1e18);
        return Math.mulDiv(aeroUsdC, coreTotalSupply, vaultUsd);
    }

    error EarlyExitOracleUnavailable();

    struct EarlyExitCompReq {
        address vault;
        address pool;
        address token0;
        address token1;
        address aero;
        address weth;
        address aeroWethPool;
        address sequencerFeed;
        int24 baseLower;
        int24 baseUpper;
        uint128 probeLiq;
        FeedConfig feed0;
        FeedConfig feed1;
        FeedConfig aeroFeed;
        uint256 harmAero;
    }

    /// @notice Computes LP liquidity required to compensate early-exit forfeited AERO emissions (100% immune to slot0()).
    function computeEarlyExitCompLiq(EarlyExitCompReq memory r) public view returns (uint128 compLiq) {
        uint128 probeLiq = r.probeLiq < 1e12 ? 1e18 : r.probeLiq;

        if (tryVerifySequencerUp(r.sequencerFeed)) {
            uint256 pAero = tryReadAeroPriceFromVault(r.vault, r.aeroFeed);
            if (pAero > 0) {
                uint256 harmUsd = Math.mulDiv(r.harmAero * 102, pAero, 100 * 1e18, Math.Rounding.Ceil);
                (bool ok0, uint256 p0) = tryReadChainlinkPriceX18(r.feed0);
                (bool ok1, uint256 p1) = tryReadChainlinkPriceX18(r.feed1);
                if (ok0 && ok1) {
                    uint160 sqrtOracle = computeNormalizedSqrtPriceX96(
                        p0 * (10 ** uint256(r.feed1.tokenDecimals)), p1 * (10 ** uint256(r.feed0.tokenDecimals))
                    );
                    (uint256 o0, uint256 o1) =
                        StrategyMathLib.getAmountsForLiquidity(sqrtOracle, r.baseLower, r.baseUpper, probeLiq, false);
                    uint256 unitUsd = Math.mulDiv(o0, p0, 10 ** uint256(r.feed0.tokenDecimals))
                        + Math.mulDiv(o1, p1, 10 ** uint256(r.feed1.tokenDecimals));
                    if (unitUsd == 0) revert EarlyExitOracleUnavailable();
                    uint256 rawLiq = Math.mulDiv(harmUsd, probeLiq, unitUsd, Math.Rounding.Ceil);
                    return rawLiq > type(uint128).max ? type(uint128).max : uint128(rawLiq);
                }

                uint160 sqrtSafe = _safeTwapOrSpotSqrt(r.pool);
                (uint256 u0, uint256 u1) =
                    StrategyMathLib.getAmountsForLiquidity(sqrtSafe, r.baseLower, r.baseUpper, probeLiq, false);
                if (ok1) {
                    uint256 unitIn1Safe = StrategyMathLib.quote0To1(u0, sqrtSafe) + u1;
                    if (unitIn1Safe == 0) revert EarlyExitOracleUnavailable();
                    uint256 harmIn1 =
                        Math.mulDiv(harmUsd, 10 ** uint256(r.feed1.tokenDecimals), p1, Math.Rounding.Ceil);
                    uint256 rawLiq = Math.mulDiv(harmIn1, probeLiq, unitIn1Safe, Math.Rounding.Ceil);
                    return rawLiq > type(uint128).max ? type(uint128).max : uint128(rawLiq);
                }
                if (ok0) {
                    uint256 unitIn0Safe = u0 + StrategyMathLib.quote1To0(u1, sqrtSafe);
                    if (unitIn0Safe == 0) revert EarlyExitOracleUnavailable();
                    uint256 harmIn0 =
                        Math.mulDiv(harmUsd, 10 ** uint256(r.feed0.tokenDecimals), p0, Math.Rounding.Ceil);
                    uint256 rawLiq = Math.mulDiv(harmIn0, probeLiq, unitIn0Safe, Math.Rounding.Ceil);
                    return rawLiq > type(uint128).max ? type(uint128).max : uint128(rawLiq);
                }
            }
        }

        uint160 sqrtFallback = _safeTwapOrSpotSqrt(r.pool);
        (uint256 f0, uint256 f1) =
            StrategyMathLib.getAmountsForLiquidity(sqrtFallback, r.baseLower, r.baseUpper, probeLiq, false);
        uint256 unitIn1 = StrategyMathLib.quote0To1(f0, sqrtFallback) + f1;
        if (unitIn1 == 0) revert EarlyExitOracleUnavailable();

        uint256 harmWithMargin = Math.mulDiv(r.harmAero, 105, 100, Math.Rounding.Ceil);
        uint256 fallbackIn1;
        if (r.token1 == r.aero) {
            fallbackIn1 = harmWithMargin;
        } else if (r.token0 == r.aero) {
            fallbackIn1 = StrategyMathLib.quote0To1(harmWithMargin, sqrtFallback);
        } else if (r.aeroWethPool != address(0) && (r.token0 == r.weth || r.token1 == r.weth)) {
            (bool okAW, int24 awTick) = tryConsultTwapTick(r.aeroWethPool, 1800);
            uint160 sqrtAW;
            if (okAW) sqrtAW = StrategyMathLib.getSqrtRatioAtTick(awTick);
            else (sqrtAW,,,,,) = ICLPool(r.aeroWethPool).slot0();
            address aw0 = ICLPool(r.aeroWethPool).token0();
            uint256 wethAmt = (aw0 == r.aero)
                ? StrategyMathLib.quote0To1(harmWithMargin, sqrtAW)
                : StrategyMathLib.quote1To0(harmWithMargin, sqrtAW);
            fallbackIn1 = (r.token1 == r.weth) ? wethAmt : StrategyMathLib.quote0To1(wethAmt, sqrtFallback);
        } else {
            revert EarlyExitOracleUnavailable();
        }
        if (fallbackIn1 == 0) revert EarlyExitOracleUnavailable();
        uint256 liq = Math.mulDiv(fallbackIn1, probeLiq, unitIn1, Math.Rounding.Ceil);
        compLiq = liq > type(uint128).max ? type(uint128).max : uint128(liq);
    }

    /// @notice P11-M01 helper: reads `(unstreamedAero, hadLockedDeposit)` without pulling the 8-field struct decoder into callers.
    function readStreamCommitSnapshot(address coreVault)
        public
        view
        returns (uint128 unstreamedAero, bool hadLockedDeposit)
    {
        AeroStreamState memory st = ICoreVault(coreVault).getAeroStreamState();
        return (st.unstreamedAero, st.hadLockedDeposit);
    }

    /// @notice Compact 2-pass self-compound swap solver for `AutoCompoundVault` (keeps `AutoVaultDeployer` cleanly under EIP-170).
    function computeAutoCompoundSwap(
        address coreVault,
        address pool,
        uint256 bal0,
        uint256 bal1,
        bool onlyIfImbalanced
    ) public view returns (bool zeroForOne, uint256 swapIn, uint160 sqrtP) {
        (sqrtP,,,,,) = ICLPool(pool).slot0();
        (uint256 v0, uint256 v1, uint256 min0, uint256 min1) = underlyingAndMinUnitAtSqrtPrice(coreVault, sqrtP);
        if (onlyIfImbalanced) {
            bool under0 = v0 > 0 && v1 > 0 && (bal0 == 0 || StrategyMathLib.gtRatio(bal1 - bal1 / 50, bal0, v1, v0));
            bool under1 = v0 > 0 && v1 > 0 && (bal1 == 0 || StrategyMathLib.gtRatio(bal0 - bal0 / 50, bal1, v0, v1));
            if (!under0 && !under1) return (false, 0, sqrtP);
        }
        (zeroForOne, swapIn) = StrategyMathLib.computeSelfCompoundSwapWithReserve(
            bal0, bal1, v0, v1, sqrtP, ICLPool(pool).fee(), min0, min1
        );
    }

    function _safeTwapOrSpotSqrt(address pool) private view returns (uint160 sqrtP) {
        (bool ok5m, int24 t5m) = tryConsultTwapTick(pool, 300);
        if (ok5m) return StrategyMathLib.getSqrtRatioAtTick(t5m);
        (bool ok30m, int24 t30m) = tryConsultTwapTick(pool, 1800);
        if (ok30m) return StrategyMathLib.getSqrtRatioAtTick(t30m);
        (sqrtP,,,,,) = ICLPool(pool).slot0();
    }

    /// @notice P20-A1 Fix: requires 5m TWAP inside `[lower, upper)` when pool oracle is warm, blocking flash-swap OOR staking.
    function isTwap5mInRange(address pool, int24 lower, int24 upper) public view returns (bool) {
        (bool ok5m, int24 twap5m) = tryConsultTwapTick(pool, 300);
        return !ok5m || (twap5m >= lower && twap5m < upper);
    }

    struct SubBudgetReq {
        int24 baseLower;
        int24 baseUpper;
        int24 limitLower;
        int24 limitUpper;
        uint128 idle0;
        uint128 idle1;
        uint160 sqrtPriceX96;
        uint256 S;
        uint128 liqBase;
        uint128 liqLimit;
        uint256 amount0Desired;
        uint256 amount1Desired;
    }

    /// @notice Two-phase lossless-cut + monotonic bisection computing exact 4-bucket deposit sub-budgets.
    function computeSubBudgets(SubBudgetReq memory r)
        public
        pure
        returns (uint256 sHat, uint256 b0, uint256 b1, uint256 l0, uint256 l1, uint256 i0, uint256 i1)
    {
        (uint256 fullBase0, uint256 fullBase1) =
            StrategyMathLib.getAmountsForLiquidity(r.sqrtPriceX96, r.baseLower, r.baseUpper, r.liqBase, true);
        uint256 fullLim0;
        uint256 fullLim1;
        if (r.liqLimit > 0) {
            (fullLim0, fullLim1) =
                StrategyMathLib.getAmountsForLiquidity(r.sqrtPriceX96, r.limitLower, r.limitUpper, r.liqLimit, true);
        }
        uint256 full0 = fullBase0 + fullLim0 + uint256(r.idle0);
        uint256 full1 = fullBase1 + fullLim1 + uint256(r.idle1);

        uint256 s0 = full0 > 0 ? Math.mulDiv(r.amount0Desired, r.S, full0) : type(uint256).max;
        uint256 s1 = full1 > 0 ? Math.mulDiv(r.amount1Desired, r.S, full1) : type(uint256).max;
        sHat = s0 < s1 ? s0 : s1;
        if (sHat == 0 || sHat == type(uint256).max) return (0, 0, 0, 0, 0, 0, 0);

        if (r.liqBase > 0) {
            uint256 maxSBase = Math.mulDiv(type(uint128).max, r.S, r.liqBase);
            if (sHat > maxSBase) sHat = maxSBase;
        }
        if (r.liqLimit > 0) {
            uint256 maxSLim = Math.mulDiv(type(uint128).max, r.S, r.liqLimit);
            if (sHat > maxSLim) sHat = maxSLim;
        }
        if (r.idle0 > 0) {
            uint256 maxSIdle0 = Math.mulDiv(uint256(type(uint128).max) - uint256(r.idle0), r.S, r.idle0);
            if (sHat > maxSIdle0) sHat = maxSIdle0;
        }
        if (r.idle1 > 0) {
            uint256 maxSIdle1 = Math.mulDiv(uint256(type(uint128).max) - uint256(r.idle1), r.S, r.idle1);
            if (sHat > maxSIdle1) sHat = maxSIdle1;
        }
        if (sHat == 0) return (0, 0, 0, 0, 0, 0, 0);

        uint256 lo;
        uint256 hi = sHat;
        uint256 cand = sHat;
        uint256 bestB0;
        uint256 bestB1;
        uint256 bestL0;
        uint256 bestL1;
        uint256 bestI0;
        uint256 bestI1;

        for (uint8 iter = 0; iter < 96; ++iter) {
            (bool ok, uint256 cut, uint256 prop, uint256[6] memory amts) = _evalSubBudgetsStep(r, cand);
            if (ok) {
                lo = cand;
                bestB0 = amts[0];
                bestB1 = amts[1];
                bestL0 = amts[2];
                bestL1 = amts[3];
                bestI0 = amts[4];
                bestI1 = amts[5];
                if (hi <= lo || hi - lo <= hi / 10_000) {
                    return (lo, bestB0, bestB1, bestL0, bestL1, bestI0, bestI1);
                }
                uint256 diff = hi - lo;
                cand = lo + (diff >> 1) + (diff & 1);
                continue;
            }

            if (cut < hi) hi = cut;
            if (hi <= lo) {
                return (lo, bestB0, bestB1, bestL0, bestL1, bestI0, bestI1);
            }

            if (iter == 0) {
                cand = hi;
            } else if (iter == 1 && lo == 0 && prop < hi && prop > 0) {
                cand = prop;
            } else {
                uint256 diff = hi - lo;
                cand = lo + (diff >> 1) + (diff & 1);
            }
            if (cand == 0) break;
        }
        return (lo, bestB0, bestB1, bestL0, bestL1, bestI0, bestI1);
    }

    function _evalSubBudgetsStep(SubBudgetReq memory r, uint256 cand)
        private
        pure
        returns (bool ok, uint256 cut, uint256 prop, uint256[6] memory amts)
    {
        uint256 targetBase256 = Math.mulDiv(r.liqBase, cand, r.S, Math.Rounding.Ceil);
        if (targetBase256 > type(uint128).max) return (false, cand > 0 ? cand - 1 : 0, cand / 2, amts);
        uint128 targetBase = uint128(targetBase256);
        (amts[0], amts[1]) =
            StrategyMathLib.getAmountsForLiquidity(r.sqrtPriceX96, r.baseLower, r.baseUpper, targetBase, true);

        uint128 targetLim;
        if (r.liqLimit > 0) {
            uint256 targetLim256 = Math.mulDiv(r.liqLimit, cand, r.S, Math.Rounding.Ceil);
            if (targetLim256 > type(uint128).max) return (false, cand > 0 ? cand - 1 : 0, cand / 2, amts);
            targetLim = uint128(targetLim256);
            (amts[2], amts[3]) =
                StrategyMathLib.getAmountsForLiquidity(r.sqrtPriceX96, r.limitLower, r.limitUpper, targetLim, true);
        }
        amts[4] = Math.mulDiv(r.idle0, cand, r.S, Math.Rounding.Ceil);
        amts[5] = Math.mulDiv(r.idle1, cand, r.S, Math.Rounding.Ceil);

        uint256 req0 = amts[0] + amts[2] + amts[4];
        uint256 req1 = amts[1] + amts[3] + amts[5];
        if (req0 <= r.amount0Desired && req1 <= r.amount1Desired) {
            return (true, cand, cand, amts);
        }

        cut = cand > 0 ? cand - 1 : 0;
        prop = cand;
        if (req0 > r.amount0Desired) {
            uint256 c0 = _losslessLegCut(
                amts[0], amts[2], amts[4], targetBase, targetLim, r.liqBase, r.liqLimit, r.idle0, r.amount0Desired, r.S
            );
            if (c0 < cut) cut = c0;
            uint256 p0 = Math.mulDiv(cand, r.amount0Desired, req0);
            if (p0 < prop) prop = p0;
        }
        if (req1 > r.amount1Desired) {
            uint256 c1 = _losslessLegCut(
                amts[1], amts[3], amts[5], targetBase, targetLim, r.liqBase, r.liqLimit, r.idle1, r.amount1Desired, r.S
            );
            if (c1 < cut) cut = c1;
            uint256 p1 = Math.mulDiv(cand, r.amount1Desired, req1);
            if (p1 < prop) prop = p1;
        }
    }

    function _losslessLegCut(
        uint256 bAmt,
        uint256 lAmt,
        uint256 iAmt,
        uint128 tb,
        uint128 tl,
        uint128 liqBase,
        uint128 liqLimit,
        uint128 idle,
        uint256 desired,
        uint256 S
    ) private pure returns (uint256 cut) {
        uint256 excess = (bAmt + lAmt + iAmt) - desired;
        uint8 active = (bAmt > 0 ? 1 : 0) + (lAmt > 0 ? 1 : 0) + (iAmt > 0 ? 1 : 0);
        if (active == 1) {
            if (iAmt > 0) {
                return iAmt > excess ? Math.mulDiv(iAmt - excess, S, idle) : 0;
            }
            if (bAmt > 0) {
                if (bAmt <= excess || tb == 0) return 0;
                uint256 u = bAmt <= 2 ? uint256(tb) - 1 : Math.mulDiv(tb, bAmt - excess, bAmt - 2);
                if (u >= tb) u = uint256(tb) - 1;
                return Math.mulDiv(u, S, liqBase);
            }
            if (lAmt > 0) {
                if (lAmt <= excess || tl == 0) return 0;
                uint256 u = lAmt <= 2 ? uint256(tl) - 1 : Math.mulDiv(tl, lAmt - excess, lAmt - 2);
                if (u >= tl) u = uint256(tl) - 1;
                return Math.mulDiv(u, S, liqLimit);
            }
        }
        if (bAmt > 0 && tb > 0) {
            uint256 c = Math.mulDiv(uint256(tb) - 1, S, liqBase);
            if (c > cut) cut = c;
        }
        if (lAmt > 0 && tl > 0) {
            uint256 c = Math.mulDiv(uint256(tl) - 1, S, liqLimit);
            if (c > cut) cut = c;
        }
        if (iAmt > 0) {
            uint256 c = Math.mulDiv(iAmt - 1, S, idle);
            if (c > cut) cut = c;
        }
    }

    /// @notice P24-A1 Fix: enforces a tight 5m TWAP spot guard on rebalance entry/exit when 5m TWAP is warm,
    ///         blocking lagging-30m-TWAP pre-call pushes and in-range direct-pool front-runs.
    function checkRebalanceTwap5m(address pool, int24 spotTick, int24 maxDiff) public view returns (bool) {
        (bool ok5m, int24 twap5m) = tryConsultTwapTick(pool, AUCTION_SHORT_TWAP_WINDOW);
        if (!ok5m) return true;
        return absTickDiff(spotTick, twap5m) <= maxDiff;
    }

    /// @notice P12/P14 Fix: propagates per-account epoch-scoped locked, harm-locked & same-block deposit taint on transfers.
    function propagateTaint(
        mapping(address => LockTaint) storage lockTaint,
        uint64 curEpoch,
        address from,
        address to,
        uint256 value
    ) public {
        LockTaint storage ft = lockTaint[from];
        if (ft.lockedEpoch == curEpoch && (ft.lockedShares > 0 || ft.harmLockedShares > 0)) {
            LockTaint storage tt = lockTaint[to];
            if (tt.lockedEpoch != curEpoch) {
                tt.lockedEpoch = curEpoch;
                tt.lockedShares = 0;
                tt.harmLockedShares = 0;
            }
            if (ft.lockedShares > 0) {
                uint256 moved = value < ft.lockedShares ? value : ft.lockedShares;
                ft.lockedShares -= moved;
                tt.lockedShares += moved;
            }
            if (ft.harmLockedShares > 0) {
                uint256 movedH = value < ft.harmLockedShares ? value : ft.harmLockedShares;
                ft.harmLockedShares -= movedH;
                tt.harmLockedShares += movedH;
            }
        }
        uint64 curBlk = uint64(block.number);
        if (ft.sameBlock == curBlk && ft.sameBlockShares > 0) {
            uint256 movedSb = value < ft.sameBlockShares ? value : ft.sameBlockShares;
            ft.sameBlockShares -= movedSb;
            LockTaint storage tt = lockTaint[to];
            if (tt.sameBlock != curBlk) {
                tt.sameBlock = curBlk;
                tt.sameBlockShares = movedSb;
            } else {
                tt.sameBlockShares += movedSb;
            }
        }
    }
}
