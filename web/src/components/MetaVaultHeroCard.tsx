import React, { useMemo, useState } from "react";
import { type Address, formatEther, formatUnits, parseEther, parseUnits, zeroAddress } from "viem";
import {
  Activity,
  ArrowRight,
  ArrowUpRight,
  Building2,
  CheckCircle2,
  ChevronDown,
  ChevronUp,
  Coins,
  ExternalLink,
  Fingerprint,
  Flame,
  LockOpen,
  Radar,
  RefreshCw,
  ShieldAlert,
  ShieldCheck,
  Sparkles,
  TrendingUp,
  Wallet,
  Zap
} from "lucide-react";
import type { RampAsset } from "../utils/coinbaseRamp";
import type { SmartWalletCapabilities } from "../utils/smartWalletBatch";
import type { FiatRampTab } from "./FiatRampModal";
import {
  type VaultSummaryData,
  formatApr,
  formatRelativeBlockAge,
  formatSignedPct,
  formatSignedUsd,
  formatToken,
  formatUsd,
  shortAddr
} from "../utils/format";
import {
  META_CANDIDATE_META,
  V3_USDC_CANDIDATE_META,
  V4_USDC_CANDIDATE_META,
  type MetaVaultHistorySummary,
  type MetaVaultSnapshotData,
  type UserMetaPerformance,
  estimateMetaWithdrawUsdc
} from "../utils/metaVaultHistory";
import type { ProtocolRelease } from "../config/network";

function formatSignedApr(bps: bigint): string {
  const n = Number(bps) / 100;
  if (!Number.isFinite(n)) return "0.0%";
  const sign = n > 0 ? "+" : "";
  return `${sign}${n.toFixed(1)}%`;
}

interface MetaVaultHeroCardProps {
  protocolRelease?: ProtocolRelease;
  metaVaultAddress: Address;
  snap: MetaVaultSnapshotData | null;
  candidateVaults?: VaultSummaryData[];
  history: MetaVaultHistorySummary | null;
  userPerf: UserMetaPerformance | null;
  latestBlock: bigint | null;
  hasActivePositionView: boolean;
  isConnected: boolean;
  busyAction: string | null;
  smartWalletCaps?: SmartWalletCapabilities;
  onOpenConnectMenu?: () => void;
  onQuickPasskeyConnect?: () => void;
  onOpenFiatModal?: (opts: {
    tab: FiatRampTab;
    asset?: RampAsset;
    usdAmount?: string;
    cryptoAmount?: string;
    preferWethUnwrap?: boolean;
    returnRef?: string | null;
  }) => void;
  onDepositUsdc: (usdcRaw: bigint) => Promise<boolean> | void;
  onWithdrawUsdc: (metaShares: bigint) => Promise<boolean> | void;
  onEmergencyWithdraw: (metaShares: bigint) => void;
  onRotate: (targetIndex: number) => void;
  onCompoundAero: () => void;
  onPokeVolatility?: () => void;
  onOpenUnderlyingVault: (coreVault: Address) => void;
}

