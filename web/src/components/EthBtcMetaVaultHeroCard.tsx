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
import { type ProtocolRelease, USDC_BASE, WETH_BASE } from "../config/network";
import type { RampAsset } from "../utils/coinbaseRamp";
import type { SmartWalletCapabilities } from "../utils/smartWalletBatch";
import type { FiatRampTab } from "./FiatRampModal";
import {
  type VaultSummaryData,
  formatApr,
  formatRelativeBlockAge,
  formatToken,
  formatUsd,
  shortAddr
} from "../utils/format";
import {
  V3_ETHBTC_CANDIDATE_META,
  V4_ETHBTC_CANDIDATE_META,
  type EthBtcSnapshotData,
  type MetaVaultHistorySummary
} from "../utils/metaVaultHistory";

function formatSignedApr(bps: bigint): string {
  const n = Number(bps) / 100;
  if (!Number.isFinite(n)) return "0.0%";
  const sign = n > 0 ? "+" : "";
  return `${sign}${n.toFixed(1)}%`;
}

interface EthBtcMetaVaultHeroCardProps {
  protocolRelease?: ProtocolRelease;
  metaVaultAddress: Address;
  snap: EthBtcSnapshotData | null;
  candidateVaults?: VaultSummaryData[];
  history: MetaVaultHistorySummary | null;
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
  onDepositWeth: (wethRaw: bigint) => Promise<boolean> | void;
  onDepositUsdc: (usdcRaw: bigint) => Promise<boolean> | void;
  onWithdrawWeth: (metaShares: bigint) => Promise<boolean> | void;
  onWithdrawUsdc: (metaShares: bigint) => Promise<boolean> | void;
  onEmergencyWithdraw: (metaShares: bigint) => void;
  onRotate: (targetIndex: number) => void;
  onCompoundAero: () => void;
  onPokeVolatility: () => void;
  onOpenUnderlyingVault: (coreVault: Address) => void;
}

