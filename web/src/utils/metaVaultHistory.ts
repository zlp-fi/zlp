import { type Address, decodeEventLog, formatEther, formatUnits, zeroAddress } from "viem";
import {
  ETH_BTC_META_EVENTS_ABI,
  ETH_BTC_META_V4_EVENTS_ABI,
  META_VAULT_EVENTS_ABI,
  META_VAULT_V3_EVENTS_ABI,
  META_VAULT_V4_EVENTS_ABI
} from "../config/abis";
import localDeploy from "../config/deployments.json";
import {
  PROTOCOL_DEPLOY_BLOCK,
  type ProtocolConnectionSettings,
  buildLogsPublicClient
} from "../config/network";

export const META_CANDIDATE_META = [
  {
    index: 0,
    shortLabel: "ETH / USDC",
    feeTierLabel: "CL100",
    pairGroupLabel: "ETH/USDC Pair",
    swapCostType: "Twin ($0 Bridge)"
  },
  {
    index: 1,
    shortLabel: "ETH / USDC",
    feeTierLabel: "CL50",
    pairGroupLabel: "ETH/USDC Pair",
    swapCostType: "Twin ($0 Bridge)"
  },
  {
    index: 2,
    shortLabel: "BTC / USDC",
    feeTierLabel: "CL100",
    pairGroupLabel: "BTC/USDC Pair",
    swapCostType: "1-Leg CL1 (0.85 bps)"
  },
  {
    index: 3,
    shortLabel: "BTC / USDC",
    feeTierLabel: "CL50",
    pairGroupLabel: "BTC/USDC Pair",
    swapCostType: "1-Leg CL1 (0.85 bps)"
  },
  {
    index: 4,
    shortLabel: "ETH / BTC",
    feeTierLabel: "CL10",
    pairGroupLabel: "ETH/BTC Pair",
    swapCostType: "1-Leg Bridge"
  }
] as const;

export const V3_USDC_CANDIDATE_META = [
  {
    index: 0,
    shortLabel: "ETH / USDC",
    feeTierLabel: "CL100 ±3%",
    pairGroupLabel: "ETH/USDC Tight",
    swapCostType: "Twin ($0 Bridge)"
  },
  {
    index: 1,
    shortLabel: "ETH / USDC",
    feeTierLabel: "CL50 ±3%",
    pairGroupLabel: "ETH/USDC Tight",
    swapCostType: "Twin ($0 Bridge)"
  },
  {
    index: 2,
    shortLabel: "BTC / USDC",
    feeTierLabel: "CL100 ±3%",
    pairGroupLabel: "BTC/USDC Tight",
    swapCostType: "Twin / 1-Hop CL1"
  },
  {
    index: 3,
    shortLabel: "BTC / USDC",
    feeTierLabel: "CL50 ±3%",
    pairGroupLabel: "BTC/USDC Tight",
    swapCostType: "Twin / 1-Hop CL1"
  },
  {
    index: 4,
    shortLabel: "BTC / USDC",
    feeTierLabel: "CL50 ±40% Wide",
    pairGroupLabel: "BTC Wide Bunker",
    swapCostType: "Low-LVR Vol Bunker"
  }
] as const;

export const V3_ETHBTC_CANDIDATE_META = [
  {
    index: 0,
    shortLabel: "ETH / BTC",
    feeTierLabel: "CL1 ±1.5%",
    pairGroupLabel: "Tight Band",
    swapCostType: "Zero-Swap Twin"
  },
  {
    index: 1,
    shortLabel: "ETH / BTC",
    feeTierLabel: "CL10 ±1.5%",
    pairGroupLabel: "Tight Band",
    swapCostType: "Zero-Swap Twin"
  },
  {
    index: 2,
    shortLabel: "ETH / BTC",
    feeTierLabel: "CL1 ±25% Wide",
    pairGroupLabel: "Wide Bunker",
    swapCostType: "Low-LVR Vol Bunker"
  },
  {
    index: 3,
    shortLabel: "ETH / BTC",
    feeTierLabel: "CL10 ±25% Wide",
    pairGroupLabel: "Wide Bunker",
    swapCostType: "Low-LVR Vol Bunker"
  }
] as const;

