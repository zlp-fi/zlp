import React, { useEffect, useMemo, useState } from "react";
import { formatUnits, parseEther, parseUnits } from "viem";
import {
  Activity,
  AlertTriangle,
  ArrowDownUp,
  CheckCircle2,
  ExternalLink,
  Info,
  RefreshCw,
  Shield,
  Sparkles,
  Zap
} from "lucide-react";
import { WETH_BASE } from "../config/network";
import {
  type VaultSummaryData,
  estimateInitialSeedMinUsd,
  formatShareMultiplier,
  formatToken,
  formatUsd,
  formatUsdNumber,
  halfWidthToPct,
  shortAddr,
  tokenRawToUsd
} from "../utils/format";

export interface VaultActionHandlers {
  onZapETH: (
    vault: VaultSummaryData,
    ethAmount: bigint,
    autoCompound: boolean
  ) => Promise<void>;
  onZapSingle: (
    vault: VaultSummaryData,
    tokenIn: `0x${string}`,
    amountIn: bigint,
    autoCompound: boolean
  ) => Promise<void>;
  onDepositDual: (
    vault: VaultSummaryData,
    amount0: bigint,
    amount1: bigint,
    autoCompound: boolean
  ) => Promise<void>;
  onWithdraw: (
    vault: VaultSummaryData,
    fromAuto: boolean,
    shares: bigint,
    unwrapETH: boolean
  ) => Promise<void>;
  onToggleAutoCompound: (
    vault: VaultSummaryData,
    enableAuto: boolean,
    shares: bigint
  ) => Promise<void>;
  onSelfKeeperAction: (
    vault: VaultSummaryData,
    action: "rebalance" | "harvest" | "consolidate" | "poke"
  ) => Promise<void>;
}

interface VaultActionPanelProps extends VaultActionHandlers {
  vault: VaultSummaryData;
  initialTab?: "deposit" | "withdraw" | "keeper";
  isConnected: boolean;
  busyAction: string | null;
  compact?: boolean;
}

const ETH_GAS_RESERVE_WEI = 250_000_000_000_000n; // 0.00025 ETH (~$0.55) L2 gas reserve on MAX

function safeParseUnits(val: string, decimals: number): bigint {
  try {
    const trimmed = val.trim();
    if (!trimmed || Number(trimmed) <= 0) return 0n;
    return parseUnits(trimmed, decimals);
  } catch {
    return 0n;
  }
}

function trimTrailingZeros(valStr: string, maxDecimals = 8): string {
  if (!valStr.includes(".")) return valStr;
  const [intPart, fracPart] = valStr.split(".");
  const sliced = fracPart.slice(0, maxDecimals).replace(/0+$/, "");
  return sliced.length > 0 ? `${intPart}.${sliced}` : intPart;
}

