-- ============================================================================
-- ZLP (zlp.fi) v4 — Base Mainnet Dune Analytics Query Pack (DuneSQL / Trino)
-- Canonical Deployment: Base Mainnet (Chain ID 8453) · Block 63,020,811
--
-- Contracts:
--   EthBtcMetaVaultV4 (zlpETHBTC) : 0x36662a82b9EB4217BD5E10e1899822b59Df4dA75
--   UsdcMetaVaultV4   (zlpUSDC)   : 0x7AFB6443859Db39E42139657B30846089097016b
--   SelfRepayController           : 0x3f81DdE24c32631AF6b494DF0681C27A2EF615c6
-- ============================================================================


-- ----------------------------------------------------------------------------
-- QUERY 1: Meta-Vault Regime Rotation & Idle Bunker Timeline (`MetaRotated`)
-- Event: MetaRotated(uint8 indexed fromIndex, uint8 indexed toIndex,
--                    address indexed caller, int256 fromNetAprBps,
--                    int256 toNetAprBps, uint256 aeroCompounded, uint256 navAfterUsdX18)
-- ----------------------------------------------------------------------------
WITH rotations AS (
  SELECT
    block_time,
    block_number,
    tx_hash,
    CASE
      WHEN contract_address = 0x36662a82b9EB4217BD5E10e1899822b59Df4dA75 THEN 'zlpETHBTC'
      WHEN contract_address = 0x7AFB6443859Db39E42139657B30846089097016b THEN 'zlpUSDC'
    END AS vault,
    bytearray_to_uint256(topic1) AS from_idx,
    bytearray_to_uint256(topic2) AS to_idx,
    bytearray_substring(topic3, 13, 20) AS caller,
    bytearray_to_int256(bytearray_substring(data, 1, 32)) / 100.0 AS from_net_apr_pct,
    bytearray_to_int256(bytearray_substring(data, 33, 32)) / 100.0 AS to_net_apr_pct,
    bytearray_to_uint256(bytearray_substring(data, 65, 32)) / 1e18 AS aero_compounded,
    bytearray_to_uint256(bytearray_substring(data, 97, 32)) / 1e18 AS nav_after_usd
  FROM base.logs
  WHERE block_number >= 63020811
    AND contract_address IN (
      0x36662a82b9EB4217BD5E10e1899822b59Df4dA75,
      0x7AFB6443859Db39E42139657B30846089097016b
    )
    AND topic0 = keccak256(to_utf8('MetaRotated(uint8,uint8,address,int256,int256,uint256,uint256)'))
)
SELECT
  block_time,
  vault,
  CASE
    WHEN vault = 'zlpETHBTC' AND to_idx = 2 THEN 'IDLE_50_50_BUNKER'
    WHEN vault = 'zlpUSDC'   AND to_idx = 4 THEN 'IDLE_100_USDC_SHELTER'
    ELSE CONCAT('ACTIVE_SLOT_', CAST(to_idx AS VARCHAR))
  END AS target_regime,
  from_idx,
  to_idx,
  ROUND(from_net_apr_pct, 2) AS from_net_apr_pct,
  ROUND(to_net_apr_pct, 2)   AS to_net_apr_pct,
  ROUND(aero_compounded, 4)  AS aero_compounded,
  ROUND(nav_after_usd, 2)    AS nav_after_usd,
  tx_hash
FROM rotations
ORDER BY block_time DESC;


-- ----------------------------------------------------------------------------
-- QUERY 2: Cumulative AERO Auto-Compounded (`MetaAeroCompounded`)
-- Event: MetaAeroCompounded(address indexed caller, uint8 indexed activeIdx,
--                           uint256 aeroSpent, uint256 coreSharesAdded)
-- ----------------------------------------------------------------------------
SELECT
  date_trunc('day', block_time) AS day,
  CASE
    WHEN contract_address = 0x36662a82b9EB4217BD5E10e1899822b59Df4dA75 THEN 'zlpETHBTC'
    ELSE 'zlpUSDC'
  END AS vault,
  COUNT(*) AS compound_txs,
  SUM(bytearray_to_uint256(bytearray_substring(data, 1, 32)) / 1e18) AS aero_compounded
