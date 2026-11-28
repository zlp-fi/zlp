// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title IAeroCL
/// @notice Clean-room MIT interface definitions for Aero MetaDEX03 Slipstream Core, Hooks, and Position Manager.

interface ISwapHook {
    struct SwapParams {
        address caller;
        address recipient;
        bool zeroForOne;
        int256 amountSpecified;
        uint160 sqrtPriceLimitX96;
        bytes data;
        uint160 sqrtPriceX96;
        int24 tick;
    }

    struct AfterSwapParams {
        int256 amountSpecifiedRemaining;
        int256 amountCalculated;
        uint24 fee;
        bool hasUpdatedFees;
        uint256 feeGrowthGlobalX128;
        uint128 gaugeFee;
        uint128 liquidity;
        uint128 stakedLiquidity;
        int56 tickCumulative;
        uint160 secondsPerLiquidityCumulativeX128;
        bool computedLatestObservation;
    }

    struct FlashParams {
        address caller;
        address recipient;
        uint256 amount0;
        uint256 amount1;
        bytes data;
    }

    function getBeforeSwapFee(address pool, SwapParams memory swapParams) external view returns (uint24 fee);
    function getAfterSwapFee(
        address pool,
        SwapParams memory swapParams,
        AfterSwapParams memory afterSwapParams
    ) external view returns (uint24 fee);
}

interface IDynamicSwapFeeHook {
    function ZERO_FEE_INDICATOR() external view returns (uint256);
    function defaultFeeCap() external view returns (uint256);
    function recordCallGasLimit() external view returns (uint32);
    function dynamicFeeConfig(address pool)
        external
        view
        returns (uint24 baseFee, uint24 feeCap, uint256 scalingFactor);
}

interface ICLSwapCallback {
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external;
}

interface ICLFactory {
    function voter() external view returns (address);
    function positionManager() external view returns (address);
    function clPoolTape() external view returns (address);
    function getPoolSwapHook(address pool) external view returns (address);
    function tickSpacingToFee(int24 tickSpacing) external view returns (uint24 fee);
    function tickSpacings() external view returns (int24[] memory);
    function getPool(address tokenA, address tokenB, int24 tickSpacing) external view returns (address pool);
    function allPools(uint256 index) external view returns (address);
    function allPoolsLength() external view returns (uint256);
    function isPool(address pool) external view returns (bool);
    function getUnstakedFee(address pool) external view returns (uint24);
}

interface ICLPool {
    function factory() external view returns (address);
    function token0() external view returns (address);
    function token1() external view returns (address);
    function gauge() external view returns (address);
    function nft() external view returns (address);
    function tickSpacing() external view returns (int24);
    function liquidity() external view returns (uint128);
    function stakedLiquidity() external view returns (uint128);
    function fee() external view returns (uint24);
    function unstakedFee() external view returns (uint24);
    function rewardGrowthGlobalX128() external view returns (uint256);
    function feeGrowthGlobal0X128() external view returns (uint256);
    function feeGrowthGlobal1X128() external view returns (uint256);
    function getRewardGrowthInside(int24 tickLower, int24 tickUpper, uint256 rewardGrowthGlobalX128)
        external
        view
        returns (uint256 rewardGrowthInsideX128);

    function slot0()
        external
        view
        returns (
            uint160 sqrtPriceX96,
            int24 tick,
            uint16 observationIndex,
            uint16 observationCardinality,
            uint16 observationCardinalityNext,
            bool unlocked
        );

    function observations(uint256 index)
        external
        view
        returns (
            uint32 blockTimestamp,
            int56 tickCumulative,
            uint160 secondsPerLiquidityCumulativeX128,
            bool initialized
        );

    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s);

    function beforeSwapFee(ISwapHook.SwapParams memory swapParams) external view returns (uint24);
    function afterSwapFee(
        ISwapHook.SwapParams memory swapParams,
        ISwapHook.AfterSwapParams memory afterSwapParams
    ) external view returns (uint24);

    function increaseObservationCardinalityNext(uint16 observationCardinalityNext) external;

    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);
}

interface INonfungiblePositionManager {
    struct MintParams {
        address token0;
        address token1;
        int24 tickSpacing;
        int24 tickLower;
        int24 tickUpper;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        address recipient;
        uint256 deadline;
        uint160 sqrtPriceX96;
    }

    struct IncreaseLiquidityParams {
        uint256 tokenId;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        uint256 deadline;
    }

    struct DecreaseLiquidityParams {
        uint256 tokenId;
        uint128 liquidity;
        uint256 amount0Min;
        uint256 amount1Min;
        uint256 deadline;
    }

    struct CollectParams {
        uint256 tokenId;
        address recipient;
        uint128 amount0Max;
        uint128 amount1Max;
    }

    function factory() external view returns (address);
    function ownerOf(uint256 tokenId) external view returns (address);
    function approve(address to, uint256 tokenId) external;
    function setApprovalForAll(address operator, bool approved) external;
    function isApprovedForAll(address owner, address operator) external view returns (bool);

    function positions(uint256 tokenId)
        external
        view
        returns (
            uint96 nonce,
            address operator,
            address token0,
            address token1,
            int24 tickSpacing,
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity,
            uint256 feeGrowthInside0LastX128,
            uint256 feeGrowthInside1LastX128,
            uint128 tokensOwed0,
            uint128 tokensOwed1
        );

    function mint(MintParams calldata params)
        external
        payable
        returns (uint256 tokenId, uint128 liquidity, uint256 amount0, uint256 amount1);

    function increaseLiquidity(IncreaseLiquidityParams calldata params)
        external
        payable
        returns (uint128 liquidity, uint256 amount0, uint256 amount1);

    function decreaseLiquidity(DecreaseLiquidityParams calldata params)
        external
        payable
        returns (uint256 amount0, uint256 amount1);

    function collect(CollectParams calldata params) external payable returns (uint256 amount0, uint256 amount1);

    function burn(uint256 tokenId) external payable;
}