export const VaultActionPanel: React.FC<VaultActionPanelProps> = ({
  vault,
  initialTab = "deposit",
  isConnected,
  busyAction,
  compact = false,
  onZapETH,
  onZapSingle,
  onDepositDual,
  onWithdraw,
  onToggleAutoCompound,
  onSelfKeeperAction
}) => {
  const [tab, setTab] = useState<"deposit" | "withdraw" | "keeper">(initialTab);

  useEffect(() => {
    setTab(initialTab);
  }, [initialTab, vault.coreVault]);

  const hasWeth =
    vault.token0.toLowerCase() === WETH_BASE.toLowerCase() ||
    vault.token1.toLowerCase() === WETH_BASE.toLowerCase();

  const [depositMode, setDepositMode] = useState<"zap" | "dual">("zap");
  const [zapAsset, setZapAsset] = useState<"ETH" | "TOKEN0" | "TOKEN1">(
    hasWeth ? "ETH" : "TOKEN0"
  );

  // Reset zapAsset if switching to a vault without WETH (e.g. USDC / cbBTC)
  useEffect(() => {
    if (!hasWeth && zapAsset === "ETH") {
      setZapAsset("TOKEN0");
    } else if (hasWeth && zapAsset !== "ETH" && zapAsset !== "TOKEN0" && zapAsset !== "TOKEN1") {
      setZapAsset("ETH");
    }
  }, [vault.coreVault, hasWeth, zapAsset]);

  const [zapAmountStr, setZapAmountStr] = useState("");
  const [dual0Str, setDual0Str] = useState("");
  const [dual1Str, setDual1Str] = useState("");
  const [autoCompoundOnDeposit, setAutoCompoundOnDeposit] = useState(true);

  const defaultWithdrawFromAuto =
    vault.userAutoShares >= vault.userCoreShares && vault.userAutoShares > 0n;
  const [withdrawFromAuto, setWithdrawFromAuto] = useState(defaultWithdrawFromAuto);
  const [withdrawPct, setWithdrawPct] = useState(100);
  const [unwrapETH, setUnwrapETH] = useState(hasWeth);

  useEffect(() => {
    setWithdrawFromAuto(
      vault.userAutoShares >= vault.userCoreShares && vault.userAutoShares > 0n
    );
    setUnwrapETH(hasWeth);
  }, [vault.coreVault, vault.userAutoShares, vault.userCoreShares, hasWeth]);

  const ethPriceUsdX18 = useMemo(() => {
    if (vault.token0.toLowerCase() === WETH_BASE.toLowerCase()) return vault.price0UsdX18;
    if (vault.token1.toLowerCase() === WETH_BASE.toLowerCase()) return vault.price1UsdX18;
    return 0n;
  }, [vault]);

  const selectedZapBalance = useMemo(() => {
    if (zapAsset === "ETH") {
      return {
        bal: vault.userWalletEth,
        dec: 18,
        sym: "ETH",
        priceUsdX18: ethPriceUsdX18
      };
    }
    if (zapAsset === "TOKEN0") {
      return {
        bal: vault.userWallet0,
        dec: vault.decimals0,
        sym: vault.symbol0,
        priceUsdX18: vault.price0UsdX18
      };
    }
    return {
      bal: vault.userWallet1,
      dec: vault.decimals1,
      sym: vault.symbol1,
      priceUsdX18: vault.price1UsdX18
    };
  }, [zapAsset, vault, ethPriceUsdX18]);

  const applyQuickZapPct = (pct: number) => {
    let usable = selectedZapBalance.bal;
    if (zapAsset === "ETH" && pct === 100) {
      usable = usable > ETH_GAS_RESERVE_WEI ? usable - ETH_GAS_RESERVE_WEI : 0n;
    }
    const rawSlice = (usable * BigInt(pct)) / 100n;
    if (rawSlice === 0n) {
      setZapAmountStr("0");
      return;
    }
    const maxDec = selectedZapBalance.dec <= 6 ? 6 : Math.min(selectedZapBalance.dec, 8);
    setZapAmountStr(
      trimTrailingZeros(formatUnits(rawSlice, selectedZapBalance.dec), maxDec)
    );
  };

  const estimatedDepositUsd = useMemo(() => {
    if (depositMode === "zap") {
      const raw = safeParseUnits(zapAmountStr, selectedZapBalance.dec);
      return tokenRawToUsd(raw, selectedZapBalance.dec, selectedZapBalance.priceUsdX18);
    }
    const raw0 = safeParseUnits(dual0Str, vault.decimals0);
    const raw1 = safeParseUnits(dual1Str, vault.decimals1);
    return (
      tokenRawToUsd(raw0, vault.decimals0, vault.price0UsdX18) +
      tokenRawToUsd(raw1, vault.decimals1, vault.price1UsdX18)
    );
  }, [depositMode, zapAmountStr, selectedZapBalance, dual0Str, dual1Str, vault]);

  const minSeedUsd = useMemo(() => estimateInitialSeedMinUsd(vault), [vault]);
  const belowSeedFloorWarning =
    !vault.isSeeded &&
    estimatedDepositUsd > 0 &&
    estimatedDepositUsd < minSeedUsd * 0.88;

  const withdrawableShares = withdrawFromAuto
    ? vault.userAutoShares
    : vault.userCoreShares;
  const sharesToWithdraw = (withdrawableShares * BigInt(withdrawPct)) / 100n;

  // Estimate exact underlying Token0 + Token1 + USD returned for `sharesToWithdraw`
  const withdrawPreview = useMemo(() => {
    if (sharesToWithdraw === 0n || vault.coreTotalSupply === 0n) {
      return { out0: 0n, out1: 0n, usd: 0 };
    }
    const effectiveCoreBurn = withdrawFromAuto
      ? (sharesToWithdraw *
          (vault.autoSharePriceX18 > 0n ? vault.autoSharePriceX18 : 10n ** 18n)) /
        10n ** 18n
      : sharesToWithdraw;
    const out0 = (vault.total0 * effectiveCoreBurn) / vault.coreTotalSupply;
    const out1 = (vault.total1 * effectiveCoreBurn) / vault.coreTotalSupply;
    const usd =
      tokenRawToUsd(out0, vault.decimals0, vault.price0UsdX18) +
      tokenRawToUsd(out1, vault.decimals1, vault.price1UsdX18);
    return { out0, out1, usd };
  }, [sharesToWithdraw, withdrawFromAuto, vault]);

  const shareMult = formatShareMultiplier(vault.autoSharePriceX18);

  const handleDepositSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!isConnected) return;
    if (depositMode === "zap") {
      const rawAmt = safeParseUnits(zapAmountStr, selectedZapBalance.dec);
      if (rawAmt === 0n) return;
      if (zapAsset === "ETH") {
        await onZapETH(vault, rawAmt, autoCompoundOnDeposit);
      } else if (zapAsset === "TOKEN0") {
        await onZapSingle(vault, vault.token0, rawAmt, autoCompoundOnDeposit);
      } else {
        await onZapSingle(vault, vault.token1, rawAmt, autoCompoundOnDeposit);
      }
      setZapAmountStr("");
    } else {
      const a0 = safeParseUnits(dual0Str, vault.decimals0);
      const a1 = safeParseUnits(dual1Str, vault.decimals1);
      if (a0 === 0n && a1 === 0n) return;
      await onDepositDual(vault, a0, a1, autoCompoundOnDeposit);
      setDual0Str("");
      setDual1Str("");
    }
  };

  return (
    <div>
      {/* Navigation Tabs */}
      <div className="grid grid-cols-3 gap-1 rounded-xl border border-slate-200/90 bg-slate-50 p-1">
        <button
          type="button"
          onClick={() => setTab("deposit")}
          className={`rounded-lg py-2 text-xs font-semibold transition ${
            tab === "deposit"
              ? "bg-[#0052FF] text-white shadow"
              : "text-slate-500 hover:text-slate-800"
          }`}
        >
          Deposit / Zap
        </button>
        <button
          type="button"
          onClick={() => setTab("withdraw")}
          className={`rounded-lg py-2 text-xs font-semibold transition ${
            tab === "withdraw"
              ? "bg-[#0052FF] text-white shadow"
              : "text-slate-500 hover:text-slate-800"
          }`}
        >
          Withdraw
        </button>
        <button
          type="button"
          onClick={() => setTab("keeper")}
          className={`rounded-lg py-2 text-xs font-semibold transition ${
            tab === "keeper"
              ? "bg-[#0052FF] text-white shadow"
              : "text-slate-500 hover:text-slate-800"
          }`}
        >
          Self-Keeper
        </button>
      </div>

      {/* TAB 1: DEPOSIT / ZAP */}
      {tab === "deposit" && (
        <form onSubmit={handleDepositSubmit} className="mt-4 space-y-3.5">
          {!vault.isSeeded && (
            <div className="rounded-xl border border-amber-300 bg-amber-50 p-3 text-xs text-amber-900">
              <div className="flex items-center gap-1.5 font-semibold text-amber-950">
                <Info className="h-3.5 w-3.5 shrink-0 text-amber-600" />
                Unseeded Vault · One-Time First Seed Min ≈ ${minSeedUsd}
              </div>
              <p className="mt-1 leading-relaxed text-amber-900/80">
                To permanently prevent ERC-4626 inflation attacks on{" "}
                <span className="font-mono">
                  {vault.decimals0 < 18 ? vault.symbol0 : vault.symbol1}
                </span>
                , the very first seed locks tiny dead liquidity (<span className="font-mono">INV-01</span>). Once seeded, deposits of{" "}
                <strong>$0.50+</strong> work forever.
              </p>
            </div>
          )}

          <div className="flex items-center justify-between gap-2">
            <div className="inline-flex rounded-lg border border-slate-200 bg-slate-100/90 p-0.5 text-xs">
              <button
                type="button"
                onClick={() => setDepositMode("zap")}
                className={`rounded-md px-3 py-1.5 font-medium transition ${
                  depositMode === "zap"
                    ? "bg-slate-200/80 text-cobalt-700"
                    : "text-slate-500 hover:text-slate-950"
                }`}
              >
                ⚡ Single-Token Zap
              </button>
              <button
                type="button"
                onClick={() => setDepositMode("dual")}
                className={`rounded-md px-3 py-1.5 font-medium transition ${
                  depositMode === "dual"
                    ? "bg-slate-200/80 text-cobalt-700"
                    : "text-slate-500 hover:text-slate-950"
                }`}
              >
                Dual Token
              </button>
            </div>
            <span className="text-[11px] text-slate-500">Zero aggregator fee</span>
          </div>

          {depositMode === "zap" ? (
            <div className="rounded-xl border border-slate-200 bg-slate-50/90 p-3.5">
              <div className="flex items-center justify-between text-xs text-slate-500">
                <span>Input Asset</span>
                <span className="tabular-nums">
                  Bal:{" "}
                  <strong className="text-slate-800">
                    {formatToken(selectedZapBalance.bal, selectedZapBalance.dec, 5)}
                  </strong>{" "}
                  {selectedZapBalance.sym}
                </span>
              </div>

              <div className="mt-2 flex flex-wrap gap-1.5">
                {hasWeth && (
                  <button
                    type="button"
                    onClick={() => {
                      setZapAsset("ETH");
                      setZapAmountStr("");
                    }}
                    className={`rounded-lg border px-2.5 py-1.5 text-xs font-semibold transition ${
                      zapAsset === "ETH"
                        ? "border-[#0052FF] bg-cobalt-50 text-cobalt-800"
                        : "border-slate-200 bg-slate-100 text-slate-500 hover:text-slate-800"
                    }`}
                  >
                    Native ETH
                  </button>
                )}
                <button
                  type="button"
                  onClick={() => {
                    setZapAsset("TOKEN0");
                    setZapAmountStr("");
                  }}
                  className={`rounded-lg border px-2.5 py-1.5 text-xs font-semibold transition ${
                    zapAsset === "TOKEN0"
                      ? "border-[#0052FF] bg-cobalt-50 text-cobalt-800"
                      : "border-slate-200 bg-slate-100 text-slate-500 hover:text-slate-800"
                  }`}
                >
                  {vault.symbol0}
                </button>
                <button
                  type="button"
                  onClick={() => {
                    setZapAsset("TOKEN1");
                    setZapAmountStr("");
                  }}
                  className={`rounded-lg border px-2.5 py-1.5 text-xs font-semibold transition ${
                    zapAsset === "TOKEN1"
                      ? "border-[#0052FF] bg-cobalt-50 text-cobalt-800"
                      : "border-slate-200 bg-slate-100 text-slate-500 hover:text-slate-800"
                  }`}
                >
                  {vault.symbol1}
                </button>
              </div>

              <div className="relative mt-3">
                <input
                  type="number"
                  step="any"
                  min="0"
                  placeholder={`0.00 ${selectedZapBalance.sym}`}
                  value={zapAmountStr}
                  onChange={(e) => setZapAmountStr(e.target.value)}
                  className="w-full rounded-xl border border-slate-300 bg-white py-2.5 pl-3.5 pr-24 text-lg font-semibold text-slate-950 outline-none focus:border-[#0052FF] tabular-nums"
                />
                <span className="pointer-events-none absolute right-3 top-1/2 -translate-y-1/2 text-xs font-medium text-slate-500 tabular-nums">
                  {estimatedDepositUsd > 0
                    ? `≈ ${formatUsdNumber(estimatedDepositUsd)}`
                    : selectedZapBalance.sym}
                </span>
              </div>

              {/* Quick % Balance Buttons */}
              <div className="mt-2.5 flex items-center justify-between gap-1.5">
                {[25, 50, 75, 100].map((pct) => (
                  <button
                    key={pct}
                    type="button"
                    onClick={() => applyQuickZapPct(pct)}
                    className="flex-1 rounded-lg border border-slate-200 bg-slate-50 py-1 text-[11px] font-semibold text-slate-600 transition hover:border-cobalt-200 hover:text-cobalt-800"
                  >
                    {pct === 100 ? "MAX" : `${pct}%`}
                  </button>
                ))}
              </div>
              {zapAsset === "ETH" && (
                <div className="mt-1.5 text-[10px] text-slate-500">
                  MAX automatically reserves 0.00025 ETH (~$0.55) for Base L2 gas.
                </div>
              )}
            </div>
          ) : (
            <div className="space-y-3 rounded-xl border border-slate-200 bg-slate-50/90 p-3.5">
              <div>
                <div className="flex items-center justify-between text-xs text-slate-500">
                  <span>{vault.symbol0} Amount</span>
                  <button
                    type="button"
                    onClick={() =>
                      setDual0Str(
                        trimTrailingZeros(formatUnits(vault.userWallet0, vault.decimals0), 6)
                      )
                    }
                    className="text-[#0052FF] hover:underline tabular-nums"
                  >
                    MAX ({formatToken(vault.userWallet0, vault.decimals0, 4)})
                  </button>
                </div>
                <input
                  type="number"
                  step="any"
                  min="0"
                  placeholder="0.0"
                  value={dual0Str}
                  onChange={(e) => setDual0Str(e.target.value)}
                  className="mt-1 w-full rounded-xl border border-slate-300 bg-white px-3.5 py-2 text-base font-semibold text-slate-950 outline-none focus:border-[#0052FF] tabular-nums"
                />
              </div>
              <div>
                <div className="flex items-center justify-between text-xs text-slate-500">
                  <span>{vault.symbol1} Amount</span>
                  <button
                    type="button"
                    onClick={() =>
                      setDual1Str(
                        trimTrailingZeros(formatUnits(vault.userWallet1, vault.decimals1), 6)
                      )
                    }
                    className="text-[#0052FF] hover:underline tabular-nums"
                  >
                    MAX ({formatToken(vault.userWallet1, vault.decimals1, 4)})
                  </button>
                </div>
                <input
                  type="number"
                  step="any"
                  min="0"
                  placeholder="0.0"
                  value={dual1Str}
                  onChange={(e) => setDual1Str(e.target.value)}
                  className="mt-1 w-full rounded-xl border border-slate-300 bg-white px-3.5 py-2 text-base font-semibold text-slate-950 outline-none focus:border-[#0052FF] tabular-nums"
                />
              </div>
              {estimatedDepositUsd > 0 && (
                <div className="flex items-center justify-between border-t border-slate-200/90 pt-2 text-xs text-slate-500">
                  <span>Combined Deposit Value</span>
                  <span className="font-semibold text-slate-950 tabular-nums">
                    ≈ {formatUsdNumber(estimatedDepositUsd)}
                  </span>
                </div>
              )}
            </div>
          )}

          {belowSeedFloorWarning && (
            <div className="flex items-start gap-2 rounded-xl border border-rose-300 bg-rose-50 p-2.5 text-xs text-rose-800">
              <AlertTriangle className="mt-0.5 h-4 w-4 shrink-0 text-rose-600" />
              <span>
                Entered value ({formatUsdNumber(estimatedDepositUsd)}) is below the one-time
                initial seed floor (~${minSeedUsd}) and may revert with{" "}
                <code className="font-mono">InitialSeedTooSmall</code>.
              </span>
            </div>
          )}

          {/* $AERO Auto-Compound Preference */}
          <div className="flex items-center justify-between gap-3 rounded-xl border border-slate-200 bg-slate-50 p-3">
            <div>
              <div className="flex items-center gap-1.5 text-xs font-semibold text-slate-950">
                <Sparkles className="h-3.5 w-3.5 text-[#0052FF]" />
                Auto-Compound $AERO ({autoCompoundOnDeposit ? "ON" : "OFF"})
                {shareMult.boostPct > 0.01 && (
                  <span className="rounded bg-teal-50 px-1.5 py-0.5 font-mono text-[10px] text-teal-700">
                    {shareMult.label}
                  </span>
                )}
              </div>
              <p className="mt-0.5 text-[11px] leading-snug text-slate-500">
                {autoCompoundOnDeposit
                  ? "Mints ERC-4626 acALM shares that auto-reinvest $AERO into LP."
                  : "Mints CoreVault shares that stream 100% raw claimable $AERO."}
              </p>
            </div>
            <button
              type="button"
              onClick={() => setAutoCompoundOnDeposit((v) => !v)}
              className={`relative h-6 w-12 shrink-0 rounded-full transition ${
                autoCompoundOnDeposit ? "bg-teal-600" : "bg-slate-200"
              }`}
            >
              <span
                className={`absolute top-0.5 h-5 w-5 rounded-full bg-white transition ${
                  autoCompoundOnDeposit ? "left-6" : "left-0.5"
                }`}
              />
            </button>
          </div>

          <button
            type="submit"
            disabled={!isConnected || busyAction !== null || belowSeedFloorWarning}
            className="w-full rounded-xl bg-[#0052FF] py-3 text-sm font-semibold text-white shadow-lg shadow-cobalt-600/20 transition hover:bg-[#003ECC] disabled:opacity-45"
          >
            {!isConnected
              ? "Connect Wallet to Deposit"
              : busyAction
              ? `Executing: ${busyAction}…`
              : depositMode === "zap"
              ? `Zap ${selectedZapBalance.sym}${
                  estimatedDepositUsd > 0 ? ` (${formatUsdNumber(estimatedDepositUsd)})` : ""
                }`
              : `Deposit ${vault.symbol0} + ${vault.symbol1}`}
          </button>
        </form>
      )}

      {/* TAB 2: ALWAYS-OPEN WITHDRAW & 1-CLICK TOGGLE */}
      {tab === "withdraw" && (
        <div className="mt-4 space-y-3.5">
          <div className="rounded-xl border border-teal-200 bg-teal-50 p-3 text-xs text-teal-800">
            <div className="flex items-center gap-1.5 font-semibold">
              <Shield className="h-3.5 w-3.5 text-[#0052FF]" />
              Always-Open Pro-Rata Exit (0% Fee)
            </div>
            <p className="mt-0.5 text-[11px] text-teal-700">
              Zero lockups, zero keeper dependency. Withdraws your exact{" "}
              {vault.symbol0} + {vault.symbol1} share across all vault positions immediately.
            </p>
          </div>

          <div className="grid grid-cols-2 gap-2">
            <button
              type="button"
              onClick={() => setWithdrawFromAuto(true)}
              className={`rounded-xl border p-2.5 text-left text-xs transition ${
                withdrawFromAuto
                  ? "border-[#0052FF] bg-cobalt-50 text-slate-950"
                  : "border-slate-200 bg-slate-50 text-slate-500 hover:text-slate-800"
              }`}
            >
              <div className="font-semibold">acALM Shares (ON)</div>
              <div className="mt-1 font-mono text-[11px] text-slate-600">
                {vault.userAutoShares > 0n ? "Active Position" : "0 shares"}
              </div>
            </button>
            <button
              type="button"
              onClick={() => setWithdrawFromAuto(false)}
              className={`rounded-xl border p-2.5 text-left text-xs transition ${
                !withdrawFromAuto
                  ? "border-[#0052FF] bg-cobalt-50 text-slate-950"
                  : "border-slate-200 bg-slate-50 text-slate-500 hover:text-slate-800"
              }`}
            >
              <div className="font-semibold">Core Shares (OFF)</div>
              <div className="mt-1 font-mono text-[11px] text-slate-600">
                {vault.userCoreShares > 0n ? "Active Position" : "0 shares"}
              </div>
            </button>
          </div>

          <div className="rounded-xl border border-slate-200 bg-slate-100/90 p-3.5">
            <div className="flex justify-between text-xs text-slate-500">
              <span>Withdraw Percentage</span>
              <span className="font-bold text-slate-950">{withdrawPct}%</span>
            </div>
            <div className="mt-2.5 grid grid-cols-4 gap-1.5">
              {[25, 50, 75, 100].map((pct) => (
                <button
                  key={pct}
                  type="button"
                  onClick={() => setWithdrawPct(pct)}
                  className={`rounded-lg border py-1.5 text-xs font-semibold transition ${
                    withdrawPct === pct
                      ? "border-[#0052FF] bg-cobalt-50 text-cobalt-800"
                      : "border-slate-200 bg-slate-100 text-slate-500 hover:text-slate-950"
                  }`}
                >
                  {pct === 100 ? "MAX" : `${pct}%`}
                </button>
              ))}
            </div>

            {/* Live Token Receive Preview */}
            <div className="mt-3 rounded-lg border border-slate-200/90 bg-slate-50 p-2.5 text-xs">
              <div className="flex items-center justify-between text-slate-500">
                <span>Estimated Receive</span>
                <span className="font-semibold text-teal-700 tabular-nums">
                  ≈ {formatUsdNumber(withdrawPreview.usd)}
                </span>
              </div>
              <div className="mt-1 font-mono text-[11px] text-slate-800 tabular-nums">
                {formatToken(withdrawPreview.out0, vault.decimals0, 5)}{" "}
                {unwrapETH && vault.token0.toLowerCase() === WETH_BASE.toLowerCase()
                  ? "ETH"
                  : vault.symbol0}{" "}
                + {formatToken(withdrawPreview.out1, vault.decimals1, 5)}{" "}
                {unwrapETH && vault.token1.toLowerCase() === WETH_BASE.toLowerCase()
                  ? "ETH"
                  : vault.symbol1}
              </div>
            </div>

            {hasWeth && (
              <label className="mt-2.5 flex cursor-pointer items-center gap-2 text-xs text-slate-600">
                <input
                  type="checkbox"
                  checked={unwrapETH}
                  onChange={(e) => setUnwrapETH(e.target.checked)}
                  className="rounded border-slate-300 bg-slate-100 text-blue-500"
                />
                Unwrap WETH directly to Native ETH
              </label>
            )}
          </div>

          <div className={compact ? "space-y-2" : "grid grid-cols-2 gap-2.5"}>
            <button
              type="button"
              disabled={!isConnected || sharesToWithdraw === 0n || busyAction !== null}
              onClick={() =>
                onWithdraw(vault, withdrawFromAuto, sharesToWithdraw, unwrapETH)
              }
              className="w-full rounded-xl bg-[#0052FF] py-2.5 text-xs font-semibold text-white transition hover:bg-[#003ECC] disabled:opacity-40"
            >
              {busyAction ? busyAction : `Withdraw ${withdrawPct}% to Wallet`}
            </button>

            <button
              type="button"
              disabled={!isConnected || sharesToWithdraw === 0n || busyAction !== null}
              onClick={() =>
                onToggleAutoCompound(vault, !withdrawFromAuto, sharesToWithdraw)
              }
              className="inline-flex w-full items-center justify-center gap-1.5 rounded-xl border border-teal-200 bg-teal-50 py-2.5 text-xs font-semibold text-teal-800 transition hover:bg-teal-800/25 disabled:opacity-40"
            >
              <ArrowDownUp className="h-3.5 w-3.5" />
              Switch {withdrawPct}% to {withdrawFromAuto ? "OFF (Raw $AERO)" : "ON (Compound)"}
            </button>
          </div>
        </div>
      )}

      {/* TAB 3: SELF-KEEPER DECENTRALIZATION PANEL */}
      {tab === "keeper" && (
        <div className="mt-4 space-y-3.5">
          <div className="rounded-xl border border-slate-200 bg-slate-50/90 p-3.5">
            <div className="flex items-center gap-2 text-xs font-semibold text-slate-950">
              <Activity className="h-4 w-4 text-[#0052FF]" />
              Permissionless Self-Keeper Controls
            </div>
            <p className="mt-1 text-[11px] leading-relaxed text-slate-500">
              100% bot-independent. Any wallet can trigger range rebalancing, $AERO
              compounding, or staging merges directly on-chain.
            </p>

            <div className="mt-3 space-y-2 text-xs">
              <div className="flex items-center justify-between gap-2 rounded-lg border border-slate-200/90 bg-slate-50 px-3 py-2.5">
                <div>
                  <div className="font-semibold text-slate-800">Rebalance Range</div>
                  <div className="text-[11px] text-slate-500">
                    {vault.canRebalance
                      ? `Ready (Auction cap: ${vault.auctionSlippageBps} bps)`
                      : vault.rebalanceReason || "In Range"}
                  </div>
                </div>
                <div className="flex gap-1.5">
                  {!vault.inRange && !vault.canRebalance && (
                    <button
                      type="button"
                      disabled={!isConnected || busyAction !== null}
                      onClick={() => onSelfKeeperAction(vault, "poke")}
                      className="rounded-lg border border-amber-300 bg-amber-50 px-2.5 py-1.5 font-semibold text-amber-900 hover:bg-amber-50 disabled:opacity-40"
                    >
                      Poke
                    </button>
                  )}
                  <button
                    type="button"
                    disabled={!isConnected || !vault.canRebalance || busyAction !== null}
                    onClick={() => onSelfKeeperAction(vault, "rebalance")}
                    className="rounded-lg bg-[#0052FF] px-3 py-1.5 font-semibold text-white hover:bg-[#003ECC] disabled:opacity-40"
                  >
                    Rebalance
                  </button>
                </div>
              </div>

              <div className="flex items-center justify-between gap-2 rounded-lg border border-slate-200/90 bg-slate-50 px-3 py-2.5">
                <div>
                  <div className="font-semibold text-slate-800">Compound $AERO</div>
                  <div className="text-[11px] text-slate-500 tabular-nums">
                    Available: {formatToken(vault.harvestableAero, 18, 4)} $AERO
                  </div>
                </div>
                <button
                  type="button"
                  disabled={!isConnected || !vault.canHarvest || busyAction !== null}
                  onClick={() => onSelfKeeperAction(vault, "harvest")}
                  className="inline-flex items-center gap-1 rounded-lg bg-teal-700 px-3 py-1.5 font-semibold text-white hover:bg-teal-800 disabled:opacity-40"
                >
                  <RefreshCw className="h-3 w-3" /> Compound
                </button>
              </div>

              <div className="flex items-center justify-between gap-2 rounded-lg border border-slate-200/90 bg-slate-50 px-3 py-2.5">
                <div>
                  <div className="font-semibold text-slate-800">Consolidate Staging</div>
                  <div className="text-[11px] text-slate-500">
                    {vault.liqStaging > 0n ? "Pending Gauge Merge" : "0 (Merged)"}
                  </div>
                </div>
                <button
                  type="button"
                  disabled={!isConnected || !vault.canConsolidate || busyAction !== null}
                  onClick={() => onSelfKeeperAction(vault, "consolidate")}
                  className="inline-flex items-center gap-1 rounded-lg border border-slate-300 bg-slate-200/80 px-3 py-1.5 font-semibold text-slate-800 hover:bg-slate-200 disabled:opacity-40"
                >
                  <Zap className="h-3 w-3" /> Merge
                </button>
              </div>
            </div>
          </div>

          {!compact && (
            <div className="rounded-xl border border-slate-200 bg-slate-50/90 p-3.5 text-xs">
              <div className="mb-2 flex items-center gap-1.5 font-semibold text-slate-800">
                <CheckCircle2 className="h-4 w-4 text-[#0052FF]" />
                Immutable Strategy Parameters
              </div>
              <div className="grid grid-cols-2 gap-y-1.5 text-slate-500">
                <span>Half-Width:</span>
                <span className="text-right font-mono text-slate-800">
                  {vault.halfWidthTicks} ticks ({halfWidthToPct(vault.halfWidthTicks)})
                </span>
                <span>TWAP / Cooldown:</span>
                <span className="text-right font-mono text-slate-800">
                  {vault.twapWindow}s / {vault.cooldown}s
                </span>
                <span>Max Swap / Slippage:</span>
                <span className="text-right font-mono text-slate-800">
                  {(vault.maxSwapBps / 100).toFixed(1)}% /{" "}
                  {(vault.maxSlippageBps / 100).toFixed(2)}%
                </span>
                <span>Protocol Fees:</span>
                <span className="text-right font-mono text-[#0052FF]">0% / 0% / 0%</span>
                <span>Contracts:</span>
                <span className="flex items-center justify-end gap-2 font-mono text-[#0052FF]">
                  <a
                    href={`https://basescan.org/address/${vault.coreVault}`}
                    target="_blank"
                    rel="noopener noreferrer"
                    className="inline-flex items-center gap-0.5 hover:underline"
                  >
                    {shortAddr(vault.coreVault)} <ExternalLink className="h-3 w-3" />
                  </a>
                  <a
                    href={`https://basescan.org/address/${vault.autoVault}`}
                    target="_blank"
                    rel="noopener noreferrer"
                    className="inline-flex items-center gap-0.5 hover:underline"
                  >
                    {shortAddr(vault.autoVault)} <ExternalLink className="h-3 w-3" />
                  </a>
                </span>
              </div>
              <div className="mt-2.5 border-t border-slate-200/90 pt-2 text-[11px] text-slate-500">
                TVL: {formatToken(vault.total0, vault.decimals0, 4)} {vault.symbol0} +{" "}
                {formatToken(vault.total1, vault.decimals1, 4)} {vault.symbol1} (
                {formatUsd(vault.tvlUsdX18)})
              </div>
            </div>
          )}
        </div>
      )}
    </div>
  );
};
