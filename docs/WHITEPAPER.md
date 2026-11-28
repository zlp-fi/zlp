# ZLP (`zlp.fi`) — Technical Whitepaper (v4)

**Zero-Fee Autonomous Concentrated Liquidity, Built-In Volatility Bunkers, and Sovereign Self-Repaying Credit on Base**

> **Version:** `v4-zlp` · **Network:** Base Mainnet (`Chain ID 8453`) · **Deployment Block:** `63,020,811`
> **Canonical App:** [https://zlp.fi](https://zlp.fi) · **X:** [@zlp_fi](https://x.com/zlp_fi) · **Permanent Arweave Mirror:** [arweave.net/CLP1V1qN2prQNhQYd4vxLBnsGeZ9TwxMU6hrmPeQCKxe](https://arweave.net/CLP1V1qN2prQNhQYd4vxLBnsGeZ9TwxMU6hrmPeQCKxe/)

---

## Abstract

Concentrated liquidity automated market makers (CL-AMMs) such as Aerodrome Slipstream offer dramatically higher capital efficiency than constant-product pools, yet retail and institutional liquidity providers routinely underperform passive spot holdings due to three structural drains: (1) **protocol rent extraction** (10%–20% performance fees charged by custodial or governance-controlled Automated Liquidity Managers), (2) **Loss-Versus-Rebalancing (LVR)** during high-volatility cascades when static vaults remain blindly deployed in tight ranges, and (3) **swap-and-MEV drag** on naïve symmetric range rebalances.

**ZLP (`zlp.fi`)** is an immutable, ownerless, `0%`-protocol-fee liquidity and credit primitive deployed on Base Mainnet. The protocol unifies three tightly coupled on-chain engines:

1. **Dual-Speed EWMA Volatility Regime Engine & Built-In Idle Bunkers:** Two autonomous meta-vaults (`zlpETHBTC` and `zlpUSDC`) dynamically route capital across six Aerodrome Slipstream `CoreVaultV4` pools and native spot **Idle Bunkers** (50/50 spot `WETH + cbBTC` or 100% cash `USDC`), governed by an asymmetric scale-invariant APR/LVR hysteresis law that provably eliminates regime ping-ponging.
2. **Oracle-Anchored Zero-Swap Single-Sided Trailing & 80/20 Drift Cap:** `CoreVaultV4` anchors out-of-range trails to `max/min(spot, TWAP, Chainlink)` to neutralize push-and-place MEV, eliminates swap drag when `>= 96%` of capital deploys single-sided, automatically switches between staked `AERO` emissions and unstaked dynamic surge swap fees, and enforces a 12-hour `80/20` inventory drift cap protecting correlated borrowers.
3. **Flash-Loan-Proof Morpho Blue Credit & Self-Repaying Loans:** Three immutable `FreevertMetaOracle` instances price `zlpETHBTC` and `zlpUSDC` shares strictly from Chainlink USD feeds (zero `pool.slot0()` spot dependence) continuously across `LP ↔ Idle Bunker` transitions. An ownerless `FreevertSelfRepayController` leverages Morpho Blue's `0%`-fee flash loans and EIP-1153 transient callback authentication to deliver non-custodial automated yield debt repayment, permissionless **Soft Pre-Liquidation**, 1-click leveraged looping, and `$0`-cash **Flash-Close**.

Once deployed, ZLP contains **zero admin keys, zero upgradeable proxies, zero pause switches, and zero fee levers**.

---

## 1. System Topology

```mermaid
flowchart TD
    subgraph L1["L1 / L2 · Sovereign Users & Hardware KMS Keeper"]
        U["EOA / Safe Users<br/>zlp.fi (Cloudflare DNSSEC) · Arweave"]
        K["GCP VM Keeper (v4Engine.ts)<br/>GCP KMS secp256k1 HSM · 0-ETH · 16 Selectors"]
    end

    subgraph L3["L3 · Meta-Vaults, Dual-Speed Vol Engine & Idle Bunkers"]
        EB["EthBtcMetaVaultV4 (zlpETHBTC)<br/>Slots 0-1: CL1/CL10 ±1% · Slot 2: 50/50 Spot Bunker"]
        VE["VolOracleV4Lib + MetaVaultV4TelemetryLib<br/>Dual EWMA · Asymmetric APR/LVR Hysteresis"]
        US["UsdcMetaVaultV4 (zlpUSDC)<br/>Slots 0-3: ETH/BTC-USDC ±2% · Slot 4: 100% USDC Shelter"]
    end

    subgraph L4["L4 · CoreVaultV4 Execution Mesh & Aerodrome Slipstream"]
        CV["6x CoreVaultV4 + CoreVaultLogicV4Lib<br/>Zero-Swap Trail · 12h 80/20 Drift Cap · AUTO AERO/FEE"]
        AE["Aerodrome Slipstream CL<br/>CLPools · CLGauges · NPM · CLPoolTape"]
    end

    subgraph L5["L5 · Flash-Loan-Proof Oracle Bus"]
        CL["Chainlink USD Feeds + Base L2 Sequencer Uptime"]
        MO["3x FreevertMetaOracle (1.0% Haircut)<br/>Zero slot0() · EIP-1153 isLocked() · LP ↔ Bunker"]
    end

    subgraph L6["L6 · Sovereign Morpho Blue Credit Layer"]
        SR["FreevertSelfRepayController + SelfRepayMathLib<br/>EIP-1153 Callback Auth · 4 Atomic 0%-Flash Ops"]
        MB["Morpho Blue Singleton + AdaptiveCurveIRM<br/>zlpUSDC/USDC 77% · zlpETHBTC/USDC 77% · zlpETHBTC/WETH 86%"]
    end

    U --> EB & US & SR
    K --> VE & CV & SR
    VE <--> EB & US
    EB & US <--> CV
    CV <--> AE
    AE -. "6x4h Backfill" .-> VE
    CL --> MO
    EB & US & CV --> MO
    MO --> MB & SR
    SR <--> MB
    SR <--> EB & US
```

Visual reference: [zlp-systems-blueprint.jpg](assets/zlp-systems-blueprint.jpg) · Interactive Loan Calculator: [loan-calculator.html](loan-calculator.html).

---

## 2. Dual-Speed Volatility Regime Engine & Asymmetric Hysteresis

### 2.1 Concentrated-LP Loss-Versus-Rebalancing (LVR)

For a symmetric concentrated liquidity range with tick half-width \(w > 0\) (where `100` ticks \(\approx 1.0\%\) and `200` ticks \(\approx 2.0\%\)) and annualized realized return variance \(\sigma^2_{\text{bps}}\) scaled by \(10^4\) (e.g., \(\sigma = 60\% \implies \sigma^2_{\text{bps}} = 3{,}600\)), `VolOracleLib.computeLvrBps` evaluates the exact second-order Milionis et al. LVR rate in basis points:

$$\text{LVR}_{\text{bps}}(\sigma^2_{\text{bps}}, w) = \left\lfloor \frac{\sigma^2_{\text{bps}} \cdot 10^4}{4w} \right\rfloor + \left\lfloor \frac{\sigma^2_{\text{bps}}}{16} \right\rfloor$$

This closed-form integer approximation matches the continuous-time concentrated LVR solution \(\frac{\sigma^2 / 8}{1 - e^{-w/2}}\) to `0.00%` error across tight ranges (\(\pm 1\%\) to \(\pm 3\%\)) and within `0.30%` on wide ranges (\(\pm 25\%\) to \(\pm 40\%\)), correcting the factor-of-2 understatement of naïve \(\sigma^2 / (8w)\) approximations.

### 2.2 Single-Slot Dual-Speed EWMA Realized Variance

Each pair's volatility state packs into one 32-byte storage slot (`VolOracleV4Lib.DualVolState`: `uint64 fastEwmaVarBps`, `uint64 slowEwmaVarBps`, `int24 lastTick`, `uint40 lastUpdatedAt`). On every permissionless `pokeVolatility()` call (spaced \(\ge 3{,}600\text{s}\)):

1. **Sequencer & Divergence Gate:** Verifies Base L2 Sequencer liveness (+1h grace), reads Chainlink USD feeds, queries the canonical bridge pool's 5-minute TWAP tick \(t_{5\text{m}}\), and rejects the update if \(|t_{5\text{m}} - t_{\text{CL}}| > 100\) ticks (`1.0%`).
2. **Historical `CLPoolTape` Backfill:** If elapsed time \(\Delta t \ge 4\text{h}\), the oracle reads up to \(6 \times 4\text{h} = 24\text{h}\) of historical observations from Aerodrome's `CLPoolTape` so variance cannot decay artificially if pokes lapse.
3. **Winsorized Step & Clamping:** Each interval \(\Delta h\) clamps tick movement to \(\Delta t_{\max} = \min\left(4{,}000,\; 800 \cdot \max\left(1, \left\lfloor\sqrt{\Delta h / 3600}\right\rfloor\right)\right)\) to immunize the oracle against single-candle flash anomalies, computes annualized sample variance:

$$v_{\text{sample}} = \left\lfloor \frac{(\Delta t)^2 \cdot 365\text{d}}{\Delta h \cdot 10^4} \right\rfloor, \qquad \alpha = \min\left(5{,}000,\; \left\lfloor \frac{\alpha_{1\text{h}} \cdot \Delta h}{3{,}600} \right\rfloor\right)$$

$$v_{\text{next}} = \text{clamp}\!\left(\left\lfloor \frac{v_{\text{prev}}(10^4 - \alpha) + v_{\text{sample}}\cdot \alpha}{10^4} \right\rfloor,\; v_{\min},\; 40{,}000\right)$$

| Meta-Vault | Fast Half-Life (\(\alpha_{1\text{h}}\)) | Slow Half-Life (\(\alpha_{1\text{h}}\)) | Vol Floor (\(v_{\min}\)) | Cap (\(v_{\max}\)) |
| :--- | :--- | :--- | :--- | :--- |
| **`zlpETHBTC`** | `12h` (`561 bps/h`) | `24h` (`285 bps/h`) | `15%` (`225 bps`) | `200%` (`40,000 bps`) |
| **`zlpUSDC`** (ETH & BTC tracked separately) | `6h` (`1,091 bps/h`) | `24h` (`285 bps/h`) | `20%` (`400 bps`) | `200%` (`40,000 bps`) |

### 2.3 Theorem 1 — Zero Ping-Pong Invariant

Let \(v_{\text{fast}} = \text{fastEwmaVarBps}\) and \(v_{\text{eff}} = \max(v_{\text{fast}}, v_{\text{slow}})\). `MetaVaultV4TelemetryLib` governs regime transitions with asymmetric variance inputs and ratio thresholds:

- **Fast De-Risk (`Active LP → Idle Bunker`):** Uses \(v_{\text{fast}}\) *strictly*, `1h` cooldown, triggers when:
  $$\frac{\text{APR}_{\text{live}}}{\text{LVR}(v_{\text{fast}}, w)} < 1.00$$
- **Patient Re-Entry (`Idle Bunker → Active LP`):** Uses \(v_{\text{eff}} = \max(v_{\text{fast}}, v_{\text{slow}})\), `6h` cooldown (`zlpETHBTC`) or `12h` cooldown (`zlpUSDC`), triggers only when:
  $$\frac{\text{APR}_{\text{live}}}{\text{LVR}(v_{\text{eff}}, w)} \ge 1.30 \quad (\text{or } \ge 1.50 \text{ for ULTRA } w < 80)$$

**Proof (Zero Ping-Pong):** By definition, \(v_{\text{eff}} = \max(v_{\text{fast}}, v_{\text{slow}}) \ge v_{\text{fast}}\). Because \(\text{LVR}_{\text{bps}}(\cdot, w)\) is monotonically non-decreasing in variance, \(\text{LVR}(v_{\text{eff}}, w) \ge \text{LVR}(v_{\text{fast}}, w)\). Therefore, at the instant of any valid re-entry from the Idle Bunker:

$$\frac{\text{APR}_{\text{live}}}{\text{LVR}(v_{\text{fast}}, w)} \ge \frac{\text{APR}_{\text{live}}}{\text{LVR}(v_{\text{eff}}, w)} \ge 1.30 > 1.00$$

Consequently, a newly entered LP position possesses at least a `30%` breakeven safety margin against the fast de-risk trigger and can never immediately oscillate back into the Idle Bunker under stationary market conditions. \(\blacksquare\)

### 2.4 Full Rotation & Cooldown Matrix

| Transition Type | Variance Basis | Minimum Quality Ratio | Net-of-LVR Spread Hurdle | Cooldown |
| :--- | :--- | :--- | :--- | :--- |
| **Fast De-Risk (`LP → Bunker`)** | `fastEwmaVarBps` ONLY | Triggers if `< 1.00×` | N/A (escapes negative EV) | `1h` (`3,600s`) |
| **Bunker Re-Entry (`Bunker → LP`)** | `max(fast, slow)` | `>= 1.30×` (`>= 1.50×` ULTRA) | Positive Net APR | `6h` (`zlpETHBTC`) / `12h` (`zlpUSDC`) |
| **Same-Pair Twin Hop** (e.g., `CL1 ↔ CL10`) | `max(fast, slow)` | `>= 1.15×` | `+15.0%` (`1,500 bps`) | `15m` (`30m` if staked dead gauge) |
| **Cross-Asset Hop** (`ETH ↔ BTC` in `zlpUSDC`) | `max(fast, slow)` | `>= 1.30×` | `+40.0%` (`4,000 bps`) | `12h` (`43,200s`) |

Every call to `rotate(targetIdx)` enforces **strict global optimality** (`targetIdx == bestTargetIndex`), preventing griefers from deflecting capital into a suboptimal secondary pool.

### 2.5 Built-In Idle Bunkers & Donation-Proof Accounting

When de-risked, Meta-Vaults unwind all Slipstream NFTs and hold native spot assets directly inside the Meta-Vault contract (`activeCoreVault() == address(0)`):
- **`zlpETHBTC` Slot 2:** Built-In Idle `50/50` Spot `WETH + cbBTC` Bunker (`0%` LVR, `0` NFTs, `0%` external lending protocol contagion).
- **`zlpUSDC` Slot 4:** Built-In Idle `100%` `USDC` Cash Shelter (`0%` crypto crash exposure, `0%` LVR, `0%` third-party utilization lockup risk, `0%` exit slippage).

Internal balances (`accountedCoreShares`, `bunkerWeth`, `bunkerBtc`, `bunkerUsdc`, and post-rotation `residual*` carryover ledgers) are tracked independently of raw `ERC20.balanceOf`, permanently neutralizing token donation attacks. Combined with `DEAD_SHARES = 1e15` burned to `0x…dEaD` at genesis and `6h` linear profit vesting (`UNLOCK_DURATION = 21,600s`), share-price inflation and front-run profit capture are blocked by construction.

---

## 3. CoreVaultV4 Execution Mechanics

### 3.1 Three-Bucket Slipstream NFT Topology

Each of the six immutable `CoreVaultV4` contracts maintains up to three NonfungiblePositionManager NFTs:
1. **`mainTokenId`**: Primary base liquidity range (staked in Aerodrome `CLGauge` during `AERO_EARNING` or unstaked during `FEE_EARNING`).
2. **`stagingTokenId`**: Newly deposited liquidity held unstaked so deposits never extend `mainTokenId`'s 70-block gauge lockup, consolidated permissionlessly via `consolidateStaging()`.
3. **`limitTokenId`**: Narrow single-sided residual bucket capturing minor leftover inventory without forced swaps; if `idleV1` or `limV1` exceeds `5%` of `baseV1` (`* 20 > baseV1`), self-healing rebalance unlocks automatically.

### 3.2 Theorem 2 — Oracle-Anchored Zero-Swap Single-Sided Trailing

When price exits `[baseLower, baseUpper]` by at least `trailDeadbandTicks` (`25` ticks on ETH/BTC, `50` ticks on USD) on **both** `spotTick` and `twap5m` (blocking 2-tick flash nudges), `CoreVaultLogicV4Lib.computeOracleAnchoredSingleSidedRange` computes the new range anchored conservatively across spot, 30-minute TWAP, and Chainlink tick \(t_{\text{CL}}\):

- **Price Below Range (`oorSide = -1`, vault holds 100% `token0`):**
  $$t_{\text{anchor}} = \max(t_{\text{spot}},\, t_{\text{twap}},\, t_{\text{CL}}), \qquad t_{\text{lo}} \ge \lfloor t_{\text{anchor}} / \Delta \rfloor \cdot \Delta + (0 \text{ if straddle else } \Delta)$$
- **Price Above Range (`oorSide = +1`, vault holds 100% `token1`):**
  $$t_{\text{anchor}} = \min(t_{\text{spot}},\, t_{\text{twap}},\, t_{\text{CL}}), \qquad t_{\text{hi}} \le \lfloor t_{\text{anchor}} / \Delta \rfloor \cdot \Delta + (\Delta \text{ if straddle else } 0)$$

**MEV Immunity:** An attacker who flash-pushes `spotTick` downward cannot drag \(t_{\text{lo}}\) below \(\max(t_{\text{twap}}, t_{\text{CL}})\), preventing them from forcing the vault to sell `token0` below fair Chainlink value ("push-and-place" MEV). Symmetrically, an upward spot push cannot pull \(t_{\text{hi}}\) above \(\min(t_{\text{twap}}, t_{\text{CL}})\). If minting into `[newLower, newUpper]` absorbs \(\ge 96\%\) of working value without swapping, `executeRebalanceV4` enters **`zeroSwapMode = true`** (`$0` swap fees, zero sandwich surface). On coarse `CL100` (`1.0%` tick spacing) pools, `straddleSingleTick = true` anchors a 1-tick straddle so liquidity remains actively in-range across wide tick grids.

### 3.3 Twelve-Hour 80/20 Inventory Drift Cap

Pure single-sided trailing can gradually leave a vault holding predominantly one asset during a prolonged monotonic trend. On `zlpETHBTC` (which backs `86%` LLTV like-kind `WETH` loans on Morpho Blue), drifting to `100% cbBTC` would expose `WETH` borrowers to unhedged ETH/BTC basis risk.

Every `CoreVaultV4` runs a Chainlink-weighted inventory monitor (`computeToken0WeightBps`). If `token0` weight exceeds `80.0%` (`8,000 bps`) or falls below `20.0%` (`2,000 bps`) continuously for `driftCapDuration = 43,200s` (`12h`)—confirmed against `CLPoolTape` midpoint history—a dedicated Dutch-auction rebalance unlocks to re-center inventory cleanly to `50/50`.

### 3.4 Self-Dilution-Adjusted `AUTO AERO ↔ Swap-Fee` Switching

`VolOracleV4Lib.scoreCandidateV4` simulates the vault's exact incremental liquidity (`entryLiq`) against live gauge staked liquidity and total pool liquidity to compute **self-dilution-adjusted** `aeroAprBps` and `feeAprBps`. Under `YieldModeConfig.AUTO`, vaults dynamically stage and execute transitions between staked `AERO_EARNING` and unstaked `FEE_EARNING` (capturing Aerodrome's `DynamicSwapFeeHook` volatility surge fees whenever fees outperform emissions or a gauge drops to zero cap).

