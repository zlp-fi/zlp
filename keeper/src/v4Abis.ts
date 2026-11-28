import { CORE_VAULT_V3_KEEPER_ABI } from "./abis.js";

// Freevert v4 CoreVaultV4 Keeper ABI (adds driftState, v4Config, pokeDrift, views)
export const CORE_VAULT_V4_KEEPER_ABI = [
  ...CORE_VAULT_V3_KEEPER_ABI,
  {
    type: "function",
    name: "driftState",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "drift",
        type: "tuple",
        components: [
          { name: "driftSince", type: "uint40" },
          { name: "driftDir", type: "int8" },
          { name: "startMidTick", type: "int24" },
          { name: "driftAuctionStart", type: "uint40" },
          { name: "driftAuctionDir", type: "int8" },
          { name: "oorRestakeNotBefore", type: "uint48" },
          { name: "driftAuctionGraceUntil", type: "uint48" }
        ]
      }
    ]
  },
  {
    type: "function",
    name: "v4Config",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "cfg",
        type: "tuple",
        components: [
          { name: "singleSidedTrailing", type: "bool" },
          { name: "straddleSingleTick", type: "bool" },
          { name: "trailDeadbandTicks", type: "int24" },
          { name: "driftCapDuration", type: "uint32" }
        ]
      }
    ]
  },
  {
    type: "function",
    name: "strategyParams",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "params",
        type: "tuple",
        components: [
          { name: "halfWidthTicks", type: "int24" },
          { name: "twapWindow", type: "uint32" },
          { name: "maxDeviationTicks", type: "int24" },
          { name: "cooldown", type: "uint32" },
          { name: "maxSwapBps", type: "uint16" },
          { name: "maxSlippageBps", type: "uint16" },
          { name: "skewK", type: "int16" },
          { name: "yieldMode", type: "uint8" },
          { name: "aeroHopPool", type: "address" },
          { name: "crashDelay", type: "uint32" },
          { name: "crashVelocityTicks", type: "int24" }
        ]
      }
    ]
  },
  {
    type: "function",
    name: "canRebalance",
    stateMutability: "view",
    inputs: [],
    outputs: [
      { name: "ready", type: "bool" },
      { name: "reason", type: "string" }
    ]
  },
  {
    type: "function",
    name: "currentAuctionSlippageBps",
    stateMutability: "view",
    inputs: [],
    outputs: [
      { name: "slippageBps", type: "uint16" },
      { name: "elapsedAuctionSec", type: "uint256" }
    ]
  },
  {
    type: "function",
    name: "totalBuckets",
    stateMutability: "view",
    inputs: [],
    outputs: [
      { name: "liqBase", type: "uint128" },
      { name: "liqLimit", type: "uint128" },
      { name: "liqMain", type: "uint128" },
      { name: "liqStaging", type: "uint128" },
      { name: "idle0", type: "uint128" },
      { name: "idle1", type: "uint128" }
    ]
  },
  {
    type: "function",
    name: "totalUnderlying",
    stateMutability: "view",
    inputs: [],
    outputs: [
      { name: "total0", type: "uint256" },
      { name: "total1", type: "uint256" }
    ]
  },
  {
    type: "function",
    name: "isLockupActive",
    stateMutability: "view",
    inputs: [],
    outputs: [
      { name: "locked", type: "bool" },
      { name: "unlockBlock", type: "uint256" }
    ]
  },
  {
    type: "function",
    name: "activeSupply",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "uint256" }]
  },
  {
    type: "function",
    name: "pendingAero",
    stateMutability: "view",
    inputs: [{ name: "account", type: "address" }],
    outputs: [{ name: "", type: "uint256" }]
  },
  {
    type: "function",
    name: "POOL",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "address" }]
  },
  {
    type: "function",
    name: "pokeDrift",
    stateMutability: "nonpayable",
    inputs: [],
    outputs: [
      { name: "dir", type: "int8" },
      { name: "since", type: "uint40" }
    ]
  }
] as const;

export const CL_POOL_SLOT0_ABI = [
  {
    type: "function",
    name: "slot0",
    stateMutability: "view",
    inputs: [],
    outputs: [
      { name: "sqrtPriceX96", type: "uint160" },
      { name: "tick", type: "int24" },
      { name: "observationIndex", type: "uint16" },
      { name: "observationCardinality", type: "uint16" },
      { name: "observationCardinalityNext", type: "uint16" },
      { name: "unlocked", type: "bool" }
    ]
  }
] as const;

const DUAL_VOL_STATE_OUTPUTS = [
  { name: "fastEwmaVarBps", type: "uint64" },
  { name: "slowEwmaVarBps", type: "uint64" },
  { name: "lastTick", type: "int24" },
  { name: "lastUpdatedAt", type: "uint40" }
] as const;

