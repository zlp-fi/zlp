import { type Address } from "viem";
import { ETH_BTC_META_VAULT_V3_ABI } from "../config/abis";
import v3Deploy from "../config/deployments-v3.json";
import type { ProtocolConnectionSettings } from "../config/network";
import {
  V3_ETHBTC_CANDIDATE_META,
  V4_ETHBTC_CANDIDATE_META,
  V4_USDC_CANDIDATE_META,
  type MetaActivityItem,
  type MetaVaultHistorySummary,
  fetchEthBtcMetaVaultHistory
} from "./metaVaultHistory";

export type ChartTimeframe = "24H" | "7D" | "14D" | "30D";
export type MarketProduct = "ETH-USD" | "BTC-USD" | "ETH-BTC";

export interface PricePoint {
  ts: number; // unix seconds
  open: number;
  high: number;
  low: number;
  close: number;
}

export type RegimeTone = "lp-eth" | "lp-btc" | "lp-ethbtc" | "shelter" | "wide-bunker";

export interface RegimeSegment {
  startTs: number;
  endTs: number;
  slotIndex: number;
  label: string;
  shortLabel: string;
  isShelter: boolean;
  tone: RegimeTone;
}

export interface ChartEventMarker {
  id: string;
  ts: number;
  blockNumber: bigint;
  txHash: `0x${string}`;
  kind: "rotate" | "compound";
  title: string;
  detail: string;
  tone: "cobalt" | "teal" | "amber";
}

export interface RegimeTimelineSummary {
  launchTs: number;
  segments: RegimeSegment[];
  events: ChartEventMarker[];
  activeLpPct: number;
  shelterPct: number;
  totalRotations: number;
  totalCompounds: number;
  currentSlotLabel: string;
  currentIsShelter: boolean;
}

export interface V3EthBtcOverlayData {
  activeIndex: number;
  tvlUsdX18: bigint;
  totalRotations: number;
  history: MetaVaultHistorySummary;
  deployBlock: bigint;
  address: Address;
}

const CANDLE_CACHE = new Map<string, { fetchedAt: number; points: PricePoint[] }>();
const CACHE_TTL_MS = 60_000;

export const TIMEFRAME_CONFIG: Record<
  ChartTimeframe,
  { label: string; windowSec: number; granularity: number }
> = {
  "24H": { label: "24H", windowSec: 24 * 3600, granularity: 300 }, // 5m candles (~288 pts)
  "7D": { label: "7D", windowSec: 7 * 86400, granularity: 3600 }, // 1h candles (~168 pts)
  "14D": { label: "14D", windowSec: 14 * 86400, granularity: 3600 }, // 1h candles (~336 pts)
  "30D": { label: "30D", windowSec: 30 * 86400, granularity: 21600 } // 6h candles (~120 pts)
};

/**
 * Fetches live public OHLC candles directly from Coinbase Exchange's CORS-open endpoint
 * (`Access-Control-Allow-Origin: *`, zero API keys, works on zlp.fi AND static Arweave/IPFS).
 */
export async function fetchMarketCandles(
  product: MarketProduct,
  timeframe: ChartTimeframe
): Promise<PricePoint[]> {
  const key = `${product}:${timeframe}`;
  const cached = CANDLE_CACHE.get(key);
  const now = Date.now();
  if (cached && now - cached.fetchedAt < CACHE_TTL_MS) {
    return cached.points;
  }

  const cfg = TIMEFRAME_CONFIG[timeframe];
  const nowSec = Math.floor(now / 1000);
  const cutoffSec = nowSec - cfg.windowSec;

  // Coinbase Exchange caps each candle request to 300 buckets; chunk into <= 280-bucket spans.
  const maxSpanSec = cfg.granularity * 280;
  const ranges: Array<{ start: number; end: number }> = [];
  let cursor = cutoffSec;
  while (cursor < nowSec) {
    const end = Math.min(nowSec, cursor + maxSpanSec);
    ranges.push({ start: cursor, end });
    cursor = end;
  }

  const responses = await Promise.all(
    ranges.map(async ({ start, end }) => {
      const url = `https://api.exchange.coinbase.com/products/${product}/candles?granularity=${cfg.granularity}&start=${encodeURIComponent(
        new Date(start * 1000).toISOString()
      )}&end=${encodeURIComponent(new Date(end * 1000).toISOString())}`;
      const res = await fetch(url, { headers: { Accept: "application/json" } });
      if (!res.ok) {
        throw new Error(`Price feed unavailable (${res.status})`);
      }
      return (await res.json()) as number[][];
    })
  );

  // Coinbase Exchange format: [time, low, high, open, close, volume] descending
  const byTs = new Map<number, PricePoint>();
  for (const raw of responses) {
    if (!Array.isArray(raw)) continue;
    for (const row of raw) {
      if (
        Array.isArray(row) &&
        row.length >= 5 &&
        Number.isFinite(row[0]) &&
        Number.isFinite(row[4]) &&
        row[4] > 0
      ) {
        const ts = Number(row[0]);
        if (ts >= cutoffSec - cfg.granularity) {
          byTs.set(ts, {
            ts,
            low: Number(row[1]),
            high: Number(row[2]),
            open: Number(row[3]),
            close: Number(row[4])
          });
        }
      }
    }
  }

  const points = Array.from(byTs.values()).sort((a, b) => a.ts - b.ts);
  CANDLE_CACHE.set(key, { fetchedAt: now, points });
  return points;
}

