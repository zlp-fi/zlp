import { type Address, formatEther, formatUnits, zeroAddress } from "viem";
import {
  USDC_META_VAULT_ABI,
  USDC_META_VAULT_V3_ABI,
  VAULT_LENS_ABI
} from "../config/abis";
import {
  type ProtocolConnectionSettings,
  buildLogsPublicClient
} from "../config/network";
import type { VaultSummaryData } from "./format";
import {
  META_DEPLOY_BLOCK,
  type MetaVaultHistorySummary,
  type MetaVaultSnapshotData
} from "./metaVaultHistory";
import type { VaultHistorySummary } from "./vaultHistory";

export type PortfolioTimeframe = "entry" | "1h" | "24h" | "7d" | "30d";

export interface CachedRawVaultSnap {
  userUsd: number;
  p0: number;
  p1: number;
  shareMult: number;
  aprPct: number;
}

export interface CachedRawBlockSnap {
  ts: number; // Unix seconds
  metaValUsd: number;
  metaSharePx: number;
  metaIdx: number;
  metaAprPct: number;
  vaults: Record<string, CachedRawVaultSnap>;
}

export interface PortfolioVaultPoint {
  coreVault: string;
  label: string;
  valueUsd: number;
  entryCostUsd: number;
  usdPnl: number;
  hodlUsd: number;
  alphaVsHodlUsd: number;
  shareMult: number;
  aprPct: number;
}

export interface PortfolioSeriesPoint {
  blockNumber: bigint;
  timestampSec: number;
  metaValueUsd: number;
  metaCostUsd: number;
  metaPnlUsd: number;
  metaSharePrice: number;
  metaActiveIdx: number;
  metaAprPct: number;
  directValueUsd: number;
  directCostUsd: number;
  directUsdPnl: number;
  directHodlUsd: number;
  directAlphaVsHodlUsd: number;
  totalValueUsd: number;
  totalCostUsd: number;
  totalUsdPnl: number;
  totalHodlBaselineUsd: number;
  totalStrategyEdgeUsd: number;
  vaults: Record<string, PortfolioVaultPoint>;
}

const BLOCKS_PER_WINDOW: Record<Exclude<PortfolioTimeframe, "entry">, bigint> = {
  "1h": 18_000n, // Base ~5 blocks/sec (0.2s Flashblocks)
  "24h": 432_000n,
  "7d": 3_024_000n,
  "30d": 12_960_000n
};

function getSnapCacheKey(mode: string, factory: Address, user: Address): string {
  return `aeroalm_arch_pts_v3_${mode}_${factory.toLowerCase()}_${user.toLowerCase()}`;
}

function loadSnapCache(
  mode: string,
  factory: Address,
  user: Address
): Record<string, CachedRawBlockSnap> {
  try {
    const raw = localStorage.getItem(getSnapCacheKey(mode, factory, user));
    if (!raw) return {};
    const parsed = JSON.parse(raw) as Record<string, CachedRawBlockSnap>;
    return parsed && typeof parsed === "object" ? parsed : {};
  } catch {
    return {};
  }
}

function saveSnapCache(
  mode: string,
  factory: Address,
  user: Address,
  cache: Record<string, CachedRawBlockSnap>
) {
  try {
    const keys = Object.keys(cache);
    if (keys.length > 260) {
      // Keep newest 220 + earliest 20 deposit checkpoints
      const sorted = keys.sort((a, b) => (BigInt(a) > BigInt(b) ? 1 : -1));
      const keep = new Set<string>([
        ...sorted.slice(0, 20),
        ...sorted.slice(sorted.length - 220)
      ]);
      const trimmed: Record<string, CachedRawBlockSnap> = {};
      for (const k of keep) trimmed[k] = cache[k];
      localStorage.setItem(getSnapCacheKey(mode, factory, user), JSON.stringify(trimmed));
      return;
    }
    localStorage.setItem(getSnapCacheKey(mode, factory, user), JSON.stringify(cache));
  } catch {
    // Ignore storage quota issues
  }
}