FROM base.logs
WHERE block_number >= 63020811
  AND contract_address IN (
    0x36662a82b9EB4217BD5E10e1899822b59Df4dA75,
    0x7AFB6443859Db39E42139657B30846089097016b
  )
  AND topic0 = keccak256(to_utf8('MetaAeroCompounded(address,uint8,uint256,uint256)'))
GROUP BY 1, 2
ORDER BY 1 DESC, 2;


-- ----------------------------------------------------------------------------
-- QUERY 3: Dual-Speed EWMA Realized Volatility Timeline (`VolatilityUpdated`)
-- EthBtcMetaVaultV4: VolatilityUpdated(uint64 fastVarBps, uint64 slowVarBps, int24 tick)
-- UsdcMetaVaultV4  : VolatilityUpdated(uint64 ethFastVarBps, uint64 ethSlowVarBps,
--                                      uint64 btcFastVarBps, uint64 btcSlowVarBps)
-- ----------------------------------------------------------------------------
SELECT
  block_time,
  'ETH/BTC' AS pair,
  SQRT(bytearray_to_uint256(bytearray_substring(data, 1, 32)) / 10000.0) * 100.0 AS fast_vol_pct,
  SQRT(bytearray_to_uint256(bytearray_substring(data, 33, 32)) / 10000.0) * 100.0 AS slow_vol_pct
FROM base.logs
WHERE block_number >= 63020811
  AND contract_address = 0x36662a82b9EB4217BD5E10e1899822b59Df4dA75
  AND topic0 = keccak256(to_utf8('VolatilityUpdated(uint64,uint64,int24)'))

UNION ALL

SELECT
  block_time,
  'ETH/USD' AS pair,
  SQRT(bytearray_to_uint256(bytearray_substring(data, 1, 32)) / 10000.0) * 100.0 AS fast_vol_pct,
  SQRT(bytearray_to_uint256(bytearray_substring(data, 33, 32)) / 10000.0) * 100.0 AS slow_vol_pct
FROM base.logs
WHERE block_number >= 63020811
  AND contract_address = 0x7AFB6443859Db39E42139657B30846089097016b
  AND topic0 = keccak256(to_utf8('VolatilityUpdated(uint64,uint64,uint64,uint64)'))

UNION ALL

SELECT
  block_time,
  'BTC/USD' AS pair,
  SQRT(bytearray_to_uint256(bytearray_substring(data, 65, 32)) / 10000.0) * 100.0 AS fast_vol_pct,
  SQRT(bytearray_to_uint256(bytearray_substring(data, 97, 32)) / 10000.0) * 100.0 AS slow_vol_pct
FROM base.logs
WHERE block_number >= 63020811
  AND contract_address = 0x7AFB6443859Db39E42139657B30846089097016b
  AND topic0 = keccak256(to_utf8('VolatilityUpdated(uint64,uint64,uint64,uint64)'))
ORDER BY block_time DESC;


