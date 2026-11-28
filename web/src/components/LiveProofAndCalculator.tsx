import React, { useMemo, useState } from "react";
import { type Address, formatEther } from "viem";
import {
  ArrowRight,
  Calculator,
  Check,
  CheckCircle2,
  Copy,
  ExternalLink,
  LockOpen,
  ShieldCheck,
  Sparkles
} from "lucide-react";
import {
  type VaultSummaryData,
  formatApr,
  formatSignedUsd,
  formatToken,
  formatUsd,
  formatUsdNumber,
  shortAddr
} from "../utils/format";
import type {
  MetaVaultHistorySummary,
  MetaVaultSnapshotData
} from "../utils/metaVaultHistory";
import type { VaultHistorySummary } from "../utils/vaultHistory";

type CompetitorProfileKey = "revert" | "alm10" | "alm20";
type HorizonDays = 30 | 90 | 365;

interface CompetitorProfile {
  key: CompetitorProfileKey;
  label: string;
  shortTag: string;
  rebalanceFeeRate: number; // fraction of position value per rebalance
  compoundFeeRate: number; // fraction of earned yield
  summary: string;
}

const COMPETITOR_PROFILES: Record<CompetitorProfileKey, CompetitorProfile> = {
  revert: {
    key: "revert",
    label: "Revert-Style Bot",
    shortTag: "0.15% / rebalance + 2% compound",
    rebalanceFeeRate: 0.0015,
    compoundFeeRate: 0.02,
    summary: "0.15% of position assets per range move + 2% fee on auto-compounded yield"
  },
  alm10: {
    key: "alm10",
    label: "Standard ALM (10%)",
    shortTag: "10% performance fee",
    rebalanceFeeRate: 0,
    compoundFeeRate: 0.1,
    summary: "10% protocol performance fee deducted from generated LP & incentive yield"
  },
  alm20: {
    key: "alm20",
    label: "Managed ALM (20%)",
    shortTag: "20% performance fee",
    rebalanceFeeRate: 0,
    compoundFeeRate: 0.2,
    summary: "20% protocol performance fee deducted from generated LP & incentive yield"
  }
};

interface LiveProofAndCalculatorProps {
  metaSnap: MetaVaultSnapshotData | null;
  metaHistory: MetaVaultHistorySummary | null;
  vaults: VaultSummaryData[];
  historyByVault: Record<string, VaultHistorySummary>;
  latestBlock: bigint | null;
  metaDeployBlock: bigint;
  metaVaultAddress: Address;
  totalTvlUsdX18: bigint;
  weightedAprBps: bigint;
  userHodlDiffUsd: number | null;
  standalone?: boolean;
  onJumpToVaults?: () => void;
}