export function buildRawSnapFromLive(
  timestampSec: number,
  vaults: VaultSummaryData[],
  metaSnap: MetaVaultSnapshotData | null
): CachedRawBlockSnap {
  const vMap: Record<string, CachedRawVaultSnap> = {};
  for (const v of vaults) {
    const k = v.coreVault.toLowerCase();
    vMap[k] = {
      userUsd: Number(formatEther(v.userPositionUsdX18)),
      p0: Number(formatEther(v.price0UsdX18)),
      p1: Number(formatEther(v.price1UsdX18)),
      shareMult:
        v.autoSharePriceX18 > 0n ? Number(formatEther(v.autoSharePriceX18)) : 1,
      aprPct: Number(v.netAprBps) / 100
    };
  }

  const withdrawableMetaUsd = metaSnap ? Number(formatEther(metaSnap.userValueUsdcX18)) : 0;
  const vestingMetaUsd =
    metaSnap && metaSnap.unlockedCoreShares > 0n && metaSnap.lockedProfitCoreShares > 0n
      ? (withdrawableMetaUsd * Number(metaSnap.lockedProfitCoreShares)) /
        Number(metaSnap.unlockedCoreShares)
      : 0;

  return {
    ts: timestampSec,
    metaValUsd: withdrawableMetaUsd + vestingMetaUsd,
    metaSharePx:
      metaSnap && metaSnap.sharePriceUsdcX18 > 0n
        ? Number(formatEther(metaSnap.sharePriceUsdcX18))
        : 1,
    metaIdx: metaSnap ? metaSnap.activeIndex : 0,
    metaAprPct: metaSnap ? Number(metaSnap.currentLiveAprBps) / 100 : 0,
    vaults: vMap
  };
}