export const V4_USDC_CANDIDATE_META = [
  {
    index: 0,
    shortLabel: "ETH / USDC",
    feeTierLabel: "CL50 ±2%",
    pairGroupLabel: "ETH/USDC Single-Sided",
    swapCostType: "Zero-Swap Trailing · AUTO"
  },
  {
    index: 1,
    shortLabel: "ETH / USDC",
    feeTierLabel: "CL100 ±2%",
    pairGroupLabel: "ETH/USDC Straddle",
    swapCostType: "1-Tick Straddle · AUTO"
  },
  {
    index: 2,
    shortLabel: "BTC / USDC",
    feeTierLabel: "CL50 ±2%",
    pairGroupLabel: "BTC/USDC Single-Sided",
    swapCostType: "Zero-Swap Trailing · AUTO"
  },
  {
    index: 3,
    shortLabel: "BTC / USDC",
    feeTierLabel: "CL100 ±2%",
    pairGroupLabel: "BTC/USDC Straddle",
    swapCostType: "1-Tick Straddle · AUTO"
  },
  {
    index: 4,
    shortLabel: "100% USDC",
    feeTierLabel: "Cash Shelter",
    pairGroupLabel: "Idle USDC Bunker",
    swapCostType: "0% LVR · 0% Crash Risk"
  }
] as const;

export const V4_ETHBTC_CANDIDATE_META = [
  {
    index: 0,
    shortLabel: "ETH / BTC",
    feeTierLabel: "CL1 ±1.0%",
    pairGroupLabel: "Tight Single-Sided",
    swapCostType: "Zero-Swap Twin · AUTO"
  },
  {
    index: 1,
    shortLabel: "ETH / BTC",
    feeTierLabel: "CL10 ±1.0%",
    pairGroupLabel: "Tight Single-Sided",
    swapCostType: "Zero-Swap Twin · AUTO"
  },
  {
    index: 2,
    shortLabel: "50/50 Spot",
    feeTierLabel: "Idle Bunker",
    pairGroupLabel: "WETH + cbBTC Spot",
    swapCostType: "0% LVR · 0% External Risk"
  }
] as const;

export interface MetaVaultSnapshotData {
  activeIndex: number;
  activeCoreVault: Address;
  activePairGroup: number;
  totalSupply: bigint;
  accountedCoreShares: bigint;
  unlockedCoreShares: bigint;
  lockedProfitCoreShares: bigint;
  tvlUsdX18: bigint;
  sharePriceUsdcX18: bigint;
  currentLiveAprBps: bigint;
  currentNetAprBps?: bigint;
  candidateVaultsAprBps: readonly bigint[];
  candidateVaultsLvrBps?: readonly bigint[];
  candidateVaultsNetAprBps?: readonly bigint[];
  candidateEligible: readonly boolean[];
  candidateCoreVaults: readonly Address[];
  ethEwmaVarBps?: bigint;
  btcEwmaVarBps?: bigint;
  ethFastVarBps?: bigint;
  ethSlowVarBps?: bigint;
  btcFastVarBps?: bigint;
  btcSlowVarBps?: bigint;
  ethVolUpdatedAt?: number;
  btcVolUpdatedAt?: number;
  bunkerUsdc?: bigint;
  canRotateNow: boolean;
  recommendedTargetIndex: number;
  rotationReason: string;
  lastRotationAt: number;
  totalRotations: number;
  cumulativeAeroCompounded: bigint;
  pendingAero: bigint;
  userMetaShares: bigint;
  userValueUsdcX18: bigint;
  userWalletUsdc: bigint;
}

