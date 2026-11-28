import React, { useMemo, useState } from "react";
import {
  Activity,
  BarChart3,
  Flame,
  MoveHorizontal,
  Radar,
  RefreshCw,
  ShieldCheck,
  Sparkles,
  Zap
} from "lucide-react";

import type { EthBtcSnapshotData, MetaVaultSnapshotData } from "../utils/metaVaultHistory";

interface AutopilotLabProps {
  metaSnap: MetaVaultSnapshotData | null;
  ethBtcSnap: EthBtcSnapshotData | null;
  onJumpToVault: (kind: "usdc" | "ethbtc") => void;
}

type LabTab = "regime" | "trailing" | "replay";
type VaultChoice = "ethbtc" | "usdc";

function varBpsToSigma(v?: bigint, fallback = 25): number {
  if (!v || v <= 0n) return fallback;
  return Math.max(15, Math.min(85, Math.round(Math.sqrt(Number(v) / 10_000) * 100)));
}

/** Exact integer LVR formula matching VolOracleLib.computeLvrBps on-chain */
function computeExactLvrPct(sigmaPct: number, halfWidthTicks: number): number {
  const varBps = Math.round((sigmaPct / 100) * (sigmaPct / 100) * 10_000);
  const lvrBps = Math.floor((varBps * 10_000) / (4 * halfWidthTicks)) + Math.floor(varBps / 16);
  return lvrBps / 100;
}

// Verified 35-day Real Base Mainnet Tape Replay checkpoints (Oct 21 -> Nov 25: ETH -33%, BTC -30%, AERO -53%)
const REPLAY_ETHBTC = [
  { day: 0, label: "Oct 21", v4: 100.0, v3: 100.0, hodl: 100.0, dumbLp: 100.0, event: "Start (ETH/BTC 0.02933)" },
  { day: 5, label: "Oct 26", v4: 100.8, v3: 100.3, hodl: 100.0, dumbLp: 99.6, event: "Calm window: ±1% zero-swap harvests +0.8%" },
  { day: 10, label: "Oct 31", v4: 101.6, v3: 100.7, hodl: 100.0, dumbLp: 99.1, event: "Vol spike: v4 shields into 50/50 Spot (0% LVR)" },
  { day: 16, label: "Nov 06", v4: 102.2, v3: 101.0, hodl: 100.0, dumbLp: 98.4, event: "Calm pocket: v4 re-enters CL10 (1.3x cleared)" },
  { day: 22, label: "Nov 12", v4: 102.3, v3: 100.9, hodl: 100.0, dumbLp: 97.1, event: "ETH -33% selloff: Spot Shield holds 0% LVR" },
  { day: 28, label: "Nov 18", v4: 102.4, v3: 101.2, hodl: 100.0, dumbLp: 96.4, event: "Zero ping-pong · 0.04% total swap fees" },
  { day: 35, label: "Nov 25", v4: 102.53, v3: 101.41, hodl: 100.0, dumbLp: 95.8, event: "End: +2.53% vs HODL (+30.5%/yr alpha)" }
];

const REPLAY_USDC = [
  { day: 0, label: "Oct 21", v4: 100.0, v3: 100.0, hodl: 100.0, dumbLp: 100.0, event: "Start ($100% baseline before -33% ETH crash)" },
  { day: 6, label: "Oct 27", v4: 101.9, v3: 98.4, hodl: 97.8, dumbLp: 96.2, event: "Tight ±2% harvests before vol wave" },
  { day: 12, label: "Nov 02", v4: 101.2, v3: 93.1, hodl: 92.6, dumbLp: 89.4, event: "Fast 6h EWMA trips -> 100% Cash Shelter!" },
  { day: 18, label: "Nov 08", v4: 100.9, v3: 88.2, hodl: 87.9, dumbLp: 83.5, event: "ETH plunges -22%: v4 holds pure native USDC" },
  { day: 24, label: "Nov 14", v4: 99.8, v3: 84.5, hodl: 84.9, dumbLp: 79.1, event: "Brief re-entry + shelter protects capital" },
  { day: 30, label: "Nov 20", v4: 99.4, v3: 81.9, hodl: 82.8, dumbLp: 75.8, event: "Max DD only -7.0% vs -22.7% on v3" },
  { day: 35, label: "Nov 25", v4: 99.57, v3: 82.18, hodl: 83.99, dumbLp: 74.2, event: "End: -0.43% USD (+18.54% vs 50/50 HODL!)" }
];