/**
 * Base Mainnet runs on an exact 2.000-second OP Stack block interval.
 */
export function estimateBaseBlockTimestamp(
  blockNumber: bigint,
  headBlock: bigint,
  headTimestampSec: number
): number {
  const diff = Number(headBlock - blockNumber);
  return Math.max(0, headTimestampSec - diff * 2);
}

export type VaultChartKind = "v4-usdc" | "v4-ethbtc" | "v3-ethbtc";

function describeSlot(
  kind: VaultChartKind,
  slotIndex: number
): { label: string; shortLabel: string; isShelter: boolean; tone: RegimeTone } {
  if (kind === "v4-usdc") {
    const m = V4_USDC_CANDIDATE_META[slotIndex] ?? V4_USDC_CANDIDATE_META[4];
    if (slotIndex === 4) {
      return {
        label: "100% USDC Cash Shelter (0% LVR)",
        shortLabel: "Cash Shelter",
        isShelter: true,
        tone: "shelter"
      };
    }
    const isBtc = slotIndex === 2 || slotIndex === 3;
    return {
      label: `Active LP · ${m.shortLabel} ${m.feeTierLabel}`,
      shortLabel: `${m.shortLabel} ${m.feeTierLabel.split(" ")[0]}`,
      isShelter: false,
      tone: isBtc ? "lp-btc" : "lp-eth"
    };
  }

  if (kind === "v4-ethbtc") {
    const m = V4_ETHBTC_CANDIDATE_META[slotIndex] ?? V4_ETHBTC_CANDIDATE_META[2];
    if (slotIndex === 2) {
      return {
        label: "50/50 Spot Idle Bunker (0% LVR)",
        shortLabel: "Spot Bunker",
        isShelter: true,
        tone: "shelter"
      };
    }
    return {
      label: `Active LP · ${m.shortLabel} ${m.feeTierLabel}`,
      shortLabel: `ETH/BTC ${m.feeTierLabel.split(" ")[0]}`,
      isShelter: false,
      tone: "lp-ethbtc"
    };
  }

  // v3-ethbtc
  const m = V3_ETHBTC_CANDIDATE_META[slotIndex] ?? V3_ETHBTC_CANDIDATE_META[3];
  const isWide = slotIndex === 2 || slotIndex === 3;
  return {
    label: isWide
      ? `Wide Vol Bunker · ${m.feeTierLabel}`
      : `Tight Active LP · ${m.feeTierLabel}`,
    shortLabel: isWide ? `Wide ${m.feeTierLabel.split(" ")[0]}` : `Tight ${m.feeTierLabel.split(" ")[0]}`,
    isShelter: isWide,
    tone: isWide ? "wide-bunker" : "lp-ethbtc"
  };
}

/**
 * Reconstructs exact on-chain LP vs Cash Shelter / Spot Bunker regime spans
 * from real Base Mainnet `Rotated` + `Compounded` event logs.
 */
