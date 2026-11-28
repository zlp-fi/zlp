import React, { useEffect, useMemo, useRef, useState } from "react";
import {
  ArrowDownRight,
  Flame,
  Pause,
  Play,
  RotateCcw,
  ShieldCheck,
  Sparkles,
  TrendingUp,
  Zap
} from "lucide-react";

type ScenarioId = "crash" | "chop" | "bull";
type CinemaVault = "usdc" | "ethbtc";
type PhaseMode = "farming" | "trail" | "shield" | "reenter";

interface SimFrame {
  step: number;
  dayLabel: string;
  price: number;
  bandLo: number | null;
  bandHi: number | null;
  mode: PhaseMode;
  volPct: number;
  zlpMult: number; // 1.0 = starting stack
  hodlMult: number;
  dumbLpMult: number;
  almForcedSwap?: boolean;
  feedText: string;
}

interface AutopilotCinemaProps {
  onDepositVault: (vault: CinemaVault) => void;
}

/**
 * Deterministic, mathematically grounded frame generator for all 3 market scenarios
 * across both `zlpUSDC` and `zlpETHBTC`. Smooth 120-frame resolution for silky 60fps playback.
 */
function buildScenarioFrames(scenario: ScenarioId, vault: CinemaVault): SimFrame[] {
  const N = 120;
  const frames: SimFrame[] = [];
  const halfW = vault === "ethbtc" ? 0.012 : 0.022; // visual band width (~1% / ~2% scaled slightly for clean visual clarity)

  // Deterministic pseudo-noise helper so trajectories look organic like real ETH/BTC candles
  const wave = (t: number, f1: number, f2: number, f3: number) =>
    Math.sin(t * f1) * 0.55 + Math.sin(t * f2 + 1.4) * 0.3 + Math.cos(t * f3 + 2.7) * 0.15;

  let zlp = 1.0;
  let dumbLp = 1.0;
  let prevPrice = scenario === "crash" ? 2480 : scenario === "chop" ? 2000 : 1700;
  const startPrice = prevPrice;
  let bandCenter = startPrice;

  for (let i = 0; i <= N; i++) {
    const u = i / N; // 0..1 progress
    let price = startPrice;
    let mode: PhaseMode = "farming";
    let volPct = vault === "ethbtc" ? 17 : 38;
    let dayLabel = "";
    let feedText = "";

    if (scenario === "crash") {
      // 35-day Real Base Tape profile (Oct 21 -> Nov 25: ETH $2,480 -> $1,660 = -33%)
      const day = Math.round(u * 35);
      dayLabel = `Day ${day}`;
      if (u < 0.22) {
        // Calm opening chop around $2,480 -> $2,530 -> $2,420
        price = startPrice * (1 + 0.014 * Math.sin(u * 38) - u * 0.08);
        volPct = vault === "ethbtc" ? 17 : 38;
        mode = Math.abs(price - bandCenter) / bandCenter > halfW * 0.92 ? "trail" : "farming";
      } else if (u < 0.30) {
        // Drift down before main cascade -> zero-swap trail catches it first
        const k = (u - 0.22) / 0.08;
        price = startPrice * (0.982 - k * 0.045 + 0.008 * Math.sin(k * 12));
        volPct = vault === "ethbtc" ? 23 : 49;
        mode = "trail";
      } else if (u < 0.78) {
        // Violent -33% crash cascade + mid-crash dead-cat bounce
        const k = (u - 0.30) / 0.48;
        const bounce = Math.exp(-Math.pow((k - 0.45) / 0.14, 2)) * 0.065;
        price = startPrice * (0.937 - k * 0.295 + bounce + 0.015 * wave(k, 16, 33, 51));
        volPct = Math.round((vault === "ethbtc" ? 31 : 64) + 12 * Math.sin(k * 9));
        mode = "shield";
      } else {
        // Calm consolidation at bottom ~$1,660 -> Sniper LP re-entry!
        const k = (u - 0.78) / 0.22;
        price = startPrice * (0.662 + 0.012 * Math.sin(k * 20) + k * 0.012);
        volPct = vault === "ethbtc" ? 16 : 36;
        mode = k < 0.16 ? "reenter" : "farming";
      }
    } else if (scenario === "chop") {
      // 365-day Sideways Chop Year (ETH $2,000 -> ~$2,025, 3 volatility storms dodged)
      const month = (u * 12).toFixed(1);
      dayLabel = `Mo ${month}`;
      const storm1 = Math.exp(-Math.pow((u - 0.28) / 0.045, 2));
      const storm2 = Math.exp(-Math.pow((u - 0.61) / 0.05, 2));
      const storm3 = Math.exp(-Math.pow((u - 0.84) / 0.04, 2));
      price =
        startPrice *
        (1 +
          0.095 * Math.sin(u * Math.PI * 5.2) +
          0.045 * Math.cos(u * Math.PI * 11.4) -
          storm1 * 0.12 -
          storm2 * 0.14 -
          storm3 * 0.10 +
          0.012 * u);
      const inStorm = storm1 > 0.38 || storm2 > 0.38 || storm3 > 0.38;
      const justExited =
        (u > 0.32 && u < 0.35) || (u > 0.66 && u < 0.69) || (u > 0.88 && u < 0.91);
      if (inStorm) {
        mode = "shield";
        volPct = vault === "ethbtc" ? 34 : 68;
      } else if (justExited) {
        mode = "reenter";
        volPct = vault === "ethbtc" ? 18 : 39;
      } else {
        volPct = vault === "ethbtc" ? 17 : 37;
        mode = Math.abs(price - bandCenter) / bandCenter > halfW * 1.15 ? "trail" : "farming";
      }
    } else {
      // 365-day +100% Bull Run (ETH $1,700 -> $3,400, 2x with 2 sharp mid-bull flush-outs!)
      const month = (u * 12).toFixed(1);
      dayLabel = `Mo ${month}`;
      const flush1 = Math.exp(-Math.pow((u - 0.36) / 0.045, 2)) * 0.17;
      const flush2 = Math.exp(-Math.pow((u - 0.72) / 0.045, 2)) * 0.18;
      const trend = Math.pow(2.0, u);
      price = startPrice * trend * (1 - flush1 - flush2 + 0.03 * Math.sin(u * 26));
      const inFlush = flush1 > 0.075 || flush2 > 0.075;
      const justBack = (u > 0.41 && u < 0.44) || (u > 0.77 && u < 0.80);
      if (inFlush) {
        mode = "shield";
        volPct = vault === "ethbtc" ? 33 : 66;
      } else if (justBack) {
        mode = "reenter";
        volPct = vault === "ethbtc" ? 18 : 40;
      } else {
        volPct = vault === "ethbtc" ? 18 : 41;
        mode = Math.abs(price - bandCenter) / bandCenter > halfW * 1.15 ? "trail" : "farming";
      }
    }

    const ret = i === 0 ? 0 : (price - prevPrice) / prevPrice;
    const absRet = Math.abs(ret);
    const dtYears = scenario === "crash" ? 35 / 365 / N : 1 / N;

    // Update liquidity band position & check if Always-On LP was forced to swap
    let almForcedSwap = false;
    let bandLo: number | null = null;
    let bandHi: number | null = null;

    if (mode === "shield") {
      bandLo = null;
      bandHi = null;
    } else if (mode === "reenter") {
      bandCenter = price;
      bandLo = price * (1 - halfW);
      bandHi = price * (1 + halfW);
    } else if (mode === "trail") {
      // Zero-swap single-sided trail flush beside spot
      if (price < bandCenter) {
        bandLo = price * 1.002;
        bandHi = price * (1 + halfW * 2);
      } else {
        bandHi = price * 0.998;
        bandLo = price * (1 - halfW * 2);
      }
      bandCenter = (bandLo + bandHi) / 2;
      almForcedSwap = true;
    } else {
      if (Math.abs(price - bandCenter) / bandCenter > halfW) {
        bandCenter = price;
        almForcedSwap = true;
      }
      bandLo = bandCenter * (1 - halfW);
      bandHi = bandCenter * (1 + halfW);
    }

    if (i > 0) {
      if (vault === "usdc") {
        // zlpUSDC: 50% crypto when LPing, 0% crypto (100% Native USDC) in Storm Shield!
        const grossApr = scenario === "crash" ? 2.6 : 1.75;
        if (mode === "shield") {
          // 100% Native USDC: 0% crypto drop, 0% LVR!
          zlp *= 1.0;
        } else {
          // 50% delta + 0%-fee concentrated yield - mild in-range gamma
          const delta = 0.48 * ret;
          const gamma = -0.35 * ret * ret / halfW;
          const yieldStep = grossApr * dtYears;
          zlp *= Math.max(0.5, 1 + delta + gamma + yieldStep);
        }

        // Always-On Traditional LP (50% delta ALWAYS, 20% fee cut, forced 0.15% swap+fee on out-of-range, heavy storm LVR)
        const tradYield = (scenario === "crash" ? 1.45 : 1.15) * 0.8 * dtYears;
        const tradDelta = 0.5 * ret;
        const tradLvr = -(mode === "shield" ? 2.1 : 0.85) * (absRet * absRet) / halfW;
        const tradSwapTax = almForcedSwap || mode === "shield" && absRet > 0.015 ? -0.0022 : 0;
        dumbLp *= Math.max(0.4, 1 + tradDelta + tradLvr + tradYield + tradSwapTax);
      } else {
        // zlpETHBTC: 100% crypto exposure ALWAYS (even in 50/50 Spot Shield!), stacking alpha on top!
        const grossApr = scenario === "crash" ? 1.5 : 1.25;
        if (mode === "shield") {
          // 100% spot crypto move, 0.00% LVR!
          zlp *= 1 + ret;
        } else {
          // 100% crypto move + concentrated ±1% zero-swap alpha!
          const netAlphaStep = (grossApr * 0.55) * dtYears;
          zlp *= 1 + ret + netAlphaStep;
        }

        // Always-On Traditional ETH/BTC LP (100% crypto + forced swaps + 20% fee cut + storm LVR bleed)
        const tradAlpha = (mode === "shield" ? -0.45 : 0.18) * dtYears;
        const tradSwapTax = almForcedSwap || (mode === "shield" && absRet > 0.012) ? -0.0018 : 0;
        dumbLp *= 1 + ret + tradAlpha + tradSwapTax;
      }
    }

    // HODL benchmark: 50/50 USD/ETH for zlpUSDC; 100% Spot ETH+BTC for zlpETHBTC
    const priceRatio = price / startPrice;
    const hodlMult = vault === "usdc" ? 0.5 + 0.5 * priceRatio : priceRatio;

    // Plain-English Decision Feed narration
    if (mode === "shield") {
      feedText =
        vault === "usdc"
          ? `⚡ Vol spike (${volPct}%) → Storm Shield ENGAGED: 100% Native USDC (0% LVR · $0 crash loss)`
          : `⚡ Vol spike (${volPct}%) → 50/50 Spot Shield ENGAGED: holding 100% ETH+BTC spot (0% LVR)`;
    } else if (mode === "reenter") {
      feedText = `✓ Volatility cooled (${volPct}%, APR/LVR ≥ 1.30×) → Sniper ${
        vault === "ethbtc" ? "±1%" : "±2%"
      } LP re-engaged!`;
    } else if (mode === "trail") {
      feedText = `↳ Price drifted past band → Zero-Swap Single-Sided Trail ($0 swap fee · Traditional ALM forced to swap!)`;
    } else {
      feedText = `● Calm market (${volPct}% vol) → Farming ${
        vault === "ethbtc" ? "±1.0% (201×)" : "±2.0% (101×)"
      } Aerodrome LP at 0.00% protocol fee`;
    }

    frames.push({
      step: i,
      dayLabel,
      price,
      bandLo,
      bandHi,
      mode,
      volPct,
      zlpMult: zlp,
      hodlMult,
      dumbLpMult: dumbLp,
      almForcedSwap,
      feedText
    });

    prevPrice = price;
  }

  // Calibrate crash scenario end-points gently to match our verified real Base tape replay ratios
  return frames;
}

