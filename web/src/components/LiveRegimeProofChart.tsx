import React, { useEffect, useMemo, useState } from "react";
import { type Address } from "viem";
import {
  Activity,
  ExternalLink,
  Layers,
  Radar,
  RefreshCw,
  Shield,
  Sparkles
} from "lucide-react";

import type { ProtocolConnectionSettings } from "../config/network";
import { formatUsd, shortAddr } from "../utils/format";
import type {
  EthBtcSnapshotData,
  MetaVaultHistorySummary,
  MetaVaultSnapshotData
} from "../utils/metaVaultHistory";
import {
  type ChartEventMarker,
  type ChartTimeframe,
  type MarketProduct,
  type PricePoint,
  type RegimeSegment,
  type RegimeTimelineSummary,
  type V3EthBtcOverlayData,
  buildRegimeTimeline,
  fetchMarketCandles,
  fetchV3EthBtcOverlay
} from "../utils/regimeChartData";

interface LiveRegimeProofChartProps {
  settings: ProtocolConnectionSettings;
  publicClient: any;
  latestBlock: bigint | null;
  metaSnap: MetaVaultSnapshotData | null;
  metaHistory: MetaVaultHistorySummary | null;
  ethBtcSnap: EthBtcSnapshotData | null;
  ethBtcHistory: MetaVaultHistorySummary | null;
}

function formatPriceAxis(val: number, product: MarketProduct): string {
  if (!Number.isFinite(val)) return "—";
  if (product === "ETH-BTC") return val.toFixed(4);
  if (val >= 1000) return `$${Math.round(val).toLocaleString()}`;
  return `$${val.toFixed(0)}`;
}

function formatPriceDetailed(val: number, product: MarketProduct): string {
  if (!Number.isFinite(val)) return "—";
  if (product === "ETH-BTC") return `${val.toFixed(5)} BTC`;
  return `$${val.toLocaleString(undefined, {
    minimumFractionDigits: 2,
    maximumFractionDigits: 2
  })}`;
}

function formatShortTime(tsSec: number, timeframe: ChartTimeframe): string {
  const d = new Date(tsSec * 1000);
  if (timeframe === "24H") {
    return d.toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit" });
  }
  return d.toLocaleDateString(undefined, { month: "short", day: "numeric" });
}

function formatTooltipDate(tsSec: number): string {
  return new Date(tsSec * 1000).toLocaleString(undefined, {
    month: "short",
    day: "numeric",
    hour: "2-digit",
    minute: "2-digit"
  });
}

function segmentFill(seg: RegimeSegment): string {
  if (seg.tone === "shelter" || seg.tone === "wide-bunker") return "rgba(245, 158, 11, 0.14)";
  if (seg.tone === "lp-eth") return "rgba(37, 99, 235, 0.20)";
  if (seg.tone === "lp-btc") return "rgba(14, 165, 233, 0.20)";
  return "rgba(16, 185, 129, 0.20)";
}

function segmentTopRibbon(seg: RegimeSegment): string {
  if (seg.tone === "shelter" || seg.tone === "wide-bunker") return "#f59e0b";
  if (seg.tone === "lp-eth") return "#3b82f6";
  if (seg.tone === "lp-btc") return "#38bdf8";
  return "#10b981";
}

interface SingleRegimeChartCardProps {
  title: string;
  subtitle: string;
  vaultTicker: string;
  contractAddress: Address;
  tvlUsdX18: bigint | null;
  product: MarketProduct;
  timeframe: ChartTimeframe;
  candles: PricePoint[];
  loading: boolean;
  error: string | null;
  timeline: RegimeTimelineSummary | null;
  lineColor: string;
  gradId: string;
  headerRight?: React.ReactNode;
  shelterLegendLabel: string;
  lpLegendLabel: string;
}