const META_V4_SHARED_ABI = [
  {
    type: "function",
    name: "activeIndex",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "uint8" }]
  },
  {
    type: "function",
    name: "activeCoreVault",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "address" }]
  },
  {
    type: "function",
    name: "totalSupply",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "uint256" }]
  },
  {
    type: "function",
    name: "accountedCoreShares",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "uint256" }]
  },
  {
    type: "function",
    name: "lockedProfitCoreShares",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "uint256" }]
  },
  {
    type: "function",
    name: "totalValueUsdX18",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "uint256" }]
  },
  {
    type: "function",
    name: "lastRotationAt",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "uint40" }]
  },
  {
    type: "function",
    name: "lastRegimeRotationAt",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "uint40" }]
  },
  {
    type: "function",
    name: "totalRotations",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "uint32" }]
  },
  {
    type: "function",
    name: "rotate",
    stateMutability: "nonpayable",
    inputs: [{ name: "targetIndex", type: "uint8" }],
    outputs: [
      { name: "newCoreShares", type: "uint256" },
      { name: "aeroCompounded", type: "uint256" }
    ]
  },
  {
    type: "function",
    name: "compoundAero",
    stateMutability: "nonpayable",
    inputs: [],
    outputs: [
      { name: "aeroSpent", type: "uint256" },
      { name: "coreSharesAdded", type: "uint256" }
    ]
  }
] as const;

export const USDC_META_VAULT_V4_KEEPER_ABI = [
  ...META_V4_SHARED_ABI,
  {
    type: "function",
    name: "bunkerUsdc",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "uint256" }]
  },
  {
    type: "function",
    name: "unlockedBunkerUsdc",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "uint256" }]
  },
  {
    type: "function",
    name: "ethVolState",
    stateMutability: "view",
    inputs: [],
    outputs: DUAL_VOL_STATE_OUTPUTS
  },
  {
    type: "function",
    name: "btcVolState",
    stateMutability: "view",
    inputs: [],
    outputs: DUAL_VOL_STATE_OUTPUTS
  },
  {
    type: "function",
    name: "evaluateCandidates",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "ev",
        type: "tuple",
        components: [
          { name: "shouldRotate", type: "bool" },
          { name: "bestTargetIndex", type: "uint8" },
          { name: "currentGrossAprBps", type: "uint256" },
          { name: "currentNetAprBps", type: "int256" },
          { name: "bestNetAprBps", type: "int256" },
          { name: "activeExitLvrBps", type: "uint256" },
          { name: "reason", type: "string" },
          { name: "candidateGrossAprs", type: "uint256[5]" },
          { name: "candidateLvrBps", type: "uint256[5]" },
          { name: "candidateNetAprs", type: "int256[5]" },
          { name: "candidateAeroAprs", type: "uint256[4]" },
          { name: "candidateFeeAprs", type: "uint256[4]" },
          { name: "candidateReady", type: "bool[5]" }
        ]
      }
    ]
  },
  {
    type: "function",
    name: "pokeVolatility",
    stateMutability: "nonpayable",
    inputs: [],
    outputs: [
      { name: "ethUpdated", type: "bool" },
      { name: "btcUpdated", type: "bool" }
    ]
  }
] as const;

export const ETH_BTC_META_VAULT_V4_KEEPER_ABI = [
  ...META_V4_SHARED_ABI,
  {
    type: "function",
    name: "bunkerWeth",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "uint256" }]
  },
  {
    type: "function",
    name: "bunkerBtc",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "uint256" }]
  },
  {
    type: "function",
    name: "unlockedBunkerBalances",
    stateMutability: "view",
    inputs: [],
    outputs: [
      { name: "uWeth", type: "uint256" },
      { name: "uBtc", type: "uint256" }
    ]
  },
  {
    type: "function",
    name: "ethBtcVolState",
    stateMutability: "view",
    inputs: [],
    outputs: DUAL_VOL_STATE_OUTPUTS
  },
  {
    type: "function",
    name: "evaluateCandidates",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "ev",
        type: "tuple",
        components: [
          { name: "shouldRotate", type: "bool" },
          { name: "bestTargetIndex", type: "uint8" },
          { name: "currentGrossAprBps", type: "uint256" },
          { name: "currentNetAprBps", type: "int256" },
          { name: "bestNetAprBps", type: "int256" },
          { name: "activeExitLvrBps", type: "uint256" },
          { name: "reason", type: "string" },
          { name: "candidateGrossAprs", type: "uint256[3]" },
          { name: "candidateLvrBps", type: "uint256[3]" },
          { name: "candidateNetAprs", type: "int256[3]" },
          { name: "candidateAeroAprs", type: "uint256[2]" },
          { name: "candidateFeeAprs", type: "uint256[2]" },
          { name: "candidateReady", type: "bool[3]" }
        ]
      }
    ]
  },
  {
    type: "function",
    name: "pokeVolatility",
    stateMutability: "nonpayable",
    inputs: [],
    outputs: [{ name: "updated", type: "bool" }]
  }
] as const;

