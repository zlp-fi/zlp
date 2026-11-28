# Security Policy

## Immutability & Threat Model

All **ZLP v4** smart contracts deployed on Base Mainnet (`Chain ID 8453`, `block 63,020,811`) are **100% immutable and ownerless**:

- **Zero admin keys, zero upgradeable proxies, zero pause switches, zero fee levers.**
- **0% protocol fee forever** hardcoded in bytecode (`EthBtcMetaVaultV4`, `UsdcMetaVaultV4`, `CoreVaultV4`, `FreevertSelfRepayController`).
- **19/19 Sourcify `exact_match`** source and compiler metadata verification on Base Mainnet (`deployments/base-mainnet-v4-8453.json`).
- **EIP-1153 transient storage guards** across every vault, callback, and flash-loan controller, plus zero-`slot0()` Chainlink USD Morpho Blue oracles with Base L2 Sequencer uptime checks and a hardcoded `1.00%` safety haircut.
- **Zero-custody maintenance keeper:** Every keeper action (`pokeVolatility`, `rotate`, `rebalance`, `pokeDrift`, `compoundAero`, `repayFromYield`, `softPreLiquidate`) is permissionless and bounded entirely by on-chain immutable invariants.

## Reporting a Vulnerability

Because deployed contracts cannot be patched or upgraded in-place, responsible disclosure is critical so users can be alerted promptly and any frontend, keeper, or future-version mitigations can be shipped safely.

- **Preferred:** Open a private **GitHub Security Advisory** via this repository's **Security → Report a vulnerability** tab.
- **Public Contact:** [@zlp_fi on X](https://x.com/zlp_fi) (request a private channel before sharing exploit details).

Please include:
1. Affected contract address, frontend route, or keeper module.
2. Clear reproduction steps or a Foundry fork PoC (`forge test`).
3. Estimated impact and suggested mitigation.

## Scope & Out-of-Scope Risks

- **In Scope:** Smart contracts in `src/v4/` and `src/lending/`, frontend transaction construction in `web/src/`, serverless paymaster allowlist in `web/functions/`, and keeper execution logic in `keeper/src/`.
- **Inherent Market Risks (Not Bugs):** Impermanent loss / LVR in concentrated AMM positions, Morpho Blue hard liquidations if a borrower's LTV exceeds `77%` / `86%` LLTV, and upstream risks in Aerodrome Slipstream, Morpho Blue, Chainlink, Base L2, or underlying tokens (`WETH`, `cbBTC`, `USDC`).