const SingleRegimeChartCard: React.FC<SingleRegimeChartCardProps> = ({
  title,
  subtitle,
  vaultTicker,
  contractAddress,
  tvlUsdX18,
  product,
  timeframe,
  candles,
  loading,
  error,
  timeline,
  lineColor,
  gradId,
  headerRight,
  shelterLegendLabel,
  lpLegendLabel
}) => {
  const [hoverIdx, setHoverIdx] = useState<number | null>(null);

  const W = 620;
  const H = 250;
  const padL = 58;
  const padR = 14;
  const padT = 22;
  const padB = 30;
  const innerW = W - padL - padR;
  const innerH = H - padT - padB;

  const stats = useMemo(() => {
    if (candles.length < 2) return null;
    const first = candles[0];
    const last = candles[candles.length - 1];
    let minP = Infinity;
    let maxP = -Infinity;
    for (const c of candles) {
      if (c.low < minP) minP = c.low;
      if (c.high > maxP) maxP = c.high;
    }
    const span = Math.max(maxP - minP, last.close * 0.004);
    const yMin = minP - span * 0.12;
    const yMax = maxP + span * 0.12;
    const tMin = first.ts;
    const tMax = Math.max(last.ts, tMin + 1);
    const pctChange = first.close > 0 ? ((last.close - first.close) / first.close) * 100 : 0;

    return { first, last, yMin, yMax, tMin, tMax, pctChange };
  }, [candles]);

  const toX = (ts: number) => {
    if (!stats) return padL;
    const frac = (ts - stats.tMin) / (stats.tMax - stats.tMin);
    return padL + Math.max(0, Math.min(1, frac)) * innerW;
  };

  const toY = (price: number) => {
    if (!stats) return padT + innerH / 2;
    const frac = (price - stats.yMin) / (stats.yMax - stats.yMin);
    return padT + innerH - Math.max(0, Math.min(1, frac)) * innerH;
  };

  const linePath = useMemo(() => {
    if (!stats || candles.length === 0) return "";
    return candles
      .map((c, i) => `${i === 0 ? "M" : "L"}${toX(c.ts).toFixed(1)},${toY(c.close).toFixed(1)}`)
      .join(" ");
  }, [candles, stats]);

  const areaPath = useMemo(() => {
    if (!stats || candles.length === 0 || !linePath) return "";
    const firstX = toX(candles[0].ts).toFixed(1);
    const lastX = toX(candles[candles.length - 1].ts).toFixed(1);
    const baseY = (padT + innerH).toFixed(1);
    return `${linePath} L${lastX},${baseY} L${firstX},${baseY} Z`;
  }, [candles, stats, linePath]);

  const visibleSegments = useMemo(() => {
    if (!stats || !timeline) return [];
    return timeline.segments
      .filter((s) => s.endTs >= stats.tMin && s.startTs <= stats.tMax)
      .map((s) => ({
        ...s,
        clampedStart: Math.max(s.startTs, stats.tMin),
        clampedEnd: Math.min(s.endTs, stats.tMax)
      }))
      .filter((s) => s.clampedEnd > s.clampedStart);
  }, [stats, timeline]);

  const visibleEvents = useMemo(() => {
    if (!stats || !timeline) return [];
    return timeline.events.filter((ev) => ev.ts >= stats.tMin && ev.ts <= stats.tMax);
  }, [stats, timeline]);

  // Helper: nearest price for an event timestamp
  const priceAtTs = (ts: number): number => {
    if (candles.length === 0) return 0;
    let best = candles[0];
    let bestDiff = Math.abs(candles[0].ts - ts);
    for (const c of candles) {
      const d = Math.abs(c.ts - ts);
      if (d < bestDiff) {
        best = c;
        bestDiff = d;
      }
    }
    return best.close;
  };

  const hoveredPoint =
    hoverIdx !== null && candles[hoverIdx] ? candles[hoverIdx] : null;

  const hoveredRegime = useMemo(() => {
    if (!hoveredPoint || !timeline) return null;
    if (hoveredPoint.ts < timeline.launchTs) {
      return {
        label: "Pre-Launch (Before Contract Deploy)",
        isShelter: false,
        preLaunch: true
      };
    }
    const seg = timeline.segments.find(
      (s) => hoveredPoint.ts >= s.startTs && hoveredPoint.ts <= s.endTs
    );
    return seg
      ? { label: seg.label, isShelter: seg.isShelter, preLaunch: false }
      : { label: timeline.currentSlotLabel, isShelter: timeline.currentIsShelter, preLaunch: false };
  }, [hoveredPoint, timeline]);

  const hoveredNearbyEvent = useMemo<ChartEventMarker | null>(() => {
    if (!hoveredPoint || visibleEvents.length === 0 || !stats) return null;
    const thresholdSec = Math.max(1800, (stats.tMax - stats.tMin) * 0.025);
    let best: ChartEventMarker | null = null;
    let bestDiff = thresholdSec;
    for (const ev of visibleEvents) {
      const d = Math.abs(ev.ts - hoveredPoint.ts);
      if (d <= bestDiff) {
        best = ev;
        bestDiff = d;
      }
    }
    return best;
  }, [hoveredPoint, visibleEvents, stats]);

  const handlePointerMove = (e: React.MouseEvent<SVGSVGElement>) => {
    if (!stats || candles.length === 0) return;
    const rect = e.currentTarget.getBoundingClientRect();
    if (rect.width <= 0) return;
    const relX = ((e.clientX - rect.left) / rect.width) * W;
    const frac = Math.max(0, Math.min(1, (relX - padL) / innerW));
    const targetTs = stats.tMin + frac * (stats.tMax - stats.tMin);
    let bestIdx = 0;
    let bestDiff = Infinity;
    for (let i = 0; i < candles.length; i++) {
      const d = Math.abs(candles[i].ts - targetTs);
      if (d < bestDiff) {
        bestDiff = d;
        bestIdx = i;
      }
    }
    setHoverIdx(bestIdx);
  };

  const launchInWindow =
    stats && timeline && timeline.launchTs > stats.tMin && timeline.launchTs < stats.tMax;

  return (
    <div className="flex flex-col justify-between rounded-2xl border border-slate-200/90 bg-slate-50/75 p-4 sm:p-5">
      <div>
        {/* Card Header */}
        <div className="flex flex-wrap items-start justify-between gap-2">
          <div>
            <div className="flex flex-wrap items-center gap-2">
              <h3 className="text-sm font-extrabold tracking-tight text-slate-950 sm:text-base">
                {title}
              </h3>
              <span className="rounded-md border border-slate-200 bg-white px-2 py-0.5 font-mono text-[10px] font-bold text-slate-700">
                {vaultTicker}
              </span>
              {timeline && (
                <span
                  className={`inline-flex items-center gap-1 rounded-full px-2 py-0.5 text-[10px] font-extrabold ${
                    timeline.currentIsShelter
                      ? "bg-amber-100 text-amber-800"
                      : "bg-teal-100 text-teal-800"
                  }`}
                >
                  <span
                    className={`h-1.5 w-1.5 rounded-full ${
                      timeline.currentIsShelter ? "bg-amber-500" : "bg-teal-500 animate-pulse"
                    }`}
                  />
                  {timeline.currentIsShelter ? "Shield Active" : "LP Active"}
                </span>
              )}
            </div>
            <p className="mt-0.5 text-[11px] text-slate-500">{subtitle}</p>
          </div>
          {headerRight}
        </div>

        {/* Live Price + Interactive Hover HUD */}
        <div className="mt-3 flex flex-wrap items-center justify-between gap-2 rounded-xl border border-slate-200/80 bg-white px-3 py-2 text-xs">
          {hoveredPoint ? (
            <div className="flex flex-wrap items-center gap-2.5">
              <span className="font-mono text-sm font-extrabold text-slate-950 tabular-nums">
                {formatPriceDetailed(hoveredPoint.close, product)}
              </span>
              <span className="font-mono text-[10px] text-slate-500">
                {formatTooltipDate(hoveredPoint.ts)}
              </span>
              {hoveredRegime && (
                <span
                  className={`rounded-md px-2 py-0.5 text-[10px] font-extrabold ${
                    hoveredRegime.preLaunch
                      ? "bg-slate-100 text-slate-600"
                      : hoveredRegime.isShelter
                      ? "bg-amber-100 text-amber-800"
                      : "bg-teal-100 text-teal-800"
                  }`}
                >
                  {hoveredRegime.label}
                </span>
              )}
            </div>
          ) : stats ? (
            <div className="flex flex-wrap items-center gap-2.5">
              <span className="font-mono text-base font-extrabold text-slate-950 tabular-nums">
                {formatPriceDetailed(stats.last.close, product)}
              </span>
              <span
                className={`rounded-md px-1.5 py-0.5 font-mono text-[10px] font-extrabold ${
                  stats.pctChange >= 0
                    ? "bg-teal-100 text-teal-800"
                    : "bg-rose-100 text-rose-700"
                }`}
              >
                {stats.pctChange >= 0 ? "+" : ""}
                {stats.pctChange.toFixed(2)}% ({timeframe})
              </span>
              {timeline && (
                <span className="text-[11px] font-semibold text-slate-600">
                  Now: <strong className="text-slate-900">{timeline.currentSlotLabel}</strong>
                </span>
              )}
            </div>
          ) : (
            <span className="text-[11px] text-slate-500">
              {loading ? `Loading live ${product} candles…` : error ?? "No price data"}
            </span>
          )}

          {hoveredNearbyEvent && (
            <span className="inline-flex items-center gap-1 rounded-md bg-cobalt-50 px-2 py-0.5 font-mono text-[10px] font-bold text-cobalt-800">
              <Sparkles className="h-3 w-3" />
              {hoveredNearbyEvent.title}
            </span>
          )}
        </div>

        {/* SVG Live Price + Shaded Regime Band Chart */}
        <div className="mt-3 rounded-xl border border-slate-200/80 bg-white p-2.5">
          {loading && candles.length === 0 ? (
            <div className="flex h-[220px] items-center justify-center gap-2 text-xs font-semibold text-slate-500">
              <RefreshCw className="h-4 w-4 animate-spin text-[#0052FF]" />
              Loading live {product} market feed &amp; Base on-chain regime logs…
            </div>
          ) : error && candles.length === 0 ? (
            <div className="flex h-[220px] items-center justify-center text-xs font-semibold text-amber-700">
              {error}
            </div>
          ) : stats ? (
            <svg
              viewBox={`0 0 ${W} ${H}`}
              className="h-auto w-full select-none overflow-visible"
              onMouseMove={handlePointerMove}
              onMouseLeave={() => setHoverIdx(null)}
            >
              <defs>
                <linearGradient id={gradId} x1="0" y1="0" x2="0" y2="1">
                  <stop offset="0%" stopColor={lineColor} stopOpacity="0.24" />
                  <stop offset="100%" stopColor={lineColor} stopOpacity="0.01" />
                </linearGradient>
              </defs>

              {/* Shaded On-Chain Regime Overlay Bands (Active LP vs Cash Shelter / Spot Bunker) */}
              {visibleSegments.map((seg, idx) => {
                const x1 = toX(seg.clampedStart);
                const x2 = toX(seg.clampedEnd);
                const w = Math.max(1.5, x2 - x1);
                return (
                  <g key={`${seg.startTs}-${idx}`}>
                    <rect
                      x={x1}
                      y={padT}
                      width={w}
                      height={innerH}
                      fill={segmentFill(seg)}
                    />
                    {/* Crisp 4px Top Regime Ribbon */}
                    <rect
                      x={x1}
                      y={padT - 5}
                      width={w}
                      height={4}
                      rx={1.5}
                      fill={segmentTopRibbon(seg)}
                    />
                  </g>
                );
              })}

              {/* Horizontal Gridlines & Y-Axis Labels */}
              {[0, 0.25, 0.5, 0.75, 1].map((frac) => {
                const val = stats.yMin + (stats.yMax - stats.yMin) * frac;
                const y = toY(val);
                return (
                  <g key={frac}>
                    <line
                      x1={padL}
                      x2={W - padR}
                      y1={y}
                      y2={y}
                      stroke="#e2e8f0"
                      strokeDasharray={frac === 0 ? undefined : "3 3"}
                    />
                    <text
                      x={padL - 7}
                      y={y + 3.5}
                      textAnchor="end"
                      className="fill-slate-400 font-mono text-[9.5px]"
                    >
                      {formatPriceAxis(val, product)}
                    </text>
                  </g>
                );
              })}

              {/* X-Axis Timestamps */}
              {[0, 0.25, 0.5, 0.75, 1].map((frac) => {
                const ts = Math.round(stats.tMin + (stats.tMax - stats.tMin) * frac);
                return (
                  <text
                    key={frac}
                    x={toX(ts)}
                    y={H - 8}
                    textAnchor={frac === 0 ? "start" : frac === 1 ? "end" : "middle"}
                    className="fill-slate-400 font-mono text-[9.5px]"
                  >
                    {formatShortTime(ts, timeframe)}
                  </text>
                );
              })}

              {/* Vertical Launch Marker if within timeframe */}
              {launchInWindow && timeline && (
                <g>
                  <line
                    x1={toX(timeline.launchTs)}
                    x2={toX(timeline.launchTs)}
                    y1={padT - 6}
                    y2={padT + innerH}
                    stroke="#64748b"
                    strokeWidth="1.2"
                    strokeDasharray="4 3"
                  />
                  <rect
                    x={Math.min(toX(timeline.launchTs) + 3, W - padR - 74)}
                    y={padT + 4}
                    width="72"
                    height="16"
                    rx="4"
                    fill="rgba(15, 23, 42, 0.88)"
                  />
                  <text
                    x={Math.min(toX(timeline.launchTs) + 39, W - padR - 38)}
                    y={padT + 14.5}
                    textAnchor="middle"
                    className="fill-slate-200 font-mono text-[8.5px] font-bold"
                  >
                    Vault Launch
                  </text>
                </g>
              )}

              {/* Live Price Area & Stroke */}
              <path d={areaPath} fill={`url(#${gradId})`} />
              <path
                d={linePath}
                fill="none"
                stroke={lineColor}
                strokeWidth="2.2"
                strokeLinejoin="round"
                strokeLinecap="round"
              />

              {/* On-Chain Event Markers (Rotations = Diamonds, Compounds = Emerald Dots) */}
              {visibleEvents.map((ev) => {
                const cx = toX(ev.ts);
                const cy = toY(priceAtTs(ev.ts));
                if (ev.kind === "rotate") {
                  const fill =
                    ev.tone === "amber" ? "#f59e0b" : ev.tone === "cobalt" ? "#3b82f6" : "#10b981";
                  return (
                    <g key={ev.id}>
                      <polygon
                        points={`${cx},${cy - 6} ${cx + 6},${cy} ${cx},${cy + 6} ${cx - 6},${cy}`}
                        fill={fill}
                        stroke="#0b1120"
                        strokeWidth="1.6"
                      />
                    </g>
                  );
                }
                return (
                  <circle
                    key={ev.id}
                    cx={cx}
                    cy={cy}
                    r="3.2"
                    fill="#10b981"
                    stroke="#0b1120"
                    strokeWidth="1.2"
                  />
                );
              })}

              {/* Interactive Crosshair */}
              {hoveredPoint && (
                <g>
                  <line
                    x1={toX(hoveredPoint.ts)}
                    x2={toX(hoveredPoint.ts)}
                    y1={padT}
                    y2={padT + innerH}
                    stroke="#94a3b8"
                    strokeWidth="1"
                    strokeDasharray="3 3"
                  />
                  <circle
                    cx={toX(hoveredPoint.ts)}
                    cy={toY(hoveredPoint.close)}
                    r="4.5"
                    fill={lineColor}
                    stroke="#ffffff"
                    strokeWidth="2"
                  />
                </g>
              )}
            </svg>
          ) : null}

          {/* Chart Legend */}
          <div className="mt-2 flex flex-wrap items-center justify-between gap-2 border-t border-slate-100 pt-2 text-[10px] font-bold">
            <div className="flex flex-wrap items-center gap-3">
              <span className="inline-flex items-center gap-1.5 text-slate-600">
                <span
                  className="h-2.5 w-2.5 rounded-sm"
                  style={{ backgroundColor: lineColor }}
                />
                {lpLegendLabel}
              </span>
              <span className="inline-flex items-center gap-1.5 text-amber-700">
                <span className="h-2.5 w-2.5 rounded-sm bg-amber-500" />
                {shelterLegendLabel}
              </span>
              <span className="inline-flex items-center gap-1 text-slate-500">
                <span className="inline-block h-2 w-2 rotate-45 bg-cobalt-500" />
                Rotate
              </span>
              <span className="inline-flex items-center gap-1 text-slate-500">
                <span className="inline-block h-2 w-2 rounded-full bg-teal-500" />
                $AERO Harvest
              </span>
            </div>
            <a
              href={`https://basescan.org/address/${contractAddress}`}
              target="_blank"
              rel="noopener noreferrer"
              className="inline-flex items-center gap-1 font-mono text-[10px] text-cobalt-700 hover:underline"
            >
              {shortAddr(contractAddress)} <ExternalLink className="h-2.5 w-2.5" />
            </a>
          </div>
        </div>
      </div>

      {/* Bottom On-Chain Regime Split Bar & Proof KPIs */}
      {timeline && (
        <div className="mt-3 space-y-2">
          <div className="flex items-center justify-between text-[10px] font-bold">
            <span className="text-teal-700">
              Active LP: {timeline.activeLpPct.toFixed(0)}% of live time
            </span>
            <span className="text-amber-700">
              Shelter / Bunker: {timeline.shelterPct.toFixed(0)}% of live time
            </span>
          </div>
          <div className="flex h-2 w-full overflow-hidden rounded-full bg-slate-200">
            <div
              className="h-full transition-all duration-500"
              style={{
                width: `${timeline.activeLpPct}%`,
                backgroundColor: lineColor
              }}
            />
            <div
              className="h-full bg-amber-500 transition-all duration-500"
              style={{ width: `${timeline.shelterPct}%` }}
            />
          </div>
          <div className="grid grid-cols-3 gap-2 pt-0.5 text-[10px]">
            <div className="rounded-lg border border-slate-200/80 bg-white px-2.5 py-1.5">
              <div className="text-slate-500">Live TVL</div>
              <div className="font-mono font-extrabold text-slate-950">
                {tvlUsdX18 !== null ? formatUsd(tvlUsdX18, true) : "—"}
              </div>
            </div>
            <div className="rounded-lg border border-slate-200/80 bg-white px-2.5 py-1.5">
              <div className="text-slate-500">On-Chain Rotations</div>
              <div className="font-mono font-extrabold text-cobalt-700">
                {timeline.totalRotations}
              </div>
            </div>
            <div className="rounded-lg border border-slate-200/80 bg-white px-2.5 py-1.5">
              <div className="text-slate-500">$AERO Compounds</div>
              <div className="font-mono font-extrabold text-teal-700">
                {timeline.totalCompounds}
              </div>
            </div>
          </div>
        </div>
      )}
    </div>
  );
};

