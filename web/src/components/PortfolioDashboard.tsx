import React, { useEffect, useMemo, useRef, useState } from "react";
import { type Address, formatEther, formatUnits, isAddress, zeroAddress } from "viem";
import {
  Activity,
  ArrowUpRight,
  BarChart3,
  Coins,
  ExternalLink,
  Eye,
  Layers,
  PieChart,
  RefreshCw,
  Sparkles,
  TrendingUp,
  Wallet,
  Zap
} from "lucide-react";
import type { ProtocolConnectionSettings } from "../config/network";
import {
  type VaultSummaryData,
  computeRangeTelemetry,
  formatApr,
  formatRelativeBlockAge,
  formatShareMultiplier,
  formatSignedPct,
  formatSignedUsd,
  formatTickPrice,
  formatToken,
  formatUsd,
  formatUsdNumber,
  shortAddr,
  tokenRawToUsd
} from "../utils/format";
import {
  META_CANDIDATE_META,
  type MetaVaultHistorySummary,
  type MetaVaultSnapshotData,
  type UserMetaPerformance,
  estimateMetaWithdrawUsdc
} from "../utils/metaVaultHistory";
import {
  type PortfolioSeriesPoint,
  type PortfolioTimeframe,
  buildRawSnapFromLive,
  computePointFromRawSnap,
  fetchPortfolioArchiveSeries
} from "../utils/portfolioSeries";
import type {
  UserVaultPerformance,
  VaultHistorySummary
} from "../utils/vaultHistory";

type ChartMetricMode = "pnl" | "value" | "alpha";

interface PortfolioDashboardProps {
  settings: ProtocolConnectionSettings;
  userAddress: Address;
  isConnected: boolean;
  watchedAddress: Address | null;
  onSetWatchedAddress: (addr: Address | null) => void;
  onOpenConnectMenu: () => void;
  vaults: VaultSummaryData[];
  metaSnap: MetaVaultSnapshotData | null;
  historyByVault: Record<string, VaultHistorySummary>;
  metaHistory: MetaVaultHistorySummary | null;
  userPerfByVault: Record<string, UserVaultPerformance | null>;
  userMetaPerf: UserMetaPerformance | null;
  latestBlock: bigint | null;
  onJumpToMetaVault: () => void;
  onOpenVaultModal: (
    vault: VaultSummaryData,
    tab: "deposit" | "withdraw" | "keeper"
  ) => void;
  onOpenVaultDetail: (coreVault: Address) => void;
  onRefreshAll: () => Promise<void>;
}

function formatChartTime(tsSec: number, spanSec: number): string {
  const d = new Date(tsSec * 1000);
  if (spanSec <= 86_400) {
    return d.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
  }
  return d.toLocaleDateString([], {
    month: "short",
    day: "numeric",
    hour: "2-digit",
    minute: "2-digit"
  });
}