export function computePointFromRawSnap(
  blockNumber: bigint,
  snap: CachedRawBlockSnap,
  user: Address,
  vaultDefs: VaultSummaryData[],
  historyByVault: Record<string, VaultHistorySummary>,
  metaHistory: MetaVaultHistorySummary | null,
  snapLookup: Record<string, CachedRawBlockSnap>
): PortfolioSeriesPoint {
  const target = user.toLowerCase();

  // 1. Meta-Vault cumulative net USDC cost up to `blockNumber`
  let metaDepUsdc = 0;
  let metaWdUsdc = 0;
  if (metaHistory) {
    for (const ev of metaHistory.activities) {
      if (ev.blockNumber > blockNumber) continue;
      if (
        ev.kind === "meta_deposit" &&
        (ev.receiver?.toLowerCase() === target || ev.actor.toLowerCase() === target)
      ) {
        metaDepUsdc += Number(formatUnits(ev.usdcAmount ?? 0n, 6));
      } else if (
        ev.kind === "meta_withdraw" &&
        (ev.actor.toLowerCase() === target || ev.receiver?.toLowerCase() === target)
      ) {
        if (!ev.isEmergency && ev.usdcAmount !== undefined) {
          metaWdUsdc += Number(formatUnits(ev.usdcAmount, 6));
        } else {
          const evSnap = snapLookup[ev.blockNumber.toString()];
          const matchedVault =
            ev.token0 && ev.token1
              ? vaultDefs.find(
                  (vd) =>
                    vd.token0.toLowerCase() === ev.token0!.toLowerCase() &&
                    vd.token1.toLowerCase() === ev.token1!.toLowerCase()
                )
              : undefined;
          const evVs = matchedVault
            ? evSnap?.vaults[matchedVault.coreVault.toLowerCase()]
            : undefined;
          if (
            matchedVault &&
            evVs &&
            ev.amount0 !== undefined &&
            ev.amount1 !== undefined
          ) {
            metaWdUsdc +=
              Number(formatUnits(ev.amount0, matchedVault.decimals0)) * evVs.p0 +
              Number(formatUnits(ev.amount1, matchedVault.decimals1)) * evVs.p1;
          } else {
            const evPx = evSnap?.metaSharePx || snap.metaSharePx || 1;
            metaWdUsdc += Number(formatEther(ev.metaShares ?? 0n)) * evPx;
          }
        }
      }
    }
  }
  // Fallback if deposit log is still indexing while live balance is already > 0
  let metaCostUsd = Math.max(0, metaDepUsdc - metaWdUsdc);
  if (metaCostUsd === 0 && snap.metaValUsd > 0.01 && (!metaHistory || metaHistory.activities.length === 0)) {
    metaCostUsd = snap.metaValUsd;
  }
  const metaPnlUsd = snap.metaValUsd - metaCostUsd;

  // 2. Direct Vaults cumulative cost basis & HODL up to `blockNumber`
  let directValueUsd = 0;
  let directCostUsd = 0;
  let directHodlUsd = 0;
  const vaultPts: Record<string, PortfolioVaultPoint> = {};

  for (const v of vaultDefs) {
    const k = v.coreVault.toLowerCase();
    const vs = snap.vaults[k];
    const valUsd = vs ? vs.userUsd : 0;
    const p0Now = vs ? vs.p0 : Number(formatEther(v.price0UsdX18));
    const p1Now = vs ? vs.p1 : Number(formatEther(v.price1UsdX18));

    const hist = historyByVault[k];
    let dep0 = 0n;
    let dep1 = 0n;
    let wd0 = 0n;
    let wd1 = 0n;
    let entryCost = 0;
    let userEventCount = 0;

    if (hist) {
      for (const ev of hist.activities) {
        if (ev.blockNumber > blockNumber) continue;
        if (ev.actor.toLowerCase() !== target) continue;
        if (ev.kind === "deposit") {
          const a0 = ev.amount0 ?? 0n;
          const a1 = ev.amount1 ?? 0n;
          dep0 += a0;
          dep1 += a1;
          userEventCount++;
          const evSnap = snapLookup[ev.blockNumber.toString()]?.vaults[k];
          const ep0 = evSnap ? evSnap.p0 : p0Now;
          const ep1 = evSnap ? evSnap.p1 : p1Now;
          entryCost +=
            Number(formatUnits(a0, v.decimals0)) * ep0 +
            Number(formatUnits(a1, v.decimals1)) * ep1;
        } else if (ev.kind === "withdraw") {
          const a0 = ev.amount0 ?? 0n;
          const a1 = ev.amount1 ?? 0n;
          wd0 += a0;
          wd1 += a1;
          userEventCount++;
          const evSnap = snapLookup[ev.blockNumber.toString()]?.vaults[k];
          const ep0 = evSnap ? evSnap.p0 : p0Now;
          const ep1 = evSnap ? evSnap.p1 : p1Now;
          entryCost -=
            Number(formatUnits(a0, v.decimals0)) * ep0 +
            Number(formatUnits(a1, v.decimals1)) * ep1;
        }
      }
    }

    const net0 = dep0 > wd0 ? dep0 - wd0 : 0n;
    const net1 = dep1 > wd1 ? dep1 - wd1 : 0n;
    let hodlUsd =
      Number(formatUnits(net0, v.decimals0)) * p0Now +
      Number(formatUnits(net1, v.decimals1)) * p1Now;

    let cleanCost = Math.max(0, entryCost);
    if (userEventCount === 0 && valUsd > 0.01) {
      cleanCost = valUsd;
      hodlUsd = valUsd;
    }

    if (valUsd > 0.005 || userEventCount > 0) {
      const usdPnl = valUsd - cleanCost;
      const alphaVsHodlUsd = valUsd - hodlUsd;
      vaultPts[k] = {
        coreVault: k,
        label: `${v.symbol0} / ${v.symbol1} CL${v.tickSpacing}`,
        valueUsd: valUsd,
        entryCostUsd: cleanCost,
        usdPnl,
        hodlUsd,
        alphaVsHodlUsd,
        shareMult: vs ? vs.shareMult : 1,
        aprPct: vs ? vs.aprPct : Number(v.netAprBps) / 100
      };
      directValueUsd += valUsd;
      directCostUsd += cleanCost;
      directHodlUsd += hodlUsd;
    }
  }

  const directUsdPnl = directValueUsd - directCostUsd;
  const directAlphaVsHodlUsd = directValueUsd - directHodlUsd;
  const totalValueUsd = snap.metaValUsd + directValueUsd;
  const totalCostUsd = metaCostUsd + directCostUsd;
  const totalUsdPnl = totalValueUsd - totalCostUsd;
  const totalHodlBaselineUsd = metaCostUsd + directHodlUsd;
  const totalStrategyEdgeUsd = metaPnlUsd + directAlphaVsHodlUsd;

  return {
    blockNumber,
    timestampSec: snap.ts,
    metaValueUsd: snap.metaValUsd,
    metaCostUsd,
    metaPnlUsd,
    metaSharePrice: snap.metaSharePx,
    metaActiveIdx: snap.metaIdx,
    metaAprPct: snap.metaAprPct,
    directValueUsd,
    directCostUsd,
    directUsdPnl,
    directHodlUsd,
    directAlphaVsHodlUsd,
    totalValueUsd,
    totalCostUsd,
    totalUsdPnl,
    totalHodlBaselineUsd,
    totalStrategyEdgeUsd,
    vaults: vaultPts
  };
}

