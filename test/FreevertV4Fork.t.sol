// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {BaseAddresses} from "../src/BaseAddresses.sol";
import {ICLPool, ICLSwapCallback} from "../src/interfaces/IAeroCL.sol";
import {ICLGauge} from "../src/interfaces/IAeroGaugeAndTape.sol";
import {
    ActiveYieldState,
    FeedConfig,
    ICoreVault,
    OracleTier,
    PositionState,
    StrategyParams,
    VaultDeploymentArgs,
    YieldModeConfig
} from "../src/interfaces/IAeroALM.sol";
import {MetaVaultTelemetryLib} from "../src/libraries/MetaVaultTelemetryLib.sol";
import {StrategyMathLib} from "../src/libraries/StrategyMathLib.sol";
import {VolOracleLib} from "../src/libraries/VolOracleLib.sol";

import {CoreVaultLogicV4Lib} from "../src/v4/CoreVaultLogicV4Lib.sol";
import {CoreVaultV4} from "../src/v4/CoreVaultV4.sol";
import {VolOracleV4Lib} from "../src/v4/VolOracleV4Lib.sol";
import {MetaVaultV4TelemetryLib} from "../src/v4/MetaVaultV4TelemetryLib.sol";
import {EthBtcMetaVaultV4} from "../src/v4/EthBtcMetaVaultV4.sol";
import {UsdcMetaVaultV4} from "../src/v4/UsdcMetaVaultV4.sol";

import {Id, IMorpho, MarketParams, MorphoBaseAddresses, Position} from "../src/lending/IMorphoBlue.sol";
import {FreevertMetaOracle} from "../src/lending/FreevertMetaOracle.sol";
import {SelfRepayMathLib} from "../src/lending/SelfRepayMathLib.sol";
import {FreevertSelfRepayController} from "../src/lending/FreevertSelfRepayController.sol";

