import React, { useMemo, useState } from "react";
import { type Address, isAddress } from "viem";
import {
  ArrowLeft,
  ArrowUpRight,
  CheckCircle2,
  Coins,
  Eye,
  HelpCircle,
  History,
  Layers,
  LockOpen,
  RefreshCw,
  ShieldCheck,
  Sparkles,
  TrendingUp,
  Zap
} from "lucide-react";
import {
  type VaultSummaryData,
  computeRangeTelemetry,
  estimateInitialSeedMinUsd,
  formatApr,
  formatRelativeBlockAge,
  formatShareMultiplier,
  formatSignedPct,
  formatSignedUsd,
  formatTickPrice,
  formatToken,
  formatUsd,
  formatUsdNumber,
  halfWidthToPct,
  shortAddr,
  tokenRawToUsd
} from "../utils/format";
import type {
  UserVaultPerformance,
  VaultActivityItem,
  VaultHistorySummary
} from "../utils/vaultHistory";
import { VaultActionPanel, type VaultActionHandlers } from "./VaultActionPanel";

interface VaultDetailViewProps extends VaultActionHandlers {
  vault: VaultSummaryData;
  allVaults: VaultSummaryData[];
  history: VaultHistorySummary | null;
  loadingHistory: boolean;
  userPerf: UserVaultPerformance | null;
  latestBlock: bigint | null;
  isConnected: boolean;
  watchedAddress: Address | null;
  onSetWatchedAddress: (addr: Address | null) => void;
  busyAction: string | null;
  onBack: () => void;
  onSelectVault: (coreVault: Address) => void;
  onRefresh: () => void;
  onClaimAero: (vault: VaultSummaryData) => void;
}

