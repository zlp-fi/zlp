# ZLP (`zlp.fi`) — User Guide & Safety Playbook

Welcome to **ZLP (`zlp.fi`)** — immutable, `0%`-protocol-fee autonomous concentrated liquidity vaults and sovereign self-repaying loans on **Base Mainnet**.

> [!IMPORTANT]
> **Read Before Depositing:** ZLP contracts are **100% immutable with `0` admin keys**—nobody (including the creators) can pause withdrawals, flip a fee switch, or freeze your funds, and nobody can reverse user mistakes. Loans run on immutable Morpho Blue markets and **are not non-liquidatable**. Always understand your chosen LTV before borrowing.

---

## 1. Quick Start in 60 Seconds

### What You Need
1. A Base-compatible wallet (MetaMask, Rabby, Coinbase Wallet, Safe, etc.) connected to **Base Mainnet** (`Chain ID 8453`).
2. A tiny amount of **ETH on Base** for gas (typically fractions of a cent per transaction).
3. Deposit tokens: **`USDC`** (for `zlpUSDC`) or **`WETH` / `USDC`** (for `zlpETHBTC`).
4. Official URLs (bookmark both to stay safe from phishing clones):
   - **Primary App:** [https://zlp.fi](https://zlp.fi)
   - **Permanent Arweave Mirror:** [https://gateway.irys.xyz/CLP1V1qN2prQNhQYd4vxLBnsGeZ9TwxMU6hrmPeQCKxe/](https://gateway.irys.xyz/CLP1V1qN2prQNhQYd4vxLBnsGeZ9TwxMU6hrmPeQCKxe/)

### Which Vault Should You Pick?

| Feature | **`zlpUSDC` (USD Meta-Vault)** | **`zlpETHBTC` (ETH/BTC Meta-Vault)** |
| :--- | :--- | :--- |
| **Best For** | Dollar-denominated LPs wanting yield in calm markets and **cash safety in crashes** | Long-term ETH & BTC holders wanting to stack pair yield without exiting crypto |
| **Deposit / Withdraw** | Single-asset **`USDC`** | Single-asset **`WETH`** or **`USDC`** |
| **Active LP Pools** | Aerodrome `ETH/USDC` & `BTC/USDC` CL50/100 (`±2.0%`) | Aerodrome `WETH/cbBTC` CL1 & CL10 (`±1.0%`) |
| **Built-In Storm Bunker** | **`100% USDC` Cash Shelter** (`0%` crypto crash exposure) | **`50/50` Spot `WETH + cbBTC`** (`0%` LVR, keeps ETH+BTC exposure) |
| **Protocol Fee** | **`0%` forever** | **`0%` forever** |
| **Warmup Lockup** | **None** (deposit, borrow, or withdraw anytime) | **None** (deposit, borrow, or withdraw anytime) |

---

## 2. How Your Deposit Earns (and Shelters in Storms)

![Dual-Speed Regime Engine & Idle Bunker](assets/zlp-regime-bunker.jpg)

1. **You deposit and receive ERC-20 vault shares (`zlpUSDC` or `zlpETHBTC`).**
   Your share count stays constant while accrued Aerodrome swap fees and auto-compounded `AERO` emissions increase the underlying value per share over time.
2. **In calm regimes, ZLP automatically hunts the highest Net-of-LVR pool.**
   - Vaults automatically switch between staking for **`AERO` emissions** and staying unstaked for **surge swap fees** whenever swap fees pay more.
   - When price drifts out of range, `CoreVaultV4` trails using **oracle-anchored zero-swap single-sided positioning** to minimize swap fees and block MEV sandwiches.
3. **In volatility storms, ZLP shelters automatically into its Built-In Idle Bunker.**
   - If fast realized volatility spikes so estimated LVR exceeds pool APR (`APR < 1.0× LVR`), the vault pulls liquidity into native spot holdings inside the vault (with a 1-hour de-risk cooldown).
   - It waits patiently (`6h` for `zlpETHBTC`, `12h` for `zlpUSDC`) and only re-enters active LP once conditions recover cleanly (`APR >= 1.3× LVR` across both fast and slow volatility clocks).
   - **No third-party lending risk:** Bunker funds never sit in Aave or Compound—so withdrawals never get frozen by 100% lending utilization during market crashes.
4. **Why is there a 6-hour profit-vesting timer?**
   Newly compounded `AERO` rewards vest smoothly into share value over **6 hours**. You can **still withdraw your principal and vested gains at any moment**—the vesting window simply prevents MEV bots from depositing 1 block before a harvest and stealing existing LPs' rewards.

---

## 3. Opening a Self-Repaying Loan on Morpho Blue

![Self-Repaying Loans on Base](assets/zlp-self-repay.jpg)

Your `zlpUSDC` and `zlpETHBTC` shares can be used directly as collateral in three isolated **Morpho Blue** markets:

| Morpho Market | Collateral | Borrowed Asset | Max Liquidation LTV (LLTV) | Max Initial Borrow LTV (`LLTV − 7%`) | Risk Profile |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **`zlpUSDC / USDC`** | `zlpUSDC` | `USDC` | **`77.0%`** | **`70.0%`** | Stablecoin debt backed by USD-sheltering vault |
| **`zlpETHBTC / USDC`** | `zlpETHBTC` | `USDC` | **`77.0%`** | **`70.0%`** | USD debt backed by crypto (ETH+BTC drops raise LTV) |
| **`zlpETHBTC / WETH`** | `zlpETHBTC` | `WETH` | **`86.0%`** | **`79.0%`** | **Like-kind correlated market** (protected by 12h 80/20 drift cap) |

### Step-by-Step Setup
1. **Pick your market** on the **Self-Repay** tab at `https://zlp.fi`.
2. **One-time Morpho Authorization:** Sign the standard Morpho transaction `setAuthorization(SelfRepayController, true)`.
   - Your collateral and debt stay **directly in your own Morpho Blue position** (never pooled in a custodian).
   - You can revoke this authorization at any time with a single click—even if Chainlink or the Base Sequencer is paused.
3. **Choose a healthy starting LTV:**

| Borrowing Style | Suggested Starting LTV (`77%` Markets) | Suggested Starting LTV (`86%` WETH Market) | Best Used When |
| :--- | :--- | :--- | :--- |
| **Conservative** | **`35% – 45%`** | **`45% – 55%`** | Set-and-forget long-term self-repayment with deep crash cushion |
| **Balanced** | **`50% – 58%`** | **`60% – 68%`** | Active liquidity access paired with Soft Pre-Liquidation Shield ON |
| **High Utilization** | **`60% – 68%`** | **`70% – 76%`** | Experienced borrowers actively monitoring borrow APR & Pre-Liq triggers |

---

## 4. Auto-Repay Modes Explained in Plain English

| Mode | How It Works | When It Pauses | Best For |
| :--- | :--- | :--- | :--- |
| **`Principal-Protected`** *(Recommended Default)* | Records your starting collateral principal value (in loan-token terms). Only trims **net profit earned above that floor** to pay down your Morpho debt—your principal stays intact. | Pauses automatically whenever collateral value is at or below your principal floor, or pending profit is under `$5.00`. | Users who never want automation to touch their starting principal. |
| **`Turbo Yield Sweep`** | Steadily trims up to your chosen weekly budget (e.g., `1%–3%/wk`, capped at `5%/wk`) to accelerate debt paydown. | **Automatically pauses** whenever the vault is sheltering in the Idle Bunker or active `netApr <= 0` (unless you manually override it). | Users who want faster, predictable debt reduction during profitable calm regimes. |
| **`Disabled`** | No automated repayments run; your loan behaves like a standard manual Morpho Blue loan. | Always off. | Manual managers who prefer to repay on their own schedule. |

> [!TIP]
> **Remember Borrow Interest:** Morpho Blue borrow interest continues accruing on open debt even while auto-repayment is paused inside the Idle Bunker. Check your position periodically during extended bear markets so accrued interest doesn't creep toward your trigger LTV.

---

## 5. Arming the Soft Pre-Liquidation Shield

> [!CAUTION]
> **Honest Risk Reality:** Morpho Blue **always** enforces hard liquidation if your LTV reaches `77%` (or `86%` on `zlpETHBTC/WETH`). Hard liquidation carries a steep penalty. The **Soft Pre-Liquidation Shield** is an opt-in safety net designed to act *before* hard liquidation hits—not a guarantee against extreme instantaneous price gaps.

### Example Safe Configuration (on a `77%` LLTV Market)
- **Trigger LTV:** `70%` *(contract enforces `<= LLTV - 4%`, i.e., `<= 73%`)*
- **Target LTV:** `60%` *(contract enforces at least `3%` below Trigger)*
- **Caller Bonus:** `0.50%` *(small incentive—capped at `2.0%`—so keepers/searchers step in fast)*
- **Max Slippage:** `1.00%` *(range `0.50% – 3.00%`)*

**What happens if the market drops and your LTV crosses `70%`?**
1. Any keeper or searcher triggers `softPreLiquidate()`.
2. In a single atomic transaction using Morpho's **`0%`-fee flash loan**, the controller repays just enough debt and redeems just enough `zlp*` shares to pull your LTV cleanly back down to **`60%`**.
3. You avoid Morpho's harsh hard-liquidation penalty, keep your remaining position intact, and receive `100%` of any favorable slippage surplus straight back to your wallet.

---

## 6. Power Moves: Leveraged Loops & `$0`-Cash Flash-Close

### 1-Click Leveraged Yield Loop (`openLeveragedLoop`)
- Want amplified exposure to `zlpUSDC` or `zlpETHBTC` yield in a single transaction?
- You supply your starting `USDC` or `WETH`, pick your target borrow size (capped at `LLTV - 7%`), and ZLP borrows a **`0%`-fee Morpho flash loan**, mints the full combined vault shares, deposits them as collateral on Morpho, and draws the final loan to repay the flash loan atomically—zero manual looping!
- **Watch Your Carry Spread:** Leveraging only makes economic sense when **Net-of-LVR Vault APR > Morpho Borrow APR**. If borrow rates spike above vault yield, unwind cleanly with 1-Click Flash-Close.

### 1-Click `$0`-Cash Flash-Close (`flashCloseLoan`)
- Want to close your loan without bringing external `USDC` or `WETH` from another wallet?
- Click **Flash-Close** (full or partial): ZLP flashes the exact debt amount from Morpho (`0%` fee), pays off your loan, withdraws only the exact `zlp*` shares needed to settle the flash loan, and returns **all remaining collateral shares + any leftover `USDC`/`WETH` surplus** directly to your wallet in one transaction.

---

## 7. Quick Troubleshooting ("What If...?")

### *"Why is my Morpho collateral value ~1% lower than my vault balance?"*
That is the hardcoded **`1.00%` conservative safety haircut** inside `FreevertMetaOracle`. It protects Morpho lenders against unwind slippage and keeps the lending markets safe—it does **not** take 1% of your money (when you withdraw your shares, you receive 100% of their true underlying value).

### *"Why didn't Auto-Repay trigger today?"*
Check four normal built-in safeguards:
1. Your accrued repayable amount is below the **`$5.00` minimum** (prevents wasting gas on tiny trims).
2. Your chosen minimum repay interval (minimum `1h`) hasn't elapsed yet.
3. The vault is currently inside **Aerodrome's 70-block (~2.5 min) gauge lockup** right after a stake.
4. You're in **`Principal-Protected`** mode with no profit above your floor, or **`Turbo Sweep`** auto-paused because the vault is currently sheltering in the **Idle Bunker** (`netApr <= 0`).

### *"What if `zlp.fi` ever goes offline?"*
1. Open the permanent uncensorable mirror: [https://gateway.irys.xyz/CLP1V1qN2prQNhQYd4vxLBnsGeZ9TwxMU6hrmPeQCKxe/](https://gateway.irys.xyz/CLP1V1qN2prQNhQYd4vxLBnsGeZ9TwxMU6hrmPeQCKxe/)
2. Or interact directly with the immutable contracts on BaseScan (all exits and repayments are 100% permissionless):
   - **`zlpETHBTC`:** [`0x36662a82b9EB4217BD5E10e1899822b59Df4dA75`](https://basescan.org/address/0x36662a82b9EB4217BD5E10e1899822b59Df4dA75)
   - **`zlpUSDC`:** [`0x7AFB6443859Db39E42139657B30846089097016b`](https://basescan.org/address/0x7AFB6443859Db39E42139657B30846089097016b)
   - **`Self-Repay Controller`:** [`0x3f81DdE24c32631AF6b494DF0681C27A2EF615c6`](https://basescan.org/address/0x3f81DdE24c32631AF6b494DF0681C27A2EF615c6)
   - **`Morpho Blue (Base)`:** [`0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb`](https://basescan.org/address/0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb)

### *"What if the Base Sequencer pauses?"*
`FreevertMetaOracle` automatically fails closed during Base L2 Sequencer downtime (+1h recovery grace) so nobody can be liquidated on stale oracle prices. You can still disarm automation unconditionally via `configurePosition(DISABLED, 0)` at any time with zero oracle calls.