export interface EthBtcSnapshotData {
  activeIndex: number;
  activeCoreVault: Address;
  activeWidthGroup: number;
  totalSupply: bigint;
  accountedCoreShares: bigint;
  unlockedCoreShares: bigint;
  lockedProfitCoreShares: bigint;
  tvlUsdX18: bigint;
  tvlWethX18: bigint;
  sharePriceUsdX18: bigint;
  sharePriceWethX18: bigint;
  currentLiveAprBps: bigint;
  currentNetAprBps: bigint;
  candidateVaultsAprBps: readonly bigint[];
  candidateVaultsLvrBps: readonly bigint[];
  candidateVaultsNetAprBps: readonly bigint[];
  candidateEligible: readonly boolean[];
  candidateCoreVaults: readonly Address[];
  ethBtcEwmaVarBps: bigint;
  ethBtcFastVarBps?: bigint;
  ethBtcSlowVarBps?: bigint;
  ethBtcVolUpdatedAt: number;
  bunkerWeth?: bigint;
  bunkerBtc?: bigint;
  canRotateNow: boolean;
  recommendedTargetIndex: number;
  rotationReason: string;
  lastRotationAt: number;
  totalRotations: number;
  cumulativeAeroCompounded: bigint;
  pendingAero: bigint;
  userMetaShares: bigint;
  userValueUsdX18: bigint;
  userValueWethX18: bigint;
  userWalletWeth: bigint;
  userWalletUsdc: bigint;
}

export type MetaActivityKind =
  | "meta_deposit"
  | "meta_withdraw"
  | "meta_rotate"
  | "meta_compound";

export interface MetaActivityItem {
  id: string;
  txHash: `0x${string}`;
  blockNumber: bigint;
  logIndex: number;
  kind: MetaActivityKind;
  isEmergency?: boolean;
  actor: Address;
  receiver?: Address;
  activeIdx?: number;
  fromIndex?: number;
  toIndex?: number;
  usdcAmount?: bigint;
  tokenInOrOut?: Address;
  tokenAmount?: bigint;
  metaShares?: bigint;
  token0?: Address;
  amount0?: bigint;
  token1?: Address;
  amount1?: bigint;
  fromAprBps?: bigint;
  toAprBps?: bigint;
  aeroAmount?: bigint;
  navAfterUsdX18?: bigint;
}

export interface MetaVaultHistorySummary {
  metaVault: Address;
  activities: MetaActivityItem[];
}

export interface UserMetaPerformance {
  hasActivity: boolean;
  depositedUsdc: number;
  withdrawnUsdc: number;
  liveValueUsdc: number;
  netUsdcPnl: number;
  netUsdcPnlPct: number;
}

export const META_DEPLOY_BLOCK: bigint = BigInt(
  (localDeploy as { metaDeployBlock?: number; deployBlock?: number }).metaDeployBlock ??
    (localDeploy as { deployBlock?: number }).deployBlock ??
    Number(PROTOCOL_DEPLOY_BLOCK)
);

const SAFE_FINALITY_BLOCKS = 64n;

interface SerializedMetaActivityItem {
  id: string;
  txHash: `0x${string}`;
  blockNumber: string;
  logIndex: number;
  kind: MetaActivityKind;
  isEmergency?: boolean;
  actor: Address;
  receiver?: Address;
  activeIdx?: number;
  fromIndex?: number;
  toIndex?: number;
  usdcAmount?: string;
  tokenInOrOut?: Address;
  tokenAmount?: string;
  metaShares?: string;
  token0?: Address;
  amount0?: string;
  token1?: Address;
  amount1?: string;
  fromAprBps?: string;
  toAprBps?: string;
  aeroAmount?: string;
  navAfterUsdX18?: string;
}

interface CachedMetaLogPayload {
  version: 1;
  fromBlock: string;
  toBlock: string;
  items: SerializedMetaActivityItem[];
}

