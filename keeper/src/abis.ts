const VAULT_SUMMARY_COMPONENTS = [
  { name: "coreVault", type: "address" },
  { name: "autoVault", type: "address" },
  { name: "pool", type: "address" },
  { name: "gauge", type: "address" },
  { name: "token0", type: "address" },
  { name: "token1", type: "address" },
  { name: "vaultName", type: "string" },
  { name: "vaultSymbol", type: "string" },
  { name: "symbol0", type: "string" },
  { name: "symbol1", type: "string" },
  { name: "decimals0", type: "uint8" },
  { name: "decimals1", type: "uint8" },
  { name: "tickSpacing", type: "int24" },
  { name: "oracleTier", type: "uint8" },
  { name: "isFlagship", type: "bool" },
  { name: "spotTick", type: "int24" },
  { name: "twapTick", type: "int24" },
  { name: "sqrtPriceX96", type: "uint160" },
  { name: "poolFeePips", type: "uint24" },
  { name: "unstakedFeePips", type: "uint24" },
  { name: "baseLower", type: "int24" },
  { name: "baseUpper", type: "int24" },
  { name: "limitLower", type: "int24" },
  { name: "limitUpper", type: "int24" },
  { name: "halfWidthTicks", type: "int24" },
  { name: "twapWindow", type: "uint32" },
  { name: "cooldown", type: "uint32" },
  { name: "maxSwapBps", type: "uint16" },
  { name: "maxSlippageBps", type: "uint16" },
  { name: "yieldModeConfig", type: "uint8" },
  { name: "yieldState", type: "uint8" },
  { name: "inRange", type: "bool" },
  { name: "isSeeded", type: "bool" },
  { name: "isLockupActive", type: "bool" },
  { name: "unlockBlock", type: "uint256" },
  { name: "liqBase", type: "uint128" },
  { name: "liqMain", type: "uint128" },
  { name: "liqStaging", type: "uint128" },
  { name: "liqLimit", type: "uint128" },
  { name: "total0", type: "uint256" },
  { name: "total1", type: "uint256" },
  { name: "coreTotalSupply", type: "uint256" },
  { name: "autoTotalSupply", type: "uint256" },
  { name: "autoSharePriceX18", type: "uint256" },
  { name: "price0UsdX18", type: "uint256" },
  { name: "price1UsdX18", type: "uint256" },
  { name: "aeroPriceUsdX18", type: "uint256" },
  { name: "tvlUsdX18", type: "uint256" },
  { name: "poolVolume24hUsdX18", type: "uint256" },
  { name: "poolFees24hUsdX18", type: "uint256" },
  { name: "feeAprBps", type: "uint256" },
  { name: "aeroAprBps", type: "uint256" },
  { name: "netAprBps", type: "uint256" },
  { name: "canRebalance", type: "bool" },
  { name: "rebalanceReason", type: "string" },
  { name: "auctionSlippageBps", type: "uint16" },
  { name: "harvestableAero", type: "uint256" },
  { name: "canHarvest", type: "bool" },
  { name: "canConsolidate", type: "bool" },
  { name: "userCoreShares", type: "uint256" },
  { name: "userAutoShares", type: "uint256" },
  { name: "userEffectiveCoreShares", type: "uint256" },
  { name: "userAmount0", type: "uint256" },
  { name: "userAmount1", type: "uint256" },
  { name: "userPositionUsdX18", type: "uint256" },
  { name: "userPendingAero", type: "uint256" },
  { name: "userWallet0", type: "uint256" },
  { name: "userWallet1", type: "uint256" },
  { name: "userWalletAero", type: "uint256" },
  { name: "userWalletEth", type: "uint256" }
] as const;

export const VAULT_LENS_ABI = [
  {
    type: "function",
    name: "getAllVaultSummaries",
    stateMutability: "view",
    inputs: [
      { name: "factory", type: "address" },
      { name: "user", type: "address" }
    ],
    outputs: [
      {
        name: "summaries",
        type: "tuple[]",
        components: VAULT_SUMMARY_COMPONENTS
      }
    ]
  },
  {
    type: "function",
    name: "getVaultSummaries",
    stateMutability: "view",
    inputs: [
      { name: "factory", type: "address" },
      { name: "offset", type: "uint256" },
      { name: "limit", type: "uint256" },
      { name: "user", type: "address" }
    ],
    outputs: [
      {
        name: "summaries",
        type: "tuple[]",
        components: VAULT_SUMMARY_COMPONENTS
      }
    ]
  }
] as const;

