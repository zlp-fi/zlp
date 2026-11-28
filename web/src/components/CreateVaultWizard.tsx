import React, { useEffect, useState } from "react";
import { type Address, isAddress, zeroAddress } from "viem";
import { CheckCircle2, PlusCircle, Search, ShieldAlert, ShieldCheck } from "lucide-react";
import { VAULT_LENS_ABI } from "../config/abis";
import {
  type ProtocolConnectionSettings,
  SAMPLE_SLIPSTREAM_POOLS,
  buildPublicClient
} from "../config/network";
import { halfWidthToPct } from "../utils/format";

interface PoolPreview {
  pool: Address;
  gauge: Address;
  token0: Address;
  token1: Address;
  symbol0: string;
  symbol1: string;
  decimals0: number;
  decimals1: number;
  tickSpacing: number;
  poolFeePips: number;
  oracleTier: number;
  hasDirectQuoteLeg: boolean;
  spotTick: number;
}

interface CreateVaultWizardProps {
  settings: ProtocolConnectionSettings;
  isConnected: boolean;
  busyAction: string | null;
  onCreateVault: (
    pool: Address,
    params: {
      halfWidthTicks: number;
      twapWindow: number;
      maxDeviationTicks: number;
      cooldown: number;
      maxSwapBps: number;
      maxSlippageBps: number;
      skewK: number;
      yieldMode: number;
      aeroHopPool: Address;
    },
    name: string,
    symbol: string
  ) => Promise<void>;
}