function serializeMetaItem(it: MetaActivityItem): SerializedMetaActivityItem {
  return {
    id: it.id,
    txHash: it.txHash,
    blockNumber: it.blockNumber.toString(),
    logIndex: it.logIndex,
    kind: it.kind,
    isEmergency: it.isEmergency,
    actor: it.actor,
    receiver: it.receiver,
    activeIdx: it.activeIdx,
    fromIndex: it.fromIndex,
    toIndex: it.toIndex,
    usdcAmount: it.usdcAmount?.toString(),
    tokenInOrOut: it.tokenInOrOut,
    tokenAmount: it.tokenAmount?.toString(),
    metaShares: it.metaShares?.toString(),
    token0: it.token0,
    amount0: it.amount0?.toString(),
    token1: it.token1,
    amount1: it.amount1?.toString(),
    fromAprBps: it.fromAprBps?.toString(),
    toAprBps: it.toAprBps?.toString(),
    aeroAmount: it.aeroAmount?.toString(),
    navAfterUsdX18: it.navAfterUsdX18?.toString()
  };
}

function deserializeMetaItem(raw: SerializedMetaActivityItem): MetaActivityItem {
  return {
    id: raw.id,
    txHash: raw.txHash,
    blockNumber: BigInt(raw.blockNumber),
    logIndex: raw.logIndex,
    kind: raw.kind,
    isEmergency: raw.isEmergency,
    actor: raw.actor,
    receiver: raw.receiver,
    activeIdx: raw.activeIdx,
    fromIndex: raw.fromIndex,
    toIndex: raw.toIndex,
    usdcAmount: raw.usdcAmount !== undefined ? BigInt(raw.usdcAmount) : undefined,
    tokenInOrOut: raw.tokenInOrOut,
    tokenAmount: raw.tokenAmount !== undefined ? BigInt(raw.tokenAmount) : undefined,
    metaShares: raw.metaShares !== undefined ? BigInt(raw.metaShares) : undefined,
    token0: raw.token0,
    amount0: raw.amount0 !== undefined ? BigInt(raw.amount0) : undefined,
    token1: raw.token1,
    amount1: raw.amount1 !== undefined ? BigInt(raw.amount1) : undefined,
    fromAprBps: raw.fromAprBps !== undefined ? BigInt(raw.fromAprBps) : undefined,
    toAprBps: raw.toAprBps !== undefined ? BigInt(raw.toAprBps) : undefined,
    aeroAmount: raw.aeroAmount !== undefined ? BigInt(raw.aeroAmount) : undefined,
    navAfterUsdX18:
      raw.navAfterUsdX18 !== undefined ? BigInt(raw.navAfterUsdX18) : undefined
  };
}

function getMetaCacheKey(mode: string, metaVault: Address): string {
  return `aeroalm_metahist_v3_${mode}_${metaVault.toLowerCase()}`;
}