---

## 4. Flash-Loan-Proof Continuous Morpho Blue Oracle

Each of the three Morpho Blue markets uses an immutable `FreevertMetaOracle` instance implementing `IOracle.price()` scaled to Morpho's \(10^{36}\) convention.

### 4.1 Zero `pool.slot0()` Valuation & Reentrancy Hardening

1. **L2 Sequencer & Reentrancy Guards:** Verifies Base L2 Sequencer uptime (+1h grace) and enforces `!meta.isLocked()` and `!core.isLocked()`, reading each contract's EIP-1153 transient reentrancy slot via `tload`. Any mid-execution callback reverts with `CoreVaultLocked()`.
2. **Chainlink-Synthesized `sqrtPriceX96`:** When `activeCore != address(0)`, the oracle reads Chainlink USD prices \(P_0, P_1\) directly and computes:
   $$\sqrt{P}_{\text{CL}} = \text{computeNormalizedSqrtPriceX96}\!\left(P_0 \cdot 10^{d_1},\; P_1 \cdot 10^{d_0}\right)$$
   It then evaluates `CoreVaultV4`'s base liquidity minus unvested 6-hour `lockedCompLiq` (`unlockedBase = liqBase - lockedComp`) plus `limitTokenId` liquidity strictly at \(\sqrt{P}_{\text{CL}}\)—meaning **flash-swapping any Aerodrome pool changes the Morpho oracle price by `0` wei**.
