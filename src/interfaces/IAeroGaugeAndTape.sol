// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title IAeroGaugeAndTape
/// @notice Clean-room MIT interfaces for Aero MetaDEX03 CLGauge, CLGaugeFactory, LeafVoter, and On-Chain Tapes.

interface ICLGaugeFactory {
    struct PenaltyConfig {
        uint256 minStakeBlocks;
        uint256 penaltyRate;
    }

    function MAX_PIPS() external view returns (uint256);
    function leafVoter() external view returns (address);
    function nft() external view returns (address);
    function maxMinStakeBlocks() external view returns (uint256);
    function emergencyWithdrawEnabled() external view returns (bool);
    function isGauge(address gauge) external view returns (bool);
    function emissionCap(address gauge) external view returns (uint128);
    function effectivePenaltyConfig(address gauge) external view returns (PenaltyConfig memory);
    function minStakeBlocks(address gauge) external view returns (uint256);
    function clGaugeTape() external view returns (address);
    function clGaugeTapeGasLimit() external view returns (uint32);
}

interface ICLGauge {
    function voter() external view returns (address);
    function gaugeFactory() external view returns (address);
    function nft() external view returns (address);
    function pool() external view returns (address);
    function token0() external view returns (address);
    function token1() external view returns (address);
    function tickSpacing() external view returns (int24);
    function isPool() external view returns (bool);

    function deposit(uint256 tokenId) external;
    function withdraw(uint256 tokenId) external;
    function emergencyWithdraw(uint256 tokenId) external;
    function claimEmissions(address account, address recipient, uint256[] calldata tokenIds) external;
    function claimEmissions(address account, address recipient) external;

    function depositBlock(uint256 tokenId) external view returns (uint256);
    function deferredEmissions(address account) external view returns (uint256);
    function lastCumulativeRewardShare() external view returns (uint256);
    function rewardGrowthInside(uint256 tokenId) external view returns (uint256);
    function earned(address account, uint256[] memory tokenIds) external view returns (uint256);
    function earned(address account) external view returns (uint256);
    function stakedContains(address depositor, uint256 tokenId) external view returns (bool);
}

interface ILeafVoter {
    function MIN_REDEEM_AMOUNT() external view returns (uint256);
    function EMISSIONS_HANDLER() external view returns (address);
    function isActivated(address gauge) external view returns (bool);
    function projectedCumulativeRewardShare(address gauge) external view returns (uint256);
}

interface IRootEmissionsHandler {
    function pendingRedeems(address recipient) external view returns (uint256);
}

interface ICLPoolTape {
    struct Observation {
        uint160 secondsPerStakedLiquidityCumulativeX128;
        uint40 blockTimestamp;
        uint32 swapCount;
        int24 closeTick;
        uint160 secondsPerLiquidityCumulativeX128;
        uint48 volatilityCorrob;
        uint120 cumulativeVolume0;
        uint120 cumulativeVolume1;
        uint120 cumulativeFee0;
        uint120 cumulativeFee1;
        uint120 cumulativeMevVolume0;
        uint120 cumulativeMevVolume1;
        uint120 cumulativeMevFee0;
        uint120 cumulativeMevFee1;
    }

    struct ObservationSlots {
        bool slot2;
        bool slot3;
        bool slot4;
        bool slot5;
        bool slot6;
    }

    function observationBuffers(address pool)
        external
        view
        returns (uint16 index, uint16 cardinality, uint16 cardinalityNext);

    function observe(address pool, uint48[] calldata secondsAgo)
        external
        view
        returns (Observation[] memory observations);

    function observe(address pool, uint48[] calldata secondsAgo, ObservationSlots calldata slots)
        external
        view
        returns (Observation[] memory observations);
}

interface ICLGaugeTape {
    struct Observation {
        uint112 cumulativeEffective;
        uint112 cumulativeCredited;
        uint32 blockTimestamp;
    }

    function meta(address gauge)
        external
        view
        returns (
            uint112 credited,
            uint32 lastHourlyTimestamp,
            uint16 lastDailyDay,
            uint8 hourlyHead,
            uint8 hourlyCount,
            uint8 dailyHead,
            uint8 dailyCount
        );

    function observe(address gauge, uint48[] calldata secondsAgo)
        external
        view
        returns (Observation[] memory observations);
}