export async function fetchMetaVaultHistory(
  settings: ProtocolConnectionSettings,
  metaVault: Address,
  headBlockHint: bigint | null
): Promise<MetaVaultHistorySummary> {
  if (metaVault === zeroAddress) {
    return { metaVault, activities: [] };
  }

  const client = buildLogsPublicClient(settings);
  const head = headBlockHint ?? (await client.getBlockNumber());
  const startBlock =
    settings.mode === "local-fork" ? 0n : settings.metaDeployBlock ?? META_DEPLOY_BLOCK;

  if (head < startBlock) {
    return { metaVault, activities: [] };
  }

  let cachedItems: MetaActivityItem[] = [];
  let scanFrom = startBlock;
  try {
    const rawCache = localStorage.getItem(getMetaCacheKey(settings.mode, metaVault));
    if (rawCache) {
      const parsed = JSON.parse(rawCache) as CachedMetaLogPayload;
      if (parsed.version === 1 && BigInt(parsed.fromBlock) === startBlock) {
        const cachedTo = BigInt(parsed.toBlock);
        if (cachedTo <= head) {
          cachedItems = parsed.items.map(deserializeMetaItem);
          scanFrom =
            cachedTo > SAFE_FINALITY_BLOCKS ? cachedTo - SAFE_FINALITY_BLOCKS : startBlock;
        }
      }
    }
  } catch {
    // Ignore invalid cache
  }

  const byId = new Map<string, MetaActivityItem>();
  for (const existing of cachedItems) {
    if (existing.blockNumber < scanFrom) {
      byId.set(existing.id, existing);
    }
  }

  let cursor = scanFrom;
  let chunkSize = 40_000n;

  while (cursor <= head) {
    const to = cursor + chunkSize - 1n > head ? head : cursor + chunkSize - 1n;
    try {
      const logs = await client.getLogs({
        address: metaVault,
        fromBlock: cursor,
        toBlock: to
      });

      for (const raw of logs) {
        try {
          const evAbi =
            settings.release === "v4"
              ? META_VAULT_V4_EVENTS_ABI
              : settings.release === "v3"
              ? META_VAULT_V3_EVENTS_ABI
              : META_VAULT_EVENTS_ABI;
          const decoded = decodeEventLog({
            abi: evAbi as any,
            data: raw.data,
            topics: raw.topics
          }) as { eventName: string; args: Record<string, any> };
          const blockNumber = raw.blockNumber ?? cursor;
          const logIndex = Number(raw.logIndex ?? 0);
          const txHash = (raw.transactionHash ?? "0x0") as `0x${string}`;
          const id = `${txHash}:${logIndex}`;

          if (decoded.eventName === "MetaDeposit") {
            byId.set(id, {
              id,
              txHash,
              blockNumber,
              logIndex,
              kind: "meta_deposit",
              actor: decoded.args.sender,
              receiver: decoded.args.receiver,
              activeIdx: Number(decoded.args.activeIdx),
              usdcAmount: decoded.args.usdcIn,
              metaShares: decoded.args.metaSharesOut
            });
          } else if (decoded.eventName === "MetaWithdraw") {
            byId.set(id, {
              id,
              txHash,
              blockNumber,
              logIndex,
              kind: "meta_withdraw",
              actor: decoded.args.sender,
              receiver: decoded.args.receiver,
              activeIdx: Number(decoded.args.activeIdx),
              usdcAmount: decoded.args.usdcOut,
              metaShares: decoded.args.metaSharesBurned
            });
          } else if (decoded.eventName === "MetaEmergencyWithdraw") {
            byId.set(id, {
              id,
              txHash,
              blockNumber,
              logIndex,
              kind: "meta_withdraw",
              isEmergency: true,
              actor: decoded.args.sender,
              receiver: decoded.args.receiver,
              activeIdx: Number(decoded.args.activeIdx),
              metaShares: decoded.args.metaSharesBurned,
              token0: decoded.args.token0,
              amount0: decoded.args.amount0,
              token1: decoded.args.token1,
              amount1: decoded.args.amount1
            });
          } else if (decoded.eventName === "MetaRotated") {
            byId.set(id, {
              id,
              txHash,
              blockNumber,
              logIndex,
              kind: "meta_rotate",
              actor: decoded.args.caller,
              fromIndex: Number(decoded.args.fromIndex),
              toIndex: Number(decoded.args.toIndex),
              fromAprBps: decoded.args.fromNetAprBps ?? decoded.args.fromAprBps,
              toAprBps: decoded.args.toNetAprBps ?? decoded.args.toAprBps,
              aeroAmount: decoded.args.aeroCompounded,
              navAfterUsdX18: decoded.args.navAfterUsdX18
            });
          } else if (decoded.eventName === "MetaAeroCompounded") {
            byId.set(id, {
              id,
              txHash,
              blockNumber,
              logIndex,
              kind: "meta_compound",
              actor: decoded.args.caller,
              activeIdx: Number(decoded.args.activeIdx),
              aeroAmount: decoded.args.aeroSpent
            });
          }
        } catch {
          // Ignore non-matching ERC20 Transfer/Approval events
        }
      }
      cursor = to + 1n;
    } catch (err) {
      if (chunkSize > 5_000n) {
        chunkSize = chunkSize / 2n;
      } else {
        // Never silently skip a failed block window and cache corrupt PnL history
        throw err;
      }
    }
  }

  const items = Array.from(byId.values()).sort((a, b) =>
    a.blockNumber === b.blockNumber
      ? b.logIndex - a.logIndex
      : a.blockNumber > b.blockNumber
      ? -1
      : 1
  );

  try {
    const safeTo = head > SAFE_FINALITY_BLOCKS ? head - SAFE_FINALITY_BLOCKS : head;
    const payload: CachedMetaLogPayload = {
      version: 1,
      fromBlock: startBlock.toString(),
      toBlock: safeTo.toString(),
      items: items.filter((i) => i.blockNumber <= safeTo).map(serializeMetaItem)
    };
    localStorage.setItem(getMetaCacheKey(settings.mode, metaVault), JSON.stringify(payload));
  } catch {
    // Ignore storage quota errors
  }

  return { metaVault, activities: items };
}