const CORE_VAULT_SHARED_WRITE_ABI = [
  {
    type: "function",
    name: "pokeOutOfRange",
    stateMutability: "nonpayable",
    inputs: [],
    outputs: []
  },
  {
    type: "function",
    name: "rebalance",
    stateMutability: "nonpayable",
    inputs: [
      { name: "solver", type: "address" },
      { name: "solverData", type: "bytes" }
    ],
    outputs: [
      { name: "newLower", type: "int24" },
      { name: "newUpper", type: "int24" },
      { name: "newLiqBase", type: "uint128" }
    ]
  },
  {
    type: "function",
    name: "consolidateStaging",
    stateMutability: "nonpayable",
    inputs: [],
    outputs: []
  },
  {
    type: "function",
    name: "syncYieldMode",
    stateMutability: "nonpayable",
    inputs: [],
    outputs: [
      { name: "newState", type: "uint8" },
      { name: "immediate", type: "bool" }
    ]
  },
  {
    type: "function",
    name: "stageYieldModeSwitch",
    stateMutability: "nonpayable",
    inputs: [],
    outputs: [{ name: "targetState", type: "uint8" }]
  },
  {
    type: "function",
    name: "executeYieldModeSwitch",
    stateMutability: "nonpayable",
    inputs: [],
    outputs: [{ name: "newState", type: "uint8" }]
  },
  {
    type: "function",
    name: "claimRewards",
    stateMutability: "nonpayable",
    inputs: [{ name: "recipient", type: "address" }],
    outputs: [{ name: "claimedAero", type: "uint256" }]
  }
] as const;

// Legacy v2.2.1 CoreVault ABI (18-field PositionState, 8-field AeroStreamState)
export const CORE_VAULT_KEEPER_ABI = [
  {
    type: "function",
    name: "getPositionState",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "pos",
        type: "tuple",
        components: [
          { name: "mainTokenId", type: "uint176" },
          { name: "stagingTokenId", type: "uint176" },
          { name: "limitTokenId", type: "uint176" },
          { name: "deadLiquidity", type: "uint128" },
          { name: "idle0", type: "uint128" },
          { name: "idle1", type: "uint128" },
          { name: "baseLower", type: "int24" },
          { name: "baseUpper", type: "int24" },
          { name: "limitLower", type: "int24" },
          { name: "limitUpper", type: "int24" },
          { name: "yieldState", type: "uint8" },
          { name: "stagedMode", type: "uint8" },
          { name: "outOfRangeSide", type: "int8" },
          { name: "outOfRangeSince", type: "uint40" },
          { name: "lastRebalanceAt", type: "uint40" },
          { name: "lastModeSwitchAt", type: "uint40" },
          { name: "stagedModeAt", type: "uint40" },
          { name: "lastConsolidateAt", type: "uint40" }
        ]
      }
    ]
  },
  {
    type: "function",
    name: "getAeroStreamState",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "stream",
        type: "tuple",
        components: [
          { name: "aeroPerShareX36", type: "uint256" },
          { name: "rewardRateX36", type: "uint256" },
          { name: "lockedMintShares", type: "uint256" },
          { name: "lastStreamUpdate", type: "uint40" },
          { name: "streamPeriodFinish", type: "uint40" },
          { name: "unstreamedAero", type: "uint128" },
          { name: "accountedAeroBal", type: "uint128" },
          { name: "hadLockedDeposit", type: "bool" }
        ]
      }
    ]
  },
  ...CORE_VAULT_SHARED_WRITE_ABI
] as const;

// Freevert v3 CoreVault ABI (23-field PositionState, 15-field AeroStreamState, + pokeFees)
export const CORE_VAULT_V3_KEEPER_ABI = [
  {
    type: "function",
    name: "getPositionState",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "pos",
        type: "tuple",
        components: [
          { name: "mainTokenId", type: "uint176" },
          { name: "restakeGraceUntilBlock", type: "uint48" },
          { name: "stagingTokenId", type: "uint176" },
          { name: "stgEpoch", type: "uint40" },
          { name: "limitTokenId", type: "uint176" },
          { name: "deadLiquidity", type: "uint128" },
          { name: "idle0", type: "uint128" },
          { name: "idle1", type: "uint128" },
          { name: "prevStgEpochMin", type: "uint128" },
          { name: "curStgEpochMin", type: "uint128" },
          { name: "baseLower", type: "int24" },
          { name: "baseUpper", type: "int24" },
          { name: "limitLower", type: "int24" },
          { name: "limitUpper", type: "int24" },
          { name: "yieldState", type: "uint8" },
          { name: "stagedMode", type: "uint8" },
          { name: "outOfRangeSide", type: "int8" },
          { name: "outOfRangeSince", type: "uint40" },
          { name: "lastRebalanceAt", type: "uint40" },
          { name: "lastModeSwitchAt", type: "uint40" },
          { name: "stagedModeAt", type: "uint40" },
          { name: "lastConsolidateAt", type: "uint40" },
          { name: "rebalanceAuctionStart", type: "uint40" }
        ]
      }
    ]
  },
  {
    type: "function",
    name: "getAeroStreamState",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "stream",
        type: "tuple",
        components: [
          { name: "aeroPerShareX36", type: "uint256" },
          { name: "rewardRateX36", type: "uint256" },
          { name: "lockedMintShares", type: "uint256" },
          { name: "totalHarmLockedShares", type: "uint256" },
          { name: "lastStreamUpdate", type: "uint40" },
          { name: "streamPeriodFinish", type: "uint40" },
          { name: "unstreamedAero", type: "uint128" },
          { name: "lastCompLiqBlock", type: "uint48" },
          { name: "accountedAeroBal", type: "uint128" },
          { name: "hadLockedDeposit", type: "bool" },
          { name: "lockupEpoch", type: "uint64" },
          { name: "lastConsolidateBlock", type: "uint48" },
          { name: "lockedCompLiq", type: "uint128" },
          { name: "compLockUpdate", type: "uint40" },
          { name: "compLockFinish", type: "uint40" }
        ]
      }
    ]
  },
  {
    type: "function",
    name: "pokeFees",
    stateMutability: "nonpayable",
    inputs: [],
    outputs: []
  },
  ...CORE_VAULT_SHARED_WRITE_ABI
] as const;

