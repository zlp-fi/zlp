<p align="center">
  <img src="docs/assets/zlp-banner-1500x500.png" alt="ZLP — Zero-Fee Autonomous Concentrated LP & Self-Repaying Credit on Base" width="100%" />
</p>

<h3 align="center">Zero-Fee Autonomous Concentrated LP &amp; Self-Repaying Credit on Base</h3>

<p align="center">
  <strong>0% Protocol Fee Forever</strong> · <strong>100% Immutable</strong> · <strong>0 Admin Keys</strong> · <strong>19/19 Sourcify Exact Match</strong>
</p>

<p align="center">
  <a href="https://zlp.fi"><strong>Launch App (zlp.fi)</strong></a> ·
  <a href="https://x.com/zlp_fi"><strong>X (@zlp_fi)</strong></a> ·
  <a href="https://gateway.irys.xyz/CLP1V1qN2prQNhQYd4vxLBnsGeZ9TwxMU6hrmPeQCKxe/"><strong>Permanent Arweave Mirror</strong></a> ·
  <a href="docs/USER_GUIDE.md"><strong>User Guide</strong></a> ·
  <a href="docs/WHITEPAPER.md"><strong>Technical Whitepaper</strong></a> ·
  <a href="SECURITY.md"><strong>Security</strong></a>
</p>

---

<p align="center">
  <img src="docs/assets/zlp-systems-blueprint.jpg" alt="ZLP Full-Stack Systems Architecture" width="100%" />
</p>

---

## Overview

**ZLP (`zlp.fi`)** is an ownerless, immutable DeFi liquidity and credit protocol deployed on **Base Mainnet (`Chain ID 8453`, `block 63,020,811`)**. It automates concentrated liquidity across Aerodrome Slipstream while sheltering capital in native spot **Idle Bunkers** during volatility storms, and unlocks sovereign, non-custodial **Self-Repaying Loans** on Morpho Blue.

### Core Properties
- **`0%` Protocol Fee Forever:** Hardcoded zero management, performance, deposit, and withdrawal fees.
- **`100%` Immutable & Ownerless:** Zero admin keys, zero upgradeable proxies, zero pause switches, zero governance fee levers.
- **Dual-Speed EWMA Volatility Regime Engine:** Fast `1h` de-risk (`APR / LVR(fast) < 1.00×`) into Built-In Idle Bunkers; patient `6h`/`12h` re-entry (`APR / LVR(max(fast, slow)) >= 1.30×`) with a mathematical **Zero Ping-Pong Invariant**.
- **Oracle-Anchored Zero-Swap Single-Sided Trailing:** Anchors out-of-range trails to `max/min(spot, TWAP, Chainlink)` to neutralize push-and-place MEV, eliminates swap fees when `>= 96%` fits single-sided, and enforces a `12h` `80/20` Inventory Drift Cap.
- **Flash-Loan-Proof Continuous Morpho Oracle:** Synthesizes `sqrtPriceX96` strictly from Chainlink USD feeds (zero `pool.slot0()` dependence), verifies Base L2 Sequencer uptime and EIP-1153 `isLocked()` state, excludes 6-hour vesting locks, applies a hardcoded `1.00%` safety haircut, and transitions seamlessly across `LP ↔ Idle Bunker`.
- **Sovereign Morpho Blue Self-Repaying Credit:** Non-custodial borrowing with automated yield repayment (`Principal-Protected` or `Turbo Yield Sweep`, auto-pausing in Idle Bunkers), permissionless **Soft Pre-Liquidation Shield**, 1-click leveraged yield loops, and `$0`-cash **Flash-Close** powered by Morpho Blue's `0%`-fee flash loans.

---

## Two Autonomous Meta-Vaults

| Vault | Symbol | Active Slipstream Pools | Built-In Storm Shelter | Re-Entry CD |
| :--- | :--- | :--- | :--- | :--- |
| **ETH/BTC Meta-Vault** | `zlpETHBTC` | `WETH/cbBTC` CL1 & CL10 (`±1.0%`) | **Slot 2:** Idle `50/50` Spot `WETH + cbBTC` (`0%` LVR) | `6h` |
| **USDC Meta-Vault** | `zlpUSDC` | `ETH/USDC` & `BTC/USDC` CL50 & CL100 (`±2.0%`) | **Slot 4:** Idle `100%` Cash `USDC` (`0%` crash exposure) | `12h` |

---

## Live Base Mainnet Deployment (`Chain ID 8453` · `Block 63,020,811`)

All contracts below are immutable and live on Base Mainnet (`deployments/base-mainnet-v4-8453.json`, `protocolVersion: "v4-zlp"`):

