// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

/// @title IAeroALM
/// @notice Shared protocol types, callbacks, and contract interfaces for AeroALM v1 (0% Fee, Immutable).

enum OracleTier {
    TIER_1_DUAL_ORACLE,
    TIER_2_TWAP_GUARDED
}

enum YieldModeConfig {
    AUTO,
    ALWAYS_STAKE,
    ALWAYS_FEES
}

enum ActiveYieldState {
    AERO_EARNING,
    FEE_EARNING
}

struct StrategyParams {
    int24 halfWidthTicks;
    uint32 twapWindow;
    int24 maxDeviationTicks;
    uint32 cooldown;
    uint16 maxSwapBps;
    uint16 maxSlippageBps;
    int16 skewK;
    YieldModeConfig yieldMode;
    address aeroHopPool; // Required only on TIER_2 exotic pairs where neither token0 nor token1 has a Chainlink feed
    uint32 crashDelay; // v3: hold duration (sec) when 4h move >= crashVelocityTicks (Flagship: 21600 = 6h; 0 = off)
    int24 crashVelocityTicks; // v3: |twap - closeTick(t-4h)| ticks triggering crashDelay (Flagship: 300 = 3.0%; 0 = off)
}

struct FeedConfig {
    address feed;
    uint32 maxStaleness;
    uint8 feedDecimals;
    uint8 tokenDecimals;
}

struct VaultDeploymentArgs {
    address factory;
    address clFactory;
    address nft;
    address gaugeFactory;
    address pool;
    address gauge;
    address aero;
    address weth;
    address usdc;
    address aeroWethPool;
    address aeroUsdcPool;
    address sequencerUptimeFeed;
    FeedConfig feed0;
    FeedConfig feed1;
    FeedConfig aeroFeed;
    FeedConfig hopPartnerFeed;
    OracleTier oracleTier;
    StrategyParams params;
    string name;
    string symbol;
}

struct PositionState {
    uint176 mainTokenId;
    uint48 restakeGraceUntilBlock; // P20-A2: guarantees 300-block post-unlock grace against withdraw/deposit self-heal pinning
    uint176 stagingTokenId;
    uint40 stgEpoch; // P21-A2: fixed 15m epoch index for un-resettable sliding-window staging minimum
    uint176 limitTokenId;
    uint128 deadLiquidity;
    uint128 idle0;
    uint128 idle1;
    uint128 prevStgEpochMin; // P21-A2: minimum staging liquidity in previous 15m epoch
    uint128 curStgEpochMin; // P21-A2: minimum staging liquidity in current 15m epoch
    int24 baseLower;
    int24 baseUpper;
    int24 limitLower;
    int24 limitUpper;
    ActiveYieldState yieldState;
    ActiveYieldState stagedMode;
    int8 outOfRangeSide;
    uint40 outOfRangeSince;
    uint40 lastRebalanceAt;
    uint40 lastModeSwitchAt;
    uint40 stagedModeAt;
    uint40 lastConsolidateAt;
    uint40 rebalanceAuctionStart; // v3: timestamp when 0-bps Dutch auction started AFTER canRebalance() turned true
}

struct AeroStreamState {
    uint256 aeroPerShareX36;
    uint256 rewardRateX36;
    uint256 lockedMintShares;
    uint256 totalHarmLockedShares;
    uint40 lastStreamUpdate;
    uint40 streamPeriodFinish;
    uint128 unstreamedAero;
    uint48 lastCompLiqBlock;
    uint128 accountedAeroBal;
    bool hadLockedDeposit;
    uint64 lockupEpoch;
    uint48 lastConsolidateBlock;
    uint128 lockedCompLiq; // P21-A4: 6h linear vesting lock on early-exit compLiq (kills 1-block sandwich!)
    uint40 compLockUpdate;
    uint40 compLockFinish;
}

struct LockTaint {
    uint64 lockedEpoch;
    uint64 sameBlock;
    uint256 lockedShares;
    uint256 harmLockedShares;
    uint256 sameBlockShares;
}

interface IVaultRebalanceCallback {
    function onVaultRebalanceCallback(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        bytes calldata data
    ) external;
}

interface IHarvestCallback {
    function onHarvestCallback(
        address aeroToken,
        uint256 aeroAmount,
        uint256 minCoreSharesOut,
        bytes calldata data
    ) external;
}