export const AUTO_VAULT_KEEPER_ABI = [
  {
    type: "function",
    name: "harvestAero",
    stateMutability: "nonpayable",
    inputs: [
      { name: "solver", type: "address" },
      { name: "solverData", type: "bytes" }
    ],
    outputs: [
      { name: "aeroSpent", type: "uint256" },
      { name: "coreSharesAdded", type: "uint256" }
    ]
  },
  {
    type: "function",
    name: "pokeHarvestAuction",
    stateMutability: "nonpayable",
    inputs: [],
    outputs: []
  }
] as const;

export const ERC20_BALANCE_ABI = [
  {
    type: "function",
    name: "balanceOf",
    stateMutability: "view",
    inputs: [{ name: "account", type: "address" }],
    outputs: [{ name: "balance", type: "uint256" }]
  }
] as const;

// Legacy v2.2.1 UsdcMetaVault ABI
export const USDC_META_VAULT_KEEPER_ABI = [
  {
    type: "function",
    name: "getMetaVaultSnapshot",
    stateMutability: "view",
    inputs: [{ name: "user", type: "address" }],
    outputs: [
      {
        name: "snap",
        type: "tuple",
        components: [
          { name: "activeIndex", type: "uint8" },
          { name: "activeCoreVault", type: "address" },
          { name: "activePairGroup", type: "uint8" },
          { name: "totalSupply", type: "uint256" },
          { name: "accountedCoreShares", type: "uint256" },
          { name: "unlockedCoreShares", type: "uint256" },
          { name: "lockedProfitCoreShares", type: "uint256" },
          { name: "tvlUsdX18", type: "uint256" },
          { name: "sharePriceUsdcX18", type: "uint256" },
          { name: "currentLiveAprBps", type: "uint256" },
          { name: "candidateVaultsAprBps", type: "uint256[5]" },
          { name: "candidateEligible", type: "bool[5]" },
          { name: "candidateCoreVaults", type: "address[5]" },
          { name: "canRotateNow", type: "bool" },
          { name: "recommendedTargetIndex", type: "uint8" },
          { name: "rotationReason", type: "string" },
          { name: "lastRotationAt", type: "uint40" },
          { name: "totalRotations", type: "uint32" },
          { name: "cumulativeAeroCompounded", type: "uint256" },
          { name: "pendingAero", type: "uint256" },
          { name: "userMetaShares", type: "uint256" },
          { name: "userValueUsdcX18", type: "uint256" },
          { name: "userWalletUsdc", type: "uint256" }
        ]
      }
    ]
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

// Freevert v3 5-Slot UsdcMetaVault (`fvMETA-USDC`) ABI
export const USDC_META_VAULT_V3_KEEPER_ABI = [
  {
    type: "function",
    name: "getMetaVaultSnapshot",
    stateMutability: "view",
    inputs: [{ name: "user", type: "address" }],
    outputs: [
      {
        name: "snap",
        type: "tuple",
        components: [
          { name: "activeIndex", type: "uint8" },
          { name: "activeCoreVault", type: "address" },
          { name: "activePairGroup", type: "uint8" },
          { name: "totalSupply", type: "uint256" },
          { name: "accountedCoreShares", type: "uint256" },
          { name: "unlockedCoreShares", type: "uint256" },
          { name: "lockedProfitCoreShares", type: "uint256" },
          { name: "tvlUsdX18", type: "uint256" },
          { name: "sharePriceUsdcX18", type: "uint256" },
          { name: "currentLiveAprBps", type: "uint256" },
          { name: "currentNetAprBps", type: "int256" },
          { name: "candidateVaultsAprBps", type: "uint256[5]" },
          { name: "candidateVaultsLvrBps", type: "uint256[5]" },
          { name: "candidateVaultsNetAprBps", type: "int256[5]" },
          { name: "candidateEligible", type: "bool[5]" },
          { name: "candidateCoreVaults", type: "address[5]" },
          { name: "ethEwmaVarBps", type: "uint64" },
          { name: "btcEwmaVarBps", type: "uint64" },
          { name: "ethVolUpdatedAt", type: "uint40" },
          { name: "btcVolUpdatedAt", type: "uint40" },
          { name: "canRotateNow", type: "bool" },
          { name: "recommendedTargetIndex", type: "uint8" },
          { name: "rotationReason", type: "string" },
          { name: "lastRotationAt", type: "uint40" },
          { name: "totalRotations", type: "uint32" },
          { name: "cumulativeAeroCompounded", type: "uint256" },
          { name: "pendingAero", type: "uint256" },
          { name: "userMetaShares", type: "uint256" },
          { name: "userValueUsdcX18", type: "uint256" },
          { name: "userWalletUsdc", type: "uint256" }
        ]
      }
    ]
  },
  {
    type: "function",
    name: "ethVolState",
    stateMutability: "view",
    inputs: [],
    outputs: [
      { name: "ewmaAnnVarBps", type: "uint64" },
      { name: "lastTick", type: "int24" },
      { name: "lastUpdatedAt", type: "uint40" }
    ]
  },
  {
    type: "function",
    name: "btcVolState",
    stateMutability: "view",
    inputs: [],
    outputs: [
      { name: "ewmaAnnVarBps", type: "uint64" },
      { name: "lastTick", type: "int24" },
      { name: "lastUpdatedAt", type: "uint40" }
    ]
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
    name: "pokeVolatility",
    stateMutability: "nonpayable",
    inputs: [],
    outputs: [
      { name: "ethUpdated", type: "bool" },
      { name: "btcUpdated", type: "bool" }
    ]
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

// Freevert v3 4-Slot EthBtcMetaVault (`fvMETA-ETHBTC`) ABI
export const ETH_BTC_META_VAULT_V3_KEEPER_ABI = [
  {
    type: "function",
    name: "getMetaVaultSnapshot",
    stateMutability: "view",
    inputs: [{ name: "user", type: "address" }],
    outputs: [
      {
        name: "snap",
        type: "tuple",
        components: [
          { name: "activeIndex", type: "uint8" },
          { name: "activeCoreVault", type: "address" },
          { name: "activeWidthGroup", type: "uint8" },
          { name: "totalSupply", type: "uint256" },
          { name: "accountedCoreShares", type: "uint256" },
          { name: "unlockedCoreShares", type: "uint256" },
          { name: "lockedProfitCoreShares", type: "uint256" },
          { name: "tvlUsdX18", type: "uint256" },
          { name: "tvlWethX18", type: "uint256" },
          { name: "sharePriceUsdX18", type: "uint256" },
          { name: "sharePriceWethX18", type: "uint256" },
          { name: "currentLiveAprBps", type: "uint256" },
          { name: "currentNetAprBps", type: "int256" },
          { name: "candidateVaultsAprBps", type: "uint256[4]" },
          { name: "candidateVaultsLvrBps", type: "uint256[4]" },
          { name: "candidateVaultsNetAprBps", type: "int256[4]" },
          { name: "candidateEligible", type: "bool[4]" },
          { name: "candidateCoreVaults", type: "address[4]" },
          { name: "ethBtcEwmaVarBps", type: "uint64" },
          { name: "ethBtcVolUpdatedAt", type: "uint40" },
          { name: "canRotateNow", type: "bool" },
          { name: "recommendedTargetIndex", type: "uint8" },
          { name: "rotationReason", type: "string" },
          { name: "lastRotationAt", type: "uint40" },
          { name: "totalRotations", type: "uint32" },
          { name: "cumulativeAeroCompounded", type: "uint256" },
          { name: "pendingAero", type: "uint256" },
          { name: "userMetaShares", type: "uint256" },
          { name: "userValueUsdX18", type: "uint256" },
          { name: "userValueWethX18", type: "uint256" },
          { name: "userWalletWeth", type: "uint256" },
          { name: "userWalletUsdc", type: "uint256" }
        ]
      }
    ]
  },
  {
    type: "function",
    name: "ethBtcVolState",
    stateMutability: "view",
    inputs: [],
    outputs: [
      { name: "ewmaAnnVarBps", type: "uint64" },
      { name: "lastTick", type: "int24" },
      { name: "lastUpdatedAt", type: "uint40" }
    ]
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
    name: "pokeVolatility",
    stateMutability: "nonpayable",
    inputs: [],
    outputs: [{ name: "updated", type: "bool" }]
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