export const MetaVaultHeroCard: React.FC<MetaVaultHeroCardProps> = ({
  protocolRelease = "v3",
  metaVaultAddress,
  snap,
  candidateVaults,
  history,
  userPerf,
  latestBlock,
  hasActivePositionView,
  isConnected,
  busyAction,
  smartWalletCaps,
  onOpenConnectMenu,
  onQuickPasskeyConnect,
  onOpenFiatModal,
  onDepositUsdc,
  onWithdrawUsdc,
  onEmergencyWithdraw,
  onRotate,
  onCompoundAero,
  onPokeVolatility,
  onOpenUnderlyingVault
}) => {
  const [tab, setTab] = useState<"deposit" | "withdraw">("deposit");
  const [railMode, setRailMode] = useState<"crypto" | "usd">("crypto");
  const [usdcInput, setUsdcInput] = useState<string>("");
  const [withdrawPct, setWithdrawPct] = useState<number>(100);
  const [customSharesInput, setCustomSharesInput] = useState<string>("");
  const [showLedger, setShowLedger] = useState<boolean>(false);
  const [showEmergency, setShowEmergency] = useState<boolean>(false);

  const isV4 = protocolRelease === "v4";
  const isV3 = protocolRelease === "v3";
  const isNetLvr = isV4 || isV3;
  const candidateMetaList = isV4
    ? V4_USDC_CANDIDATE_META
    : isV3
    ? V3_USDC_CANDIDATE_META
    : META_CANDIDATE_META;
  const shareTicker = isV4 ? "zlpUSDC" : isV3 ? "fvMETA-USDC" : "almMETA-USDC";

  const maxCandidateApr = useMemo(() => {
    if (!snap) return 10_000n;
    const arr =
      isNetLvr && snap.candidateVaultsNetAprBps
        ? snap.candidateVaultsNetAprBps
        : snap.candidateVaultsAprBps;
    let m = 100n;
    for (const bps of arr) {
      if (bps > m) m = bps;
    }
    return m;
  }, [snap, isNetLvr]);

  const candidateByCore = useMemo(
    () =>
      new Map(
        (candidateVaults ?? []).map((v) => [v.coreVault.toLowerCase(), v])
      ),
    [candidateVaults]
  );

  const liveAeroPriceUsd = useMemo(() => {
    for (const v of candidateVaults ?? []) {
      if (v.aeroPriceUsdX18 > 0n) return Number(formatEther(v.aeroPriceUsdX18));
    }
    return 0.45;
  }, [candidateVaults]);

  if (!snap) {
    return (
      <section className="mt-6 rounded-3xl border border-slate-200/90 bg-white p-6 shadow-card">
        <div className="flex items-center gap-3 text-sm font-semibold text-cobalt-700">
          <RefreshCw className="h-4 w-4 animate-spin text-[#0052FF]" />
          Loading {isV4 ? "zlpUSDC Auto-Pilot Vault (Dual-Speed EWMA + Cash Shelter)" : "Auto-Pilot USDC Vault"}…
        </div>
      </section>
    );
  }

  const activeMeta = candidateMetaList[snap.activeIndex] ?? candidateMetaList[0];
  const recMeta =
    candidateMetaList[snap.recommendedTargetIndex] ?? candidateMetaList[0];
  const ethSigPct =
    snap.ethEwmaVarBps !== undefined
      ? Math.round(Math.sqrt(Number(snap.ethEwmaVarBps) / 10_000) * 100)
      : null;
  const btcSigPct =
    snap.btcEwmaVarBps !== undefined
      ? Math.round(Math.sqrt(Number(snap.btcEwmaVarBps) / 10_000) * 100)
      : null;
  const ethFastPct =
    snap.ethFastVarBps !== undefined
      ? Math.round(Math.sqrt(Number(snap.ethFastVarBps) / 10_000) * 100)
      : null;
  const btcFastPct =
    snap.btcFastVarBps !== undefined
      ? Math.round(Math.sqrt(Number(snap.btcFastVarBps) / 10_000) * 100)
      : null;
  const recCoreAddr =
    snap.candidateCoreVaults[snap.recommendedTargetIndex]?.toLowerCase() ?? "";
  const recInRange =
    recCoreAddr === zeroAddress.toLowerCase()
      ? true
      : candidateByCore.get(recCoreAddr)?.inRange ?? true;
  const inCashShelter = isV4 && snap.activeIndex === 4;

  const sharePriceNum = Number(formatEther(snap.sharePriceUsdcX18));
  const sharePriceLabel = Number.isFinite(sharePriceNum)
    ? `$${sharePriceNum.toFixed(4)}`
    : "$1.0000";

  const userVestingProfitX18 =
    hasActivePositionView &&
    snap.unlockedCoreShares > 0n &&
    snap.lockedProfitCoreShares > 0n
      ? (snap.userValueUsdcX18 * snap.lockedProfitCoreShares) /
        snap.unlockedCoreShares
      : 0n;
  const userVestingProfitUsd = Number(formatEther(userVestingProfitX18));

  const parsedUsdcRaw = (() => {
    try {
      if (!usdcInput || Number(usdcInput) <= 0) return 0n;
      return parseUnits(usdcInput, 6);
    } catch {
      return 0n;
    }
  })();

  const estSharesOut =
    parsedUsdcRaw > 0n && snap.sharePriceUsdcX18 > 0n
      ? (parsedUsdcRaw * 10n ** 12n * 10n ** 18n) / snap.sharePriceUsdcX18
      : 0n;

  const selectedWithdrawShares = (() => {
    if (customSharesInput.trim()) {
      try {
        const s = parseEther(customSharesInput.trim());
        return s > snap.userMetaShares ? snap.userMetaShares : s;
      } catch {
        return 0n;
      }
    }
    return (snap.userMetaShares * BigInt(withdrawPct)) / 100n;
  })();

  const estUsdcOutX18 =
    snap.totalSupply > 0n
      ? (snap.tvlUsdX18 * selectedWithdrawShares) / snap.totalSupply
      : 0n;

  const setDepositPct = (pct: number) => {
    if (snap.userWalletUsdc === 0n) return;
    const amt = (snap.userWalletUsdc * BigInt(pct)) / 100n;
    setUsdcInput(formatUnits(amt, 6));
  };

  const secSinceRotation =
    snap.lastRotationAt > 0
      ? Math.max(0, Math.floor(Date.now() / 1000) - snap.lastRotationAt)
      : 0;
  const lastRotLabel =
    secSinceRotation < 60
      ? `${secSinceRotation}s ago`
      : secSinceRotation < 3600
      ? `${Math.floor(secSinceRotation / 60)}m ago`
      : `${Math.floor(secSinceRotation / 3600)}h ${Math.floor(
          (secSinceRotation % 3600) / 60
        )}m ago`;

  return (
    <section
      id="zlp-usdc-vault"
      className="mt-7 overflow-hidden rounded-3xl border border-slate-200/90 bg-white shadow-card scroll-mt-20"
    >
      {/* Top Sapphire Telemetry Strip */}
      <div className="flex flex-wrap items-center justify-between gap-2 bg-gradient-to-r from-[#081433] via-[#0B1E4E] to-[#0E296B] px-5 py-3 text-xs text-white">
        <div className="flex flex-wrap items-center gap-2.5">
          <span className="inline-flex items-center gap-1.5 rounded-full border border-sky-400/35 bg-sky-400/15 px-2.5 py-0.5 font-bold text-sky-100">
            <Radar className="h-3.5 w-3.5 text-amber-300" />
            {isV4
              ? "v4 zlpUSDC · DUAL-SPEED EWMA (6h/24h) + IDLE 100% USDC CASH SHELTER"
              : isV3
              ? "v3 LEGACY · 5-SLOT NET-OF-LVR + BTC ±40% BUNKER"
              : protocolRelease === "v2"
              ? "v2 LEGACY · 50% USDC CUSHION"
              : "v1 LEGACY TEST · 5-POOL META-VAULT"}
          </span>
          <span className="text-slate-200">
            <strong className="text-white">Pure USDC In → Pure USDC Out</strong> ·{" "}
            {isV4
              ? "Zero-swap single-sided ±2% LP + automatic 100% USDC Cash Shelter during volatility spikes"
              : isV3
              ? "EWMA24 LVR-adjusted rotation across ETH/USDC, BTC/USDC & BTC Wide Bunker"
              : protocolRelease === "v2"
              ? "Pool Rotation across ETH/USDC & BTC/USDC with on-chain payback guards"
              : "Auto-rotates 100% of capital into the highest live 15-minute APR pool"}
          </span>
        </div>
        <a
          href={`https://basescan.org/address/${metaVaultAddress}`}
          target="_blank"
          rel="noopener noreferrer"
          className="inline-flex items-center gap-1 font-mono text-[11px] text-sky-200 hover:text-white"
        >
          {shareTicker} ({shortAddr(metaVaultAddress)}) <ExternalLink className="h-3 w-3" />
        </a>
      </div>

      {/* Main 2-Column Layout */}
      <div className="grid gap-6 p-5 lg:grid-cols-12 lg:p-6">
        {/* LEFT 7 COLS: Telemetry + Live Yield Radar Leaderboard */}
        <div className="space-y-5 lg:col-span-7">
          <div className="flex flex-wrap items-start justify-between gap-4">
            <div>
              <div className="flex flex-wrap items-center gap-2.5">
                {isV4 && (
                  <img
                    src="./zlp-token-usdc.svg"
                    alt="zlpUSDC"
                    className="h-9 w-9 shrink-0 rounded-full shadow-sm"
                  />
                )}
                <h2 className="text-xl font-extrabold tracking-tight text-slate-950 sm:text-2xl">
                  {isV4 ? "ZLP Auto-Pilot USDC Vault" : "Auto-Pilot USDC Meta-Vault"}
                </h2>
                <span className="rounded-lg border border-cobalt-200 bg-cobalt-50 px-2 py-0.5 font-mono text-[11px] font-bold text-cobalt-700">
                  {shareTicker}
                </span>
                <span className="rounded-lg border border-amber-300 bg-amber-50 px-2 py-0.5 text-[11px] font-bold text-amber-800">
                  0% FEE
                </span>
              </div>
              <p className="mt-1.5 text-xs leading-relaxed text-slate-600">
                Continuously reads on-chain{" "}
                <code className="rounded bg-slate-100 px-1 py-0.5 font-mono text-[11px] text-cobalt-700">
                  CLGaugeTape
                </code>{" "}
                &amp;{" "}
                <code className="rounded bg-slate-100 px-1 py-0.5 font-mono text-[11px] text-cobalt-700">
                  CLPoolTape
                </code>{" "}
                15-minute windows (harmonic TWAP anti-JIT), executing twin-pool rotations with{" "}
                <strong className="text-slate-900">$0 bridge swaps</strong> and cross-asset moves
                via <strong className="text-slate-900">0.85 bps CL1 routing</strong>.
              </p>
            </div>
          </div>

          {/* 4 Metric Tiles */}
          <div className="grid grid-cols-2 gap-3 sm:grid-cols-4">
            <div className="rounded-2xl border border-cobalt-200/80 bg-cobalt-50/50 p-3.5">
              <div className="text-[10px] font-bold uppercase tracking-wider text-cobalt-700">
                {isNetLvr && snap.currentNetAprBps !== undefined ? "Active Net-of-LVR" : "Active 15m APR"}
              </div>
              <div
                className={`mt-1 text-2xl font-extrabold tabular-nums ${
                  isNetLvr && snap.currentNetAprBps !== undefined && snap.currentNetAprBps < 0n
                    ? "text-amber-700"
                    : "text-[#0052FF]"
                }`}
              >
                {isNetLvr && snap.currentNetAprBps !== undefined
                  ? formatSignedApr(snap.currentNetAprBps)
                  : formatApr(snap.currentLiveAprBps)}
              </div>
              <div className="mt-1 flex items-center gap-1 text-[11px] font-semibold text-slate-700">
                <Zap className="h-3 w-3 text-amber-500" />
                {activeMeta.shortLabel} {activeMeta.feeTierLabel}
              </div>
              {isNetLvr && snap.currentNetAprBps !== undefined && (
                <div className="mt-0.5 font-mono text-[10px] text-slate-500 tabular-nums">
                  Gross {formatApr(snap.currentLiveAprBps)}
                </div>
              )}
            </div>

            <div className="rounded-2xl border border-slate-200/90 bg-slate-50/75 p-3.5">
              <div className="text-[10px] font-bold uppercase tracking-wider text-slate-500">
                Meta TVL &amp; NAV
              </div>
              <div className="mt-1 text-xl font-extrabold text-slate-950 tabular-nums">
                {formatUsd(snap.tvlUsdX18)}
              </div>
              <div className="mt-1 font-mono text-[11px] text-slate-500 tabular-nums">
                Share: <span className="font-bold text-teal-700">{sharePriceLabel}</span>
              </div>
            </div>

            <div className="rounded-2xl border border-slate-200/90 bg-slate-50/75 p-3.5">
              <div className="text-[10px] font-bold uppercase tracking-wider text-slate-500">
                Rotations &amp; $AERO
              </div>
              <div className="mt-1 text-xl font-extrabold text-slate-950 tabular-nums">
                {snap.totalRotations}{" "}
                <span className="text-xs font-medium text-slate-500">hops</span>
              </div>
              <div className="mt-1 text-[11px] font-semibold text-cobalt-700 tabular-nums">
                +{formatToken(snap.cumulativeAeroCompounded, 18, 3)} $AERO
              </div>
            </div>

            <div className="rounded-2xl border border-slate-200/90 bg-slate-50/75 p-3.5">
              <div className="text-[10px] font-bold uppercase tracking-wider text-slate-500">
                Your USDC Value
              </div>
              <div className="mt-1 text-xl font-extrabold text-slate-950 tabular-nums">
                {hasActivePositionView
                  ? userPerf
                    ? `$${userPerf.liveValueUsdc.toLocaleString(undefined, {
                        minimumFractionDigits: 2,
                        maximumFractionDigits: 2
                      })}`
                    : formatUsd(snap.userValueUsdcX18)
                  : "$0.00"}
              </div>
              {userVestingProfitUsd >= 0.01 && (
                <div
                  title="Included above — freshly compounded $AERO LP profit unlocking linearly into immediate withdrawable NAV over 6 hours (anti-sandwich protection)."
                  className="mt-0.5 font-mono text-[10px] font-semibold text-cobalt-700 tabular-nums"
                >
                  incl. {formatSignedUsd(userVestingProfitUsd).replace("+", "")} vesting (6h)
                </div>
              )}
              {hasActivePositionView && userPerf && userPerf.hasActivity ? (
                <div
                  className={`mt-1 font-mono text-[10px] font-bold tabular-nums ${
                    userPerf.netUsdcPnl >= -0.005 ? "text-teal-700" : "text-amber-700"
                  }`}
                >
                  {formatSignedUsd(userPerf.netUsdcPnl)} (
                  {formatSignedPct(userPerf.netUsdcPnlPct)})
                </div>
              ) : (
                <div className="mt-1 text-[11px] text-slate-400">USDC-denominated</div>
              )}
            </div>
          </div>

          {/* 5-Pool Real-Time Live Yield Radar */}
          <div className="rounded-2xl border border-slate-200/90 bg-slate-50/70 p-4">
            <div className="mb-3 flex flex-wrap items-center justify-between gap-2">
              <div className="flex flex-wrap items-center gap-2">
                <Flame className="h-4 w-4 text-amber-500" />
                <span className="text-xs font-extrabold uppercase tracking-wider text-slate-800">
                  {isV4
                    ? "Live v4 Regime Radar · 4 Pools + Cash Shelter"
                    : isV3
                    ? "Live Net-of-LVR Radar · 5-Slot Leaderboard"
                    : "Live Yield Radar · 15-Minute Pool Leaderboard"}
                </span>
                <span
                  title="Evaluates 15-minute CLGaugeTape & CLPoolTape windows using pure harmonic TWAP liquidity so 1-block flash-liquidity additions or withdrawals cannot manipulate APRs."
                  className="rounded-md border border-cobalt-200 bg-cobalt-50 px-1.5 py-0.5 font-mono text-[10px] font-semibold text-cobalt-700"
                >
                  {isV4 && ethFastPct !== null && btcFastPct !== null && ethSigPct !== null && btcSigPct !== null
                    ? `Dual σ (6h/24h): ETH ${ethFastPct}%/${ethSigPct}% · BTC ${btcFastPct}%/${btcSigPct}%`
                    : isV3 && ethSigPct !== null && btcSigPct !== null
                    ? `EWMA24 σ: ETH ${ethSigPct}% · BTC ${btcSigPct}%`
                    : "Harmonic TWAP"}
                </span>
              </div>
              <span className="text-[11px] text-slate-500">
                Last hop: <strong className="text-slate-800">{lastRotLabel}</strong> ·{" "}
                <span className="font-medium text-cobalt-700">{snap.rotationReason}</span>
              </span>
            </div>

            <div className="space-y-2">
              {candidateMetaList.map((cand) => {
                const aprBps = snap.candidateVaultsAprBps[cand.index] ?? 0n;
                const lvrBps = snap.candidateVaultsLvrBps?.[cand.index];
                const netBps = snap.candidateVaultsNetAprBps?.[cand.index];
                const displayBps = isNetLvr && netBps !== undefined ? netBps : aprBps;
                const eligible = snap.candidateEligible[cand.index] ?? false;
                const vaultAddr = snap.candidateCoreVaults[cand.index] ?? zeroAddress;
                const isBunkerSlot = vaultAddr.toLowerCase() === zeroAddress.toLowerCase();
                const candInRange = isBunkerSlot
                  ? true
                  : candidateByCore.get(vaultAddr.toLowerCase())?.inRange ?? true;
                const isActive = snap.activeIndex === cand.index;
                const isRecommended =
                  snap.canRotateNow && snap.recommendedTargetIndex === cand.index;
                const barPct = Math.max(
                  4,
                  Math.min(100, displayBps > 0n ? Number((displayBps * 100n) / maxCandidateApr) : 4)
                );

                return (
                  <div
                    key={cand.index}
                    className={`rounded-xl border p-2.5 transition ${
                      isActive
                        ? "border-cobalt-400 bg-cobalt-50/75 shadow-sm"
                        : isRecommended && candInRange
                        ? "border-amber-300 bg-amber-50/80"
                        : isRecommended
                        ? "border-sky-300 bg-sky-50/70"
                        : "border-slate-200/80 bg-white hover:border-slate-300"
                    }`}
                  >
                    <div className="flex flex-wrap items-center justify-between gap-2 text-xs">
                      <div className="flex flex-wrap items-center gap-2">
                        {isBunkerSlot ? (
                          <span className="inline-flex items-center gap-1 font-bold text-slate-900">
                            <span>{cand.shortLabel}</span>
                            <span className="rounded bg-teal-100 px-1.5 py-0.5 font-mono text-[10px] font-bold text-teal-800">
                              {cand.feeTierLabel}
                            </span>
                          </span>
                        ) : (
                          <button
                            type="button"
                            onClick={() => onOpenUnderlyingVault(vaultAddr)}
                            className="inline-flex items-center gap-1 font-bold text-slate-900 hover:text-[#0052FF]"
                            title="Inspect underlying CoreVault analytics"
                          >
                            <span>{cand.shortLabel}</span>
                            <span className="rounded bg-slate-100 px-1.5 py-0.5 font-mono text-[10px] font-bold text-cobalt-700">
                              {cand.feeTierLabel}
                            </span>
                            <ArrowUpRight className="h-3 w-3 text-slate-400" />
                          </button>
                        )}
                        <span className="hidden text-[10px] font-medium text-slate-500 sm:inline">
                          {cand.swapCostType}
                        </span>
                      </div>

                      <div className="flex items-center gap-2">
                        {isActive && (
                          <span className="inline-flex items-center gap-1 rounded-full bg-[#0052FF] px-2 py-0.5 text-[10px] font-bold text-white">
                            <span className="h-1.5 w-1.5 animate-pulse rounded-full bg-amber-300" />
                            100% DEPLOYED
                          </span>
                        )}
                        {isRecommended && candInRange && (
                          <span className="rounded-full bg-amber-500/20 px-2 py-0.5 text-[10px] font-bold text-amber-800">
                            ROTATION READY
                          </span>
                        )}
                        {isRecommended && !candInRange && (
                          <span
                            title="Pool moved >3% — keeper is centering this candidate's range before rotating so slippage stays near 0."
                            className="rounded-full bg-sky-100 px-2 py-0.5 text-[10px] font-bold text-sky-800"
                          >
                            CENTERING RANGE
                          </span>
                        )}
                        {!isActive && !eligible && (
                          <span
                            title={
                              protocolRelease === "v2" && cand.index === 4
                                ? "v2 Meta-Vault permanently excludes ETH/BTC on-chain so ~50% of your capital is always cushioned in USDC."
                                : "Unseeded pool unlocks automatically once initial seed minimum is met."
                            }
                            className="rounded-full border border-slate-200 bg-slate-100 px-2 py-0.5 text-[10px] font-medium text-slate-500"
                          >
                            {protocolRelease === "v2" && cand.index === 4
                              ? "Excluded (50% USDC Cushion)"
                              : "Auto-Unlocks"}
                          </span>
                        )}
                        {isNetLvr && lvrBps !== undefined && !isBunkerSlot && (
                          <span className="hidden font-mono text-[10px] text-slate-400 tabular-nums sm:inline">
                            ({formatApr(aprBps)} − {formatApr(lvrBps)} LVR)
                          </span>
                        )}
                        <span
                          className={`min-w-[72px] text-right font-mono text-sm font-extrabold tabular-nums ${
                            displayBps < 0n ? "text-amber-700" : "text-cobalt-700"
                          }`}
                        >
                          {isNetLvr && netBps !== undefined ? formatSignedApr(netBps) : formatApr(aprBps)}
                        </span>
                      </div>
                    </div>

                    <div className="mt-1.5 h-1.5 w-full overflow-hidden rounded-full bg-slate-200/80">
                      <div
                        style={{ width: `${barPct}%` }}
                        className={`h-full rounded-full ${
                          isActive
                            ? "bg-gradient-to-r from-[#0052FF] to-sky-500"
                            : isRecommended
                            ? "bg-gradient-to-r from-amber-500 to-cobalt-500"
                            : "bg-slate-400/70"
                        }`}
                      />
                    </div>
                  </div>
                );
              })}
            </div>

            {/* Permissionless Self-Keeper Strip */}
            <div className="mt-3 flex flex-wrap items-center justify-between gap-2 border-t border-slate-200/80 pt-3 text-xs">
              <div className="flex flex-wrap items-center gap-3 text-[11px] text-slate-600">
                <span className="inline-flex items-center gap-1">
                  <Coins className="h-3.5 w-3.5 text-amber-500" />
                  Pending Self-Compound:{" "}
                  <strong className="text-slate-900">
                    {formatToken(snap.pendingAero, 18, 4)} $AERO
                  </strong>
                  {snap.tvlUsdX18 > 0n && (
                    <span
                      title="Dynamic gas-optimal keeper compound threshold: sqrt(2 * txGasUsd * tvlUsd) — also auto-compounds for $0 extra gas on any pool rotation."
                      className="text-slate-400"
                    >
                      {" "}
                      / ~
                      {Math.max(
                        4,
                        Math.sqrt(2 * 0.04 * Number(formatEther(snap.tvlUsdX18))) /
                          Math.max(0.01, liveAeroPriceUsd)
                      ).toFixed(1)}{" "}
                      auto-target
                    </span>
                  )}
                </span>
                <span>·</span>
                <span>Permissionless 0% keeper</span>
              </div>

              <div className="flex items-center gap-2">
                {snap.canRotateNow && (
                  <button
                    type="button"
                    disabled={!isConnected || busyAction !== null || !recInRange}
                    title={
                      !recInRange
                        ? "Target pool range moved >3% — keeper is centering the candidate range first."
                        : undefined
                    }
                    onClick={() => onRotate(snap.recommendedTargetIndex)}
                    className="inline-flex items-center gap-1 rounded-lg border border-amber-300 bg-amber-50 px-2.5 py-1 text-[11px] font-bold text-amber-900 hover:bg-amber-100 disabled:opacity-50"
                  >
                    <RefreshCw className="h-3 w-3" />
                    {recInRange
                      ? `Rotate to ${recMeta.shortLabel} ${recMeta.feeTierLabel}`
                      : `Centering ${recMeta.shortLabel} ${recMeta.feeTierLabel}…`}
                  </button>
                )}
                {isNetLvr && onPokeVolatility && (
                  <button
                    type="button"
                    disabled={!isConnected || busyAction !== null}
                    onClick={onPokeVolatility}
                    className="inline-flex items-center gap-1 rounded-lg border border-slate-200 bg-white px-2.5 py-1 text-[11px] font-bold text-slate-700 hover:border-cobalt-400 hover:text-cobalt-700 disabled:opacity-50"
                  >
                    <Activity className="h-3 w-3" />
                    Poke Vol
                  </button>
                )}
                {!inCashShelter && snap.pendingAero >= 10n ** 15n && (
                  <button
                    type="button"
                    disabled={!isConnected || busyAction !== null}
                    onClick={onCompoundAero}
                    className="inline-flex items-center gap-1 rounded-lg border border-cobalt-200 bg-cobalt-50 px-2.5 py-1 text-[11px] font-bold text-cobalt-700 hover:bg-cobalt-100 disabled:opacity-50"
                  >
                    <TrendingUp className="h-3 w-3" />
                    Compound $AERO
                  </button>
                )}
              </div>
            </div>
          </div>
        </div>

        {/* RIGHT 5 COLS: 1-Click Pure USDC Deposit & Withdraw */}
        <div className="flex flex-col justify-between rounded-2xl border border-slate-200/90 bg-slate-50/75 p-5 lg:col-span-5">
          <div>
            {/* Deposit / Withdraw Switcher */}
            <div className="grid grid-cols-2 gap-1.5 rounded-xl border border-slate-200 bg-slate-100 p-1">
              <button
                type="button"
                onClick={() => setTab("deposit")}
                className={`rounded-lg py-2 text-xs font-bold transition ${
                  tab === "deposit"
                    ? "bg-[#0052FF] text-white shadow-sm"
                    : "text-slate-600 hover:text-slate-950"
                }`}
              >
                {railMode === "usd" ? "Deposit USD" : "Deposit USDC"}
              </button>
              <button
                type="button"
                onClick={() => setTab("withdraw")}
                className={`rounded-lg py-2 text-xs font-bold transition ${
                  tab === "withdraw"
                    ? "bg-[#0052FF] text-white shadow-sm"
                    : "text-slate-600 hover:text-slate-950"
                }`}
              >
                {railMode === "usd" ? "Withdraw to Bank" : "Withdraw USDC"}
              </button>
            </div>

            {/* Unified Funding / Payout Rail Switcher: Crypto (Wallet) vs USD (Bank / Card) */}
            {onOpenFiatModal && (
              <div className="mt-2.5 grid grid-cols-2 gap-1.5">
                <button
                  type="button"
                  onClick={() => setRailMode("crypto")}
                  className={`inline-flex items-center justify-center gap-1.5 rounded-xl border px-2.5 py-1.5 text-[11px] font-bold transition ${
                    railMode === "crypto"
                      ? "border-[#0052FF] bg-cobalt-50/70 text-cobalt-800"
                      : "border-slate-200 bg-white text-slate-600 hover:border-slate-300"
                  }`}
                >
                  <Wallet className="h-3.5 w-3.5" />
                  Crypto (Wallet)
                </button>
                <button
                  type="button"
                  onClick={() => {
                    setRailMode("usd");
                    if (!usdcInput) setUsdcInput("1000");
                  }}
                  className={`inline-flex items-center justify-center gap-1.5 rounded-xl border px-2.5 py-1.5 text-[11px] font-bold transition ${
                    railMode === "usd"
                      ? "border-teal-500 bg-teal-50/75 text-teal-800"
                      : "border-slate-200 bg-white text-slate-600 hover:border-teal-300"
                  }`}
                >
                  <Building2 className="h-3.5 w-3.5" />
                  USD (Bank / Card)
                </button>
              </div>
            )}

            {tab === "deposit" ? (
              <div className="mt-4 space-y-4">
                {isV4 && inCashShelter && (
                  <div className="flex items-start gap-2 rounded-xl border border-teal-200 bg-teal-50/70 px-3 py-2 text-[11px] leading-relaxed text-teal-900">
                    <ShieldCheck className="mt-0.5 h-3.5 w-3.5 shrink-0 text-teal-700" />
                    <span>
                      <strong>Storm Shield Active (0% LVR):</strong> Your USDC parks safely in 100%
                      native cash right now and auto-deploys into ±2% LP the moment APR ≥ 1.3× LVR.
                    </span>
                  </div>
                )}
                <div>
                  <div className="flex items-center justify-between text-xs text-slate-500">
                    <span className="font-medium">
                      {railMode === "usd" ? "Amount (USD → USDC)" : "Amount (Pure USDC)"}
                    </span>
                    <span className="font-mono text-[11px]">
                      Wallet:{" "}
                      <strong className="text-slate-900">
                        {hasActivePositionView
                          ? `${formatToken(snap.userWalletUsdc, 6, 2)} USDC`
                          : "—"}
                      </strong>
                    </span>
                  </div>

                  <div className="mt-1.5 flex items-center rounded-xl border border-slate-300 bg-white px-3.5 py-2.5 shadow-sm focus-within:border-[#0052FF] focus-within:ring-2 focus-within:ring-[#0052FF]/15">
                    {railMode === "usd" && (
                      <span className="mr-1.5 font-mono text-base font-bold text-slate-400">$</span>
                    )}
                    <input
                      type="number"
                      min="0"
                      step="any"
                      value={usdcInput}
                      onChange={(e) => setUsdcInput(e.target.value)}
                      placeholder="0.00"
                      className="w-full bg-transparent text-lg font-extrabold text-slate-950 outline-none tabular-nums placeholder:text-slate-300"
                    />
                    <span className="ml-2 rounded-lg border border-cobalt-200 bg-cobalt-50 px-2.5 py-1 text-xs font-bold text-cobalt-700">
                      {railMode === "usd" ? "USD" : "USDC"}
                    </span>
                  </div>

                  <div className="mt-2 flex items-center gap-1.5">
                    {railMode === "usd"
                      ? (["100", "500", "1000", "5000"] as const).map((preset) => (
                          <button
                            key={preset}
                            type="button"
                            onClick={() => setUsdcInput(preset)}
                            className={`flex-1 rounded-lg border py-1 text-[11px] font-bold transition ${
                              usdcInput === preset
                                ? "border-[#0052FF] bg-cobalt-50 text-cobalt-800"
                                : "border-slate-200 bg-white text-slate-600 hover:border-cobalt-400 hover:text-cobalt-700"
                            }`}
                          >
                            ${Number(preset) >= 1000 ? `${Number(preset) / 1000}k` : preset}
                          </button>
                        ))
                      : [25, 50, 75, 100].map((pct) => (
                          <button
                            key={pct}
                            type="button"
                            onClick={() => setDepositPct(pct)}
                            className="flex-1 rounded-lg border border-slate-200 bg-white py-1 text-[11px] font-bold text-slate-600 transition hover:border-cobalt-400 hover:text-cobalt-700"
                          >
                            {pct === 100 ? "MAX" : `${pct}%`}
                          </button>
                        ))}
                  </div>
                </div>

                {/* Guided Non-Custodial USD → zlpUSDC Flow */}
                {railMode === "usd" && onOpenFiatModal && (
                  <div className="space-y-2 rounded-xl border border-teal-200 bg-teal-50/50 p-3 text-[11px]">
                    <div className="flex items-center justify-between font-bold text-teal-900">
                      <span>2-Step Non-Custodial USD Deposit</span>
                      {smartWalletCaps?.gaslessActive && (
                        <span className="rounded-md bg-teal-100 px-1.5 py-0.5 text-[9px] font-extrabold text-teal-800">
                          Gasless 1-Tap
                        </span>
                      )}
                    </div>
                    <div className="space-y-1 text-slate-600">
                      <div className="flex items-center justify-between">
                        <span>
                          1. Fund via Apple Pay / Bank (Coinbase) → arrives as USDC
                        </span>
                        {isConnected && parsedUsdcRaw > 0n && snap.userWalletUsdc >= parsedUsdcRaw ? (
                          <span className="font-bold text-teal-700">Ready</span>
                        ) : (
                          <span className="font-mono text-[10px] text-slate-500">
                            {isConnected ? `$${formatToken(snap.userWalletUsdc, 6, 0)} bal` : "Sign in"}
                          </span>
                        )}
                      </div>
                      <div>
                        2. 1-Tap Deposit into immutable{" "}
                        <strong className="text-slate-900">{shareTicker}</strong> (100% self-custodial)
                      </div>
                    </div>
                  </div>
                )}

                <div className="space-y-1.5 rounded-xl border border-slate-200/90 bg-white p-3.5 text-xs">
                  <div className="flex items-center justify-between text-slate-500">
                    <span>Est. Meta-Vault Shares</span>
                    <span className="font-mono font-bold text-slate-900 tabular-nums">
                      {estSharesOut > 0n
                        ? `${formatToken(estSharesOut, 18, 4)} ${shareTicker}`
                        : "—"}
                    </span>
                  </div>
                  <div className="flex items-center justify-between text-slate-500">
                    <span>Immediate Target Allocation</span>
                    <span className="font-bold text-cobalt-700">
                      100% → {activeMeta.shortLabel} {activeMeta.feeTierLabel}
                    </span>
                  </div>
                  <div className="flex items-center justify-between text-slate-500">
                    <span>Execution Mode</span>
                    <span className="font-medium text-slate-700">
                      {smartWalletCaps?.gaslessActive
                        ? "Gasless 1-Tap Batch (0 ETH needed)"
                        : smartWalletCaps?.supportsBatching
                        ? "1-Tap Batched Approve + Deposit"
                        : "0.40% Sim · 0.35% 5m TWAP · 0.65% Floor"}
                    </span>
                  </div>
                </div>

                {!isConnected ? (
                  <div className="space-y-2">
                    {railMode === "usd" && onQuickPasskeyConnect ? (
                      <>
                        <button
                          type="button"
                          onClick={onQuickPasskeyConnect}
                          className="flex w-full items-center justify-center gap-2 rounded-xl bg-[#0052FF] py-3 text-sm font-bold text-white shadow-lg shadow-cobalt-600/20 transition hover:bg-[#003ECC]"
                        >
                          <Fingerprint className="h-4 w-4" />
                          Step 1: Sign In with Face ID / Passkey (No Wallet Needed)
                        </button>
                        {onOpenConnectMenu && (
                          <button
                            type="button"
                            onClick={onOpenConnectMenu}
                            className="w-full text-center text-[11px] font-semibold text-slate-500 underline hover:text-slate-800"
                          >
                            Already have MetaMask or Rabby? Connect wallet
                          </button>
                        )}
                      </>
                    ) : (
                      <button
                        type="button"
                        onClick={onOpenConnectMenu}
                        className="flex w-full items-center justify-center gap-2 rounded-xl bg-[#0052FF] py-3 text-sm font-bold text-white shadow-lg shadow-cobalt-600/20 transition hover:bg-[#003ECC]"
                      >
                        <Wallet className="h-4 w-4" />
                        Sign In / Connect Wallet to Deposit
                      </button>
                    )}
                  </div>
                ) : railMode === "usd" &&
                  onOpenFiatModal &&
                  (parsedUsdcRaw === 0n || snap.userWalletUsdc < parsedUsdcRaw) ? (
                  <div className="space-y-2">
                    <button
                      type="button"
                      disabled={!(Number(usdcInput) >= 5)}
                      onClick={() =>
                        onOpenFiatModal({
                          tab: "fund",
                          asset: "USDC",
                          usdAmount: usdcInput || "1000"
                        })
                      }
                      className="flex w-full items-center justify-center gap-2 rounded-xl bg-[#0052FF] py-3 text-sm font-bold text-white shadow-lg shadow-cobalt-600/20 transition hover:bg-[#003ECC] disabled:cursor-not-allowed disabled:opacity-50"
                    >
                      <Building2 className="h-4 w-4" />
                      {Number(usdcInput) >= 5
                        ? `Step 1: Add $${Number(usdcInput).toLocaleString()} USD via Bank / Apple Pay →`
                        : "Enter at least $5 USD"}
                    </button>
                    {snap.userWalletUsdc > 0n && (
                      <button
                        type="button"
                        disabled={busyAction !== null}
                        onClick={() => void onDepositUsdc(snap.userWalletUsdc)}
                        className="flex w-full items-center justify-center gap-1.5 rounded-xl border border-teal-300 bg-teal-50/75 py-2 text-xs font-extrabold text-teal-800 hover:bg-teal-100 disabled:opacity-50"
                      >
                        <Sparkles className="h-3.5 w-3.5" />
                        Or Deposit Available {formatToken(snap.userWalletUsdc, 6, 2)} USDC Now
                      </button>
                    )}
                  </div>
                ) : (
                  <button
                    type="button"
                    disabled={parsedUsdcRaw === 0n || busyAction !== null}
                    onClick={() => void onDepositUsdc(parsedUsdcRaw)}
                    className="flex w-full items-center justify-center gap-2 rounded-xl bg-[#0052FF] py-3 text-sm font-bold text-white shadow-lg shadow-cobalt-600/20 transition hover:bg-[#003ECC] disabled:cursor-not-allowed disabled:opacity-50"
                  >
                    <Sparkles className="h-4 w-4" />
                    {busyAction
                      ? busyAction
                      : railMode === "usd"
                      ? `Step 2: 1-Tap Deposit $${Number(usdcInput || 0).toLocaleString()} → Mint ${shareTicker}`
                      : `Deposit USDC → Mint ${shareTicker}`}
                  </button>
                )}
              </div>
            ) : (
              <div className="mt-4 space-y-4">
                <div>
                  <div className="flex items-center justify-between text-xs text-slate-500">
                    <span className="font-medium">Withdraw Percentage</span>
                    <span className="font-mono text-[11px]">
                      Position:{" "}
                      <strong className="text-cobalt-700">
                        {formatUsd(snap.userValueUsdcX18)}
                      </strong>{" "}
                      ({formatToken(snap.userMetaShares, 18, 3)} sh)
                    </span>
                  </div>

                  <div className="mt-2 grid grid-cols-4 gap-1.5">
                    {[25, 50, 75, 100].map((pct) => (
                      <button
                        key={pct}
                        type="button"
                        onClick={() => {
                          setCustomSharesInput("");
                          setWithdrawPct(pct);
                        }}
                        className={`rounded-lg border py-2 text-xs font-bold transition ${
                          !customSharesInput && withdrawPct === pct
                            ? "border-[#0052FF] bg-cobalt-50 text-cobalt-800"
                            : "border-slate-200 bg-white text-slate-600 hover:border-slate-300"
                        }`}
                      >
                        {pct === 100 ? "100% MAX" : `${pct}%`}
                      </button>
                    ))}
                  </div>

                  <input
                    type="text"
                    value={customSharesInput}
                    onChange={(e) => setCustomSharesInput(e.target.value)}
                    placeholder={`Optional exact ${shareTicker} share amount…`}
                    className="mt-2 w-full rounded-xl border border-slate-300 bg-white px-3 py-2 font-mono text-xs text-slate-900 outline-none focus:border-[#0052FF]"
                  />
                </div>

                <div className="space-y-1.5 rounded-xl border border-slate-200/90 bg-white p-3.5 text-xs">
                  <div className="flex items-center justify-between text-slate-500">
                    <span>Est. Pure USDC Received</span>
                    <span className="font-mono text-sm font-extrabold text-teal-700 tabular-nums">
                      ~{formatUsd(estUsdcOutX18)} USDC
                    </span>
                  </div>
                  <div className="flex items-center justify-between text-slate-500">
                    <span>Approval Needed?</span>
                    <span className="font-bold text-cobalt-700">
                      Zero Approve (1-Click Direct Burn)
                    </span>
                  </div>
                  <div className="flex items-center justify-between text-slate-500">
                    <span>Accrued $AERO Share</span>
                    <span className="font-medium text-slate-700">
                      Auto-swept into USDC payout
                    </span>
                  </div>
                </div>

                {userVestingProfitUsd >= 0.05 &&
                  selectedWithdrawShares >= snap.userMetaShares &&
                  snap.userMetaShares > 0n && (
                    <div className="rounded-xl border border-amber-300 bg-amber-50 p-2.5 text-[11px] leading-relaxed text-amber-900">
                      <strong>6h Profit Vest Active:</strong> ~${userVestingProfitUsd.toFixed(2)} of
                      freshly compounded $AERO profit is still linearly unlocking. Exiting 100% right
                      now forfeits the unvested portion; wait up to 6h (or leave a tiny share balance)
                      to collect it in full.
                    </div>
                  )}

                {snap.pendingAero >= 10n ** 18n &&
                  selectedWithdrawShares > 0n &&
                  selectedWithdrawShares < snap.userMetaShares && (
                    <div className="rounded-xl border border-cobalt-200 bg-cobalt-50 p-2.5 text-[11px] leading-relaxed text-cobalt-900">
                      <strong>Tip:</strong> For best $AERO payout on a full exit, withdraw in a single
                      transaction rather than splitting across back-to-back withdrawals.
                    </div>
                  )}

                <button
                  type="button"
                  disabled={
                    !isConnected || selectedWithdrawShares === 0n || busyAction !== null
                  }
                  onClick={async () => {
                    const ok = await onWithdrawUsdc(selectedWithdrawShares);
                    if (ok !== false && railMode === "usd" && onOpenFiatModal) {
                      const estUsd = Number(formatEther(estUsdcOutX18));
                      onOpenFiatModal({
                        tab: "cashout",
                        asset: "USDC",
                        cryptoAmount: Number.isFinite(estUsd) && estUsd > 0 ? estUsd.toFixed(2) : ""
                      });
                    }
                  }}
                  className="flex w-full items-center justify-center gap-2 rounded-xl bg-teal-700 py-3 text-sm font-bold text-white shadow-lg shadow-teal-700/20 transition hover:bg-teal-800 disabled:cursor-not-allowed disabled:opacity-50"
                >
                  {railMode === "usd" ? (
                    <Building2 className="h-4 w-4" />
                  ) : (
                    <ArrowRight className="h-4 w-4" />
                  )}
                  {!isConnected
                    ? "Sign In / Connect Wallet to Withdraw"
                    : busyAction
                    ? busyAction
                    : railMode === "usd"
                    ? `Withdraw ${formatUsd(estUsdcOutX18)} → Cash Out to Bank (USD)`
                    : "Withdraw Pure USDC (1 Transaction)"}
                </button>

                {railMode === "usd" && onOpenFiatModal && snap.userWalletUsdc > 0n && (
                  <button
                    type="button"
                    onClick={() =>
                      onOpenFiatModal({
                        tab: "cashout",
                        asset: "USDC",
                        cryptoAmount: Number(formatUnits(snap.userWalletUsdc, 6)).toFixed(2)
                      })
                    }
                    className="flex w-full items-center justify-center gap-1.5 rounded-xl border border-teal-300 bg-teal-50/70 py-2 text-xs font-extrabold text-teal-800 hover:bg-teal-100"
                  >
                    <Building2 className="h-3.5 w-3.5" />
                    Already Withdrew? Cash Out {formatToken(snap.userWalletUsdc, 6, 2)} Wallet USDC →
                  </button>
                )}

                {/* Emergency Raw Exit Toggle */}
                <div className="pt-1 text-right">
                  <button
                    type="button"
                    onClick={() => setShowEmergency((v) => !v)}
                    className="text-[11px] font-medium text-slate-500 underline hover:text-slate-800"
                  >
                    {showEmergency
                      ? "Hide Emergency Raw Exit"
                      : "Advanced: Emergency Raw Underlying Exit"}
                  </button>
                  {showEmergency && (
                    <div className="mt-2 rounded-xl border border-amber-300 bg-amber-50 p-3 text-left text-[11px] text-amber-950">
                      <p className="mb-2">
                        Bypasses all swap pools &amp; Chainlink/TWAP checks, redeeming your
                        shares directly for raw{" "}
                        <strong>
                          {activeMeta.shortLabel} ({activeMeta.feeTierLabel})
                        </strong>{" "}
                        tokens.
                      </p>
                      <button
                        type="button"
                        disabled={
                          !isConnected ||
                          selectedWithdrawShares === 0n ||
                          busyAction !== null
                        }
                        onClick={() => onEmergencyWithdraw(selectedWithdrawShares)}
                        className="inline-flex items-center gap-1.5 rounded-lg border border-amber-400 bg-amber-200/70 px-3 py-1.5 font-bold text-amber-950 hover:bg-amber-300/70 disabled:opacity-50"
                      >
                        <ShieldAlert className="h-3.5 w-3.5" />
                        Redeem Raw Underlying Tokens
                      </button>
                    </div>
                  )}
                </div>
              </div>
            )}
          </div>

          {/* Bottom Guarantees */}
          <div className="mt-4 space-y-1.5 border-t border-slate-200/80 pt-3 text-[11px] text-slate-600">
            <div className="flex items-center gap-1.5">
              <CheckCircle2 className="h-3.5 w-3.5 text-teal-600" />
              <span>
                Oracle-free share minting &amp; 6h anti-sandwich linear profit vest
              </span>
            </div>
            <div className="flex items-center gap-1.5">
              <LockOpen className="h-3.5 w-3.5 text-[#0052FF]" />
              <span>
                Unconditional Emergency Raw Exit — zero lockups, zero admin keys, 0% fees
              </span>
            </div>
          </div>
        </div>
      </div>

      {/* Collapsible On-Chain Meta-Vault Rotation & Deposit Ledger */}
      <div className="border-t border-slate-200/80 bg-slate-50/70 px-5 py-3">
        <button
          type="button"
          onClick={() => setShowLedger((v) => !v)}
          className="flex w-full items-center justify-between text-xs font-bold text-slate-700 hover:text-slate-950"
        >
          <span className="inline-flex items-center gap-2">
            <Activity className="h-3.5 w-3.5 text-[#0052FF]" />
            Auto-Pilot On-Chain Pool Rotation &amp; USDC Ledger (
            {history ? history.activities.length : 0} events)
          </span>
          {showLedger ? (
            <ChevronUp className="h-4 w-4 text-slate-500" />
          ) : (
            <ChevronDown className="h-4 w-4 text-slate-500" />
          )}
        </button>

        {showLedger && (
          <div className="mt-3 max-h-60 space-y-1.5 overflow-y-auto pb-2 text-xs">
            {!history || history.activities.length === 0 ? (
              <div className="py-3 text-center text-slate-500">
                No Meta-Vault events found in scanned block range yet.
              </div>
            ) : (
              history.activities.slice(0, 25).map((ev) => {
                const age = formatRelativeBlockAge(ev.blockNumber, latestBlock);
                return (
                  <div
                    key={ev.id}
                    className="flex flex-wrap items-center justify-between gap-2 rounded-xl border border-slate-200/80 bg-white px-3 py-2"
                  >
                    <div className="flex flex-wrap items-center gap-2">
                      {ev.kind === "meta_rotate" && (
                        <>
                          <span className="rounded bg-amber-100 px-2 py-0.5 font-mono text-[10px] font-bold text-amber-800">
                            ROTATED
                          </span>
                          <span className="text-slate-700">
                            {candidateMetaList[ev.fromIndex ?? 0]?.shortLabel}{" "}
                            {candidateMetaList[ev.fromIndex ?? 0]?.feeTierLabel} (
                            {isNetLvr
                              ? formatSignedApr(ev.fromAprBps ?? 0n)
                              : formatApr(ev.fromAprBps ?? 0n)}
                            ) →{" "}
                            <strong className="text-cobalt-700">
                              {candidateMetaList[ev.toIndex ?? 0]?.shortLabel}{" "}
                              {candidateMetaList[ev.toIndex ?? 0]?.feeTierLabel} (
                              {isNetLvr
                                ? formatSignedApr(ev.toAprBps ?? 0n)
                                : formatApr(ev.toAprBps ?? 0n)}
                              )
                            </strong>
                          </span>
                        </>
                      )}
                      {ev.kind === "meta_deposit" && (
                        <>
                          <span className="rounded bg-teal-100 px-2 py-0.5 font-mono text-[10px] font-bold text-teal-800">
                            USDC IN
                          </span>
                          <span className="text-slate-700">
                            +{formatToken(ev.usdcAmount ?? 0n, 6, 2)} USDC →{" "}
                            {candidateMetaList[ev.activeIdx ?? 0]?.shortLabel}{" "}
                            {candidateMetaList[ev.activeIdx ?? 0]?.feeTierLabel}
                          </span>
                        </>
                      )}
                      {ev.kind === "meta_withdraw" && (
                        <>
                          <span
                            className={`rounded px-2 py-0.5 font-mono text-[10px] font-bold ${
                              ev.isEmergency
                                ? "bg-amber-100 text-amber-800"
                                : "bg-cobalt-100 text-cobalt-800"
                            }`}
                          >
                            {ev.isEmergency ? "RAW EXIT" : "USDC OUT"}
                          </span>
                          <span className="text-slate-700">
                            {ev.isEmergency
                              ? `~$${estimateMetaWithdrawUsdc(
                                  ev,
                                  snap.sharePriceUsdcX18
                                ).toLocaleString(undefined, {
                                  minimumFractionDigits: 2,
                                  maximumFractionDigits: 2
                                })} raw LP withdrawn`
                              : `${formatToken(ev.usdcAmount ?? 0n, 6, 2)} USDC withdrawn`}
                          </span>
                        </>
                      )}
                      {ev.kind === "meta_compound" && (
                        <>
                          <span className="rounded bg-sky-100 px-2 py-0.5 font-mono text-[10px] font-bold text-sky-800">
                            COMPOUND
                          </span>
                          <span className="text-slate-700">
                            Compounded {formatToken(ev.aeroAmount ?? 0n, 18, 4)} $AERO
                          </span>
                        </>
                      )}
                    </div>

                    <div className="flex items-center gap-3 text-[11px] text-slate-500">
                      <span>{age}</span>
                      <a
                        href={`https://basescan.org/tx/${ev.txHash}`}
                        target="_blank"
                        rel="noopener noreferrer"
                        className="font-mono font-medium text-cobalt-600 hover:underline"
                      >
                        {ev.txHash.slice(0, 10)}…
                      </a>
                    </div>
                  </div>
                );
              })
            )}
          </div>
        )}
      </div>
    </section>
  );
};