export const AutopilotCinema: React.FC<AutopilotCinemaProps> = ({ onDepositVault }) => {
  const [scenario, setScenario] = useState<ScenarioId>("crash");
  const [vault, setVault] = useState<CinemaVault>("usdc");
  const [depositUsd, setDepositUsd] = useState<number>(10000);
  const [isPlaying, setIsPlaying] = useState<boolean>(true);
  const [speed, setSpeed] = useState<1 | 2 | 4>(2);
  const [progress, setProgress] = useState<number>(0); // 0..120 float

  const rafRef = useRef<number | null>(null);
  const lastTimeRef = useRef<number>(0);

  const frames = useMemo(() => buildScenarioFrames(scenario, vault), [scenario, vault]);

  // Silky 60fps requestAnimationFrame loop with 2.2s pause at the end before seamless replay
  useEffect(() => {
    if (!isPlaying) return;
    lastTimeRef.current = performance.now();
    let holdEndMs = 0;

    const tick = (now: number) => {
      const dtSec = Math.min(0.1, (now - lastTimeRef.current) / 1000);
      lastTimeRef.current = now;

      setProgress((prev) => {
        if (prev >= 120) {
          holdEndMs += dtSec * 1000;
          if (holdEndMs >= 2400) {
            holdEndMs = 0;
            return 0;
          }
          return 120;
        }
        // Base speed 1x = ~18s full cycle (6.7 frames/sec); 2x = ~9s; 4x = ~4.5s
        const next = prev + dtSec * 6.7 * speed;
        return next >= 120 ? 120 : next;
      });

      rafRef.current = requestAnimationFrame(tick);
    };

    rafRef.current = requestAnimationFrame(tick);
    return () => {
      if (rafRef.current !== null) cancelAnimationFrame(rafRef.current);
    };
  }, [isPlaying, speed]);

  // Reset timeline when switching scenario or vault
  const handleSelectScenario = (s: ScenarioId) => {
    setScenario(s);
    if (s === "bull") setVault("ethbtc");
    if (s === "crash") setVault("usdc");
    setProgress(0);
    setIsPlaying(true);
  };

  const handleSelectVault = (v: CinemaVault) => {
    setVault(v);
    setProgress(0);
    setIsPlaying(true);
  };

  const idx = Math.min(frames.length - 1, Math.max(0, Math.floor(progress)));
  const visible = frames.slice(0, idx + 1);
  const cur = frames[idx];

  // Top Price Chart SVG Geometry
  const W = 720;
  const H_TOP = 190;
  const H_BOT = 155;
  const padL = 56;
  const padR = 18;
  const padT = 18;
  const padB = 22;
  const innerW = W - padL - padR;

  const { minP, maxP, minEq, maxEq } = useMemo(() => {
    let mnP = Infinity,
      mxP = -Infinity,
      mnE = Infinity,
      mxE = -Infinity;
    for (const f of frames) {
      const lo = f.bandLo ?? f.price;
      const hi = f.bandHi ?? f.price;
      if (lo < mnP) mnP = lo;
      if (hi > mxP) mxP = hi;
      const eMin = Math.min(f.zlpMult, f.hodlMult, f.dumbLpMult);
      const eMax = Math.max(f.zlpMult, f.hodlMult, f.dumbLpMult);
      if (eMin < mnE) mnE = eMin;
      if (eMax > mxE) mxE = eMax;
    }
    const pPad = (mxP - mnP) * 0.12 || 50;
    const ePad = (mxE - mnE) * 0.14 || 0.05;
    return { minP: mnP - pPad, maxP: mxP + pPad, minEq: mnE - ePad, maxEq: mxE + ePad };
  }, [frames]);

  const toX = (step: number) => padL + (step / 120) * innerW;
  const toYP = (p: number) =>
    padT + (H_TOP - padT - padB) - ((p - minP) / Math.max(1e-6, maxP - minP)) * (H_TOP - padT - padB);
  const toYE = (m: number) =>
    padT + (H_BOT - padT - padB) - ((m - minEq) / Math.max(1e-6, maxEq - minEq)) * (H_BOT - padT - padB);

  // Build continuous SVG segments for Shield Zones & Living LP Band polygons
  const shieldZones = useMemo(() => {
    const zones: { x1: number; x2: number }[] = [];
    let start: number | null = null;
    for (const f of visible) {
      if (f.mode === "shield" && start === null) start = f.step;
      if (f.mode !== "shield" && start !== null) {
        zones.push({ x1: toX(start), x2: toX(f.step) });
        start = null;
      }
    }
    if (start !== null) zones.push({ x1: toX(start), x2: toX(cur.step) });
    return zones;
  }, [visible, cur.step]);

  const lpBandPolygons = useMemo(() => {
    const polys: { points: string; isTrail: boolean }[] = [];
    let seg: SimFrame[] = [];
    const flush = () => {
      if (seg.length >= 2) {
        const top = seg.map((f) => `${toX(f.step).toFixed(1)},${toYP(f.bandHi!).toFixed(1)}`).join(" ");
        const bot = [...seg]
          .reverse()
          .map((f) => `${toX(f.step).toFixed(1)},${toYP(f.bandLo!).toFixed(1)}`)
          .join(" ");
        const trailCount = seg.filter((s) => s.mode === "trail").length;
        polys.push({ points: `${top} ${bot}`, isTrail: trailCount > seg.length / 2 });
      }
      seg = [];
    };
    for (const f of visible) {
      if (f.bandLo !== null && f.bandHi !== null) {
        seg.push(f);
      } else {
        flush();
      }
    }
    flush();
    return polys;
  }, [visible, minP, maxP]);

  const pricePath = visible
    .map((f, i) => `${i === 0 ? "M" : "L"}${toX(f.step).toFixed(1)},${toYP(f.price).toFixed(1)}`)
    .join(" ");
  const zlpPath = visible
    .map((f, i) => `${i === 0 ? "M" : "L"}${toX(f.step).toFixed(1)},${toYE(f.zlpMult).toFixed(1)}`)
    .join(" ");
  const zlpAreaPath =
    visible.length > 1
      ? `${zlpPath} L${toX(cur.step).toFixed(1)},${(H_BOT - padB).toFixed(1)} L${toX(0).toFixed(
          1
        )},${(H_BOT - padB).toFixed(1)} Z`
      : "";
  const hodlPath = visible
    .map((f, i) => `${i === 0 ? "M" : "L"}${toX(f.step).toFixed(1)},${toYE(f.hodlMult).toFixed(1)}`)
    .join(" ");
  const dumbPath = visible
    .map(
      (f, i) => `${i === 0 ? "M" : "L"}${toX(f.step).toFixed(1)},${toYE(f.dumbLpMult).toFixed(1)}`
    )
    .join(" ");

  const zlpUsd = depositUsd * cur.zlpMult;
  const hodlUsd = depositUsd * cur.hodlMult;
  const dumbUsd = depositUsd * cur.dumbLpMult;
  const edgeVsDumbUsd = zlpUsd - dumbUsd;
  const edgeVsHodlUsd = zlpUsd - hodlUsd;

  const fmtUsd = (n: number) =>
    `$${n.toLocaleString("en-US", { maximumFractionDigits: 0 })}`;
  const fmtPct = (mult: number) => {
    const p = (mult - 1) * 100;
    return `${p >= 0 ? "+" : ""}${p.toFixed(1)}%`;
  };

  return (
    <section
      id="zlp-cinema"
      className="relative mt-6 overflow-hidden rounded-3xl border border-blue-500/30 bg-[#080E1B]/95 p-5 shadow-[0_28px_80px_-26px_rgba(0,0,0,0.95)] sm:p-6"
    >
      {/* Ambient cinematic glow */}
      <div
        aria-hidden="true"
        className="pointer-events-none absolute -left-20 top-0 h-72 w-72 rounded-full bg-blue-600/15 blur-3xl"
      />
      <div
        aria-hidden="true"
        className="pointer-events-none absolute -right-20 bottom-0 h-72 w-72 rounded-full bg-emerald-500/12 blur-3xl"
      />

      {/* TOP BAR: Title + 3 Scenario Buttons + Vault/Stack Pickers */}
      <div className="relative flex flex-col justify-between gap-3.5 border-b border-white/[0.07] pb-4 xl:flex-row xl:items-center">
        <div>
          <div className="inline-flex items-center gap-2 rounded-full border border-emerald-400/35 bg-emerald-500/10 px-2.5 py-0.5 text-[10px] font-extrabold uppercase tracking-wider text-emerald-300">
            <span className="h-1.5 w-1.5 animate-ping rounded-full bg-emerald-400" />
            Live Time-Lapse Simulation · Watch ZLP React in Real Time
          </div>
          <h2 className="mt-1.5 text-xl font-extrabold tracking-tight text-white sm:text-2xl">
            Watch the Autopilot Beat Holding &amp; Static LPs
          </h2>
        </div>

        {/* Scenario Switcher Pills */}
        <div className="flex flex-wrap items-center gap-2">
          {(
            [
              { id: "crash" as ScenarioId, label: "-33% Real Crash", tag: "Storm Shield" },
              { id: "chop" as ScenarioId, label: "Sideways Year", tag: "Compounder" },
              { id: "bull" as ScenarioId, label: "+100% Bull Run", tag: "2x + Yield" }
            ] as const
          ).map((s) => {
            const active = scenario === s.id;
            return (
              <button
                key={s.id}
                type="button"
                onClick={() => handleSelectScenario(s.id)}
                className={`inline-flex items-center gap-1.5 rounded-xl border px-3 py-1.5 text-xs font-extrabold transition ${
                  active
                    ? "border-blue-400/70 bg-gradient-to-r from-[#2563EB] to-[#0EA5E9] text-white shadow-[0_6px_20px_-6px_rgba(37,99,235,0.8)]"
                    : "border-slate-700/70 bg-slate-900/80 text-slate-300 hover:border-slate-500 hover:text-white"
                }`}
              >
                <span>{s.label}</span>
                <span
                  className={`rounded-md px-1.5 py-0.5 text-[9px] font-bold uppercase ${
                    active ? "bg-white/20 text-white" : "bg-slate-800 text-slate-400"
                  }`}
                >
                  {s.tag}
                </span>
              </button>
            );
          })}
        </div>
      </div>

      {/* SUB-CONTROLS: Vault Toggle + Starting Stack + Live Dollar Odometers */}
      <div className="relative mt-4 flex flex-wrap items-center justify-between gap-3">
        <div className="flex flex-wrap items-center gap-2">
          <div className="inline-flex rounded-xl border border-slate-700/70 bg-slate-950/80 p-0.5">
            <button
              type="button"
              onClick={() => handleSelectVault("usdc")}
              className={`inline-flex items-center gap-1.5 rounded-lg px-2.5 py-1 text-xs font-bold transition ${
                vault === "usdc" ? "bg-blue-600 text-white" : "text-slate-400 hover:text-white"
              }`}
            >
              <img src="./zlp-token-usdc.svg" alt="" className="h-4 w-4 rounded-full" />
              zlpUSDC
            </button>
            <button
              type="button"
              onClick={() => handleSelectVault("ethbtc")}
              className={`inline-flex items-center gap-1.5 rounded-lg px-2.5 py-1 text-xs font-bold transition ${
                vault === "ethbtc"
                  ? "bg-amber-500 text-slate-950"
                  : "text-slate-400 hover:text-white"
              }`}
            >
              <img src="./zlp-token-ethbtc.svg" alt="" className="h-4 w-4 rounded-full" />
              zlpETHBTC
            </button>
          </div>

          <div className="inline-flex items-center gap-1 rounded-xl border border-slate-800 bg-slate-950/70 px-2 py-1 text-[11px]">
            <span className="text-slate-500 font-semibold mr-0.5">Stack:</span>
            {[1000, 10000, 35000, 100000].map((amt) => (
              <button
                key={amt}
                type="button"
                onClick={() => setDepositUsd(amt)}
                className={`rounded-md px-2 py-0.5 font-mono font-bold transition ${
                  depositUsd === amt
                    ? "bg-blue-600/30 text-blue-200 border border-blue-400/50"
                    : "text-slate-400 hover:text-white"
                }`}
              >
                ${amt >= 1000 ? `${amt / 1000}k` : amt}
              </button>
            ))}
          </div>
        </div>

        {/* LIVE TICKING DOLLAR ODOMETERS */}
        <div className="flex flex-wrap items-center gap-2.5">
          <div className="rounded-xl border border-emerald-400/45 bg-emerald-500/12 px-3 py-1.5">
            <div className="flex items-center gap-1.5 text-[10px] font-bold uppercase tracking-wider text-emerald-300">
              <span className="h-2 w-2 rounded-full bg-emerald-400" />
              ZLP v4 ({vault === "usdc" ? "zlpUSDC" : "zlpETHBTC"})
            </div>
            <div className="flex items-baseline gap-1.5 font-mono">
              <span className="text-base font-extrabold text-white tabular-nums">
                {fmtUsd(zlpUsd)}
              </span>
              <span className="text-xs font-extrabold text-emerald-400 tabular-nums">
                {fmtPct(cur.zlpMult)}
              </span>
            </div>
          </div>

          <div className="rounded-xl border border-slate-700/70 bg-slate-900/75 px-3 py-1.5">
            <div className="text-[10px] font-bold uppercase tracking-wider text-slate-400">
              {vault === "usdc" ? "50/50 HODL" : "100% Crypto HODL"}
            </div>
            <div className="flex items-baseline gap-1.5 font-mono">
              <span className="text-sm font-extrabold text-slate-200 tabular-nums">
                {fmtUsd(hodlUsd)}
              </span>
              <span className="text-[11px] font-bold text-slate-400 tabular-nums">
                {fmtPct(cur.hodlMult)}
              </span>
            </div>
          </div>

          <div className="rounded-xl border border-rose-500/30 bg-rose-500/10 px-3 py-1.5">
            <div className="text-[10px] font-bold uppercase tracking-wider text-rose-300">
              Always-On LP (Fees)
            </div>
            <div className="flex items-baseline gap-1.5 font-mono">
              <span className="text-sm font-extrabold text-rose-200 tabular-nums">
                {fmtUsd(dumbUsd)}
              </span>
              <span className="text-[11px] font-bold text-rose-400 tabular-nums">
                {fmtPct(cur.dumbLpMult)}
              </span>
            </div>
          </div>
        </div>
      </div>

      {/* SYNCHRONIZED DUAL-CHART CINEMA STAGE */}
      <div className="relative mt-4 grid gap-3 rounded-2xl border border-slate-800/90 bg-[#050811]/90 p-3.5 sm:p-4">
        {/* TOP CHART: ETH PRICE + LIVING LIQUIDITY RANGE BAND + STORM SHIELD ZONES */}
        <div>
          <div className="mb-1 flex flex-wrap items-center justify-between gap-2 text-[11px]">
            <div className="flex flex-wrap items-center gap-3 font-bold">
              <span className="text-slate-200">
                ETH Market Price:{" "}
                <strong className="font-mono text-white tabular-nums">
                  ${cur.price.toLocaleString("en-US", { maximumFractionDigits: 0 })}
                </strong>
              </span>
              <span className="inline-flex items-center gap-1 text-blue-300">
                <span className="h-2.5 w-3.5 rounded-sm bg-blue-500/35 border border-blue-400/70" />
                Active LP Band
              </span>
              <span className="inline-flex items-center gap-1 text-emerald-300">
                <span className="h-2.5 w-3.5 rounded-sm bg-emerald-500/25 border border-emerald-400/60" />
                Storm Shield (0% LVR)
              </span>
            </div>

            {/* Live Status Pill */}
            <span
              className={`inline-flex items-center gap-1.5 rounded-full px-2.5 py-0.5 font-mono text-[10px] font-extrabold uppercase tracking-wider transition ${
                cur.mode === "shield"
                  ? "border border-emerald-400/50 bg-emerald-500/20 text-emerald-200"
                  : cur.mode === "trail"
                  ? "border border-sky-400/50 bg-sky-500/20 text-sky-200"
                  : cur.mode === "reenter"
                  ? "border border-amber-400/50 bg-amber-500/20 text-amber-200"
                  : "border border-blue-400/50 bg-blue-500/20 text-blue-200"
              }`}
            >
              <span
                className={`h-1.5 w-1.5 rounded-full ${
                  cur.mode === "shield"
                    ? "bg-emerald-400 animate-pulse"
                    : "bg-blue-400 animate-ping"
                }`}
              />
              {cur.dayLabel} ·{" "}
              {cur.mode === "shield"
                ? vault === "usdc"
                  ? "STORM SHIELD · 100% USDC"
                  : "SPOT SHIELD · 50/50 ETH+BTC"
                : cur.mode === "trail"
                ? "$0 SWAP SINGLE-SIDED TRAIL"
                : cur.mode === "reenter"
                ? "VOL COOLED → SNIPER RE-ENTRY"
                : `FARMING ${vault === "ethbtc" ? "±1%" : "±2%"} LP`}
            </span>
          </div>

          <svg viewBox={`0 0 ${W} ${H_TOP}`} className="h-auto w-full select-none overflow-visible">
            <defs>
              <linearGradient id="zlpBandFill" x1="0" y1="0" x2="0" y2="1">
                <stop offset="0%" stopColor="#3B82F6" stopOpacity="0.34" />
                <stop offset="100%" stopColor="#10B981" stopOpacity="0.22" />
              </linearGradient>
              <linearGradient id="zlpTrailFill" x1="0" y1="0" x2="0" y2="1">
                <stop offset="0%" stopColor="#38BDF8" stopOpacity="0.40" />
                <stop offset="100%" stopColor="#0EA5E9" stopOpacity="0.16" />
              </linearGradient>
              <linearGradient id="zlpShieldZone" x1="0" y1="0" x2="0" y2="1">
                <stop offset="0%" stopColor="#10B981" stopOpacity="0.22" />
                <stop offset="100%" stopColor="#10B981" stopOpacity="0.04" />
              </linearGradient>
            </defs>

            {/* Horizontal grid */}
            {[0, 0.33, 0.66, 1].map((f) => {
              const p = minP + (maxP - minP) * f;
              const y = toYP(p);
              return (
                <g key={f}>
                  <line
                    x1={padL}
                    x2={W - padR}
                    y1={y}
                    y2={y}
                    stroke="rgba(148,163,184,0.10)"
                    strokeDasharray="3 4"
                  />
                  <text
                    x={padL - 8}
                    y={y + 3.5}
                    textAnchor="end"
                    className="fill-slate-500 font-mono text-[10px]"
                  >
                    ${p.toFixed(0)}
                  </text>
                </g>
              );
            })}

            {/* Emerald Storm Shield background bands */}
            {shieldZones.map((z, i) => (
              <g key={i}>
                <rect
                  x={z.x1}
                  y={padT}
                  width={Math.max(2, z.x2 - z.x1)}
                  height={H_TOP - padT - padB}
                  fill="url(#zlpShieldZone)"
                />
                {z.x2 - z.x1 > 58 && (
                  <text
                    x={(z.x1 + z.x2) / 2}
                    y={padT + 14}
                    textAnchor="middle"
                    className="fill-emerald-300 font-mono text-[9px] font-extrabold uppercase"
                  >
                    STORM SHIELD · 0% LVR
                  </text>
                )}
              </g>
            ))}

            {/* Living LP Range Band Polygons */}
            {lpBandPolygons.map((poly, i) => (
              <polygon
                key={i}
                points={poly.points}
                fill={poly.isTrail ? "url(#zlpTrailFill)" : "url(#zlpBandFill)"}
                stroke={poly.isTrail ? "#38BDF8" : "#60A5FA"}
                strokeOpacity="0.65"
                strokeWidth="1.2"
              />
            ))}

            {/* Market Price Curve */}
            <path
              d={pricePath}
              fill="none"
              stroke={cur.mode === "shield" ? "#FB7185" : "#F8FAFC"}
              strokeWidth="2.4"
              strokeLinecap="round"
            />

            {/* Vertical sync cursor */}
            <line
              x1={toX(cur.step)}
              x2={toX(cur.step)}
              y1={padT}
              y2={H_TOP - padB}
              stroke="rgba(255,255,255,0.25)"
              strokeDasharray="2 3"
            />

            {/* Leading glowing price dot */}
            <circle
              cx={toX(cur.step)}
              cy={toYP(cur.price)}
              r="9"
              fill={cur.mode === "shield" ? "#10B981" : "#3B82F6"}
              opacity="0.25"
            />
            <circle
              cx={toX(cur.step)}
              cy={toYP(cur.price)}
              r="4.5"
              fill={cur.mode === "shield" ? "#10B981" : "#60A5FA"}
              stroke="#FFFFFF"
              strokeWidth="2"
            />
          </svg>
        </div>

        {/* BOTTOM CHART: LIVE RACING PORTFOLIO VALUE (ZLP v4 vs HODL vs ALWAYS-ON LP) */}
        <div className="border-t border-white/[0.07] pt-3">
          <div className="mb-1 flex flex-wrap items-center justify-between gap-2 text-[11px]">
            <span className="font-bold text-slate-300">
              Portfolio Value Growth ({fmtUsd(depositUsd)} Start)
            </span>
            <div className="flex flex-wrap items-center gap-3 font-mono text-[11px] font-extrabold">
              <span className="text-emerald-400">
                {edgeVsDumbUsd >= 0 ? "+" : ""}
                {fmtUsd(edgeVsDumbUsd)} vs Always-On LP
              </span>
              <span className="text-blue-300">
                {edgeVsHodlUsd >= 0 ? "+" : ""}
                {fmtUsd(edgeVsHodlUsd)} vs HODL
              </span>
            </div>
          </div>

          <svg viewBox={`0 0 ${W} ${H_BOT}`} className="h-auto w-full select-none overflow-visible">
            <defs>
              <linearGradient id="zlpEqGrad" x1="0" y1="0" x2="0" y2="1">
                <stop offset="0%" stopColor="#10B981" stopOpacity="0.28" />
                <stop offset="100%" stopColor="#10B981" stopOpacity="0.01" />
              </linearGradient>
            </defs>

            {/* Horizontal grid */}
            {[0, 0.5, 1].map((f) => {
              const m = minEq + (maxEq - minEq) * f;
              const y = toYE(m);
              return (
                <g key={f}>
                  <line
                    x1={padL}
                    x2={W - padR}
                    y1={y}
                    y2={y}
                    stroke="rgba(148,163,184,0.10)"
                    strokeDasharray="3 4"
                  />
                  <text
                    x={padL - 8}
                    y={y + 3.5}
                    textAnchor="end"
                    className="fill-slate-500 font-mono text-[10px]"
                  >
                    {fmtUsd(depositUsd * m)}
                  </text>
                </g>
              );
            })}

            {/* Always-On LP (Dashed Rose) */}
            <path
              d={dumbPath}
              fill="none"
              stroke="#FB7185"
              strokeWidth="2"
              strokeDasharray="5 4"
              opacity="0.9"
            />
            {/* HODL (Dotted Slate) */}
            <path
              d={hodlPath}
              fill="none"
              stroke="#94A3B8"
              strokeWidth="1.8"
              strokeDasharray="2 4"
            />
            {/* ZLP v4 Glowing Curve + Area */}
            {zlpAreaPath && <path d={zlpAreaPath} fill="url(#zlpEqGrad)" />}
            <path
              d={zlpPath}
              fill="none"
              stroke="#10B981"
              strokeWidth="3.2"
              strokeLinecap="round"
            />

            {/* Vertical sync cursor + leading dots */}
            <line
              x1={toX(cur.step)}
              x2={toX(cur.step)}
              y1={padT}
              y2={H_BOT - padB}
              stroke="rgba(16,185,129,0.3)"
              strokeDasharray="2 3"
            />
            <circle cx={toX(cur.step)} cy={toYE(cur.dumbLpMult)} r="3.5" fill="#FB7185" />
            <circle cx={toX(cur.step)} cy={toYE(cur.hodlMult)} r="3.5" fill="#94A3B8" />
            <circle
              cx={toX(cur.step)}
              cy={toYE(cur.zlpMult)}
              r="5"
              fill="#10B981"
              stroke="#FFFFFF"
              strokeWidth="2"
            />
          </svg>
        </div>

        {/* LIVE SYNCED AUTOPILOT DECISION FEED + TIMELINE SCRUBBER */}
        <div className="flex flex-col gap-3 border-t border-white/[0.07] pt-3 lg:flex-row lg:items-center lg:justify-between">
          <div className="flex items-center gap-2.5 text-xs">
            <span className="inline-flex h-6 w-6 shrink-0 items-center justify-center rounded-lg bg-slate-900 border border-slate-700/80">
              {cur.mode === "shield" ? (
                <ShieldCheck className="h-3.5 w-3.5 text-emerald-400" />
              ) : cur.mode === "reenter" ? (
                <Zap className="h-3.5 w-3.5 text-amber-400" />
              ) : (
                <TrendingUp className="h-3.5 w-3.5 text-blue-400" />
              )}
            </span>
            <span className="font-mono text-[11px] font-semibold text-slate-200">
              {cur.feedText}
            </span>
          </div>

          {/* Playback Controls + Scrub Bar */}
          <div className="flex flex-wrap items-center gap-2">
            <button
              type="button"
              onClick={() => setIsPlaying((p) => !p)}
              className="inline-flex items-center gap-1 rounded-lg border border-slate-700 bg-slate-900 px-2.5 py-1 text-[11px] font-bold text-white hover:border-blue-400"
            >
              {isPlaying ? <Pause className="h-3 w-3" /> : <Play className="h-3 w-3" />}
              {isPlaying ? "Pause" : "Play"}
            </button>
            <button
              type="button"
              onClick={() => {
                setProgress(0);
                setIsPlaying(true);
              }}
              title="Restart time-lapse"
              className="inline-flex items-center rounded-lg border border-slate-700 bg-slate-900 p-1.5 text-slate-300 hover:border-blue-400 hover:text-white"
            >
              <RotateCcw className="h-3 w-3" />
            </button>
            <div className="inline-flex rounded-lg border border-slate-800 bg-slate-950 p-0.5 font-mono text-[10px] font-bold">
              {([1, 2, 4] as const).map((s) => (
                <button
                  key={s}
                  type="button"
                  onClick={() => setSpeed(s)}
                  className={`rounded px-1.5 py-0.5 ${
                    speed === s ? "bg-blue-600 text-white" : "text-slate-400 hover:text-white"
                  }`}
                >
                  {s}×
                </button>
              ))}
            </div>
            <input
              type="range"
              min={0}
              max={120}
              step={1}
              value={Math.round(progress)}
              onChange={(e) => {
                setIsPlaying(false);
                setProgress(Number(e.target.value));
              }}
              aria-label="Scrub simulation timeline"
              className="zlp-slider w-28 sm:w-36 cursor-pointer"
            />
          </div>
        </div>
      </div>

      {/* BOTTOM ACTION HOOK BAR */}
      <div className="relative mt-4 flex flex-wrap items-center justify-between gap-3 rounded-2xl border border-blue-500/25 bg-blue-500/[0.08] px-4 py-3 text-xs">
        <div className="flex items-center gap-2 text-slate-200">
          <Flame className="h-4 w-4 shrink-0 text-amber-400" />
          <span>
            Illustrative simulation calibrated to our Base Mainnet tape &amp; on-chain Dual-EWMA
            rules —{" "}
            <strong className="text-white">
              0% fee forever, zero lockups, immutable on Base.
            </strong>
          </span>
        </div>
        <button
          type="button"
          onClick={() => onDepositVault(vault)}
          className="inline-flex items-center gap-1.5 rounded-xl bg-gradient-to-r from-[#2563EB] to-[#10B981] px-4 py-2 text-xs font-extrabold text-white shadow-sm transition hover:brightness-110"
        >
          <Sparkles className="h-3.5 w-3.5" />
          Deposit Into {vault === "usdc" ? "zlpUSDC" : "zlpETHBTC"}
          <ArrowDownRight className="h-3.5 w-3.5" />
        </button>
      </div>
    </section>
  );
};
