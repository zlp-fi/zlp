import React, { useState } from "react";
import {
  Activity,
  ArrowDownRight,
  ChevronRight,
  LockOpen,
  PieChart,
  Radar,
  ShieldCheck,
  Sparkles,
  Zap
} from "lucide-react";

import type { ProtocolRelease } from "../config/network";
import { formatApr, formatSignedApr, formatSignedUsd, formatUsd } from "../utils/format";
import type { EthBtcSnapshotData, MetaVaultSnapshotData } from "../utils/metaVaultHistory";

interface CommandDeckHeroProps {
  release: ProtocolRelease;
  metaSnap: MetaVaultSnapshotData | null;
  ethBtcSnap: EthBtcSnapshotData | null;
  totalTvlUsdX18: bigint;
  weightedNetOfLvrAprBps: bigint;
  avgAprBps: bigint;
  totalUserUsdX18: bigint;
  totalUserHodlDiffUsd: number | null;
  hasActivePositionView: boolean;
  isConnected: boolean;
  watchedAddress: string | null;
  onJumpToUsdc: () => void;
  onJumpToEthBtc: () => void;
  onJumpToLab: () => void;
  onOpenLoans: () => void;
  onOpenPortfolio: () => void;
  onOpenCalculator: () => void;
  onClearWatch: () => void;
}

const USDC_SLOTS = [
  "ETH / USDC CL50 ±2%",
  "ETH / USDC CL100 ±2%",
  "BTC / USDC CL50 ±2%",
  "BTC / USDC CL100 ±2%",
  "100% Native USDC Shelter"
];

const ETHBTC_SLOTS = [
  "ETH / BTC CL1 ±1%",
  "ETH / BTC CL10 ±1%",
  "50/50 Spot ETH+BTC Bunker"
];

function varBpsToSigmaPct(v?: bigint): number {
  if (!v || v <= 0n) return 0;
  return Math.sqrt(Number(v) / 10_000) * 100;
}

/**
 * Computes how close a sheltered vault's best pool currently is to clearing the 1.30x re-entry hurdle.
 * Returns { bestGrossPct, bestLvrPct, bestNetPct, ratio, progressPct }.
 */
function computeReentryTelemetry(
  grossArr: readonly bigint[] | undefined,
  lvrArr: readonly bigint[] | undefined,
  netArr: readonly bigint[] | undefined,
  poolCount: number
) {
  if (!grossArr || !lvrArr || !netArr) {
    return { bestGrossPct: 0, bestLvrPct: 0, bestNetPct: 0, ratio: 0, progressPct: 0 };
  }
  let bestIdx = 0;
  let bestRatio = -1;
  for (let i = 0; i < poolCount; i++) {
    const g = Number(grossArr[i] ?? 0n);
    const l = Math.max(1, Number(lvrArr[i] ?? 1n));
    const r = g / l;
    if (r > bestRatio) {
      bestRatio = r;
      bestIdx = i;
    }
  }
  const bestGrossPct = Number(grossArr[bestIdx] ?? 0n) / 100;
  const bestLvrPct = Number(lvrArr[bestIdx] ?? 0n) / 100;
  const bestNetPct = Number(netArr[bestIdx] ?? 0n) / 100;
  const ratio = Math.max(0, bestRatio);
  const progressPct = Math.min(100, Math.max(6, (ratio / 1.3) * 100));
  return { bestGrossPct, bestLvrPct, bestNetPct, ratio, progressPct };
}