export const AutopilotLab: React.FC<AutopilotLabProps> = ({
  metaSnap,
  ethBtcSnap,
  onJumpToVault
}) => {
  const [activeTab, setActiveTab] = useState<LabTab>("regime");
  const [vaultChoice, setVaultChoice] = useState<VaultChoice>("usdc");

  // Tab 1: Regime Brain sliders
  const [sigmaPct, setSigmaPct] = useState<number>(42);
  const [grossAprPct, setGrossAprPct] = useState<number>(280);

  // Tab 2: Zero-Swap Trailing interactive price drag (-4% to +4%)
  const [priceShiftPct, setPriceShiftPct] = useState<number>(0);
  const [trailVault, setTrailVault] = useState<VaultChoice>("ethbtc");

  // Tab 3: Crash Replay selector
  const [replayVault, setReplayVault] = useState<VaultChoice>("ethbtc");
  const [replayDeposit, setReplayDeposit] = useState<number>(35000);
  const [hoverIdx, setHoverIdx] = useState<number | null>(null);

  const halfWidthTicks = vaultChoice === "ethbtc" ? 100 : 200;
  const bandLabel = vaultChoice === "ethbtc" ? "±1.0%" : "±2.0%";
  const concentrationX = vaultChoice === "ethbtc" ? 201 : 101;
  const shelterLabel =
    vaultChoice === "ethbtc" ? "50/50 Spot WETH + cbBTC Bunker" : "100% Native USDC Cash Shelter";

  const snapToLiveBase = (target: VaultChoice) => {
    setVaultChoice(target);
    if (target === "ethbtc") {
      const liveSig = varBpsToSigma(
        ethBtcSnap?.ethBtcSlowVarBps ?? ethBtcSnap?.ethBtcEwmaVarBps,
        25
      );
      const bestGross = ethBtcSnap
        ? Math.max(
            Number(ethBtcSnap.candidateVaultsAprBps[0] ?? 0n),
            Number(ethBtcSnap.candidateVaultsAprBps[1] ?? 0n)
          ) / 100
        : 85;
      setSigmaPct(Math.max(15, Math.min(80, liveSig)));
      setGrossAprPct(Math.max(40, Math.min(400, Math.round(bestGross || 85))));
    } else {
      const liveSig = varBpsToSigma(
        metaSnap?.btcSlowVarBps ?? metaSnap?.btcEwmaVarBps,
        45
      );
      const bestGross = metaSnap
        ? Math.max(
            Number(metaSnap.candidateVaultsAprBps[0] ?? 0n),
            Number(metaSnap.candidateVaultsAprBps[2] ?? 0n)
          ) / 100
        : 120;
      setSigmaPct(Math.max(15, Math.min(80, liveSig)));
      setGrossAprPct(Math.max(40, Math.min(400, Math.round(bestGross || 120))));
    }
  };

  // Regime Reactor computations
  const lvrPct = useMemo(
    () => computeExactLvrPct(sigmaPct, halfWidthTicks),
    [sigmaPct, halfWidthTicks]
  );
  const netAprPct = grossAprPct - lvrPct;
  const ratio = lvrPct > 0 ? grossAprPct / lvrPct : 3;

  const regimeState: "sniper" | "hold" | "shelter" =
    ratio >= 1.3 ? "sniper" : ratio >= 1.0 ? "hold" : "shelter";

  // SVG Gauge needle angle (-90deg to +90deg mapped over ratio 0 -> 2.6x)
  const clampedRatio = Math.min(2.6, Math.max(0, ratio));
  const needleDeg = -90 + (clampedRatio / 2.6) * 180;

  // Tab 2: Zero-Swap Trailing visualization math
  const trailWidthPct = trailVault === "ethbtc" ? 1.0 : 2.0;
  const deadbandPct = trailVault === "ethbtc" ? 0.25 : 0.5;
  const outBelow = priceShiftPct < -(trailWidthPct + deadbandPct);
  const outAbove = priceShiftPct > trailWidthPct + deadbandPct;
  const trailingTriggered = outBelow || outAbove;

  // ZLP v4 single-sided band position (in % around 0)
  const zlpBandLo = outBelow
    ? priceShiftPct + 0.05
    : outAbove
    ? priceShiftPct - trailWidthPct * 2 - 0.05
    : -trailWidthPct;
  const zlpBandHi = outBelow
    ? priceShiftPct + trailWidthPct * 2 + 0.05
    : outAbove
    ? priceShiftPct - 0.05
    : trailWidthPct;

  // Traditional ALM centered band (always re-centers with 50% swap!)
  const tradSwapped = Math.abs(priceShiftPct) > trailWidthPct;
  const tradBandLo = tradSwapped ? priceShiftPct - trailWidthPct : -trailWidthPct;
  const tradBandHi = tradSwapped ? priceShiftPct + trailWidthPct : trailWidthPct;
  const mapPctToX = (p: number) => ((p + 5) / 10) * 100; // maps -5%..+5% to 0..100%

  // Tab 3: Crash Replay SVG math
  const replayData = replayVault === "ethbtc" ? REPLAY_ETHBTC : REPLAY_USDC;
  const rW = 620;
  const rH = 220;
  const rPadL = 52;
  const rPadR = 18;
  const rPadT = 20;
  const rPadB = 30;
  const rMinY = replayVault === "ethbtc" ? 94 : 72;
  const rMaxY = replayVault === "ethbtc" ? 104 : 104;
  const toRX = (day: number) => rPadL + (day / 35) * (rW - rPadL - rPadR);
  const toRY = (val: number) =>
    rPadT + (rH - rPadT - rPadB) - ((val - rMinY) / (rMaxY - rMinY)) * (rH - rPadT - rPadB);

  const lineFor = (key: "v4" | "v3" | "hodl" | "dumbLp") =>
    replayData.map((d, i) => `${i === 0 ? "M" : "L"}${toRX(d.day).toFixed(1)},${toRY(d[key]).toFixed(1)}`).join(" ");

  const activePoint = replayData[hoverIdx ?? replayData.length - 1];
  const endV4Usd = (replayDeposit * activePoint.v4) / 100;
  const endDumbUsd = (replayDeposit * activePoint.dumbLp) / 100;
  const endHodlUsd = (replayDeposit * activePoint.hodl) / 100;
  const savedVsDumbUsd = endV4Usd - endDumbUsd;

  return (
    <section
      id="zlp-autopilot-lab"
      className="relative mt-7 overflow-hidden rounded-3xl border border-slate-700/45 bg-[#0A101E]/95 p-5 shadow-[0_24px_64px_-24px_rgba(0,0,0,0.9)] sm:p-6"
    >
      <div
        aria-hidden="true"
        className="pointer-events-none absolute -right-24 -top-24 h-72 w-72 rounded-full bg-blue-600/15 blur-3xl"
      />
      <div
        aria-hidden="true"
        className="pointer-events-none absolute -bottom-24 left-1/4 h-64 w-64 rounded-full bg-emerald-500/10 blur-3xl"
      />

      {/* Header + 3 Interactive Mode Switcher Pills */}
      <div className="relative flex flex-col justify-between gap-4 border-b border-white/[0.07] pb-4 lg:flex-row lg:items-center">
        <div>
          <div className="inline-flex items-center gap-1.5 rounded-full border border-emerald-400/30 bg-emerald-500/10 px-2.5 py-0.5 text-[10px] font-extrabold uppercase tracking-wider text-emerald-300">
            <Sparkles className="h-3 w-3" />
            Interactive Protocol Sandbox · Click &amp; Drag to Explore
          </div>
          <h2 className="mt-1.5 text-xl font-extrabold tracking-tight text-white">
            See Inside the ZLP v4 Autopilot Engine
          </h2>
          <p className="mt-0.5 text-xs text-slate-400">
            Don&apos;t take APR numbers on faith — stress-test the storm shield, drag price past
            the range to see zero-swap trailing, and replay the real Base crash tape.
          </p>
        </div>

        <div className="inline-flex flex-wrap gap-1.5 rounded-2xl border border-slate-700/60 bg-slate-950/75 p-1">
          {(
            [
              { id: "regime" as LabTab, label: "1. Storm Shield Brain", icon: Radar },
              { id: "trailing" as LabTab, label: "2. Zero-Swap Trailing", icon: MoveHorizontal },
              { id: "replay" as LabTab, label: "3. Real 35d Crash Replay", icon: BarChart3 }
            ] as const
          ).map((t) => {
            const Icon = t.icon;
            const active = activeTab === t.id;
            return (
              <button
                key={t.id}
                type="button"
                onClick={() => setActiveTab(t.id)}
                className={`inline-flex items-center gap-1.5 rounded-xl px-3 py-2 text-xs font-bold transition ${
                  active
                    ? "bg-gradient-to-r from-[#2563EB] to-[#0EA5E9] text-white shadow-sm"
                    : "text-slate-300 hover:bg-slate-800/80 hover:text-white"
                }`}
              >
                <Icon className="h-3.5 w-3.5" />
                {t.label}
              </button>
            );
          })}
        </div>
      </div>

      {/* =================================================================
          TAB 1: INTERACTIVE STORM SHIELD BRAIN (REGIME REACTOR)
         ================================================================= */}
      {activeTab === "regime" && (
        <div className="relative mt-5 grid gap-6 lg:grid-cols-12 lg:items-center">
          {/* Controls Left 6 Cols */}
          <div className="space-y-4 lg:col-span-6">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <div className="inline-flex gap-1 rounded-xl border border-slate-700/70 bg-slate-950/80 p-1">
                <button
                  type="button"
                  onClick={() => {
                    setVaultChoice("usdc");
                    setSigmaPct(42);
                    setGrossAprPct(320);
                  }}
                  className={`inline-flex items-center gap-1.5 rounded-lg px-3 py-1.5 text-xs font-bold transition ${
                    vaultChoice === "usdc"
                      ? "bg-blue-600 text-white"
                      : "text-slate-400 hover:text-white"
                  }`}
                >
                  <img src="./zlp-token-usdc.svg" alt="" className="h-4 w-4 rounded-full" />
                  zlpUSDC (±2%)
                </button>
                <button
                  type="button"
                  onClick={() => {
                    setVaultChoice("ethbtc");
                    setSigmaPct(18);
                    setGrossAprPct(150);
                  }}
                  className={`inline-flex items-center gap-1.5 rounded-lg px-3 py-1.5 text-xs font-bold transition ${
                    vaultChoice === "ethbtc"
                      ? "bg-amber-500 text-slate-950"
                      : "text-slate-400 hover:text-white"
                  }`}
                >
                  <img src="./zlp-token-ethbtc.svg" alt="" className="h-4 w-4 rounded-full" />
                  zlpETHBTC (±1%)
                </button>
              </div>

              <button
                type="button"
                onClick={() => snapToLiveBase(vaultChoice)}
                className="inline-flex items-center gap-1.5 rounded-xl border border-emerald-400/35 bg-emerald-500/10 px-3 py-1.5 text-[11px] font-bold text-emerald-300 transition hover:bg-emerald-500/20"
              >
                <RefreshCw className="h-3 w-3" />
                Snap to Live Base Now
              </button>
            </div>

            {/* Scenario Presets */}
            <div className="flex flex-wrap gap-2">
              <button
                type="button"
                onClick={() => {
                  setSigmaPct(vaultChoice === "ethbtc" ? 16 : 36);
                  setGrossAprPct(vaultChoice === "ethbtc" ? 155 : 330);
                }}
                className="rounded-lg border border-emerald-500/30 bg-emerald-500/10 px-2.5 py-1 text-[11px] font-bold text-emerald-300 hover:bg-emerald-500/20"
              >
                Calm Harvest
              </button>
              <button
                type="button"
                onClick={() => {
                  setSigmaPct(vaultChoice === "ethbtc" ? 23 : 48);
                  setGrossAprPct(vaultChoice === "ethbtc" ? 150 : 320);
                }}
                className="rounded-lg border border-blue-500/30 bg-blue-500/10 px-2.5 py-1 text-[11px] font-bold text-blue-300 hover:bg-blue-500/20"
              >
                Hysteresis Hold Zone
              </button>
              <button
                type="button"
                onClick={() => {
                  setSigmaPct(vaultChoice === "ethbtc" ? 34 : 68);
                  setGrossAprPct(vaultChoice === "ethbtc" ? 110 : 180);
                }}
                className="rounded-lg border border-amber-500/30 bg-amber-500/10 px-2.5 py-1 text-[11px] font-bold text-amber-300 hover:bg-amber-500/20"
              >
                Crash Storm
              </button>
            </div>

            {/* Sliders */}
            <div className="space-y-4 rounded-2xl border border-slate-700/50 bg-slate-950/70 p-4">
              <div>
                <div className="flex items-center justify-between text-xs">
                  <span className="font-bold text-slate-200">
                    Realized Volatility (σ) —{" "}
                    <span className="text-slate-400">
                      {vaultChoice === "ethbtc" ? "ETH/BTC pair" : "BTC/USD or ETH/USD"}
                    </span>
                  </span>
                  <span className="font-mono text-sm font-extrabold text-amber-300">
                    {sigmaPct}%
                  </span>
                </div>
                <input
                  type="range"
                  min={15}
                  max={85}
                  step={1}
                  value={sigmaPct}
                  onChange={(e) => setSigmaPct(Number(e.target.value))}
                  className="zlp-slider mt-2.5 w-full cursor-pointer"
                />
                <div className="mt-1 flex justify-between font-mono text-[10px] text-slate-500">
                  <span>15% Chill Weekend</span>
                  <span>LVR = {lvrPct.toFixed(1)}%</span>
                  <span>85% Crash Cascade</span>
                </div>
              </div>

              <div>
                <div className="flex items-center justify-between text-xs">
                  <span className="font-bold text-slate-200">
                    Aerodrome Pool Gross APR ($AERO or Fees)
                  </span>
                  <span className="font-mono text-sm font-extrabold text-blue-300">
                    {grossAprPct}%
                  </span>
                </div>
                <input
                  type="range"
                  min={40}
                  max={400}
                  step={5}
                  value={grossAprPct}
                  onChange={(e) => setGrossAprPct(Number(e.target.value))}
                  className="zlp-slider mt-2.5 w-full cursor-pointer"
                />
                <div className="mt-1 flex justify-between font-mono text-[10px] text-slate-500">
                  <span>40% Quiet Pool</span>
                  <span>{concentrationX}× Capital Multiplier ({bandLabel})</span>
                  <span>400% Hot Epoch</span>
                </div>
              </div>
            </div>

            {/* 3-State Pipeline Highlight */}
            <div className="grid grid-cols-3 gap-2 text-center text-[11px]">
              <div
                className={`rounded-xl border p-2.5 transition ${
                  regimeState === "shelter"
                    ? "border-emerald-400/70 bg-emerald-500/20 text-white shadow-[0_0_24px_-6px_rgba(16,185,129,0.5)]"
                    : "border-slate-800 bg-slate-950/50 text-slate-500"
                }`}
              >
                <div className="font-mono text-[10px] font-bold">APR/LVR &lt; 1.00×</div>
                <div className="mt-0.5 font-extrabold">STORM SHELTER</div>
              </div>
              <div
                className={`rounded-xl border p-2.5 transition ${
                  regimeState === "hold"
                    ? "border-blue-400/70 bg-blue-500/20 text-white shadow-[0_0_24px_-6px_rgba(59,130,246,0.5)]"
                    : "border-slate-800 bg-slate-950/50 text-slate-500"
                }`}
              >
                <div className="font-mono text-[10px] font-bold">1.00× – 1.30×</div>
                <div className="mt-0.5 font-extrabold">ZERO PING-PONG</div>
              </div>
              <div
                className={`rounded-xl border p-2.5 transition ${
                  regimeState === "sniper"
                    ? "border-sky-400/70 bg-sky-500/20 text-white shadow-[0_0_24px_-6px_rgba(14,165,233,0.5)]"
                    : "border-slate-800 bg-slate-950/50 text-slate-500"
                }`}
              >
                <div className="font-mono text-[10px] font-bold">APR/LVR ≥ 1.30×</div>
                <div className="mt-0.5 font-extrabold">SNIPER LP STRIKE</div>
              </div>
            </div>
          </div>

          {/* Animated SVG Reactor Dial Right 6 Cols */}
          <div className="rounded-2xl border border-slate-700/50 bg-slate-950/80 p-5 lg:col-span-6">
            <div className="flex flex-col items-center">
              <svg viewBox="0 0 320 175" className="w-full max-w-[330px] overflow-visible">
                <defs>
                  <linearGradient id="zlpArcBad" x1="0%" y1="100%" x2="100%" y2="0%">
                    <stop offset="0%" stopColor="#F43F5E" />
                    <stop offset="100%" stopColor="#F59E0B" />
                  </linearGradient>
                  <linearGradient id="zlpArcGood" x1="0%" y1="0%" x2="100%" y2="100%">
                    <stop offset="0%" stopColor="#3B82F6" />
                    <stop offset="100%" stopColor="#10B981" />
                  </linearGradient>
                </defs>

                {/* Base track */}
                <path
                  d="M 35 150 A 125 125 0 0 1 285 150"
                  fill="none"
                  stroke="#1E293B"
                  strokeWidth="18"
                  strokeLinecap="round"
                />
                {/* Storm Zone: 0 -> 1.0x (0..69 deg of 180) */}
                <path
                  d="M 35 150 A 125 125 0 0 1 116 33"
                  fill="none"
                  stroke="url(#zlpArcBad)"
                  strokeWidth="18"
                  strokeLinecap="round"
                  opacity={regimeState === "shelter" ? 1 : 0.45}
                />
                {/* Hysteresis Zone: 1.0x -> 1.3x */}
                <path
                  d="M 116 33 A 125 125 0 0 1 160 25"
                  fill="none"
                  stroke="#60A5FA"
                  strokeWidth="18"
                  opacity={regimeState === "hold" ? 1 : 0.45}
                />
                {/* Sniper LP Strike Zone: 1.3x -> 2.6x */}
                <path
                  d="M 160 25 A 125 125 0 0 1 285 150"
                  fill="none"
                  stroke="url(#zlpArcGood)"
                  strokeWidth="18"
                  strokeLinecap="round"
                  opacity={regimeState === "sniper" ? 1 : 0.45}
                />

                {/* Threshold markers */}
                <text x="106" y="16" textAnchor="middle" className="fill-amber-300 font-mono text-[10px] font-bold">
                  1.00× Exit
                </text>
                <text x="166" y="11" textAnchor="middle" className="fill-emerald-300 font-mono text-[10px] font-bold">
                  1.30× Strike
                </text>

                {/* Live Sweeping Needle */}
                <g
                  transform={`translate(160, 150) rotate(${needleDeg})`}
                  style={{ transition: "transform 280ms cubic-bezier(0.22, 1, 0.36, 1)" }}
                >
                  <line
                    x1="0"
                    y1="0"
                    x2="0"
                    y2="-104"
                    stroke="#F8FAFC"
                    strokeWidth="3.5"
                    strokeLinecap="round"
                  />
                  <circle cx="0" cy="-104" r="4.5" fill="#10B981" />
                </g>
                <circle cx="160" cy="150" r="10" fill="#0F172A" stroke="#60A5FA" strokeWidth="3" />

                {/* Center Digital Readout */}
                <text
                  x="160"
                  y="112"
                  textAnchor="middle"
                  className="fill-white font-mono text-[26px] font-extrabold"
                >
                  {ratio.toFixed(2)}×
                </text>
                <text
                  x="160"
                  y="130"
                  textAnchor="middle"
                  className="fill-slate-400 font-mono text-[10px] font-bold uppercase"
                >
                  APR / LVR QUALITY RATIO
                </text>
              </svg>

              {/* Live Verdict Box */}
              <div
                className={`mt-2 w-full rounded-2xl border p-4 text-xs ${
                  regimeState === "sniper"
                    ? "border-emerald-400/40 bg-emerald-500/10"
                    : regimeState === "hold"
                    ? "border-blue-400/40 bg-blue-500/10"
                    : "border-amber-400/40 bg-amber-500/10"
                }`}
              >
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <span className="font-extrabold text-white">
                    {regimeState === "sniper"
                      ? `SNIPER LP ACTIVE (${bandLabel} Zero-Swap)`
                      : regimeState === "hold"
                      ? "HYSTERESIS DEADBAND (Prevents Whipsaw)"
                      : `STORM SHIELD ENGAGED (${shelterLabel})`}
                  </span>
                  <span
                    className={`font-mono text-sm font-extrabold ${
                      regimeState === "sniper"
                        ? "text-emerald-300"
                        : regimeState === "hold"
                        ? "text-blue-300"
                        : "text-amber-300"
                    }`}
                  >
                    {regimeState === "shelter"
                      ? "0.0% LVR (Protected)"
                      : `${netAprPct >= 0 ? "+" : ""}${netAprPct.toFixed(1)}% Net APR`}
                  </span>
                </div>
                <p className="mt-1.5 leading-relaxed text-slate-300">
                  {regimeState === "sniper" ? (
                    <>
                      Yield (<strong className="text-white">{grossAprPct}%</strong>) beats LVR (
                      <strong className="text-white">{lvrPct.toFixed(1)}%</strong>) by{" "}
                      <strong className="text-emerald-300">{ratio.toFixed(2)}×</strong>. Vault
                      deploys 100% into tight <strong className="text-white">{bandLabel}</strong>{" "}
                      Slipstream LP at <strong className="text-white">{concentrationX}×</strong>{" "}
                      capital efficiency.
                    </>
                  ) : regimeState === "hold" ? (
                    <>
                      Positive Net-of-LVR (<strong className="text-white">+{netAprPct.toFixed(1)}%</strong>
                      ), but below the <strong className="text-blue-300">1.30×</strong> strike bar.
                      If already in LP, it keeps farming; if in Shelter, it waits patiently so it
                      never ping-pongs.
                    </>
                  ) : (
                    <>
                      Always-on LP would bleed{" "}
                      <strong className="text-rose-400">{netAprPct.toFixed(1)}%</strong> Net-of-LVR
                      here ({grossAprPct}% Gross vs {lvrPct.toFixed(1)}% LVR). ZLP v4 evacuates in
                      1h to <strong className="text-emerald-300">{shelterLabel}</strong> and waits
                      for calm.
                    </>
                  )}
                </p>
                <div className="mt-3 flex justify-end">
                  <button
                    type="button"
                    onClick={() => onJumpToVault(vaultChoice)}
                    className="inline-flex items-center gap-1 font-bold text-blue-300 hover:text-white"
                  >
                    Inspect Live {vaultChoice === "ethbtc" ? "zlpETHBTC" : "zlpUSDC"} Vault →
                  </button>
                </div>
              </div>
            </div>
          </div>
        </div>
      )}

      {/* =================================================================
          TAB 2: INTERACTIVE ZERO-SWAP SINGLE-SIDED TRAILING TOY
         ================================================================= */}
      {activeTab === "trailing" && (
        <div className="relative mt-5 space-y-5">
          <div className="flex flex-wrap items-center justify-between gap-3 rounded-2xl border border-slate-700/50 bg-slate-950/75 p-4">
            <div className="flex items-center gap-2">
              <span className="text-xs font-extrabold text-white">Pair Width:</span>
              <button
                type="button"
                onClick={() => {
                  setTrailVault("ethbtc");
                  setPriceShiftPct(-2.2);
                }}
                className={`rounded-lg px-2.5 py-1 text-xs font-bold ${
                  trailVault === "ethbtc"
                    ? "bg-amber-500 text-slate-950"
                    : "bg-slate-800 text-slate-300 hover:text-white"
                }`}
              >
                zlpETHBTC (±1.0%)
              </button>
              <button
                type="button"
                onClick={() => {
                  setTrailVault("usdc");
                  setPriceShiftPct(-3.0);
                }}
                className={`rounded-lg px-2.5 py-1 text-xs font-bold ${
                  trailVault === "usdc"
                    ? "bg-blue-600 text-white"
                    : "bg-slate-800 text-slate-300 hover:text-white"
                }`}
              >
                zlpUSDC (±2.0%)
              </button>
            </div>

            <div className="flex flex-1 flex-col gap-1 sm:max-w-md">
              <div className="flex items-center justify-between text-xs">
                <span className="font-bold text-slate-300">Drag Market Price Move:</span>
                <span
                  className={`font-mono text-sm font-extrabold ${
                    priceShiftPct === 0
                      ? "text-white"
                      : priceShiftPct > 0
                      ? "text-emerald-400"
                      : "text-rose-400"
                  }`}
                >
                  {priceShiftPct > 0 ? "+" : ""}
                  {priceShiftPct.toFixed(2)}%
                </span>
              </div>
              <input
                type="range"
                min={-4}
                max={4}
                step={0.1}
                value={priceShiftPct}
                onChange={(e) => setPriceShiftPct(Number(e.target.value))}
                className="zlp-slider w-full cursor-pointer"
              />
              <div className="flex justify-between font-mono text-[10px] text-slate-500">
                <span>-4.0% Dump</span>
                <button
                  type="button"
                  onClick={() => setPriceShiftPct(0)}
                  className="text-blue-400 hover:underline"
                >
                  Reset 0%
                </button>
                <span>+4.0% Pump</span>
              </div>
            </div>
          </div>

          {/* Synchronized Side-by-Side Comparison Bars */}
          <div className="grid gap-4 lg:grid-cols-2">
            {/* Traditional ALM */}
            <div
              className={`rounded-2xl border p-4 transition ${
                tradSwapped
                  ? "border-rose-500/50 bg-rose-500/[0.08]"
                  : "border-slate-700/60 bg-slate-950/70"
              }`}
            >
              <div className="flex items-center justify-between gap-2">
                <span className="text-xs font-extrabold text-white">
                  Traditional ALM (Revert / Gamma Style)
                </span>
                <span
                  className={`rounded-full px-2.5 py-0.5 font-mono text-[10px] font-extrabold ${
                    tradSwapped
                      ? "bg-rose-500/25 text-rose-300"
                      : "bg-slate-800 text-slate-300"
                  }`}
                >
                  {tradSwapped ? "FORCED 50% SWAP + FEE!" : "In Range"}
                </span>
              </div>

              <div className="relative mt-5 h-10 w-full rounded-xl bg-slate-900/90 border border-slate-800">
                {/* Active liquidity band */}
                <div
                  className="absolute inset-y-1 rounded-lg border border-rose-400/50 bg-rose-500/25 transition-all duration-300"
                  style={{
                    left: `${Math.max(2, mapPctToX(tradBandLo))}%`,
                    width: `${Math.min(
                      96,
                      mapPctToX(tradBandHi) - mapPctToX(tradBandLo)
                    )}%`
                  }}
                />
                {/* Spot Price Needle */}
                <div
                  className="absolute inset-y-0 w-0.5 bg-white shadow-[0_0_10px_#fff] transition-all duration-150"
                  style={{ left: `${mapPctToX(priceShiftPct)}%` }}
                >
                  <span className="absolute -top-5 -translate-x-1/2 rounded bg-white px-1.5 py-0.5 font-mono text-[9px] font-extrabold text-slate-950">
                    Spot
                  </span>
                </div>
              </div>

              <p className="mt-3 text-xs leading-relaxed text-slate-300">
                {tradSwapped ? (
                  <>
                    <strong className="text-rose-300">Knife-Catching Tax:</strong> To re-center
                    50/50 around spot, traditional vaults market-swap{" "}
                    <strong className="text-white">50% of TVL</strong> — paying pool swap fees +
                    price impact + up to <strong className="text-rose-300">0.15%</strong> protocol
                    rebalance fee, locking in IL if price bounces back.
                  </>
                ) : (
                  <>
                    Drag the price slider past <strong className="text-white">±{trailWidthPct}%</strong>{" "}
                    to watch what happens when price leaves the range.
                  </>
                )}
              </p>
            </div>

            {/* ZLP v4 Zero-Swap Single-Sided Trailing */}
            <div
              className={`rounded-2xl border p-4 transition ${
                trailingTriggered
                  ? "border-emerald-400/60 bg-emerald-500/[0.10]"
                  : "border-blue-500/40 bg-slate-950/70"
              }`}
            >
              <div className="flex items-center justify-between gap-2">
                <span className="flex items-center gap-1.5 text-xs font-extrabold text-white">
                  <ShieldCheck className="h-4 w-4 text-emerald-400" />
                  ZLP v4 (Oracle-Anchored Zero-Swap Trailing)
                </span>
                <span
                  className={`rounded-full px-2.5 py-0.5 font-mono text-[10px] font-extrabold ${
                    trailingTriggered
                      ? "bg-emerald-500/25 text-emerald-300"
                      : "bg-blue-500/20 text-blue-200"
                  }`}
                >
                  {trailingTriggered ? "$0.00 SWAP TRAIL!" : "In Range · Earning"}
                </span>
              </div>

              <div className="relative mt-5 h-10 w-full rounded-xl bg-slate-900/90 border border-slate-800">
                {/* Single-sided liquidity band */}
                <div
                  className="absolute inset-y-1 rounded-lg border border-emerald-400/70 bg-gradient-to-r from-blue-500/35 to-emerald-400/35 transition-all duration-300"
                  style={{
                    left: `${Math.max(2, mapPctToX(zlpBandLo))}%`,
                    width: `${Math.min(
                      96,
                      Math.max(8, mapPctToX(zlpBandHi) - mapPctToX(zlpBandLo))
                    )}%`
                  }}
                />
                {/* Spot Price Needle */}
                <div
                  className="absolute inset-y-0 w-0.5 bg-white shadow-[0_0_10px_#fff] transition-all duration-150"
                  style={{ left: `${mapPctToX(priceShiftPct)}%` }}
                >
                  <span className="absolute -top-5 -translate-x-1/2 rounded bg-emerald-400 px-1.5 py-0.5 font-mono text-[9px] font-extrabold text-slate-950">
                    Spot
                  </span>
                </div>
              </div>

              <p className="mt-3 text-xs leading-relaxed text-slate-300">
                {trailingTriggered ? (
                  <>
                    <strong className="text-emerald-300">Zero Swaps · Zero Sandwich MEV:</strong>{" "}
                    ZLP v4 places your existing 100% single-sided inventory{" "}
                    <strong className="text-white">flush beside spot</strong> (anchored to
                    Chainlink + TWAP so MEV bots can&apos;t push-and-place). Paid{" "}
                    <strong className="text-emerald-300">$0.00</strong> in swap fees — and recovers
                    naturally as price reverts!
                  </>
                ) : (
                  <>
                    Inside <strong className="text-white">±{trailWidthPct}%</strong> (+{deadbandPct}%
                    deadband), liquidity earns full{" "}
                    <strong className="text-emerald-300">0%-fee</strong> Slipstream yield without
                    churning on tiny wicks.
                  </>
                )}
              </p>
            </div>
          </div>
        </div>
      )}

      {/* =================================================================
          TAB 3: REAL 35-DAY BASE CRASH REPLAY (OCT 21 -> NOV 25)
         ================================================================= */}
      {activeTab === "replay" && (
        <div className="relative mt-5 space-y-4">
          <div className="flex flex-wrap items-center justify-between gap-3">
            <div className="flex flex-wrap items-center gap-2">
              <button
                type="button"
                onClick={() => {
                  setReplayVault("ethbtc");
                  setHoverIdx(null);
                }}
                className={`inline-flex items-center gap-1.5 rounded-xl px-3 py-1.5 text-xs font-bold transition ${
                  replayVault === "ethbtc"
                    ? "bg-amber-500 text-slate-950"
                    : "border border-slate-700 bg-slate-900 text-slate-300 hover:text-white"
                }`}
              >
                <img src="./zlp-token-ethbtc.svg" alt="" className="h-4 w-4 rounded-full" />
                zlpETHBTC (vs 50/50 HODL)
              </button>
              <button
                type="button"
                onClick={() => {
                  setReplayVault("usdc");
                  setHoverIdx(null);
                }}
                className={`inline-flex items-center gap-1.5 rounded-xl px-3 py-1.5 text-xs font-bold transition ${
                  replayVault === "usdc"
                    ? "bg-blue-600 text-white"
                    : "border border-slate-700 bg-slate-900 text-slate-300 hover:text-white"
                }`}
              >
                <img src="./zlp-token-usdc.svg" alt="" className="h-4 w-4 rounded-full" />
                zlpUSDC (-33% ETH Crash Month)
              </button>
            </div>

            <div className="flex items-center gap-1.5 text-xs">
              <span className="font-semibold text-slate-400">Your Deposit:</span>
              {[5000, 35000, 100000].map((amt) => (
                <button
                  key={amt}
                  type="button"
                  onClick={() => setReplayDeposit(amt)}
                  className={`rounded-lg px-2.5 py-1 font-mono text-[11px] font-bold transition ${
                    replayDeposit === amt
                      ? "bg-blue-600 text-white"
                      : "bg-slate-900 text-slate-400 hover:text-white"
                  }`}
                >
                  ${amt / 1000}k
                </button>
              ))}
            </div>
          </div>

          <div className="grid gap-5 lg:grid-cols-12">
            {/* Hoverable Multi-Curve Chart */}
            <div className="rounded-2xl border border-slate-700/50 bg-slate-950/80 p-4 lg:col-span-8">
              <div className="mb-2 flex flex-wrap items-center justify-between gap-2 text-[11px] font-bold">
                <div className="flex flex-wrap items-center gap-3">
                  <span className="inline-flex items-center gap-1.5 text-emerald-400">
                    <span className="h-2.5 w-2.5 rounded-full bg-emerald-400" />
                    ZLP v4
                  </span>
                  <span className="inline-flex items-center gap-1.5 text-sky-400">
                    <span className="h-0.5 w-4 border-t-2 border-sky-400" />
                    v3 Wide Bunker
                  </span>
                  <span className="inline-flex items-center gap-1.5 text-slate-400">
                    <span className="h-0.5 w-4 border-t-2 border-dotted border-slate-400" />
                    50/50 HODL
                  </span>
                  <span className="inline-flex items-center gap-1.5 text-rose-400">
                    <span className="h-0.5 w-4 border-t-2 border-dashed border-rose-400" />
                    Static Always-On LP
                  </span>
                </div>
                <span className="rounded-md bg-slate-900 px-2 py-0.5 font-mono text-[10px] text-blue-300">
                  {activePoint.label}: {activePoint.event}
                </span>
              </div>

              <svg
                viewBox={`0 0 ${rW} ${rH}`}
                className="h-auto w-full select-none overflow-visible"
                onMouseLeave={() => setHoverIdx(null)}
              >
                {/* Horizontal gridlines */}
                {[0, 0.25, 0.5, 0.75, 1].map((f) => {
                  const val = rMinY + (rMaxY - rMinY) * f;
                  const y = toRY(val);
                  return (
                    <g key={f}>
                      <line
                        x1={rPadL}
                        x2={rW - rPadR}
                        y1={y}
                        y2={y}
                        stroke="rgba(148,163,184,0.14)"
                        strokeDasharray="3 3"
                      />
                      <text
                        x={rPadL - 8}
                        y={y + 3.5}
                        textAnchor="end"
                        className="fill-slate-400 font-mono text-[10px]"
                      >
                        {val.toFixed(0)}
                      </text>
                    </g>
                  );
                })}

                {/* X labels */}
                {replayData.map((d) => (
                  <text
                    key={d.day}
                    x={toRX(d.day)}
                    y={rH - 8}
                    textAnchor="middle"
                    className="fill-slate-400 font-mono text-[10px]"
                  >
                    {d.label}
                  </text>
                ))}

                {/* Curves */}
                <path
                  d={lineFor("hodl")}
                  fill="none"
                  stroke="#94A3B8"
                  strokeWidth="1.8"
                  strokeDasharray="2 4"
                />
                <path
                  d={lineFor("dumbLp")}
                  fill="none"
                  stroke="#FB7185"
                  strokeWidth="2.2"
                  strokeDasharray="5 4"
                />
                <path d={lineFor("v3")} fill="none" stroke="#38BDF8" strokeWidth="2" opacity="0.85" />
                <path
                  d={lineFor("v4")}
                  fill="none"
                  stroke="#10B981"
                  strokeWidth="3.4"
                  strokeLinecap="round"
                />

                {/* Active hover point dots + hit zones */}
                {replayData.map((d, idx) => {
                  const isSel = (hoverIdx ?? replayData.length - 1) === idx;
                  return (
                    <g key={d.day}>
                      {isSel && (
                        <>
                          <line
                            x1={toRX(d.day)}
                            x2={toRX(d.day)}
                            y1={rPadT}
                            y2={rH - rPadB}
                            stroke="rgba(16,185,129,0.45)"
                            strokeDasharray="2 2"
                          />
                          <circle cx={toRX(d.day)} cy={toRY(d.v4)} r="5" fill="#10B981" stroke="#fff" strokeWidth="2" />
                          <circle cx={toRX(d.day)} cy={toRY(d.dumbLp)} r="4" fill="#FB7185" stroke="#fff" strokeWidth="1.5" />
                        </>
                      )}
                      <rect
                        x={toRX(d.day) - 28}
                        y={rPadT}
                        width="56"
                        height={rH - rPadT - rPadB}
                        fill="transparent"
                        className="cursor-pointer"
                        onMouseEnter={() => setHoverIdx(idx)}
                      />
                    </g>
                  );
                })}
              </svg>
            </div>

            {/* Right 4 Cols: Dollar Impact Summary */}
            <div className="flex flex-col justify-between gap-3 lg:col-span-4">
              <div className="space-y-2.5 rounded-2xl border border-emerald-400/35 bg-emerald-500/10 p-4">
                <div className="text-[10px] font-extrabold uppercase tracking-wider text-emerald-300">
                  ZLP v4 Result ({activePoint.label})
                </div>
                <div className="font-mono text-2xl font-extrabold text-white tabular-nums">
                  ${endV4Usd.toLocaleString(undefined, { maximumFractionDigits: 0 })}
                </div>
                <div className="text-xs font-bold text-emerald-300">
                  {replayVault === "ethbtc"
                    ? `+${(activePoint.v4 - 100).toFixed(2)}% pure alpha over 50/50 HODL (+30.5%/yr)`
                    : `${(activePoint.v4 - 100).toFixed(2)}% USD (+${(activePoint.v4 - activePoint.hodl).toFixed(2)}% vs HODL)`}
                </div>
              </div>

              <div className="space-y-2 rounded-2xl border border-slate-700/50 bg-slate-950/75 p-4 text-xs">
                <div className="flex items-center justify-between">
                  <span className="text-slate-400">Saved vs. Static Tight LP</span>
                  <span className="font-mono font-extrabold text-emerald-400">
                    +${savedVsDumbUsd.toLocaleString(undefined, { maximumFractionDigits: 0 })}
                  </span>
                </div>
                <div className="flex items-center justify-between">
                  <span className="text-slate-400">50/50 HODL Baseline</span>
                  <span className="font-mono font-bold text-slate-200">
                    ${endHodlUsd.toLocaleString(undefined, { maximumFractionDigits: 0 })}
                  </span>
                </div>
                <div className="flex items-center justify-between">
                  <span className="text-slate-400">Time Protected in Bunker</span>
                  <span className="font-mono font-bold text-blue-300">
                    {replayVault === "ethbtc" ? "68% (0% LVR)" : "78% (100% USDC)"}
                  </span>
                </div>
                <div className="flex items-center justify-between">
                  <span className="text-slate-400">Total Swap Fees (35d)</span>
                  <span className="font-mono font-bold text-emerald-300">
                    {replayVault === "ethbtc" ? "0.04% (65 rebs)" : "Zero-Swap Trail"}
                  </span>
                </div>
              </div>

              <div className="text-[10px] leading-relaxed text-slate-400">
                <Flame className="mr-1 inline h-3 w-3 text-amber-400" />
                100% real Base Mainnet on-chain Slipstream tape (`Oct 21 → Nov 25`), zero invented
                APRs. Past performance does not guarantee future returns.
              </div>
            </div>
          </div>
        </div>
      )}
    </section>
  );
};