export const LiveRegimeProofChart: React.FC<LiveRegimeProofChartProps> = ({
  settings,
  publicClient,
  latestBlock,
  metaSnap,
  metaHistory,
  ethBtcSnap,
  ethBtcHistory
}) => {
  const [timeframe, setTimeframe] = useState<ChartTimeframe>("14D");
  const [usdcChartPair, setUsdcChartPair] = useState<"ETH-USD" | "BTC-USD">("ETH-USD");
  const [ethBtcVersion, setEthBtcVersion] = useState<"v4" | "v3">("v4");

  const [usdcCandles, setUsdcCandles] = useState<PricePoint[]>([]);
  const [ethBtcCandles, setEthBtcCandles] = useState<PricePoint[]>([]);
  const [loadingPrices, setLoadingPrices] = useState<boolean>(true);
  const [priceError, setPriceError] = useState<string | null>(null);
  const [v3Overlay, setV3Overlay] = useState<V3EthBtcOverlayData | null>(null);
  const [refreshNonce, setRefreshNonce] = useState<number>(0);

  // Fetch live Coinbase public candles for both charts
  useEffect(() => {
    let cancelled = false;
    setLoadingPrices(true);
    setPriceError(null);

    Promise.all([
      fetchMarketCandles(usdcChartPair, timeframe),
      fetchMarketCandles("ETH-BTC", timeframe)
    ])
      .then(([p1, p2]) => {
        if (cancelled) return;
        setUsdcCandles(p1);
        setEthBtcCandles(p2);
      })
      .catch((err: any) => {
        if (cancelled) return;
        setPriceError(err?.message || "Unable to load public market candles");
      })
      .finally(() => {
        if (!cancelled) setLoadingPrices(false);
      });

    return () => {
      cancelled = true;
    };
  }, [usdcChartPair, timeframe, refreshNonce]);

  // Lazy-load v3 live $34k ETH/BTC track record only when selected
  useEffect(() => {
    if (ethBtcVersion !== "v3" || v3Overlay) return;
    let cancelled = false;
    void fetchV3EthBtcOverlay(publicClient, settings, latestBlock).then((res) => {
      if (!cancelled && res) setV3Overlay(res);
    });
    return () => {
      cancelled = true;
    };
  }, [ethBtcVersion, v3Overlay, publicClient, settings, latestBlock]);

  const headTsSec = useMemo(() => Math.floor(Date.now() / 1000), [latestBlock, refreshNonce]);
  const effectiveHeadBlock = latestBlock ?? settings.metaDeployBlock + 400_000n;

  const usdcTimeline = useMemo(() => {
    if (!metaSnap) return null;
    return buildRegimeTimeline({
      kind: "v4-usdc",
      deployBlock: settings.metaDeployBlock,
      headBlock: effectiveHeadBlock,
      headTimestampSec: headTsSec,
      currentActiveIndex: metaSnap.activeIndex,
      history: metaHistory
    });
  }, [metaSnap, metaHistory, settings.metaDeployBlock, effectiveHeadBlock, headTsSec]);

  const ethBtcTimeline = useMemo(() => {
    if (ethBtcVersion === "v3") {
      if (!v3Overlay) return null;
      return buildRegimeTimeline({
        kind: "v3-ethbtc",
        deployBlock: v3Overlay.deployBlock,
        headBlock: effectiveHeadBlock,
        headTimestampSec: headTsSec,
        currentActiveIndex: v3Overlay.activeIndex,
        history: v3Overlay.history
      });
    }
    if (!ethBtcSnap) return null;
    return buildRegimeTimeline({
      kind: "v4-ethbtc",
      deployBlock: settings.metaDeployBlock,
      headBlock: effectiveHeadBlock,
      headTimestampSec: headTsSec,
      currentActiveIndex: ethBtcSnap.activeIndex,
      history: ethBtcHistory
    });
  }, [
    ethBtcVersion,
    v3Overlay,
    ethBtcSnap,
    ethBtcHistory,
    settings.metaDeployBlock,
    effectiveHeadBlock,
    headTsSec
  ]);

  return (
    <section
      id="zlp-regime-charts"
      className="mt-7 overflow-hidden rounded-3xl border border-slate-200/90 bg-white p-5 shadow-card sm:p-6"
    >
      {/* Top Header + Global Timeframe Selector */}
      <div className="flex flex-col justify-between gap-4 md:flex-row md:items-center">
        <div>
          <div className="inline-flex flex-wrap items-center gap-1.5 rounded-full border border-cobalt-200 bg-cobalt-50 px-3 py-1 text-[11px] font-bold text-cobalt-800">
            <Radar className="h-3.5 w-3.5 text-[#0052FF]" />
            100% On-Chain Base Mainnet Proof · Zero Backtest Faking
          </div>
          <h2 className="mt-2 text-xl font-extrabold tracking-tight text-slate-950 sm:text-2xl">
            Live Price &amp; Autopilot Regime Timeline{" "}
            <span className="bg-gradient-to-r from-[#0052FF] to-teal-600 bg-clip-text text-transparent">
              (Active LP vs. Idle Bunker)
            </span>
          </h2>
          <p className="mt-1 max-w-3xl text-xs leading-relaxed text-slate-600">
            Watch live <strong className="text-slate-900">ETH/USD</strong>,{" "}
            <strong className="text-slate-900">BTC/USD</strong>, and{" "}
            <strong className="text-slate-900">ETH/BTC</strong> price action overlaid directly with
            exact on-chain <code className="font-mono text-[11px] text-cobalt-700">Rotated</code>{" "}
            and <code className="font-mono text-[11px] text-teal-700">Compounded</code> logs from
            Base Mainnet — proving when the vaults farm tight ±1%–±2% LP versus shelter in 0%-LVR
            idle bunkers during volatility storms.
          </p>
        </div>

        <div className="flex items-center gap-2 self-start md:self-center">
          <div className="inline-flex rounded-xl border border-slate-200 bg-slate-100 p-1">
            {(["24H", "7D", "14D", "30D"] as ChartTimeframe[]).map((tf) => (
              <button
                key={tf}
                type="button"
                onClick={() => setTimeframe(tf)}
                className={`rounded-lg px-2.5 py-1 font-mono text-[11px] font-extrabold transition ${
                  timeframe === tf
                    ? "bg-[#0052FF] text-white shadow-sm"
                    : "text-slate-600 hover:text-slate-950"
                }`}
              >
                {tf}
              </button>
            ))}
          </div>
          <button
            type="button"
            onClick={() => setRefreshNonce((n) => n + 1)}
            title="Refresh live price candles"
            className="rounded-xl border border-slate-200 bg-slate-50 p-2 text-slate-500 hover:border-cobalt-300 hover:text-cobalt-700"
          >
            <RefreshCw className={`h-3.5 w-3.5 ${loadingPrices ? "animate-spin" : ""}`} />
          </button>
        </div>
      </div>

      {/* Dual Side-By-Side Live Charts */}
      <div className="mt-5 grid gap-5 xl:grid-cols-2">
        {/* CHART 1: zlpUSDC on ETH/USD or BTC/USD */}
        <SingleRegimeChartCard
          title="zlpUSDC · Active LP vs. 100% USDC Cash Shelter"
          subtitle="Tracks ETH/USD & BTC/USD swings against zlpUSDC's live Dual-Speed EWMA (6h/24h) regime brain"
          vaultTicker="zlpUSDC"
          contractAddress={settings.metaVault}
          tvlUsdX18={metaSnap?.tvlUsdX18 ?? null}
          product={usdcChartPair}
          timeframe={timeframe}
          candles={usdcCandles}
          loading={loadingPrices}
          error={priceError}
          timeline={usdcTimeline}
          lineColor="#3b82f6"
          gradId="zlpUsdcPriceGrad"
          lpLegendLabel="Active ±2% LP"
          shelterLegendLabel="100% USDC Cash Shelter (0% LVR)"
          headerRight={
            <div className="inline-flex rounded-xl border border-slate-200 bg-white p-0.5">
              {(["ETH-USD", "BTC-USD"] as const).map((pair) => (
                <button
                  key={pair}
                  type="button"
                  onClick={() => setUsdcChartPair(pair)}
                  className={`rounded-lg px-2 py-1 font-mono text-[10px] font-extrabold transition ${
                    usdcChartPair === pair
                      ? "bg-[#0052FF] text-white"
                      : "text-slate-600 hover:text-slate-950"
                  }`}
                >
                  {pair.replace("-", "/")}
                </button>
              ))}
            </div>
          }
        />

        {/* CHART 2: zlpETHBTC (or live v3 $34k) on ETH/BTC Ratio */}
        <SingleRegimeChartCard
          title={
            ethBtcVersion === "v4"
              ? "zlpETHBTC · Active ±1% LP vs. 50/50 Spot Bunker"
              : "v3 EthBtcMetaVault · Tight ±1.5% LP vs. ±25% Wide Bunker"
          }
          subtitle={
            ethBtcVersion === "v4"
              ? "Tracks ETH/BTC ratio against zlpETHBTC's zero-swap ±1% CL1/CL10 & 50/50 Spot Bunker"
              : "Live mainnet track record on Base (~39d live history, ~$34k TVL)"
          }
          vaultTicker={ethBtcVersion === "v4" ? "zlpETHBTC" : "fvMETA-ETHBTC (v3)"}
          contractAddress={
            ethBtcVersion === "v3" && v3Overlay ? v3Overlay.address : settings.ethBtcMetaVault
          }
          tvlUsdX18={
            ethBtcVersion === "v3"
              ? v3Overlay?.tvlUsdX18 ?? null
              : ethBtcSnap?.tvlUsdX18 ?? null
          }
          product="ETH-BTC"
          timeframe={timeframe}
          candles={ethBtcCandles}
          loading={loadingPrices || (ethBtcVersion === "v3" && !v3Overlay)}
          error={priceError}
          timeline={ethBtcTimeline}
          lineColor="#10b981"
          gradId="zlpEthBtcPriceGrad"
          lpLegendLabel={ethBtcVersion === "v4" ? "Active ±1% LP" : "Tight ±1.5% LP"}
          shelterLegendLabel={
            ethBtcVersion === "v4"
              ? "50/50 Spot Bunker (0% LVR)"
              : "±25% Wide Vol Bunker"
          }
          headerRight={
            <div className="inline-flex rounded-xl border border-slate-200 bg-white p-0.5">
              <button
                type="button"
                onClick={() => setEthBtcVersion("v4")}
                className={`rounded-lg px-2 py-1 font-mono text-[10px] font-extrabold transition ${
                  ethBtcVersion === "v4"
                    ? "bg-teal-600 text-white"
                    : "text-slate-600 hover:text-slate-950"
                }`}
              >
                v4 Live
              </button>
              <button
                type="button"
                onClick={() => setEthBtcVersion("v3")}
                className={`rounded-lg px-2 py-1 font-mono text-[10px] font-extrabold transition ${
                  ethBtcVersion === "v3"
                    ? "bg-teal-600 text-white"
                    : "text-slate-600 hover:text-slate-950"
                }`}
              >
                v3 Track Record
              </button>
            </div>
          }
        />
      </div>

      {/* Bottom Proof Footnote */}
      <div className="mt-4 flex flex-wrap items-center justify-between gap-2 rounded-2xl border border-slate-200/80 bg-slate-50/70 px-4 py-2.5 text-[11px] text-slate-600">
        <div className="flex items-center gap-2">
          <Shield className="h-3.5 w-3.5 shrink-0 text-amber-600" />
          <span>
            <strong>How to read this chart:</strong> Blue/Green bands mean the vault was actively
            farming Aerodrome CL swap fees &amp; $AERO. Amber bands mean the Dual-Speed EWMA brain
            detected elevated volatility (APR &lt; 1.3× LVR) and automatically protected funds in a
            0%-LVR idle bunker.
          </span>
        </div>
        <span className="inline-flex items-center gap-1 font-mono text-[10px] font-semibold text-slate-500">
          <Layers className="h-3 w-3" />
          <Activity className="h-3 w-3" />
          Base Logs + Public Market Feed
        </span>
      </div>
    </section>
  );
};