-- ----------------------------------------------------------------------------
-- QUERY 4: Morpho Blue Self-Repaying Loan, Pre-Liq & Flash-Close Telemetry
-- Controller: 0x3f81DdE24c32631AF6b494DF0681C27A2EF615c6
-- ----------------------------------------------------------------------------
WITH ctrl_events AS (
  SELECT
    block_time,
    tx_hash,
    topic1 AS market_id,
    bytearray_substring(topic2, 13, 20) AS borrower,
    CASE
      WHEN topic0 = keccak256(to_utf8('SelfRepayingLoanOpened(bytes32,address,address,uint256,uint256,uint256)')) THEN 'OPEN_LOAN'
      WHEN topic0 = keccak256(to_utf8('LeveragedLoopOpened(bytes32,address,uint256,uint256,uint256)'))           THEN 'LEVERAGED_LOOP'
      WHEN topic0 = keccak256(to_utf8('YieldRepaid(bytes32,address,address,uint256,uint256,uint256)'))           THEN 'YIELD_REPAID'
      WHEN topic0 = keccak256(to_utf8('SoftPreLiquidated(bytes32,address,address,uint256,uint256,uint256,uint256)')) THEN 'SOFT_PRE_LIQ'
      WHEN topic0 = keccak256(to_utf8('LoanFlashClosed(bytes32,address,uint256,uint256,uint256,uint256)'))       THEN 'FLASH_CLOSED'
    END AS action,
    CASE
      WHEN topic1 = 0xb0fb6f2124ed3c0ce94a698b1efaeffd01a27770965f279be0b85c2000717acf THEN 'zlpUSDC/USDC (77%)'
      WHEN topic1 = 0xaa96f4ba75d7d32c1edff7de7398ef73e4a13c08b05bac0b667d8a0ac4252311 THEN 'zlpETHBTC/USDC (77%)'
      WHEN topic1 = 0xd413fa51cd4c919e5029ad7be1d76e05c744bdc6dfc86f17dd6e58edd90d6099 THEN 'zlpETHBTC/WETH (86%)'
      ELSE 'OTHER'
    END AS market_label,
    CASE
      WHEN topic1 = 0xd413fa51cd4c919e5029ad7be1d76e05c744bdc6dfc86f17dd6e58edd90d6099 THEN 1e18
      ELSE 1e6
    END AS loan_scale,
    data
  FROM base.logs
  WHERE block_number >= 63020811
    AND contract_address = 0x3f81DdE24c32631AF6b494DF0681C27A2EF615c6
)
SELECT
  block_time,
  action,
  market_label,
  borrower,
  CASE
    WHEN action = 'OPEN_LOAN'      THEN bytearray_to_uint256(bytearray_substring(data, 97, 32)) / loan_scale
    WHEN action = 'LEVERAGED_LOOP' THEN bytearray_to_uint256(bytearray_substring(data, 33, 32)) / loan_scale
    WHEN action IN ('YIELD_REPAID', 'SOFT_PRE_LIQ', 'FLASH_CLOSED')
                                   THEN bytearray_to_uint256(bytearray_substring(data, 33, 32)) / loan_scale
  END AS debt_delta_loan_units,
  tx_hash
FROM ctrl_events
WHERE action IS NOT NULL
ORDER BY block_time DESC;


-- ----------------------------------------------------------------------------
-- QUERY 5: Unique Depositors & Active Share Holders (`zlpETHBTC` & `zlpUSDC`)
-- ----------------------------------------------------------------------------
WITH transfers AS (
  SELECT
    CASE
      WHEN contract_address = 0x36662a82b9EB4217BD5E10e1899822b59Df4dA75 THEN 'zlpETHBTC'
      ELSE 'zlpUSDC'
    END AS vault,
    "from" AS acct,
    -CAST(value AS DOUBLE) / 1e18 AS delta
  FROM erc20_base.evt_Transfer
  WHERE evt_block_number >= 63020811
    AND contract_address IN (
      0x36662a82b9EB4217BD5E10e1899822b59Df4dA75,
      0x7AFB6443859Db39E42139657B30846089097016b
    )
  UNION ALL
  SELECT
    CASE
      WHEN contract_address = 0x36662a82b9EB4217BD5E10e1899822b59Df4dA75 THEN 'zlpETHBTC'
      ELSE 'zlpUSDC'
    END AS vault,
    "to" AS acct,
    CAST(value AS DOUBLE) / 1e18 AS delta
  FROM erc20_base.evt_Transfer
  WHERE evt_block_number >= 63020811
    AND contract_address IN (
      0x36662a82b9EB4217BD5E10e1899822b59Df4dA75,
      0x7AFB6443859Db39E42139657B30846089097016b
    )
),
balances AS (
  SELECT vault, acct, SUM(delta) AS bal
  FROM transfers
  WHERE acct NOT IN (
    0x0000000000000000000000000000000000000000,
    0x000000000000000000000000000000000000dEaD
  )
  GROUP BY 1, 2
  HAVING SUM(delta) > 1e-9
)
SELECT
  vault,
  COUNT(*) AS active_holders,
  ROUND(SUM(bal), 4) AS circulating_shares
FROM balances
GROUP BY 1;
