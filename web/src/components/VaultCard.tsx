import React from "react";
import {
  Activity,
  ArrowUpRight,
  BarChart3,
  CheckCircle2,
  Coins,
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
  formatShareMultiplier,
  formatSignedPct,
  formatSignedUsd,
  formatTickPrice,
  formatToken,
  formatUsd,
  halfWidthToPct,
  shortAddr
} from "../utils/format";
import type { UserVaultPerformance, VaultHistorySummary } from "../utils/vaultHistory";

interface VaultCardProps {
  vault: VaultSummaryData;
  history?: VaultHistorySummary | null;
  userPerf?: UserVaultPerformance | null;
  isMetaCandidate?: boolean;
  isMetaActiveTarget?: boolean;
  hasActivePositionView: boolean;
  isConnected: boolean;
  busyAction: string | null;
  onOpenModal: (vault: VaultSummaryData, initialTab: "deposit" | "withdraw" | "keeper") => void;
  onOpenDetail: (vault: VaultSummaryData) => void;
  onQuickToggleAutoCompound: (vault: VaultSummaryData, enableAuto: boolean) => void;
  onQuickClaimAero: (vault: VaultSummaryData) => void;
}

export const VaultCard: React.FC<VaultCardProps> = ({
  vault,
  history,
  userPerf,
  isMetaCandidate = false,
  isMetaActiveTarget = false,
  hasActivePositionView,
  isConnected,
  busyAction,
  onOpenModal,
  onOpenDetail,
  onQuickToggleAutoCompound,
  onQuickClaimAero
}) => {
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

  const rangeTel = computeRangeTelemetry(vault);
  const minDisplayP = rangeTel.isInvertedDisplay ? upperP : lowerP;
  const maxDisplayP = rangeTel.isInvertedDisplay ? lowerP : upperP;

  const isAeroState = vault.yieldState === 0;
  const hasCorePos = vault.userCoreShares > 0n;
  const hasAutoPos = vault.userAutoShares > 0n;
  const hasAnyPos = vault.userEffectiveCoreShares > 0n;
  const userIsAuto = hasAutoPos && vault.userAutoShares >= vault.userCoreShares;
  const isTier1 = vault.oracleTier === 0;

  const shareMult = formatShareMultiplier(vault.autoSharePriceX18);
  const minSeedUsd = estimateInitialSeedMinUsd(vault);

  return (
    <div className="group relative flex flex-col justify-between rounded-2xl border border-slate-200/90 bg-white p-5 shadow-card transition-all hover:border-cobalt-400 hover:shadow-card-hover">
      {/* Top Header */}
      <div>
        <div className="flex items-start justify-between gap-3">
          <button
            type="button"
            onClick={() => onOpenDetail(vault)}
            className="text-left transition group-hover:opacity-95"
            title="Open Detailed Vault Analytics & History"
          >
            <div className="flex items-center gap-2.5">
              <div className="flex -space-x-1.5">
                <span className="flex h-8 w-8 items-center justify-center rounded-full border-2 border-white bg-gradient-to-br from-[#0052FF] to-sky-500 text-xs font-bold text-white shadow-sm">
                  {vault.symbol0.slice(0, 3)}
                </span>
                <span className="flex h-8 w-8 items-center justify-center rounded-full border-2 border-white bg-gradient-to-br from-[#0B1D4A] to-slate-700 text-xs font-bold text-white shadow-sm">
                  {vault.symbol1.slice(0, 3)}
                </span>
              </div>
              <div>
                <h3 className="flex items-center gap-1.5 text-lg font-extrabold tracking-tight text-slate-950 group-hover:text-[#0052FF]">
                  <span>
                    {vault.symbol0} / {vault.symbol1}
                  </span>
                  <span className="rounded-md border border-cobalt-200 bg-cobalt-50 px-1.5 py-0.5 font-mono text-xs font-bold text-cobalt-700">
                    CL{vault.tickSpacing}
                  </span>
                  <ArrowUpRight className="h-4 w-4 text-slate-400 transition group-hover:translate-x-0.5 group-hover:-translate-y-0.5 group-hover:text-[#0052FF]" />
                </h3>
                <div className="flex flex-wrap items-center gap-1.5 text-[11px] text-slate-500">
                  <span>{(vault.poolFeePips / 10_000).toFixed(2)}% Pool</span>
                  <span>•</span>
                  <span className="font-semibold text-cobalt-700">
                    {halfWidthToPct(vault.halfWidthTicks)} Band
                  </span>
                </div>
              </div>
            </div>
          </button>

          <div className="flex flex-col items-end gap-1">
            {isMetaActiveTarget ? (
              <span className="inline-flex items-center gap-1 rounded-full bg-[#0052FF] px-2.5 py-0.5 text-[11px] font-bold text-white shadow-sm">
                <Sparkles className="h-3 w-3 text-amber-300" /> Auto-Pilot Active
              </span>
            ) : vault.isFlagship || isMetaCandidate ? (
              <span className="inline-flex items-center gap-1 rounded-full border border-cobalt-200 bg-cobalt-50 px-2.5 py-0.5 text-[11px] font-semibold text-cobalt-700">
                <Sparkles className="h-3 w-3" />{" "}
                {isMetaCandidate && !vault.isFlagship ? "Twin Flagship" : "Flagship"}
              </span>
            ) : (
              <span className="inline-flex items-center gap-1 rounded-full border border-slate-200 bg-slate-100 px-2.5 py-0.5 text-[11px] font-semibold text-slate-600">
                Community
              </span>
            )}
            <span
              className={`inline-flex items-center gap-1 rounded-full px-2 py-0.5 text-[10px] font-semibold ${
                isTier1
                  ? "border border-teal-200 bg-teal-50 text-teal-800"
                  : "border border-amber-200 bg-amber-50 text-amber-800"
              }`}
            >
              <ShieldCheck className="h-2.5 w-2.5" />
              {isTier1 ? "Tier 1 · Chainlink + TWAP" : "Tier 2 · Dual-TWAP"}
            </span>
          </div>
        </div>

        {/* Metrics Grid */}
        <div className="mt-4 grid grid-cols-2 gap-3 rounded-xl border border-slate-200/80 bg-slate-50/80 p-3.5">
          <div>
            <div className="text-[11px] font-semibold uppercase tracking-wider text-slate-500">
              Active Net APR
            </div>
            <div className="mt-0.5 text-2xl font-extrabold text-[#0052FF] tabular-nums">
              {formatApr(vault.netAprBps)}
            </div>
            <div className="mt-1 flex flex-wrap items-center gap-1.5 text-[11px] text-slate-500 tabular-nums">
              <span>$AERO: {formatApr(vault.aeroAprBps)}</span>
              <span>·</span>
              <span>Fees: {formatApr(vault.feeAprBps)}</span>
            </div>
          </div>

          <div className="border-l border-slate-200/90 pl-3">
            <div className="flex items-center justify-between gap-1">
              <span className="text-[11px] font-semibold uppercase tracking-wider text-slate-500">
                Vault TVL
              </span>
              {shareMult.boostPct > 0.01 && (
                <span
                  title="Self-Compounding (acALM) share value multiplier from harvested $AERO"
                  className="inline-flex items-center gap-0.5 rounded bg-teal-50 px-1.5 py-0.5 font-mono text-[10px] font-bold text-teal-700"
                >
                  <TrendingUp className="h-2.5 w-2.5" />
                  {shareMult.label}
                </span>
              )}
            </div>
            <div className="mt-0.5 text-xl font-extrabold text-slate-950 tabular-nums">
              {formatUsd(vault.tvlUsdX18, true)}
            </div>
            <div className="mt-1 text-[11px] text-slate-500 tabular-nums">
              24h Vol: {formatUsd(vault.poolVolume24hUsdX18, true)}
            </div>
          </div>
        </div>

        {/* Dynamic Yield State + Health Pill */}
        <div className="mt-3 flex flex-wrap items-center justify-between gap-2 text-xs">
          <div
            className={`inline-flex items-center gap-1.5 rounded-lg border px-2.5 py-1 font-semibold ${
              isAeroState
                ? "border-cobalt-200 bg-cobalt-50/80 text-cobalt-800"
                : "border-indigo-200 bg-indigo-50 text-indigo-800"
            }`}
          >
            <Zap className="h-3.5 w-3.5" />
            {isAeroState ? "Staked · Earning $AERO" : "Unstaked · Swap Fees"}
          </div>

          <div
            className={`inline-flex items-center gap-1.5 rounded-lg border px-2.5 py-1 font-semibold ${
              !vault.isSeeded
                ? "border-slate-200 bg-slate-100 text-slate-600"
                : vault.inRange
                ? "border-teal-200 bg-teal-50 text-teal-800"
                : "border-amber-300 bg-amber-50 text-amber-800"
            }`}
          >
            <span
              className={`h-2 w-2 rounded-full ${
                !vault.isSeeded
                  ? "bg-slate-400"
                  : vault.inRange
                  ? "animate-pulse bg-teal-600"
                  : "animate-ping bg-amber-500"
              }`}
            />
            {!vault.isSeeded
              ? `Unseeded (Min ~$${minSeedUsd})`
              : vault.inRange
              ? "In Range"
              : "Out of Range"}
          </div>
        </div>

        {/* Concentrated Range Visualizer with Edge Cushions & TWAP Pin */}
        <div className="mt-3.5 rounded-xl border border-slate-200/80 bg-slate-50/70 p-3">
          <div className="flex items-center justify-between text-[11px] text-slate-500 tabular-nums">
            <span>
              Min:{" "}
              <strong className="text-slate-900">
                {vault.isSeeded ? minDisplayP.value : "Auto"}
              </strong>
            </span>
            <span className="font-bold text-cobalt-700">
              Spot: {spotP.value} <span className="font-normal text-slate-400">{spotP.unit}</span>
            </span>
            <span>
              Max:{" "}
              <strong className="text-slate-900">
                {vault.isSeeded ? maxDisplayP.value : "Auto"}
              </strong>
            </span>
          </div>

          <div className="relative mt-2 h-2.5 w-full overflow-hidden rounded-full bg-slate-200/90">
            <div
              className={`absolute inset-y-0 left-[6%] right-[6%] rounded-full ${
                !vault.isSeeded
                  ? "bg-slate-300/60"
                  : vault.inRange
                  ? "bg-gradient-to-r from-cobalt-200 via-cobalt-300/80 to-cobalt-200"
                  : "bg-amber-200"
              }`}
            />
            {vault.isSeeded && (
              <div
                style={{ left: `${rangeTel.twapPctInBar}%` }}
                title="30m TWAP Fair Center"
                className="absolute top-0 h-full w-1 -translate-x-1/2 bg-amber-500"
              />
            )}
            <div
              style={{ left: `${vault.isSeeded ? rangeTel.spotPctInBar : 50}%` }}
              title="Live Pool Spot Price"
              className={`absolute top-0 h-full w-1.5 -translate-x-1/2 rounded-full shadow-sm ${
                !vault.isSeeded
                  ? "bg-cobalt-500"
                  : vault.inRange
                  ? "bg-[#0052FF]"
                  : "bg-amber-600"
              }`}
            />
          </div>

          <div className="mt-1.5 flex items-center justify-between text-[10px] font-medium text-slate-500 tabular-nums">
            <span>{formatSignedPct(rangeTel.cushionToMinPct)} to lower</span>
            <span>
              {history
                ? `${history.totalRebalances} re-centers · ${history.totalHarvests} harvests`
                : `TWAP Δ ${rangeTel.twapSpreadBps} bps`}
            </span>
            <span>{formatSignedPct(rangeTel.cushionToMaxPct)} to upper</span>
          </div>
        </div>

        {/* User Position & Instant Self-Compounding Toggle */}
        <div className="mt-3.5 rounded-xl border border-slate-200/90 bg-slate-50/75 p-3">
          <div className="flex items-center justify-between gap-2">
            <div>
              <div className="flex items-center gap-1.5 text-[11px] font-medium text-slate-500">
                <span>Your Position (0% Fee)</span>
                {userPerf && userPerf.hasHistoricalOrLiveActivity && (
                  <span
                    title="Strategy Value (Live + Withdrawn + $AERO) vs holding deposited tokens"
                    className={`rounded px-1.5 py-0.2 font-mono text-[10px] font-bold ${
                      userPerf.hodlComparisonUsd >= -0.005
                        ? "bg-teal-100 text-teal-800"
                        : "bg-amber-100 text-amber-800"
                    }`}
                  >
                    {formatSignedUsd(userPerf.hodlComparisonUsd)} vs HODL
                  </span>
                )}
              </div>
              <div className="text-base font-extrabold text-slate-950 tabular-nums">
                {hasActivePositionView && hasAnyPos
                  ? formatUsd(vault.userPositionUsdX18)
                  : "$0.00"}
              </div>
              {hasActivePositionView && hasAnyPos && (
                <div className="text-[11px] text-slate-500 tabular-nums">
                  {formatToken(vault.userAmount0, vault.decimals0, 4)} {vault.symbol0} +{" "}
                  {formatToken(vault.userAmount1, vault.decimals1, 4)} {vault.symbol1}
                </div>
              )}
            </div>

            {/* Self-Compounding Toggle Pill */}
            <div className="flex flex-col items-end gap-1">
              <span className="text-[10px] font-semibold uppercase tracking-wider text-slate-400">
                Self-Compounding
              </span>
              <button
                type="button"
                disabled={!isConnected || !hasAnyPos || busyAction !== null}
                onClick={() =>
                  onQuickToggleAutoCompound(
                    vault,
                    hasCorePos && !userIsAuto ? true : !userIsAuto
                  )
                }
                title={
                  hasAnyPos
                    ? "1-Click wrap/unwrap between CoreVault (OFF) & Self-Compounding Vault (ON) with 0% swap slippage"
                    : "Deposit first, or select Self-Compounding ON/OFF during deposit"
                }
                className={`inline-flex items-center gap-1.5 rounded-full border px-2.5 py-1 text-xs font-bold transition ${
                  userIsAuto
                    ? "border-teal-300 bg-teal-50 text-teal-800 hover:bg-teal-100"
                    : hasCorePos
                    ? "border-slate-300 bg-white text-slate-700 hover:border-cobalt-400"
                    : "cursor-default border-slate-200 bg-white text-slate-400"
                }`}
              >
                <RefreshCw className="h-3 w-3" />
                {userIsAuto
                  ? "ON · Compounding"
                  : hasCorePos
                  ? "OFF · Streaming $AERO"
                  : "ON / OFF Ready"}
              </button>
            </div>
          </div>

          {/* Claimable Raw $AERO Strip */}
          {hasActivePositionView && vault.userPendingAero > 0n && (
            <div className="mt-2.5 flex items-center justify-between border-t border-slate-200/80 pt-2 text-xs">
              <span className="flex items-center gap-1.5 font-medium text-cobalt-700 tabular-nums">
                <Coins className="h-3.5 w-3.5 text-amber-500" />
                Claimable:{" "}
                <strong>{formatToken(vault.userPendingAero, 18, 4)} $AERO</strong>
              </span>
              <button
                type="button"
                disabled={!isConnected || busyAction !== null}
                onClick={() => onQuickClaimAero(vault)}
                className="rounded-lg bg-cobalt-100 px-2.5 py-1 text-[11px] font-bold text-cobalt-800 hover:bg-cobalt-200 disabled:opacity-50"
              >
                Claim $AERO
              </button>
            </div>
          )}
        </div>
      </div>

      {/* Action Buttons & Vault Details Trigger */}
      <div className="mt-4 pt-1">
        {(vault.canRebalance || vault.canHarvest || vault.canConsolidate) && (
          <button
            type="button"
            onClick={() => onOpenModal(vault, "keeper")}
            className="mb-2.5 flex w-full items-center justify-between gap-2 rounded-xl border border-amber-300 bg-amber-50 px-3 py-1.5 text-xs text-amber-900 hover:bg-amber-100"
          >
            <span className="flex items-center gap-1.5 truncate font-semibold">
              <Activity className="h-3.5 w-3.5 shrink-0 text-amber-600" />
              <span className="truncate">
                Keeper Ready (
                {vault.canRebalance
                  ? "Re-Center"
                  : vault.canHarvest
                  ? "Self-Compound"
                  : "Consolidate"}
                )
              </span>
            </span>
            <span className="shrink-0 whitespace-nowrap font-bold underline">Execute →</span>
          </button>
        )}

        <div className="grid grid-cols-3 gap-2">
          <button
            type="button"
            onClick={() => onOpenModal(vault, "deposit")}
            className="col-span-2 inline-flex items-center justify-center gap-1.5 rounded-xl bg-[#0052FF] px-4 py-2.5 text-sm font-bold text-white shadow-md shadow-cobalt-600/20 transition hover:bg-[#003ECC]"
          >
            Deposit / Zap
          </button>
          <button
            type="button"
            onClick={() => onOpenModal(vault, "withdraw")}
            className="inline-flex items-center justify-center gap-1 rounded-xl border border-slate-300 bg-white px-3 py-2.5 text-sm font-bold text-slate-700 transition hover:border-slate-400 hover:bg-slate-50"
          >
            Withdraw
          </button>
        </div>

        <button
          type="button"
          onClick={() => onOpenDetail(vault)}
          className="mt-2 flex w-full items-center justify-center gap-1.5 rounded-xl border border-slate-200 bg-slate-50 py-2 text-xs font-bold text-slate-700 transition hover:border-cobalt-300 hover:bg-cobalt-50/70 hover:text-cobalt-800"
        >
          <BarChart3 className="h-3.5 w-3.5 text-[#0052FF]" />
          Vault Analytics, Range &amp; On-Chain History →
        </button>

        <div className="mt-2.5 flex items-center justify-between text-[11px] text-slate-500">
          <span className="inline-flex items-center gap-1 font-medium">
            <CheckCircle2 className="h-3 w-3 text-teal-600" /> 0% Fee · Always-Open Exit
          </span>
          <a
            href={`https://basescan.org/address/${vault.coreVault}`}
            target="_blank"
            rel="noopener noreferrer"
            className="inline-flex items-center gap-0.5 font-mono hover:text-cobalt-700"
          >
            {shortAddr(vault.coreVault)} <ArrowUpRight className="h-3 w-3" />
          </a>
        </div>
      </div>
    </div>
  );
};