export const PortfolioDashboard: React.FC<PortfolioDashboardProps> = ({
  settings,
  userAddress,
  isConnected,
  watchedAddress,
  onSetWatchedAddress,
  onOpenConnectMenu,
  vaults,
  metaSnap,
  historyByVault,
  metaHistory,
  userPerfByVault,
  userMetaPerf,
  latestBlock,
  onJumpToMetaVault,
  onOpenVaultModal,
  onOpenVaultDetail,
  onRefreshAll
}) => {
  const [timeframe, setTimeframe] = useState<PortfolioTimeframe>("entry");
  const [chartMode, setChartMode] = useState<ChartMetricMode>("pnl");
  const [seriesPoints, setSeriesPoints] = useState<PortfolioSeriesPoint[]>([]);
  const [loadingSeries, setLoadingSeries] = useState<boolean>(false);
  const [hoverIdx, setHoverIdx] = useState<number | null>(null);
  const [feedFilter, setFeedFilter] = useState<"all" | "mine" | "automation">("all");
  const [watchInput, setWatchInput] = useState<string>("");

  const snapCacheRef = useRef<Record<string, ReturnType<typeof buildRawSnapFromLive>>>({});
  const archiveLoadedKeyRef = useRef<string>("");

  const hasMetaPosition = Boolean(metaSnap && metaSnap.userMetaShares > 0n);
  const heldDirectVaults = useMemo(
    () => vaults.filter((v) => v.userEffectiveCoreShares > 0n),
    [vaults]
  );
  const hasAnyPosition = hasMetaPosition || heldDirectVaults.length > 0;

  // Signature of historical activity count so archive series refreshes when deposits/withdrawals finish loading
  const historyEventCount = useMemo(() => {
    let n = metaHistory?.activities.length ?? 0;
    for (const h of Object.values(historyByVault)) {
      n += h.activities.length;
    }
    return n;
  }, [metaHistory, historyByVault]);

  // 1. Fetch on-chain archive checkpoints when user, timeframe, or cashflow history changes
  useEffect(() => {
    if (userAddress === zeroAddress || !latestBlock || vaults.length === 0) {
      setSeriesPoints([]);
      return;
    }

    const loadKey = `${settings.mode}:${userAddress.toLowerCase()}:${timeframe}:${historyEventCount}`;
    let cancelled = false;

    const run = async () => {
      if (archiveLoadedKeyRef.current !== loadKey) {
        setLoadingSeries(true);
      }
      try {
        const res = await fetchPortfolioArchiveSeries({
          settings,
          user: userAddress,
          headBlock: latestBlock,
          timeframe,
          vaults,
          metaSnap,
          historyByVault,
          metaHistory
        });
        if (!cancelled) {
          snapCacheRef.current = res.snapCache;
          setSeriesPoints(res.points);
          archiveLoadedKeyRef.current = loadKey;
        }
      } finally {
        if (!cancelled) setLoadingSeries(false);
      }
    };

    run();
    return () => {
      cancelled = true;
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [
    userAddress,
    timeframe,
    settings.mode,
    settings.customRpc,
    historyEventCount,
    vaults.length,
    Boolean(latestBlock)
  ]);

  // 2. Append live 12-second real-time ticks seamlessly onto the end of the equity curve
  useEffect(() => {
    if (
      userAddress === zeroAddress ||
      !latestBlock ||
      vaults.length === 0 ||
      !hasAnyPosition
    ) {
      return;
    }
    const nowSec = Math.floor(Date.now() / 1000);
    const liveRaw = buildRawSnapFromLive(nowSec, vaults, metaSnap);
    snapCacheRef.current[latestBlock.toString()] = liveRaw;

    const livePt = computePointFromRawSnap(
      latestBlock,
      liveRaw,
      userAddress,
      vaults,
      historyByVault,
      metaHistory,
      snapCacheRef.current
    );

    setSeriesPoints((prev) => {
      if (prev.length === 0) return [livePt];
      const last = prev[prev.length - 1];
      if (last.blockNumber === latestBlock) {
        const copy = [...prev];
        copy[copy.length - 1] = livePt;
        return copy;
      }
      if (latestBlock > last.blockNumber) {
        // Keep live tail crisp (cap in-memory tail growth at 180 points)
        const next = [...prev, livePt];
        return next.length > 180 ? next.slice(next.length - 180) : next;
      }
      return prev;
    });
  }, [latestBlock, vaults, metaSnap, userAddress, historyByVault, metaHistory, hasAnyPosition]);

  // Latest live portfolio point (or fallback synthesized from live props)
  const latestPoint: PortfolioSeriesPoint | null = useMemo(() => {
    if (seriesPoints.length > 0) return seriesPoints[seriesPoints.length - 1];
    if (!hasAnyPosition || userAddress === zeroAddress) return null;
    const raw = buildRawSnapFromLive(Math.floor(Date.now() / 1000), vaults, metaSnap);
    return computePointFromRawSnap(
      latestBlock ?? 0n,
      raw,
      userAddress,
      vaults,
      historyByVault,
      metaHistory,
      snapCacheRef.current
    );
  }, [
    seriesPoints,
    hasAnyPosition,
    userAddress,
    vaults,
    metaSnap,
    latestBlock,
    historyByVault,
    metaHistory
  ]);

  // Portfolio-level weighted APR & projected run-rate
  const yieldStats = useMemo(() => {
    const metaVal = metaSnap ? Number(formatEther(metaSnap.userValueUsdcX18)) : 0;
    const metaAprPct = metaSnap ? Number(metaSnap.currentLiveAprBps) / 100 : 0;
    let weightedSum = metaVal * metaAprPct;
    let totalVal = metaVal;

    for (const v of heldDirectVaults) {
      const val = Number(formatEther(v.userPositionUsdX18));
      const apr = Number(v.netAprBps) / 100;
      weightedSum += val * apr;
      totalVal += val;
    }

    const blendedAprPct = totalVal > 0 ? weightedSum / totalVal : 0;
    const annualUsd = totalVal * (blendedAprPct / 100);
    return {
      totalVal,
      metaVal,
      directVal: totalVal - metaVal,
      blendedAprBps: BigInt(Math.round(blendedAprPct * 100)),
      blendedAprPct,
      dailyUsd: annualUsd / 365,
      weeklyUsd: annualUsd / 52.1429,
      monthlyUsd: annualUsd / 12
    };
  }, [metaSnap, heldDirectVaults]);

  // Accruing $AERO & automation counts across held vaults
  const automationStats = useMemo(() => {
    let pendingAero = 0n;
    if (metaSnap && metaSnap.totalSupply > 0n && metaSnap.userMetaShares > 0n) {
      pendingAero +=
        (metaSnap.pendingAero * metaSnap.userMetaShares) / metaSnap.totalSupply;
    }
    for (const v of heldDirectVaults) {
      pendingAero += v.userPendingAero;
    }

    let rotations = metaSnap ? metaSnap.totalRotations : 0;
    let keeperOps = rotations;
    for (const v of heldDirectVaults) {
      const h = historyByVault[v.coreVault.toLowerCase()];
      if (h) {
        keeperOps += h.totalRebalances + h.totalHarvests + h.totalConsolidations;
      }
    }
    if (metaSnap && metaHistory) {
      const activeKey = metaSnap.activeCoreVault.toLowerCase();
      const activeHist = historyByVault[activeKey];
      if (activeHist) {
        keeperOps += activeHist.totalConsolidations + activeHist.totalRebalances;
      }
    }

    return { pendingAero, rotations, keeperOps };
  }, [metaSnap, heldDirectVaults, historyByVault, metaHistory]);

  // Unified chronological activity feed for held positions
  const unifiedFeed = useMemo(() => {
    const target = userAddress.toLowerCase();
    const heldSet = new Set(heldDirectVaults.map((v) => v.coreVault.toLowerCase()));
    if (hasMetaPosition && metaSnap) {
      heldSet.add(metaSnap.activeCoreVault.toLowerCase());
    }

    interface FeedRow {
      id: string;
      blockNumber: bigint;
      txHash: `0x${string}`;
      isMine: boolean;
      vaultBadge: string;
      badgeColor: string;
      actionLabel: string;
      detailText: string;
    }

    const rows: FeedRow[] = [];

    if (metaHistory && (hasMetaPosition || userMetaPerf?.hasActivity)) {
      for (const ev of metaHistory.activities) {
        const isMine =
          ev.actor.toLowerCase() === target || ev.receiver?.toLowerCase() === target;
        if (ev.kind === "meta_deposit" && isMine) {
          const amt = Number(formatUnits(ev.usdcAmount ?? 0n, 6));
          const poolMeta = META_CANDIDATE_META[ev.activeIdx ?? 0];
          rows.push({
            id: `m-${ev.id}`,
            blockNumber: ev.blockNumber,
            txHash: ev.txHash,
            isMine: true,
            vaultBadge: "USDC Meta-Vault",
            badgeColor: "border-cobalt-200 bg-cobalt-50 text-cobalt-800",
            actionLabel: "Deposited USDC",
            detailText: `+${formatUsdNumber(amt)} USDC → deployed into ${poolMeta?.shortLabel ?? "Pool"} ${poolMeta?.feeTierLabel ?? ""}`
          });
        } else if (ev.kind === "meta_withdraw" && isMine) {
          const amt = estimateMetaWithdrawUsdc(
            ev,
            metaSnap?.sharePriceUsdcX18 ?? 10n ** 18n
          );
          rows.push({
            id: `m-${ev.id}`,
            blockNumber: ev.blockNumber,
            txHash: ev.txHash,
            isMine: true,
            vaultBadge: "USDC Meta-Vault",
            badgeColor: "border-cobalt-200 bg-cobalt-50 text-cobalt-800",
            actionLabel: ev.isEmergency ? "Emergency Raw Exit" : "Withdrew USDC",
            detailText: ev.isEmergency
              ? `-${formatUsdNumber(amt)} raw LP tokens returned directly to wallet`
              : `-${formatUsdNumber(amt)} USDC returned directly to wallet`
          });
        } else if (ev.kind === "meta_rotate") {
          const fromM = META_CANDIDATE_META[ev.fromIndex ?? 0];
          const toM = META_CANDIDATE_META[ev.toIndex ?? 0];
          rows.push({
            id: `m-${ev.id}`,
            blockNumber: ev.blockNumber,
            txHash: ev.txHash,
            isMine,
            vaultBadge: "USDC Meta-Vault",
            badgeColor: "border-amber-300 bg-amber-50 text-amber-900",
            actionLabel: "Auto-Rotated Pool",
            detailText: `${fromM?.shortLabel} ${fromM?.feeTierLabel} (${formatApr(ev.fromAprBps ?? 0n)}) → ${toM?.shortLabel} ${toM?.feeTierLabel} (${formatApr(ev.toAprBps ?? 0n)})`
          });
        } else if (ev.kind === "meta_compound") {
          rows.push({
            id: `m-${ev.id}`,
            blockNumber: ev.blockNumber,
            txHash: ev.txHash,
            isMine,
            vaultBadge: "USDC Meta-Vault",
            badgeColor: "border-teal-200 bg-teal-50 text-teal-800",
            actionLabel: "$AERO Compounded",
            detailText: `Reinvested ${formatToken(ev.aeroAmount ?? 0n, 18, 4)} $AERO into Meta-Vault LP shares`
          });
        }
      }
    }

    for (const v of vaults) {
      const k = v.coreVault.toLowerCase();
      const hist = historyByVault[k];
      if (!hist) continue;
      const vLabel = `${v.symbol0}/${v.symbol1} CL${v.tickSpacing}`;
      const userHasVault = heldSet.has(k);

      for (const ev of hist.activities) {
        const isMine = ev.actor.toLowerCase() === target;
        if ((ev.kind === "deposit" || ev.kind === "withdraw" || ev.kind === "claim" || ev.kind === "toggle") && !isMine) {
          continue;
        }
        if (!isMine && !userHasVault) continue;

        if (ev.kind === "deposit") {
          const usd =
            tokenRawToUsd(ev.amount0 ?? 0n, v.decimals0, v.price0UsdX18) +
            tokenRawToUsd(ev.amount1 ?? 0n, v.decimals1, v.price1UsdX18);
          rows.push({
            id: `v-${k}-${ev.id}`,
            blockNumber: ev.blockNumber,
            txHash: ev.txHash,
            isMine: true,
            vaultBadge: vLabel,
            badgeColor: "border-indigo-200 bg-indigo-50 text-indigo-800",
            actionLabel: `Deposited LP ${ev.isAutoCompound ? "(Auto ON)" : "(Core)"}`,
            detailText: `${formatToken(ev.amount0 ?? 0n, v.decimals0, 5)} ${v.symbol0} + ${formatToken(ev.amount1 ?? 0n, v.decimals1, 5)} ${v.symbol1} (${formatUsdNumber(usd)})`
          });
        } else if (ev.kind === "withdraw") {
          const usd =
            tokenRawToUsd(ev.amount0 ?? 0n, v.decimals0, v.price0UsdX18) +
            tokenRawToUsd(ev.amount1 ?? 0n, v.decimals1, v.price1UsdX18);
          rows.push({
            id: `v-${k}-${ev.id}`,
            blockNumber: ev.blockNumber,
            txHash: ev.txHash,
            isMine: true,
            vaultBadge: vLabel,
            badgeColor: "border-indigo-200 bg-indigo-50 text-indigo-800",
            actionLabel: "Withdrew LP",
            detailText: `${formatToken(ev.amount0 ?? 0n, v.decimals0, 5)} ${v.symbol0} + ${formatToken(ev.amount1 ?? 0n, v.decimals1, 5)} ${v.symbol1} (${formatUsdNumber(usd)})`
          });
        } else if (ev.kind === "consolidate") {
          rows.push({
            id: `v-${k}-${ev.id}`,
            blockNumber: ev.blockNumber,
            txHash: ev.txHash,
            isMine,
            vaultBadge: vLabel,
            badgeColor: "border-slate-300 bg-slate-100 text-slate-800",
            actionLabel: "Keeper Staked Staging",
            detailText: "Merged staging LP bucket into staked Aero CLGauge NFT (100% earning $AERO)"
          });
        } else if (ev.kind === "harvest") {
          rows.push({
            id: `v-${k}-${ev.id}`,
            blockNumber: ev.blockNumber,
            txHash: ev.txHash,
            isMine,
            vaultBadge: vLabel,
            badgeColor: "border-teal-200 bg-teal-50 text-teal-800",
            actionLabel: "$AERO Auto-Compounded",
            detailText: `Compounded ${formatToken(ev.aeroAmount ?? 0n, 18, 4)} $AERO → added LP shares`
          });
        } else if (ev.kind === "rebalance") {
          rows.push({
            id: `v-${k}-${ev.id}`,
            blockNumber: ev.blockNumber,
            txHash: ev.txHash,
            isMine,
            vaultBadge: vLabel,
            badgeColor: "border-indigo-500/35 bg-indigo-50 text-indigo-800",
            actionLabel: "Keeper Re-Centered Range",
            detailText: `New concentrated tick band [${ev.newLower}, ${ev.newUpper}]`
          });
        }
      }
    }

    rows.sort((a, b) => (a.blockNumber > b.blockNumber ? -1 : a.blockNumber < b.blockNumber ? 1 : 0));

    return rows.filter((r) => {
      if (feedFilter === "mine") return r.isMine;
      if (feedFilter === "automation") return !r.isMine;
      return true;
    });
  }, [
    userAddress,
    heldDirectVaults,
    hasMetaPosition,
    metaSnap,
    metaHistory,
    userMetaPerf,
    vaults,
    historyByVault,
    feedFilter
  ]);

  // SVG Chart Geometry
  const chartGeom = useMemo(() => {
    const pts = seriesPoints;
    if (pts.length === 0) return null;

    const W = 880;
    const H = 270;
    const padL = 66;
    const padR = 20;
    const padT = 18;
    const padB = 34;
    const plotW = W - padL - padR;
    const plotH = H - padT - padB;

    const minTs = pts[0].timestampSec;
    const maxTs = Math.max(minTs + 1, pts[pts.length - 1].timestampSec);
    const spanSec = maxTs - minTs;

    const primaryVals = pts.map((p) =>
      chartMode === "pnl"
        ? p.totalUsdPnl
        : chartMode === "value"
        ? p.totalValueUsd
        : p.totalStrategyEdgeUsd
    );
    const metaVals = pts.map((p) =>
      chartMode === "pnl"
        ? p.metaPnlUsd
        : chartMode === "value"
        ? p.metaValueUsd
        : p.metaPnlUsd
    );
    const directVals = pts.map((p) =>
      chartMode === "pnl"
        ? p.directUsdPnl
        : chartMode === "value"
        ? p.directValueUsd
        : p.directAlphaVsHodlUsd
    );
    const refVals = pts.map((p) => (chartMode === "value" ? p.totalCostUsd : 0));

    const allNums = [...primaryVals, ...metaVals, ...directVals, ...refVals];
    let minY = Math.min(...allNums);
    let maxY = Math.max(...allNums);

    if (Math.abs(maxY - minY) < 0.04) {
      minY -= 0.25;
      maxY += 0.25;
    } else {
      const margin = (maxY - minY) * 0.14;
      minY -= margin;
      maxY += margin;
    }

    const xOf = (idx: number) => {
      if (pts.length === 1) return padL + plotW / 2;
      const ratio = (pts[idx].timestampSec - minTs) / spanSec;
      return padL + ratio * plotW;
    };
    const yOf = (val: number) => {
      const ratio = (val - minY) / (maxY - minY);
      return padT + plotH - ratio * plotH;
    };

    const buildPath = (vals: number[]) =>
      vals
        .map((v, i) => `${i === 0 ? "M" : "L"} ${xOf(i).toFixed(1)} ${yOf(v).toFixed(1)}`)
        .join(" ");

    const primaryPath = buildPath(primaryVals);
    const metaPath = buildPath(metaVals);
    const directPath = buildPath(directVals);
    const refPath = buildPath(refVals);

    const baselineY = yOf(chartMode === "value" ? minY : 0);
    const areaPath =
      pts.length > 1
        ? `${primaryPath} L ${xOf(pts.length - 1).toFixed(1)} ${Math.min(
            padT + plotH,
            Math.max(padT, baselineY)
          ).toFixed(1)} L ${xOf(0).toFixed(1)} ${Math.min(
            padT + plotH,
            Math.max(padT, baselineY)
          ).toFixed(1)} Z`
        : "";

    const yTicks = [0, 0.25, 0.5, 0.75, 1].map((t) => {
      const val = minY + (maxY - minY) * t;
      return { val, y: yOf(val) };
    });

    const xTickIndices =
      pts.length <= 4
        ? pts.map((_, i) => i)
        : [
            0,
            Math.floor((pts.length - 1) * 0.33),
            Math.floor((pts.length - 1) * 0.66),
            pts.length - 1
          ];

    return {
      W,
      H,
      padL,
      padR,
      padT,
      padB,
      plotW,
      plotH,
      spanSec,
      xOf,
      yOf,
      primaryVals,
      metaVals,
      directVals,
      refVals,
      primaryPath,
      metaPath,
      directPath,
      refPath,
      areaPath,
      yTicks,
      xTickIndices
    };
  }, [seriesPoints, chartMode]);

  // Empty / Disconnected State
  if (userAddress === zeroAddress) {
    return (
      <section className="mt-6 rounded-3xl border border-slate-200/90 bg-white shadow-card p-8 text-center shadow-card">
        <div className="mx-auto flex h-14 w-14 items-center justify-center rounded-2xl bg-cobalt-50 text-[#0052FF]">
          <PieChart className="h-7 w-7" />
        </div>
        <h2 className="mt-4 text-xl font-extrabold text-slate-950">
          Connect Your Wallet to View Live Portfolio &amp; Performance Over Time
        </h2>
        <p className="mx-auto mt-2 max-w-lg text-xs leading-relaxed text-slate-500">
          Track your Dynamic USDC Meta-Vault and individual Concentrated LP positions
          side-by-side with exact archive block equity curves, entry cost-basis PnL,
          vs. HODL alpha, and unified keeper activity logs.
        </p>
        <div className="mt-5 flex flex-wrap items-center justify-center gap-3">
          <button
            type="button"
            onClick={onOpenConnectMenu}
            className="inline-flex items-center gap-2 rounded-xl bg-[#0052FF] px-5 py-2.5 text-xs font-bold text-white shadow-lg shadow-cobalt-600/20 hover:bg-[#003ECC]"
          >
            <Wallet className="h-4 w-4" />
            Connect Wallet
          </button>
        </div>
        <form
          onSubmit={(e) => {
            e.preventDefault();
            const trimmed = watchInput.trim();
            if (isAddress(trimmed)) {
              onSetWatchedAddress(trimmed as Address);
              setWatchInput("");
            }
          }}
          className="mx-auto mt-4 flex max-w-md items-center gap-2"
        >
          <input
            type="text"
            value={watchInput}
            onChange={(e) => setWatchInput(e.target.value)}
            placeholder="Paste any 0x... wallet address to watch read-only"
            className="w-full rounded-xl border border-slate-200 bg-slate-50/90 px-3.5 py-2 font-mono text-xs text-slate-800 placeholder-slate-500 focus:border-[#0052FF] focus:outline-none"
          />
          <button
            type="submit"
            disabled={!isAddress(watchInput.trim())}
            className="shrink-0 rounded-xl border border-slate-300 bg-slate-200/80 px-3.5 py-2 text-xs font-semibold text-slate-950 hover:bg-slate-200 disabled:opacity-40"
          >
            Watch
          </button>
        </form>
      </section>
    );
  }

  const totalCostUsd = latestPoint?.totalCostUsd ?? yieldStats.totalVal;
  const totalUsdPnl = latestPoint?.totalUsdPnl ?? 0;
  const totalUsdPnlPct = totalCostUsd > 0 ? (totalUsdPnl / totalCostUsd) * 100 : 0;
  const totalStrategyEdgeUsd = latestPoint?.totalStrategyEdgeUsd ?? 0;
  const metaSharePct =
    yieldStats.totalVal > 0 ? (yieldStats.metaVal / yieldStats.totalVal) * 100 : 0;
  const directSharePct = Math.max(0, 100 - metaSharePct);

  const inspectedIdx =
    hoverIdx !== null && hoverIdx < seriesPoints.length
      ? hoverIdx
      : seriesPoints.length - 1;
  const inspectedPt =
    inspectedIdx >= 0 ? seriesPoints[inspectedIdx] : latestPoint;

  return (
    <div className="mt-6 space-y-6">
      {/* Top Portfolio Identity Bar */}
      <div className="flex flex-wrap items-center justify-between gap-3 rounded-2xl border border-slate-200/90 bg-white/95 shadow-sm px-5 py-3.5">
        <div className="flex flex-wrap items-center gap-3">
          <span className="inline-flex items-center gap-1.5 rounded-full border border-cobalt-200 bg-cobalt-50 px-3 py-1 text-xs font-bold text-cobalt-800">
            <PieChart className="h-3.5 w-3.5" />
            Live Portfolio Command Center
          </span>
          <span className="font-mono text-xs text-slate-600">
            Wallet: <strong className="text-slate-950">{shortAddr(userAddress)}</strong>
            {watchedAddress && !isConnected ? " (Read-Only Watch)" : ""}
          </span>
          <a
            href={`https://basescan.org/address/${userAddress}`}
            target="_blank"
            rel="noopener noreferrer"
            className="inline-flex items-center gap-1 text-xs text-[#0052FF] hover:underline"
          >
            BaseScan <ExternalLink className="h-3 w-3" />
          </a>
        </div>

        <div className="flex items-center gap-2">
          <button
            type="button"
            onClick={async () => {
              archiveLoadedKeyRef.current = "";
              await onRefreshAll();
            }}
            className="inline-flex items-center gap-1.5 rounded-xl border border-slate-200 bg-slate-100 px-3 py-1.5 text-xs font-medium text-slate-800 hover:border-cobalt-200 hover:text-slate-950"
          >
            <RefreshCw className={`h-3.5 w-3.5 ${loadingSeries ? "animate-spin" : ""}`} />
            Sync Live &amp; Archive
          </button>
        </div>
      </div>

      {/* 4 Executive KPI Cards */}
      <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-4">
        {/* KPI 1: Total Portfolio Value & Allocation */}
        <div className="rounded-2xl border border-slate-200/90 bg-white shadow-card p-4 shadow-card">
          <div className="flex items-center justify-between text-xs text-slate-500">
            <span>Total Portfolio Value</span>
            <span className="font-mono text-[11px] text-cobalt-700">
              {(hasMetaPosition ? 1 : 0) + heldDirectVaults.length} Active Vaults
            </span>
          </div>
          <div className="mt-1.5 font-mono text-2xl font-extrabold text-slate-950 tabular-nums">
            {formatUsdNumber(yieldStats.totalVal)}
          </div>
          <div className="mt-1 text-[11px] text-slate-500 tabular-nums">
            Invested Cost Basis:{" "}
            <strong className="text-slate-800">{formatUsdNumber(totalCostUsd)}</strong>
          </div>
          <div className="mt-2.5">
            <div className="flex h-2 w-full overflow-hidden rounded-full bg-slate-200/80">
              <div
                style={{ width: `${metaSharePct}%` }}
                className="bg-gradient-to-r from-blue-500 to-cyan-400"
                title={`USDC Meta-Vault: ${metaSharePct.toFixed(1)}%`}
              />
              <div
                style={{ width: `${directSharePct}%` }}
                className="bg-gradient-to-r from-purple-500 to-indigo-400"
                title={`Direct LP Vaults: ${directSharePct.toFixed(1)}%`}
              />
            </div>
            <div className="mt-1 flex justify-between text-[10px] text-slate-500 tabular-nums">
              <span className="text-cobalt-700">
                Meta {metaSharePct.toFixed(0)}% ({formatUsdNumber(yieldStats.metaVal)})
              </span>
              <span className="text-indigo-700">
                Direct {directSharePct.toFixed(0)}% ({formatUsdNumber(yieldStats.directVal)})
              </span>
            </div>
          </div>
        </div>

        {/* KPI 2: Net Total Return (USD + vs HODL) */}
        <div className="rounded-2xl border border-slate-200/90 bg-white shadow-card p-4 shadow-card">
          <div className="flex items-center justify-between text-xs text-slate-500">
            <span>Net Total Return (USD)</span>
            <TrendingUp className="h-3.5 w-3.5 text-[#0052FF]" />
          </div>
          <div
            className={`mt-1.5 font-mono text-2xl font-extrabold tabular-nums ${
              totalUsdPnl >= -0.005 ? "text-[#0052FF]" : "text-amber-700"
            }`}
          >
            {formatSignedUsd(totalUsdPnl)}
          </div>
          <div className="mt-1 flex items-center gap-2 text-xs tabular-nums">
            <span
              className={`rounded-md px-1.5 py-0.5 font-mono text-[11px] font-semibold ${
                totalUsdPnl >= -0.005
                  ? "bg-teal-50 text-teal-700"
                  : "bg-amber-50 text-amber-700"
              }`}
            >
              {formatSignedPct(totalUsdPnlPct)} vs Entry USD
            </span>
          </div>
          <div className="mt-2 text-[11px] text-slate-500 tabular-nums">
            Strategy Edge vs HODL:{" "}
            <strong
              className={
                totalStrategyEdgeUsd >= -0.005 ? "text-teal-700" : "text-amber-700"
              }
            >
              {formatSignedUsd(totalStrategyEdgeUsd)}
            </strong>
          </div>
        </div>

        {/* KPI 3: Blended Portfolio APR & Projected Earnings */}
        <div className="rounded-2xl border border-slate-200/90 bg-white shadow-card p-4 shadow-card">
          <div className="flex items-center justify-between text-xs text-slate-500">
            <span>Blended Live APR</span>
            <Zap className="h-3.5 w-3.5 text-[#0052FF]" />
          </div>
          <div className="mt-1.5 font-mono text-2xl font-extrabold text-[#0052FF] tabular-nums">
            {formatApr(yieldStats.blendedAprBps)}
          </div>
          <div className="mt-2 grid grid-cols-3 gap-1 rounded-xl border border-slate-200/90 bg-slate-50/90 p-2 text-center tabular-nums">
            <div>
              <div className="text-[9px] uppercase text-slate-500">Est / Day</div>
              <div className="font-mono text-[11px] font-bold text-slate-800">
                {formatUsdNumber(yieldStats.dailyUsd)}
              </div>
            </div>
            <div>
              <div className="text-[9px] uppercase text-slate-500">Est / Wk</div>
              <div className="font-mono text-[11px] font-bold text-slate-800">
                {formatUsdNumber(yieldStats.weeklyUsd)}
              </div>
            </div>
            <div>
              <div className="text-[9px] uppercase text-slate-500">Est / Mo</div>
              <div className="font-mono text-[11px] font-bold text-teal-700">
                {formatUsdNumber(yieldStats.monthlyUsd)}
              </div>
            </div>
          </div>
        </div>

        {/* KPI 4: Live Yield Accrual & Keeper Automation */}
        <div className="rounded-2xl border border-slate-200/90 bg-white shadow-card p-4 shadow-card">
          <div className="flex items-center justify-between text-xs text-slate-500">
            <span>Accruing Yield &amp; Keeper</span>
            <Coins className="h-3.5 w-3.5 text-[#0052FF]" />
          </div>
          <div className="mt-1.5 font-mono text-xl font-extrabold text-cobalt-700 tabular-nums">
            {formatToken(automationStats.pendingAero, 18, 5)} $AERO
          </div>
          <div className="mt-1 text-[11px] text-slate-500">
            Unclaimed / pending next auto-harvest
          </div>
          <div className="mt-2.5 flex items-center justify-between border-t border-slate-200/90 pt-2 text-[11px] text-slate-500">
            <span>
              Pool Hops: <strong className="text-slate-950">{automationStats.rotations}</strong>
            </span>
            <span>
              Keeper Ops: <strong className="text-slate-950">{automationStats.keeperOps}</strong>
            </span>
          </div>
        </div>
      </div>

      {/* Interactive Performance Chart Over Time */}
      <section className="rounded-3xl border border-slate-200/90 bg-white shadow-card p-6 shadow-card">
        <div className="flex flex-wrap items-center justify-between gap-4">
          <div>
            <div className="flex items-center gap-2">
              <BarChart3 className="h-4 w-4 text-[#0052FF]" />
              <h2 className="text-base font-bold text-slate-950">
                Performance Over Time (On-Chain Archive + Live 12s Stream)
              </h2>
            </div>
            <p className="mt-0.5 text-xs text-slate-500">
              Hover anywhere on the chart to compare your{" "}
              <strong className="text-cobalt-700">USDC Meta-Vault</strong> and{" "}
              <strong className="text-indigo-700">Direct LP Vaults</strong> at any block
            </p>
          </div>

          <div className="flex flex-wrap items-center gap-2">
            {/* Metric Mode Switcher */}
            <div className="flex rounded-xl border border-slate-200 bg-slate-100/90 p-1 text-xs">
              {(
                [
                  { id: "pnl", label: "Net PnL ($)" },
                  { id: "value", label: "Total Value ($)" },
                  { id: "alpha", label: "Edge vs HODL ($)" }
                ] as const
              ).map((m) => (
                <button
                  key={m.id}
                  type="button"
                  onClick={() => setChartMode(m.id)}
                  className={`rounded-lg px-2.5 py-1 font-semibold transition ${
                    chartMode === m.id
                      ? "bg-[#0052FF] text-white shadow"
                      : "text-slate-500 hover:text-slate-950"
                  }`}
                >
                  {m.label}
                </button>
              ))}
            </div>

            {/* Timeframe Switcher */}
            <div className="flex rounded-xl border border-slate-200 bg-slate-100/90 p-1 text-xs">
              {(
                [
                  { id: "entry", label: "Since Entry" },
                  { id: "1h", label: "1H" },
                  { id: "24h", label: "24H" },
                  { id: "7d", label: "7D" },
                  { id: "30d", label: "30D" }
                ] as const
              ).map((tf) => (
                <button
                  key={tf.id}
                  type="button"
                  onClick={() => setTimeframe(tf.id)}
                  className={`rounded-lg px-2.5 py-1 font-mono text-[11px] font-semibold transition ${
                    timeframe === tf.id
                      ? "bg-cobalt-50 text-cobalt-800"
                      : "text-slate-500 hover:text-slate-950"
                  }`}
                >
                  {tf.label}
                </button>
              ))}
            </div>
          </div>
        </div>

        {/* Live / Hovered Checkpoint Readout Strip */}
        {inspectedPt && (
          <div className="mt-4 flex flex-wrap items-center justify-between gap-3 rounded-2xl border border-slate-200/90 bg-slate-50/90 px-4 py-2.5 text-xs tabular-nums">
            <div className="flex flex-wrap items-center gap-4">
              <span className="font-mono text-[11px] text-slate-500">
                {new Date(inspectedPt.timestampSec * 1000).toLocaleString([], {
                  month: "short",
                  day: "numeric",
                  hour: "2-digit",
                  minute: "2-digit",
                  second: "2-digit"
                })}{" "}
                · Block #{inspectedPt.blockNumber.toString()}
              </span>
              <span className="flex items-center gap-1.5">
                <span className="h-2.5 w-2.5 rounded-full bg-[#0052FF]" />
                <span className="text-slate-500">Combined:</span>
                <strong className="font-mono text-slate-950">
                  {formatUsdNumber(inspectedPt.totalValueUsd)}
                </strong>
                <span
                  className={`font-mono font-semibold ${
                    inspectedPt.totalUsdPnl >= -0.005
                      ? "text-teal-700"
                      : "text-amber-700"
                  }`}
                >
                  ({formatSignedUsd(inspectedPt.totalUsdPnl)})
                </span>
              </span>
            </div>

            <div className="flex flex-wrap items-center gap-4">
              <span className="flex items-center gap-1.5">
                <span className="h-2.5 w-2.5 rounded-full bg-[#0284C7]" />
                <span className="text-slate-500">Meta-Vault:</span>
                <strong className="font-mono text-cobalt-800">
                  {formatUsdNumber(inspectedPt.metaValueUsd)}
                </strong>
                <span className="font-mono text-[11px] text-slate-600">
                  ({formatSignedUsd(inspectedPt.metaPnlUsd)})
                </span>
              </span>

              <span className="flex items-center gap-1.5">
                <span className="h-2.5 w-2.5 rounded-full bg-indigo-500" />
                <span className="text-slate-500">Direct LP:</span>
                <strong className="font-mono text-indigo-800">
                  {formatUsdNumber(inspectedPt.directValueUsd)}
                </strong>
                <span className="font-mono text-[11px] text-slate-600">
                  (
                  {formatSignedUsd(
                    chartMode === "alpha"
                      ? inspectedPt.directAlphaVsHodlUsd
                      : inspectedPt.directUsdPnl
                  )}
                  {chartMode === "alpha" ? " vs HODL" : ""}
                  )
                </span>
              </span>
            </div>
          </div>
        )}

        {/* SVG Canvas */}
        <div className="mt-4 w-full overflow-hidden">
          {!chartGeom || seriesPoints.length === 0 ? (
            <div className="flex h-60 items-center justify-center rounded-2xl border border-slate-200/90 bg-slate-50/90 text-xs text-slate-500">
              {loadingSeries
                ? "Reconstructing historical archive checkpoints from Base Mainnet…"
                : "No active vault positions yet — deposit into any vault to start tracking performance."}
            </div>
          ) : (
            <svg
              viewBox={`0 0 ${chartGeom.W} ${chartGeom.H}`}
              className="h-64 w-full select-none overflow-visible"
              onMouseLeave={() => setHoverIdx(null)}
              onMouseMove={(e) => {
                const rect = e.currentTarget.getBoundingClientRect();
                const relX = ((e.clientX - rect.left) / rect.width) * chartGeom.W;
                let best = 0;
                let bestDist = Infinity;
                for (let i = 0; i < seriesPoints.length; i++) {
                  const d = Math.abs(chartGeom.xOf(i) - relX);
                  if (d < bestDist) {
                    bestDist = d;
                    best = i;
                  }
                }
                setHoverIdx(best);
              }}
            >
              <defs>
                <linearGradient id="portTotalGrad" x1="0" y1="0" x2="0" y2="1">
                  <stop offset="0%" stopColor="#0052FF" stopOpacity="0.18" />
                  <stop offset="100%" stopColor="#0052FF" stopOpacity="0.0" />
                </linearGradient>
              </defs>

              {/* Horizontal Grid & Y Labels */}
              {chartGeom.yTicks.map((tk, idx) => (
                <g key={idx}>
                  <line
                    x1={chartGeom.padL}
                    x2={chartGeom.W - chartGeom.padR}
                    y1={tk.y}
                    y2={tk.y}
                    stroke="#e2e8f0"
                    strokeDasharray="3 3"
                    strokeWidth="1"
                  />
                  <text
                    x={chartGeom.padL - 8}
                    y={tk.y + 4}
                    textAnchor="end"
                    className="fill-slate-500 font-mono text-[10px]"
                  >
                    {chartMode === "value"
                      ? formatUsdNumber(tk.val, true)
                      : formatSignedUsd(tk.val)}
                  </text>
                </g>
              ))}

              {/* Reference Baseline (Cost Basis or $0.00 PnL) */}
              <path
                d={chartGeom.refPath}
                fill="none"
                stroke="#94a3b8"
                strokeWidth="1.25"
                strokeDasharray="5 4"
              />

              {/* Area under Combined Curve */}
              {chartGeom.areaPath && (
                <path d={chartGeom.areaPath} fill="url(#portTotalGrad)" />
              )}

              {/* Meta-Vault Line */}
              <path
                d={chartGeom.metaPath}
                fill="none"
                stroke="#0284c7"
                strokeWidth="1.8"
                strokeOpacity="0.85"
              />

              {/* Direct LP Vaults Line */}
              <path
                d={chartGeom.directPath}
                fill="none"
                stroke="#6366f1"
                strokeWidth="1.8"
                strokeOpacity="0.85"
              />

              {/* Primary Combined Line */}
              <path
                d={chartGeom.primaryPath}
                fill="none"
                stroke="#0052FF"
                strokeWidth="2.6"
              />

              {/* X-Axis Timestamps */}
              {chartGeom.xTickIndices.map((ptIdx, j) => (
                <text
                  key={j}
                  x={chartGeom.xOf(ptIdx)}
                  y={chartGeom.H - 8}
                  textAnchor={
                    j === 0
                      ? "start"
                      : j === chartGeom.xTickIndices.length - 1
                      ? "end"
                      : "middle"
                  }
                  className="fill-slate-500 font-mono text-[10px]"
                >
                  {formatChartTime(
                    seriesPoints[ptIdx].timestampSec,
                    chartGeom.spanSec
                  )}
                </text>
              ))}

              {/* Active Crosshair & Dots */}
              {inspectedIdx >= 0 && inspectedIdx < seriesPoints.length && (
                <g>
                  <line
                    x1={chartGeom.xOf(inspectedIdx)}
                    x2={chartGeom.xOf(inspectedIdx)}
                    y1={chartGeom.padT}
                    y2={chartGeom.H - chartGeom.padB}
                    stroke="#94a3b8"
                    strokeDasharray="2 2"
                    strokeWidth="1"
                  />
                  <circle
                    cx={chartGeom.xOf(inspectedIdx)}
                    cy={chartGeom.yOf(chartGeom.metaVals[inspectedIdx])}
                    r="4"
                    fill="#0284c7"
                    stroke="#ffffff"
                    strokeWidth="1.5"
                  />
                  <circle
                    cx={chartGeom.xOf(inspectedIdx)}
                    cy={chartGeom.yOf(chartGeom.directVals[inspectedIdx])}
                    r="4"
                    fill="#6366f1"
                    stroke="#ffffff"
                    strokeWidth="1.5"
                  />
                  <circle
                    cx={chartGeom.xOf(inspectedIdx)}
                    cy={chartGeom.yOf(chartGeom.primaryVals[inspectedIdx])}
                    r="5"
                    fill="#0052FF"
                    stroke="#ffffff"
                    strokeWidth="1.5"
                  />
                </g>
              )}
            </svg>
          )}
        </div>

        {/* Chart Legend */}
        <div className="mt-2 flex flex-wrap items-center justify-between gap-2 border-t border-slate-200/90 pt-3 text-[11px] text-slate-500">
          <div className="flex flex-wrap items-center gap-4">
            <span className="inline-flex items-center gap-1.5">
              <span className="h-2.5 w-2.5 rounded-full bg-[#0052FF]" />
              Combined Portfolio
            </span>
            <span className="inline-flex items-center gap-1.5">
              <span className="h-2.5 w-2.5 rounded-full bg-[#0284C7]" />
              USDC Meta-Vault (almMETA-USDC)
            </span>
            <span className="inline-flex items-center gap-1.5">
              <span className="h-2.5 w-2.5 rounded-full bg-indigo-500" />
              Direct LP Vaults (ETH/BTC)
            </span>
            <span className="inline-flex items-center gap-1.5">
              <span className="h-0.5 w-4 border-t border-dashed border-slate-400" />
              {chartMode === "value" ? "Invested Cost Basis" : "$0.00 Baseline"}
            </span>
          </div>
          <span className="font-mono text-[10px] text-slate-500">
            {seriesPoints.length} checkpoints · Auto-updates every 12s
          </span>
        </div>
      </section>

      {/* Side-by-Side Active Vault Position Cards */}
      <section>
        <div className="mb-3 flex items-center justify-between">
          <h2 className="text-base font-bold text-slate-950">
            Your Active Vault Positions (Side-by-Side Breakdown)
          </h2>
        </div>

        <div className="grid gap-5 lg:grid-cols-2">
          {/* Card 1: Dynamic USDC Meta-Vault */}
          {metaSnap && (hasMetaPosition || userMetaPerf?.hasActivity) && (
            <div className="flex flex-col justify-between rounded-3xl border border-cobalt-200 bg-white shadow-card p-5 shadow-card">
              <div>
                <div className="flex flex-wrap items-start justify-between gap-2">
                  <div>
                    <div className="flex items-center gap-2">
                      <span className="rounded-lg border border-cobalt-200 bg-cobalt-50 px-2 py-0.5 font-mono text-[10px] font-bold text-cobalt-800">
                        almMETA-USDC
                      </span>
                      <span className="rounded-full border border-teal-200 bg-teal-50 px-2 py-0.5 text-[10px] font-semibold text-teal-700">
                        Active Pool:{" "}
                        {META_CANDIDATE_META[metaSnap.activeIndex]?.shortLabel}{" "}
                        {META_CANDIDATE_META[metaSnap.activeIndex]?.feeTierLabel}
                      </span>
                    </div>
                    <h3 className="mt-1.5 text-lg font-extrabold text-slate-950">
                      Auto-Pilot USDC Meta-Vault
                    </h3>
                  </div>

                  <div className="text-right">
                    <div className="text-[10px] uppercase text-slate-500">
                      Live 15m APR
                    </div>
                    <div className="font-mono text-xl font-extrabold text-[#0052FF] tabular-nums">
                      {formatApr(metaSnap.currentLiveAprBps)}
                    </div>
                  </div>
                </div>

                <div className="mt-4 grid grid-cols-3 gap-2.5 rounded-2xl border border-slate-200/90 bg-slate-50/90 p-3.5 tabular-nums">
                  <div>
                    <div className="text-[10px] text-slate-500">Current USDC Value</div>
                    <div className="mt-0.5 font-mono text-base font-bold text-slate-950">
                      {formatUsd(metaSnap.userValueUsdcX18, true)}
                    </div>
                    <div className="text-[10px] text-slate-500">
                      Cost:{" "}
                      {formatUsdNumber(
                        latestPoint?.metaCostUsd ??
                          userMetaPerf?.depositedUsdc ??
                          Number(formatEther(metaSnap.userValueUsdcX18))
                      )}
                    </div>
                  </div>

                  <div>
                    <div className="text-[10px] text-slate-500">Net USDC PnL</div>
                    {(() => {
                      const pnl =
                        latestPoint?.metaPnlUsd ?? userMetaPerf?.netUsdcPnl ?? 0;
                      const cost =
                        latestPoint?.metaCostUsd ?? userMetaPerf?.depositedUsdc ?? 0;
                      const pct = cost > 0 ? (pnl / cost) * 100 : 0;
                      return (
                        <>
                          <div
                            className={`mt-0.5 font-mono text-base font-bold ${
                              pnl >= -0.005 ? "text-[#0052FF]" : "text-amber-700"
                            }`}
                          >
                            {formatSignedUsd(pnl)}
                          </div>
                          <div className="font-mono text-[10px] text-slate-500">
                            {formatSignedPct(pct)}
                          </div>
                        </>
                      );
                    })()}
                  </div>

                  <div>
                    <div className="text-[10px] text-slate-500">Est. Daily Run-Rate</div>
                    <div className="mt-0.5 font-mono text-base font-bold text-cobalt-700">
                      {formatUsdNumber(
                        (Number(formatEther(metaSnap.userValueUsdcX18)) *
                          (Number(metaSnap.currentLiveAprBps) / 10_000)) /
                          365
                      )}
                      /d
                    </div>
                    <div className="font-mono text-[10px] text-slate-500">
                      Share Px: ${Number(formatEther(metaSnap.sharePriceUsdcX18)).toFixed(4)}
                    </div>
                  </div>
                </div>

                <div className="mt-3 flex flex-wrap items-center justify-between gap-2 rounded-xl border border-slate-200/90 bg-slate-50 px-3 py-2 text-xs text-slate-600">
                  <span>
                    Shares:{" "}
                    <strong className="font-mono text-slate-950">
                      {formatToken(metaSnap.userMetaShares, 18, 2)} almMETA-USDC
                    </strong>
                  </span>
                  <span>
                    Pending:{" "}
                    <strong className="font-mono text-cobalt-700">
                      {formatToken(
                        metaSnap.totalSupply > 0n
                          ? (metaSnap.pendingAero * metaSnap.userMetaShares) /
                              metaSnap.totalSupply
                          : 0n,
                        18,
                        4
                      )}{" "}
                      $AERO
                    </strong>
                  </span>
                </div>
              </div>

              <div className="mt-4 flex flex-wrap items-center justify-between gap-2 border-t border-slate-200/90 pt-3.5">
                <button
                  type="button"
                  onClick={onJumpToMetaVault}
                  className="inline-flex items-center gap-1.5 rounded-xl bg-[#0052FF] px-4 py-2 text-xs font-bold text-white shadow hover:bg-[#003ECC]"
                >
                  Deposit / Withdraw USDC
                  <ArrowUpRight className="h-3.5 w-3.5" />
                </button>
                <button
                  type="button"
                  onClick={() => onOpenVaultDetail(metaSnap.activeCoreVault)}
                  className="inline-flex items-center gap-1 rounded-xl border border-slate-300 bg-slate-100 px-3 py-2 text-xs font-semibold text-slate-800 hover:border-cobalt-200 hover:text-slate-950"
                >
                  Inspect Active Pool ({META_CANDIDATE_META[metaSnap.activeIndex]?.feeTierLabel})
                </button>
              </div>
            </div>
          )}

          {/* Card 2+: Each Held Direct Vault (e.g. WETH / cbBTC CL10) */}
          {heldDirectVaults.map((v) => {
            const k = v.coreVault.toLowerCase();
            const vPt = latestPoint?.vaults[k];
            const perf = userPerfByVault[k];
            const rangeTel = computeRangeTelemetry(v);
            const lowerP = formatTickPrice(
              v.baseLower,
              v.decimals0,
              v.decimals1,
              v.symbol0,
              v.symbol1
            );
            const upperP = formatTickPrice(
              v.baseUpper,
              v.decimals0,
              v.decimals1,
              v.symbol0,
              v.symbol1
            );
            const spotP = formatTickPrice(
              v.spotTick,
              v.decimals0,
              v.decimals1,
              v.symbol0,
              v.symbol1
            );
            const minP = rangeTel.isInvertedDisplay ? upperP : lowerP;
            const maxP = rangeTel.isInvertedDisplay ? lowerP : upperP;
            const shareMult = formatShareMultiplier(v.autoSharePriceX18);

            const liveUsd = Number(formatEther(v.userPositionUsdX18));
            const entryCost = vPt?.entryCostUsd ?? liveUsd;
            const usdPnl = vPt?.usdPnl ?? 0;
            const usdPnlPct = entryCost > 0 ? (usdPnl / entryCost) * 100 : 0;
            const hodlAlpha = perf?.hodlComparisonUsd ?? vPt?.alphaVsHodlUsd ?? 0;
            const hodlAlphaPct = perf?.hodlComparisonPct ?? 0;

            const userAmt0 =
              v.coreTotalSupply > 0n
                ? (v.total0 * v.userEffectiveCoreShares) / v.coreTotalSupply
                : 0n;
            const userAmt1 =
              v.coreTotalSupply > 0n
                ? (v.total1 * v.userEffectiveCoreShares) / v.coreTotalSupply
                : 0n;

            return (
              <div
                key={v.coreVault}
                className="flex flex-col justify-between rounded-3xl border border-indigo-200 bg-white shadow-card p-5 shadow-card"
              >
                <div>
                  <div className="flex flex-wrap items-start justify-between gap-2">
                    <div>
                      <div className="flex items-center gap-2">
                        <span className="rounded-lg border border-indigo-200 bg-indigo-50 px-2 py-0.5 font-mono text-[10px] font-bold text-indigo-800">
                          CL{v.tickSpacing}
                        </span>
                        <span
                          className={`rounded-full border px-2 py-0.5 text-[10px] font-semibold ${
                            v.inRange
                              ? "border-teal-200 bg-teal-50 text-teal-700"
                              : "border-amber-300 bg-amber-50 text-amber-700"
                          }`}
                        >
                          {v.inRange
                            ? v.yieldState === 0
                              ? "In Range · Earning $AERO"
                              : "In Range · Earning Swap Fees"
                            : "Out of Range"}
                        </span>
                        <span className="rounded-full border border-slate-300 bg-slate-100 px-2 py-0.5 text-[10px] text-slate-600">
                          {v.userAutoShares >= v.userCoreShares
                            ? `Auto-Compound ON (${shareMult.label})`
                            : "Streaming $AERO (OFF)"}
                        </span>
                      </div>
                      <h3 className="mt-1.5 text-lg font-extrabold text-slate-950">
                        {v.symbol0} / {v.symbol1} Concentrated LP Vault
                      </h3>
                    </div>

                    <div className="text-right">
                      <div className="text-[10px] uppercase text-slate-500">
                        Active Net APR
                      </div>
                      <div className="font-mono text-xl font-extrabold text-[#0052FF] tabular-nums">
                        {formatApr(v.netAprBps)}
                      </div>
                    </div>
                  </div>

                  <div className="mt-4 grid grid-cols-3 gap-2.5 rounded-2xl border border-slate-200/90 bg-slate-50/90 p-3.5 tabular-nums">
                    <div>
                      <div className="text-[10px] text-slate-500">Current Position</div>
                      <div className="mt-0.5 font-mono text-base font-bold text-slate-950">
                        {formatUsd(v.userPositionUsdX18, true)}
                      </div>
                      <div className="text-[10px] text-slate-500">
                        Entry USD: {formatUsdNumber(entryCost)}
                      </div>
                    </div>

                    <div>
                      <div className="text-[10px] text-slate-500">Net USD Return</div>
                      <div
                        className={`mt-0.5 font-mono text-base font-bold ${
                          usdPnl >= -0.005 ? "text-[#0052FF]" : "text-amber-700"
                        }`}
                      >
                        {formatSignedUsd(usdPnl)}
                      </div>
                      <div className="font-mono text-[10px] text-slate-500">
                        {formatSignedPct(usdPnlPct)}
                      </div>
                    </div>

                    <div>
                      <div className="text-[10px] text-slate-500">LP Alpha vs HODL</div>
                      <div
                        className={`mt-0.5 font-mono text-base font-bold ${
                          hodlAlpha >= -0.005 ? "text-teal-700" : "text-amber-700"
                        }`}
                      >
                        {formatSignedUsd(hodlAlpha)}
                      </div>
                      <div className="font-mono text-[10px] text-slate-500">
                        {formatSignedPct(hodlAlphaPct)} vs holding
                      </div>
                    </div>
                  </div>

                  {/* Underlying Token Balances & Live Range Bar */}
                  <div className="mt-3 rounded-xl border border-slate-200/90 bg-slate-50 p-3 text-xs">
                    <div className="flex flex-wrap items-center justify-between gap-2 text-slate-600">
                      <span>
                        Underlying:{" "}
                        <strong className="font-mono text-slate-950">
                          {formatToken(userAmt0, v.decimals0, 5)} {v.symbol0}
                        </strong>{" "}
                        +{" "}
                        <strong className="font-mono text-slate-950">
                          {formatToken(userAmt1, v.decimals1, 6)} {v.symbol1}
                        </strong>
                      </span>
                      <span className="font-mono text-[11px] text-cobalt-700">
                        Est{" "}
                        {formatUsdNumber(
                          (liveUsd * (Number(v.netAprBps) / 10_000)) / 365
                        )}
                        /d
                      </span>
                    </div>

                    <div className="mt-2.5">
                      <div className="flex justify-between font-mono text-[10px] text-slate-500 tabular-nums">
                        <span>Min: {minP.value}</span>
                        <span className="text-cobalt-700">
                          Spot: {spotP.value} {spotP.unit}
                        </span>
                        <span>Max: {maxP.value}</span>
                      </div>
                      <div className="relative mt-1 h-2 w-full rounded-full bg-slate-200/80">
                        <div className="absolute inset-y-0 left-0 right-0 rounded-full bg-gradient-to-r from-indigo-200 via-cobalt-300/80 to-indigo-200" />
                        <div
                          style={{ left: `${rangeTel.spotPctInBar}%` }}
                          className="absolute -top-0.5 h-3 w-1.5 -translate-x-1/2 rounded-full bg-white shadow"
                        />
                      </div>
                    </div>
                  </div>
                </div>

                <div className="mt-4 flex flex-wrap items-center justify-between gap-2 border-t border-slate-200/90 pt-3.5">
                  <div className="flex items-center gap-2">
                    <button
                      type="button"
                      onClick={() => onOpenVaultModal(v, "deposit")}
                      className="rounded-xl bg-[#0052FF] px-3.5 py-2 text-xs font-bold text-white shadow hover:bg-[#003ECC]"
                    >
                      Deposit / Zap
                    </button>
                    <button
                      type="button"
                      onClick={() => onOpenVaultModal(v, "withdraw")}
                      className="rounded-xl border border-slate-300 bg-slate-100 px-3.5 py-2 text-xs font-semibold text-slate-800 hover:border-slate-300 hover:text-slate-950"
                    >
                      Withdraw
                    </button>
                  </div>
                  <button
                    type="button"
                    onClick={() => onOpenVaultDetail(v.coreVault)}
                    className="inline-flex items-center gap-1 rounded-xl border border-slate-300 bg-slate-100 px-3 py-2 text-xs font-semibold text-cobalt-700 hover:border-cobalt-200 hover:text-cobalt-800"
                  >
                    Full Analytics <ArrowUpRight className="h-3.5 w-3.5" />
                  </button>
                </div>
              </div>
            );
          })}
        </div>
      </section>

      {/* Unified Activity & Keeper Timeline */}
      <section className="rounded-3xl border border-slate-200/90 bg-white/95 p-6 shadow-card">
        <div className="flex flex-wrap items-center justify-between gap-3">
          <div className="flex items-center gap-2">
            <Activity className="h-4 w-4 text-[#0052FF]" />
            <h2 className="text-base font-bold text-slate-950">
              Unified Position &amp; Keeper Activity Log ({unifiedFeed.length})
            </h2>
          </div>

          <div className="flex rounded-xl border border-slate-200 bg-slate-100/90 p-1 text-xs">
            {(
              [
                { id: "all", label: "All Events" },
                { id: "mine", label: "My Deposits / Exits" },
                { id: "automation", label: "Keeper Rotations & Harvests" }
              ] as const
            ).map((f) => (
              <button
                key={f.id}
                type="button"
                onClick={() => setFeedFilter(f.id)}
                className={`rounded-lg px-2.5 py-1 font-semibold transition ${
                  feedFilter === f.id
                    ? "bg-[#0052FF] text-white"
                    : "text-slate-500 hover:text-slate-950"
                }`}
              >
                {f.label}
              </button>
            ))}
          </div>
        </div>

        <div className="mt-4 space-y-2">
          {unifiedFeed.length === 0 ? (
            <div className="rounded-2xl border border-slate-200/90 bg-slate-50/90 p-6 text-center text-xs text-slate-500">
              No matching events in this filter yet.
            </div>
          ) : (
            unifiedFeed.slice(0, 30).map((row) => (
              <div
                key={row.id}
                className="flex flex-wrap items-center justify-between gap-2 rounded-xl border border-slate-200/90 bg-slate-50/90 px-3.5 py-2.5 text-xs"
              >
                <div className="flex flex-wrap items-center gap-2.5">
                  <span
                    className={`rounded-md border px-2 py-0.5 font-mono text-[10px] font-semibold ${row.badgeColor}`}
                  >
                    {row.vaultBadge}
                  </span>
                  <span className="font-semibold text-slate-950">{row.actionLabel}</span>
                  <span className="text-slate-600">{row.detailText}</span>
                </div>

                <div className="flex items-center gap-3 font-mono text-[11px] text-slate-500">
                  <span>{formatRelativeBlockAge(row.blockNumber, latestBlock)}</span>
                  <a
                    href={`https://basescan.org/tx/${row.txHash}`}
                    target="_blank"
                    rel="noopener noreferrer"
                    className="inline-flex items-center gap-1 text-[#0052FF] hover:underline"
                  >
                    {row.txHash.slice(0, 8)}… <ExternalLink className="h-3 w-3" />
                  </a>
                </div>
              </div>
            ))
          )}
        </div>
      </section>
    </div>
  );
};