export function buildRegimeTimeline(params: {
  kind: VaultChartKind;
  deployBlock: bigint;
  headBlock: bigint;
  headTimestampSec: number;
  currentActiveIndex: number;
  history: MetaVaultHistorySummary | null;
}): RegimeTimelineSummary {
  const { kind, deployBlock, headBlock, headTimestampSec, currentActiveIndex, history } = params;
  const launchTs = estimateBaseBlockTimestamp(deployBlock, headBlock, headTimestampSec);

  const activities: MetaActivityItem[] = [...(history?.activities ?? [])].sort((a, b) => {
    if (a.blockNumber !== b.blockNumber) return a.blockNumber < b.blockNumber ? -1 : 1;
    return a.logIndex - b.logIndex;
  });

  const rotations = activities.filter(
    (ev) => ev.kind === "meta_rotate" && ev.toIndex !== undefined
  );
  const compounds = activities.filter((ev) => ev.kind === "meta_compound");

  const segments: RegimeSegment[] = [];

  if (rotations.length === 0) {
    const meta = describeSlot(kind, currentActiveIndex);
    segments.push({
      startTs: launchTs,
      endTs: headTimestampSec,
      slotIndex: currentActiveIndex,
      ...meta
    });
  } else {
    const firstFrom =
      rotations[0].fromIndex !== undefined ? rotations[0].fromIndex : currentActiveIndex;
    let cursorTs = launchTs;
    let cursorSlot = firstFrom;

    for (const rot of rotations) {
      const rotTs = Math.max(
        cursorTs,
        Math.min(
          headTimestampSec,
          estimateBaseBlockTimestamp(rot.blockNumber, headBlock, headTimestampSec)
        )
      );
      if (rotTs > cursorTs) {
        segments.push({
          startTs: cursorTs,
          endTs: rotTs,
          slotIndex: cursorSlot,
          ...describeSlot(kind, cursorSlot)
        });
      }
      cursorTs = rotTs;
      cursorSlot = rot.toIndex ?? cursorSlot;
    }

    // Final live segment up to now (syncs to live on-chain activeIndex)
    const finalSlot = currentActiveIndex;
    segments.push({
      startTs: cursorTs,
      endTs: Math.max(cursorTs + 1, headTimestampSec),
      slotIndex: finalSlot,
      ...describeSlot(kind, finalSlot)
    });
  }

  let totalSec = 0;
  let lpSec = 0;
  let shelterSec = 0;
  for (const seg of segments) {
    const dur = Math.max(0, seg.endTs - seg.startTs);
    totalSec += dur;
    if (seg.isShelter) shelterSec += dur;
    else lpSec += dur;
  }

  const events: ChartEventMarker[] = [];
  for (const rot of rotations) {
    const ts = estimateBaseBlockTimestamp(rot.blockNumber, headBlock, headTimestampSec);
    const fromMeta = describeSlot(kind, rot.fromIndex ?? 0);
    const toMeta = describeSlot(kind, rot.toIndex ?? 0);
    events.push({
      id: rot.id,
      ts,
      blockNumber: rot.blockNumber,
      txHash: rot.txHash,
      kind: "rotate",
      title: `Rotated → ${toMeta.shortLabel}`,
      detail: `${fromMeta.shortLabel} → ${toMeta.label}`,
      tone: toMeta.isShelter ? "amber" : kind === "v4-usdc" ? "cobalt" : "teal"
    });
  }

  for (const comp of compounds) {
    const ts = estimateBaseBlockTimestamp(comp.blockNumber, headBlock, headTimestampSec);
    const aeroNum = comp.aeroAmount ? Number(comp.aeroAmount) / 1e18 : 0;
    events.push({
      id: comp.id,
      ts,
      blockNumber: comp.blockNumber,
      txHash: comp.txHash,
      kind: "compound",
      title: `Compounded ${aeroNum >= 0.01 ? `${aeroNum.toFixed(1)} ` : ""}$AERO`,
      detail: `0%-fee auto-compound at Block #${comp.blockNumber.toString()}`,
      tone: "teal"
    });
  }

  const currentDesc = describeSlot(kind, currentActiveIndex);
  return {
    launchTs,
    segments,
    events,
    activeLpPct: totalSec > 0 ? (lpSec / totalSec) * 100 : currentDesc.isShelter ? 0 : 100,
    shelterPct: totalSec > 0 ? (shelterSec / totalSec) * 100 : currentDesc.isShelter ? 100 : 0,
    totalRotations: rotations.length,
    totalCompounds: compounds.length,
    currentSlotLabel: currentDesc.label,
    currentIsShelter: currentDesc.isShelter
  };
}

let cachedV3Overlay: { fetchedAt: number; data: V3EthBtcOverlayData } | null = null;

/**
 * Loads live on-chain v3 EthBtcMetaVault ($34k+ live TVL, ~39d Base history) cleanly in read-only mode
 * so visitors can compare v4 and v3 live on-chain regime timelines side-by-side.
 */
export async function fetchV3EthBtcOverlay(
  publicClient: any,
  settings: ProtocolConnectionSettings,
  headBlock: bigint | null
): Promise<V3EthBtcOverlayData | null> {
  if (!publicClient || settings.mode === "local-fork") return null;
  const now = Date.now();
  if (cachedV3Overlay && now - cachedV3Overlay.fetchedAt < 90_000) {
    return cachedV3Overlay.data;
  }

  const addr = (v3Deploy as { ethBtcMetaVault?: Address }).ethBtcMetaVault;
  const deployBlock = BigInt((v3Deploy as { metaDeployBlock?: number }).metaDeployBlock ?? 61789667);
  if (!addr) return null;

  try {
    const v3Settings: ProtocolConnectionSettings = {
      ...settings,
      release: "v3",
      ethBtcMetaVault: addr,
      metaDeployBlock: deployBlock
    };

    const [snapRaw, history] = await Promise.all([
      publicClient.readContract({
        address: addr,
        abi: ETH_BTC_META_VAULT_V3_ABI,
        functionName: "getMetaVaultSnapshot",
        args: ["0x0000000000000000000000000000000000000000"]
      }),
      fetchEthBtcMetaVaultHistory(v3Settings, addr, headBlock)
    ]);

    const s = snapRaw as {
      activeIndex?: number | bigint;
      tvlUsdX18?: bigint;
      totalRotations?: number | bigint;
    };

    const data: V3EthBtcOverlayData = {
      activeIndex: Number(s?.activeIndex ?? 3),
      tvlUsdX18: BigInt(s?.tvlUsdX18 ?? 0n),
      totalRotations: Number(s?.totalRotations ?? 0),
      history,
      deployBlock,
      address: addr
    };
    cachedV3Overlay = { fetchedAt: now, data };
    return data;
  } catch {
    return null;
  }
}