3. **Continuous `LP ↔ Idle Bunker` Pricing:** When `activeCore == address(0)` (Idle Bunker mode), the oracle queries `meta.bunkerOracleState()` to retrieve unlocked spot balances (`unlockedA`, `unlockedB`) and prices them directly with Chainlink USD feeds. Transitions into or out of the bunker produce zero price discontinuity.
4. **Exclusion of Vesting Locks & Immutable `1.00%` Haircut:** Only `meta.unlockedCoreShares()` (or unlocked bunker balances) count toward collateral NAV, excluding 6-hour vesting AERO compounds. The resulting raw USD share NAV is multiplied by \((10{,}000 - 100) / 10{,}000\) (`1.00%` immutable conservative haircut) before quoting in loan token units:

$$P_{\text{Morpho}} = \left\lfloor \frac{\text{NAV}_{\text{cons,USD}} \cdot 10^{18 + d_{\text{loan}}}}{P_{\text{loan,USD}}} \right\rfloor$$

---

## 5. Sovereign Morpho Blue Self-Repaying Loans & Atomic 0%-Fee Flash Architecture

Borrowers retain direct custody of their Morpho Blue collateral and debt (`MORPHO.position(marketId, user)`). Opting into automation requires a single standard `IMorpho.setAuthorization(controller, true)` call; users can disable automation unconditionally via `configurePosition(DISABLED, 0)` with zero oracle calls (even during sequencer downtime).