export const LiveProofAndCalculator: React.FC<LiveProofAndCalculatorProps> = ({
  metaSnap,
  metaHistory,
  vaults,
  historyByVault,
  latestBlock,
  metaDeployBlock,
  metaVaultAddress,
  totalTvlUsdX18,
  weightedAprBps,
  userHodlDiffUsd,
  standalone = false,
  onJumpToVaults
}) => {
  const [profileKey, setProfileKey] = useState<CompetitorProfileKey>("revert");
  const [depositUsd, setDepositUsd] = useState<number>(50_000);
  const [grossAprPct, setGrossAprPct] = useState<number>(55);
  const [rebalancesPerMonth, setRebalancesPerMonth] = useState<number>(15);
  const [horizonDays, setHorizonDays] = useState<HorizonDays>(365);
  const [copiedSnapshot, setCopiedSnapshot] = useState(false);

  const profile = COMPETITOR_PROFILES[profileKey];

  // Live Base Mainnet Proof Telemetry (100% on-chain, zero off-chain mocks)
  const liveProof = useMemo(() => {
    const metaTvlNum = metaSnap ? Number(formatEther(metaSnap.tvlUsdX18)) : 0;
    const totalTvlNum = Number(formatEther(totalTvlUsdX18));
    const sharePx =
      metaSnap && metaSnap.sharePriceUsdcX18 > 0n
        ? Number(formatEther(metaSnap.sharePriceUsdcX18))
        : 1;
    const shareReturnPct = (sharePx - 1) * 100;

    // Base Flashblocks (~0.2s/block = 432,000 blocks/day)
    const blocksLive =
      latestBlock && latestBlock > metaDeployBlock
        ? Number(latestBlock - metaDeployBlock)
        : 0;
    const daysLive = blocksLive / 432_000;
    const milestonePct = Math.min(100, Math.max(2, (daysLive / 30) * 100));

    let totalRebalances = 0;
    let totalHarvests = 0;
    let directAeroCompounded = 0n;
    for (const h of Object.values(historyByVault)) {
      totalRebalances += h.totalRebalances;
      totalHarvests += h.totalHarvests;
      directAeroCompounded += h.totalAeroCompounded;
    }

    const totalRotations = metaSnap?.totalRotations ?? 0;
    const totalAeroCompounded =
      (metaSnap?.cumulativeAeroCompounded ?? 0n) + directAeroCompounded;
    const activeAprPct = metaSnap
      ? Number(metaSnap.currentLiveAprBps) / 100
      : Number(weightedAprBps) / 100;

    const metaEventsCount = metaHistory?.activities.length ?? 0;

    return {
      metaTvlNum,
      totalTvlNum,
      sharePx,
      shareReturnPct,
      daysLive,
      milestonePct,
      totalRotations,
      totalRebalances,
      totalHarvests,
      totalAeroCompounded,
      activeAprPct,
      metaEventsCount
    };
  }, [metaSnap, metaHistory, historyByVault, latestBlock, metaDeployBlock, totalTvlUsdX18, weightedAprBps]);

  // Exact Fee-Savings Calculation (conservative geometric drag for per-rebalance fees)
  const calc = useMemo(() => {
    const years = horizonDays / 365;
    const months = horizonDays / 30;
    const grossYieldUsd = depositUsd * (grossAprPct / 100) * years;

    const rebalanceCount = profile.rebalanceFeeRate > 0 ? rebalancesPerMonth * months : 0;
    // Geometric principal preservation avoids overstating fee drag vs naive linear sums
    const rebalanceFeeUsd =
      profile.rebalanceFeeRate > 0
        ? depositUsd * (1 - Math.pow(1 - profile.rebalanceFeeRate, rebalanceCount))
        : 0;
    const compoundFeeUsd = grossYieldUsd * profile.compoundFeeRate;
    const competitorTotalFeesUsd = rebalanceFeeUsd + compoundFeeUsd;

    const freevertNetYieldUsd = grossYieldUsd;
    const competitorNetYieldUsd = grossYieldUsd - competitorTotalFeesUsd;
    const extraAprPct =
      depositUsd > 0 && years > 0
        ? (competitorTotalFeesUsd / depositUsd / years) * 100
        : 0;
    const feeShareOfYieldPct =
      grossYieldUsd > 0
        ? Math.min(100, (competitorTotalFeesUsd / grossYieldUsd) * 100)
        : 0;

    const competitorKeptBarPct =
      grossYieldUsd > 0
        ? Math.max(0, Math.min(100, (competitorNetYieldUsd / grossYieldUsd) * 100))
        : 0;

    return {
      rebalanceCount: Math.round(rebalanceCount),
      grossYieldUsd,
      rebalanceFeeUsd,
      compoundFeeUsd,
      competitorTotalFeesUsd,
      freevertNetYieldUsd,
      competitorNetYieldUsd,
      extraAprPct,
      feeShareOfYieldPct,
      competitorKeptBarPct
    };
  }, [depositUsd, grossAprPct, rebalancesPerMonth, horizonDays, profile]);

  const handleCopySnapshot = async () => {
    const horizonLabel =
      horizonDays === 30 ? "30d" : horizonDays === 90 ? "90d" : "1y";
    const lines = [
      `zlp.fi (Base · 0% Fee Automated Liquidity) — Live On-Chain Proof`,
      `• Live Protocol TVL: ${formatUsd(totalTvlUsdX18)} | Auto-Pilot Meta-Vault NAV: $${liveProof.sharePx.toFixed(4)} (${liveProof.shareReturnPct >= 0 ? "+" : ""}${liveProof.shareReturnPct.toFixed(2)}%)`,
      `• On-Chain Automation: ${liveProof.totalRotations} pool rotations · ${liveProof.totalRebalances} range re-centerings · ${formatToken(liveProof.totalAeroCompounded, 18, 2)} $AERO self-compounded`,
      `• Protocol Fees Paid: $0.00 (0.00% immutable contracts)`,
      `• ${horizonLabel} Savings on ${formatUsdNumber(depositUsd)} @ ${grossAprPct}% APR vs ${profile.label} (${profile.shortTag}): +${formatUsdNumber(calc.competitorTotalFeesUsd)} kept (+${calc.extraAprPct.toFixed(2)}% APR)`,
      `• Verify on BaseScan: https://basescan.org/address/${metaVaultAddress}`
    ];
    try {
      await navigator.clipboard.writeText(lines.join("\n"));
      setCopiedSnapshot(true);
      setTimeout(() => setCopiedSnapshot(false), 2200);
    } catch {
      // Clipboard API unavailable in restricted context
    }
  };

  return (
    <section
      id="fee-savings"
      className={`${standalone ? "mt-6" : "mt-8"} grid gap-6 lg:grid-cols-12`}
    >
      {/* LEFT 5 COLS: LIVE ON-CHAIN VAULT PROOF CARD (Deep Base Sapphire Anchor) */}
      <div className="flex flex-col justify-between overflow-hidden rounded-3xl border border-cobalt-900/80 bg-gradient-to-br from-[#081433] via-[#0B1D4A] to-[#0A173B] p-6 text-white shadow-xl shadow-cobalt-950/20 lg:col-span-5">
        <div>
          <div className="flex flex-wrap items-center justify-between gap-2">
            <span className="inline-flex items-center gap-1.5 rounded-full border border-cobalt-400/35 bg-cobalt-500/20 px-3 py-1 text-[11px] font-bold tracking-wide text-cobalt-100">
              <span className="h-2 w-2 animate-pulse rounded-full bg-amber-400" />
              LIVE ON-CHAIN PROOF · BASE
            </span>
            <a
              href={`https://basescan.org/address/${metaVaultAddress}`}
              target="_blank"
              rel="noopener noreferrer"
              className="inline-flex items-center gap-1 font-mono text-[11px] text-cobalt-200 hover:text-white"
            >
              {shortAddr(metaVaultAddress)} <ExternalLink className="h-3 w-3" />
            </a>
          </div>

          <h2 className="mt-4 text-xl font-extrabold tracking-tight text-white sm:text-2xl">
            Real Capital. Verified Immutable.{" "}
            <span className="text-amber-300">$0.00 in Fees.</span>
          </h2>
          <p className="mt-1.5 text-xs leading-relaxed text-slate-300">
            Every figure below is read directly from Base Mainnet RPCs with zero off-chain
            database or backtest cherry-picking. Underlying contracts (
            <code className="font-mono text-sky-200">AeroALM</code> /{" "}
            <code className="font-mono text-sky-200">almMETA-USDC</code>) have no admin keys
            and no fee switch.
          </p>

          {/* 30-Day Stealth-to-Public Track Record Bar */}
          <div className="mt-5 rounded-2xl border border-white/10 bg-white/[0.05] p-3.5">
            <div className="flex items-center justify-between text-xs">
              <span className="font-semibold text-slate-200">
                30-Day On-Chain Track Record
              </span>
              <span className="font-mono font-bold text-amber-300 tabular-nums">
                {liveProof.daysLive > 0
                  ? `Day ${Math.min(30, liveProof.daysLive).toFixed(1)} / 30`
                  : "Syncing Base…"}
              </span>
            </div>
            <div className="mt-2 h-2 w-full overflow-hidden rounded-full bg-white/10">
              <div
                style={{ width: `${liveProof.milestonePct}%` }}
                className="h-full rounded-full bg-gradient-to-r from-[#0052FF] via-sky-400 to-amber-400 transition-all duration-500"
              />
            </div>
            <div className="mt-1.5 flex items-center justify-between text-[11px] text-slate-400">
              <span>Genesis Block #{metaDeployBlock.toString()}</span>
              <span>
                {liveProof.daysLive >= 30
                  ? "30-Day Milestone Proven"
                  : `${vaults.length} Live Vaults Tracked`}
              </span>
            </div>
          </div>

          {/* 4 Live On-Chain Proof Metrics */}
          <div className="mt-4 grid grid-cols-2 gap-3">
            <div className="rounded-2xl border border-white/10 bg-white/[0.04] p-3.5">
              <div className="text-[10px] font-semibold uppercase tracking-wider text-slate-400">
                Live Protocol TVL
              </div>
              <div className="mt-1 text-xl font-extrabold text-white tabular-nums">
                {formatUsd(totalTvlUsdX18, true)}
              </div>
              <div className="mt-0.5 text-[11px] text-sky-300 tabular-nums">
                Meta-Vault: {formatUsd(metaSnap?.tvlUsdX18 ?? 0n, true)}
              </div>
            </div>

            <div className="rounded-2xl border border-white/10 bg-white/[0.04] p-3.5">
              <div className="text-[10px] font-semibold uppercase tracking-wider text-slate-400">
                Meta-Vault Share NAV
              </div>
              <div className="mt-1 text-xl font-extrabold text-white tabular-nums">
                ${liveProof.sharePx.toFixed(4)}
              </div>
              <div
                className={`mt-0.5 font-mono text-[11px] font-semibold tabular-nums ${
                  liveProof.shareReturnPct >= -0.005 ? "text-amber-300" : "text-rose-300"
                }`}
              >
                {liveProof.shareReturnPct >= 0 ? "+" : ""}
                {liveProof.shareReturnPct.toFixed(2)}% vs $1.0000
              </div>
            </div>

            <div className="rounded-2xl border border-white/10 bg-white/[0.04] p-3.5">
              <div className="text-[10px] font-semibold uppercase tracking-wider text-slate-400">
                Autonomous Activity
              </div>
              <div className="mt-1 text-lg font-extrabold text-white tabular-nums">
                {liveProof.totalRotations}{" "}
                <span className="text-xs font-medium text-slate-300">rotations</span>
              </div>
              <div className="mt-0.5 text-[11px] text-sky-300 tabular-nums">
                +{formatToken(liveProof.totalAeroCompounded, 18, 2)} $AERO compounded
              </div>
            </div>

            <div className="rounded-2xl border border-amber-400/25 bg-amber-400/10 p-3.5">
              <div className="text-[10px] font-semibold uppercase tracking-wider text-amber-200">
                Protocol Fees Charged
              </div>
              <div className="mt-1 text-xl font-extrabold text-amber-300 tabular-nums">
                $0.00
              </div>
              <div className="mt-0.5 text-[11px] text-amber-100/80">
                0.00% immutable forever
              </div>
            </div>
          </div>

          {userHodlDiffUsd !== null && (
            <div className="mt-3 flex items-center justify-between rounded-xl border border-sky-400/30 bg-sky-500/15 px-3.5 py-2.5 text-xs">
              <span className="text-sky-100">Connected Wallet Edge vs. 50/50 HODL</span>
              <span className="font-mono font-bold text-amber-300 tabular-nums">
                {formatSignedUsd(userHodlDiffUsd)}
              </span>
            </div>
          )}
        </div>

        {/* Bottom Verification Actions */}
        <div className="mt-5 space-y-2.5 border-t border-white/10 pt-4">
          <div className="flex flex-wrap items-center gap-3 text-[11px] text-slate-300">
            <span className="inline-flex items-center gap-1">
              <ShieldCheck className="h-3.5 w-3.5 text-sky-400" />
              Verified BaseScan Source
            </span>
            <span className="inline-flex items-center gap-1">
              <LockOpen className="h-3.5 w-3.5 text-amber-300" />
              Emergency Raw Exit Always Open
            </span>
          </div>

          <div className="flex flex-wrap items-center gap-2 pt-1">
            <button
              type="button"
              onClick={handleCopySnapshot}
              className="inline-flex flex-1 items-center justify-center gap-1.5 rounded-xl border border-white/15 bg-white/10 px-3.5 py-2 text-xs font-semibold text-white transition hover:bg-white/20"
            >
              {copiedSnapshot ? (
                <>
                  <Check className="h-3.5 w-3.5 text-amber-300" />
                  Copied Live Proof Summary!
                </>
              ) : (
                <>
                  <Copy className="h-3.5 w-3.5" />
                  Copy Shareable Proof Snapshot
                </>
              )}
            </button>
            {standalone && onJumpToVaults && (
              <button
                type="button"
                onClick={onJumpToVaults}
                className="inline-flex items-center gap-1.5 rounded-xl bg-[#0052FF] px-4 py-2 text-xs font-bold text-white shadow hover:bg-[#003ECC]"
              >
                Open Vaults <ArrowRight className="h-3.5 w-3.5" />
              </button>
            )}
          </div>
        </div>
      </div>

      {/* RIGHT 7 COLS: INTERACTIVE 0% FEE-SAVINGS CALCULATOR (Crisp Porcelain White Card) */}
      <div className="flex flex-col justify-between rounded-3xl border border-slate-200/90 bg-white p-6 shadow-card lg:col-span-7">
        <div>
          {/* Calculator Header */}
          <div className="flex flex-wrap items-start justify-between gap-3">
            <div>
              <div className="inline-flex items-center gap-1.5 rounded-full border border-cobalt-200 bg-cobalt-50 px-2.5 py-0.5 text-[11px] font-bold text-cobalt-700">
                <Calculator className="h-3.5 w-3.5" />
                0% FEE-SAVINGS CALCULATOR
              </div>
              <h2 className="mt-2 text-xl font-extrabold tracking-tight text-slate-950 sm:text-2xl">
                Stop Leaking Yield to Rebalance &amp; Compound Fees
              </h2>
            </div>

            {/* Horizon Pills */}
            <div className="inline-flex rounded-xl border border-slate-200 bg-slate-100/90 p-1 text-xs font-semibold">
              {([30, 90, 365] as HorizonDays[]).map((d) => (
                <button
                  key={d}
                  type="button"
                  onClick={() => setHorizonDays(d)}
                  className={`rounded-lg px-2.5 py-1 transition ${
                    horizonDays === d
                      ? "bg-white text-cobalt-700 shadow-sm"
                      : "text-slate-600 hover:text-slate-950"
                  }`}
                >
                  {d === 365 ? "1 Year" : `${d} Days`}
                </button>
              ))}
            </div>
          </div>

          {/* Competitor Benchmark Selector */}
          <div className="mt-4 grid gap-2 sm:grid-cols-3">
            {(Object.values(COMPETITOR_PROFILES) as CompetitorProfile[]).map((p) => {
              const active = p.key === profileKey;
              return (
                <button
                  key={p.key}
                  type="button"
                  onClick={() => setProfileKey(p.key)}
                  className={`rounded-xl border p-2.5 text-left transition ${
                    active
                      ? "border-cobalt-600 bg-cobalt-50/75 shadow-sm"
                      : "border-slate-200 bg-slate-50/60 hover:border-slate-300 hover:bg-white"
                  }`}
                >
                  <div
                    className={`text-xs font-bold ${
                      active ? "text-cobalt-800" : "text-slate-800"
                    }`}
                  >
                    {p.label}
                  </div>
                  <div className="mt-0.5 text-[11px] font-medium text-slate-500">
                    {p.shortTag}
                  </div>
                </button>
              );
            })}
          </div>

          {/* Interactive Sliders */}
          <div className="mt-5 grid gap-4 sm:grid-cols-2">
            {/* Deposit Size */}
            <div className="rounded-2xl border border-slate-200/80 bg-slate-50/70 p-3.5">
              <div className="flex items-center justify-between text-xs">
                <span className="font-semibold text-slate-600">LP Position Size</span>
                <span className="text-base font-extrabold text-slate-950 tabular-nums">
                  {formatUsdNumber(depositUsd)}
                </span>
              </div>
              <input
                type="range"
                min={5_000}
                max={500_000}
                step={5_000}
                value={Math.min(500_000, depositUsd)}
                onChange={(e) => setDepositUsd(Number(e.target.value))}
                className="fv-slider mt-3 w-full"
              />
              <div className="mt-2.5 flex flex-wrap gap-1.5">
                {[10_000, 50_000, 100_000, 250_000].map((amt) => (
                  <button
                    key={amt}
                    type="button"
                    onClick={() => setDepositUsd(amt)}
                    className={`rounded-lg border px-2 py-0.5 text-[11px] font-semibold transition ${
                      depositUsd === amt
                        ? "border-cobalt-600 bg-cobalt-600 text-white"
                        : "border-slate-200 bg-white text-slate-600 hover:border-cobalt-300 hover:text-cobalt-700"
                    }`}
                  >
                    ${amt / 1000}k
                  </button>
                ))}
                {liveProof.metaTvlNum >= 1_000 && (
                  <button
                    type="button"
                    onClick={() => setDepositUsd(Math.round(liveProof.metaTvlNum / 100) * 100)}
                    className="rounded-lg border border-amber-300 bg-amber-50 px-2 py-0.5 text-[11px] font-semibold text-amber-800 hover:bg-amber-100"
                  >
                    Live Vault ({formatUsdNumber(liveProof.metaTvlNum, true)})
                  </button>
                )}
              </div>
            </div>

            {/* Gross APR */}
            <div className="rounded-2xl border border-slate-200/80 bg-slate-50/70 p-3.5">
              <div className="flex items-center justify-between text-xs">
                <span className="font-semibold text-slate-600">Expected Gross APR</span>
                <span className="text-base font-extrabold text-cobalt-700 tabular-nums">
                  {grossAprPct}%
                </span>
              </div>
              <input
                type="range"
                min={5}
                max={150}
                step={5}
                value={grossAprPct}
                onChange={(e) => setGrossAprPct(Number(e.target.value))}
                className="fv-slider mt-3 w-full"
              />
              <div className="mt-2.5 flex flex-wrap items-center justify-between gap-1.5">
                <div className="flex gap-1.5">
                  {[25, 50, 80, 120].map((apr) => (
                    <button
                      key={apr}
                      type="button"
                      onClick={() => setGrossAprPct(apr)}
                      className={`rounded-lg border px-2 py-0.5 text-[11px] font-semibold transition ${
                        grossAprPct === apr
                          ? "border-cobalt-600 bg-cobalt-600 text-white"
                          : "border-slate-200 bg-white text-slate-600 hover:border-cobalt-300 hover:text-cobalt-700"
                      }`}
                    >
                      {apr}%
                    </button>
                  ))}
                </div>
                {liveProof.activeAprPct > 1 && (
                  <button
                    type="button"
                    onClick={() =>
                      setGrossAprPct(Math.max(5, Math.min(150, Math.round(liveProof.activeAprPct))))
                    }
                    className="rounded-lg border border-cobalt-200 bg-cobalt-50 px-2 py-0.5 text-[11px] font-semibold text-cobalt-700 hover:bg-cobalt-100"
                  >
                    Use Live ({formatApr(metaSnap?.currentLiveAprBps ?? weightedAprBps)})
                  </button>
                )}
              </div>
            </div>
          </div>

          {/* Rebalance Frequency Slider (active for Revert-style per-rebalance fee model) */}
          {profile.rebalanceFeeRate > 0 && (
            <div className="mt-3 rounded-2xl border border-slate-200/80 bg-slate-50/70 p-3.5">
              <div className="flex flex-wrap items-center justify-between gap-2 text-xs">
                <span className="font-semibold text-slate-600">
                  Tight-Band Rebalances / Range Moves per Month
                </span>
                <span className="font-bold text-slate-950 tabular-nums">
                  {rebalancesPerMonth}/mo{" "}
                  <span className="font-normal text-slate-500">
                    ({calc.rebalanceCount} moves in{" "}
                    {horizonDays === 365 ? "1 yr" : `${horizonDays}d`})
                  </span>
                </span>
              </div>
              <input
                type="range"
                min={2}
                max={60}
                step={1}
                value={rebalancesPerMonth}
                onChange={(e) => setRebalancesPerMonth(Number(e.target.value))}
                className="fv-slider mt-2.5 w-full"
              />
              <div className="mt-1.5 flex justify-between text-[10px] font-medium text-slate-500">
                <span>Wide band (2–6/mo)</span>
                <span>Active ±3% ETH/USDC (12–20/mo)</span>
                <span>Ultra-tight volatile (30–60/mo)</span>
              </div>
            </div>
          )}

          {/* Hero Savings Banner */}
          <div className="mt-5 grid gap-3 sm:grid-cols-12">
            <div className="rounded-2xl border border-amber-300/80 bg-gradient-to-br from-amber-50 via-amber-50/60 to-white p-4 sm:col-span-7">
              <div className="flex items-center gap-1.5 text-[11px] font-bold uppercase tracking-wider text-amber-800">
                <Sparkles className="h-3.5 w-3.5 text-amber-600" />
                Total Fees Saved with zlp.fi (
                {horizonDays === 365 ? "1 Year" : `${horizonDays} Days`})
              </div>
              <div className="mt-1 flex flex-wrap items-baseline gap-2.5">
                <span className="text-3xl font-extrabold tracking-tight text-slate-950 tabular-nums">
                  +{formatUsdNumber(calc.competitorTotalFeesUsd)}
                </span>
                <span className="rounded-full bg-amber-500/15 px-2.5 py-0.5 text-xs font-bold text-amber-800 tabular-nums">
                  +{calc.extraAprPct.toFixed(2)}% Extra Net APR
                </span>
              </div>
              <p className="mt-1.5 text-[11px] text-slate-600">
                {profile.label} drains{" "}
                <strong className="text-slate-900">
                  {calc.feeShareOfYieldPct.toFixed(1)}%
                </strong>{" "}
                of your gross yield ({formatUsdNumber(calc.rebalanceFeeUsd)} rebalance +{" "}
                {formatUsdNumber(calc.compoundFeeUsd)} compound/perf).
              </p>
            </div>

            <div className="flex flex-col justify-between rounded-2xl border border-cobalt-200 bg-cobalt-50/60 p-4 sm:col-span-5">
              <div className="space-y-2 text-xs">
                <div className="flex items-center justify-between">
                  <span className="font-semibold text-cobalt-900">zlp.fi (0%)</span>
                  <span className="font-bold text-cobalt-700 tabular-nums">
                    {formatUsdNumber(calc.freevertNetYieldUsd)}
                  </span>
                </div>
                <div className="h-2.5 w-full overflow-hidden rounded-full bg-cobalt-200/70">
                  <div className="h-full w-full rounded-full bg-[#0052FF]" />
                </div>

                <div className="flex items-center justify-between pt-1">
                  <span className="font-medium text-slate-600">{profile.label}</span>
                  <span
                    className={`font-bold tabular-nums ${
                      calc.competitorNetYieldUsd >= 0 ? "text-slate-800" : "text-rose-600"
                    }`}
                  >
                    {formatUsdNumber(calc.competitorNetYieldUsd)}
                  </span>
                </div>
                <div className="flex h-2.5 w-full overflow-hidden rounded-full bg-rose-200/70">
                  <div
                    style={{ width: `${calc.competitorKeptBarPct}%` }}
                    className="h-full rounded-l-full bg-slate-500 transition-all duration-300"
                  />
                </div>
              </div>
              <div className="mt-2 flex items-center justify-between text-[10px] font-semibold text-slate-500">
                <span>Blue/Slate: Net Kept</span>
                <span className="text-rose-600">Rose: Lost to Fees</span>
              </div>
            </div>
          </div>
        </div>

        {/* Itemized Mini-Table + Honest Disclosure */}
        <div className="mt-4 border-t border-slate-100 pt-3.5">
          <div className="grid grid-cols-3 gap-2 text-center text-[11px]">
            <div className="rounded-xl border border-slate-100 bg-slate-50/80 px-2 py-2">
              <div className="text-slate-500">Range Move Fee</div>
              <div className="mt-0.5 font-bold text-cobalt-700">
                0%{" "}
                <span className="font-normal text-slate-400">
                  vs {profile.rebalanceFeeRate > 0 ? "0.15%" : "0%"}
                </span>
              </div>
            </div>
            <div className="rounded-xl border border-slate-100 bg-slate-50/80 px-2 py-2">
              <div className="text-slate-500">Self-Compound Fee</div>
              <div className="mt-0.5 font-bold text-cobalt-700">
                0%{" "}
                <span className="font-normal text-slate-400">
                  vs {(profile.compoundFeeRate * 100).toFixed(0)}%
                </span>
              </div>
            </div>
            <div className="rounded-xl border border-slate-100 bg-slate-50/80 px-2 py-2">
              <div className="text-slate-500">Admin / Upgrade Keys</div>
              <div className="mt-0.5 inline-flex items-center gap-1 font-bold text-teal-700">
                <CheckCircle2 className="h-3 w-3" /> None (Immutable)
              </div>
            </div>
          </div>

          <p className="mt-3 text-[11px] leading-relaxed text-slate-400">
            {profile.summary}. Illustrative model excluding Base gas and DEX swap fees; uses
            exact geometric drag for per-rebalance fees. zlp.fi is an independent,
            open-source 0%-fee protocol unaffiliated with Revert Finance.
          </p>
        </div>
      </div>
    </section>
  );
};