export const CreateVaultWizard: React.FC<CreateVaultWizardProps> = ({
  settings,
  isConnected,
  busyAction,
  onCreateVault
}) => {
  const [poolInput, setPoolInput] = useState<string>(SAMPLE_SLIPSTREAM_POOLS[0].address);
  const [preview, setPreview] = useState<PoolPreview | null>(null);
  const [loadingPreview, setLoadingPreview] = useState(false);

  const [halfWidthTicks, setHalfWidthTicks] = useState(600);
  const [twapWindow, setTwapWindow] = useState(1800);
  const [maxDeviationTicks, setMaxDeviationTicks] = useState(50);
  const [cooldown, setCooldown] = useState(1800);
  const [maxSwapBps, setMaxSwapBps] = useState(3500);
  const [maxSlippageBps, setMaxSlippageBps] = useState(50);
  const [yieldMode, setYieldMode] = useState(0); // 0 = AUTO
  const [aeroHopPool, setAeroHopPool] = useState("");
  const [customName, setCustomName] = useState("");
  const [customSymbol, setCustomSymbol] = useState("");

  useEffect(() => {
    let cancelled = false;
    const fetchPreview = async () => {
      if (!isAddress(poolInput) || settings.lens === zeroAddress || settings.factory === zeroAddress) {
        setPreview(null);
        return;
      }
      setLoadingPreview(true);
      try {
        const client = buildPublicClient(settings);
        const res = await client.readContract({
          address: settings.lens,
          abi: VAULT_LENS_ABI,
          functionName: "previewPoolForFactory",
          args: [settings.factory, poolInput as Address]
        });
        if (!cancelled) {
          if (res.pool === zeroAddress) {
            setPreview(null);
          } else {
            const p = res as unknown as PoolPreview;
            setPreview(p);
            const ts = Math.max(1, Number(p.tickSpacing));
            const defaultWidth = Math.max(ts * 4, p.oracleTier === 0 ? 300 : 400);
            const alignedWidth = Math.ceil(defaultWidth / ts) * ts;
            setHalfWidthTicks(alignedWidth);
            setTwapWindow(1800);
            setCooldown(p.oracleTier === 0 ? 900 : 1800);
            setMaxSwapBps(p.oracleTier === 0 ? 5000 : 3000);
            setMaxDeviationTicks(p.oracleTier === 0 ? 50 : 40);
            setMaxSlippageBps(Math.min(100, Math.floor(Number(p.poolFeePips) / 100) + 30));
          }
        }
      } catch {
        if (!cancelled) setPreview(null);
      } finally {
        if (!cancelled) setLoadingPreview(false);
      }
    };
    fetchPreview();
    return () => {
      cancelled = true;
    };
  }, [poolInput, settings]);

  const applyPreset = (mult: "tight" | "balanced" | "wide") => {
    if (!preview) return;
    const ts = Math.max(1, Number(preview.tickSpacing));
    const isT1 = preview.oracleTier === 0;
    const targetRaw = mult === "tight" ? 200 : mult === "balanced" ? 400 : 800;
    const minW = isT1 ? Math.max(100, ts * 2) : Math.max(200, ts * 2);
    const aligned = Math.max(minW, Math.ceil(targetRaw / ts) * ts);
    setHalfWidthTicks(aligned);
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!preview || !isConnected) return;
    const hop = isAddress(aeroHopPool) ? (aeroHopPool as Address) : zeroAddress;
    await onCreateVault(
      preview.pool,
      {
        halfWidthTicks,
        twapWindow,
        maxDeviationTicks,
        cooldown,
        maxSwapBps,
        maxSlippageBps,
        skewK: 0,
        yieldMode,
        aeroHopPool: hop
      },
      customName.trim(),
      customSymbol.trim()
    );
  };

  return (
    <form
      onSubmit={handleSubmit}
      className="rounded-3xl border border-slate-200/90 bg-white p-6 shadow-card"
    >
      <div className="flex flex-wrap items-center justify-between gap-2 border-b border-slate-200 pb-4">
        <div>
          <h3 className="flex items-center gap-2 text-lg font-extrabold text-slate-950">
            <PlusCircle className="h-5 w-5 text-[#0052FF]" />
            Permissionless Two-Tier Vault Factory
          </h3>
          <p className="text-xs text-slate-500">
            Deploy an immutable (CoreVault + Self-Compounding Vault) pair for any Base Slipstream CLPool.
          </p>
        </div>
        <span className="rounded-full border border-amber-300 bg-amber-50 px-3 py-1 text-xs font-bold text-amber-800">
          0% Protocol &amp; Creator Fee
        </span>
      </div>

      {/* Quick Preset Pools */}
      <div className="mt-4">
        <label className="text-xs font-semibold text-slate-600">
          Base Slipstream CLPool Address (or pick a sample pool)
        </label>
        <div className="mt-1.5 flex flex-wrap gap-1.5">
          {SAMPLE_SLIPSTREAM_POOLS.map((sp) => (
            <button
              key={sp.address}
              type="button"
              onClick={() => setPoolInput(sp.address)}
              className={`rounded-lg border px-2.5 py-1 text-xs font-semibold transition ${
                poolInput.toLowerCase() === sp.address.toLowerCase()
                  ? "border-[#0052FF] bg-cobalt-50 text-cobalt-800"
                  : "border-slate-200 bg-slate-50 text-slate-600 hover:border-slate-300 hover:text-slate-950"
              }`}
            >
              {sp.label}
            </button>
          ))}
        </div>

        <div className="relative mt-2">
          <Search className="absolute left-3.5 top-3 h-4 w-4 text-slate-400" />
          <input
            type="text"
            value={poolInput}
            onChange={(e) => setPoolInput(e.target.value)}
            placeholder="0x... Slipstream CLPool address on Base"
            className="w-full rounded-xl border border-slate-300 bg-white pl-10 pr-4 py-2.5 font-mono text-sm text-slate-900 outline-none focus:border-[#0052FF]"
          />
        </div>
      </div>

      {/* Live Pool Detection Banner */}
      <div className="mt-4">
        {loadingPreview ? (
          <div className="rounded-xl border border-slate-200 bg-slate-50 p-4 text-xs text-slate-500">
            Inspecting pool via VaultLens on Base…
          </div>
        ) : preview ? (
          <div className="rounded-2xl border border-cobalt-200 bg-cobalt-50/70 p-4">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <div>
                <div className="text-base font-extrabold text-slate-950">
                  {preview.symbol0} / {preview.symbol1}{" "}
                  <span className="font-mono text-xs font-bold text-cobalt-700">
                    (CL{preview.tickSpacing} · {(preview.poolFeePips / 10_000).toFixed(2)}% Fee)
                  </span>
                </div>
                <div className="mt-0.5 text-xs text-slate-600">
                  Gauge:{" "}
                  {preview.gauge !== zeroAddress ? (
                    <span className="font-semibold text-teal-700">Verified Active CLGauge</span>
                  ) : (
                    <span className="font-semibold text-amber-700">Unstaked Fee-Only Pool</span>
                  )}{" "}
                  · Current Tick: <span className="font-mono font-semibold">{preview.spotTick}</span>
                </div>
              </div>

              <div
                className={`inline-flex items-center gap-1.5 rounded-xl border px-3 py-1.5 text-xs font-bold ${
                  preview.oracleTier === 0
                    ? "border-teal-200 bg-teal-50 text-teal-800"
                    : "border-amber-300 bg-amber-50 text-amber-800"
                }`}
              >
                {preview.oracleTier === 0 ? (
                  <>
                    <ShieldCheck className="h-4 w-4" /> Tier 1: Dual-Oracle (Chainlink + TWAP)
                  </>
                ) : (
                  <>
                    <ShieldAlert className="h-4 w-4" /> Tier 2: Dual-Horizon TWAP Guarded
                  </>
                )}
              </div>
            </div>
          </div>
        ) : (
          <div className="rounded-xl border border-slate-200 bg-slate-50 p-4 text-xs text-slate-500">
            Enter a valid Slipstream <code className="font-mono">CLFactory</code> pool address on Base to preview oracle tier and bounds.
          </div>
        )}
      </div>

      {/* Strategy Configuration */}
      {preview && (
        <div className="mt-4 space-y-4">
          <div className="flex items-center justify-between">
            <span className="text-xs font-bold text-slate-700">Range Width Presets:</span>
            <div className="flex gap-1.5">
              {(["tight", "balanced", "wide"] as const).map((preset) => (
                <button
                  key={preset}
                  type="button"
                  onClick={() => applyPreset(preset)}
                  className="rounded-lg border border-slate-200 bg-slate-50 px-2.5 py-1 text-xs font-semibold capitalize text-slate-700 hover:border-[#0052FF] hover:text-cobalt-700"
                >
                  {preset}
                </button>
              ))}
            </div>
          </div>

          <div className="grid gap-3 sm:grid-cols-3">
            <div className="rounded-xl border border-slate-200 bg-slate-50/75 p-3">
              <label className="text-[11px] font-semibold text-slate-600">
                Half-Width Ticks ({halfWidthToPct(halfWidthTicks)})
              </label>
              <input
                type="number"
                step={preview.tickSpacing}
                value={halfWidthTicks}
                onChange={(e) => setHalfWidthTicks(Number(e.target.value))}
                className="mt-1 w-full rounded-lg border border-slate-300 bg-white px-2.5 py-1.5 font-mono text-sm text-slate-900"
              />
            </div>

            <div className="rounded-xl border border-slate-200 bg-slate-50/75 p-3">
              <label className="text-[11px] font-semibold text-slate-600">TWAP Window (sec)</label>
              <input
                type="number"
                step={300}
                value={twapWindow}
                onChange={(e) => setTwapWindow(Number(e.target.value))}
                className="mt-1 w-full rounded-lg border border-slate-300 bg-white px-2.5 py-1.5 font-mono text-sm text-slate-900"
              />
            </div>

            <div className="rounded-xl border border-slate-200 bg-slate-50/75 p-3">
              <label className="text-[11px] font-semibold text-slate-600">Cooldown (sec)</label>
              <input
                type="number"
                step={300}
                value={cooldown}
                onChange={(e) => setCooldown(Number(e.target.value))}
                className="mt-1 w-full rounded-lg border border-slate-300 bg-white px-2.5 py-1.5 font-mono text-sm text-slate-900"
              />
            </div>

            <div className="rounded-xl border border-slate-200 bg-slate-50/75 p-3">
              <label className="text-[11px] font-semibold text-slate-600">
                Max Rebalance Swap (bps)
              </label>
              <input
                type="number"
                step={100}
                value={maxSwapBps}
                onChange={(e) => setMaxSwapBps(Number(e.target.value))}
                className="mt-1 w-full rounded-lg border border-slate-300 bg-white px-2.5 py-1.5 font-mono text-sm text-slate-900"
              />
            </div>

            <div className="rounded-xl border border-slate-200 bg-slate-50/75 p-3">
              <label className="text-[11px] font-semibold text-slate-600">
                Max Auction Slippage (bps)
              </label>
              <input
                type="number"
                step={5}
                value={maxSlippageBps}
                onChange={(e) => setMaxSlippageBps(Number(e.target.value))}
                className="mt-1 w-full rounded-lg border border-slate-300 bg-white px-2.5 py-1.5 font-mono text-sm text-slate-900"
              />
            </div>

            <div className="rounded-xl border border-slate-200 bg-slate-50/75 p-3">
              <label className="text-[11px] font-semibold text-slate-600">Yield Mode</label>
              <select
                value={yieldMode}
                onChange={(e) => setYieldMode(Number(e.target.value))}
                className="mt-1 w-full rounded-lg border border-slate-300 bg-white px-2.5 py-1.5 text-sm text-slate-900"
              >
                <option value={0}>AUTO (Dynamic Tape Yield)</option>
                <option value={1}>ALWAYS_STAKE ($AERO Gauge)</option>
                <option value={2}>ALWAYS_FEES (Unstaked Fees)</option>
              </select>
            </div>
          </div>

          {!preview.hasDirectQuoteLeg && (
            <div className="rounded-xl border border-amber-300 bg-amber-50 p-3">
              <label className="text-xs font-bold text-amber-900">
                Class C Exotic Pair: Required AERO Hop Pool Address (pairing token0 or token1 with WETH/USDC/AERO)
              </label>
              <input
                type="text"
                value={aeroHopPool}
                onChange={(e) => setAeroHopPool(e.target.value)}
                placeholder="0x... CLPool bridging token0/token1 to WETH, USDC, or AERO"
                className="mt-1.5 w-full rounded-lg border border-amber-300 bg-white px-3 py-2 font-mono text-xs text-slate-900"
              />
            </div>
          )}

          <div className="grid gap-3 sm:grid-cols-2">
            <input
              type="text"
              value={customName}
              onChange={(e) => setCustomName(e.target.value)}
              placeholder={`Optional Vault Name (default: ZLP ${preview.symbol0}/${preview.symbol1})`}
              className="rounded-xl border border-slate-300 bg-white px-3.5 py-2 text-xs text-slate-900 outline-none focus:border-[#0052FF]"
            />
            <input
              type="text"
              value={customSymbol}
              onChange={(e) => setCustomSymbol(e.target.value)}
              placeholder={`Optional Symbol (default: alm${preview.symbol0}-${preview.symbol1})`}
              className="rounded-xl border border-slate-300 bg-white px-3.5 py-2 text-xs text-slate-900 outline-none focus:border-[#0052FF]"
            />
          </div>

          <button
            type="submit"
            disabled={!isConnected || busyAction !== null}
            className="flex w-full items-center justify-center gap-2 rounded-xl bg-[#0052FF] py-3 text-sm font-bold text-white shadow-lg shadow-cobalt-600/20 hover:bg-[#003ECC] disabled:opacity-50"
          >
            <CheckCircle2 className="h-4 w-4" />
            {!isConnected
              ? "Connect Wallet to Deploy Vault"
              : busyAction
              ? busyAction
              : `Deploy Immutable ${preview.symbol0}/${preview.symbol1} Vault Pair`}
          </button>
        </div>
      )}
    </form>
  );
};