### 5.1 EIP-1153 Authenticated 0%-Fee Flash-Loan Execution

```mermaid
sequenceDiagram
    actor Caller as User or Permissionless Keeper
    participant Ctrl as FreevertSelfRepayController
    participant Morpho as Morpho Blue (0% Flash)
    participant Meta as MetaVaultV4 (zlpETHBTC / zlpUSDC)

    Caller->>Ctrl: repayFromYield / softPreLiquidate / flashClose / loop
    Ctrl->>Morpho: accrueInterest(mp)
    Ctrl->>Ctrl: tstore(CALLBACK_HASH_SLOT, keccak256(cbData))
    Ctrl->>Morpho: flashLoan(loanToken, assets, cbData)
    Morpho->>Ctrl: onMorphoFlashLoan(assets, cbData)
    Ctrl->>Ctrl: Verify msg.sender == MORPHO & tload == keccak256(cbData); tstore(0)
    alt REPAY_FROM_YIELD / SOFT_PRE_LIQUIDATE / FLASH_CLOSE
        Ctrl->>Morpho: repay(mp, assets / shares, user)
        Ctrl->>Morpho: withdrawCollateral(mp, sharesTrimmed, user, Ctrl)
        Ctrl->>Meta: withdrawUsdc / withdrawWeth(sharesTrimmed, minOut)
        Meta-->>Ctrl: loanToken proceeds
        Ctrl->>Caller: callerBonus (Soft Pre-Liq only)
        Ctrl->>Ctrl: Sweep surplus loanToken -> user
        Ctrl->>Morpho: Approve assets (0% fee repayment)
    else LEVERAGED_LOOP
        Ctrl->>Meta: deposit(userDeposit + flashAssets) -> mintedMeta
        Ctrl->>Morpho: supplyCollateral(mp, mintedMeta, user)
        Ctrl->>Morpho: borrow(mp, flashAssets, user, Ctrl)
        Ctrl->>Morpho: Approve flashAssets (0% fee repayment)
    end
    Ctrl->>Ctrl: Assert tload(CALLBACK_HASH_SLOT) == 0
```