export function estimateMetaWithdrawUsdc(
  ev: MetaActivityItem,
  sharePriceUsdcX18: bigint
): number {
  if (!ev.isEmergency && ev.usdcAmount !== undefined) {
    return Number(formatUnits(ev.usdcAmount, 6));
  }
  const sharePx =
    sharePriceUsdcX18 > 0n ? Number(formatEther(sharePriceUsdcX18)) : 1;
  if (ev.metaShares !== undefined) {
    return Number(formatEther(ev.metaShares)) * sharePx;
  }
  return ev.usdcAmount !== undefined ? Number(formatUnits(ev.usdcAmount, 6)) : 0;
}

export function computeUserMetaPerformance(
  snap: MetaVaultSnapshotData | null,
  history: MetaVaultHistorySummary | null,
  user: Address
): UserMetaPerformance | null {
  if (!snap || user === zeroAddress) return null;
  const target = user.toLowerCase();

  let depRaw = 0n;
  let withdrawnUsdc = 0;
  let txCount = 0;

  if (history) {
    for (const ev of history.activities) {
      if (
        ev.kind === "meta_deposit" &&
        (ev.receiver?.toLowerCase() === target || ev.actor.toLowerCase() === target)
      ) {
        depRaw += ev.usdcAmount ?? 0n;
        txCount++;
      } else if (
        ev.kind === "meta_withdraw" &&
        (ev.actor.toLowerCase() === target || ev.receiver?.toLowerCase() === target)
      ) {
        withdrawnUsdc += estimateMetaWithdrawUsdc(ev, snap.sharePriceUsdcX18);
        txCount++;
      }
    }
  }

  const depositedUsdc = Number(formatUnits(depRaw, 6));
  const withdrawableUsdc = Number(formatEther(snap.userValueUsdcX18));
  const vestingProfitX18 =
    snap.unlockedCoreShares > 0n && snap.lockedProfitCoreShares > 0n
      ? (snap.userValueUsdcX18 * snap.lockedProfitCoreShares) /
        snap.unlockedCoreShares
      : 0n;
  const vestingProfitUsdc = Number(formatEther(vestingProfitX18));
  // Include 6h anti-sandwich vesting profit in True Value so PnL never dips when $AERO compounds
  const liveValueUsdc = withdrawableUsdc + vestingProfitUsdc;
  const hasActivity = txCount > 0 || snap.userMetaShares > 0n;

  const netUsdcPnl =
    depositedUsdc > 0 ? liveValueUsdc + withdrawnUsdc - depositedUsdc : 0;
  const netUsdcPnlPct = depositedUsdc > 0 ? (netUsdcPnl / depositedUsdc) * 100 : 0;

  return {
    hasActivity,
    depositedUsdc,
    withdrawnUsdc,
    liveValueUsdc,
    netUsdcPnl,
    netUsdcPnlPct
  };
}