interface ICoreVault is IERC20 {
    function FACTORY() external view returns (address);
    function POOL() external view returns (address);
    function GAUGE() external view returns (address);
    function NFT() external view returns (address);
    function GAUGE_FACTORY() external view returns (address);
    function TOKEN0() external view returns (address);
    function TOKEN1() external view returns (address);
    function AERO() external view returns (address);
    function WETH() external view returns (address);
    function AERO_WETH_POOL() external view returns (address);
    function TICK_SPACING() external view returns (int24);
    function ORACLE_TIER() external view returns (OracleTier);

    function isLocked() external view returns (bool);
    function strategyParams() external view returns (StrategyParams memory);
    function getPositionState() external view returns (PositionState memory);
    function getAeroStreamState() external view returns (AeroStreamState memory);
    function getFeeds()
        external
        view
        returns (FeedConfig memory feed0, FeedConfig memory feed1, FeedConfig memory aeroFeed, address sequencerFeed);

    function totalBuckets()
        external
        view
        returns (uint128 liqBase, uint128 liqLimit, uint128 liqMain, uint128 liqStaging, uint128 idle0, uint128 idle1);

    function effectiveSettledStagingLiq() external view returns (uint128);
    function totalUnderlying() external view returns (uint256 total0, uint256 total1);
    function activeSupply() external view returns (uint256);
    function pendingAero(address account) external view returns (uint256);
    function isLockupActive() external view returns (bool locked, uint256 unlockBlock);
    function canRebalance() external view returns (bool ready, string memory reason);
    function currentAuctionSlippageBps() external view returns (uint16 slippageBps, uint256 elapsedAuctionSec);

    function deposit(uint256 amount0Desired, uint256 amount1Desired, uint256 minShares, address receiver)
        external
        returns (uint256 shares, uint256 amount0Used, uint256 amount1Used);

    function withdraw(
        uint256 shares,
        uint256 amount0Min,
        uint256 amount1Min,
        address receiver,
        bool reimburseInAero
    ) external returns (uint256 amount0Out, uint256 amount1Out);

    function claimRewards(address recipient) external returns (uint256 claimedAero);
    function pokeFees() external;
    function pokeOutOfRange() external;
    function consolidateStaging() external;

    function rebalance(address solver, bytes calldata solverData)
        external
        returns (int24 newLower, int24 newUpper, uint128 newLiqBase);

    function syncYieldMode() external returns (ActiveYieldState newState, bool immediate);
    function stageYieldModeSwitch() external returns (ActiveYieldState targetState);
    function executeYieldModeSwitch() external returns (ActiveYieldState newState);

    function emergencyUnstakeToVault() external;
}

interface IAutoCompoundVault is IERC4626 {
    function CORE_VAULT() external view returns (ICoreVault);
    function AERO() external view returns (address);
    function DEAD_SHARES() external view returns (uint256);

    function accountedCoreShares() external view returns (uint256);
    function lockedProfitShares() external view returns (uint256);
    function lastHarvestAt() external view returns (uint40);
    function unlockFinish() external view returns (uint40);
    function lastUnlockUpdate() external view returns (uint40);
    function lockedSharesRemaining() external view returns (uint256);

    function harvestableAero() external view returns (uint256);
    function quoteMinCoreSharesOut(uint256 aeroAmount)
        external
        view
        returns (uint256 minCoreSharesOut, uint16 auctionSlippageBps);

    function harvestAero(address solver, bytes calldata solverData)
        external
        returns (uint256 aeroSpent, uint256 coreSharesAdded);
}

interface IVaultFactory {
    struct VaultRecord {
        address coreVault;
        address autoVault;
        address pool;
        address gauge;
        address token0;
        address token1;
        int24 tickSpacing;
        OracleTier oracleTier;
        bool isFlagship;
        uint40 createdAt;
    }

    function CL_FACTORY() external view returns (address);
    function NFT() external view returns (address);
    function GAUGE_FACTORY() external view returns (address);
    function AERO() external view returns (address);
    function WETH() external view returns (address);
    function USDC() external view returns (address);
    function AERO_WETH_POOL() external view returns (address);
    function SEQUENCER_UPTIME_FEED() external view returns (address);

    function canonicalFeeds(address token) external view returns (FeedConfig memory);
    function autoVaultForCore(address coreVault) external view returns (address);
    function coreVaultForAuto(address autoVault) external view returns (address);
    function isVault(address vault) external view returns (bool);

    function allVaultsLength() external view returns (uint256);
    function getVaultRecord(uint256 index) external view returns (VaultRecord memory);
    function getVaultRecords(uint256 offset, uint256 limit) external view returns (VaultRecord[] memory);
    function poolVaults(address pool) external view returns (address[] memory);

    function createVault(
        address pool,
        StrategyParams calldata params,
        string calldata name,
        string calldata symbol
    ) external returns (address coreVault, address autoVault);
}