export const FREEVERT_SELF_REPAY_KEEPER_ABI = [
  {
    type: "function",
    name: "getPositionView",
    stateMutability: "view",
    inputs: [
      { name: "marketId", type: "bytes32" },
      { name: "user", type: "address" }
    ],
    outputs: [
      {
        name: "v",
        type: "tuple",
        components: [
          { name: "collateralShares", type: "uint256" },
          { name: "collateralUsdX18", type: "uint256" },
          { name: "collateralInLoanToken", type: "uint256" },
          { name: "debtAssets", type: "uint256" },
          { name: "debtShares", type: "uint256" },
          { name: "ltvBps", type: "uint256" },
          { name: "lltvBps", type: "uint256" },
          { name: "healthFactorX18", type: "uint256" },
          { name: "borrowAprBps", type: "uint256" },
          { name: "activeNetAprBps", type: "int256" },
          { name: "oraclePrice", type: "uint256" },
          { name: "isAuthorized", type: "bool" },
          { name: "canRepayNow", type: "bool" },
          { name: "repayableLoanAmount", type: "uint256" },
          { name: "canSoftPreLiquidate", type: "bool" },
          { name: "preLiqRepayAmount", type: "uint256" },
          {
            name: "config",
            type: "tuple",
            components: [
              { name: "mode", type: "uint8" },
              { name: "allowNegativeNetSweep", type: "bool" },
              { name: "maxWeeklyTrimBps", type: "uint16" },
              { name: "preLiqTriggerLtvBps", type: "uint16" },
              { name: "preLiqTargetLtvBps", type: "uint16" },
              { name: "preLiqBonusBps", type: "uint16" },
              { name: "maxRepaySlippageBps", type: "uint16" },
              { name: "minRepayInterval", type: "uint32" },
              { name: "lastRepayAt", type: "uint40" },
              { name: "principalFloorLoanAssets", type: "uint128" },
              { name: "lastTrackedCollateralShares", type: "uint128" },
              { name: "initialDebtSnapshot", type: "uint128" },
              { name: "cumulativeDebtRepaid", type: "uint128" }
            ]
          }
        ]
      }
    ]
  },
  {
    type: "function",
    name: "repayFromYield",
    stateMutability: "nonpayable",
    inputs: [
      { name: "marketId", type: "bytes32" },
      { name: "user", type: "address" },
      { name: "minLoanOut", type: "uint256" }
    ],
    outputs: [
      { name: "debtRepaid", type: "uint256" },
      { name: "sharesTrimmed", type: "uint256" }
    ]
  },
  {
    type: "function",
    name: "softPreLiquidate",
    stateMutability: "nonpayable",
    inputs: [
      { name: "marketId", type: "bytes32" },
      { name: "user", type: "address" },
      { name: "minLoanOut", type: "uint256" }
    ],
    outputs: [
      { name: "debtRepaid", type: "uint256" },
      { name: "sharesTrimmed", type: "uint256" },
      { name: "callerBonus", type: "uint256" }
    ]
  },
  {
    type: "event",
    name: "LoanConfigured",
    inputs: [
      { name: "marketId", type: "bytes32", indexed: true },
      { name: "user", type: "address", indexed: true },
      { name: "mode", type: "uint8", indexed: false },
      { name: "preLiqTriggerLtvBps", type: "uint16", indexed: false }
    ]
  },
  {
    type: "event",
    name: "SelfRepayingLoanOpened",
    inputs: [
      { name: "marketId", type: "bytes32", indexed: true },
      { name: "user", type: "address", indexed: true },
      { name: "depositToken", type: "address", indexed: false },
      { name: "depositAmount", type: "uint256", indexed: false },
      { name: "collateralShares", type: "uint256", indexed: false },
      { name: "borrowedAmount", type: "uint256", indexed: false }
    ]
  },
  {
    type: "event",
    name: "LeveragedLoopOpened",
    inputs: [
      { name: "marketId", type: "bytes32", indexed: true },
      { name: "user", type: "address", indexed: true },
      { name: "userDepositAmount", type: "uint256", indexed: false },
      { name: "flashBorrowAmount", type: "uint256", indexed: false },
      { name: "totalCollateralShares", type: "uint256", indexed: false }
    ]
  }
] as const;

export const MORPHO_BLUE_KEEPER_ABI = [
  {
    type: "function",
    name: "position",
    stateMutability: "view",
    inputs: [
      { name: "id", type: "bytes32" },
      { name: "user", type: "address" }
    ],
    outputs: [
      { name: "supplyShares", type: "uint256" },
      { name: "borrowShares", type: "uint128" },
      { name: "collateral", type: "uint128" }
    ]
  },
  {
    type: "event",
    name: "Borrow",
    inputs: [
      { name: "id", type: "bytes32", indexed: true },
      { name: "caller", type: "address", indexed: false },
      { name: "onBehalf", type: "address", indexed: true },
      { name: "receiver", type: "address", indexed: true },
      { name: "assets", type: "uint256", indexed: false },
      { name: "shares", type: "uint256", indexed: false }
    ]
  }
] as const;

export const CHAINLINK_FEED_ABI = [
  {
    type: "function",
    name: "latestRoundData",
    stateMutability: "view",
    inputs: [],
    outputs: [
      { name: "roundId", type: "uint80" },
      { name: "answer", type: "int256" },
      { name: "startedAt", type: "uint256" },
      { name: "updatedAt", type: "uint256" },
      { name: "answeredInRound", type: "uint80" }
    ]
  }
] as const;