### 5.2 Automated Yield Repayment Modes

1. **`PRINCIPAL_PROTECTED`:** Maintains a dynamic `principalFloorLoanAssets` benchmark (permissionlessly synced via `syncPrincipalFloor()` after any direct user supply/withdraw on Morpho). Repayments trigger strictly out of raw collateral NAV exceeding the protected floor, discounted by `maxRepaySlippageBps` (`0.5%`–`3.0%`).
2. **`TURBO_YIELD_SWEEP`:** Sweeps up to `maxWeeklyTrimBps` (\(\le 5.0\%\)/week, capped at `14d` accrual and `10%` single-tx cap) into debt reduction, and **automatically pauses** whenever `meta.quoteBestRotation().currentNetAprBps <= 0` (including inside the Idle Bunker) unless the borrower explicitly enables `allowNegativeNetSweep`.
3. **Dust-Safe Full Payoff (`SR-M01`):** Partial trims require \(\ge\) `$5.00` USD; full payoffs floor collateral trim at `$1.00` USD (capped at user collateral) so 8-decimal `cbBTC` satoshi rounding never strands sub-dollar residual debt, with 100% of excess proceeds swept back to the borrower.

### 5.3 Closed-Form Soft Pre-Liquidation Shield

When a borrower opts into Soft Pre-Liquidation (`preLiqTriggerLtvBps <= LLTV - 4%`, `preLiqTargetLtvBps <= trigger - 3%`, `preLiqBonusBps <= 2.0%`), any keeper or searcher can restore the position to `targetLtv` before Morpho hard liquidation triggers. Accounting simultaneously for caller bonus \(b\), oracle safety haircut \(h = 1.0\%\), and worst-case unwind slippage \(s\), `SelfRepayMathLib.evaluatePreLiqEligibility` solves the exact conservative collateral removal multiplier \(M\) and required debt repayment \(\Delta D\):