export async function fetchEthBtcMetaVaultHistory(
  settings: ProtocolConnectionSettings,
  ethBtcMetaVault: Address,
  headBlockHint: bigint | null
): Promise<MetaVaultHistorySummary> {
  if (ethBtcMetaVault === zeroAddress) {
    return { metaVault: ethBtcMetaVault, activities: [] };
  }

  const client = buildLogsPublicClient(settings);
  const head = headBlockHint ?? (await client.getBlockNumber());
  const startBlock =
    settings.mode === "local-fork" ? 0n : settings.metaDeployBlock ?? META_DEPLOY_BLOCK;
  if (head < startBlock) {
    return { metaVault: ethBtcMetaVault, activities: [] };
  }

  const byId = new Map<string, MetaActivityItem>();
  let cursor = startBlock;
  let chunkSize = 40_000n;

  while (cursor <= head) {
    const to = cursor + chunkSize - 1n > head ? head : cursor + chunkSize - 1n;
    try {
      const logs = await client.getLogs({
        address: ethBtcMetaVault,
        fromBlock: cursor,
        toBlock: to
      });
      for (const raw of logs) {
        try {
          const decoded = decodeEventLog({
            abi: (settings.release === "v4" ? ETH_BTC_META_V4_EVENTS_ABI : ETH_BTC_META_EVENTS_ABI) as any,
            data: raw.data,
            topics: raw.topics
          }) as { eventName: string; args: Record<string, any> };
          const blockNumber = raw.blockNumber ?? cursor;
          const logIndex = Number(raw.logIndex ?? 0);
          const txHash = (raw.transactionHash ?? "0x0") as `0x${string}`;
          const id = `${txHash}:${logIndex}`;

          if (decoded.eventName === "MetaDeposit") {
            byId.set(id, {
              id,
              txHash,
              blockNumber,
              logIndex,
              kind: "meta_deposit",
              actor: decoded.args.sender,
              receiver: decoded.args.receiver,
              activeIdx: Number(decoded.args.activeIdx),
              tokenInOrOut: decoded.args.tokenIn,
              tokenAmount: decoded.args.amountIn,
              metaShares: decoded.args.metaSharesOut
            });
          } else if (decoded.eventName === "MetaWithdraw") {
            byId.set(id, {
              id,
              txHash,
              blockNumber,
              logIndex,
              kind: "meta_withdraw",
              actor: decoded.args.sender,
              receiver: decoded.args.receiver,
              activeIdx: Number(decoded.args.activeIdx),
              tokenInOrOut: decoded.args.tokenOut,
              tokenAmount: decoded.args.amountOut,
              metaShares: decoded.args.metaSharesBurned
            });
          } else if (decoded.eventName === "MetaEmergencyWithdraw") {
            byId.set(id, {
              id,
              txHash,
              blockNumber,
              logIndex,
              kind: "meta_withdraw",
              isEmergency: true,
              actor: decoded.args.sender,
              receiver: decoded.args.receiver,
              activeIdx: Number(decoded.args.activeIdx),
              metaShares: decoded.args.metaSharesBurned,
              token0: decoded.args.token0,
              amount0: decoded.args.amount0,
              token1: decoded.args.token1,
              amount1: decoded.args.amount1
            });
          } else if (decoded.eventName === "MetaRotated") {
            byId.set(id, {
              id,
              txHash,
              blockNumber,
              logIndex,
              kind: "meta_rotate",
              actor: decoded.args.caller,
              fromIndex: Number(decoded.args.fromIndex),
              toIndex: Number(decoded.args.toIndex),
              fromAprBps: decoded.args.fromNetAprBps,
              toAprBps: decoded.args.toNetAprBps,
              aeroAmount: decoded.args.aeroCompounded,
              navAfterUsdX18: decoded.args.navAfterUsdX18
            });
          } else if (decoded.eventName === "MetaAeroCompounded") {
            byId.set(id, {
              id,
              txHash,
              blockNumber,
              logIndex,
              kind: "meta_compound",
              actor: decoded.args.caller,
              activeIdx: Number(decoded.args.activeIdx),
              aeroAmount: decoded.args.aeroSpent
            });
          }
        } catch {
          // Ignore Transfer/Approval/VolatilityUpdated
        }
      }
      cursor = to + 1n;
    } catch {
      if (chunkSize > 5_000n) {
        chunkSize = chunkSize / 2n;
      } else {
        break;
      }
    }
  }

  const items = Array.from(byId.values()).sort((a, b) =>
    a.blockNumber === b.blockNumber
      ? b.logIndex - a.logIndex
      : a.blockNumber > b.blockNumber
      ? -1
      : 1
  );
  return { metaVault: ethBtcMetaVault, activities: items };
}