export const VaultDetailView: React.FC<VaultDetailViewProps> = ({
  vault,
  allVaults,
  history,
  loadingHistory,
  userPerf,
  latestBlock,
  isConnected,
  watchedAddress,
  onSetWatchedAddress,
  busyAction,
  onBack,
  onSelectVault,
  onRefresh,
  onClaimAero,
  ...actionHandlers
}) => {
  const [showAprExplainer, setShowAprExplainer] = useState(false);
  const [activityFilter, setActivityFilter] = useState<
    "all" | "strategy" | "user" | "mine"
  >("all");
  const [customWatchInput, setCustomWatchInput] = useState("");

  const lowerP = formatTickPrice(
    vault.baseLower,
    vault.decimals0,
    vault.decimals1,
    vault.symbol0,
    vault.symbol1
  );
  const upperP = formatTickPrice(
    vault.baseUpper,
    vault.decimals0,
    vault.decimals1,
    vault.symbol0,
    vault.symbol1
  );
  const spotP = formatTickPrice(
    vault.spotTick,
    vault.decimals0,
    vault.decimals1,
    vault.symbol0,
    vault.symbol1
  );
  const twapP = formatTickPrice(
    vault.twapTick,
    vault.decimals0,
    vault.decimals1,
    vault.symbol0,
    vault.symbol1
  );

  const rangeTel = computeRangeTelemetry(vault);
  const minDisplayP = rangeTel.isInvertedDisplay ? upperP : lowerP;
  const maxDisplayP = rangeTel.isInvertedDisplay ? lowerP : upperP;

  const shareMult = formatShareMultiplier(vault.autoSharePriceX18);
  const isAeroState = vault.yieldState === 0;
  const isTier1 = vault.oracleTier === 0;
  const minSeedUsd = estimateInitialSeedMinUsd(vault);

  const hasCorePos = vault.userCoreShares > 0n;
  const hasAutoPos = vault.userAutoShares > 0n;
  const hasAnyPos = vault.userEffectiveCoreShares > 0n;
  const userIsAuto = hasAutoPos && vault.userAutoShares >= vault.userCoreShares;

  // Compute live token inventory USD split (% Token0 vs % Token1)
  const inventorySplit = useMemo(() => {
    const u0 = tokenRawToUsd(vault.total0, vault.decimals0, vault.price0UsdX18);
    const u1 = tokenRawToUsd(vault.total1, vault.decimals1, vault.price1UsdX18);
    const sum = u0 + u1;
    if (sum <= 0) return { pct0: 50, pct1: 50, usd0: 0, usd1: 0 };
    const pct0 = Math.max(0, Math.min(100, (u0 / sum) * 100));
    return { pct0, pct1: 100 - pct0, usd0: u0, usd1: u1 };
  }, [vault]);

  // APR split bar
  const aprSplitPct = useMemo(() => {
    const aero = Number(vault.aeroAprBps);
    const fee = Number(vault.feeAprBps);
    const tot = aero + fee;
    if (tot <= 0) return 100;
    return Math.round((aero / tot) * 100);
  }, [vault.aeroAprBps, vault.feeAprBps]);

  const activeInspectAddr = userPerf?.userAddress;

  const filteredActivities = useMemo(() => {
    if (!history) return [];
    return history.activities.filter((it) => {
      if (activityFilter === "strategy") {
        return (
          it.kind === "rebalance" ||
          it.kind === "harvest" ||
          it.kind === "consolidate" ||
          it.kind === "mode_switch" ||
          it.kind === "poke"
        );
      }
      if (activityFilter === "user") {
        return (
          it.kind === "deposit" ||
          it.kind === "withdraw" ||
          it.kind === "claim" ||
          it.kind === "toggle"
        );
      }
      if (activityFilter === "mine") {
        if (!activeInspectAddr) return false;
        return it.actor.toLowerCase() === activeInspectAddr.toLowerCase();
      }
      return true;
    });
  }, [history, activityFilter, activeInspectAddr]);

  const renderActivityBadge = (item: VaultActivityItem) => {
    switch (item.kind) {
      case "deposit":
        return (
          <span className="inline-flex items-center gap-1 rounded-md border border-cobalt-300 bg-cobalt-50 px-2 py-0.5 text-[11px] font-semibold text-cobalt-700">
            Deposit {item.isAutoCompound ? "(ON)" : "(OFF)"}
          </span>
        );
      case "withdraw":
        return (
          <span className="inline-flex items-center gap-1 rounded-md border border-slate-300 bg-slate-200/80 px-2 py-0.5 text-[11px] font-semibold text-slate-800">
            Withdraw {item.isAutoCompound ? "(ON)" : "(OFF)"}
          </span>
        );
      case "harvest":
        return (
          <span className="inline-flex items-center gap-1 rounded-md border border-teal-200 bg-teal-50 px-2 py-0.5 text-[11px] font-semibold text-teal-700">
            $AERO Compounded
          </span>
        );
      case "rebalance":
        return (
          <span className="inline-flex items-center gap-1 rounded-md border border-indigo-200 bg-indigo-50 px-2 py-0.5 text-[11px] font-semibold text-indigo-700">
            Range Rebalanced
          </span>
        );
      case "consolidate":
        return (
          <span className="inline-flex items-center gap-1 rounded-md border border-cobalt-200 bg-cobalt-50 px-2 py-0.5 text-[11px] font-semibold text-cobalt-700">
            Staging Merged
          </span>
        );
      case "claim":
        return (
          <span className="inline-flex items-center gap-1 rounded-md border border-teal-200 bg-teal-50 px-2 py-0.5 text-[11px] font-semibold text-teal-700">
            $AERO Claimed
          </span>
        );
      case "toggle":
        return (
          <span className="inline-flex items-center gap-1 rounded-md border border-indigo-200 bg-indigo-50 px-2 py-0.5 text-[11px] font-semibold text-indigo-700">
            {item.toggleDirection === "OFF_TO_ON"
              ? "Switched OFF → ON"
              : "Switched ON → OFF"}
          </span>
        );
      case "mode_switch":
        return (
          <span className="inline-flex items-center gap-1 rounded-md border border-amber-300 bg-amber-50 px-2 py-0.5 text-[11px] font-semibold text-amber-700">
            Yield Mode Switched
          </span>
        );
      default:
        return (
          <span className="inline-flex items-center gap-1 rounded-md border border-slate-300 bg-slate-200/80 px-2 py-0.5 text-[11px] font-semibold text-slate-600">
            Out-of-Range Poke
          </span>
        );
    }
  };

  const renderActivitySummary = (item: VaultActivityItem) => {
    if (item.kind === "deposit" || item.kind === "withdraw") {
      const a0 = item.amount0 ?? 0n;
      const a1 = item.amount1 ?? 0n;
      const usd =
        tokenRawToUsd(a0, vault.decimals0, vault.price0UsdX18) +
        tokenRawToUsd(a1, vault.decimals1, vault.price1UsdX18);
      return (
        <span className="font-mono text-xs text-slate-800 tabular-nums">
          {formatToken(a0, vault.decimals0, 5)} {vault.symbol0} +{" "}
          {formatToken(a1, vault.decimals1, 4)} {vault.symbol1}{" "}
          <span className="text-slate-500">({formatUsdNumber(usd)})</span>
        </span>
      );
    }
    if (item.kind === "harvest") {
      const aero = item.aeroAmount ?? 0n;
      const aeroUsd = tokenRawToUsd(aero, 18, vault.aeroPriceUsdX18);
      return (
        <span className="font-mono text-xs text-teal-800 tabular-nums">
          Reinvested {formatToken(aero, 18, 4)} $AERO ({formatUsdNumber(aeroUsd)}) → LP Shares
        </span>
      );
    }
    if (item.kind === "rebalance") {
      const nL = formatTickPrice(
        item.newLower ?? 0,
        vault.decimals0,
        vault.decimals1,
        vault.symbol0,
        vault.symbol1
      );
      const nU = formatTickPrice(
        item.newUpper ?? 0,
        vault.decimals0,
        vault.decimals1,
        vault.symbol0,
        vault.symbol1
      );
      const dispMin = rangeTel.isInvertedDisplay ? nU.value : nL.value;
      const dispMax = rangeTel.isInvertedDisplay ? nL.value : nU.value;
      return (
        <span className="font-mono text-xs text-indigo-800 tabular-nums">
          New Band [{dispMin} – {dispMax}] · Ticks [{item.newLower}, {item.newUpper}]
        </span>
      );
    }
    if (item.kind === "claim") {
      const aero = item.aeroAmount ?? 0n;
      return (
        <span className="font-mono text-xs text-cobalt-800 tabular-nums">
          Claimed {formatToken(aero, 18, 4)} $AERO directly to wallet
        </span>
      );
    }
    if (item.kind === "toggle") {
      return (
        <span className="text-xs text-slate-600">
          0%-slippage ERC-4626 share wrap ({item.toggleDirection === "OFF_TO_ON" ? "Core → acALM" : "acALM → Core"})
        </span>
      );
    }
    if (item.kind === "consolidate") {
      return (
        <span className="text-xs text-slate-600">
          Merged staging LP bucket into staked Main Gauge NFT (0% dilution)
        </span>
      );
    }
    return <span className="text-xs text-slate-500">Protocol state update</span>;
  };

  return (
    <div className="mt-6 space-y-6">
      {/* Top Breadcrumb + Quick Vault Switcher + Explorer Links */}
      <div className="flex flex-wrap items-center justify-between gap-3 rounded-2xl border border-slate-200/90 bg-white/95 shadow-sm px-4 py-3 backdrop-blur-md">
        <div className="flex flex-wrap items-center gap-2">
          <button
            type="button"
            onClick={onBack}
            className="inline-flex items-center gap-1.5 rounded-xl border border-slate-200 bg-slate-100 px-3 py-1.5 text-xs font-semibold text-slate-800 transition hover:border-cobalt-200 hover:text-slate-950"
          >
            <ArrowLeft className="h-3.5 w-3.5" />
            All Vaults
          </button>

          <div className="hidden h-4 w-px bg-slate-200/80 sm:block" />

          {/* Quick-Switch Vault Pills */}
          <div className="flex flex-wrap items-center gap-1.5">
            {allVaults.map((v) => {
              const active =
                v.coreVault.toLowerCase() === vault.coreVault.toLowerCase();
              return (
                <button
                  key={v.coreVault}
                  type="button"
                  onClick={() => onSelectVault(v.coreVault)}
                  className={`rounded-lg border px-2.5 py-1 text-xs font-semibold transition ${
                    active
                      ? "border-cobalt-300 bg-cobalt-50 text-slate-950 shadow"
                      : "border-slate-200 bg-slate-50/90 text-slate-500 hover:border-slate-300 hover:text-slate-800"
                  }`}
                >
                  {v.symbol0}/{v.symbol1}{" "}
                  <span className="font-mono text-[10px] opacity-80">
                    CL{v.tickSpacing}
                  </span>
                </button>
              );
            })}
          </div>
        </div>

        <div className="flex flex-wrap items-center gap-2 text-xs">
          <a
            href={`https://basescan.org/address/${vault.coreVault}`}
            target="_blank"
            rel="noopener noreferrer"
            className="inline-flex items-center gap-1 rounded-lg border border-slate-200 bg-slate-100/90 px-2.5 py-1 font-mono text-[11px] text-slate-600 hover:border-slate-300 hover:text-cobalt-700"
          >
            Core {shortAddr(vault.coreVault)} <ArrowUpRight className="h-3 w-3" />
          </a>
          <a
            href={`https://basescan.org/address/${vault.autoVault}`}
            target="_blank"
            rel="noopener noreferrer"
            className="inline-flex items-center gap-1 rounded-lg border border-slate-200 bg-slate-100/90 px-2.5 py-1 font-mono text-[11px] text-slate-600 hover:border-slate-300 hover:text-cobalt-700"
          >
            acALM {shortAddr(vault.autoVault)} <ArrowUpRight className="h-3 w-3" />
          </a>
          <a
            href={`https://basescan.org/address/${vault.pool}`}
            target="_blank"
            rel="noopener noreferrer"
            className="inline-flex items-center gap-1 rounded-lg border border-slate-200 bg-slate-100/90 px-2.5 py-1 font-mono text-[11px] text-slate-600 hover:border-slate-300 hover:text-cobalt-700"
          >
            CLPool <ArrowUpRight className="h-3 w-3" />
          </a>
          <button
            type="button"
            onClick={onRefresh}
            className="inline-flex items-center gap-1.5 rounded-xl border border-slate-200 bg-slate-100 px-3 py-1.5 font-medium text-slate-600 hover:border-slate-300 hover:text-slate-950"
          >
            <RefreshCw className={`h-3.5 w-3.5 ${loadingHistory ? "animate-spin" : ""}`} />
            Refresh
          </button>
        </div>
      </div>

      {/* Vault Title & Status Strip */}
      <div className="flex flex-wrap items-center justify-between gap-4 rounded-3xl border border-slate-200/90 bg-white shadow-card p-6 shadow-card">
        <div className="flex items-center gap-4">
          <div className="flex -space-x-2">
            <span className="flex h-12 w-12 items-center justify-center rounded-2xl border border-slate-300 bg-gradient-to-br from-[#0052FF] to-sky-500 text-sm font-extrabold text-white shadow-lg">
              {vault.symbol0.slice(0, 4)}
            </span>
            <span className="flex h-12 w-12 items-center justify-center rounded-2xl border border-slate-300 bg-gradient-to-br from-[#0B1D4A] to-slate-700 text-sm font-extrabold text-white shadow-lg">
              {vault.symbol1.slice(0, 4)}
            </span>
          </div>
          <div>
            <div className="flex flex-wrap items-center gap-2">
              <h1 className="text-2xl font-extrabold tracking-tight text-slate-950">
                {vault.symbol0} / {vault.symbol1}
              </h1>
              <span className="rounded-lg border border-cobalt-200 bg-cobalt-50 px-2 py-0.5 font-mono text-xs font-semibold text-cobalt-700">
                CL{vault.tickSpacing} · {halfWidthToPct(vault.halfWidthTicks)} Band
              </span>
              <span
                className={`inline-flex items-center gap-1 rounded-full border px-2.5 py-0.5 text-xs font-medium ${
                  isTier1
                    ? "border-teal-200 bg-teal-50 text-teal-700"
                    : "border-amber-300 bg-amber-50 text-amber-700"
                }`}
              >
                <ShieldCheck className="h-3.5 w-3.5" />
                {isTier1 ? "Tier 1 · Chainlink + 30m TWAP" : "Tier 2 · Dual-TWAP"}
              </span>
            </div>
            <p className="mt-1 text-xs text-slate-500">
              {vault.vaultName} ({vault.vaultSymbol}) · 0.00% Mgmt / Perf / Exit Fee ·
              100% Immutable &amp; Ownerless
            </p>
          </div>
        </div>

        <div className="flex flex-wrap items-center gap-2 text-xs">
          <div
            className={`inline-flex items-center gap-1.5 rounded-xl border px-3 py-1.5 font-semibold ${
              isAeroState
                ? "border-cobalt-200 bg-cobalt-50 text-cobalt-800"
                : "border-indigo-200 bg-indigo-50 text-indigo-800"
            }`}
          >
            <Zap className="h-4 w-4" />
            {isAeroState ? "Staked · Earning $AERO" : "Unstaked · Earning Swap Fees"}
          </div>

          <div
            className={`inline-flex items-center gap-1.5 rounded-xl border px-3 py-1.5 font-semibold ${
              !vault.isSeeded
                ? "border-slate-300 bg-slate-200/80 text-slate-800"
                : vault.inRange
                ? "border-teal-200 bg-teal-50 text-teal-800"
                : "border-amber-300 bg-amber-50 text-amber-900"
            }`}
          >
            <span
              className={`h-2 w-2 rounded-full ${
                !vault.isSeeded
                  ? "bg-slate-400"
                  : vault.inRange
                  ? "animate-pulse bg-[#0052FF]"
                  : "animate-ping bg-amber-500"
              }`}
            />
            {!vault.isSeeded
              ? `Ready to Seed (1st Seed ~${formatUsdNumber(minSeedUsd)})`
              : vault.inRange
              ? "Active & In Range"
              : "Out of Range · Rerange Armed"}
          </div>
        </div>
      </div>

      {/* 4-Card Institutional Telemetry Row */}
      <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-4">
        {/* KPI 1: Net APR */}
        <div className="rounded-2xl border border-slate-200/90 bg-white shadow-card p-4">
          <div className="flex items-center justify-between text-xs text-slate-500">
            <span className="uppercase tracking-wider">Active Net APR</span>
            <button
              type="button"
              onClick={() => setShowAprExplainer((v) => !v)}
              className="inline-flex items-center gap-1 text-[11px] text-[#0052FF] hover:underline"
            >
              <HelpCircle className="h-3.5 w-3.5" />
              Why it breathes
            </button>
          </div>
          <div className="mt-1 text-2xl font-extrabold text-[#0052FF] tabular-nums">
            {formatApr(vault.netAprBps)}
          </div>
          <div className="mt-2 h-1.5 w-full overflow-hidden rounded-full bg-slate-200/80">
            <div
              style={{ width: `${aprSplitPct}%` }}
              className="h-full bg-gradient-to-r from-[#0052FF] to-sky-500"
            />
          </div>
          <div className="mt-1.5 flex justify-between text-[11px] text-slate-500 tabular-nums">
            <span>$AERO: {formatApr(vault.aeroAprBps)}</span>
            <span>Swap Fees: {formatApr(vault.feeAprBps)}</span>
          </div>
          {showAprExplainer && (
            <p className="mt-2 rounded-lg border border-slate-200 bg-slate-50/90 p-2 text-[11px] leading-relaxed text-slate-600">
              Aero gauges emit a fixed $AERO/sec exclusively to liquidity covering the{" "}
              <strong>exact current tick</strong>. Instantaneous APR rises when 1-tick
              whale walls step off the current tick and compresses when they re-center.
            </p>
          )}
        </div>

        {/* KPI 2: Vault TVL & Pool Volume */}
        <div className="rounded-2xl border border-slate-200/90 bg-white shadow-card p-4">
          <div className="text-xs uppercase tracking-wider text-slate-500">
            Vault TVL &amp; Pool Flow
          </div>
          <div className="mt-1 text-2xl font-extrabold text-slate-950 tabular-nums">
            {formatUsd(vault.tvlUsdX18)}
          </div>
          <div className="mt-1.5 text-[11px] text-slate-600 tabular-nums">
            {formatToken(vault.total0, vault.decimals0, 4)} {vault.symbol0} +{" "}
            {formatToken(vault.total1, vault.decimals1, 4)} {vault.symbol1}
          </div>
          <div className="mt-1 flex justify-between text-[11px] text-slate-500 tabular-nums">
            <span>24h Pool Vol: {formatUsd(vault.poolVolume24hUsdX18, true)}</span>
            <span>24h Fees: {formatUsd(vault.poolFees24hUsdX18, true)}</span>
          </div>
        </div>

        {/* KPI 3: acALM Auto-Compound Exchange Rate */}
        <div className="rounded-2xl border border-slate-200/90 bg-white shadow-card p-4">
          <div className="flex items-center justify-between text-xs text-slate-500">
            <span className="uppercase tracking-wider">acALM Share Index</span>
            <span className="rounded bg-teal-50 px-1.5 py-0.5 font-mono text-[10px] font-semibold text-teal-700">
              {formatSignedPct(shareMult.boostPct)}
            </span>
          </div>
          <div className="mt-1 flex items-baseline gap-2">
            <span className="text-2xl font-extrabold text-cobalt-700 tabular-nums">
              {shareMult.label}
            </span>
            <span className="text-xs text-slate-500">Core / acALM</span>
          </div>
          <div className="mt-1.5 text-[11px] text-slate-600 tabular-nums">
            Compounded:{" "}
            <strong>
              {history ? formatToken(history.totalAeroCompounded, 18, 4) : "0"} $AERO
            </strong>{" "}
            ({history?.totalHarvests ?? 0} harvests)
          </div>
          <div className="mt-1 text-[11px] text-slate-500">
            6h linear profit unlock (MEV sandwich-proof)
          </div>
        </div>

        {/* KPI 4: Lifetime Strategy Ops */}
        <div className="rounded-2xl border border-slate-200/90 bg-white shadow-card p-4">
          <div className="text-xs uppercase tracking-wider text-slate-500">
            On-Chain Operations
          </div>
          <div className="mt-1 flex items-baseline gap-2">
            <span className="text-2xl font-extrabold text-slate-950 tabular-nums">
              {history ? history.activities.length : "—"}
            </span>
            <span className="text-xs text-slate-500">verified events</span>
          </div>
          <div className="mt-1.5 flex flex-wrap gap-x-3 gap-y-1 text-[11px] text-slate-600 tabular-nums">
            <span>Rebalances: {history?.totalRebalances ?? 0}</span>
            <span>·</span>
            <span>Merges: {history?.totalConsolidations ?? 0}</span>
          </div>
          <div className="mt-1 text-[11px] text-slate-500 tabular-nums">
            Deposits: {history?.totalDeposits ?? 0} · Withdrawals:{" "}
            {history?.totalWithdrawals ?? 0}
          </div>
        </div>
      </div>

      {/* Main 12-Column Terminal Grid */}
      <div className="grid items-start gap-6 lg:grid-cols-12">
        {/* LEFT COLUMN (8/12): Range Visualizer + User PnL + Activity Feed + Guardrails */}
        <div className="space-y-6 lg:col-span-8">
          {/* 1. Concentrated Range & Dual-Position Liquidity Architecture */}
          <section className="rounded-2xl border border-slate-200/90 bg-white shadow-card p-5 shadow-card">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <div>
                <h2 className="flex items-center gap-2 text-base font-bold text-slate-950">
                  <Layers className="h-4 w-4 text-[#0052FF]" />
                  Concentrated Range &amp; Dual-Position Liquidity Architecture
                </h2>
                <p className="text-xs text-slate-500">
                  Live Spot vs. 30m TWAP anchor across Position #1 (Main Band) &amp;
                  Position #2 (Surplus 1-Tick Limit)
                </p>
              </div>
              <span className="rounded-lg border border-slate-200 bg-slate-100/90 px-2.5 py-1 font-mono text-xs text-slate-600 tabular-nums">
                Spot/TWAP Spread: {rangeTel.twapSpreadBps} bps
              </span>
            </div>

            {/* Price Band Bar */}
            <div className="mt-4 rounded-xl border border-slate-200 bg-slate-50/90 p-4">
              <div className="grid grid-cols-3 text-xs tabular-nums">
                <div>
                  <div className="text-[11px] text-slate-500">Lower Boundary (Min)</div>
                  <div className="mt-0.5 font-mono text-sm font-bold text-slate-900">
                    {vault.isSeeded ? `${minDisplayP.value} ${minDisplayP.unit}` : "Auto on Seed"}
                  </div>
                  <div className="text-[11px] text-rose-700">
                    {formatSignedPct(rangeTel.cushionToMinPct)} from spot
                  </div>
                </div>

                <div className="text-center">
                  <div className="text-[11px] text-cobalt-700">Live Pool Spot Price</div>
                  <div className="mt-0.5 font-mono text-base font-extrabold text-slate-950">
                    {spotP.value}{" "}
                    <span className="text-xs font-normal text-slate-500">
                      {spotP.unit}
                    </span>
                  </div>
                  <div className="text-[11px] text-slate-500">
                    30m TWAP: {twapP.value}
                  </div>
                </div>

                <div className="text-right">
                  <div className="text-[11px] text-slate-500">Upper Boundary (Max)</div>
                  <div className="mt-0.5 font-mono text-sm font-bold text-slate-900">
                    {vault.isSeeded ? `${maxDisplayP.value} ${maxDisplayP.unit}` : "Auto on Seed"}
                  </div>
                  <div className="text-[11px] text-teal-700">
                    {formatSignedPct(rangeTel.cushionToMaxPct)} from spot
                  </div>
                </div>
              </div>

              {/* Visual Track */}
              <div className="relative mt-4 h-4 w-full overflow-hidden rounded-full border border-slate-200 bg-slate-100">
                <div
                  className={`absolute inset-y-0 left-[4%] right-[4%] rounded-full ${
                    !vault.isSeeded
                      ? "bg-slate-200/80"
                      : vault.inRange
                      ? "bg-gradient-to-r from-cobalt-200 via-cobalt-300/80 to-cobalt-200"
                      : "bg-amber-50"
                  }`}
                />
                {vault.isSeeded && (
                  <div
                    style={{ left: `${rangeTel.twapPctInBar}%` }}
                    title={`30m TWAP: ${twapP.value}`}
                    className="absolute inset-y-0 w-1 -translate-x-1/2 bg-amber-500"
                  />
                )}
                <div
                  style={{ left: `${vault.isSeeded ? rangeTel.spotPctInBar : 50}%` }}
                  title={`Live Spot: ${spotP.value}`}
                  className={`absolute inset-y-0 w-2 -translate-x-1/2 rounded-full shadow-lg ${
                    !vault.isSeeded
                      ? "bg-[#0284C7]"
                      : vault.inRange
                      ? "bg-[#0052FF] shadow-cobalt-600/30"
                      : "bg-amber-500 shadow-amber-400/70"
                  }`}
                />
              </div>

              <div className="mt-2 flex flex-wrap items-center justify-between gap-2 text-[11px] text-slate-500">
                <span className="inline-flex items-center gap-3">
                  <span className="inline-flex items-center gap-1">
                    <span className="h-2 w-2 rounded-full bg-[#0052FF]" /> Live Spot
                  </span>
                  <span className="inline-flex items-center gap-1">
                    <span className="h-2 w-2 rounded-full bg-amber-500" /> 30m TWAP Anchor
                  </span>
                </span>
                <span className="font-mono text-slate-500">
                  Ticks [{vault.baseLower}, {vault.baseUpper}] · Spot Tick {vault.spotTick}
                </span>
              </div>
            </div>

            {/* Asset Composition Bar */}
            <div className="mt-4 rounded-xl border border-slate-200/90 bg-slate-50/90 p-3.5">
              <div className="flex items-center justify-between text-xs">
                <span className="text-slate-600">
                  <strong>{vault.symbol0}</strong>:{" "}
                  {formatToken(vault.total0, vault.decimals0, 4)} (
                  {inventorySplit.pct0.toFixed(1)}%)
                </span>
                <span className="text-[11px] text-slate-500">Vault Token Composition</span>
                <span className="text-slate-600">
                  <strong>{vault.symbol1}</strong>:{" "}
                  {formatToken(vault.total1, vault.decimals1, 4)} (
                  {inventorySplit.pct1.toFixed(1)}%)
                </span>
              </div>
              <div className="mt-2 flex h-2 w-full overflow-hidden rounded-full bg-slate-200/80">
                <div
                  style={{ width: `${inventorySplit.pct0}%` }}
                  className="bg-[#0052FF] transition-all"
                />
                <div
                  style={{ width: `${inventorySplit.pct1}%` }}
                  className="bg-[#0284C7] transition-all"
                />
              </div>
            </div>

            {/* 4-Bucket Architecture Cards */}
            <div className="mt-4 grid gap-3 sm:grid-cols-3">
              <div className="rounded-xl border border-slate-200 bg-slate-50/90 p-3">
                <div className="flex items-center justify-between text-xs font-semibold text-slate-950">
                  <span>1. Main Base LP</span>
                  <span className="rounded bg-teal-50 px-1.5 py-0.5 text-[10px] text-teal-700">
                    {vault.liqMain > 0n
                      ? vault.yieldState === 0
                        ? "Staked ($AERO)"
                        : "Unstaked (Fees)"
                      : "Idle"}
                  </span>
                </div>
                <p className="mt-1 text-[11px] leading-relaxed text-slate-500">
                  Centered {halfWidthToPct(vault.halfWidthTicks)} ~50/50 band{" "}
                  {vault.yieldState === 0
                    ? "staked in CLGauge earning 100% of $AERO emissions."
                    : "unstaked in FEE_EARNING mode collecting direct swap fees."}
                </p>
              </div>

              <div className="rounded-xl border border-slate-200 bg-slate-50/90 p-3">
                <div className="flex items-center justify-between text-xs font-semibold text-slate-950">
                  <span>2. 1-Tick Limit LP</span>
                  <span
                    className={`rounded px-1.5 py-0.5 text-[10px] ${
                      vault.liqLimit > 0n
                        ? "bg-cobalt-50 text-cobalt-700"
                        : "bg-slate-200/80 text-slate-500"
                    }`}
                  >
                    {vault.liqLimit > 0n ? "Active Order" : "0% Surplus"}
                  </span>
                </div>
                <p className="mt-1 text-[11px] leading-relaxed text-slate-500">
                  Deploys any post-rerange single-sided leftover into a 1-tick limit
                  order earning swap fees instead of sitting idle.
                </p>
              </div>

              <div className="rounded-xl border border-slate-200 bg-slate-50/90 p-3">
                <div className="flex items-center justify-between text-xs font-semibold text-slate-950">
                  <span>3. Staging Buffer</span>
                  <span
                    className={`rounded px-1.5 py-0.5 text-[10px] ${
                      vault.liqStaging > 0n
                        ? "bg-amber-50 text-amber-700"
                        : "bg-slate-200/80 text-slate-500"
                    }`}
                  >
                    {vault.liqStaging > 0n ? "Pending Merge" : "Merged"}
                  </span>
                </div>
                <p className="mt-1 text-[11px] leading-relaxed text-slate-500">
                  Accepts mid-cycle deposits safely without resetting gauge lockups, then
                  consolidates into Main NFT seamlessly.
                </p>
              </div>
            </div>
          </section>

          {/* 2. User Portfolio, Cost Basis & Strategy vs. HODL Card */}
          <section className="rounded-2xl border border-slate-200/90 bg-white shadow-card p-5 shadow-card">
            <div className="flex flex-wrap items-center justify-between gap-3">
              <div>
                <h2 className="flex items-center gap-2 text-base font-bold text-slate-950">
                  <TrendingUp className="h-4 w-4 text-[#0052FF]" />
                  Portfolio Position, Cost Basis &amp; Strategy vs. HODL
                </h2>
                <p className="text-xs text-slate-500">
                  100% serverless PnL computed directly from Base Mainnet event logs +{" "}
                  <code className="font-mono">VaultLens</code>
                </p>
              </div>

              {/* Wallet / Read-Only Watch Controls */}
              <div className="flex flex-wrap items-center gap-2 text-xs">
                {watchedAddress && !isConnected && (
                  <span className="inline-flex items-center gap-1.5 rounded-lg border border-cobalt-200 bg-cobalt-50 px-2.5 py-1 text-cobalt-800">
                    <Eye className="h-3.5 w-3.5" />
                    Previewing {shortAddr(watchedAddress)}
                    <button
                      type="button"
                      onClick={() => onSetWatchedAddress(null)}
                      className="ml-1 text-slate-500 underline hover:text-slate-950"
                    >
                      Clear
                    </button>
                  </span>
                )}
              </div>
            </div>

            {!userPerf ? (
              <div className="mt-4 rounded-xl border border-slate-200 bg-slate-50/90 p-5">
                <p className="text-xs text-slate-600">
                  Connect your browser wallet to track live position PnL, cost basis, and
                  $AERO rewards — or paste any Base wallet address below to inspect
                  read-only:
                </p>
                <form
                  onSubmit={(e) => {
                    e.preventDefault();
                    if (isAddress(customWatchInput.trim())) {
                      onSetWatchedAddress(customWatchInput.trim() as Address);
                      setCustomWatchInput("");
                    }
                  }}
                  className="mt-3 flex flex-wrap gap-2"
                >
                  <input
                    type="text"
                    value={customWatchInput}
                    onChange={(e) => setCustomWatchInput(e.target.value)}
                    placeholder="0x… Inspect any Base wallet read-only"
                    className="min-w-[240px] flex-1 rounded-xl border border-slate-300 bg-white px-3 py-2 font-mono text-xs text-slate-950 outline-none focus:border-[#0052FF]"
                  />
                  <button
                    type="submit"
                    disabled={!isAddress(customWatchInput.trim())}
                    className="rounded-xl bg-slate-200/80 px-4 py-2 text-xs font-semibold text-slate-950 hover:bg-slate-200 disabled:opacity-40"
                  >
                    Inspect Wallet
                  </button>
                </form>
              </div>
            ) : !userPerf.hasHistoricalOrLiveActivity ? (
              <div className="mt-4 rounded-xl border border-slate-200 bg-slate-50/90 p-5 text-xs text-slate-500">
                No deposits or historical activity found in this vault yet for{" "}
                <span className="font-mono text-slate-800">
                  {shortAddr(userPerf.userAddress)}
                </span>
                . Use the panel on the right to Zap or Deposit!
              </div>
            ) : (
              <div className="mt-4 space-y-3">
                <div className="grid gap-3 sm:grid-cols-2">
                  {/* Box 1: Live Value & Mode */}
                  <div className="rounded-xl border border-slate-200 bg-slate-50/90 p-3.5">
                    <div className="flex items-center justify-between text-xs text-slate-500">
                      <span>Current Live Position</span>
                      <span
                        className={`rounded-full px-2 py-0.5 text-[10px] font-semibold ${
                          userIsAuto
                            ? "bg-teal-50 text-teal-700"
                            : hasCorePos
                            ? "bg-cobalt-50 text-cobalt-700"
                            : "bg-slate-200/80 text-slate-500"
                        }`}
                      >
                        {userIsAuto
                          ? "Auto-Compound ON"
                          : hasCorePos
                          ? "Raw $AERO OFF"
                          : "Exited"}
                      </span>
                    </div>
                    <div className="mt-1 text-xl font-extrabold text-slate-950 tabular-nums">
                      {formatUsd(vault.userPositionUsdX18)}
                    </div>
                    <div className="mt-1 font-mono text-[11px] text-slate-600 tabular-nums">
                      {formatToken(vault.userAmount0, vault.decimals0, 5)} {vault.symbol0}{" "}
                      + {formatToken(vault.userAmount1, vault.decimals1, 4)}{" "}
                      {vault.symbol1}
                    </div>
                    {hasAnyPos && isConnected && (
                      <button
                        type="button"
                        disabled={busyAction !== null}
                        onClick={() =>
                          actionHandlers.onToggleAutoCompound(
                            vault,
                            hasCorePos && !userIsAuto ? true : !userIsAuto,
                            hasCorePos && !userIsAuto
                              ? vault.userCoreShares
                              : vault.userAutoShares
                          )
                        }
                        className="mt-2 inline-flex items-center gap-1 rounded-lg border border-slate-300 bg-slate-100 px-2.5 py-1 text-[11px] font-semibold text-slate-800 hover:border-cobalt-200 hover:text-cobalt-800 disabled:opacity-40"
                      >
                        <RefreshCw className="h-3 w-3" />
                        1-Click Switch to {userIsAuto ? "OFF (Raw $AERO)" : "ON (Compound)"}
                      </button>
                    )}
                  </div>

                  {/* Box 2: Strategy vs Token HODL */}
                  <div className="rounded-xl border border-slate-200 bg-slate-50/90 p-3.5">
                    <div className="flex items-center justify-between text-xs text-slate-500">
                      <span>Strategy vs. 50/50 Token HODL</span>
                      <span
                        className={`rounded-full px-2 py-0.5 font-mono text-[11px] font-semibold ${
                          userPerf.hodlComparisonUsd >= -0.005
                            ? "bg-teal-50 text-teal-700"
                            : "bg-amber-50 text-amber-700"
                        }`}
                      >
                        {formatSignedPct(userPerf.hodlComparisonPct)}
                      </span>
                    </div>
                    <div
                      className={`mt-1 text-xl font-extrabold tabular-nums ${
                        userPerf.hodlComparisonUsd >= -0.005
                          ? "text-[#0052FF]"
                          : "text-amber-700"
                      }`}
                    >
                      {formatSignedUsd(userPerf.hodlComparisonUsd)}
                    </div>
                    <div className="mt-1 text-[11px] text-slate-500 tabular-nums">
                      Total Strategy Value:{" "}
                      <strong className="text-slate-800">
                        {formatUsdNumber(userPerf.totalStrategyValueUsd)}
                      </strong>{" "}
                      vs HODL{" "}
                      <strong className="text-slate-800">
                        {formatUsdNumber(userPerf.depositedAtCurrentPricesUsd)}
                      </strong>
                    </div>
                  </div>

                  {/* Box 3: Gross Deposited & Withdrawn */}
                  <div className="rounded-xl border border-slate-200 bg-slate-50/90 p-3.5 text-xs">
                    <div className="text-slate-500">
                      Cumulative Flows ({userPerf.depositCount} in ·{" "}
                      {userPerf.withdrawCount} out)
                    </div>
                    <div className="mt-1.5 space-y-1 font-mono text-[11px] tabular-nums">
                      <div className="flex justify-between text-slate-600">
                        <span className="font-sans text-slate-500">Deposited:</span>
                        <span>
                          {formatToken(userPerf.deposited0, vault.decimals0, 4)}{" "}
                          {vault.symbol0} +{" "}
                          {formatToken(userPerf.deposited1, vault.decimals1, 3)}{" "}
                          {vault.symbol1} (
                          {formatUsdNumber(userPerf.depositedAtCurrentPricesUsd)})
                        </span>
                      </div>
                      <div className="flex justify-between text-slate-600">
                        <span className="font-sans text-slate-500">Withdrawn:</span>
                        <span>
                          {formatToken(userPerf.withdrawn0, vault.decimals0, 4)}{" "}
                          {vault.symbol0} +{" "}
                          {formatToken(userPerf.withdrawn1, vault.decimals1, 3)}{" "}
                          {vault.symbol1} (
                          {formatUsdNumber(userPerf.withdrawnAtCurrentPricesUsd)})
                        </span>
                      </div>
                    </div>
                  </div>

                  {/* Box 4: $AERO Yield Breakdown */}
                  <div className="rounded-xl border border-slate-200 bg-slate-50/90 p-3.5 text-xs">
                    <div className="flex items-center justify-between text-slate-500">
                      <span>Direct $AERO Streamed</span>
                      {userIsAuto && (
                        <span className="text-[10px] text-teal-700">
                          + Auto-Compounding in acALM ({shareMult.label})
                        </span>
                      )}
                    </div>
                    <div className="mt-1.5 space-y-1 font-mono text-[11px] tabular-nums">
                      <div className="flex justify-between text-slate-600">
                        <span className="font-sans text-slate-500">Claimed to Wallet:</span>
                        <span>{formatToken(userPerf.claimedAero, 18, 4)} $AERO</span>
                      </div>
                      <div className="flex items-center justify-between text-cobalt-700">
                        <span className="font-sans text-slate-500">Claimable Now:</span>
                        <span className="flex items-center gap-2">
                          <strong>{formatToken(userPerf.pendingAero, 18, 4)} $AERO</strong>
                          {isConnected && userPerf.pendingAero > 0n && (
                            <button
                              type="button"
                              disabled={busyAction !== null}
                              onClick={() => onClaimAero(vault)}
                              className="inline-flex items-center gap-1 rounded bg-cobalt-50 px-2 py-0.5 font-sans text-[10px] font-semibold text-cobalt-800 hover:bg-cobalt-50"
                            >
                              <Coins className="h-3 w-3" /> Claim
                            </button>
                          )}
                        </span>
                      </div>
                    </div>
                  </div>
                </div>
              </div>
            )}
          </section>

          {/* 3. Live On-Chain Activity & Rebalance Feed */}
          <section className="rounded-2xl border border-slate-200/90 bg-white shadow-card p-5 shadow-card">
            <div className="flex flex-wrap items-center justify-between gap-3">
              <div>
                <h2 className="flex items-center gap-2 text-base font-bold text-slate-950">
                  <History className="h-4 w-4 text-[#0052FF]" />
                  Verified On-Chain Activity &amp; Rebalance Log
                </h2>
                <p className="text-xs text-slate-500">
                  Every deposit, withdrawal, $AERO compound, and range rebalance directly
                  from Base blocks{" "}
                  {history ? `#${history.scannedFromBlock.toString()} → head` : ""}
                </p>
              </div>

              <div className="inline-flex flex-wrap gap-1 rounded-xl border border-slate-200 bg-slate-100/90 p-1 text-xs">
                {(
                  [
                    { id: "all", label: `All (${history?.activities.length ?? 0})` },
                    {
                      id: "strategy",
                      label: `Keeper Ops (${
                        (history?.totalRebalances ?? 0) +
                        (history?.totalHarvests ?? 0) +
                        (history?.totalConsolidations ?? 0)
                      })`
                    },
                    {
                      id: "user",
                      label: `Deposits/Exits (${
                        (history?.totalDeposits ?? 0) + (history?.totalWithdrawals ?? 0)
                      })`
                    },
                    ...(activeInspectAddr
                      ? [{ id: "mine", label: "My Wallet" }]
                      : [])
                  ] as const
                ).map((tabItem) => (
                  <button
                    key={tabItem.id}
                    type="button"
                    onClick={() => setActivityFilter(tabItem.id as any)}
                    className={`rounded-lg px-2.5 py-1 font-medium transition ${
                      activityFilter === tabItem.id
                        ? "bg-[#0052FF] text-white"
                        : "text-slate-500 hover:text-slate-800"
                    }`}
                  >
                    {tabItem.label}
                  </button>
                ))}
              </div>
            </div>

            {loadingHistory && !history ? (
              <div className="mt-4 space-y-2">
                {[0, 1, 2, 3].map((i) => (
                  <div
                    key={i}
                    className="h-12 animate-pulse rounded-xl border border-slate-200 bg-slate-50"
                  />
                ))}
              </div>
            ) : filteredActivities.length === 0 ? (
              <div className="mt-4 rounded-xl border border-slate-200 bg-slate-50/90 p-6 text-center text-xs text-slate-500">
                No matching on-chain events in this filter yet.
              </div>
            ) : (
              <div className="mt-4 max-h-96 space-y-2 overflow-y-auto pr-1">
                {filteredActivities.slice(0, 60).map((item) => (
                  <div
                    key={item.id}
                    className="flex flex-wrap items-center justify-between gap-2 rounded-xl border border-slate-200/90 bg-slate-50/90 px-3.5 py-2.5 text-xs transition hover:border-slate-300"
                  >
                    <div className="flex flex-wrap items-center gap-2.5">
                      {renderActivityBadge(item)}
                      {renderActivitySummary(item)}
                    </div>

                    <div className="flex items-center gap-3 text-[11px] text-slate-500 tabular-nums">
                      {item.actor !== "0x0000000000000000000000000000000000000000" && (
                        <span className="hidden font-mono text-slate-500 sm:inline">
                          {shortAddr(item.actor)}
                        </span>
                      )}
                      <span>{formatRelativeBlockAge(item.blockNumber, latestBlock)}</span>
                      <a
                        href={`https://basescan.org/tx/${item.txHash}`}
                        target="_blank"
                        rel="noopener noreferrer"
                        className="inline-flex items-center gap-0.5 font-mono text-[#0052FF] hover:underline"
                      >
                        #{item.blockNumber.toString()} <ArrowUpRight className="h-3 w-3" />
                      </a>
                    </div>
                  </div>
                ))}
              </div>
            )}
          </section>

          {/* 4. Immutable Strategy & Security Spec Sheet */}
          <section className="rounded-2xl border border-slate-200/90 bg-white shadow-card p-5 shadow-card">
            <h2 className="flex items-center gap-2 text-base font-bold text-slate-950">
              <ShieldCheck className="h-4 w-4 text-[#0052FF]" />
              Immutable Smart Contract Parameters &amp; Safety Invariants
            </h2>
            <div className="mt-3 grid gap-3 text-xs sm:grid-cols-2">
              <div className="space-y-2 rounded-xl border border-slate-200 bg-slate-50/90 p-3.5">
                <div className="flex justify-between">
                  <span className="text-slate-500">Concentrated Half-Width</span>
                  <span className="font-mono text-slate-800">
                    {vault.halfWidthTicks} ticks ({halfWidthToPct(vault.halfWidthTicks)})
                  </span>
                </div>
                <div className="flex justify-between">
                  <span className="text-slate-500">Anti-Wick TWAP Window</span>
                  <span className="font-mono text-slate-800">
                    {vault.twapWindow}s ({Math.round(vault.twapWindow / 60)}m)
                  </span>
                </div>
                <div className="flex justify-between">
                  <span className="text-slate-500">Rebalance Cooldown</span>
                  <span className="font-mono text-slate-800">
                    {vault.cooldown}s ({Math.round(vault.cooldown / 60)}m)
                  </span>
                </div>
                <div className="flex justify-between">
                  <span className="text-slate-500">Max Swap / Dutch Cap</span>
                  <span className="font-mono text-slate-800">
                    {(vault.maxSwapBps / 100).toFixed(1)}% /{" "}
                    {(vault.maxSlippageBps / 100).toFixed(2)}%
                  </span>
                </div>
              </div>

              <div className="space-y-2 rounded-xl border border-slate-200 bg-slate-50/90 p-3.5">
                <div className="flex justify-between">
                  <span className="text-slate-500">Mgmt / Perf / Exit Fees</span>
                  <span className="font-mono font-semibold text-[#0052FF]">
                    0.00% / 0.00% / 0.00%
                  </span>
                </div>
                <div className="flex justify-between">
                  <span className="text-slate-500">Admin / Upgrade Keys</span>
                  <span className="font-mono font-semibold text-[#0052FF]">
                    None (0x000…000)
                  </span>
                </div>
                <div className="flex justify-between">
                  <span className="text-slate-500">Oracle Share Pricing</span>
                  <span className="font-mono text-slate-800">
                    Oracle-Free Pro-Rata (INV-02)
                  </span>
                </div>
                <div className="flex justify-between">
                  <span className="text-slate-500">Withdrawal Availability</span>
                  <span className="inline-flex items-center gap-1 font-semibold text-cobalt-700">
                    <LockOpen className="h-3 w-3" /> 24/7 Unconditional
                  </span>
                </div>
              </div>
            </div>
          </section>
        </div>

        {/* RIGHT STICKY COLUMN (4/12): Inline Execution Terminal */}
        <div className="lg:sticky lg:top-24 lg:col-span-4">
          <div className="rounded-2xl border border-slate-200/90 bg-white/95 p-5 shadow-card">
            <div className="mb-3 flex items-center justify-between">
              <div className="flex items-center gap-2 text-sm font-bold text-slate-950">
                <Sparkles className="h-4 w-4 text-[#0052FF]" />
                Execute on {vault.symbol0}/{vault.symbol1}
              </div>
              <span className="inline-flex items-center gap-1 text-[11px] text-[#0052FF]">
                <CheckCircle2 className="h-3 w-3" /> 0% Fee
              </span>
            </div>

            <VaultActionPanel
              vault={vault}
              initialTab="deposit"
              isConnected={isConnected}
              busyAction={busyAction}
              compact
              {...actionHandlers}
            />
          </div>
        </div>
      </div>
    </div>
  );
};