export const EthBtcMetaVaultHeroCard: React.FC<EthBtcMetaVaultHeroCardProps> = ({
  protocolRelease = "v4",
  metaVaultAddress,
  snap,
  candidateVaults,
  history,
  latestBlock,
  hasActivePositionView,
  isConnected,
  busyAction,
  smartWalletCaps,
  onOpenConnectMenu,
  onQuickPasskeyConnect,
  onOpenFiatModal,
  onDepositWeth,
  onDepositUsdc,
  onWithdrawWeth,
  onWithdrawUsdc,
  onEmergencyWithdraw,
  onRotate,
  onCompoundAero,
  onPokeVolatility,
  onOpenUnderlyingVault
}) => {
  const [tab, setTab] = useState<"deposit" | "withdraw">("deposit");
  const [railMode, setRailMode] = useState<"crypto" | "usd">("crypto");
  const [assetMode, setAssetMode] = useState<"WETH" | "USDC">("WETH");
  const [amountInput, setAmountInput] = useState<string>("");
  const [withdrawPct, setWithdrawPct] = useState<number>(100);
  const [customSharesInput, setCustomSharesInput] = useState<string>("");
  const [showLedger, setShowLedger] = useState<boolean>(false);
  const [showEmergency, setShowEmergency] = useState<boolean>(false);
  const effectiveAssetMode: "WETH" | "USDC" = railMode === "usd" ? "USDC" : assetMode;

  const candidateByCore = useMemo(
    () => new Map((candidateVaults ?? []).map((v) => [v.coreVault.toLowerCase(), v])),
    [candidateVaults]
  );

  const liveAeroPriceUsd = useMemo(() => {
    for (const v of candidateVaults ?? []) {
      if (v.aeroPriceUsdX18 > 0n) return Number(formatEther(v.aeroPriceUsdX18));
    }
    return 0.45;
  }, [candidateVaults]);

  const maxGrossApr = useMemo(() => {
    if (!snap) return 10_000n;
    let m = 100n;
    for (const bps of snap.candidateVaultsAprBps) {
      if (bps > m) m = bps;
    }
    return m;
  }, [snap]);

  const isV4 = protocolRelease === "v4";
  const shareTicker = isV4 ? "zlpETHBTC" : "fvMETA-ETHBTC";
  const candidateMetaList = isV4 ? V4_ETHBTC_CANDIDATE_META : V3_ETHBTC_CANDIDATE_META;

  if (!snap) {
    return (
      <section className="mt-6 rounded-3xl border border-slate-200/90 bg-white p-6 shadow-card">
        <div className="flex items-center gap-3 text-sm font-semibold text-teal-800">
          <RefreshCw className="h-4 w-4 animate-spin text-teal-600" />
          Loading {isV4 ? "zlpETHBTC Dynamic Vault (CL1/CL10 ±1% + Idle 50/50 Bunker)" : "Dynamic ETH/BTC Meta-Vault"}…
        </div>
      </section>
    );
  }

  const activeMeta = candidateMetaList[snap.activeIndex] ?? candidateMetaList[0];
  const recMeta =
    candidateMetaList[snap.recommendedTargetIndex] ?? candidateMetaList[0];
  const recCoreAddr = snap.candidateCoreVaults[snap.recommendedTargetIndex]?.toLowerCase() ?? "";
  const recInRange =
    recCoreAddr === zeroAddress.toLowerCase()
      ? true
      : candidateByCore.get(recCoreAddr)?.inRange ?? true;
  const sigPct = Math.round(Math.sqrt(Number(snap.ethBtcEwmaVarBps) / 10_000) * 100);
  const fastSigPct =
    snap.ethBtcFastVarBps !== undefined
      ? Math.round(Math.sqrt(Number(snap.ethBtcFastVarBps) / 10_000) * 100)
      : sigPct;
  const inBunker = isV4 && snap.activeIndex === 2;

  const sharePriceUsdNum = Number(formatEther(snap.sharePriceUsdX18));
  const sharePriceLabel = Number.isFinite(sharePriceUsdNum)
    ? `$${sharePriceUsdNum.toFixed(4)}`
    : "$1.0000";

  const userVestingProfitX18 =
    hasActivePositionView &&
    snap.unlockedCoreShares > 0n &&
    snap.lockedProfitCoreShares > 0n
      ? (snap.userValueUsdX18 * snap.lockedProfitCoreShares) / snap.unlockedCoreShares
      : 0n;
  const userVestingProfitUsd = Number(formatEther(userVestingProfitX18));

  const parsedRaw = (() => {
    try {
      if (!amountInput || Number(amountInput) <= 0) return 0n;
      return effectiveAssetMode === "WETH" ? parseEther(amountInput) : parseUnits(amountInput, 6);
    } catch {
      return 0n;
    }
  })();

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

  const estOutUsdX18 =
    snap.totalSupply > 0n ? (snap.tvlUsdX18 * selectedWithdrawShares) / snap.totalSupply : 0n;
  const estOutWethX18 =
    snap.totalSupply > 0n ? (snap.tvlWethX18 * selectedWithdrawShares) / snap.totalSupply : 0n;

  const setDepositPct = (pct: number) => {
    const bal = assetMode === "WETH" ? snap.userWalletWeth : snap.userWalletUsdc;
    if (bal === 0n) return;
    const amt = (bal * BigInt(pct)) / 100n;
    setAmountInput(assetMode === "WETH" ? formatEther(amt) : formatUnits(amt, 6));
  };

  const secSinceRotation =
    snap.lastRotationAt > 0 ? Math.max(0, Math.floor(Date.now() / 1000) - snap.lastRotationAt) : 0;
  const lastRotLabel =
    secSinceRotation < 60
      ? `${secSinceRotation}s ago`
      : secSinceRotation < 3600
      ? `${Math.floor(secSinceRotation / 60)}m ago`
      : `${Math.floor(secSinceRotation / 3600)}h ${Math.floor((secSinceRotation % 3600) / 60)}m ago`;

  return (
    <section
      id="zlp-ethbtc-vault"
      className="mt-6 overflow-hidden rounded-3xl border border-slate-200/90 bg-white shadow-card scroll-mt-20"
    >
      {/* Top Emerald-Indigo Telemetry Strip */}
      <div className="flex flex-wrap items-center justify-between gap-2 bg-gradient-to-r from-[#06282E] via-[#0A3742] to-[#0B224F] px-5 py-3 text-xs text-white">
        <div className="flex flex-wrap items-center gap-2.5">
          <span className="inline-flex items-center gap-1.5 rounded-full border border-teal-400/40 bg-teal-400/15 px-2.5 py-0.5 font-bold text-teal-100">
            <Radar className="h-3.5 w-3.5 text-amber-300" />
            {isV4
              ? "v4 zlpETHBTC · DUAL-SPEED EWMA (12h/24h) + IDLE 50/50 SPOT BUNKER"
              : "v3 LEGACY ETH/BTC · 4-SLOT TIGHT ↔ WIDE BUNKER"}
          </span>
          <span className="text-slate-200">
            <strong className="text-white">100% WETH/cbBTC Exposure</strong> ·{" "}
            {isV4
              ? "Zero-swap single-sided ±1.0% CL1/CL10 + automatic 50/50 Spot Bunker"
              : "Zero-swap CL1 ↔ CL10 twin hops + 1-hop AERO→WETH compounding"}
          </span>
        </div>
        <a
          href={`https://basescan.org/address/${metaVaultAddress}`}
          target="_blank"
          rel="noopener noreferrer"
          className="inline-flex items-center gap-1 font-mono text-[11px] text-teal-200 hover:text-white"
        >
          {shareTicker} ({shortAddr(metaVaultAddress)}) <ExternalLink className="h-3 w-3" />
        </a>
      </div>

      {/* Main 2-Column Layout */}
      <div className="grid gap-6 p-5 lg:grid-cols-12 lg:p-6">
        {/* LEFT 7 COLS: Telemetry + 4-Slot Radar */}
        <div className="space-y-5 lg:col-span-7">
          <div>
            <div className="flex flex-wrap items-center gap-2.5">
              {isV4 && (
                <img
                  src="./zlp-token-ethbtc.svg"
                  alt="zlpETHBTC"
                  className="h-9 w-9 shrink-0 rounded-full shadow-sm"
                />
              )}
              <h2 className="text-xl font-extrabold tracking-tight text-slate-950 sm:text-2xl">
                {isV4 ? "ZLP Dynamic ETH/BTC Vault" : "Dynamic ETH/BTC Meta-Vault"}
              </h2>
              <span className="rounded-lg border border-teal-300 bg-teal-50 px-2 py-0.5 font-mono text-[11px] font-bold text-teal-800">
                {shareTicker}
              </span>
              <span className="rounded-lg border border-amber-300 bg-amber-50 px-2 py-0.5 text-[11px] font-bold text-amber-800">
                0% FEE
              </span>
            </div>
            <p className="mt-1.5 text-xs leading-relaxed text-slate-600">
              Pure <strong className="text-slate-900">WETH / cbBTC</strong> LP vault minimizing
              impermanent loss (~27% pair vol vs ~58% ETH/USD) while auto-rotating across{" "}
              {isV4 ? (
                <>
                  <strong className="text-slate-900">CL1 &amp; CL10 Single-Sided (±1.0%)</strong> and{" "}
                  <strong className="text-slate-900">Built-In 50/50 Spot Idle Bunker (0% LVR)</strong> via on-chain{" "}
                  <code className="rounded bg-slate-100 px-1 py-0.5 font-mono text-[11px] text-teal-800">
                    Dual-Speed EWMA (12h/24h)
                  </code>
                </>
              ) : (
                <>
                  <strong className="text-slate-900">CL1 &amp; CL10 Tight (±1.5%)</strong> and{" "}
                  <strong className="text-slate-900">Wide Volatility Bunkers (±25%)</strong> via on-chain{" "}
                  <code className="rounded bg-slate-100 px-1 py-0.5 font-mono text-[11px] text-teal-800">
                    EWMA48
                  </code>
                </>
              )}{" "}
              Net-of-LVR scoring. Enter/exit in 1 click with{" "}
              <strong className="text-slate-900">WETH</strong> (zero USDC hop) or{" "}
              <strong className="text-slate-900">USDC</strong>.
            </p>
          </div>

          {/* 4 Metric Tiles */}
          <div className="grid grid-cols-2 gap-3 sm:grid-cols-4">
            <div className="rounded-2xl border border-teal-200/80 bg-teal-50/50 p-3.5">
              <div className="text-[10px] font-bold uppercase tracking-wider text-teal-800">
                Active Net-of-LVR
              </div>
              <div
                className={`mt-1 text-2xl font-extrabold tabular-nums ${
                  snap.currentNetAprBps < 0n ? "text-amber-700" : "text-teal-700"
                }`}
              >
                {formatSignedApr(snap.currentNetAprBps)}
              </div>
              <div className="mt-1 flex items-center gap-1 text-[11px] font-semibold text-slate-700">
                <Zap className="h-3 w-3 text-amber-500" />
                {activeMeta.feeTierLabel}
              </div>
              <div className="mt-0.5 font-mono text-[10px] text-slate-500 tabular-nums">
                Gross {formatApr(snap.currentLiveAprBps)}
              </div>
            </div>

            <div className="rounded-2xl border border-slate-200/90 bg-slate-50/75 p-3.5">
              <div className="text-[10px] font-bold uppercase tracking-wider text-slate-500">
                Meta TVL &amp; NAV
              </div>
              <div className="mt-1 text-xl font-extrabold text-slate-950 tabular-nums">
                {formatUsd(snap.tvlUsdX18)}
              </div>
              <div className="mt-1 font-mono text-[11px] text-slate-500 tabular-nums">
                {formatToken(snap.tvlWethX18, 18, 4)} WETH ·{" "}
                <span className="font-bold text-teal-700">{sharePriceLabel}</span>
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
              <div className="mt-1 text-[11px] font-semibold text-teal-700 tabular-nums">
                +{formatToken(snap.cumulativeAeroCompounded, 18, 3)} $AERO
              </div>
            </div>

            <div className="rounded-2xl border border-slate-200/90 bg-slate-50/75 p-3.5">
              <div className="text-[10px] font-bold uppercase tracking-wider text-slate-500">
                Your Position
              </div>
              <div className="mt-1 text-xl font-extrabold text-slate-950 tabular-nums">
                {hasActivePositionView ? formatUsd(snap.userValueUsdX18) : "$0.00"}
              </div>
              <div className="mt-1 font-mono text-[11px] text-slate-500 tabular-nums">
                {hasActivePositionView
                  ? `${formatToken(snap.userValueWethX18, 18, 4)} WETH`
                  : "WETH/cbBTC LP"}
              </div>
              {userVestingProfitUsd >= 0.01 && (
                <div className="mt-0.5 font-mono text-[10px] font-semibold text-teal-700 tabular-nums">
                  incl. ${userVestingProfitUsd.toFixed(2)} vesting (6h)
                </div>
              )}
            </div>
          </div>

          {/* 4-Slot Net-of-LVR Radar */}
          <div className="rounded-2xl border border-slate-200/90 bg-slate-50/70 p-4">
            <div className="mb-3 flex flex-wrap items-center justify-between gap-2">
              <div className="flex flex-wrap items-center gap-2">
                <Flame className="h-4 w-4 text-amber-500" />
                <span className="text-xs font-extrabold uppercase tracking-wider text-slate-800">
                  {isV4
                    ? "Live v4 Regime Radar · 2 Tight Pools + Idle Bunker"
                    : "Live Net-of-LVR Radar · 4-Slot Regime Leaderboard"}
                </span>
                <span className="rounded-md border border-teal-200 bg-teal-50 px-1.5 py-0.5 font-mono text-[10px] font-semibold text-teal-800">
                  {isV4 ? `Dual σ (12h/24h): ${fastSigPct}% / ${sigPct}%` : `EWMA48 σ: ${sigPct}%`}
                </span>
              </div>
              <span className="text-[11px] text-slate-500">
                Last hop: <strong className="text-slate-800">{lastRotLabel}</strong> ·{" "}
                <span className="font-medium text-teal-700">{snap.rotationReason}</span>
              </span>
            </div>

            <div className="space-y-2">
              {candidateMetaList.map((cand) => {
                const grossBps = snap.candidateVaultsAprBps[cand.index] ?? 0n;
                const lvrBps = snap.candidateVaultsLvrBps[cand.index] ?? 0n;
                const netBps = snap.candidateVaultsNetAprBps[cand.index] ?? 0n;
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
                  Math.min(100, Number((grossBps * 100n) / maxGrossApr))
                );

                return (
                  <div
                    key={cand.index}
                    className={`rounded-xl border p-2.5 transition ${
                      isActive
                        ? "border-teal-400 bg-teal-50/75 shadow-sm"
                        : isRecommended && candInRange
                        ? "border-amber-300 bg-amber-50/80"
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
                            className="inline-flex items-center gap-1 font-bold text-slate-900 hover:text-teal-700"
                          >
                            <span>{cand.shortLabel}</span>
                            <span className="rounded bg-slate-100 px-1.5 py-0.5 font-mono text-[10px] font-bold text-teal-800">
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
                          <span className="inline-flex items-center gap-1 rounded-full bg-teal-700 px-2 py-0.5 text-[10px] font-bold text-white">
                            <span className="h-1.5 w-1.5 animate-pulse rounded-full bg-amber-300" />
                            100% DEPLOYED
                          </span>
                        )}
                        {isRecommended && candInRange && (
                          <span className="rounded-full bg-amber-500/20 px-2 py-0.5 text-[10px] font-bold text-amber-800">
                            ROTATION READY
                          </span>
                        )}
                        {!isBunkerSlot && (
                          <span className="hidden font-mono text-[10px] text-slate-400 tabular-nums sm:inline">
                            ({formatApr(grossBps)} − {formatApr(lvrBps)} LVR)
                          </span>
                        )}
                        <span
                          className={`min-w-[68px] text-right font-mono text-sm font-extrabold tabular-nums ${
                            netBps < 0n ? "text-amber-700" : "text-teal-700"
                          }`}
                        >
                          {formatSignedApr(netBps)}
                        </span>
                      </div>
                    </div>

                    <div className="mt-1.5 h-1.5 w-full overflow-hidden rounded-full bg-slate-200/80">
                      <div
                        style={{ width: `${barPct}%` }}
                        className={`h-full rounded-full ${
                          isActive
                            ? "bg-gradient-to-r from-teal-600 to-[#0052FF]"
                            : isRecommended
                            ? "bg-gradient-to-r from-amber-500 to-teal-500"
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
                  Pending 1-Hop Compound:{" "}
                  <strong className="text-slate-900">
                    {formatToken(snap.pendingAero, 18, 4)} $AERO
                  </strong>
                  {snap.tvlUsdX18 > 0n && (
                    <span className="text-slate-400">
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
              </div>

              <div className="flex items-center gap-2">
                {snap.canRotateNow && (
                  <button
                    type="button"
                    disabled={!isConnected || busyAction !== null || !recInRange}
                    onClick={() => onRotate(snap.recommendedTargetIndex)}
                    className="inline-flex items-center gap-1 rounded-lg border border-amber-300 bg-amber-50 px-2.5 py-1 text-[11px] font-bold text-amber-900 hover:bg-amber-100 disabled:opacity-50"
                  >
                    <RefreshCw className="h-3 w-3" />
                    Rotate to {recMeta.feeTierLabel}
                  </button>
                )}
                <button
                  type="button"
                  disabled={!isConnected || busyAction !== null}
                  onClick={onPokeVolatility}
                  className="inline-flex items-center gap-1 rounded-lg border border-slate-200 bg-white px-2.5 py-1 text-[11px] font-bold text-slate-700 hover:border-teal-400 hover:text-teal-700 disabled:opacity-50"
                >
                  <Activity className="h-3 w-3" />
                  Poke Vol
                </button>
                {!inBunker && snap.pendingAero >= 10n ** 15n && (
                  <button
                    type="button"
                    disabled={!isConnected || busyAction !== null}
                    onClick={onCompoundAero}
                    className="inline-flex items-center gap-1 rounded-lg border border-teal-200 bg-teal-50 px-2.5 py-1 text-[11px] font-bold text-teal-800 hover:bg-teal-100 disabled:opacity-50"
                  >
                    <TrendingUp className="h-3 w-3" />
                    Compound $AERO
                  </button>
                )}
              </div>
            </div>
          </div>
        </div>

        {/* RIGHT 5 COLS: 1-Click WETH or USDC Deposit & Withdraw */}
        <div className="flex flex-col justify-between rounded-2xl border border-slate-200/90 bg-slate-50/75 p-5 lg:col-span-5">
          <div>
            {/* Deposit / Withdraw Switcher */}
            <div className="grid grid-cols-2 gap-1.5 rounded-xl border border-slate-200 bg-slate-100 p-1">
              <button
                type="button"
                onClick={() => setTab("deposit")}
                className={`rounded-lg py-2 text-xs font-bold transition ${
                  tab === "deposit"
                    ? "bg-teal-700 text-white shadow-sm"
                    : "text-slate-600 hover:text-slate-950"
                }`}
              >
                {railMode === "usd" ? "Deposit USD" : "Deposit WETH / USDC"}
              </button>
              <button
                type="button"
                onClick={() => setTab("withdraw")}
                className={`rounded-lg py-2 text-xs font-bold transition ${
                  tab === "withdraw"
                    ? "bg-teal-700 text-white shadow-sm"
                    : "text-slate-600 hover:text-slate-950"
                }`}
              >
                {railMode === "usd" ? "Withdraw to Bank" : "Withdraw WETH / USDC"}
              </button>
            </div>

            {/* Unified Funding / Payout Rail Switcher */}
            {onOpenFiatModal && (
              <div className="mt-2.5 grid grid-cols-2 gap-1.5">
                <button
                  type="button"
                  onClick={() => setRailMode("crypto")}
                  className={`inline-flex items-center justify-center gap-1.5 rounded-xl border px-2.5 py-1.5 text-[11px] font-bold transition ${
                    railMode === "crypto"
                      ? "border-teal-600 bg-teal-50/75 text-teal-900"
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
                    setAssetMode("USDC");
                    if (!amountInput) setAmountInput("1000");
                  }}
                  className={`inline-flex items-center justify-center gap-1.5 rounded-xl border px-2.5 py-1.5 text-[11px] font-bold transition ${
                    railMode === "usd"
                      ? "border-[#0052FF] bg-cobalt-50/75 text-cobalt-800"
                      : "border-slate-200 bg-white text-slate-600 hover:border-cobalt-300"
                  }`}
                >
                  <Building2 className="h-3.5 w-3.5" />
                  USD (Bank / Card)
                </button>
              </div>
            )}

            {/* Asset Selector: WETH (Zero USDC Hop) vs USDC (shown in Crypto mode) */}
            {railMode === "crypto" && (
              <div className="mt-2.5 grid grid-cols-2 gap-1.5">
                {(["WETH", "USDC"] as const).map((sym) => (
                  <button
                    key={sym}
                    type="button"
                    onClick={() => {
                      setAssetMode(sym);
                      setAmountInput("");
                    }}
                    className={`rounded-xl border px-3 py-1.5 text-xs font-bold transition ${
                      assetMode === sym
                        ? "border-teal-500 bg-teal-50 text-teal-900"
                        : "border-slate-200 bg-white text-slate-600 hover:border-slate-300"
                    }`}
                  >
                    {sym === "WETH" ? "WETH (Direct · No USDC Hop)" : "USDC (1-Click Zap)"}
                  </button>
                ))}
              </div>
            )}

            {tab === "deposit" ? (
              <div className="mt-4 space-y-4">
                {isV4 && inBunker && (
                  <div className="flex items-start gap-2 rounded-xl border border-teal-200 bg-teal-50/70 px-3 py-2 text-[11px] leading-relaxed text-teal-900">
                    <ShieldCheck className="mt-0.5 h-3.5 w-3.5 shrink-0 text-teal-700" />
                    <span>
                      <strong>50/50 Spot Shield Active (0% LVR):</strong> Deposits hold pure 50/50
                      WETH + cbBTC spot (full crypto upside, zero LVR) and auto-deploy into ±1% LP
                      once APR ≥ 1.3× LVR.
                    </span>
                  </div>
                )}
                <div>
                  <div className="flex items-center justify-between text-xs text-slate-500">
                    <span className="font-medium">
                      {railMode === "usd" ? "Amount (USD → ETH+BTC Vault)" : `Amount (${effectiveAssetMode})`}
                    </span>
                    <span className="font-mono text-[11px]">
                      Wallet:{" "}
                      <strong className="text-slate-900">
                        {hasActivePositionView
                          ? effectiveAssetMode === "WETH"
                            ? `${formatToken(snap.userWalletWeth, 18, 4)} WETH`
                            : `${formatToken(snap.userWalletUsdc, 6, 2)} USDC`
                          : "—"}
                      </strong>
                    </span>
                  </div>

                  <div className="mt-1.5 flex items-center rounded-xl border border-slate-300 bg-white px-3.5 py-2.5 shadow-sm focus-within:border-teal-600 focus-within:ring-2 focus-within:ring-teal-600/15">
                    {railMode === "usd" && (
                      <span className="mr-1.5 font-mono text-base font-bold text-slate-400">$</span>
                    )}
                    <input
                      type="number"
                      min="0"
                      step="any"
                      value={amountInput}
                      onChange={(e) => setAmountInput(e.target.value)}
                      placeholder="0.00"
                      className="w-full bg-transparent text-lg font-extrabold text-slate-950 outline-none tabular-nums placeholder:text-slate-300"
                    />
                    <span className="ml-2 rounded-lg border border-teal-200 bg-teal-50 px-2.5 py-1 text-xs font-bold text-teal-800">
                      {railMode === "usd" ? "USD" : effectiveAssetMode}
                    </span>
                  </div>

                  <div className="mt-2 flex items-center gap-1.5">
                    {railMode === "usd"
                      ? (["100", "500", "1000", "5000"] as const).map((preset) => (
                          <button
                            key={preset}
                            type="button"
                            onClick={() => setAmountInput(preset)}
                            className={`flex-1 rounded-lg border py-1 text-[11px] font-bold transition ${
                              amountInput === preset
                                ? "border-teal-600 bg-teal-50 text-teal-900"
                                : "border-slate-200 bg-white text-slate-600 hover:border-teal-500 hover:text-teal-800"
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
                            className="flex-1 rounded-lg border border-slate-200 bg-white py-1 text-[11px] font-bold text-slate-600 transition hover:border-teal-500 hover:text-teal-800"
                          >
                            {pct === 100 ? "MAX" : `${pct}%`}
                          </button>
                        ))}
                  </div>
                </div>

                <div className="space-y-1.5 rounded-xl border border-slate-200/90 bg-white p-3.5 text-xs">
                  <div className="flex items-center justify-between text-slate-500">
                    <span>Immediate Target Allocation</span>
                    <span className="font-bold text-teal-800">
                      100% → ETH/BTC {activeMeta.feeTierLabel}
                    </span>
                  </div>
                  <div className="flex items-center justify-between text-slate-500">
                    <span>Execution Mode</span>
                    <span className="font-medium text-slate-700">
                      {smartWalletCaps?.gaslessActive
                        ? "Gasless 1-Tap Batch (0 ETH needed)"
                        : smartWalletCaps?.supportsBatching
                        ? "1-Tap Batched Approve + Deposit"
                        : "1-Hop $AERO → WETH → LP (6h vest)"}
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
                          className="flex w-full items-center justify-center gap-2 rounded-xl bg-teal-700 py-3 text-sm font-bold text-white shadow-lg shadow-teal-700/20 transition hover:bg-teal-800"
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
                        className="flex w-full items-center justify-center gap-2 rounded-xl bg-teal-700 py-3 text-sm font-bold text-white shadow-lg shadow-teal-700/20 transition hover:bg-teal-800"
                      >
                        <Wallet className="h-4 w-4" />
                        Sign In / Connect Wallet to Deposit
                      </button>
                    )}
                  </div>
                ) : railMode === "usd" &&
                  onOpenFiatModal &&
                  (parsedRaw === 0n || snap.userWalletUsdc < parsedRaw) ? (
                  <div className="space-y-2">
                    <button
                      type="button"
                      disabled={!(Number(amountInput) >= 5)}
                      onClick={() =>
                        onOpenFiatModal({
                          tab: "fund",
                          asset: "USDC",
                          usdAmount: amountInput || "1000"
                        })
                      }
                      className="flex w-full items-center justify-center gap-2 rounded-xl bg-[#0052FF] py-3 text-sm font-bold text-white shadow-lg shadow-cobalt-600/20 transition hover:bg-[#003ECC] disabled:cursor-not-allowed disabled:opacity-50"
                    >
                      <Building2 className="h-4 w-4" />
                      {Number(amountInput) >= 5
                        ? `Step 1: Add $${Number(amountInput).toLocaleString()} USD via Bank / Apple Pay →`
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
                    disabled={parsedRaw === 0n || busyAction !== null}
                    onClick={() =>
                      void (effectiveAssetMode === "WETH"
                        ? onDepositWeth(parsedRaw)
                        : onDepositUsdc(parsedRaw))
                    }
                    className="flex w-full items-center justify-center gap-2 rounded-xl bg-teal-700 py-3 text-sm font-bold text-white shadow-lg shadow-teal-700/20 transition hover:bg-teal-800 disabled:cursor-not-allowed disabled:opacity-50"
                  >
                    <Sparkles className="h-4 w-4" />
                    {busyAction
                      ? busyAction
                      : railMode === "usd"
                      ? `Step 2: 1-Tap Deposit $${Number(amountInput || 0).toLocaleString()} → Mint ${shareTicker}`
                      : `Deposit ${effectiveAssetMode} → Mint ${shareTicker}`}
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
                      <strong className="text-teal-800">{formatUsd(snap.userValueUsdX18)}</strong> (
                      {formatToken(snap.userMetaShares, 18, 3)} sh)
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
                            ? "border-teal-600 bg-teal-50 text-teal-900"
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
                    className="mt-2 w-full rounded-xl border border-slate-300 bg-white px-3 py-2 font-mono text-xs text-slate-900 outline-none focus:border-teal-600"
                  />
                </div>

                <div className="space-y-1.5 rounded-xl border border-slate-200/90 bg-white p-3.5 text-xs">
                  <div className="flex items-center justify-between text-slate-500">
                    <span>Est. {railMode === "usd" ? "USD (via USDC)" : effectiveAssetMode} Received</span>
                    <span className="font-mono text-sm font-extrabold text-teal-700 tabular-nums">
                      {effectiveAssetMode === "WETH"
                        ? `~${formatToken(estOutWethX18, 18, 5)} WETH`
                        : `~${formatUsd(estOutUsdX18)} USDC`}
                    </span>
                  </div>
                  <div className="flex items-center justify-between text-slate-500">
                    <span>Approval Needed?</span>
                    <span className="font-bold text-teal-800">
                      Zero Approve (1-Click Direct Burn)
                    </span>
                  </div>
                </div>

                <button
                  type="button"
                  disabled={!isConnected || selectedWithdrawShares === 0n || busyAction !== null}
                  onClick={async () => {
                    const ok = await (effectiveAssetMode === "WETH"
                      ? onWithdrawWeth(selectedWithdrawShares)
                      : onWithdrawUsdc(selectedWithdrawShares));
                    if (ok !== false && railMode === "usd" && onOpenFiatModal) {
                      const estUsd = Number(formatEther(estOutUsdX18));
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
                    ? `Withdraw ${formatUsd(estOutUsdX18)} → Cash Out to Bank (USD)`
                    : `Withdraw ${effectiveAssetMode} (1 Transaction)`}
                </button>

                {/* Emergency Raw Exit Toggle (WETH + cbBTC) */}
                <div className="pt-1 text-right">
                  <button
                    type="button"
                    onClick={() => setShowEmergency((v) => !v)}
                    className="text-[11px] font-medium text-slate-500 underline hover:text-slate-800"
                  >
                    {showEmergency
                      ? "Hide Emergency Raw Exit"
                      : "Advanced: Emergency Raw WETH + cbBTC Exit"}
                  </button>
                  {showEmergency && (
                    <div className="mt-2 rounded-xl border border-amber-300 bg-amber-50 p-3 text-left text-[11px] text-amber-950">
                      <p className="mb-2">
                        Unstoppable oracle-free, swap-free escape hatch returning raw{" "}
                        <strong>WETH + cbBTC</strong> directly to your wallet.
                      </p>
                      <button
                        type="button"
                        disabled={
                          !isConnected || selectedWithdrawShares === 0n || busyAction !== null
                        }
                        onClick={() => onEmergencyWithdraw(selectedWithdrawShares)}
                        className="inline-flex items-center gap-1.5 rounded-lg border border-amber-400 bg-amber-200/70 px-3 py-1.5 font-bold text-amber-950 hover:bg-amber-300/70 disabled:opacity-50"
                      >
                        <ShieldAlert className="h-3.5 w-3.5" />
                        Redeem Raw WETH + cbBTC
                      </button>
                    </div>
                  )}
                </div>
              </div>
            )}
          </div>

          <div className="mt-4 space-y-1.5 border-t border-slate-200/80 pt-3 text-[11px] text-slate-600">
            <div className="flex items-center gap-1.5">
              <CheckCircle2 className="h-3.5 w-3.5 text-teal-600" />
              <span>Zero-swap CL1 ↔ CL10 twin rotations &amp; 6h profit vesting lock</span>
            </div>
            <div className="flex items-center gap-1.5">
              <LockOpen className="h-3.5 w-3.5 text-[#0052FF]" />
              <span>Unconditional WETH + cbBTC Emergency Exit · 0% fees · immutable</span>
            </div>
          </div>
        </div>
      </div>

      {/* Collapsible On-Chain Ledger */}
      <div className="border-t border-slate-200/80 bg-slate-50/70 px-5 py-3">
        <button
          type="button"
          onClick={() => setShowLedger((v) => !v)}
          className="flex w-full items-center justify-between text-xs font-bold text-slate-700 hover:text-slate-950"
        >
          <span className="inline-flex items-center gap-2">
            <Activity className="h-3.5 w-3.5 text-teal-700" />
            ETH/BTC Meta-Vault On-Chain Rotation &amp; Flow Ledger (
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
                No ETH/BTC Meta-Vault events found in scanned block range yet.
              </div>
            ) : (
              history.activities.slice(0, 25).map((ev) => {
                const age = formatRelativeBlockAge(ev.blockNumber, latestBlock);
                const isWeth = ev.tokenInOrOut?.toLowerCase() === WETH_BASE.toLowerCase();
                const isUsdc = ev.tokenInOrOut?.toLowerCase() === USDC_BASE.toLowerCase();
                const amtStr = isWeth
                  ? `${formatToken(ev.tokenAmount ?? 0n, 18, 4)} WETH`
                  : isUsdc
                  ? `${formatToken(ev.tokenAmount ?? 0n, 6, 2)} USDC`
                  : `${formatToken(ev.metaShares ?? 0n, 18, 4)} sh`;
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
                            {candidateMetaList[ev.fromIndex ?? 0]?.feeTierLabel} (
                            {formatSignedApr(ev.fromAprBps ?? 0n)}) →{" "}
                            <strong className="text-teal-800">
                              {candidateMetaList[ev.toIndex ?? 0]?.feeTierLabel} (
                              {formatSignedApr(ev.toAprBps ?? 0n)})
                            </strong>
                          </span>
                        </>
                      )}
                      {ev.kind === "meta_deposit" && (
                        <>
                          <span className="rounded bg-teal-100 px-2 py-0.5 font-mono text-[10px] font-bold text-teal-800">
                            DEPOSIT
                          </span>
                          <span className="text-slate-700">
                            +{amtStr} →{" "}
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
                            {ev.isEmergency ? "RAW EXIT" : "WITHDRAW"}
                          </span>
                          <span className="text-slate-700">
                            {ev.isEmergency ? "Raw WETH + cbBTC redeemed" : `${amtStr} withdrawn`}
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
                        className="font-mono font-medium text-teal-700 hover:underline"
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