$$M = \frac{(1 + b)(1 - h)}{1 - s}, \qquad \Delta D = \left\lceil \frac{D - C_{\text{cons}} \cdot \text{LTV}_{\text{target}}}{1 - M \cdot \text{LTV}_{\text{target}}} \right\rceil$$

If \(M \cdot \text{LTV}_{\text{target}} \ge 1\) or \(\Delta D \ge D\), the solver cleanly upgrades to a full debt payoff.

---

## 6. Security Model, Hardware Keeper Policy & Risk Disclosures

### 6.1 EIP-1153 Transient Storage Slot Registry

| Contract | Slot Name | Transient Storage Slot (`tload`/`tstore`) | Purpose |
| :--- | :--- | :--- | :--- |
| `EthBtcMetaVaultV4` | `REENTRANCY_GUARD_SLOT` | `0x74c2e1961fb157be90fb2df5b40812d9b7e2063db37a57f2d61f849d4b7d9901` | Reentrancy + Oracle `isLocked()` |
| `EthBtcMetaVaultV4` | `EXPECTED_SWAP_POOL_SLOT` | `0x74c2e1961fb157be90fb2df5b40812d9b7e2063db37a57f2d61f849d4b7d9902` | Restricts `uniswapV3SwapCallback` |
| `UsdcMetaVaultV4` | `REENTRANCY_GUARD_SLOT` | `0x84d3e1961fb157be90fb2df5b40812d9b7e2063db37a57f2d61f849d4b7d9a01` | Reentrancy + Oracle `isLocked()` |
| `UsdcMetaVaultV4` | `EXPECTED_SWAP_POOL_SLOT` | `0x84d3e1961fb157be90fb2df5b40812d9b7e2063db37a57f2d61f849d4b7d9a02` | Restricts `uniswapV3SwapCallback` |
| `CoreVaultV4` | `REENTRANCY_GUARD_SLOT` | `0x92a8e1961fb157be90fb2df5b40812d9b7e2063db37a57f2d61f849d4b7d9301` | Reentrancy + `notLockedView` + Oracle |
| `CoreVaultV4` | `EXPECTED_SWAP_POOL_SLOT` | `0x92a8e1961fb157be90fb2df5b40812d9b7e2063db37a57f2d61f849d4b7d9302` | Restricts `uniswapV3SwapCallback` |
| `FreevertSelfRepayController` | `REENTRANCY_SLOT` | `0x5f3c8e7a2b1d9f0c4a6e8d2b1f3a5c7e9d0b2a4f6c8e0a2d4b6f8a0c2e4d6a01` | Controller reentrancy guard |
| `FreevertSelfRepayController` | `CALLBACK_HASH_SLOT` | `0x5f3c8e7a2b1d9f0c4a6e8d2b1f3a5c7e9d0b2a4f6c8e0a2d4b6f8a0c2e4d6a02` | `keccak256(cbData)` flash auth |
| `FreevertSelfRepayController` | `LAST_ACTUAL_REPAID_SLOT` | `0x5f3c8e7a2b1d9f0c4a6e8d2b1f3a5c7e9d0b2a4f6c8e0a2d4b6f8a0c2e4d6a03` | Exact Morpho repaid assets handoff |