export async function fetchPortfolioArchiveSeries(params: {
  settings: ProtocolConnectionSettings;
  user: Address;
  headBlock: bigint;
  timeframe: PortfolioTimeframe;
  vaults: VaultSummaryData[];
  metaSnap: MetaVaultSnapshotData | null;
  historyByVault: Record<string, VaultHistorySummary>;
  metaHistory: MetaVaultHistorySummary | null;
}): Promise<{
  points: PortfolioSeriesPoint[];
  snapCache: Record<string, CachedRawBlockSnap>;
  firstEntryBlock: bigint | null;
}> {
  const {
    settings,
    user,
    headBlock,
    timeframe,
    vaults,
    metaSnap,
    historyByVault,
    metaHistory
  } = params;

  if (user === zeroAddress || vaults.length === 0) {
    return { points: [], snapCache: {}, firstEntryBlock: null };
  }

  const target = user.toLowerCase();
  const cashflowBlocks = new Set<bigint>();

  if (metaHistory) {
    for (const ev of metaHistory.activities) {
      if (
        (ev.kind === "meta_deposit" || ev.kind === "meta_withdraw") &&
        (ev.actor.toLowerCase() === target || ev.receiver?.toLowerCase() === target)
      ) {
        cashflowBlocks.add(ev.blockNumber);
      }
    }
  }
  for (const hist of Object.values(historyByVault)) {
    for (const ev of hist.activities) {
      if (
        (ev.kind === "deposit" || ev.kind === "withdraw") &&
        ev.actor.toLowerCase() === target
      ) {
        cashflowBlocks.add(ev.blockNumber);
      }
    }
  }

  const hasLiveHolding =
    (metaSnap && metaSnap.userMetaShares > 0n) ||
    vaults.some((v) => v.userEffectiveCoreShares > 0n);

  if (cashflowBlocks.size === 0 && !hasLiveHolding) {
    return { points: [], snapCache: {}, firstEntryBlock: null };
  }

  const sortedCashflows = Array.from(cashflowBlocks).sort((a, b) =>
    a < b ? -1 : a > b ? 1 : 0
  );
  const firstEntryBlock =
    sortedCashflows.length > 0
      ? sortedCashflows[0]
      : headBlock > 600n
      ? headBlock - 600n
      : headBlock;

  let startBlock = firstEntryBlock;
  if (timeframe !== "entry") {
    const win = BLOCKS_PER_WINDOW[timeframe];
    const candidateStart = headBlock > win ? headBlock - win : firstEntryBlock;
    if (candidateStart > firstEntryBlock) {
      startBlock = candidateStart;
    }
  }
  if (startBlock > headBlock) startBlock = headBlock;

  // Build sample blocks: all cashflow blocks (for exact entry cost pricing) + 12 evenly spaced points across [startBlock, headBlock]
  const sampleSet = new Set<string>();
  for (const cb of sortedCashflows) {
    if (cb <= headBlock) sampleSet.add(cb.toString());
  }
  sampleSet.add(startBlock.toString());
  sampleSet.add(headBlock.toString());

  const steps = 12;
  const span = headBlock - startBlock;
  if (span > 0n) {
    for (let i = 1; i < steps; i++) {
      const b = startBlock + (span * BigInt(i)) / BigInt(steps);
      sampleSet.add(b.toString());
    }
  }

  const allNeededBlocks = Array.from(sampleSet)
    .map((s) => BigInt(s))
    .sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));

  const cache = loadSnapCache(settings.mode, settings.factory, user);
  const nowSec = Math.floor(Date.now() / 1000);

  // Populate live head snapshot directly from current UI state (0 RPC cost)
  cache[headBlock.toString()] = buildRawSnapFromLive(nowSec, vaults, metaSnap);

  const missingBlocks = allNeededBlocks.filter(
    (b) => b < headBlock && !cache[b.toString()]
  );

  if (missingBlocks.length > 0) {
    const client = buildLogsPublicClient(settings);
    const metaGenesis = settings.metaDeployBlock ?? META_DEPLOY_BLOCK;
    const batchSize = 4;
    for (let i = 0; i < missingBlocks.length; i += batchSize) {
      const chunk = missingBlocks.slice(i, i + batchSize);
      await Promise.all(
        chunk.map(async (b) => {
          try {
            const [blk, rawSummaries, rawMeta] = await Promise.all([
              client.getBlock({ blockNumber: b }),
              settings.lens !== zeroAddress
                ? settings.release === "v3"
                  ? client.readContract({
                      address: settings.lens,
                      abi: VAULT_LENS_ABI,
                      functionName: "getVaultSummaries",
                      args: [settings.factory, 0n, 32n, user],
                      blockNumber: b
                    })
                  : client.readContract({
                      address: settings.lens,
                      abi: VAULT_LENS_ABI,
                      functionName: "getAllVaultSummaries",
                      args: [settings.factory, user],
                      blockNumber: b
                    })
                : Promise.resolve([]),
              settings.metaVault !== zeroAddress && b >= metaGenesis
                ? client
                    .readContract({
                      address: settings.metaVault,
                      abi:
                        settings.release === "v3"
                          ? USDC_META_VAULT_V3_ABI
                          : USDC_META_VAULT_ABI,
                      functionName: "getMetaVaultSnapshot",
                      args: [user],
                      blockNumber: b
                    })
                    .catch(() => null)
                : Promise.resolve(null)
            ]);

            cache[b.toString()] = buildRawSnapFromLive(
              Number(blk.timestamp),
              rawSummaries as unknown as VaultSummaryData[],
              (rawMeta as unknown as MetaVaultSnapshotData) ?? null
            );
          } catch {
            // Skip block if pruned on custom non-archive RPC
          }
        })
      );
    }
    saveSnapCache(settings.mode, settings.factory, user, cache);
  }

  const displayBlocks = allNeededBlocks.filter(
    (b) => b >= startBlock && Boolean(cache[b.toString()])
  );

  const points = displayBlocks.map((b) =>
    computePointFromRawSnap(
      b,
      cache[b.toString()],
      user,
      vaults,
      historyByVault,
      metaHistory,
      cache
    )
  );

  return { points, snapCache: cache, firstEntryBlock };
}