### Meta-Vaults, Oracles & Self-Repay Controller

| Contract | Role | BaseScan |
| :--- | :--- | :--- |
| **`EthBtcMetaVaultV4`** | `zlpETHBTC` ERC-20 Meta-Vault | [`0x36662a82b9EB4217BD5E10e1899822b59Df4dA75`](https://basescan.org/address/0x36662a82b9EB4217BD5E10e1899822b59Df4dA75) |
| **`UsdcMetaVaultV4`** | `zlpUSDC` ERC-20 Meta-Vault | [`0x7AFB6443859Db39E42139657B30846089097016b`](https://basescan.org/address/0x7AFB6443859Db39E42139657B30846089097016b) |
| **`FreevertSelfRepayController`** | 0%-Flash Self-Repay, Pre-Liq & Flash-Close | [`0x3f81DdE24c32631AF6b494DF0681C27A2EF615c6`](https://basescan.org/address/0x3f81DdE24c32631AF6b494DF0681C27A2EF615c6) |
| **`FreevertMetaOracle` (`zlpUSDC/USDC`)** | Chainlink Morpho Oracle (`1.0%` haircut) | [`0xc0fE2136f4C1059Fb936AFE947F92d085eeDFFa3`](https://basescan.org/address/0xc0fE2136f4C1059Fb936AFE947F92d085eeDFFa3) |
| **`FreevertMetaOracle` (`zlpETHBTC/USDC`)** | Chainlink Morpho Oracle (`1.0%` haircut) | [`0x54308e529EA80c688c1355d92E8CDf059736eD8f`](https://basescan.org/address/0x54308e529EA80c688c1355d92E8CDf059736eD8f) |
| **`FreevertMetaOracle` (`zlpETHBTC/WETH`)** | Chainlink Morpho Oracle (`1.0%` haircut) | [`0x7c1Fe3edf187b71b06E0e3718F8ebda5c32e6276`](https://basescan.org/address/0x7c1Fe3edf187b71b06E0e3718F8ebda5c32e6276) |

### CoreVaultV4 Execution Pools

| Symbol | Pool | Parameters | BaseScan |
| :--- | :--- | :--- | :--- |
| **`zlpCORE-EB-1`** | `WETH/cbBTC` CL1 | `±1.0%` · `25t` deadband · `12h` 80/20 drift | [`0xCa9381F7603A416CDe61440ef4b184e7d1f1c3cA`](https://basescan.org/address/0xCa9381F7603A416CDe61440ef4b184e7d1f1c3cA) |
| **`zlpCORE-EB-10`** | `WETH/cbBTC` CL10 | `±1.0%` · `25t` deadband · `12h` 80/20 drift | [`0x9EdD724e9B412ea6f522F4Dec8A93f9111763033`](https://basescan.org/address/0x9EdD724e9B412ea6f522F4Dec8A93f9111763033) |
| **`zlpCORE-EU-50`** | `WETH/USDC` CL50 | `±2.0%` · `50t` deadband · `12h` 80/20 drift | [`0xC02e2cF26E5E04C10A6CbA5aa5fB53a613294E99`](https://basescan.org/address/0xC02e2cF26E5E04C10A6CbA5aa5fB53a613294E99) |
| **`zlpCORE-EU-100`** | `WETH/USDC` CL100 | `±2.0%` · `50t` deadband · 1-tick straddle | [`0x81Af5b60616fD80023AE16234d7457d79bCbf470`](https://basescan.org/address/0x81Af5b60616fD80023AE16234d7457d79bCbf470) |
| **`zlpCORE-BU-50`** | `cbBTC/USDC` CL50 | `±2.0%` · `50t` deadband · `12h` 80/20 drift | [`0x3C048138eAA7BdA7DF130b424f831A1b7116D3CA`](https://basescan.org/address/0x3C048138eAA7BdA7DF130b424f831A1b7116D3CA) |
| **`zlpCORE-BU-100`** | `cbBTC/USDC` CL100 | `±2.0%` · `50t` deadband · 1-tick straddle | [`0x2599Cc223cF7e7Ef9D45Cce5a426e22B9f3e0CBe`](https://basescan.org/address/0x2599Cc223cF7e7Ef9D45Cce5a426e22B9f3e0CBe) |

### Morpho Blue Isolated Markets

| Market | LLTV | Market ID (`bytes32`) |
| :--- | :--- | :--- |
| **`zlpUSDC / USDC`** | `77.0%` | `0xb0fb6f2124ed3c0ce94a698b1efaeffd01a27770965f279be0b85c2000717acf` |
| **`zlpETHBTC / USDC`** | `77.0%` | `0xaa96f4ba75d7d32c1edff7de7398ef73e4a13c08b05bac0b667d8a0ac4252311` |
| **`zlpETHBTC / WETH`** | `86.0%` | `0xd413fa51cd4c919e5029ad7be1d76e05c744bdc6dfc86f17dd6e58edd90d6099` |

---

## Repository Structure

```text
├── src/
│   ├── v4/
│   │   ├── EthBtcMetaVaultV4.sol        # zlpETHBTC meta-vault + 50/50 Idle Bunker
│   │   ├── UsdcMetaVaultV4.sol          # zlpUSDC meta-vault + 100% USDC Cash Shelter
│   │   ├── CoreVaultV4.sol              # Immutable concentrated LP core vault
│   │   ├── CoreVaultLogicV4Lib.sol      # Zero-swap trailing, straddle, 80/20 drift cap
│   │   ├── VolOracleV4Lib.sol           # 1-slot dual-speed EWMA + CLPoolTape backfill
│   │   └── MetaVaultV4TelemetryLib.sol  # Asymmetric APR/LVR regime scoring
│   ├── lending/
│   │   ├── FreevertMetaOracle.sol       # Zero-slot0() Chainlink Morpho IOracle
│   │   ├── FreevertSelfRepayController.sol # 0%-fee Morpho flash-loan automation
│   │   └── SelfRepayMathLib.sol         # Pre-liq closed-form solver & repay math
│   └── libraries/                       # OracleGuardLib, AeroAdapterLib, VolOracleLib, TapeAnalyticsLib
├── keeper/                              # Zero-custody GCP KMS HSM maintenance keeper
├── web/                                 # Static React/Vite frontend (Cloudflare Pages + Arweave)
├── script/                              # Foundry Base Mainnet deployment & verification scripts
└── deployments/                         # Canonical JSON deployment manifests
```

---

## Quickstart (Foundry & Frontend)

```bash
# 1. Build and run full Solidity test suite
forge build
forge test -vv

# 2. Run Base Mainnet fork verification against live state
forge test --fork-url https://base-rpc.publicnode.com -vv

# 3. Build static frontend locally
cd web && npm install && npm run build
```

---

## Frontend Censorship Resistance

- **Primary URL:** [https://zlp.fi](https://zlp.fi) (Cloudflare DNSSEC + Pages)
- **Permanent Arweave Mirror:** [https://arweave.net/CLP1V1qN2prQNhQYd4vxLBnsGeZ9TwxMU6hrmPeQCKxe/](https://arweave.net/CLP1V1qN2prQNhQYd4vxLBnsGeZ9TwxMU6hrmPeQCKxe/)
- **Irys Gateway:** [https://gateway.irys.xyz/CLP1V1qN2prQNhQYd4vxLBnsGeZ9TwxMU6hrmPeQCKxe/](https://gateway.irys.xyz/CLP1V1qN2prQNhQYd4vxLBnsGeZ9TwxMU6hrmPeQCKxe/)
- **Content Hash:** `ar://CLP1V1qN2prQNhQYd4vxLBnsGeZ9TwxMU6hrmPeQCKxe`

---

## Analytics & Open Verification

- **Sourcify Verification:** All 19 canonical ZLP v4 contracts & libraries are verified on Base Mainnet (`8453`) with **`exact_match`** bytecode + metadata verification.
- **DeFiLlama TVL Adapter:** [`docs/defillama-zlp-adapter.js`](docs/defillama-zlp-adapter.js) (sums all 6 immutable `CoreVaultV4.totalUnderlying()` positions plus both MetaVault Built-In Idle Bunkers with zero double-counting).
- **Dune Analytics SQL Pack:** [`docs/DUNE_QUERIES.sql`](docs/DUNE_QUERIES.sql) (5 ready-to-run Base Mainnet queries for TVL, Storm Shield rotations, AERO auto-compounding, Morpho Blue Self-Repaying loans, and live keeper telemetry).

---

## Security & Risk Notice

- Every maintenance operation (`pokeVolatility`, `rotate`, `rebalance`, `pokeDrift`, `compoundAero`, `repayFromYield`, `softPreLiquidate`) is **permissionless** and enforced strictly on-chain by immutable contract math.
- Morpho Blue Self-Repaying Loans are **not non-liquidatable**: Morpho enforces hard liquidation above `77%` / `86%` LLTV. ZLP provides opt-in Soft Pre-Liquidation, a `12h` `80/20` Drift Cap, and Idle Bunkers to reduce liquidation exposure, not eliminate market risk.
- Contracts are immutable with zero admin recovery paths. See [`SECURITY.md`](SECURITY.md) and verify contract bytecode and source on Sourcify / BaseScan before interacting.

## License

[MIT](LICENSE)