### 6.2 Zero-Custody Hardware KMS Keeper Architecture

All protocol maintenance functions (`pokeVolatility`, `rotate`, `rebalance`, `pokeDrift`, `compoundAero`, `repayFromYield`, `softPreLiquidate`) are **100% permissionless**. ZLP's reference keeper runs on GCP backed by a hardware **Google Cloud KMS `EC_SIGN_SECP256K1_SHA256`** key (zero exportable private keys, VM IAM ADC authentication) with a fail-closed client signing policy (`kmsSigner.ts`):
- **Chain & Value Lock:** Base Mainnet (`8453`) only, `type === 'eip1559'`, strictly `value === 0n` ETH.
- **Off-Chain Signing Disabled:** Hard-rejects `signMessage`, `signTypedData` (EIP-712), and `signAuthorization` (EIP-7702).
- **Static Allowlists & Gas Caps:** Only the 9 canonical ZLP v4 contracts, 16 exact 4-byte maintenance selectors, `maxFeePerGas <= 5 gwei`, and `gas <= 16,500,000`.

### 6.3 Explicit Risk Disclosures

ZLP is engineered to minimize preventable DeFi failure modes, not to eliminate market or smart-contract risk:
1. **Morpho Hard Liquidation Risk:** Self-Repaying Loans are **not** non-liquidatable. If collateral drops rapidly past `77%` or `86%` LLTV before Soft Pre-Liquidation executes, Morpho Blue enforces hard liquidation. Borrowers should maintain conservative LTV headroom (`openSelfRepayingLoan` caps initial LTV at `LLTV - 7%`).
2. **Borrow Interest During Bunker Regimes:** Auto-repayment pauses in the Idle Bunker (`netApr <= 0`), while Morpho AdaptiveCurveIRM borrow interest continues to accrue on open debt.
3. **Immutability Tradeoff:** Because there are `0` admin keys and `0` upgrade proxies, bugs cannot be hot-patched in-place; users should verify all deployed contract code directly on BaseScan before depositing.
4. **External Dependencies:** Core functionality depends on Base L2 Sequencer liveness, Chainlink USD feeds, Aerodrome Slipstream pools/gauges, and Morpho Blue singleton contracts.

---

## Appendix A — Verified Base Mainnet (`v4-zlp`) Registry

**Chain:** Base Mainnet (`8453`) · **Deploy Block:** `63,020,811` · **Oracle Haircut:** `100 bps` (`1.00%`)

### A.1 Meta-Vaults, Oracles & Self-Repay Controller