export const CommandDeckHero: React.FC<CommandDeckHeroProps> = ({
  release,
  metaSnap,
  ethBtcSnap,
  totalTvlUsdX18,
  weightedNetOfLvrAprBps,
  avgAprBps,
  totalUserUsdX18,
  totalUserHodlDiffUsd,
  hasActivePositionView,
  isConnected,
  watchedAddress,
  onJumpToUsdc,
  onJumpToEthBtc,
  onJumpToLab,
  onOpenLoans,
  onOpenPortfolio,
  onOpenCalculator,
  onClearWatch
}) => {
  const [activePillar, setActivePillar] = useState<number>(0);

  const isV4 = release === "v4";
  const usdcInShelter = isV4 && metaSnap?.activeIndex === 4;
  const ebInShelter = isV4 && ethBtcSnap?.activeIndex === 2;

  const usdcNetPct = metaSnap ? Number(metaSnap.currentNetAprBps ?? 0n) / 100 : null;
  const usdcGrossPct = metaSnap ? Number(metaSnap.currentLiveAprBps ?? 0n) / 100 : null;
  const ebNetPct = ethBtcSnap ? Number(ethBtcSnap.currentNetAprBps ?? 0n) / 100 : null;
  const ebGrossPct = ethBtcSnap ? Number(ethBtcSnap.currentLiveAprBps ?? 0n) / 100 : null;

  const usdcReentry = computeReentryTelemetry(
    metaSnap?.candidateVaultsAprBps,
    metaSnap?.candidateVaultsLvrBps,
    metaSnap?.candidateVaultsNetAprBps,
    4
  );
  const ebReentry = computeReentryTelemetry(
    ethBtcSnap?.candidateVaultsAprBps,
    ethBtcSnap?.candidateVaultsLvrBps,
    ethBtcSnap?.candidateVaultsNetAprBps,
    2
  );

  const usdcVolLabel =
    metaSnap && metaSnap.btcFastVarBps
      ? `BTC ${varBpsToSigmaPct(metaSnap.btcFastVarBps).toFixed(0)}% · ETH ${varBpsToSigmaPct(
          metaSnap.ethFastVarBps
        ).toFixed(0)}%`
      : "Live Dual-EWMA";

  const ebVolLabel =
    ethBtcSnap && ethBtcSnap.ethBtcFastVarBps
      ? `ETH/BTC ${varBpsToSigmaPct(ethBtcSnap.ethBtcFastVarBps).toFixed(1)}% fast / ${varBpsToSigmaPct(
          ethBtcSnap.ethBtcSlowVarBps
        ).toFixed(1)}% slow`
      : "Live Dual-EWMA";

  const pillars = [
    {
      title: "0.00% Fees Forever",
      badge: "Hardcoded Zero",
      tone: "emerald",
      short: "Keep 100% of swap fees & $AERO — zero 20% performance cut, zero 0.15% rebalance fee.",
      detail:
        "No admin key, no proxy, and no fee switch exists anywhere in the bytecode. Every dollar of yield stays inside your LP share."
    },
    {
      title: "Sniper LP + Auto Storm Shelter",
      badge: "Zero Ping-Pong",
      tone: "blue",
      short: "Farms tight ±1%–2% zero-swap LP only when APR > LVR; auto-shelters when storms hit.",
      detail:
        "Instead of bleeding LVR 24/7 like static ALMs, Dual-Speed EWMA evacuates to 100% Native USDC or 50/50 ETH+BTC Spot in 1–3h and waits for 1.30× APR/LVR to re-enter."
    },
    {
      title: "Self-Repaying Morpho Credit",
      badge: "0% Flash-Repay",
      tone: "amber",
      short: "Borrow real native USDC or WETH against zlpUSDC / zlpETHBTC — yield pays down your debt.",
      detail:
        "Chainlink-only flash-loan-proof oracles (zero slot0() spot dependency) + automated yield sweeps + Soft Pre-Liquidation crash shield."
    }
  ] as const;

  return (
    <section className="relative overflow-hidden rounded-3xl border border-slate-700/40 bg-[#0A101F]/95 p-5 shadow-[0_28px_80px_-28px_rgba(0,0,0,0.95)] sm:p-7">
      {/* Ambient Mission-Control Lighting */}
      <div
        aria-hidden="true"
        className="pointer-events-none absolute -left-24 -top-28 h-80 w-80 rounded-full bg-blue-600/20 blur-3xl"
      />
      <div
        aria-hidden="true"
        className="pointer-events-none absolute -bottom-24 right-0 h-80 w-80 rounded-full bg-emerald-500/15 blur-3xl"
      />
      <div
        aria-hidden="true"
        className="pointer-events-none absolute inset-0 zlp-grid-bg opacity-60"
      />

      <div className="relative grid gap-6 lg:grid-cols-12 lg:items-center">
        {/* LEFT 7 COLS: Plain-English Hero + Live KPI Bar + Interactive 3-Pillar Strip */}
        <div className="space-y-5 lg:col-span-7">
          <div className="inline-flex flex-wrap items-center gap-2 rounded-full border border-blue-400/30 bg-blue-500/10 px-3 py-1 text-[11px] font-bold text-blue-200">
            <span className="relative flex h-2 w-2">
              <span className="absolute inline-flex h-full w-full animate-ping rounded-full bg-emerald-400 opacity-75" />
              <span className="relative inline-flex h-2 w-2 rounded-full bg-emerald-400" />
            </span>
            Base Mainnet Autonomous Autopilot · 0% Fee Forever · 0 Admin Keys
          </div>

          <div>
            <h1 className="text-3xl font-extrabold tracking-tight text-white sm:text-4xl lg:text-[42px] lg:leading-[1.1]">
              Liquidity That{" "}
              <span className="bg-gradient-to-r from-blue-400 via-sky-300 to-emerald-400 bg-clip-text text-transparent">
                Farms Calm Markets
              </span>{" "}
              and Dodges Storms.
            </h1>
            <p className="mt-3 max-w-2xl text-sm leading-relaxed text-slate-300">
              Deposit <strong className="text-white">USDC</strong> or{" "}
              <strong className="text-white">ETH</strong> once.{" "}
              <strong className="text-white">zlp.fi</strong> concentrates liquidity inside tight
              zero-swap Aerodrome bands whenever yield beats volatility — and automatically
              retreats to <strong className="text-emerald-300">100% Native Cash</strong> or{" "}
              <strong className="text-emerald-300">50/50 Spot ETH+BTC</strong> the moment a storm
              hits.
            </p>
          </div>

          {/* Primary Action CTAs */}
          <div className="flex flex-wrap items-center gap-2.5">
            <button
              type="button"
              onClick={onJumpToUsdc}
              className="inline-flex items-center gap-2 rounded-xl bg-gradient-to-r from-[#2563EB] to-[#0EA5E9] px-4 py-2.5 text-xs font-extrabold text-white shadow-[0_10px_28px_-8px_rgba(37,99,235,0.75)] transition hover:brightness-110"
            >
              <Sparkles className="h-3.5 w-3.5" />
              Start Earning (0% Fee)
              <ArrowDownRight className="h-3.5 w-3.5" />
            </button>
            <button
              type="button"
              onClick={onJumpToLab}
              className="inline-flex items-center gap-2 rounded-xl border border-emerald-400/35 bg-emerald-500/10 px-4 py-2.5 text-xs font-extrabold text-emerald-200 transition hover:bg-emerald-500/20"
            >
              <Radar className="h-3.5 w-3.5 text-emerald-400" />
              Watch Autopilot Cinema
            </button>
            <button
              type="button"
              onClick={onOpenLoans}
              className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700/80 bg-slate-900/80 px-3.5 py-2.5 text-xs font-bold text-slate-200 transition hover:border-blue-400/50 hover:text-white"
            >
              <Zap className="h-3.5 w-3.5 text-amber-400" />
              Self-Repaying Loans
            </button>
          </div>

          {/* 4 Live Protocol Telemetry Tiles */}
          <div className="grid grid-cols-2 gap-2.5 sm:grid-cols-4">
            <div className="rounded-2xl border border-slate-700/50 bg-slate-900/70 p-3">
              <div className="text-[10px] font-semibold uppercase tracking-wider text-slate-400">
                Total Value Locked
              </div>
              <div className="mt-1 text-xl font-extrabold text-white tabular-nums">
                {formatUsd(totalTvlUsdX18, true)}
              </div>
              <div className="mt-0.5 text-[10px] font-medium text-slate-400">
                LP + Idle Bunkers
              </div>
            </div>

            <div className="rounded-2xl border border-slate-700/50 bg-slate-900/70 p-3">
              <div className="text-[10px] font-semibold uppercase tracking-wider text-slate-400">
                Weighted Net APR
              </div>
              <div
                className={`mt-1 text-xl font-extrabold tabular-nums ${
                  weightedNetOfLvrAprBps > 0n
                    ? "text-emerald-400"
                    : weightedNetOfLvrAprBps === 0n
                    ? "text-sky-300"
                    : "text-amber-400"
                }`}
              >
                {release === "v4" || release === "v3"
                  ? formatSignedApr(weightedNetOfLvrAprBps)
                  : formatApr(avgAprBps)}
              </div>
              <div className="mt-0.5 text-[10px] font-medium text-emerald-300/80">
                {usdcInShelter && ebInShelter
                  ? "Shielded · 0% LVR"
                  : "Net of LVR · 0% fee"}
              </div>
            </div>

            <button
              type="button"
              onClick={onOpenPortfolio}
              className="rounded-2xl border border-blue-500/35 bg-blue-500/10 p-3 text-left transition hover:border-blue-400/70 hover:bg-blue-500/15"
            >
              <div className="flex items-center justify-between text-[10px] font-semibold uppercase tracking-wider text-blue-300">
                <span>{watchedAddress && !isConnected ? "Preview" : "Your Stack"}</span>
                <PieChart className="h-3.5 w-3.5 text-blue-400" />
              </div>
              <div className="mt-1 text-xl font-extrabold text-white tabular-nums">
                {hasActivePositionView ? formatUsd(totalUserUsdX18, true) : "$0.00"}
              </div>
              <div className="mt-0.5 text-[10px] font-bold text-blue-300 tabular-nums">
                {totalUserHodlDiffUsd !== null
                  ? `${formatSignedUsd(totalUserHodlDiffUsd)} vs HODL →`
                  : "Open Portfolio →"}
              </div>
            </button>

            <div className="rounded-2xl border border-emerald-500/30 bg-emerald-500/10 p-3">
              <div className="text-[10px] font-semibold uppercase tracking-wider text-emerald-300">
                Protocol Fee
              </div>
              <div className="mt-1 text-xl font-extrabold text-emerald-400 tabular-nums">
                0.00%
              </div>
              <div className="mt-0.5 text-[10px] font-semibold text-emerald-300/80">
                Immutable forever
              </div>
            </div>
          </div>

          {/* Interactive 3-Pillar Selector (Zero Jargon Onboarding) */}
          <div className="rounded-2xl border border-slate-700/45 bg-slate-950/60 p-3">
            <div className="grid gap-2 sm:grid-cols-3">
              {pillars.map((p, idx) => {
                const selected = activePillar === idx;
                return (
                  <button
                    key={p.title}
                    type="button"
                    onClick={() => setActivePillar(idx)}
                    className={`rounded-xl border px-3 py-2 text-left transition ${
                      selected
                        ? "border-blue-400/50 bg-blue-500/15 text-white shadow-sm"
                        : "border-transparent bg-slate-900/60 text-slate-300 hover:border-slate-700 hover:text-white"
                    }`}
                  >
                    <div className="flex items-center justify-between gap-1">
                      <span className="text-[11px] font-extrabold">{p.title}</span>
                      <ChevronRight
                        className={`h-3 w-3 transition-transform ${
                          selected ? "rotate-90 text-blue-400" : "text-slate-500"
                        }`}
                      />
                    </div>
                    <div className="mt-0.5 text-[10px] leading-snug text-slate-400 line-clamp-1">
                      {p.badge}
                    </div>
                  </button>
                );
              })}
            </div>
            <div className="mt-2.5 flex items-start gap-2.5 border-t border-slate-800/80 pt-2.5 text-xs leading-relaxed text-slate-300">
              <ShieldCheck className="mt-0.5 h-4 w-4 shrink-0 text-emerald-400" />
              <div>
                <strong className="text-white">{pillars[activePillar].short}</strong>{" "}
                <span className="text-slate-400">{pillars[activePillar].detail}</span>
              </div>
            </div>
          </div>
        </div>

        {/* RIGHT 5 COLS: LIVE DUAL-VAULT AUTOPILOT RADAR & STORM SHIELD DECK */}
        <div className="space-y-3 lg:col-span-5">
          <div className="flex items-center justify-between px-1">
            <div className="flex items-center gap-2 text-[11px] font-extrabold uppercase tracking-wider text-slate-300">
              <Radar className="h-3.5 w-3.5 text-blue-400" />
              Live On-Chain Autopilot Radar
            </div>
            <span className="font-mono text-[10px] font-semibold text-emerald-400">
              24/7 Permissionless Keeper
            </span>
          </div>

          {/* RADAR CARD 1: zlpUSDC */}
          <button
            type="button"
            onClick={onJumpToUsdc}
            className={`group relative w-full overflow-hidden rounded-2xl border p-4 text-left transition ${
              usdcInShelter
                ? "border-emerald-400/35 bg-gradient-to-br from-[#0B1B2B] via-[#0B1626] to-[#081F1D] hover:border-emerald-400/70"
                : "border-blue-400/40 bg-gradient-to-br from-[#0C1933] via-[#0B1429] to-[#0D1E3B] hover:border-blue-400/80"
            }`}
          >
            <div className="flex items-center justify-between gap-3">
              <div className="flex items-center gap-3">
                {/* Animated Mini Radar Ring around Official Token Icon */}
                <div className="relative h-12 w-12 shrink-0">
                  <svg viewBox="0 0 56 56" className="absolute inset-0 h-12 w-12">
                    <circle
                      cx="28"
                      cy="28"
                      r="25"
                      fill="none"
                      stroke={usdcInShelter ? "#10B981" : "#3B82F6"}
                      strokeOpacity="0.35"
                      strokeWidth="1.5"
                      strokeDasharray={usdcInShelter ? "4 3" : "18 10"}
                      className="animate-zlp-radar"
                    />
                  </svg>
                  <img
                    src="./zlp-token-usdc.svg"
                    alt="zlpUSDC"
                    className="relative m-1.5 h-9 w-9 rounded-full"
                  />
                </div>
                <div>
                  <div className="flex items-center gap-2">
                    <span className="text-sm font-extrabold text-white">zlpUSDC</span>
                    <span
                      className={`inline-flex items-center gap-1 rounded-full px-2 py-0.5 text-[10px] font-extrabold uppercase tracking-wider ${
                        usdcInShelter
                          ? "bg-emerald-500/20 text-emerald-300"
                          : "bg-blue-500/25 text-blue-200"
                      }`}
                    >
                      <span
                        className={`h-1.5 w-1.5 rounded-full ${
                          usdcInShelter ? "bg-emerald-400 animate-pulse" : "bg-blue-400 animate-ping"
                        }`}
                      />
                      {usdcInShelter ? "Storm Shield · 0% LVR" : "Sniper LP Active"}
                    </span>
                  </div>
                  <div className="mt-0.5 text-[11px] font-medium text-slate-300">
                    {metaSnap
                      ? USDC_SLOTS[metaSnap.activeIndex] ?? "Active"
                      : "Loading Base state…"}
                  </div>
                </div>
              </div>

              <div className="text-right">
                <div className="font-mono text-base font-extrabold text-white tabular-nums">
                  {metaSnap ? formatUsd(metaSnap.tvlUsdX18, true) : "—"}
                </div>
                <div
                  className={`font-mono text-[11px] font-bold tabular-nums ${
                    usdcInShelter
                      ? "text-emerald-300"
                      : (usdcNetPct ?? 0) >= 0
                      ? "text-emerald-400"
                      : "text-amber-400"
                  }`}
                >
                  {usdcInShelter
                    ? `Dodging ${usdcReentry.bestNetPct.toFixed(0)}% LVR`
                    : usdcNetPct !== null
                    ? `${usdcNetPct >= 0 ? "+" : ""}${usdcNetPct.toFixed(1)}% Net`
                    : "—"}
                </div>
              </div>
            </div>

            {/* Live Re-Entry Progress Bar (when Sheltered) OR Live Gross vs LVR Bar (when Active) */}
            <div className="mt-3 space-y-1.5 border-t border-white/[0.07] pt-2.5">
              {usdcInShelter ? (
                <>
                  <div className="flex items-center justify-between text-[10px]">
                    <span className="font-semibold text-slate-400">
                      Strike Readiness (needs <strong className="text-slate-200">1.30×</strong> APR/LVR)
                    </span>
                    <span className="font-mono font-bold text-emerald-300">
                      {usdcReentry.ratio.toFixed(2)}× / 1.30×
                    </span>
                  </div>
                  <div className="h-1.5 w-full overflow-hidden rounded-full bg-slate-800">
                    <div
                      className="h-full rounded-full bg-gradient-to-r from-blue-500 to-emerald-400 transition-all duration-500"
                      style={{ width: `${usdcReentry.progressPct}%` }}
                    />
                  </div>
                  <div className="flex items-center justify-between text-[10px] text-slate-400">
                    <span>{usdcVolLabel}</span>
                    <span className="font-semibold text-blue-300 group-hover:translate-x-0.5 transition">
                      Deposit / Inspect →
                    </span>
                  </div>
                </>
              ) : (
                <div className="flex items-center justify-between text-[10px] text-slate-300">
                  <span>
                    Gross{" "}
                    <strong className="font-mono text-white">
                      {usdcGrossPct !== null ? `${usdcGrossPct.toFixed(0)}%` : "—"}
                    </strong>{" "}
                    · {usdcVolLabel}
                  </span>
                  <span className="font-semibold text-blue-300 group-hover:translate-x-0.5 transition">
                    Deposit USDC →
                  </span>
                </div>
              )}
            </div>
          </button>

          {/* RADAR CARD 2: zlpETHBTC */}
          <button
            type="button"
            onClick={onJumpToEthBtc}
            className={`group relative w-full overflow-hidden rounded-2xl border p-4 text-left transition ${
              ebInShelter
                ? "border-emerald-400/35 bg-gradient-to-br from-[#0F1B2B] via-[#0B1525] to-[#1A1A14] hover:border-amber-400/60"
                : "border-indigo-400/40 bg-gradient-to-br from-[#121936] via-[#0B1429] to-[#1C1A18] hover:border-amber-400/70"
            }`}
          >
            <div className="flex items-center justify-between gap-3">
              <div className="flex items-center gap-3">
                <div className="relative h-12 w-12 shrink-0">
                  <svg viewBox="0 0 56 56" className="absolute inset-0 h-12 w-12">
                    <circle
                      cx="28"
                      cy="28"
                      r="25"
                      fill="none"
                      stroke={ebInShelter ? "#10B981" : "#F59E0B"}
                      strokeOpacity="0.4"
                      strokeWidth="1.5"
                      strokeDasharray={ebInShelter ? "4 3" : "18 10"}
                      className="animate-zlp-radar"
                    />
                  </svg>
                  <img
                    src="./zlp-token-ethbtc.svg"
                    alt="zlpETHBTC"
                    className="relative m-1.5 h-9 w-9 rounded-full"
                  />
                </div>
                <div>
                  <div className="flex items-center gap-2">
                    <span className="text-sm font-extrabold text-white">zlpETHBTC</span>
                    <span
                      className={`inline-flex items-center gap-1 rounded-full px-2 py-0.5 text-[10px] font-extrabold uppercase tracking-wider ${
                        ebInShelter
                          ? "bg-emerald-500/20 text-emerald-300"
                          : "bg-amber-500/20 text-amber-300"
                      }`}
                    >
                      <span
                        className={`h-1.5 w-1.5 rounded-full ${
                          ebInShelter ? "bg-emerald-400 animate-pulse" : "bg-amber-400 animate-ping"
                        }`}
                      />
                      {ebInShelter ? "50/50 Spot Shield" : "Sniper ±1% Active"}
                    </span>
                  </div>
                  <div className="mt-0.5 text-[11px] font-medium text-slate-300">
                    {ethBtcSnap
                      ? ETHBTC_SLOTS[ethBtcSnap.activeIndex] ?? "Active"
                      : "Loading Base state…"}
                  </div>
                </div>
              </div>

              <div className="text-right">
                <div className="font-mono text-base font-extrabold text-white tabular-nums">
                  {ethBtcSnap ? formatUsd(ethBtcSnap.tvlUsdX18, true) : "—"}
                </div>
                <div
                  className={`font-mono text-[11px] font-bold tabular-nums ${
                    ebInShelter
                      ? "text-emerald-300"
                      : (ebNetPct ?? 0) >= 0
                      ? "text-emerald-400"
                      : "text-amber-400"
                  }`}
                >
                  {ebInShelter
                    ? `Dodging ${ebReentry.bestNetPct.toFixed(0)}% LVR`
                    : ebNetPct !== null
                    ? `${ebNetPct >= 0 ? "+" : ""}${ebNetPct.toFixed(1)}% Net`
                    : "—"}
                </div>
              </div>
            </div>

            <div className="mt-3 space-y-1.5 border-t border-white/[0.07] pt-2.5">
              {ebInShelter ? (
                <>
                  <div className="flex items-center justify-between text-[10px]">
                    <span className="font-semibold text-slate-400">
                      Strike Readiness (needs <strong className="text-slate-200">1.30×</strong> APR/LVR)
                    </span>
                    <span className="font-mono font-bold text-amber-300">
                      {ebReentry.ratio.toFixed(2)}× / 1.30×
                    </span>
                  </div>
                  <div className="h-1.5 w-full overflow-hidden rounded-full bg-slate-800">
                    <div
                      className="h-full rounded-full bg-gradient-to-r from-indigo-400 via-blue-400 to-amber-400 transition-all duration-500"
                      style={{ width: `${ebReentry.progressPct}%` }}
                    />
                  </div>
                  <div className="flex items-center justify-between text-[10px] text-slate-400">
                    <span>{ebVolLabel}</span>
                    <span className="font-semibold text-amber-300 group-hover:translate-x-0.5 transition">
                      Deposit ETH / Inspect →
                    </span>
                  </div>
                </>
              ) : (
                <div className="flex items-center justify-between text-[10px] text-slate-300">
                  <span>
                    Gross{" "}
                    <strong className="font-mono text-white">
                      {ebGrossPct !== null ? `${ebGrossPct.toFixed(0)}%` : "—"}
                    </strong>{" "}
                    · {ebVolLabel}
                  </span>
                  <span className="font-semibold text-amber-300 group-hover:translate-x-0.5 transition">
                    Deposit WETH →
                  </span>
                </div>
              )}
            </div>
          </button>

          {/* Compact Trust Footnote */}
          <div className="flex flex-wrap items-center justify-between gap-2 rounded-xl border border-slate-800/80 bg-slate-950/60 px-3.5 py-2 text-[11px] text-slate-400">
            <span className="inline-flex items-center gap-1.5">
              <LockOpen className="h-3.5 w-3.5 text-emerald-400" />
              Always-Open Emergency Raw Exit
            </span>
            <button
              type="button"
              onClick={onOpenCalculator}
              className="inline-flex items-center gap-1 font-bold text-blue-400 hover:text-blue-300"
            >
              0% Fee Calculator →
            </button>
          </div>
        </div>
      </div>

      {/* Bottom Subtle Guarantee Strip */}
      <div className="relative mt-5 flex flex-wrap items-center justify-between gap-3 border-t border-white/[0.07] pt-3.5 text-[11px] text-slate-400">
        <div className="flex flex-wrap items-center gap-x-5 gap-y-1.5">
          <span className="inline-flex items-center gap-1.5">
            <Activity className="h-3.5 w-3.5 text-blue-400" />
            19/19 Contracts Verified (Sourcify Exact Match)
          </span>
          <span className="inline-flex items-center gap-1.5">
            <ShieldCheck className="h-3.5 w-3.5 text-emerald-400" />
            14 Independent Zero-Anchor Audit Passes
          </span>
          <span className="inline-flex items-center gap-1.5">
            <Zap className="h-3.5 w-3.5 text-amber-400" />
            Serverless Arweave Mirror · Zero Trackers
          </span>
        </div>

        {!isConnected && watchedAddress && (
          <button
            type="button"
            onClick={onClearWatch}
            className="rounded-lg border border-blue-500/40 bg-blue-500/15 px-2.5 py-1 font-mono text-[10px] font-bold text-blue-200 hover:bg-blue-500/25"
          >
            Previewing {watchedAddress.slice(0, 6)}…{watchedAddress.slice(-4)} (Clear)
          </button>
        )}
      </div>
    </section>
  );
};