contract V4PoolSwapper is ICLSwapCallback {
    function swapExactIn(address pool, bool zeroForOne, uint256 amountIn) external returns (uint256 amountOut) {
        uint160 limit = zeroForOne ? 4295128740 : 1461446703485210103287273052203988822378723970341;
        return swapToSqrtLimit(pool, zeroForOne, amountIn, limit);
    }

    function swapToSqrtLimit(address pool, bool zeroForOne, uint256 amountIn, uint160 sqrtPriceLimitX96)
        public
        returns (uint256 amountOut)
    {
        address tokIn = zeroForOne ? ICLPool(pool).token0() : ICLPool(pool).token1();
        address tokOut = zeroForOne ? ICLPool(pool).token1() : ICLPool(pool).token0();
        IERC20(tokIn).transferFrom(msg.sender, address(this), amountIn);
        uint256 beforeOut = IERC20(tokOut).balanceOf(msg.sender);
        ICLPool(pool).swap(msg.sender, zeroForOne, int256(amountIn), sqrtPriceLimitX96, abi.encode(pool));
        amountOut = IERC20(tokOut).balanceOf(msg.sender) - beforeOut;
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external override {
        address pool = abi.decode(data, (address));
        require(msg.sender == pool, "ONLY_POOL");
        if (amount0Delta > 0) IERC20(ICLPool(pool).token0()).transfer(pool, uint256(amount0Delta));
        if (amount1Delta > 0) IERC20(ICLPool(pool).token1()).transfer(pool, uint256(amount1Delta));
    }
}

/// @title FreevertV4ForkTest
/// @notice Comprehensive live Base Mainnet fork verification of the full Freevert v4 architecture + Morpho Self-Repay.
contract FreevertV4ForkTest is Test {
    IMorpho internal constant MORPHO = IMorpho(MorphoBaseAddresses.MORPHO_BLUE);

    V4PoolSwapper internal swapper;

    CoreVaultV4 internal ethBtcCl1;
    CoreVaultV4 internal ethBtcCl10;
    CoreVaultV4 internal ethUsdcCl50;
    CoreVaultV4 internal ethUsdcCl100;
    CoreVaultV4 internal btcUsdcCl50;
    CoreVaultV4 internal btcUsdcCl100;

    EthBtcMetaVaultV4 internal ethBtcMeta;
    UsdcMetaVaultV4 internal usdcMeta;

    FreevertMetaOracle internal oracleUsdcMeta;
    FreevertMetaOracle internal oracleEthBtcUsdc;
    FreevertMetaOracle internal oracleEthBtcWeth;
    FreevertSelfRepayController internal controller;

    Id internal mIdUsdcMeta;
    Id internal mIdEthBtcUsdc;
    Id internal mIdEthBtcWeth;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal lender = makeAddr("lender");
    address internal keeper = makeAddr("keeper");
    address internal attacker = makeAddr("attacker");

    function _feedEth() internal pure returns (FeedConfig memory) {
        return FeedConfig({feed: BaseAddresses.FEED_ETH_USD, feedDecimals: 8, tokenDecimals: 18, maxStaleness: 4_500});
    }

    function _feedBtc() internal pure returns (FeedConfig memory) {
        return FeedConfig({feed: BaseAddresses.FEED_CBBTC_USD, feedDecimals: 8, tokenDecimals: 8, maxStaleness: 4_500});
    }

    function _feedUsdc() internal pure returns (FeedConfig memory) {
        return FeedConfig({feed: BaseAddresses.FEED_USDC_USD, feedDecimals: 8, tokenDecimals: 6, maxStaleness: 90_000});
    }

    function _feedAero() internal pure returns (FeedConfig memory) {
        return FeedConfig({feed: BaseAddresses.FEED_AERO_USD, feedDecimals: 8, tokenDecimals: 18, maxStaleness: 90_000});
    }

    function _deployCoreV4(
        address pool,
        int24 halfWidth,
        int24 maxDev,
        uint16 maxSlip,
        bool straddle,
        int24 deadband,
        uint32 driftCap,
        string memory name,
        string memory sym
    ) internal returns (CoreVaultV4) {
        address t0 = ICLPool(pool).token0();
        address t1 = ICLPool(pool).token1();
        FeedConfig memory f0 = t0 == BaseAddresses.WETH ? _feedEth() : (t0 == BaseAddresses.CBBTC ? _feedBtc() : _feedUsdc());
        FeedConfig memory f1 = t1 == BaseAddresses.WETH ? _feedEth() : (t1 == BaseAddresses.CBBTC ? _feedBtc() : _feedUsdc());
        address gauge = ICLPool(pool).gauge();

        VaultDeploymentArgs memory args = VaultDeploymentArgs({
            factory: 0xb4791D48De8C32F1379a047c89b63a6B34233c82, // Live immutable Base VaultFactory (canonicalFeeds)
            clFactory: BaseAddresses.CL_FACTORY,
            nft: BaseAddresses.NFT,
            gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
            pool: pool,
            gauge: gauge,
            aero: BaseAddresses.AERO,
            weth: BaseAddresses.WETH,
            usdc: BaseAddresses.USDC,
            aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
            aeroUsdcPool: BaseAddresses.POOL_AERO_USDC_CL100,
            sequencerUptimeFeed: BaseAddresses.SEQ_UPTIME_FEED,
            feed0: f0,
            feed1: f1,
            aeroFeed: _feedAero(),
            hopPartnerFeed: _feedEth(),
            oracleTier: OracleTier.TIER_1_DUAL_ORACLE,
            params: StrategyParams({
                halfWidthTicks: halfWidth,
                twapWindow: 1800,
                maxDeviationTicks: maxDev,
                cooldown: 900,
                maxSwapBps: 8000,
                maxSlippageBps: maxSlip,
                skewK: 0,
                yieldMode: YieldModeConfig.AUTO,
                aeroHopPool: address(0),
                crashDelay: 0,
                crashVelocityTicks: 0
            }),
            name: name,
            symbol: sym
        });

        CoreVaultLogicV4Lib.V4Config memory v4c = CoreVaultLogicV4Lib.V4Config({
            singleSidedTrailing: true,
            straddleSingleTick: straddle,
            trailDeadbandTicks: deadband,
            driftCapDuration: driftCap
        });
        return new CoreVaultV4(args, v4c);
    }

    function setUp() public {
        string memory rpc = vm.envOr("BASE_FORK_RPC_URL", string("https://base-rpc.publicnode.com"));
        vm.createSelectFork(rpc, 62_640_191);
        vm.roll(block.number + 75);
        vm.warp(block.timestamp + 150);

        swapper = new V4PoolSwapper();

        // Deploy all 6 v4 CoreVaults:
        // ETH/BTC ±1.0% (100t), 25t deadband, 12h 80/20 drift cap
        ethBtcCl1 = _deployCoreV4(
            BaseAddresses.POOL_WETH_CBBTC_CL1, 100, 40, 75, false, 25, 43_200, "Freevert v4 ETH/BTC CL1", "fv4-EB-1"
        );
        ethBtcCl10 = _deployCoreV4(
            BaseAddresses.POOL_WETH_CBBTC_CL10, 100, 40, 75, false, 25, 43_200, "Freevert v4 ETH/BTC CL10", "fv4-EB-10"
        );
        // ETH/USDC & BTC/USDC ±2.0% (200t), 50t deadband, CL50 strict zero-swap SS, CL100 1-tick straddle
        ethUsdcCl50 = _deployCoreV4(
            BaseAddresses.POOL_WETH_USDC_CL50, 200, 50, 75, false, 50, 43_200, "Freevert v4 ETH/USDC CL50", "fv4-EU-50"
        );
        ethUsdcCl100 = _deployCoreV4(
            BaseAddresses.POOL_WETH_USDC_CL100, 200, 50, 80, true, 50, 43_200, "Freevert v4 ETH/USDC CL100", "fv4-EU-100"
        );
        btcUsdcCl50 = _deployCoreV4(
            BaseAddresses.POOL_USDC_CBBTC_CL50, 200, 50, 75, false, 50, 43_200, "Freevert v4 BTC/USDC CL50", "fv4-BU-50"
        );
        btcUsdcCl100 = _deployCoreV4(
            BaseAddresses.POOL_USDC_CBBTC_CL100, 200, 50, 80, true, 50, 43_200, "Freevert v4 BTC/USDC CL100", "fv4-BU-100"
        );

        ethBtcMeta = new EthBtcMetaVaultV4(
            EthBtcMetaVaultV4.InitParams({
                clFactory: BaseAddresses.CL_FACTORY,
                gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
                usdc: BaseAddresses.USDC,
                weth: BaseAddresses.WETH,
                cbbtc: BaseAddresses.CBBTC,
                aero: BaseAddresses.AERO,
                sequencerFeed: BaseAddresses.SEQ_UPTIME_FEED,
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: [address(ethBtcCl1), address(ethBtcCl10)],
                initialActiveIndex: 1, // Start in CL10
                feedEth: _feedEth(),
                feedBtc: _feedBtc(),
                feedUsdc: _feedUsdc(),
                feedAero: _feedAero()
            })
        );

        usdcMeta = new UsdcMetaVaultV4(
            UsdcMetaVaultV4.InitParams({
                clFactory: BaseAddresses.CL_FACTORY,
                gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
                usdc: BaseAddresses.USDC,
                weth: BaseAddresses.WETH,
                cbbtc: BaseAddresses.CBBTC,
                aero: BaseAddresses.AERO,
                sequencerFeed: BaseAddresses.SEQ_UPTIME_FEED,
                bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
                bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
                bridgeWethCbBtc: BaseAddresses.POOL_WETH_CBBTC_CL1,
                bridgeWethCbBtcAlt: BaseAddresses.POOL_WETH_CBBTC_CL10,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                candidateCoreVaults: [
                    address(ethUsdcCl50), address(ethUsdcCl100), address(btcUsdcCl50), address(btcUsdcCl100)
                ],
                initialActiveIndex: 0, // Start in ETH/USDC CL50
                feedEth: _feedEth(),
                feedBtc: _feedBtc(),
                feedUsdc: _feedUsdc(),
                feedAero: _feedAero()
            })
        );

        // Deploy v4 Morpho Oracles + Self-Repay Controller
        oracleUsdcMeta = new FreevertMetaOracle(
            address(usdcMeta), BaseAddresses.USDC, _feedUsdc(), BaseAddresses.SEQ_UPTIME_FEED, 100
        );
        oracleEthBtcUsdc = new FreevertMetaOracle(
            address(ethBtcMeta), BaseAddresses.USDC, _feedUsdc(), BaseAddresses.SEQ_UPTIME_FEED, 100
        );
        oracleEthBtcWeth = new FreevertMetaOracle(
            address(ethBtcMeta), BaseAddresses.WETH, _feedEth(), BaseAddresses.SEQ_UPTIME_FEED, 100
        );

        controller = new FreevertSelfRepayController(
            MorphoBaseAddresses.MORPHO_BLUE,
            BaseAddresses.USDC,
            BaseAddresses.WETH,
            address(usdcMeta),
            address(ethBtcMeta),
            MorphoBaseAddresses.ADAPTIVE_CURVE_IRM,
            address(oracleUsdcMeta),
            address(oracleEthBtcUsdc),
            address(oracleEthBtcWeth),
            MorphoBaseAddresses.LLTV_860,
            MorphoBaseAddresses.LLTV_770,
            MorphoBaseAddresses.LLTV_860
        );
        mIdUsdcMeta = controller.MARKET_ID_USDC_META();
        mIdEthBtcUsdc = controller.MARKET_ID_ETHBTC_USDC();
        mIdEthBtcWeth = controller.MARKET_ID_ETHBTC_WETH();

        // Create Morpho markets & seed lending liquidity
        MORPHO.createMarket(controller.marketParamsOf(mIdUsdcMeta));
        MORPHO.createMarket(controller.marketParamsOf(mIdEthBtcUsdc));
        MORPHO.createMarket(controller.marketParamsOf(mIdEthBtcWeth));

        deal(BaseAddresses.USDC, lender, 500_000e6);
        deal(BaseAddresses.WETH, lender, 200 ether);
        vm.startPrank(lender);
        IERC20(BaseAddresses.USDC).approve(address(MORPHO), type(uint256).max);
        IERC20(BaseAddresses.WETH).approve(address(MORPHO), type(uint256).max);
        MORPHO.supply(controller.marketParamsOf(mIdUsdcMeta), 200_000e6, 0, lender, "");
        MORPHO.supply(controller.marketParamsOf(mIdEthBtcUsdc), 200_000e6, 0, lender, "");
        MORPHO.supply(controller.marketParamsOf(mIdEthBtcWeth), 100 ether, 0, lender, "");
        vm.stopPrank();
    }

    function _seedCoreDirect(CoreVaultV4 cv, uint256 a0, uint256 a1, address who) internal returns (uint256 sh) {
        deal(cv.TOKEN0(), who, a0);
        deal(cv.TOKEN1(), who, a1);
        vm.startPrank(who);
        IERC20(cv.TOKEN0()).approve(address(cv), a0);
        IERC20(cv.TOKEN1()).approve(address(cv), a1);
        (sh,,) = cv.deposit(a0, a1, 1, who);
        vm.stopPrank();
    }

    function _pushPoolToTick(address pool, int24 targetTick, bool pushDown) internal {
        // Iteratively swap in pool until spot tick passes targetTick (sized gently per pool depth)
        address tokIn = pushDown ? ICLPool(pool).token0() : ICLPool(pool).token1();
        uint256 step;
        if (pool == BaseAddresses.POOL_WETH_USDC_CL100) {
            step = pushDown ? 30 ether : 60_000e6;
        } else {
            step = tokIn == BaseAddresses.WETH ? 400 ether : (tokIn == BaseAddresses.CBBTC ? 15e8 : 2_000_000e6);
        }
        for (uint256 i = 0; i < 20; ++i) {
            (, int24 curTick,,,,) = ICLPool(pool).slot0();
            if (pushDown && curTick <= targetTick) break;
            if (!pushDown && curTick >= targetTick) break;
            deal(tokIn, attacker, step);
            vm.startPrank(attacker);
            IERC20(tokIn).approve(address(swapper), step);
            swapper.swapExactIn(pool, pushDown, step);
            vm.stopPrank();
        }
        (, int24 finalTick,,,,) = ICLPool(pool).slot0();
        if (pushDown) assertLe(finalTick, targetTick, "pool failed to move below targetTick");
        else assertGe(finalTick, targetTick, "pool failed to move above targetTick");
    }

    function _mockFeedAtPoolSpot(address pool) internal {
        // Keep Chainlink ETH/BTC ratio consistent with pushed spot tick during large fork move tests
        (, int24 tick,,,,) = ICLPool(pool).slot0();
        uint160 sqrtP = _sqrtAtTick(tick);
        // price1Per0 = (sqrtP^2 / 2^192). For WETH(t0,18) / cbBTC(t1,8):
        // pEth/pBtc = (price1Per0) * 1e10 -> pEth = pBtc * sqrtP^2 * 1e10 / 2^192
        uint256 pBtc = 90_000e8;
        uint256 pEth;
        if (ICLPool(pool).token0() == BaseAddresses.WETH && ICLPool(pool).token1() == BaseAddresses.CBBTC) {
            uint256 p1 = Math.mulDiv(uint256(sqrtP) * uint256(sqrtP), 1e18, uint256(1) << 192);
            pEth = Math.mulDiv(pBtc, p1, 1e8);
            vm.mockCall(
                BaseAddresses.FEED_ETH_USD,
                abi.encodeWithSignature("latestRoundData()"),
                abi.encode(uint80(1), int256(pEth), block.timestamp, block.timestamp, uint80(1))
            );
            vm.mockCall(
                BaseAddresses.FEED_CBBTC_USD,
                abi.encodeWithSignature("latestRoundData()"),
                abi.encode(uint80(1), int256(pBtc), block.timestamp, block.timestamp, uint80(1))
            );
        } else if (ICLPool(pool).token0() == BaseAddresses.WETH && ICLPool(pool).token1() == BaseAddresses.USDC) {
            uint256 p1 = Math.mulDiv(uint256(sqrtP) * uint256(sqrtP), 1e20, uint256(1) << 192);
            vm.mockCall(
                BaseAddresses.FEED_ETH_USD,
                abi.encodeWithSignature("latestRoundData()"),
                abi.encode(uint80(1), int256(p1), block.timestamp, block.timestamp, uint80(1))
            );
        }
    }

    function _sqrtAtTick(int24 tick) internal pure returns (uint160) {
        // Exact Uniswap v3 TickMath.getSqrtRatioAtTick via StrategyMathLib
        // Delegate to pure helper
        uint256 absTick = tick < 0 ? uint256(-int256(tick)) : uint256(int256(tick));
        uint256 ratio = (absTick & 0x1) != 0 ? 0xfffcb933bd6fad37aa2d162d1a594001 : 0x100000000000000000000000000000000;
        if ((absTick & 0x2) != 0) ratio = (ratio * 0xfff97272373d413259a46990580e213a) >> 128;
        if ((absTick & 0x4) != 0) ratio = (ratio * 0xfff2e50f5f656932ef12357cf3c7fdcc) >> 128;
        if ((absTick & 0x8) != 0) ratio = (ratio * 0xffe5caca7e10e4e61c3624eaa0941cd0) >> 128;
        if ((absTick & 0x10) != 0) ratio = (ratio * 0xffcb9843d60f6159c9db58835c926644) >> 128;
        if ((absTick & 0x20) != 0) ratio = (ratio * 0xff973b41fa98c081472e6896dfb254c0) >> 128;
        if ((absTick & 0x40) != 0) ratio = (ratio * 0xff2ea16466c96a3843ec78b326b52861) >> 128;
        if ((absTick & 0x80) != 0) ratio = (ratio * 0xfe5dee046a99a2a811c461f1969c3053) >> 128;
        if ((absTick & 0x100) != 0) ratio = (ratio * 0xfcbe86c7900a88aedcffc83b479aa3a4) >> 128;
        if ((absTick & 0x200) != 0) ratio = (ratio * 0xf987a7253ac413176f2b074cf7815e54) >> 128;
        if ((absTick & 0x400) != 0) ratio = (ratio * 0xf3392b0822b70005940c7a398e4b70f3) >> 128;
        if ((absTick & 0x800) != 0) ratio = (ratio * 0xe7159475a2c29b7443b29c7fa6e889d9) >> 128;
        if ((absTick & 0x1000) != 0) ratio = (ratio * 0xd097f3bdfd2022b8845ad8f792aa5825) >> 128;
        if ((absTick & 0x2000) != 0) ratio = (ratio * 0xa9f746462d870fdf8a65dc1f90e061e5) >> 128;
        if ((absTick & 0x4000) != 0) ratio = (ratio * 0x70d869a156d2a1b890bb3df62baf32f7) >> 128;
        if ((absTick & 0x8000) != 0) ratio = (ratio * 0x31be135f97d08fd981231505542fcfa6) >> 128;
        if ((absTick & 0x10000) != 0) ratio = (ratio * 0x9aa508b5b7a84e1c677de54f3e99bc9) >> 128;
        if ((absTick & 0x20000) != 0) ratio = (ratio * 0x5d6af8dedb81196699c329225ee604) >> 128;
        if ((absTick & 0x40000) != 0) ratio = (ratio * 0x2216e584f5fa1ea926041bedfe98) >> 128;
        if ((absTick & 0x80000) != 0) ratio = (ratio * 0x48a170391f7dc42444e8fa2) >> 128;
        if (tick > 0) ratio = type(uint256).max / ratio;
        return uint160((ratio >> 32) + (ratio % (1 << 32) == 0 ? 0 : 1));
    }

    function _letTwapSettle(address pool, uint256 secs) internal {
        vm.warp(block.timestamp + secs);
        vm.roll(block.number + secs);
        _mockFeedAtPoolSpot(pool);
    }

    /*//////////////////////////////////////////////////////////////
              1. ZERO-SWAP SINGLE-SIDED TRAILING & ORACLE ANCHOR
    //////////////////////////////////////////////////////////////*/

    function test_CoreVaultV4_ZeroSwapSingleSidedTrailingBelowAndAbove() public {
        _seedCoreDirect(ethBtcCl10, 2 ether, 8e6, alice);
        PositionState memory p0 = ethBtcCl10.getPositionState();
        assertTrue(ICLGauge(ethBtcCl10.GAUGE()).stakedContains(address(ethBtcCl10), p0.mainTokenId), "genesis staked");

        // Push spot BELOW baseLower - 40t
        address pool = ethBtcCl10.POOL();
        _pushPoolToTick(pool, p0.baseLower - 45, true);
        _letTwapSettle(pool, 1_900); // > 30m TWAP + 15m cooldown + 70 blocks

        (bool ready, string memory why) = ethBtcCl10.canRebalance();
        assertTrue(ready, why);

        vm.recordLogs();
        (int24 newLo, int24 newHi, uint128 newLiq) = ethBtcCl10.rebalance(address(0), "");
        assertGt(newLiq, 1_000, "minted liq");
        (, int24 spotNow,,,,) = ICLPool(pool).slot0();
        assertGt(newLo, spotNow, "below trail must be strictly single-sided above spot");
        assertEq(newHi - newLo, 200, "full width preserved (2 * 100t)");

        // Verify live Aerodrome CLGauge accepted single-sided adjacent NFT!
        PositionState memory p1 = ethBtcCl10.getPositionState();
        assertTrue(ICLGauge(ethBtcCl10.GAUGE()).stakedContains(address(ethBtcCl10), p1.mainTokenId), "single-sided staked");

        // Verify Rebalanced event logged swapAmountIn == 0 (TRUE ZERO-SWAP!)
        bytes32 sig = keccak256("Rebalanced(address,address,int24,int24,uint128,uint128,uint256,uint256)");
        bool foundEvt;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == sig) {
                (,,,, uint256 swapIn, uint256 swapOut) =
                    abi.decode(logs[i].data, (int24, int24, uint128, uint128, uint256, uint256));
                assertEq(swapIn, 0, "Zero-swap below trail must have swapAmountIn == 0");
                assertEq(swapOut, 0, "Zero-swap below trail must have swapAmountOut == 0");
                foundEvt = true;
            }
        }
        assertTrue(foundEvt, "Rebalanced event must be emitted");

        // After cooldown without price moving, must NOT excessLim ping-pong!
        _letTwapSettle(pool, 1_000);
        (bool readyAfter, string memory whyAfter) = ethBtcCl10.canRebalance();
        assertFalse(readyAfter, "must not excessLim ping-pong after zero-swap trail");
        assertEq(keccak256(bytes(whyAfter)), keccak256(bytes("WITHIN_TRAIL_DEADBAND")));

        // Now push spot UP across the entire range and ABOVE newHi + 40t (converts to 100% token1!)
        _pushPoolToTick(pool, newHi + 45, false);
        _letTwapSettle(pool, 1_900);

        (bool readyUp, string memory whyUp) = ethBtcCl10.canRebalance();
        assertTrue(readyUp, whyUp);
        (int24 upLo, int24 upHi, uint128 upLiq) = ethBtcCl10.rebalance(address(0), "");
        assertGt(upLiq, 1_000, "above trail minted liq");
        (, int24 spotUp,,,,) = ICLPool(pool).slot0();
        assertLe(upHi, spotUp, "above trail must be strictly single-sided below spot");
        assertEq(upHi - upLo, 200, "above trail width preserved");
        assertTrue(
            ICLGauge(ethBtcCl10.GAUGE()).stakedContains(address(ethBtcCl10), ethBtcCl10.getPositionState().mainTokenId),
            "above single-sided staked"
        );
    }

    function test_CoreVaultV4_PushAndPlaceFlashManipulationBlocked() public {
        // 1. Pure math check on oracle-anchored placement:
        //    Flash-push below: spot=-1000, twap=-900, cl=-850 -> newLower MUST anchor >= -850!
        (int24 loDown, int24 hiDown) =
            CoreVaultLogicV4Lib.computeOracleAnchoredSingleSidedRange(-1000, -900, -850, 10, 100, -1, false);
        assertGe(loDown, -850, "below push-and-place blocked by Chainlink/TWAP anchor");
        assertEq(hiDown - loDown, 200);

        //    Flash-push above: spot=+1000, twap=+900, cl=+850 -> newUpper MUST anchor <= +850!
        (int24 loUp, int24 hiUp) =
            CoreVaultLogicV4Lib.computeOracleAnchoredSingleSidedRange(1000, 900, 850, 10, 100, 1, false);
        assertLe(hiUp, 850, "above push-and-place blocked by Chainlink/TWAP anchor");
        assertEq(hiUp - loUp, 200);

        // 2. Live fork flash-push check: single-block swap out-of-range MUST be rejected!
        _seedCoreDirect(ethBtcCl10, 2 ether, 8e6, alice);
        vm.roll(block.number + 80);
        vm.warp(block.timestamp + 1_000);
        PositionState memory p0 = ethBtcCl10.getPositionState();
        _pushPoolToTick(ethBtcCl10.POOL(), p0.baseLower - 60, true);

        (bool ready,) = ethBtcCl10.canRebalance();
        assertFalse(ready, "single-block flash push must be blocked by 5m TWAP / Chainlink guard");
        vm.expectRevert();
        ethBtcCl10.rebalance(address(0), "");
    }

    function test_CoreVaultV4_DriftCap8020ReCentersAfter12h() public {
        _seedCoreDirect(ethBtcCl10, 2 ether, 8e6, alice);
        PositionState memory p0 = ethBtcCl10.getPositionState();
        address pool = ethBtcCl10.POOL();

        // Push spot below baseLower so position is 100% token0 (>80/20), trail single-sided
        _pushPoolToTick(pool, p0.baseLower - 45, true);
        _letTwapSettle(pool, 1_900);
        ethBtcCl10.rebalance(address(0), "");

        CoreVaultLogicV4Lib.DriftState memory d0 = ethBtcCl10.driftState();
        assertEq(d0.driftDir, -1, "100% token0 drift detected");
        assertGt(d0.driftSince, 0, "drift clock armed");

        // At +6h (<12h): drift cap must NOT fire yet
        _letTwapSettle(pool, 6 hours);
        (bool ready6h,) = ethBtcCl10.canRebalance();
        assertFalse(ready6h, "drift cap must not fire at 6h");

        // At +12h + 60s: drift cap MUST fire and arm 0-bps-start Dutch auction (F-07 / V4-M05)!
        _letTwapSettle(pool, 6 hours + 60);
        (bool ready12h, string memory why12h) = ethBtcCl10.canRebalance();
        assertTrue(ready12h, why12h);

        ethBtcCl10.pokeDrift();
        (uint16 slip0,) = ethBtcCl10.currentAuctionSlippageBps();
        assertEq(slip0, 0, "F-07/V4-M05: isDriftCap Dutch auction must start at 0 bps");

        // Advance 10 min into Dutch auction ramp so direct pool clears fee + lag
        _letTwapSettle(pool, 600);
        (uint16 slip10m,) = ethBtcCl10.currentAuctionSlippageBps();
        assertGt(slip10m, 0, "Dutch auction ramped monotonically");

        (int24 cLo, int24 cHi,) = ethBtcCl10.rebalance(address(0), "");
        (, int24 spotNow,,,,) = ICLPool(pool).slot0();
        assertTrue(spotNow > cLo && spotNow < cHi, "drift cap re-centered position around spot");
        assertEq(ethBtcCl10.driftState().driftDir, 0, "drift state cleared after re-centering");
    }

    function test_CoreVaultV4_CL100_SingleTickStraddle() public {
        _seedCoreDirect(ethUsdcCl100, 1 ether, 3_000e6, alice);
        PositionState memory p0 = ethUsdcCl100.getPositionState();
        address pool = ethUsdcCl100.POOL();

        // Push spot below baseLower - 60t
        _pushPoolToTick(pool, p0.baseLower - 65, true);
        _letTwapSettle(pool, 1_900);

        (bool ready, string memory why) = ethUsdcCl100.canRebalance();
        assertTrue(ready, why);
        // Arm monotonic 0-bps-start Dutch auction for CL100 straddle swap (F-07 / V4-M05)
        ethUsdcCl100.pokeOutOfRange();
        (uint16 s0,) = ethUsdcCl100.currentAuctionSlippageBps();
        assertEq(s0, 0, "CL100 straddle auction starts at 0 bps");
        _letTwapSettle(pool, 600);

        (int24 sLo, int24 sHi, uint128 sLiq) = ethUsdcCl100.rebalance(address(0), "");
        assertGt(sLiq, 1_000, "straddle minted liq");
        (, int24 spotNow,,,,) = ICLPool(pool).slot0();
        // Straddle puts baseGrid <= spotNow < baseGrid + 100 so spot stays in-range on 1% tick grid!
        assertLe(sLo, spotNow, "CL100 straddle includes spot lower");
        assertGt(sHi, spotNow, "CL100 straddle includes spot upper");
    }

    /*//////////////////////////////////////////////////////////////
      2. DUAL-SPEED VOL, SEPARATE EXIT/RE-ENTRY & ZERO PING-PONG
    //////////////////////////////////////////////////////////////*/

    function test_DualSpeedVol_SeparateExitReEntry_And_ZeroPingPong() public {
        // Seed EthBtcMetaVaultV4 in CL10 (index 1)
        deal(BaseAddresses.WETH, alice, 5 ether);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(ethBtcMeta), 5 ether);
        ethBtcMeta.depositWeth(5 ether, 1, alice);
        vm.stopPrank();
        vm.roll(block.number + 80);
        vm.warp(block.timestamp + 2 hours);
        _refreshAllLiveFeeds();
        // Set healthy normal-market AERO price ($2.50) so CL10/CL1 APR >> LVR(225)=56.39% when calm, isolating vol-regime rules
        vm.mockCall(
            BaseAddresses.FEED_AERO_USD,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), int256(250_000_000), block.timestamp, block.timestamp, uint80(1))
        );

        // Read slot of ethBtcVolState or test MetaVaultV4TelemetryLib directly!
        MetaVaultTelemetryLib.TelemetryCtx memory tctx = MetaVaultTelemetryLib.TelemetryCtx({
            clFactory: BaseAddresses.CL_FACTORY,
            gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
            sequencerFeed: BaseAddresses.SEQ_UPTIME_FEED,
            bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
            bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
            aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
            weth: BaseAddresses.WETH,
            cbbtc: BaseAddresses.CBBTC,
            usdc: BaseAddresses.USDC,
            aero: BaseAddresses.AERO,
            feedEth: _feedEth(),
            feedBtc: _feedBtc(),
            feedUsdc: _feedUsdc(),
            feedAero: _feedAero()
        });
        address[2] memory vaults = [address(ethBtcCl1), address(ethBtcCl10)];
        uint256 tvl = ethBtcMeta.totalValueUsdX18();
        uint256 acc = ethBtcMeta.accountedCoreShares();
        uint40 twoHoursAgo = uint40(block.timestamp - 2 hours);
        uint40 sevenHoursAgo = uint40(block.timestamp - 7 hours);

        // A. FAST spike (fast=25_000, slow=500): fast exit LVR >> APR -> MUST de-risk to Bunker (idx=2) after 1h!
        VolOracleV4Lib.DualVolState memory spikeVol = VolOracleV4Lib.DualVolState({
            fastEwmaVarBps: 25_000,
            slowEwmaVarBps: 500,
            lastTick: 0,
            lastUpdatedAt: uint40(block.timestamp)
        });
        MetaVaultV4TelemetryLib.EthBtcEval memory evSpike = MetaVaultV4TelemetryLib.evaluateEthBtcV4(
            tctx, vaults, 0, acc, acc, acc, tvl, twoHoursAgo, twoHoursAgo, MetaVaultV4TelemetryLib.ETHBTC_RE_ENTER_COOLDOWN, spikeVol
        );
        assertTrue(evSpike.shouldRotate, "fast vol spike should trigger 1h de-risk");
        assertEq(evSpike.bestTargetIndex, 2, "must evacuate to Idle 50/50 Bunker");

        // B. STALE SLOW vol ONLY (fast=225, slow=25_000) while in LP (CL1): exit evaluates fast ONLY -> MUST NOT evacuate!
        VolOracleV4Lib.DualVolState memory staleSlowVol = VolOracleV4Lib.DualVolState({
            fastEwmaVarBps: 225,
            slowEwmaVarBps: 25_000,
            lastTick: 0,
            lastUpdatedAt: uint40(block.timestamp)
        });
        MetaVaultV4TelemetryLib.EthBtcEval memory evStale = MetaVaultV4TelemetryLib.evaluateEthBtcV4(
            tctx, vaults, 0, acc, acc, acc, tvl, twoHoursAgo, twoHoursAgo, MetaVaultV4TelemetryLib.ETHBTC_RE_ENTER_COOLDOWN, staleSlowVol
        );
        assertTrue(evStale.bestTargetIndex != 2, "stale slow vol must NOT trigger exit when fast is calm");

        // C. Same staleSlowVol while IN BUNKER (curIdx=2): re-entry evaluates max(fast, slow)=25_000 -> MUST stay in Bunker!
        MetaVaultV4TelemetryLib.EthBtcEval memory evBunkerWait = MetaVaultV4TelemetryLib.evaluateEthBtcV4(
            tctx, vaults, 2, 0, 0, 0, tvl, sevenHoursAgo, sevenHoursAgo, MetaVaultV4TelemetryLib.ETHBTC_RE_ENTER_COOLDOWN, staleSlowVol
        );
        assertFalse(evBunkerWait.shouldRotate, "re-entry must be blocked while slow vol is still elevated");

        // D. Both fast & slow calm (225 bps = 15% vol):
        //    - At 2h (< 6h ETH/BTC reEntryCooldown): blocked by cooldown!
        //    - At 7h (>= 6h ETH/BTC reEntryCooldown): unlocks re-entry to best pool!
        //    - Zero ping-pong invariant: once in that pool with same vol, exit check MUST NOT trigger!
        VolOracleV4Lib.DualVolState memory calmVol = VolOracleV4Lib.DualVolState({
            fastEwmaVarBps: 225,
            slowEwmaVarBps: 225,
            lastTick: 0,
            lastUpdatedAt: uint40(block.timestamp)
        });
        MetaVaultV4TelemetryLib.EthBtcEval memory evTooEarly = MetaVaultV4TelemetryLib.evaluateEthBtcV4(
            tctx, vaults, 2, 0, 0, 0, tvl, twoHoursAgo, twoHoursAgo, MetaVaultV4TelemetryLib.ETHBTC_RE_ENTER_COOLDOWN, calmVol
        );
        assertFalse(evTooEarly.shouldRotate, "ETH/BTC re-entry must respect 6h cooldown");

        MetaVaultV4TelemetryLib.EthBtcEval memory evReEnter = MetaVaultV4TelemetryLib.evaluateEthBtcV4(
            tctx, vaults, 2, 0, 0, 0, tvl, sevenHoursAgo, sevenHoursAgo, MetaVaultV4TelemetryLib.ETHBTC_RE_ENTER_COOLDOWN, calmVol
        );
        assertTrue(evReEnter.shouldRotate, "ETH/BTC re-entry must unlock after 6h when APR >= 1.3x LVR");
        assertLt(evReEnter.bestTargetIndex, 2, "must re-enter CL1 or CL10");

        // Zero ping-pong verification: re-evaluating immediately after entering bestTargetIndex MUST NOT exit!
        MetaVaultV4TelemetryLib.EthBtcEval memory evNoPingPong = MetaVaultV4TelemetryLib.evaluateEthBtcV4(
            tctx,
            vaults,
            evReEnter.bestTargetIndex,
            acc,
            acc,
            acc,
            tvl,
            twoHoursAgo,
            twoHoursAgo,
            MetaVaultV4TelemetryLib.ETHBTC_RE_ENTER_COOLDOWN,
            calmVol
        );
        assertTrue(evNoPingPong.bestTargetIndex != 2, "zero ping-pong invariant after re-entry");

        // Verify USDC requires 12h re-entry cooldown (blocked at 7h, unlocked at 13h)
        address[4] memory uVaults = [
            address(ethUsdcCl50), address(ethUsdcCl100), address(btcUsdcCl50), address(btcUsdcCl100)
        ];
        uint40 thirteenHoursAgo = uint40(block.timestamp - 13 hours);
        VolOracleV4Lib.DualVolState memory calmUsd = VolOracleV4Lib.DualVolState({
            fastEwmaVarBps: 400,
            slowEwmaVarBps: 400,
            lastTick: 0,
            lastUpdatedAt: uint40(block.timestamp)
        });
        MetaVaultV4TelemetryLib.UsdcEval memory uAt7h = MetaVaultV4TelemetryLib.evaluateUsdcV4(
            tctx, uVaults, 4, 0, 0, 0, 10_000e18, sevenHoursAgo, sevenHoursAgo, MetaVaultV4TelemetryLib.USDC_RE_ENTER_COOLDOWN, calmUsd, calmUsd
        );
        assertFalse(uAt7h.shouldRotate, "USDC Cash Shelter re-entry must be blocked at 7h (<12h)");
        MetaVaultV4TelemetryLib.UsdcEval memory uAt13h = MetaVaultV4TelemetryLib.evaluateUsdcV4(
            tctx, uVaults, 4, 0, 0, 0, 10_000e18, thirteenHoursAgo, thirteenHoursAgo, MetaVaultV4TelemetryLib.USDC_RE_ENTER_COOLDOWN, calmUsd, calmUsd
        );
        assertTrue(uAt13h.shouldRotate, "USDC Cash Shelter re-entry must unlock at 13h (>=12h)");
    }

    /*//////////////////////////////////////////////////////////////
      3. ETH/BTC META v4: LP <-> IDLE 50/50 BUNKER, DONATION & VESTING
    //////////////////////////////////////////////////////////////*/

    function test_EthBtcMetaVaultV4_FullLifecycle_LP_Bunker_Donation_Vesting() public {
        // 1. Seed via depositWeth & second deposit via depositUsdc
        deal(BaseAddresses.WETH, alice, 4 ether);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(ethBtcMeta), 4 ether);
        uint256 aliceSh = ethBtcMeta.depositWeth(4 ether, 1, alice);
        vm.stopPrank();
        assertGt(aliceSh, 0);

        deal(BaseAddresses.USDC, bob, 3_000e6);
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(ethBtcMeta), 3_000e6);
        uint256 bobSh = ethBtcMeta.depositUsdc(3_000e6, 1, bob);
        vm.stopPrank();
        assertGt(bobSh, 0);

        // 2. Compound AERO -> verify 6h vesting lock + P13-H01 no dilution on new deposit
        deal(BaseAddresses.AERO, address(ethBtcMeta), 200 ether);
        vm.roll(block.number + 80);
        vm.warp(block.timestamp + 200);
        (uint256 spent, uint256 added) = ethBtcMeta.compoundAero();
        assertEq(spent, 200 ether);
        assertGt(added, 0);
        assertGt(ethBtcMeta.lockedProfitCoreShares(), 0, "6h profit lock active");

        // New depositor depositing RIGHT after compoundAero must NOT steal locked profit!
        uint256 navBefore = ethBtcMeta.totalValueUsdX18();
        uint256 supBefore = ethBtcMeta.totalSupply();
        deal(BaseAddresses.WETH, attacker, 1 ether);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(ethBtcMeta), 1 ether);
        uint256 atkSh = ethBtcMeta.depositWeth(1 ether, 1, attacker);
        vm.stopPrank();
        // Attacker share ratio <= deposit / fullNAV (never boosted by excluded locked profit!)
        uint256 atkMaxFair = Math.mulDiv(ethBtcMeta.totalValueUsdX18() - navBefore, supBefore, navBefore);
        assertLe(atkSh, (atkMaxFair * 10_150) / 10_000, "P13-H01: depositor cannot dilute locked profit");

        // 3. Inject high fast vol into ethBtcVolState storage slot and rotate LP -> Idle 50/50 Bunker!
        vm.warp(block.timestamp + 2 hours);
        vm.roll(block.number + 100);
        _refreshAllLiveFeeds();
        // Set fastEwmaVarBps = 20_000 in ethBtcVolState (keep slow=729, lastUpdatedAt=now)
        _setEthBtcVol(ethBtcMeta, 20_000, 729, uint40(block.timestamp));

        (bool shouldRot, uint8 bestIdx,,,) = ethBtcMeta.quoteBestRotation();
        assertTrue(shouldRot, "should rotate to Idle 50/50 Bunker");
        assertEq(bestIdx, 2, "target must be Idle 50/50 Bunker");

        ethBtcMeta.rotate(2);
        assertEq(ethBtcMeta.activeIndex(), 2);
        assertEq(ethBtcMeta.activeCoreVault(), address(0));
        assertGt(ethBtcMeta.bunkerWeth(), 0);
        assertGt(ethBtcMeta.bunkerBtc(), 0);

        // 4. Direct token donation in Idle Bunker MUST NOT inflate NAV, bunker balances, or Morpho oracle!
        uint256 oracleBefore = oracleEthBtcUsdc.price();
        uint256 bwBefore = ethBtcMeta.bunkerWeth();
        uint256 bbBefore = ethBtcMeta.bunkerBtc();
        deal(BaseAddresses.WETH, address(ethBtcMeta), IERC20(BaseAddresses.WETH).balanceOf(address(ethBtcMeta)) + 20 ether);
        deal(BaseAddresses.CBBTC, address(ethBtcMeta), IERC20(BaseAddresses.CBBTC).balanceOf(address(ethBtcMeta)) + 2e8);
        assertEq(ethBtcMeta.bunkerWeth(), bwBefore, "bunkerWeth donation-proof");
        assertEq(ethBtcMeta.bunkerBtc(), bbBefore, "bunkerBtc donation-proof");
        assertEq(oracleEthBtcUsdc.price(), oracleBefore, "Morpho oracle donation-proof in Bunker");

        // 5. Deposit WETH, deposit USDC, withdraw WETH, withdraw USDC, and emergencyWithdrawUnderlying IN BUNKER!
        deal(BaseAddresses.WETH, bob, 1 ether);
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(ethBtcMeta), 1 ether);
        uint256 bobBunkSh = ethBtcMeta.depositWeth(1 ether, 1, bob);
        uint256 bobWethOut = ethBtcMeta.withdrawWeth(bobBunkSh / 2, 1, bob);
        assertGt(bobWethOut, 0.45 ether);
        (address t0, uint256 a0, address t1, uint256 a1) = ethBtcMeta.emergencyWithdrawUnderlying(bobBunkSh / 2, bob);
        assertEq(t0, BaseAddresses.WETH);
        assertEq(t1, BaseAddresses.CBBTC);
        assertGt(a0, 0);
        assertGt(a1, 0);
        vm.stopPrank();

        // 6. Calm vol + healthy AERO yield + warp 6h+ -> rotate BACK from Idle 50/50 Bunker into Tight LP!
        vm.warp(block.timestamp + 7 hours);
        vm.roll(block.number + 200);
        _refreshAllLiveFeeds();
        vm.mockCall(
            BaseAddresses.FEED_AERO_USD,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), int256(250_000_000), block.timestamp, block.timestamp, uint80(1))
        );
        _setEthBtcVol(ethBtcMeta, 225, 225, uint40(block.timestamp));
        (bool shouldReEnter, uint8 reIdx,,,) = ethBtcMeta.quoteBestRotation();
        assertTrue(shouldReEnter, "should re-enter LP after 6h cooldown");
        assertLt(reIdx, 2);

        (uint256 newSh,) = ethBtcMeta.rotate(reIdx);
        assertGt(newSh, 0);
        assertEq(ethBtcMeta.activeIndex(), reIdx);
        assertEq(ethBtcMeta.bunkerWeth(), 0);
        assertEq(ethBtcMeta.bunkerBtc(), 0);
    }

    /*//////////////////////////////////////////////////////////////
      4. USDC META v4: LP <-> 0%-SLIPPAGE 100% IDLE USDC CASH SHELTER
    //////////////////////////////////////////////////////////////*/

    function test_UsdcMetaVaultV4_FullLifecycle_CashShelterZeroSlippage() public {
        // Seed in active LP (ETH/USDC CL50)
        deal(BaseAddresses.USDC, alice, 10_000e6);
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(usdcMeta), 10_000e6);
        uint256 aliceSh = usdcMeta.depositUsdc(10_000e6, 1, alice);
        vm.stopPrank();
        assertGt(aliceSh, 0);

        // Fast vol spike -> rotate into Built-In 100% Idle USDC Cash Shelter (index 4) after 1h!
        vm.warp(block.timestamp + 2 hours);
        vm.roll(block.number + 100);
        _refreshAllLiveFeeds();
        _setUsdcVols(usdcMeta, 30_000, 3_600, 30_000, 2_025, uint40(block.timestamp));

        (bool shouldRot, uint8 bestIdx,,,) = usdcMeta.quoteBestRotation();
        assertTrue(shouldRot, "should fast-evacuate to 100% USDC Cash Shelter");
        assertEq(bestIdx, 4, "must target Cash Shelter");

        usdcMeta.rotate(4);
        assertEq(usdcMeta.activeIndex(), 4);
        assertEq(usdcMeta.activeCoreVault(), address(0));
        assertGt(usdcMeta.bunkerUsdc(), 9_850e6, "minimal rotation loss to 100% USDC");

        // Donation immunity in Cash Shelter!
        uint256 bBefore = usdcMeta.bunkerUsdc();
        uint256 pBefore = oracleUsdcMeta.price();
        deal(BaseAddresses.USDC, address(usdcMeta), IERC20(BaseAddresses.USDC).balanceOf(address(usdcMeta)) + 50_000e6);
        assertEq(usdcMeta.bunkerUsdc(), bBefore, "Cash Shelter donation-proof");
        assertEq(oracleUsdcMeta.price(), pBefore, "USDC oracle donation-proof");

        // Wait past 6h lock (if any AERO was compounded on exit) -> verify EXACT 0% slippage deposit + withdraw in Cash Shelter!
        vm.warp(block.timestamp + 7 hours);
        vm.roll(block.number + 100);
        _refreshAllLiveFeeds();
        deal(BaseAddresses.USDC, bob, 5_000e6);
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(usdcMeta), 5_000e6);
        uint256 bobSh = usdcMeta.depositUsdc(5_000e6, 1, bob);
        uint256 bobOut = usdcMeta.withdrawUsdc(bobSh, 4_999_990, bob);
        vm.stopPrank();
        assertGe(bobOut, 4_999_999, "0.00% swap slippage in 100% USDC Cash Shelter!");

        // Cool vol & wait past 12h cooldown -> re-enter LP!
        vm.warp(block.timestamp + 6 hours);
        vm.roll(block.number + 100);
        _refreshAllLiveFeeds();
        _setUsdcVols(usdcMeta, 400, 400, 400, 400, uint40(block.timestamp));
        (bool shouldRe, uint8 reIdx,,,) = usdcMeta.quoteBestRotation();
        assertTrue(shouldRe, "should re-enter LP after 12h");
        assertLt(reIdx, 4);

        (uint256 newSh,) = usdcMeta.rotate(reIdx);
        assertGt(newSh, 0);
        assertEq(usdcMeta.activeIndex(), reIdx);
        assertEq(usdcMeta.bunkerUsdc(), 0);
    }

    /*//////////////////////////////////////////////////////////////
      5. MORPHO SELF-REPAY END-TO-END ON v4 IN BOTH LP & IDLE BUNKER
    //////////////////////////////////////////////////////////////*/

    function test_MorphoSelfRepay_V4_LP_And_IdleBunker_Seamless() public {
        // Seed both v4 Meta-Vaults first so oracles are live
        deal(BaseAddresses.WETH, alice, 5 ether);
        deal(BaseAddresses.USDC, alice, 10_000e6);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(ethBtcMeta), type(uint256).max);
        IERC20(BaseAddresses.USDC).approve(address(usdcMeta), type(uint256).max);
        ethBtcMeta.depositWeth(2 ether, 1, alice);
        usdcMeta.depositUsdc(4_000e6, 1, alice);
        vm.stopPrank();
        vm.roll(block.number + 80);
        vm.warp(block.timestamp + 200);

        // 1. Open Self-Repaying Loan on fvMETA-ETHBTC v4 (Borrow WETH) & fvMETA-USDC v4 (Borrow USDC) in LP mode!
        SelfRepayMathLib.UserConfigInput memory cfg = SelfRepayMathLib.UserConfigInput({
            mode: SelfRepayMathLib.RepayMode.TURBO_YIELD_SWEEP,
            allowNegativeNetSweep: true,
            maxWeeklyTrimBps: 300,
            preLiqTriggerLtvBps: 7_500,
            preLiqTargetLtvBps: 6_500,
            preLiqBonusBps: 100,
            maxRepaySlippageBps: 200,
            minRepayInterval: 3_600,
            principalFloorLoanAssets: 0
        });

        vm.startPrank(alice);
        MORPHO.setAuthorization(address(controller), true);
        IERC20(BaseAddresses.WETH).approve(address(controller), 3 ether);
        uint256 ebCol = controller.openSelfRepayingLoan(mIdEthBtcWeth, BaseAddresses.WETH, 3 ether, 1.5 ether, 1, cfg);
        assertGt(ebCol, 0);

        IERC20(BaseAddresses.USDC).approve(address(controller), 6_000e6);
        uint256 uCol = controller.openSelfRepayingLoan(mIdUsdcMeta, BaseAddresses.USDC, 6_000e6, 3_000e6, 1, cfg);
        assertGt(uCol, 0);
        vm.stopPrank();

        uint256 pEbBefore = oracleEthBtcWeth.price();
        uint256 pUsBefore = oracleUsdcMeta.price();

        // 2. Flash-swap manipulation on Aerodrome pool MUST change Morpho oracle price by EXACTLY 0 wei!
        _pushPoolToTick(BaseAddresses.POOL_WETH_CBBTC_CL10, -250_000, true);
        assertEq(oracleEthBtcWeth.price(), pEbBefore, "LP mode oracle 100% immune to Aerodrome flash swap");

        // Restore pool state by using snapshot/revert or testing Bunker transition cleanly on a clean state:
        vm.warp(block.timestamp + 2 hours);
        vm.roll(block.number + 100);
        _refreshAllLiveFeeds();
        // Reset CL10 tick isn't needed for USDC vault; let's rotate UsdcMetaVaultV4 -> Idle 100% USDC Cash Shelter!
        _setUsdcVols(usdcMeta, 30_000, 3_600, 30_000, 2_025, uint40(block.timestamp));
        usdcMeta.rotate(4);
        assertEq(usdcMeta.activeCoreVault(), address(0), "usdcMeta now in Idle 100% USDC Cash Shelter");

        // 3. Oracle price in Idle Cash Shelter must remain continuous (within 1.5% of LP price) and ZERO revert!
        uint256 pUsBunker = oracleUsdcMeta.price();
        assertApproxEqRel(pUsBunker, pUsBefore, 0.015e18, "Oracle continuous across LP -> Idle Bunker");

        // 4. SelfRepayMathLib.getPositionView + repayFromYield + flashCloseLoan MUST ALL WORK IN IDLE BUNKER!
        vm.warp(block.timestamp + 7 days);
        vm.roll(block.number + 100);
        _refreshAllLiveFeeds();

        SelfRepayMathLib.PositionView memory pv = controller.getPositionView(mIdUsdcMeta, alice);
        assertTrue(pv.canRepayNow, "repayFromYield eligible in Idle Bunker (no address(0) gauge lockup crash!)");
        assertGt(pv.repayableLoanAmount, 0);

        (uint256 repaid, uint256 trimmed) = controller.repayFromYield(mIdUsdcMeta, alice, 0);
        assertGt(repaid, 0, "yield sweep repaid Morpho debt while in Idle Cash Shelter");
        assertGt(trimmed, 0);

        // 5. 1-click sovereign flash-close while in Idle Cash Shelter!
        vm.prank(alice);
        (uint256 closedDebt,, uint256 remCol,) = controller.flashCloseLoan(mIdUsdcMeta, 0, 0, true, 0);
        assertGt(closedDebt, 0);
        assertGt(remCol, 0);
        assertEq(MORPHO.position(mIdUsdcMeta, alice).borrowShares, 0, "debt 100% closed in Idle Bunker");
    }

    /*//////////////////////////////////////////////////////////////
              6. PASS-1 AUDIT REGRESSION PoC TESTS
    //////////////////////////////////////////////////////////////*/

    function test_AuditPass1_PoC_V4C01_DustCompoundRevertsWithoutStranding() public {
        deal(BaseAddresses.WETH, alice, 3 ether);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(ethBtcMeta), 3 ether);
        ethBtcMeta.depositWeth(3 ether, 1, alice);
        vm.stopPrank();
        vm.roll(block.number + 80);
        vm.warp(block.timestamp + 200);

        // Griefer tries compounding tiny dust (2e15 AERO = ~$0.001) -> MUST revert NothingToCompound with 0 stranded WETH!
        uint256 wethBefore = IERC20(BaseAddresses.WETH).balanceOf(address(ethBtcMeta));
        deal(BaseAddresses.AERO, address(ethBtcMeta), 2e15);
        vm.expectRevert();
        ethBtcMeta.compoundAero();
        assertEq(IERC20(BaseAddresses.WETH).balanceOf(address(ethBtcMeta)), wethBefore, "zero stranded WETH");

        // Same on UsdcMetaVaultV4
        deal(BaseAddresses.USDC, alice, 5_000e6);
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(usdcMeta), 5_000e6);
        usdcMeta.depositUsdc(5_000e6, 1, alice);
        vm.stopPrank();
        vm.roll(block.number + 80);
        vm.warp(block.timestamp + 200);
        deal(BaseAddresses.AERO, address(usdcMeta), 2e15);
        vm.expectRevert();
        usdcMeta.compoundAero();
    }

    function test_AuditPass1_PoC_F01_F05_F08_BunkerLockAndAnchorProgress() public {
        // 1. F-08 / V4-M02: CoreVaultV4 constructor rejects EOA factory
        address pool = BaseAddresses.POOL_WETH_CBBTC_CL10;
        VaultDeploymentArgs memory badArgs = VaultDeploymentArgs({
            factory: alice, // EOA
            clFactory: BaseAddresses.CL_FACTORY,
            nft: BaseAddresses.NFT,
            gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
            pool: pool,
            gauge: ICLPool(pool).gauge(),
            aero: BaseAddresses.AERO,
            weth: BaseAddresses.WETH,
            usdc: BaseAddresses.USDC,
            aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
            aeroUsdcPool: BaseAddresses.POOL_AERO_USDC_CL100,
            sequencerUptimeFeed: BaseAddresses.SEQ_UPTIME_FEED,
            feed0: _feedEth(),
            feed1: _feedBtc(),
            aeroFeed: _feedAero(),
            hopPartnerFeed: _feedEth(),
            oracleTier: OracleTier.TIER_1_DUAL_ORACLE,
            params: StrategyParams({
                halfWidthTicks: 100, twapWindow: 1800, maxDeviationTicks: 40, cooldown: 900,
                maxSwapBps: 5500, maxSlippageBps: 75, skewK: 0, yieldMode: YieldModeConfig.AUTO,
                aeroHopPool: address(0), crashDelay: 0, crashVelocityTicks: 0
            }),
            name: "Bad", symbol: "BAD"
        });
        vm.expectRevert(CoreVaultV4.InvalidV4Config.selector);
        new CoreVaultV4(badArgs, CoreVaultLogicV4Lib.V4Config(true, false, 25, 43_200));

        // 2. V4-M04: EthBtcMetaVaultV4 rotating to Bunker with >50% locked profit preserves full lock (no oracle jump!)
        deal(BaseAddresses.WETH, alice, 1 ether);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(ethBtcMeta), 1 ether);
        ethBtcMeta.depositWeth(1 ether, 1, alice);
        vm.stopPrank();
        vm.roll(block.number + 80);
        vm.warp(block.timestamp + 2 hours);
        _refreshAllLiveFeeds();
        // Compound huge AERO (>65% of TVL) -> >65% locked for 6h!
        deal(BaseAddresses.AERO, address(ethBtcMeta), 15_000 ether);
        ethBtcMeta.compoundAero();
        uint256 pricePreBunker = oracleEthBtcUsdc.price();

        _setEthBtcVol(ethBtcMeta, 25_000, 729, uint40(block.timestamp));
        ethBtcMeta.rotate(2);
        uint256 pricePostBunker = oracleEthBtcUsdc.price();
        // Must NOT jump +50%+ by capping lock at 50%!
        assertLe(pricePostBunker, (pricePreBunker * 10_200) / 10_000, "V4-M04: Bunker rotation cannot bypass >50% profit lock");

        // 3. F-05 / V4-M01: Lagging Chainlink tick within 100t max dev that produces candLower >= baseLower MUST return ANCHOR_NO_PROGRESS!
        _seedCoreDirect(ethBtcCl1, 2 ether, 8e6, bob);
        PositionState memory p0 = ethBtcCl1.getPositionState();
        // Gently push CL1 spot to ~baseLower - 30 (using small 25 ether steps so it doesn't overshoot >100t!)
        for (uint256 i = 0; i < 30; ++i) {
            (, int24 ct,,,,) = ICLPool(ethBtcCl1.POOL()).slot0();
            if (ct <= p0.baseLower - 26) break;
            deal(BaseAddresses.WETH, attacker, 25 ether);
            vm.startPrank(attacker);
            IERC20(BaseAddresses.WETH).approve(address(swapper), 25 ether);
            swapper.swapExactIn(ethBtcCl1.POOL(), true, 25 ether);
            vm.stopPrank();
        }
        vm.warp(block.timestamp + 1_900);
        vm.roll(block.number + 1_900);
        _mockFeedAtTick(p0.baseLower + 5);
        (bool readyNoProg, string memory whyNoProg) = ethBtcCl1.canRebalance();
        assertFalse(readyNoProg, "F-05/V4-M01: must block no-op / backwards anchor rebalance");
        assertEq(keccak256(bytes(whyNoProg)), keccak256(bytes("ANCHOR_NO_PROGRESS")));

        // 4. F-03 / V4-H02: ensureTargetCleanForEntryV4 cleanly accepts single-sided trailing CoreVaultV4
        MetaVaultV4TelemetryLib.ensureTargetCleanForEntryV4(address(ethBtcCl1));
    }

    function _mockFeedAtTick(int24 tick) internal {
        uint160 sqrtP = _sqrtAtTick(tick);
        uint256 pBtc = 90_000e8;
        uint256 p1 = Math.mulDiv(uint256(sqrtP) * uint256(sqrtP), 1e18, uint256(1) << 192);
        uint256 pEth = Math.mulDiv(pBtc, p1, 1e8);
        vm.mockCall(
            BaseAddresses.FEED_ETH_USD,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), int256(pEth), block.timestamp, block.timestamp, uint80(1))
        );
        vm.mockCall(
            BaseAddresses.FEED_CBBTC_USD,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), int256(pBtc), block.timestamp, block.timestamp, uint80(1))
        );
        _refreshFeed(BaseAddresses.FEED_USDC_USD);
        _refreshFeed(BaseAddresses.FEED_AERO_USD);
    }

    function test_AuditPass1_PoC_F02_ActualYieldStateScoring() public {
        // Seed ethBtcCl10 (staked in AERO_EARNING)
        _seedCoreDirect(ethBtcCl10, 2 ether, 8e6, alice);
        // Set AERO price very low ($0.01) so effAero << feeAprBps while vault is still STAKED in AERO_EARNING
        vm.mockCall(
            BaseAddresses.FEED_AERO_USD,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), int256(1_000_000), block.timestamp, block.timestamp, uint80(1))
        );
        VolOracleV4Lib.CandidateScoreV4 memory sc = VolOracleV4Lib.scoreCandidateV4(
            VolOracleLib.CandidateScoreReq({
                clFactory: BaseAddresses.CL_FACTORY,
                gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                weth: BaseAddresses.WETH,
                cbbtc: BaseAddresses.CBBTC,
                usdc: BaseAddresses.USDC,
                aero: BaseAddresses.AERO,
                feedEth: _feedEth(),
                feedBtc: _feedBtc(),
                feedUsdc: _feedUsdc(),
                feedAero: _feedAero(),
                cvAddr: address(ethBtcCl10),
                evalUsdX18: 10_000e18,
                isCurrent: true,
                curCoreBal: ethBtcCl10.balanceOf(alice),
                excludePoolLiq: 0,
                excludeStakedLiq: 0,
                excludePoolLiq24h: 0,
                excludeStakedLiq24h: 0
            })
        );
        assertTrue(sc.healthy);
        // Because vault is currently staked in AERO_EARNING, bestGrossAprBps MUST reflect effAero (<= aeroAprBps), NOT hypothetical feeAprBps!
        assertLe(sc.bestGrossAprBps, sc.aeroAprBps, "F-02: staked AERO_EARNING vault must not score phantom feeAprBps");
    }

    /*//////////////////////////////////////////////////////////////
                  7. PASS-2 AUDIT REGRESSION PoC TESTS
    //////////////////////////////////////////////////////////////*/

    function test_AuditPass2_PoC_CL100StraddleGridBoundaryAndIsolatedAuctions() public {
        // Part A (P2-1): CL100 straddle must NOT report ready or arm auction when anchor sits across 100-tick boundary
        _seedCoreDirect(ethUsdcCl100, 1 ether, 3_000e6, alice);
        PositionState memory p0 = ethUsdcCl100.getPositionState();
        address pool100 = ethUsdcCl100.POOL();

        // Push spot just below a 100-tick multiple below baseLower - 50
        int24 targetBoundary = p0.baseLower - 100; // e.g. -200_000
        _pushPoolToTick(pool100, targetBoundary - 15, true);
        vm.warp(block.timestamp + 1_900);
        vm.roll(block.number + 1_900);

        // Mock Chainlink ETH/USD to sit 15 ticks ABOVE targetBoundary (within 50t maxDev, across 100t grid boundary!)
        (, int24 spot100,,,,) = ICLPool(pool100).slot0();
        int24 laggedClTick = (spot100 / 100) * 100 + 15;
        if (laggedClTick <= spot100) laggedClTick += 100;
        // Compute ETH/USD price for WETH(t0,18)/USDC(t1,6) at laggedClTick
        uint160 sqrtLag = _sqrtAtTick(laggedClTick);
        uint256 pEthLag = Math.mulDiv(uint256(sqrtLag) * uint256(sqrtLag), 1e20, uint256(1) << 192);
        vm.mockCall(
            BaseAddresses.FEED_ETH_USD,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), int256(pEthLag), block.timestamp, block.timestamp, uint80(1))
        );
        _refreshFeed(BaseAddresses.FEED_USDC_USD);

        (bool readyLag, string memory whyLag) = ethUsdcCl100.canRebalance();
        assertFalse(readyLag, "P2-1: straddle must not be ready when spotTick < candLo");
        assertEq(keccak256(bytes(whyLag)), keccak256(bytes("STRADDLE_ANCHOR_OOR")));

        // Calling pokeOutOfRange while STRADDLE_ANCHOR_OOR must NOT arm rebalanceAuctionStart!
        ethUsdcCl100.pokeOutOfRange();
        assertEq(ethUsdcCl100.getPositionState().rebalanceAuctionStart, 0, "P2-1: no premature auction arm");

        // Once Chainlink catches up across the boundary -> ready == true and auction starts cleanly at 0 bps!
        _mockFeedAtPoolSpot(pool100);
        (bool readySync, string memory whySync) = ethUsdcCl100.canRebalance();
        assertTrue(readySync, whySync);
        ethUsdcCl100.pokeOutOfRange();
        assertGt(ethUsdcCl100.getPositionState().rebalanceAuctionStart, 0, "P2-1: auction armed once anchor aligned");
        (uint16 s0,) = ethUsdcCl100.currentAuctionSlippageBps();
        assertEq(s0, 0, "P2-1: aligned auction starts at 0 bps");

        // Part B (P2-5): Drift-cap auction is strictly isolated from OOR poke / in-range deposit!
        vm.clearMockedCalls();
        _refreshAllLiveFeeds();
        _seedCoreDirect(ethBtcCl10, 2 ether, 8e6, bob);
        PositionState memory eb0 = ethBtcCl10.getPositionState();
        address pool10 = ethBtcCl10.POOL();

        _pushPoolToTick(pool10, eb0.baseLower - 45, true);
        _letTwapSettle(pool10, 1_900);
        ethBtcCl10.rebalance(address(0), "");

        // Wait 12h+ so drift cap is ready, arm via pokeDrift()
        _letTwapSettle(pool10, 12 hours + 60);
        ethBtcCl10.pokeDrift();
        CoreVaultLogicV4Lib.DriftState memory dsArmed = ethBtcCl10.driftState();
        assertGt(dsArmed.driftAuctionStart, 0, "P2-5: driftAuctionStart armed in isolated DriftState");
        assertEq(ethBtcCl10.getPositionState().rebalanceAuctionStart, 0, "P2-5: OOR auction untouched by pokeDrift");

        // Advance 5m so drift auction ramps > 0, then verify a direct deposit does NOT wipe driftAuctionStart!
        _letTwapSettle(pool10, 300);
        (uint16 slipBefore,) = ethBtcCl10.currentAuctionSlippageBps();
        assertGt(slipBefore, 0, "P2-5: drift auction ramped");

        deal(ethBtcCl10.TOKEN0(), alice, 0.05 ether);
        vm.startPrank(alice);
        IERC20(ethBtcCl10.TOKEN0()).approve(address(ethBtcCl10), 0.05 ether);
        ethBtcCl10.deposit(0.05 ether, 0, 1, alice);
        vm.stopPrank();

        assertEq(ethBtcCl10.driftState().driftAuctionStart, dsArmed.driftAuctionStart, "P2-5: deposit cannot wipe driftAuctionStart");
        (uint16 slipAfter,) = ethBtcCl10.currentAuctionSlippageBps();
        assertEq(slipAfter, slipBefore, "P2-5: drift auction slippage preserved after deposit");
    }

    function test_AuditPass2_PoC_SustainedTrendDriftStartMidTick() public {
        _seedCoreDirect(ethBtcCl10, 2 ether, 8e6, alice);
        PositionState memory p0 = ethBtcCl10.getPositionState();
        address pool = ethBtcCl10.POOL();

        // First move down -> trail single-sided (arms driftDir = -1 & records startMidTick)
        _pushPoolToTick(pool, p0.baseLower - 45, true);
        _letTwapSettle(pool, 1_900);
        ethBtcCl10.rebalance(address(0), "");
        CoreVaultLogicV4Lib.DriftState memory d1 = ethBtcCl10.driftState();
        assertEq(d1.driftDir, -1);
        int24 initialStartMid = d1.startMidTick;

        // 6 hours later, sustained downtrend pushes spot further down -> second single-sided trail!
        _letTwapSettle(pool, 6 hours);
        PositionState memory p1 = ethBtcCl10.getPositionState();
        _pushPoolToTick(pool, p1.baseLower - 45, true);
        _letTwapSettle(pool, 1_900);
        ethBtcCl10.rebalance(address(0), "");

        // startMidTick & driftSince MUST be preserved across consecutive single-sided trails!
        CoreVaultLogicV4Lib.DriftState memory d2 = ethBtcCl10.driftState();
        assertEq(d2.driftSince, d1.driftSince, "P2-2: driftSince preserved in sustained trend");
        assertEq(d2.startMidTick, initialStartMid, "P2-2: startMidTick preserved in sustained trend");

        // 6 hours later (12h+ total since d1.driftSince): drift cap MUST unlock cleanly!
        _letTwapSettle(pool, 6 hours + 60);
        (bool ready12h, string memory why12h) = ethBtcCl10.canRebalance();
        assertTrue(ready12h, why12h);
    }

    function test_AuditPass2_PoC_DeadGaugeFlashImmunityAndEmptiedFeeEarning() public {
        // Part A (P2-3): Dead-gauge non-current score MUST be 100% invariant to huge flash-deposit into stagingTokenId!
        _seedCoreDirect(ethBtcCl1, 2 ether, 8e6, alice);
        vm.roll(block.number + 80);
        vm.warp(block.timestamp + 200);
        _refreshAllLiveFeeds();

        // Mock ethBtcCl1 gauge as dead (emissionCap == 0)
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSignature("emissionCap(address)", ethBtcCl1.GAUGE()),
            abi.encode(uint256(0))
        );

        VolOracleLib.CandidateScoreReq memory req = VolOracleLib.CandidateScoreReq({
            clFactory: BaseAddresses.CL_FACTORY,
            gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
            aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
            weth: BaseAddresses.WETH,
            cbbtc: BaseAddresses.CBBTC,
            usdc: BaseAddresses.USDC,
            aero: BaseAddresses.AERO,
            feedEth: _feedEth(),
            feedBtc: _feedBtc(),
            feedUsdc: _feedUsdc(),
            feedAero: _feedAero(),
            cvAddr: address(ethBtcCl1),
            evalUsdX18: 2_000e18,
            isCurrent: false,
            curCoreBal: 0,
            excludePoolLiq: 0,
            excludeStakedLiq: 0,
            excludePoolLiq24h: 0,
            excludeStakedLiq24h: 0
        });
        VolOracleV4Lib.CandidateScoreV4 memory scBefore = VolOracleV4Lib.scoreCandidateV4(req);

        // Attacker flash-deposits 20x TVL into unstaked stagingTokenId of dead-gauge ethBtcCl1!
        _seedCoreDirect(ethBtcCl1, 40 ether, 160e6, attacker);
        VolOracleV4Lib.CandidateScoreV4 memory scAfter = VolOracleV4Lib.scoreCandidateV4(req);
        assertLe(scAfter.bestGrossAprBps, scBefore.bestGrossAprBps, "P2-3: staging flash-deposit cannot inflate dead-gauge score");
        assertApproxEqAbs(scAfter.bestGrossAprBps, scBefore.bestGrossAprBps, 2, "P2-3: dead-gauge score invariant to flash-deposit");

        // Part B (P2-4): Emptied vault with persisted pos.yieldState == FEE_EARNING MUST score feeAprBps, NOT aeroAprBps!
        // Withdraw 100% from ethBtcCl1 while gauge is dead -> syncYieldMode transitions to FEE_EARNING & activeSupply == 0
        ethBtcCl1.syncYieldMode();
        uint256 aliceBal = ethBtcCl1.balanceOf(alice);
        vm.prank(alice);
        ethBtcCl1.withdraw(aliceBal, 0, 0, alice, false);
        uint256 atkBal = ethBtcCl1.balanceOf(attacker);
        vm.prank(attacker);
        ethBtcCl1.withdraw(atkBal, 0, 0, attacker, false);
        assertEq(ethBtcCl1.activeSupply(), 0, "ethBtcCl1 emptied");
        assertEq(uint8(ethBtcCl1.getPositionState().yieldState), uint8(ActiveYieldState.FEE_EARNING), "persisted FEE_EARNING");

        // Now gauge revives with huge AERO APR ($10 AERO) while ethBtcCl1 is still empty in FEE_EARNING!
        vm.clearMockedCalls();
        _refreshAllLiveFeeds();
        vm.mockCall(
            BaseAddresses.FEED_AERO_USD,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), int256(1_000_000_000), block.timestamp, block.timestamp, uint80(1))
        );
        VolOracleV4Lib.CandidateScoreV4 memory scEmptyFee = VolOracleV4Lib.scoreCandidateV4(req);
        assertTrue(scEmptyFee.healthy);
        assertGt(scEmptyFee.aeroAprBps, scEmptyFee.feeAprBps, "AERO > fee when revived");
        assertEq(scEmptyFee.bestGrossAprBps, scEmptyFee.feeAprBps, "P2-4: emptied FEE_EARNING vault must score feeAprBps");
    }

    function test_AuditPass2_PoC_DriftedBunkerChainlinkLagZeroArbitrage() public {
        // Seed ethBtcMeta and rotate into Idle 50/50 Bunker
        deal(BaseAddresses.WETH, alice, 5 ether);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(ethBtcMeta), 5 ether);
        ethBtcMeta.depositWeth(5 ether, 1, alice);
        vm.stopPrank();
        vm.warp(block.timestamp + 2 hours);
        vm.roll(block.number + 100);
        _refreshAllLiveFeeds();
        _setEthBtcVol(ethBtcMeta, 25_000, 729, uint40(block.timestamp));
        ethBtcMeta.rotate(2);
        assertEq(ethBtcMeta.activeIndex(), 2);

        // Simulate a 35/65 drifted Bunker by doubling bunkerBtc & backing token balance
        uint256 origBtc = ethBtcMeta.bunkerBtc();
        deal(BaseAddresses.CBBTC, address(ethBtcMeta), IERC20(BaseAddresses.CBBTC).balanceOf(address(ethBtcMeta)) + origBtc);
        // Locate bunkerBtc storage slot dynamically and double it so ratio drifts sharply from 50/50 -> 33/67
        for (uint256 slot = 0; slot < 40; ++slot) {
            if (uint256(vm.load(address(ethBtcMeta), bytes32(slot))) == origBtc) {
                vm.store(address(ethBtcMeta), bytes32(slot), bytes32(origBtc * 2));
                break;
            }
        }
        assertEq(ethBtcMeta.bunkerBtc(), origBtc * 2, "bunker drifted to 33/67");

        // Skew Chainlink feeds by +0.45% ETH / -0.45% BTC (inside 0.50% heartbeat!)
        (, int256 ethAns,,,) = _readRawFeed(BaseAddresses.FEED_ETH_USD);
        (, int256 btcAns,,,) = _readRawFeed(BaseAddresses.FEED_CBBTC_USD);
        vm.mockCall(
            BaseAddresses.FEED_ETH_USD,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), (ethAns * 10_045) / 10_000, block.timestamp, block.timestamp, uint80(1))
        );
        vm.mockCall(
            BaseAddresses.FEED_CBBTC_USD,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), (btcAns * 9_955) / 10_000, block.timestamp, block.timestamp, uint80(1))
        );

        // Attacker attempts atomic depositWeth + emergencyWithdrawUnderlying + swap back to WETH!
        uint256 flashIn = 5 ether;
        deal(BaseAddresses.WETH, attacker, flashIn);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(ethBtcMeta), flashIn);
        uint256 atkSh = ethBtcMeta.depositWeth(flashIn, 1, attacker);
        ethBtcMeta.emergencyWithdrawUnderlying(atkSh, attacker);
        uint256 atkBtc = IERC20(BaseAddresses.CBBTC).balanceOf(attacker);
        if (atkBtc > 0) {
            IERC20(BaseAddresses.CBBTC).approve(address(swapper), atkBtc);
            swapper.swapExactIn(BaseAddresses.POOL_WETH_CBBTC_CL1, false, atkBtc);
        }
        vm.stopPrank();

        uint256 atkFinalWeth = IERC20(BaseAddresses.WETH).balanceOf(attacker);
        assertLe(atkFinalWeth, flashIn, "P2-8: zero Chainlink-lag arbitrage profit on drifted Bunker");
    }

    function test_AuditPass2_PoC_ResidualCarryoverAndEdgePrebalance() public {
        // Seed ethBtcMeta in CL10, inject synthetic residual + AERO, verify residual folds into compoundAero!
        deal(BaseAddresses.WETH, alice, 4 ether);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(ethBtcMeta), 4 ether);
        ethBtcMeta.depositWeth(4 ether, 1, alice);
        vm.stopPrank();
        vm.warp(block.timestamp + 2 hours);
        vm.roll(block.number + 100);
        _refreshAllLiveFeeds();

        // Compound AERO -> verify any leftover is tracked cleanly in residualWeth/residualBtc (never orphaned permanently)
        deal(BaseAddresses.AERO, address(ethBtcMeta), 25 ether);
        ethBtcMeta.compoundAero();

        // Rotate LP -> Bunker -> verify residualWeth & residualBtc fold cleanly into bunkerWeth/bunkerBtc and zero out!
        _setEthBtcVol(ethBtcMeta, 25_000, 729, uint40(block.timestamp));
        ethBtcMeta.rotate(2);
        assertEq(ethBtcMeta.residualWeth(), 0, "P2-9: residualWeth folded into Bunker");
        assertEq(ethBtcMeta.residualBtc(), 0, "P2-9: residualBtc folded into Bunker");

        // Now move BOTH CL1 & CL10 spot gently near the edge of range (~98-99% token1 / ~1-2% token0)
        // and verify Bunker -> LP rotation + compoundAero succeed cleanly with zero OrphanedRotationAssets DoS (P2-6 + P2-7)!
        _seedCoreDirect(ethBtcCl1, 2 ether, 8e6, bob);
        _seedCoreDirect(ethBtcCl10, 2 ether, 8e6, bob);
        PositionState memory p10 = ethBtcCl10.getPositionState();
        // Gently push CL10 & CL1 near baseUpper - 3t (0.4 cbBTC steps so we don't overshoot baseUpper!)
        int24 targetEdge = p10.baseUpper - 3;
        for (uint256 i = 0; i < 40; ++i) {
            (, int24 t10,,,,) = ICLPool(ethBtcCl10.POOL()).slot0();
            if (t10 >= targetEdge) break;
            deal(BaseAddresses.CBBTC, attacker, 4e7);
            vm.startPrank(attacker);
            IERC20(BaseAddresses.CBBTC).approve(address(swapper), 4e7);
            swapper.swapExactIn(ethBtcCl10.POOL(), false, 4e7);
            vm.stopPrank();
        }
        (, int24 edgeTick,,,,) = ICLPool(ethBtcCl10.POOL()).slot0();
        for (uint256 i = 0; i < 40; ++i) {
            (, int24 t1,,,,) = ICLPool(ethBtcCl1.POOL()).slot0();
            if (t1 >= edgeTick) break;
            deal(BaseAddresses.CBBTC, attacker, 4e7);
            vm.startPrank(attacker);
            IERC20(BaseAddresses.CBBTC).approve(address(swapper), 4e7);
            swapper.swapExactIn(ethBtcCl1.POOL(), false, 4e7);
            vm.stopPrank();
        }
        _letTwapSettle(ethBtcCl10.POOL(), 1_900);

        // Rotate ethBtcMeta from Bunker into near-edge CL10 (re-entry after 6h+ with calm vol + healthy AERO)
        vm.warp(block.timestamp + 7 hours);
        vm.roll(block.number + 200);
        _refreshAllLiveFeeds();
        _mockFeedAtPoolSpot(ethBtcCl10.POOL());
        vm.mockCall(
            BaseAddresses.FEED_AERO_USD,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), int256(250_000_000), block.timestamp, block.timestamp, uint80(1))
        );
        // Poke vol first so lastTick syncs with pushed CL10 pool, then calm vol to 15% so re-entry unlocks cleanly
        ethBtcMeta.pokeVolatility();
        _setEthBtcVol(ethBtcMeta, 225, 225, uint40(block.timestamp));

        (bool shRe, uint8 reIdx,,,) = ethBtcMeta.quoteBestRotation();
        assertTrue(shRe, "re-entry eligible");
        ethBtcMeta.rotate(reIdx);

        // Restore live Chainlink AERO feed (matches on-chain AERO/WETH pool) and compound right on the ~99% edge vault!
        vm.clearMockedCalls();
        _refreshAllLiveFeeds();
        _mockFeedAtPoolSpot(ethBtcCl10.POOL());
        deal(BaseAddresses.AERO, address(ethBtcMeta), 50 ether);
        (, uint256 added) = ethBtcMeta.compoundAero();
        assertGt(added, 0, "P2-6: edge-ratio compoundAero succeeded without OrphanedRotationAssets");
    }

    /*//////////////////////////////////////////////////////////////
                  8. PASS-3 AUDIT REGRESSION PoC TESTS
    //////////////////////////////////////////////////////////////*/

    function test_AuditPass3_PoC_BunkerFullExitAndAeroSlippageLock() public {
        // Part A (P3-2): Withdraw 100% of active LPs in Bunker (leaving only DEAD_SHARES < 1 sat WETH + 1 sat cbBTC)
        // and verify next depositor deploys >99% cleanly without 18->8 dec truncation!
        deal(BaseAddresses.WETH, alice, 3 ether);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(ethBtcMeta), 3 ether);
        uint256 aliceSh = ethBtcMeta.depositWeth(3 ether, 1, alice);
        vm.stopPrank();
        vm.warp(block.timestamp + 2 hours);
        vm.roll(block.number + 100);
        _refreshAllLiveFeeds();
        _setEthBtcVol(ethBtcMeta, 25_000, 729, uint40(block.timestamp));
        ethBtcMeta.rotate(2);
        // Wait past 6h lock (if any tiny AERO was swept) so 100% is unlocked
        vm.warp(block.timestamp + 7 hours);
        vm.roll(block.number + 100);
        _refreshAllLiveFeeds();

        vm.prank(alice);
        ethBtcMeta.emergencyWithdrawUnderlying(aliceSh, alice);
        assertEq(ethBtcMeta.totalSupply(), ethBtcMeta.DEAD_SHARES(), "only DEAD_SHARES remain");

        // Bob deposits 1 WETH -> MUST deploy >95% of his 1 WETH into Bunker (NOT 0.03%!)
        deal(BaseAddresses.WETH, bob, 1 ether);
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(ethBtcMeta), 1 ether);
        uint256 bobSh = ethBtcMeta.depositWeth(1 ether, 1, bob);
        vm.stopPrank();
        assertGt(bobSh, 0);
        // Refunded cbBTC/WETH back to Bob must be tiny (< 3% of 1 ETH), NOT 99.96%!
        assertLt(IERC20(BaseAddresses.WETH).balanceOf(bob), 0.03 ether, "P3-2: minimal WETH refund after full Bunker exit");
        assertLt(IERC20(BaseAddresses.CBBTC).balanceOf(bob), 1e5, "P3-2: minimal cbBTC refund (no 99.96% mis-swap)");

        // Part B (P3-5): Rotating to USDC Cash Shelter with large AERO must NOT debit AERO slippage from principal oracle!
        deal(BaseAddresses.USDC, alice, 5_000e6);
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(usdcMeta), 5_000e6);
        usdcMeta.depositUsdc(5_000e6, 1, alice);
        vm.stopPrank();
        vm.warp(block.timestamp + 2 hours);
        vm.roll(block.number + 300);
        _refreshAllLiveFeeds();

        uint256 pricePre = oracleUsdcMeta.price();
        // Inject 5x principal in AERO right before Fast De-Risk rotate(4)
        deal(BaseAddresses.AERO, address(usdcMeta), 30_000 ether);
        _setUsdcVols(usdcMeta, 30_000, 3_600, 30_000, 2_025, uint40(block.timestamp));
        usdcMeta.rotate(4);
        uint256 pricePost = oracleUsdcMeta.price();
        // Unlocked principal oracle MUST stay >= 97% of pre-rotation price (never collapse from AERO swap slippage!)
        assertGe(pricePost, (pricePre * 9_700) / 10_000, "P3-5: Bunker AERO lock must never debit AERO slippage from principal");
    }

    function test_AuditPass3_PoC_DeadGauge30mCooldownAndResidualSweep() public {
        // Part A (P3-1): Active vault staked in dead gauge MUST enforce 30m DEAD_GAUGE_COOLDOWN (blocked at 15m, open at 30m)!
        deal(BaseAddresses.WETH, alice, 4 ether);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(ethBtcMeta), 4 ether);
        ethBtcMeta.depositWeth(4 ether, 1, alice);
        vm.stopPrank();
        vm.warp(block.timestamp + 2 hours);
        vm.roll(block.number + 100);
        _refreshAllLiveFeeds();
        vm.mockCall(
            BaseAddresses.FEED_AERO_USD,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), int256(250_000_000), block.timestamp, block.timestamp, uint80(1))
        );
        // Mark active CL10 (idx=1) gauge as dead (emissionCap == 0)
        vm.mockCall(
            BaseAddresses.CL_GAUGE_FACTORY,
            abi.encodeWithSignature("emissionCap(address)", ethBtcCl10.GAUGE()),
            abi.encode(uint256(0))
        );

        MetaVaultTelemetryLib.TelemetryCtx memory tctx = MetaVaultTelemetryLib.TelemetryCtx({
            clFactory: BaseAddresses.CL_FACTORY,
            gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
            sequencerFeed: BaseAddresses.SEQ_UPTIME_FEED,
            bridgeWethUsdc: BaseAddresses.POOL_WETH_USDC_CL50,
            bridgeUsdcCbBtc: BaseAddresses.POOL_USDC_CBBTC_CL50,
            aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
            weth: BaseAddresses.WETH,
            cbbtc: BaseAddresses.CBBTC,
            usdc: BaseAddresses.USDC,
            aero: BaseAddresses.AERO,
            feedEth: _feedEth(),
            feedBtc: _feedBtc(),
            feedUsdc: _feedUsdc(),
            feedAero: _feedAero()
        });
        address[2] memory vaults = [address(ethBtcCl1), address(ethBtcCl10)];
        VolOracleV4Lib.DualVolState memory calmVol = VolOracleV4Lib.DualVolState(225, 225, 0, uint40(block.timestamp));
        uint256 acc = ethBtcMeta.accountedCoreShares();
        uint256 tvl = ethBtcMeta.totalValueUsdX18();

        // At 15m (900s): MUST be blocked by 30m DEAD_GAUGE_COOLDOWN!
        MetaVaultV4TelemetryLib.EthBtcEval memory ev15m = MetaVaultV4TelemetryLib.evaluateEthBtcV4(
            tctx,
            vaults,
            1,
            acc,
            acc,
            acc,
            tvl,
            uint40(block.timestamp - 900),
            uint40(block.timestamp - 7 hours),
            MetaVaultV4TelemetryLib.ETHBTC_RE_ENTER_COOLDOWN,
            calmVol
        );
        assertFalse(ev15m.shouldRotate, "P3-1: dead-gauge twin exit must be blocked at 15m");
        assertEq(keccak256(bytes(ev15m.reason)), keccak256(bytes("Dead-gauge 30m cooldown active")));

        // At 30m (1_800s): unlocks cleanly!
        MetaVaultV4TelemetryLib.EthBtcEval memory ev30m = MetaVaultV4TelemetryLib.evaluateEthBtcV4(
            tctx,
            vaults,
            1,
            acc,
            acc,
            acc,
            tvl,
            uint40(block.timestamp - 1_800),
            uint40(block.timestamp - 7 hours),
            MetaVaultV4TelemetryLib.ETHBTC_RE_ENTER_COOLDOWN,
            calmVol
        );
        assertTrue(ev30m.shouldRotate, "P3-1: dead-gauge twin exit unlocks at 30m");

        // Part B (P3-6): Residual-only sweep with 0 AERO (FEE_EARNING mode) works via BOTH compoundAero() & pre-deposit hook!
        vm.clearMockedCalls();
        _refreshAllLiveFeeds();
        uint256 synthResWeth = 0.05 ether; // ~$150 residual with 0 AERO!
        deal(BaseAddresses.WETH, address(ethBtcMeta), IERC20(BaseAddresses.WETH).balanceOf(address(ethBtcMeta)) + synthResWeth);
        // Locate residualWeth slot (immediately after lockedBunkerBtc, or find by writing and verifying residualWeth())
        for (uint256 slot = 0; slot < 40; ++slot) {
            bytes32 orig = vm.load(address(ethBtcMeta), bytes32(slot));
            vm.store(address(ethBtcMeta), bytes32(slot), bytes32(synthResWeth));
            if (ethBtcMeta.residualWeth() == synthResWeth) break;
            vm.store(address(ethBtcMeta), bytes32(slot), orig);
        }
        assertEq(ethBtcMeta.residualWeth(), synthResWeth, "synthetic residualWeth set");
        assertEq(IERC20(BaseAddresses.AERO).balanceOf(address(ethBtcMeta)), 0, "0 AERO balance");

        // Deposit by Bob MUST auto-sweep the $150 residual BEFORE pricing Bob's shares (0 dilution!)
        uint256 coreBefore = ethBtcMeta.accountedCoreShares();
        deal(BaseAddresses.WETH, bob, 0.5 ether);
        vm.startPrank(bob);
        IERC20(BaseAddresses.WETH).approve(address(ethBtcMeta), 0.5 ether);
        ethBtcMeta.depositWeth(0.5 ether, 1, bob);
        vm.stopPrank();
        assertLt(ethBtcMeta.residualWeth(), 1e14, "P3-6: pre-deposit hook auto-swept residual with 0 AERO");
        assertGt(ethBtcMeta.accountedCoreShares(), coreBefore, "P3-6: residual deployed into accountedCoreShares");
    }

    /*//////////////////////////////////////////////////////////////
                  9. PASS-4 AUDIT REGRESSION PoC TESTS
    //////////////////////////////////////////////////////////////*/

    function test_AuditPass4_PoC_NonDirtyScaling_And_DriftExcessSelfHeal() public {
        // Part A (P4-2): Non-dirty CoreVaultV4 with 10-15% limitTokenId MUST score identically for isCurrent vs !isCurrent
        // (eliminates organic 15m twin-hop ping-pong churn!)
        _seedCoreDirect(ethBtcCl10, 2 ether, 8e6, alice);
        PositionState memory p0 = ethBtcCl10.getPositionState();
        address pool10 = ethBtcCl10.POOL();

        // Push spot slightly below baseLower -> zero-swap trail (potentially leaving residual limitTokenId)
        _pushPoolToTick(pool10, p0.baseLower - 45, true);
        _letTwapSettle(pool10, 1_900);
        ethBtcCl10.rebalance(address(0), "");

        // Wait 12h+ so isDriftCap is ALSO active, AND verify scoring parity between isCurrent=true & isCurrent=false!
        _letTwapSettle(pool10, 12 hours + 60);

        VolOracleLib.CandidateScoreReq memory rCur = VolOracleLib.CandidateScoreReq({
            clFactory: BaseAddresses.CL_FACTORY,
            gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
            aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
            weth: BaseAddresses.WETH,
            cbbtc: BaseAddresses.CBBTC,
            usdc: BaseAddresses.USDC,
            aero: BaseAddresses.AERO,
            feedEth: _feedEth(),
            feedBtc: _feedBtc(),
            feedUsdc: _feedUsdc(),
            feedAero: _feedAero(),
            cvAddr: address(ethBtcCl10),
            evalUsdX18: 5_000e18,
            isCurrent: true,
            curCoreBal: ethBtcCl10.balanceOf(alice),
            excludePoolLiq: 0,
            excludeStakedLiq: 0,
            excludePoolLiq24h: 0,
            excludeStakedLiq24h: 0
        });
        VolOracleLib.CandidateScoreReq memory rRiv = rCur;
        rRiv.isCurrent = false;
        rRiv.curCoreBal = 0;

        VolOracleV4Lib.CandidateScoreV4 memory scCur = VolOracleV4Lib.scoreCandidateV4(rCur);
        VolOracleV4Lib.CandidateScoreV4 memory scRiv = VolOracleV4Lib.scoreCandidateV4(rRiv);
        assertTrue(scCur.healthy && scRiv.healthy);
        assertEq(scCur.bestGrossAprBps, scRiv.bestGrossAprBps, "P4-2: non-dirty vault scores identically for current vs rival");

        // Part B (P4-4): When BOTH isDriftCap (>=12h) AND excessIdle (>5%) are active with driftAuctionStart == 0,
        // ensureTargetCleanForEntryV4 MUST heal atomically via fee+35 bps direct-pool rebalance!
        // Inject >6% idle WETH directly into CoreVaultV4._pos.idle0 + backing WETH balance so _isVaultDirtyV4 == true
        uint256 extraIdle = 0.25 ether;
        deal(BaseAddresses.WETH, address(ethBtcCl10), IERC20(BaseAddresses.WETH).balanceOf(address(ethBtcCl10)) + extraIdle);
        bool patched;
        for (uint256 slot = 0; slot < 45; ++slot) {
            bytes32 orig = vm.load(address(ethBtcCl10), bytes32(slot));
            uint256 nextVal = (uint256(orig) & uint256(type(uint128).max)) | (extraIdle << 128);
            vm.store(address(ethBtcCl10), bytes32(slot), bytes32(nextVal));
            if (ethBtcCl10.getPositionState().idle0 == extraIdle) {
                patched = true;
                break;
            }
            vm.store(address(ethBtcCl10), bytes32(slot), orig);
        }
        assertTrue(patched, "idle0 patched");
        assertEq(ethBtcCl10.driftState().driftAuctionStart, 0, "driftAuctionStart is 0");
        // Must heal atomically via MetaVaultV4TelemetryLib.ensureTargetCleanForEntryV4 WITHOUT needing pokeDrift()!
        MetaVaultV4TelemetryLib.ensureTargetCleanForEntryV4(address(ethBtcCl10));
        assertLt(ethBtcCl10.getPositionState().idle0, 1e14, "P4-4: drift+excessIdle healed atomically without pokeDrift");
        assertEq(ethBtcCl10.driftState().driftDir, 0, "P4-4: drift cleared by atomic self-heal");
    }

    /*//////////////////////////////////////////////////////////////
                  10. PASS-5 AUDIT REGRESSION PoC TESTS
    //////////////////////////////////////////////////////////////*/

    function test_AuditPass5_PoC_OorLockupPin_ZeroSwapAuction_And_DustStreamCommit() public {
        // Part A (P5-1 + P5-2):
        //   1. Zero-swap OOR single-sided trail MUST NOT arm rebalanceAuctionStart via pokeOutOfRange()!
        //   2. OOR early-unstake inside minStakeBlocks MUST arm oorRestakeNotBefore so attacker cannot pin lockup via syncYieldMode()!
        _seedCoreDirect(ethBtcCl10, 2 ether, 8e6, alice);
        _seedCoreDirect(ethBtcCl10, 0.05 ether, 2e5, attacker);
        PositionState memory p0 = ethBtcCl10.getPositionState();
        address pool10 = ethBtcCl10.POOL();

        // Push spot below baseLower - 45 -> single-sided zero-swap trail eligible!
        _pushPoolToTick(pool10, p0.baseLower - 45, true);
        _letTwapSettle(pool10, 1_900);

        // P5-2: pokeOutOfRange() on zero-swap trail MUST NOT arm phantom rebalanceAuctionStart!
        ethBtcCl10.pokeOutOfRange();
        assertEq(ethBtcCl10.getPositionState().rebalanceAuctionStart, 0, "P5-2: zero-swap trail must not arm Dutch auction");

        // Now trail single-sided (stakes OOR mainTokenId -> enters minStakeBlocks lockup!)
        ethBtcCl10.rebalance(address(0), "");
        (bool lockedNow,) = ethBtcCl10.isLockupActive();
        assertTrue(lockedNow, "freshly staked OOR mainTokenId is inside minStakeBlocks");

        // Attacker withdraws 2% shares inside first half of minStakeBlocks (OOR penalty == 0 -> unstakes mainTokenId)
        vm.roll(block.number + 5);
        vm.warp(block.timestamp + 10);
        uint256 atkSh = ethBtcCl10.balanceOf(attacker);
        vm.prank(attacker);
        (uint256 out0, uint256 out1) = ethBtcCl10.withdraw(atkSh, 0, 0, attacker, false);

        // Attacker re-deposits exact tokens and attempts syncYieldMode() to reset depositBlock -> MUST REVERT!
        vm.startPrank(attacker);
        if (out0 > 0) IERC20(ethBtcCl10.TOKEN0()).approve(address(ethBtcCl10), out0);
        if (out1 > 0) IERC20(ethBtcCl10.TOKEN1()).approve(address(ethBtcCl10), out1);
        ethBtcCl10.deposit(out0, out1, 0, attacker);
        vm.stopPrank();

        assertGt(ethBtcCl10.driftState().oorRestakeNotBefore, block.number, "P5-1: oorRestakeNotBefore armed");
        vm.expectRevert(CoreVaultLogicV4Lib.YieldSwitchNotEligible.selector);
        ethBtcCl10.syncYieldMode();

        // Part B (P5-3): Wallet dust in [1e15, $2/pAero) MUST NOT block compoundAero() from committing activeCore stream!
        vm.clearMockedCalls();
        _refreshAllLiveFeeds();
        deal(BaseAddresses.USDC, bob, 5_000e6);
        vm.startPrank(bob);
        IERC20(BaseAddresses.USDC).approve(address(usdcMeta), 5_000e6);
        usdcMeta.depositUsdc(5_000e6, 1, bob);
        vm.stopPrank();
        // Second deposit while inside minStakeBlocks sets ethUsdcCl50.hadLockedDeposit == true!
        vm.roll(block.number + 5);
        vm.warp(block.timestamp + 10);
        deal(BaseAddresses.USDC, alice, 1_000e6);
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(usdcMeta), 1_000e6);
        usdcMeta.depositUsdc(1_000e6, 1, alice);
        vm.stopPrank();

        // Roll past minStakeBlocks and inject 0.05 AERO dust ($0.03 < $2, >= 1e15) into usdcMeta!
        vm.roll(block.number + 300);
        vm.warp(block.timestamp + 600);
        _refreshAllLiveFeeds();
        deal(BaseAddresses.AERO, address(usdcMeta), 5e16);
        assertTrue(ethUsdcCl50.getAeroStreamState().hadLockedDeposit, "hadLockedDeposit armed");

        // compoundAero() MUST succeed (returning 0, 0) and clear hadLockedDeposit / start 6h stream (NOT revert NothingToCompound!)
        (uint256 spent, uint256 added) = usdcMeta.compoundAero();
        assertEq(spent, 0);
        assertEq(added, 0);
        assertFalse(ethUsdcCl50.getAeroStreamState().hadLockedDeposit, "P5-3: stream committed despite dust AERO");
    }

    /*//////////////////////////////////////////////////////////////
                  11. PASS-6 AUDIT REGRESSION PoC TESTS
    //////////////////////////////////////////////////////////////*/

    function test_AuditPass6_PoC_FlashSwapSyncBlocked_And_DirtyLockedRivalExcluded() public {
        // Part A (P6-1): 1-TX flash-swap spot into [baseLower, baseUpper) MUST NOT bypass oorRestakeNotBefore!
        _seedCoreDirect(ethBtcCl10, 2 ether, 8e6, alice);
        _seedCoreDirect(ethBtcCl10, 0.05 ether, 2e5, attacker);
        PositionState memory p0 = ethBtcCl10.getPositionState();
        address pool10 = ethBtcCl10.POOL();

        _pushPoolToTick(pool10, p0.baseLower - 45, true);
        _letTwapSettle(pool10, 1_900);
        ethBtcCl10.rebalance(address(0), "");

        // Attacker withdraws inside minStakeBlocks while OOR -> unstakes mainTokenId & arms oorRestakeNotBefore
        vm.roll(block.number + 5);
        vm.warp(block.timestamp + 10);
        uint256 atkSh = ethBtcCl10.balanceOf(attacker);
        vm.prank(attacker);
        (uint256 out0, uint256 out1) = ethBtcCl10.withdraw(atkSh, 0, 0, attacker, false);

        // Same block: attacker re-deposits AND flash-swaps spot BACK INSIDE [baseLower, baseUpper) while twap5m stays OOR!
        vm.startPrank(attacker);
        if (out0 > 0) IERC20(ethBtcCl10.TOKEN0()).approve(address(ethBtcCl10), out0);
        if (out1 > 0) IERC20(ethBtcCl10.TOKEN1()).approve(address(ethBtcCl10), out1);
        ethBtcCl10.deposit(out0, out1, 0, attacker);
        vm.stopPrank();

        PositionState memory pTrailed = ethBtcCl10.getPositionState();
        // Flash-swap pool spot UP into [baseLower, baseUpper) in the exact same block (twap5m still < baseLower!)
        _pushPoolToTick(pool10, pTrailed.baseLower + 5, false);
        (, int24 flashSpot,,,,) = ICLPool(pool10).slot0();
        assertGe(flashSpot, pTrailed.baseLower, "spot flash-pushed inside base range");

        // syncYieldMode() MUST STILL REVERT because twap5m is still OOR (bothInRange == false -> oorRestakeNotBefore blocks!)
        vm.expectRevert(CoreVaultLogicV4Lib.YieldSwitchNotEligible.selector);
        ethBtcCl10.syncYieldMode();

        // Part B (P6-2): Dirty + locked rival vault MUST be marked unhealthy by scoreCandidateV4 (cannot deadlock rotate/de-risk)!
        vm.clearMockedCalls();
        _refreshAllLiveFeeds();
        _seedCoreDirect(ethBtcCl1, 2 ether, 8e6, bob);
        // ethBtcCl1 is freshly staked (inside minStakeBlocks lockup!) -> inject >6% idle0 so it is dirty AND locked
        uint256 extraIdle = 0.25 ether;
        deal(BaseAddresses.WETH, address(ethBtcCl1), IERC20(BaseAddresses.WETH).balanceOf(address(ethBtcCl1)) + extraIdle);
        bool patched;
        for (uint256 slot = 0; slot < 45; ++slot) {
            bytes32 orig = vm.load(address(ethBtcCl1), bytes32(slot));
            uint256 nextVal = (uint256(orig) & uint256(type(uint128).max)) | (extraIdle << 128);
            vm.store(address(ethBtcCl1), bytes32(slot), bytes32(nextVal));
            if (ethBtcCl1.getPositionState().idle0 == extraIdle) {
                patched = true;
                break;
            }
            vm.store(address(ethBtcCl1), bytes32(slot), orig);
        }
        assertTrue(patched, "ethBtcCl1 idle0 patched");
        (bool cl1Locked,) = ethBtcCl1.isLockupActive();
        assertTrue(cl1Locked, "ethBtcCl1 is locked in minStakeBlocks");

        VolOracleV4Lib.CandidateScoreV4 memory scDirtyLocked = VolOracleV4Lib.scoreCandidateV4(
            VolOracleLib.CandidateScoreReq({
                clFactory: BaseAddresses.CL_FACTORY,
                gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                weth: BaseAddresses.WETH,
                cbbtc: BaseAddresses.CBBTC,
                usdc: BaseAddresses.USDC,
                aero: BaseAddresses.AERO,
                feedEth: _feedEth(),
                feedBtc: _feedBtc(),
                feedUsdc: _feedUsdc(),
                feedAero: _feedAero(),
                cvAddr: address(ethBtcCl1),
                evalUsdX18: 5_000e18,
                isCurrent: false,
                curCoreBal: 0,
                excludePoolLiq: 0,
                excludeStakedLiq: 0,
                excludePoolLiq24h: 0,
                excludeStakedLiq24h: 0
            })
        );
        assertFalse(scDirtyLocked.healthy, "P6-2: dirty + locked rival MUST be marked unhealthy (cannot deadlock Fast De-Risk)");
    }

    /*//////////////////////////////////////////////////////////////
                  12. PASS-7 AUDIT REGRESSION PoC TESTS
    //////////////////////////////////////////////////////////////*/

    function test_AuditPass7_PoC_Twap5mDeadbandAuctionResetAndReseedDriftWipe() public {
        // Part A (P7-1): 2-tick flash-nudge past CL100 deadband MUST NOT arm auction while twap5m is inside deadband,
        // and retreating twap5m back inside deadband MUST allow pokeOutOfRange() to reset an aging OOR auction!
        _seedCoreDirect(ethUsdcCl100, 1 ether, 3_000e6, alice);
        PositionState memory p0 = ethUsdcCl100.getPositionState();
        address pool100 = ethUsdcCl100.POOL();

        // Push spot into deadband zone (below baseLower - 10, > baseLower - 50) and let 5m TWAP settle there
        for (uint256 i = 0; i < 60; ++i) {
            (, int24 t,,,,) = ICLPool(pool100).slot0();
            if (t <= p0.baseLower - 20) break;
            deal(BaseAddresses.WETH, attacker, 15 ether);
            vm.startPrank(attacker);
            IERC20(BaseAddresses.WETH).approve(address(swapper), 15 ether);
            swapper.swapExactIn(pool100, true, 15 ether);
            vm.stopPrank();
        }
        (, int24 tDeadband,,,,) = ICLPool(pool100).slot0();
        assertLe(tDeadband, p0.baseLower - 15, "pushed into deadband");
        assertGt(tDeadband, p0.baseLower - 50, "still inside deadband");
        _letTwapSettle(pool100, 1_900);

        // Now flash-nudge spot gently past baseLower - 50 (landing in [baseLower - 90, baseLower - 55]) in 1 tx
        // while twap5m stays inside deadband!
        for (uint256 i = 0; i < 60; ++i) {
            (, int24 t,,,,) = ICLPool(pool100).slot0();
            if (t <= p0.baseLower - 55) break;
            deal(BaseAddresses.WETH, attacker, 1 ether);
            vm.startPrank(attacker);
            IERC20(BaseAddresses.WETH).approve(address(swapper), 1 ether);
            swapper.swapExactIn(pool100, true, 1 ether);
            vm.stopPrank();
        }
        (, int24 tPast,,,,) = ICLPool(pool100).slot0();
        assertLe(tPast, p0.baseLower - 55, "pushed past deadband");
        assertGt(tPast, p0.baseLower - 100, "inside straddle grid bucket");
        _mockFeedAtPoolSpot(pool100);
        ethUsdcCl100.pokeOutOfRange();
        assertEq(ethUsdcCl100.getPositionState().rebalanceAuctionStart, 0, "P7-1: 1-tx flash-nudge cannot pre-arm OOR auction");

        // Now let 30m & 5m TWAP genuinely settle past baseLower - 55 -> pokeOutOfRange arms auction!
        _letTwapSettle(pool100, 1_900);
        ethUsdcCl100.pokeOutOfRange();
        assertGt(ethUsdcCl100.getPositionState().rebalanceAuctionStart, 0, "P7-1: genuine OOR arms auction");

        // Now price retreats back into the deadband [baseLower - 40, baseLower - 10] and 5m TWAP settles there ->
        // pokeOutOfRange() MUST reset rebalanceAuctionStart = 0 so it cannot silently age to 80 bps!
        for (uint256 i = 0; i < 60; ++i) {
            (, int24 t,,,,) = ICLPool(pool100).slot0();
            if (t >= p0.baseLower - 30) break;
            deal(BaseAddresses.USDC, attacker, 2_000e6);
            vm.startPrank(attacker);
            IERC20(BaseAddresses.USDC).approve(address(swapper), 2_000e6);
            swapper.swapExactIn(pool100, false, 2_000e6);
            vm.stopPrank();
        }
        (, int24 tRetreat,,,,) = ICLPool(pool100).slot0();
        assertGe(tRetreat, p0.baseLower - 35, "retreated into deadband");
        assertLt(tRetreat, p0.baseLower, "still below baseLower so pokeOutOfRange executes deadband reset");
        _letTwapSettle(pool100, 600);
        ethUsdcCl100.pokeOutOfRange();
        assertEq(ethUsdcCl100.getPositionState().rebalanceAuctionStart, 0, "P7-1: deadband retreat resets OOR auction");

        // Part B (P7-2): Emptying & re-seeding CoreVaultV4 MUST wipe ALL stale DriftState timers & driftAuctionStart!
        vm.clearMockedCalls();
        _refreshAllLiveFeeds();
        _seedCoreDirect(ethBtcCl10, 2 ether, 8e6, bob);
        PositionState memory eb0 = ethBtcCl10.getPositionState();
        address pool10 = ethBtcCl10.POOL();

        _pushPoolToTick(pool10, eb0.baseLower - 45, true);
        _letTwapSettle(pool10, 1_900);
        ethBtcCl10.rebalance(address(0), "");
        _letTwapSettle(pool10, 12 hours + 60);
        ethBtcCl10.pokeDrift();
        assertGt(ethBtcCl10.driftState().driftAuctionStart, 0, "driftAuctionStart armed before empty");

        // Empty 100% of bob's shares -> activeSupply == 0 -> P11-1 immediately wipes drift & blocks empty pokeDrift!
        uint256 bobSh = ethBtcCl10.balanceOf(bob);
        vm.prank(bob);
        ethBtcCl10.withdraw(bobSh, 0, 0, bob, false);
        assertEq(ethBtcCl10.activeSupply(), 0);
        assertEq(ethBtcCl10.driftState().driftAuctionStart, 0, "P11-1: emptying vault wipes driftAuctionStart immediately");
        vm.expectRevert(CoreVaultV4.InRangeCannotPoke.selector);
        ethBtcCl10.pokeDrift();

        // Re-seed ethBtcCl10 -> delete _drift MUST wipe stale driftSince, startMidTick, driftAuctionStart!
        _seedCoreDirect(ethBtcCl10, 2 ether, 8e6, alice);
        CoreVaultLogicV4Lib.DriftState memory dAfter = ethBtcCl10.driftState();
        assertEq(dAfter.driftAuctionStart, 0, "P7-2: re-seed wiped stale driftAuctionStart");
        assertEq(dAfter.driftDir, 0, "P7-2: re-seed cleared stale driftDir");
    }

    /*//////////////////////////////////////////////////////////////
                  13. PASS-8 AUDIT REGRESSION PoC TESTS
    //////////////////////////////////////////////////////////////*/

    function test_AuditPass8_PoC_LockupAuctionWipe_BunkerAeroLock_AndSubSatoshiGuard() public {
        // Part A (P8-4): Sub-satoshi Bunker withdrawal (wSlice > 0, bSlice == 0) MUST revert ZeroAmount()!
        deal(BaseAddresses.WETH, alice, 1 ether);
        vm.startPrank(alice);
        IERC20(BaseAddresses.WETH).approve(address(ethBtcMeta), 1 ether);
        ethBtcMeta.depositWeth(1 ether, 1, alice);
        vm.stopPrank();

        // Force Fast De-Risk -> Idle 50/50 Bunker
        _setEthBtcVol(ethBtcMeta, 15_000, 15_000, uint40(vm.getBlockTimestamp()));
        vm.warp(vm.getBlockTimestamp() + 2 hours);
        vm.roll(vm.getBlockNumber() + 3_600);
        _refreshAllLiveFeeds();
        ethBtcMeta.rotate(2);
        assertEq(ethBtcMeta.activeIndex(), 2, "in Idle 50/50 Bunker");

        (, uint256 uB) = ethBtcMeta.unlockedBunkerBalances();
        uint256 totSup = ethBtcMeta.totalSupply();
        uint256 subSatShares = totSup / (uB * 2);
        assertGt(subSatShares, 0, "sub-satoshi shares > 0");
        vm.prank(alice);
        vm.expectRevert(EthBtcMetaVaultV4.ZeroAmount.selector);
        ethBtcMeta.emergencyWithdrawUnderlying(subSatShares, alice);
        vm.prank(alice);
        vm.expectRevert(EthBtcMetaVaultV4.ZeroAmount.selector);
        ethBtcMeta.withdrawWeth(subSatShares, 0, alice);

        // Part B (P8-3): Cash Shelter -> LP sweeps wallet AERO & 6h-locks it, and fails closed if pAero == 0!
        deal(BaseAddresses.USDC, alice, 5_000e6);
        vm.startPrank(alice);
        IERC20(BaseAddresses.USDC).approve(address(usdcMeta), 5_000e6);
        usdcMeta.depositUsdc(5_000e6, 1, alice);
        vm.stopPrank();

        _setUsdcVols(usdcMeta, 15_000, 15_000, 15_000, 15_000, uint40(vm.getBlockTimestamp()));
        vm.warp(vm.getBlockTimestamp() + 2 hours);
        vm.roll(vm.getBlockNumber() + 3_600);
        _refreshAllLiveFeeds();
        usdcMeta.rotate(4);
        assertEq(usdcMeta.activeIndex(), 4, "in Idle Cash Shelter");

        deal(BaseAddresses.AERO, address(usdcMeta), 200e18);

        _setUsdcVols(usdcMeta, 1_500, 1_500, 1_500, 1_500, uint40(vm.getBlockTimestamp()));
        vm.warp(vm.getBlockTimestamp() + 13 hours);
        vm.roll(vm.getBlockNumber() + 20_000);
        _refreshAllLiveFeeds();

        (, uint8 bestIdx,,,) = usdcMeta.quoteBestRotation();
        assertLt(bestIdx, 4, "LP re-entry eligible");

        // Verify fail-closed when BOTH AERO Chainlink feed & AERO/WETH TWAP fail (pAero == 0)
        vm.mockCall(
            BaseAddresses.FEED_AERO_USD,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), int256(0), uint256(0), uint256(0), uint80(1))
        );
        vm.mockCallRevert(
            BaseAddresses.POOL_AERO_WETH_CL200,
            abi.encodeWithSignature("observe(uint32[])"),
            bytes("TWAP_FAIL")
        );
        vm.expectRevert();
        usdcMeta.rotate(bestIdx);

        // Restore fresh AERO oracle -> Cash Shelter -> LP sweeps 200 AERO AND 6h-locks the AERO portion!
        vm.clearMockedCalls();
        _refreshAllLiveFeeds();
        (, uint256 aeroSwapped) = usdcMeta.rotate(bestIdx);
        assertEq(aeroSwapped, 200e18, "P8-3: Cash Shelter -> LP swept wallet AERO");
        assertEq(IERC20(BaseAddresses.AERO).balanceOf(address(usdcMeta)), 0, "P8-3: zero unswept wallet AERO");
        assertGt(usdcMeta.lockedProfitCoreShares(), 0, "P8-3: swept wallet AERO 6h-locked against dilution bypass");

        // Part C (P8-1): Re-staking mainTokenId via withdraw() during an in-range Drift-Cap auction on live
        // ethUsdcCl50 (real Base minStakeBlocks > 0) MUST immediately clear driftAuctionStart!
        _seedCoreDirect(ethUsdcCl50, 4 ether, 12_000e6, bob);
        PositionState memory p0 = ethUsdcCl50.getPositionState();
        address pool50 = ethUsdcCl50.POOL();

        // Push spot cleanly into lower edge [baseLower + 5, baseLower + 45] (>80% WETH, STILL IN-RANGE!) in 1 exact swap
        deal(BaseAddresses.WETH, attacker, 50_000 ether);
        vm.startPrank(attacker);
        IERC20(BaseAddresses.WETH).approve(address(swapper), 50_000 ether);
        swapper.swapToSqrtLimit(pool50, true, 50_000 ether, _sqrtAtTick(p0.baseLower + 35));
        vm.stopPrank();
        (, int24 tEdge,,,,) = ICLPool(pool50).slot0();
        assertGe(tEdge, p0.baseLower, "still in-range");
        assertLe(tEdge, p0.baseLower + 45, "drifted >80% WETH while in-range");

        _letTwapSettle(pool50, 1_900);
        ethUsdcCl50.pokeDrift();
        assertEq(ethUsdcCl50.driftState().driftDir, -1, "armed >80% WETH drift while in-range");
        _letTwapSettle(pool50, 12 hours + 60);
        vm.roll(vm.getBlockNumber() + 400);
        ethUsdcCl50.pokeDrift();
        assertGt(ethUsdcCl50.driftState().driftAuctionStart, 0, "driftAuctionStart armed at 0 bps");

        // Trigger permissionless >0.40% withdraw while in-range -> P9-3 auctionGrace pauses restaking so
        // Drift-Cap Dutch auction stays alive instead of re-locking; AND P10-1 verifies VolOracleV4Lib
        // recognizes driftAuctionGraceUntil (460 blocks) as normal grace (NOT dead-emission early-exit grace!)
        uint256 bobBal = ethUsdcCl50.balanceOf(bob);
        vm.prank(bob);
        ethUsdcCl50.withdraw(bobBal / 20, 0, 0, bob, false);
        (bool lockedDuringGrace,) = ethUsdcCl50.isLockupActive();
        assertFalse(lockedDuringGrace, "P9-3: auctionGrace blocks mid-auction restake lockup");
        assertGt(ethUsdcCl50.driftState().driftAuctionStart, 0, "P9-3: Drift-Cap auction preserved across withdraw");
        assertGt(ethUsdcCl50.driftState().driftAuctionGraceUntil, vm.getBlockNumber() + 300, "P10-1: driftAuctionGraceUntil recorded");

        _refreshFeed(BaseAddresses.FEED_CBBTC_USD);
        _refreshFeed(BaseAddresses.FEED_USDC_USD);
        _refreshFeed(BaseAddresses.FEED_AERO_USD);
        VolOracleV4Lib.CandidateScoreV4 memory scGrace = VolOracleV4Lib.scoreCandidateV4(
            VolOracleLib.CandidateScoreReq({
                clFactory: BaseAddresses.CL_FACTORY,
                gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                weth: BaseAddresses.WETH,
                cbbtc: BaseAddresses.CBBTC,
                usdc: BaseAddresses.USDC,
                aero: BaseAddresses.AERO,
                feedEth: _feedEth(),
                feedBtc: _feedBtc(),
                feedUsdc: _feedUsdc(),
                feedAero: _feedAero(),
                cvAddr: address(ethUsdcCl50),
                evalUsdX18: 5_000e18,
                isCurrent: false,
                curCoreBal: 0,
                excludePoolLiq: 0,
                excludeStakedLiq: 0,
                excludePoolLiq24h: 0,
                excludeStakedLiq24h: 0
            })
        );
        assertTrue(scGrace.healthy, "P10-1: 460-block drift auction grace MUST NOT disqualify rival");
        assertApproxEqAbs(
            scGrace.bestGrossAprBps,
            scGrace.aeroAprBps,
            50,
            "P10-1: 460-block drift auction grace MUST keep AERO APR (no spurious Fast De-Risk)"
        );

        // Advance past 460-block auctionGrace (within 1800s auction expiry) -> withdraw now re-stakes & P8-1 wipes auction!
        vm.roll(vm.getBlockNumber() + 470);
        vm.prank(bob);
        ethUsdcCl50.withdraw(bobBal / 20, 0, 0, bob, false);
        (bool nowLocked,) = ethUsdcCl50.isLockupActive();
        assertTrue(nowLocked, "ethUsdcCl50 re-entered live minStakeBlocks lockup after auctionGrace");
        assertEq(ethUsdcCl50.driftState().driftAuctionStart, 0, "P8-1: re-stake lockup cleared driftAuctionStart");
        assertEq(ethUsdcCl50.driftState().driftAuctionDir, 0, "P8-1: re-stake lockup cleared driftAuctionDir");
    }

    /*//////////////////////////////////////////////////////////////
                  14. PASS-9 AUDIT REGRESSION PoC TESTS
    //////////////////////////////////////////////////////////////*/

    function test_AuditPass9_PoC_CbBtcDeadLiq7x_CrashDirtyExclusion_AndCl100SinglePass() public {
        // Part A (P9-4): 8-decimal cbBTC CoreVaultV4 permanently locks >= 7x deadLiquidity (>= 28 satoshis)
        // in DEAD_ADDRESS so 1-satoshi dust idle can NEVER poison a cbBTC vault into an un-healable dirty state!
        _seedCoreDirect(ethBtcCl1, 1 ether, 4e6, alice);
        uint256 deadBal = ethBtcCl1.balanceOf(ethBtcCl1.DEAD_ADDRESS());
        PositionState memory p1 = ethBtcCl1.getPositionState();
        assertGe(deadBal, uint256(p1.deadLiquidity) * ethBtcCl1.INITIAL_SHARE_MULTIPLIER() * 7, "P9-4: 7x deadShares");

        // Withdraw all except 1 wei of alice's shares -> remaining baseV1 MUST still be >= 28 satoshis!
        vm.roll(vm.getBlockNumber() + 100);
        vm.warp(vm.getBlockTimestamp() + 200);
        _refreshAllLiveFeeds();
        uint256 aSh = ethBtcCl1.balanceOf(alice);
        vm.prank(alice);
        ethBtcCl1.withdraw(aSh - 1, 0, 0, alice, false);
        (uint128 lb,,,,,) = ethBtcCl1.totalBuckets();
        (uint160 sq,,,,,) = ICLPool(ethBtcCl1.POOL()).slot0();
        (uint256 baseV1,,) = StrategyMathLib.computeBucketValues1(sq, p1.baseLower, p1.baseUpper, lb, 0, 0, 0, 0, 0);
        assertGe(baseV1, 25, "P9-4: post-full-exit baseV1 >= 25 satoshis (1-sat dust idle * 20 <= baseV1, NEVER dirty!)");

        // Part B (P9-2): Dirty non-current rival whose 5m TWAP diverged from 30m TWAP > maxDeviationTicks during
        // a crash MUST be disqualified by scoreCandidateV4 so it cannot deadlock rotate() / Fast De-Risk!
        _seedCoreDirect(ethUsdcCl100, 2 ether, 6_000e6, bob);
        vm.roll(vm.getBlockNumber() + 400);
        vm.warp(vm.getBlockTimestamp() + 1_900);
        _refreshAllLiveFeeds();
        // Inject 6% idle0 into ethUsdcCl100 (dirty, unlocked, off cooldown)
        PositionState memory eu = ethUsdcCl100.getPositionState();
        (uint128 lbEu,,,,,) = ethUsdcCl100.totalBuckets();
        (uint160 sqEu,,,,,) = ICLPool(ethUsdcCl100.POOL()).slot0();
        (uint256 b0Eu,) = StrategyMathLib.getAmountsForLiquidity(sqEu, eu.baseLower, eu.baseUpper, lbEu, false);
        uint128 injectIdle0 = uint128(b0Eu / 4); // ~12.5% of total base (> 5% dirty)
        deal(BaseAddresses.WETH, address(ethUsdcCl100), IERC20(BaseAddresses.WETH).balanceOf(address(ethUsdcCl100)) + injectIdle0);
        bool patched;
        for (uint256 slot = 0; slot < 40; ++slot) {
            bytes32 orig = vm.load(address(ethUsdcCl100), bytes32(slot));
            bytes32 mod = bytes32((uint256(orig) & type(uint128).max) | (uint256(injectIdle0) << 128));
            vm.store(address(ethUsdcCl100), bytes32(slot), mod);
            if (ethUsdcCl100.getPositionState().idle0 == injectIdle0) {
                patched = true;
                break;
            }
            vm.store(address(ethUsdcCl100), bytes32(slot), orig);
        }
        assertTrue(patched, "ethUsdcCl100 idle0 patched");

        // Push pool100 down by ~180 ticks (inside [baseLower, baseUpper)) and wait 6m so twap5m settles while twap30m lags > 50t!
        _pushPoolToTick(ethUsdcCl100.POOL(), eu.baseLower + 5, true);
        _letTwapSettle(ethUsdcCl100.POOL(), 360);
        VolOracleV4Lib.CandidateScoreV4 memory scCrash = VolOracleV4Lib.scoreCandidateV4(
            VolOracleLib.CandidateScoreReq({
                clFactory: BaseAddresses.CL_FACTORY,
                gaugeFactory: BaseAddresses.CL_GAUGE_FACTORY,
                aeroWethPool: BaseAddresses.POOL_AERO_WETH_CL200,
                weth: BaseAddresses.WETH,
                cbbtc: BaseAddresses.CBBTC,
                usdc: BaseAddresses.USDC,
                aero: BaseAddresses.AERO,
                feedEth: _feedEth(),
                feedBtc: _feedBtc(),
                feedUsdc: _feedUsdc(),
                feedAero: _feedAero(),
                cvAddr: address(ethUsdcCl100),
                evalUsdX18: 5_000e18,
                isCurrent: false,
                curCoreBal: 0,
                excludePoolLiq: 0,
                excludeStakedLiq: 0,
                excludePoolLiq24h: 0,
                excludeStakedLiq24h: 0
            })
        );
        assertFalse(scCrash.healthy, "P9-2: dirty rival with |twap5m - twap30m| > maxDeviationTicks MUST be disqualified");
    }

    /*//////////////////////////////////////////////////////////////
                       STORAGE & FEED HELPERS
    //////////////////////////////////////////////////////////////*/

    function _refreshAllLiveFeeds() internal {
        _refreshFeed(BaseAddresses.FEED_ETH_USD);
        _refreshFeed(BaseAddresses.FEED_CBBTC_USD);
        _refreshFeed(BaseAddresses.FEED_USDC_USD);
        _refreshFeed(BaseAddresses.FEED_AERO_USD);
    }

    function _refreshFeed(address feed) internal {
        (, int256 ans,,,) = _readRawFeed(feed);
        vm.mockCall(
            feed,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), ans, block.timestamp, block.timestamp, uint80(1))
        );
    }

    function _readRawFeed(address feed) internal view returns (uint80, int256, uint256, uint256, uint80) {
        (bool ok, bytes memory d) = feed.staticcall(abi.encodeWithSignature("latestRoundData()"));
        require(ok, "feed read failed");
        return abi.decode(d, (uint80, int256, uint256, uint256, uint80));
    }

    function _packDualVol(uint64 fastV, uint64 slowV, int24 tick, uint40 ts) internal pure returns (bytes32) {
        uint256 v = uint256(fastV) | (uint256(slowV) << 64) | (uint256(uint24(tick)) << 128) | (uint256(ts) << 152);
        return bytes32(v);
    }

    function _setEthBtcVol(EthBtcMetaVaultV4 mv, uint64 fastV, uint64 slowV, uint40 ts) internal {
        // Locate ethBtcVolState slot dynamically by matching current packed values
        (uint64 f0, uint64 s0, int24 t0, uint40 u0) = mv.ethBtcVolState();
        bytes32 cur = _packDualVol(f0, s0, t0, u0);
        bytes32 nxt = _packDualVol(fastV, slowV, t0, ts);
        for (uint256 slot = 0; slot < 60; ++slot) {
            if (vm.load(address(mv), bytes32(slot)) == cur) {
                vm.store(address(mv), bytes32(slot), nxt);
                return;
            }
        }
        revert("ethBtcVolState slot not found");
    }

    function _setUsdcVols(UsdcMetaVaultV4 mv, uint64 ef, uint64 es, uint64 bf, uint64 bs, uint40 ts) internal {
        (uint64 ef0, uint64 es0, int24 et0, uint40 eu0) = mv.ethVolState();
        (uint64 bf0, uint64 bs0, int24 bt0, uint40 bu0) = mv.btcVolState();
        bytes32 curE = _packDualVol(ef0, es0, et0, eu0);
        bytes32 curB = _packDualVol(bf0, bs0, bt0, bu0);
        bool setE;
        bool setB;
        for (uint256 slot = 0; slot < 60; ++slot) {
            bytes32 val = vm.load(address(mv), bytes32(slot));
            if (!setE && val == curE) {
                vm.store(address(mv), bytes32(slot), _packDualVol(ef, es, et0, ts));
                setE = true;
            } else if (!setB && val == curB) {
                vm.store(address(mv), bytes32(slot), _packDualVol(bf, bs, bt0, ts));
                setB = true;
            }
        }
        require(setE && setB, "usdc vol slots not found");
    }
}