| Contract | Symbol / Role | Base Mainnet Address |
| :--- | :--- | :--- |
| **`EthBtcMetaVaultV4`** | `zlpETHBTC` (CL1/CL10 + 50/50 Bunker) | [`0x36662a82b9EB4217BD5E10e1899822b59Df4dA75`](https://basescan.org/address/0x36662a82b9EB4217BD5E10e1899822b59Df4dA75) |
| **`UsdcMetaVaultV4`** | `zlpUSDC` (4 USD pools + 100% USDC Shelter) | [`0x7AFB6443859Db39E42139657B30846089097016b`](https://basescan.org/address/0x7AFB6443859Db39E42139657B30846089097016b) |
| **`FreevertSelfRepayController`** | Morpho 0%-Flash Self-Repay & Pre-Liq | [`0x3f81DdE24c32631AF6b494DF0681C27A2EF615c6`](https://basescan.org/address/0x3f81DdE24c32631AF6b494DF0681C27A2EF615c6) |
| **`FreevertMetaOracle` (USDC)** | `zlpUSDC / USDC` (`1.0%` haircut) | [`0xc0fE2136f4C1059Fb936AFE947F92d085eeDFFa3`](https://basescan.org/address/0xc0fE2136f4C1059Fb936AFE947F92d085eeDFFa3) |
| **`FreevertMetaOracle` (EB/USDC)** | `zlpETHBTC / USDC` (`1.0%` haircut) | [`0x54308e529EA80c688c1355d92E8CDf059736eD8f`](https://basescan.org/address/0x54308e529EA80c688c1355d92E8CDf059736eD8f) |
| **`FreevertMetaOracle` (EB/WETH)** | `zlpETHBTC / WETH` (`1.0%` haircut) | [`0x7c1Fe3edf187b71b06E0e3718F8ebda5c32e6276`](https://basescan.org/address/0x7c1Fe3edf187b71b06E0e3718F8ebda5c32e6276) |

### A.2 CoreVaultV4 Execution Pools (6 Immutable Vaults)

| Symbol | Pair & Tick Spacing | Half-Width / Deadband / Mode | Base Mainnet Address |
| :--- | :--- | :--- | :--- |
| **`zlpCORE-EB-1`** | `WETH / cbBTC` CL1 | `±1.0%` (`100t`) · `25t` · Zero-Swap + 12h Drift | [`0xCa9381F7603A416CDe61440ef4b184e7d1f1c3cA`](https://basescan.org/address/0xCa9381F7603A416CDe61440ef4b184e7d1f1c3cA) |
| **`zlpCORE-EB-10`** | `WETH / cbBTC` CL10 | `±1.0%` (`100t`) · `25t` · Zero-Swap + 12h Drift | [`0x9EdD724e9B412ea6f522F4Dec8A93f9111763033`](https://basescan.org/address/0x9EdD724e9B412ea6f522F4Dec8A93f9111763033) |
| **`zlpCORE-EU-50`** | `WETH / USDC` CL50 | `±2.0%` (`200t`) · `50t` · Zero-Swap + 12h Drift | [`0xC02e2cF26E5E04C10A6CbA5aa5fB53a613294E99`](https://basescan.org/address/0xC02e2cF26E5E04C10A6CbA5aa5fB53a613294E99) |
| **`zlpCORE-EU-100`** | `WETH / USDC` CL100 | `±2.0%` (`200t`) · `50t` · 1-Tick Straddle + 12h Drift | [`0x81Af5b60616fD80023AE16234d7457d79bCbf470`](https://basescan.org/address/0x81Af5b60616fD80023AE16234d7457d79bCbf470) |
| **`zlpCORE-BU-50`** | `cbBTC / USDC` CL50 | `±2.0%` (`200t`) · `50t` · Zero-Swap + 12h Drift | [`0x3C048138eAA7BdA7DF130b424f831A1b7116D3CA`](https://basescan.org/address/0x3C048138eAA7BdA7DF130b424f831A1b7116D3CA) |
| **`zlpCORE-BU-100`** | `cbBTC / USDC` CL100 | `±2.0%` (`200t`) · `50t` · 1-Tick Straddle + 12h Drift | [`0x2599Cc223cF7e7Ef9D45Cce5a426e22B9f3e0CBe`](https://basescan.org/address/0x2599Cc223cF7e7Ef9D45Cce5a426e22B9f3e0CBe) |

### A.3 Canonical Morpho Blue Isolated Markets

- **Morpho Blue Singleton:** [`0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb`](https://basescan.org/address/0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb)
- **AdaptiveCurveIRM:** [`0x46415998764C29aB2a25CbeA6254146D50D22687`](https://basescan.org/address/0x46415998764C29aB2a25CbeA6254146D50D22687)

| Market | LLTV | Market ID (`bytes32`) |
| :--- | :--- | :--- |
| **`zlpUSDC / USDC`** | `77.0%` | `0xb0fb6f2124ed3c0ce94a698b1efaeffd01a27770965f279be0b85c2000717acf` |
| **`zlpETHBTC / USDC`** | `77.0%` | `0xaa96f4ba75d7d32c1edff7de7398ef73e4a13c08b05bac0b667d8a0ac4252311` |
| **`zlpETHBTC / WETH`** | `86.0%` | `0xd413fa51cd4c919e5029ad7be1d76e05c744bdc6dfc86f17dd6e58edd90d6099` |

### A.4 External Price Feeds & Base Infrastructure

| Dependency | Max Staleness | Base Mainnet Address |
| :--- | :--- | :--- |
| **Base L2 Sequencer Uptime Feed** | `+3,600s` grace | [`0xBCF85224fc0756B9Fa45aA7892530B47e10b6433`](https://basescan.org/address/0xBCF85224fc0756B9Fa45aA7892530B47e10b6433) |
| **Chainlink `ETH / USD`** | `4,500s` | [`0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70`](https://basescan.org/address/0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70) |
| **Chainlink `cbBTC / USD`** | `4,500s` | [`0x07DA0E54543a844a80ABE69c8A12F22B3aA59f9D`](https://basescan.org/address/0x07DA0E54543a844a80ABE69c8A12F22B3aA59f9D) |
| **Chainlink `USDC / USD`** | `90,000s` | [`0x7e860098F58bBFC8648a4311b374B1D669a2bc6B`](https://basescan.org/address/0x7e860098F58bBFC8648a4311b374B1D669a2bc6B) |
| **Chainlink `AERO / USD`** | `90,000s` | [`0x4EC5970fC728C5f65ba413992CD5fF6FD70fcfF0`](https://basescan.org/address/0x4EC5970fC728C5f65ba413992CD5fF6FD70fcfF0) |
| **Aerodrome `CLFactory` / `CLPoolTape`** | — | [`0x9CB220581b91b0C83223012FE69688b92aD07a76`](https://basescan.org/address/0x9CB220581b91b0C83223012FE69688b92aD07a76) / [`0x27D5EB73e7406675F6B0CbD037490ec3dba935a4`](https://basescan.org/address/0x27D5EB73e7406675F6B0CbD037490ec3dba935a4) |
