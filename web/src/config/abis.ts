export const VAULT_SUMMARY_COMPONENTS = [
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
  },
  {
    type: "function",
    name: "previewPoolForFactory",
    stateMutability: "view",
    inputs: [
      { name: "factory", type: "address" },
      { name: "pool", type: "address" }
    ],
    outputs: [
      {
        name: "preview",
        type: "tuple",
        components: [
          { name: "pool", type: "address" },
          { name: "gauge", type: "address" },
          { name: "token0", type: "address" },
          { name: "token1", type: "address" },
          { name: "symbol0", type: "string" },
          { name: "symbol1", type: "string" },
          { name: "decimals0", type: "uint8" },
          { name: "decimals1", type: "uint8" },
          { name: "tickSpacing", type: "int24" },
          { name: "poolFeePips", type: "uint24" },
          { name: "oracleTier", type: "uint8" },
          { name: "hasDirectQuoteLeg", type: "bool" },
          { name: "spotTick", type: "int24" },
          { name: "sqrtPriceX96", type: "uint160" }
        ]
      }
    ]
  }
] as const;

export const VAULT_ROUTER_ABI = [
  {
    type: "function",
    name: "depositDual",
    stateMutability: "payable",
    inputs: [
      { name: "coreVault", type: "address" },
      { name: "autoCompound", type: "bool" },
      { name: "amount0Desired", type: "uint256" },
      { name: "amount1Desired", type: "uint256" },
      { name: "minSharesOut", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [
      { name: "sharesOut", type: "uint256" },
      { name: "used0", type: "uint256" },
      { name: "used1", type: "uint256" }
    ]
  },
  {
    type: "function",
    name: "zapInETH",
    stateMutability: "payable",
    inputs: [
      { name: "coreVault", type: "address" },
      { name: "autoCompound", type: "bool" },
      { name: "maxSpotSlippageBps", type: "uint16" },
      { name: "minSharesOut", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [{ name: "sharesOut", type: "uint256" }]
  },
  {
    type: "function",
    name: "zapInSingleToken",
    stateMutability: "nonpayable",
    inputs: [
      { name: "coreVault", type: "address" },
      { name: "autoCompound", type: "bool" },
      { name: "tokenIn", type: "address" },
      { name: "amountIn", type: "uint256" },
      { name: "maxSpotSlippageBps", type: "uint16" },
      { name: "minSharesOut", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [{ name: "sharesOut", type: "uint256" }]
  },
  {
    type: "function",
    name: "toggleAutoCompound",
    stateMutability: "nonpayable",
    inputs: [
      { name: "coreVault", type: "address" },
      { name: "enableAutoCompound", type: "bool" },
      { name: "sharesAmount", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [{ name: "resultingShares", type: "uint256" }]
  },
  {
    type: "function",
    name: "withdrawToTokens",
    stateMutability: "nonpayable",
    inputs: [
      { name: "coreVault", type: "address" },
      { name: "fromAutoVault", type: "bool" },
      { name: "shares", type: "uint256" },
      { name: "amount0Min", type: "uint256" },
      { name: "amount1Min", type: "uint256" },
      { name: "unwrapETH", type: "bool" },
      { name: "reimburseInAero", type: "bool" },
      { name: "receiver", type: "address" }
    ],
    outputs: [
      { name: "amount0Out", type: "uint256" },
      { name: "amount1Out", type: "uint256" }
    ]
  }
] as const;

export const CORE_VAULT_ABI = [
  {
    type: "function",
    name: "claimRewards",
    stateMutability: "nonpayable",
    inputs: [{ name: "recipient", type: "address" }],
    outputs: [{ name: "claimedAero", type: "uint256" }]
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
    name: "pokeOutOfRange",
    stateMutability: "nonpayable",
    inputs: [],
    outputs: []
  },
  {
    type: "function",
    name: "pokeFees",
    stateMutability: "nonpayable",
    inputs: [],
    outputs: []
  }
] as const;

export const AUTO_VAULT_ABI = [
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
  }
] as const;

export const VAULT_FACTORY_V3_ABI = [
  {
    type: "function",
    name: "createVault",
    stateMutability: "nonpayable",
    inputs: [
      { name: "pool", type: "address" },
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
      },
      { name: "name", type: "string" },
      { name: "symbol", type: "string" }
    ],
    outputs: [
      { name: "coreVault", type: "address" },
      { name: "autoVault", type: "address" }
    ]
  }
] as const;

export const VAULT_FACTORY_ABI = [
  {
    type: "function",
    name: "createVault",
    stateMutability: "nonpayable",
    inputs: [
      { name: "pool", type: "address" },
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
          { name: "aeroHopPool", type: "address" }
        ]
      },
      { name: "name", type: "string" },
      { name: "symbol", type: "string" }
    ],
    outputs: [
      { name: "coreVault", type: "address" },
      { name: "autoVault", type: "address" }
    ]
  }
] as const;

export const ERC20_ABI = [
  {
    type: "function",
    name: "balanceOf",
    stateMutability: "view",
    inputs: [{ name: "account", type: "address" }],
    outputs: [{ name: "", type: "uint256" }]
  },
  {
    type: "function",
    name: "allowance",
    stateMutability: "view",
    inputs: [
      { name: "owner", type: "address" },
      { name: "spender", type: "address" }
    ],
    outputs: [{ name: "", type: "uint256" }]
  },
  {
    type: "function",
    name: "approve",
    stateMutability: "nonpayable",
    inputs: [
      { name: "spender", type: "address" },
      { name: "amount", type: "uint256" }
    ],
    outputs: [{ name: "", type: "bool" }]
  },
  {
    type: "function",
    name: "transfer",
    stateMutability: "nonpayable",
    inputs: [
      { name: "to", type: "address" },
      { name: "amount", type: "uint256" }
    ],
    outputs: [{ name: "", type: "bool" }]
  }
] as const;

export const WETH9_ABI = [
  {
    type: "function",
    name: "withdraw",
    stateMutability: "nonpayable",
    inputs: [{ name: "wad", type: "uint256" }],
    outputs: []
  },
  {
    type: "function",
    name: "balanceOf",
    stateMutability: "view",
    inputs: [{ name: "account", type: "address" }],
    outputs: [{ name: "", type: "uint256" }]
  }
] as const;

export const VAULT_EVENTS_ABI = [
  {
    type: "event",
    name: "Deposited",
    inputs: [
      { name: "sender", type: "address", indexed: true },
      { name: "receiver", type: "address", indexed: true },
      { name: "shares", type: "uint256", indexed: false },
      { name: "amount0Used", type: "uint256", indexed: false },
      { name: "amount1Used", type: "uint256", indexed: false }
    ]
  },
  {
    type: "event",
    name: "Withdrawn",
    inputs: [
      { name: "sender", type: "address", indexed: true },
      { name: "receiver", type: "address", indexed: true },
      { name: "shares", type: "uint256", indexed: false },
      { name: "amount0Out", type: "uint256", indexed: false },
      { name: "amount1Out", type: "uint256", indexed: false }
    ]
  },
  {
    type: "event",
    name: "Rebalanced",
    inputs: [
      { name: "caller", type: "address", indexed: true },
      { name: "solver", type: "address", indexed: true },
      { name: "newLower", type: "int24", indexed: false },
      { name: "newUpper", type: "int24", indexed: false },
      { name: "newLiqBase", type: "uint128", indexed: false },
      { name: "newLiqLimit", type: "uint128", indexed: false },
      { name: "swapAmountIn", type: "uint256", indexed: false },
      { name: "swapAmountOut", type: "uint256", indexed: false }
    ]
  },
  {
    type: "event",
    name: "StagingConsolidated",
    inputs: [
      { name: "mainTokenId", type: "uint176", indexed: true },
      { name: "addedLiquidity", type: "uint128", indexed: false }
    ]
  },
  {
    type: "event",
    name: "AeroClaimed",
    inputs: [
      { name: "account", type: "address", indexed: true },
      { name: "recipient", type: "address", indexed: true },
      { name: "amount", type: "uint256", indexed: false }
    ]
  },
  {
    type: "event",
    name: "YieldModeSwitched",
    inputs: [
      { name: "oldState", type: "uint8", indexed: false },
      { name: "newState", type: "uint8", indexed: false }
    ]
  },
  {
    type: "event",
    name: "OutOfRangePoked",
    inputs: [
      { name: "side", type: "int8", indexed: false },
      { name: "since", type: "uint40", indexed: false }
    ]
  },
  {
    type: "event",
    name: "AeroHarvested",
    inputs: [
      { name: "caller", type: "address", indexed: true },
      { name: "solver", type: "address", indexed: true },
      { name: "aeroSpent", type: "uint256", indexed: false },
      { name: "coreSharesAdded", type: "uint256", indexed: false },
      { name: "newUnlockFinish", type: "uint40", indexed: false }
    ]
  },
  {
    type: "event",
    name: "Transfer",
    inputs: [
      { name: "from", type: "address", indexed: true },
      { name: "to", type: "address", indexed: true },
      { name: "value", type: "uint256", indexed: false }
    ]
  }
] as const;

export const USDC_META_VAULT_ABI = [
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
    name: "depositUsdc",
    stateMutability: "nonpayable",
    inputs: [
      { name: "usdcAmount", type: "uint256" },
      { name: "minMetaSharesOut", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [{ name: "metaSharesOut", type: "uint256" }]
  },
  {
    type: "function",
    name: "withdrawUsdc",
    stateMutability: "nonpayable",
    inputs: [
      { name: "metaShares", type: "uint256" },
      { name: "minUsdcOut", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [{ name: "usdcOut", type: "uint256" }]
  },
  {
    type: "function",
    name: "emergencyWithdrawUnderlying",
    stateMutability: "nonpayable",
    inputs: [
      { name: "metaShares", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [
      { name: "token0", type: "address" },
      { name: "amount0", type: "uint256" },
      { name: "token1", type: "address" },
      { name: "amount1", type: "uint256" }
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

export const META_VAULT_EVENTS_ABI = [
  {
    type: "event",
    name: "MetaDeposit",
    inputs: [
      { name: "sender", type: "address", indexed: true },
      { name: "receiver", type: "address", indexed: true },
      { name: "activeIdx", type: "uint8", indexed: true },
      { name: "usdcIn", type: "uint256", indexed: false },
      { name: "metaSharesOut", type: "uint256", indexed: false },
      { name: "coreSharesAdded", type: "uint256", indexed: false }
    ]
  },
  {
    type: "event",
    name: "MetaWithdraw",
    inputs: [
      { name: "sender", type: "address", indexed: true },
      { name: "receiver", type: "address", indexed: true },
      { name: "activeIdx", type: "uint8", indexed: true },
      { name: "metaSharesBurned", type: "uint256", indexed: false },
      { name: "usdcOut", type: "uint256", indexed: false }
    ]
  },
  {
    type: "event",
    name: "MetaEmergencyWithdraw",
    inputs: [
      { name: "sender", type: "address", indexed: true },
      { name: "receiver", type: "address", indexed: true },
      { name: "activeIdx", type: "uint8", indexed: true },
      { name: "metaSharesBurned", type: "uint256", indexed: false },
      { name: "token0", type: "address", indexed: false },
      { name: "amount0", type: "uint256", indexed: false },
      { name: "token1", type: "address", indexed: false },
      { name: "amount1", type: "uint256", indexed: false }
    ]
  },
  {
    type: "event",
    name: "MetaRotated",
    inputs: [
      { name: "fromIndex", type: "uint8", indexed: true },
      { name: "toIndex", type: "uint8", indexed: true },
      { name: "caller", type: "address", indexed: true },
      { name: "fromAprBps", type: "uint256", indexed: false },
      { name: "toAprBps", type: "uint256", indexed: false },
      { name: "aeroCompounded", type: "uint256", indexed: false },
      { name: "navAfterUsdX18", type: "uint256", indexed: false }
    ]
  },
  {
    type: "event",
    name: "MetaAeroCompounded",
    inputs: [
      { name: "caller", type: "address", indexed: true },
      { name: "activeIdx", type: "uint8", indexed: true },
      { name: "aeroSpent", type: "uint256", indexed: false },
      { name: "coreSharesAdded", type: "uint256", indexed: false }
    ]
  }
] as const;

export const USDC_META_VAULT_V3_ABI = [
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
    name: "depositUsdc",
    stateMutability: "nonpayable",
    inputs: [
      { name: "usdcAmount", type: "uint256" },
      { name: "minMetaSharesOut", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [{ name: "metaSharesOut", type: "uint256" }]
  },
  {
    type: "function",
    name: "withdrawUsdc",
    stateMutability: "nonpayable",
    inputs: [
      { name: "metaShares", type: "uint256" },
      { name: "minUsdcOut", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [{ name: "usdcOut", type: "uint256" }]
  },
  {
    type: "function",
    name: "emergencyWithdrawUnderlying",
    stateMutability: "nonpayable",
    inputs: [
      { name: "metaShares", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [
      { name: "token0", type: "address" },
      { name: "amount0", type: "uint256" },
      { name: "token1", type: "address" },
      { name: "amount1", type: "uint256" }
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
  },
  {
    type: "function",
    name: "pokeVolatility",
    stateMutability: "nonpayable",
    inputs: [],
    outputs: [{ name: "updated", type: "bool" }]
  }
] as const;

export const META_VAULT_V3_EVENTS_ABI = [
  {
    type: "event",
    name: "MetaDeposit",
    inputs: [
      { name: "sender", type: "address", indexed: true },
      { name: "receiver", type: "address", indexed: true },
      { name: "activeIdx", type: "uint8", indexed: true },
      { name: "usdcIn", type: "uint256", indexed: false },
      { name: "metaSharesOut", type: "uint256", indexed: false },
      { name: "coreSharesAdded", type: "uint256", indexed: false }
    ]
  },
  {
    type: "event",
    name: "MetaWithdraw",
    inputs: [
      { name: "sender", type: "address", indexed: true },
      { name: "receiver", type: "address", indexed: true },
      { name: "activeIdx", type: "uint8", indexed: true },
      { name: "metaSharesBurned", type: "uint256", indexed: false },
      { name: "usdcOut", type: "uint256", indexed: false }
    ]
  },
  {
    type: "event",
    name: "MetaEmergencyWithdraw",
    inputs: [
      { name: "sender", type: "address", indexed: true },
      { name: "receiver", type: "address", indexed: true },
      { name: "activeIdx", type: "uint8", indexed: true },
      { name: "metaSharesBurned", type: "uint256", indexed: false },
      { name: "token0", type: "address", indexed: false },
      { name: "amount0", type: "uint256", indexed: false },
      { name: "token1", type: "address", indexed: false },
      { name: "amount1", type: "uint256", indexed: false }
    ]
  },
  {
    type: "event",
    name: "MetaRotated",
    inputs: [
      { name: "fromIndex", type: "uint8", indexed: true },
      { name: "toIndex", type: "uint8", indexed: true },
      { name: "caller", type: "address", indexed: true },
      { name: "fromNetAprBps", type: "int256", indexed: false },
      { name: "toNetAprBps", type: "int256", indexed: false },
      { name: "aeroCompounded", type: "uint256", indexed: false },
      { name: "navAfterUsdX18", type: "uint256", indexed: false }
    ]
  },
  {
    type: "event",
    name: "MetaAeroCompounded",
    inputs: [
      { name: "caller", type: "address", indexed: true },
      { name: "activeIdx", type: "uint8", indexed: true },
      { name: "aeroSpent", type: "uint256", indexed: false },
      { name: "coreSharesAdded", type: "uint256", indexed: false }
    ]
  }
] as const;

export const ETH_BTC_META_VAULT_V3_ABI = [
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
    name: "depositWeth",
    stateMutability: "nonpayable",
    inputs: [
      { name: "wethAmount", type: "uint256" },
      { name: "minMetaSharesOut", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [{ name: "metaSharesOut", type: "uint256" }]
  },
  {
    type: "function",
    name: "depositUsdc",
    stateMutability: "nonpayable",
    inputs: [
      { name: "usdcAmount", type: "uint256" },
      { name: "minMetaSharesOut", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [{ name: "metaSharesOut", type: "uint256" }]
  },
  {
    type: "function",
    name: "withdrawWeth",
    stateMutability: "nonpayable",
    inputs: [
      { name: "metaShares", type: "uint256" },
      { name: "minWethOut", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [{ name: "wethOut", type: "uint256" }]
  },
  {
    type: "function",
    name: "withdrawUsdc",
    stateMutability: "nonpayable",
    inputs: [
      { name: "metaShares", type: "uint256" },
      { name: "minUsdcOut", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [{ name: "usdcOut", type: "uint256" }]
  },
  {
    type: "function",
    name: "emergencyWithdrawUnderlying",
    stateMutability: "nonpayable",
    inputs: [
      { name: "metaShares", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [
      { name: "token0", type: "address" },
      { name: "amount0", type: "uint256" },
      { name: "token1", type: "address" },
      { name: "amount1", type: "uint256" }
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
  },
  {
    type: "function",
    name: "pokeVolatility",
    stateMutability: "nonpayable",
    inputs: [],
    outputs: [{ name: "updated", type: "bool" }]
  }
] as const;

export const ETH_BTC_META_EVENTS_ABI = [
  {
    type: "event",
    name: "MetaDeposit",
    inputs: [
      { name: "sender", type: "address", indexed: true },
      { name: "receiver", type: "address", indexed: true },
      { name: "activeIdx", type: "uint8", indexed: true },
      { name: "tokenIn", type: "address", indexed: false },
      { name: "amountIn", type: "uint256", indexed: false },
      { name: "metaSharesOut", type: "uint256", indexed: false },
      { name: "coreSharesAdded", type: "uint256", indexed: false }
    ]
  },
  {
    type: "event",
    name: "MetaWithdraw",
    inputs: [
      { name: "sender", type: "address", indexed: true },
      { name: "receiver", type: "address", indexed: true },
      { name: "activeIdx", type: "uint8", indexed: true },
      { name: "tokenOut", type: "address", indexed: false },
      { name: "metaSharesBurned", type: "uint256", indexed: false },
      { name: "amountOut", type: "uint256", indexed: false }
    ]
  },
  {
    type: "event",
    name: "MetaEmergencyWithdraw",
    inputs: [
      { name: "sender", type: "address", indexed: true },
      { name: "receiver", type: "address", indexed: true },
      { name: "activeIdx", type: "uint8", indexed: true },
      { name: "metaSharesBurned", type: "uint256", indexed: false },
      { name: "token0", type: "address", indexed: false },
      { name: "amount0", type: "uint256", indexed: false },
      { name: "token1", type: "address", indexed: false },
      { name: "amount1", type: "uint256", indexed: false }
    ]
  },
  {
    type: "event",
    name: "MetaRotated",
    inputs: [
      { name: "fromIndex", type: "uint8", indexed: true },
      { name: "toIndex", type: "uint8", indexed: true },
      { name: "caller", type: "address", indexed: true },
      { name: "fromNetAprBps", type: "int256", indexed: false },
      { name: "toNetAprBps", type: "int256", indexed: false },
      { name: "aeroCompounded", type: "uint256", indexed: false },
      { name: "navAfterUsdX18", type: "uint256", indexed: false }
    ]
  },
  {
    type: "event",
    name: "MetaAeroCompounded",
    inputs: [
      { name: "caller", type: "address", indexed: true },
      { name: "activeIdx", type: "uint8", indexed: true },
      { name: "aeroSpent", type: "uint256", indexed: false },
      { name: "coreSharesAdded", type: "uint256", indexed: false }
    ]
  }
] as const;

const MORPHO_MARKET_PARAMS_COMPONENTS = [
  { name: "loanToken", type: "address" },
  { name: "collateralToken", type: "address" },
  { name: "oracle", type: "address" },
  { name: "irm", type: "address" },
  { name: "lltv", type: "uint256" }
] as const;

const MORPHO_MARKET_STATE_COMPONENTS = [
  { name: "totalSupplyAssets", type: "uint128" },
  { name: "totalSupplyShares", type: "uint128" },
  { name: "totalBorrowAssets", type: "uint128" },
  { name: "totalBorrowShares", type: "uint128" },
  { name: "lastUpdate", type: "uint128" },
  { name: "fee", type: "uint128" }
] as const;

export const MORPHO_BLUE_ABI = [
  {
    type: "function",
    name: "isAuthorized",
    stateMutability: "view",
    inputs: [
      { name: "authorizer", type: "address" },
      { name: "authorized", type: "address" }
    ],
    outputs: [{ name: "", type: "bool" }]
  },
  {
    type: "function",
    name: "setAuthorization",
    stateMutability: "nonpayable",
    inputs: [
      { name: "authorized", type: "address" },
      { name: "newIsAuthorized", type: "bool" }
    ],
    outputs: []
  },
  {
    type: "function",
    name: "market",
    stateMutability: "view",
    inputs: [{ name: "id", type: "bytes32" }],
    outputs: MORPHO_MARKET_STATE_COMPONENTS
  },
  {
    type: "function",
    name: "idToMarketParams",
    stateMutability: "view",
    inputs: [{ name: "id", type: "bytes32" }],
    outputs: MORPHO_MARKET_PARAMS_COMPONENTS
  },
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
    type: "function",
    name: "supply",
    stateMutability: "nonpayable",
    inputs: [
      { name: "marketParams", type: "tuple", components: MORPHO_MARKET_PARAMS_COMPONENTS },
      { name: "assets", type: "uint256" },
      { name: "shares", type: "uint256" },
      { name: "onBehalf", type: "address" },
      { name: "data", type: "bytes" }
    ],
    outputs: [
      { name: "assetsSupplied", type: "uint256" },
      { name: "sharesSupplied", type: "uint256" }
    ]
  },
  {
    type: "function",
    name: "withdraw",
    stateMutability: "nonpayable",
    inputs: [
      { name: "marketParams", type: "tuple", components: MORPHO_MARKET_PARAMS_COMPONENTS },
      { name: "assets", type: "uint256" },
      { name: "shares", type: "uint256" },
      { name: "onBehalf", type: "address" },
      { name: "receiver", type: "address" }
    ],
    outputs: [
      { name: "assetsWithdrawn", type: "uint256" },
      { name: "sharesWithdrawn", type: "uint256" }
    ]
  },
  {
    type: "function",
    name: "repay",
    stateMutability: "nonpayable",
    inputs: [
      { name: "marketParams", type: "tuple", components: MORPHO_MARKET_PARAMS_COMPONENTS },
      { name: "assets", type: "uint256" },
      { name: "shares", type: "uint256" },
      { name: "onBehalf", type: "address" },
      { name: "data", type: "bytes" }
    ],
    outputs: [
      { name: "assetsRepaid", type: "uint256" },
      { name: "sharesRepaid", type: "uint256" }
    ]
  },
  {
    type: "function",
    name: "supplyCollateral",
    stateMutability: "nonpayable",
    inputs: [
      { name: "marketParams", type: "tuple", components: MORPHO_MARKET_PARAMS_COMPONENTS },
      { name: "assets", type: "uint256" },
      { name: "onBehalf", type: "address" },
      { name: "data", type: "bytes" }
    ],
    outputs: []
  },
  {
    type: "function",
    name: "withdrawCollateral",
    stateMutability: "nonpayable",
    inputs: [
      { name: "marketParams", type: "tuple", components: MORPHO_MARKET_PARAMS_COMPONENTS },
      { name: "assets", type: "uint256" },
      { name: "onBehalf", type: "address" },
      { name: "receiver", type: "address" }
    ],
    outputs: []
  }
] as const;

export const MORPHO_IRM_ABI = [
  {
    type: "function",
    name: "borrowRateView",
    stateMutability: "view",
    inputs: [
      { name: "marketParams", type: "tuple", components: MORPHO_MARKET_PARAMS_COMPONENTS },
      { name: "market", type: "tuple", components: MORPHO_MARKET_STATE_COMPONENTS }
    ],
    outputs: [{ name: "", type: "uint256" }]
  }
] as const;

export const FREEVERT_SELF_REPAY_CONTROLLER_ABI = [
  {
    type: "function",
    name: "MARKET_ID_USDC_META",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "bytes32" }]
  },
  {
    type: "function",
    name: "MARKET_ID_ETHBTC_USDC",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "bytes32" }]
  },
  {
    type: "function",
    name: "MARKET_ID_ETHBTC_WETH",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "bytes32" }]
  },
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
    name: "openSelfRepayingLoan",
    stateMutability: "nonpayable",
    inputs: [
      { name: "marketId", type: "bytes32" },
      { name: "depositToken", type: "address" },
      { name: "depositAmount", type: "uint256" },
      { name: "borrowAmount", type: "uint256" },
      { name: "minMetaSharesOut", type: "uint256" },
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
          { name: "principalFloorLoanAssets", type: "uint128" }
        ]
      }
    ],
    outputs: [{ name: "collateralSharesSupplied", type: "uint256" }]
  },
  {
    type: "function",
    name: "openLeveragedLoop",
    stateMutability: "nonpayable",
    inputs: [
      { name: "marketId", type: "bytes32" },
      { name: "userDepositAmount", type: "uint256" },
      { name: "flashBorrowAmount", type: "uint256" },
      { name: "minMetaSharesOut", type: "uint256" },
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
          { name: "principalFloorLoanAssets", type: "uint128" }
        ]
      }
    ],
    outputs: [{ name: "totalCollateralShares", type: "uint256" }]
  },
  {
    type: "function",
    name: "configurePosition",
    stateMutability: "nonpayable",
    inputs: [
      { name: "marketId", type: "bytes32" },
      {
        name: "input",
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
          { name: "principalFloorLoanAssets", type: "uint128" }
        ]
      }
    ],
    outputs: []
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
    type: "function",
    name: "flashCloseLoan",
    stateMutability: "nonpayable",
    inputs: [
      { name: "marketId", type: "bytes32" },
      { name: "repayShares", type: "uint256" },
      { name: "maxSharesToTrim", type: "uint256" },
      { name: "withdrawAllRemainingCollateral", type: "bool" },
      { name: "minLoanSurplusOut", type: "uint256" }
    ],
    outputs: [
      { name: "debtRepaid", type: "uint256" },
      { name: "sharesTrimmed", type: "uint256" },
      { name: "remainingColReturned", type: "uint256" },
      { name: "loanSurplus", type: "uint256" }
    ]
  }
] as const;

export const FREEVERT_META_ORACLE_ABI = [
  {
    type: "function",
    name: "navPerShareUsdX18",
    stateMutability: "view",
    inputs: [],
    outputs: [
      { name: "haircutUsdX18", type: "uint256" },
      { name: "rawUsdX18", type: "uint256" }
    ]
  },
  {
    type: "function",
    name: "prices",
    stateMutability: "view",
    inputs: [],
    outputs: [
      { name: "haircutPrice", type: "uint256" },
      { name: "rawPrice", type: "uint256" }
    ]
  }
] as const;

const DUAL_VOL_STATE_OUTPUTS = [
  { name: "fastEwmaVarBps", type: "uint64" },
  { name: "slowEwmaVarBps", type: "uint64" },
  { name: "lastTick", type: "int24" },
  { name: "lastUpdatedAt", type: "uint40" }
] as const;

export const USDC_META_VAULT_V4_ABI = [
  { type: "function", name: "activeIndex", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint8" }] },
  { type: "function", name: "activeCoreVault", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "address" }] },
  { type: "function", name: "totalSupply", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint256" }] },
  { type: "function", name: "accountedCoreShares", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint256" }] },
  { type: "function", name: "unlockedCoreShares", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint256" }] },
  { type: "function", name: "lockedProfitCoreShares", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint256" }] },
  { type: "function", name: "bunkerUsdc", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint256" }] },
  { type: "function", name: "unlockedBunkerUsdc", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint256" }] },
  { type: "function", name: "totalValueUsdX18", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint256" }] },
  { type: "function", name: "lastRotationAt", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint40" }] },
  { type: "function", name: "totalRotations", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint32" }] },
  { type: "function", name: "cumulativeAeroCompounded", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint256" }] },
  { type: "function", name: "balanceOf", stateMutability: "view", inputs: [{ name: "a", type: "address" }], outputs: [{ name: "", type: "uint256" }] },
  { type: "function", name: "ethVolState", stateMutability: "view", inputs: [], outputs: DUAL_VOL_STATE_OUTPUTS },
  { type: "function", name: "btcVolState", stateMutability: "view", inputs: [], outputs: DUAL_VOL_STATE_OUTPUTS },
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
    name: "depositUsdc",
    stateMutability: "nonpayable",
    inputs: [
      { name: "usdcAmount", type: "uint256" },
      { name: "minMetaSharesOut", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [{ name: "metaSharesOut", type: "uint256" }]
  },
  {
    type: "function",
    name: "withdrawUsdc",
    stateMutability: "nonpayable",
    inputs: [
      { name: "metaShares", type: "uint256" },
      { name: "minUsdcOut", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [{ name: "usdcOut", type: "uint256" }]
  },
  {
    type: "function",
    name: "emergencyWithdrawUnderlying",
    stateMutability: "nonpayable",
    inputs: [
      { name: "metaShares", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [
      { name: "token0", type: "address" },
      { name: "amount0", type: "uint256" },
      { name: "token1", type: "address" },
      { name: "amount1", type: "uint256" }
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

export const ETH_BTC_META_VAULT_V4_ABI = [
  { type: "function", name: "activeIndex", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint8" }] },
  { type: "function", name: "activeCoreVault", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "address" }] },
  { type: "function", name: "totalSupply", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint256" }] },
  { type: "function", name: "accountedCoreShares", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint256" }] },
  { type: "function", name: "unlockedCoreShares", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint256" }] },
  { type: "function", name: "lockedProfitCoreShares", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint256" }] },
  { type: "function", name: "bunkerWeth", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint256" }] },
  { type: "function", name: "bunkerBtc", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint256" }] },
  { type: "function", name: "totalValueUsdX18", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint256" }] },
  { type: "function", name: "lastRotationAt", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint40" }] },
  { type: "function", name: "totalRotations", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint32" }] },
  { type: "function", name: "cumulativeAeroCompounded", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint256" }] },
  { type: "function", name: "balanceOf", stateMutability: "view", inputs: [{ name: "a", type: "address" }], outputs: [{ name: "", type: "uint256" }] },
  { type: "function", name: "ethBtcVolState", stateMutability: "view", inputs: [], outputs: DUAL_VOL_STATE_OUTPUTS },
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
    name: "depositWeth",
    stateMutability: "nonpayable",
    inputs: [
      { name: "wethAmount", type: "uint256" },
      { name: "minMetaSharesOut", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [{ name: "metaSharesOut", type: "uint256" }]
  },
  {
    type: "function",
    name: "depositUsdc",
    stateMutability: "nonpayable",
    inputs: [
      { name: "usdcAmount", type: "uint256" },
      { name: "minMetaSharesOut", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [{ name: "metaSharesOut", type: "uint256" }]
  },
  {
    type: "function",
    name: "withdrawWeth",
    stateMutability: "nonpayable",
    inputs: [
      { name: "metaShares", type: "uint256" },
      { name: "minWethOut", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [{ name: "wethOut", type: "uint256" }]
  },
  {
    type: "function",
    name: "withdrawUsdc",
    stateMutability: "nonpayable",
    inputs: [
      { name: "metaShares", type: "uint256" },
      { name: "minUsdcOut", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [{ name: "usdcOut", type: "uint256" }]
  },
  {
    type: "function",
    name: "emergencyWithdrawUnderlying",
    stateMutability: "nonpayable",
    inputs: [
      { name: "metaShares", type: "uint256" },
      { name: "receiver", type: "address" }
    ],
    outputs: [
      { name: "token0", type: "address" },
      { name: "amount0", type: "uint256" },
      { name: "token1", type: "address" },
      { name: "amount1", type: "uint256" }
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
  },
  {
    type: "function",
    name: "pokeVolatility",
    stateMutability: "nonpayable",
    inputs: [],
    outputs: [{ name: "updated", type: "bool" }]
  }
] as const;

export const META_VAULT_V4_EVENTS_ABI = [
  {
    type: "event",
    name: "MetaDeposit",
    inputs: [
      { name: "sender", type: "address", indexed: true },
      { name: "receiver", type: "address", indexed: true },
      { name: "activeIdx", type: "uint8", indexed: true },
      { name: "usdcIn", type: "uint256", indexed: false },
      { name: "metaSharesOut", type: "uint256", indexed: false }
    ]
  },
  ...META_VAULT_V3_EVENTS_ABI.slice(1)
] as const;

export const ETH_BTC_META_V4_EVENTS_ABI = [
  {
    type: "event",
    name: "MetaDeposit",
    inputs: [
      { name: "sender", type: "address", indexed: true },
      { name: "receiver", type: "address", indexed: true },
      { name: "activeIdx", type: "uint8", indexed: true },
      { name: "tokenIn", type: "address", indexed: false },
      { name: "amountIn", type: "uint256", indexed: false },
      { name: "metaSharesOut", type: "uint256", indexed: false }
    ]
  },
  ...ETH_BTC_META_EVENTS_ABI.slice(1)
] as const;

export const CORE_VAULT_V4_READ_ABI = [
  { type: "function", name: "name", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "string" }] },
  { type: "function", name: "symbol", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "string" }] },
  { type: "function", name: "POOL", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "address" }] },
  { type: "function", name: "GAUGE", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "address" }] },
  { type: "function", name: "TOKEN0", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "address" }] },
  { type: "function", name: "TOKEN1", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "address" }] },
  { type: "function", name: "TICK_SPACING", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "int24" }] },
  { type: "function", name: "totalSupply", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint256" }] },
  { type: "function", name: "activeSupply", stateMutability: "view", inputs: [], outputs: [{ name: "", type: "uint256" }] },
  { type: "function", name: "balanceOf", stateMutability: "view", inputs: [{ name: "a", type: "address" }], outputs: [{ name: "", type: "uint256" }] },
  { type: "function", name: "pendingAero", stateMutability: "view", inputs: [{ name: "a", type: "address" }], outputs: [{ name: "", type: "uint256" }] },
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
    name: "strategyParams",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "p",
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
  }
] as const;

export const CL_POOL_MINI_ABI = [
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
  },
  {
    type: "function",
    name: "fee",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "uint24" }]
  }
] as const;

export const CHAINLINK_PRICE_MINI_ABI = [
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
