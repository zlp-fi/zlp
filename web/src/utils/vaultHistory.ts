import { type Address, decodeEventLog, zeroAddress } from "viem";
import { VAULT_EVENTS_ABI } from "../config/abis";
import {
  PROTOCOL_DEPLOY_BLOCK,
  type ProtocolConnectionSettings,
  buildLogsPublicClient
} from "../config/network";
import { type VaultSummaryData, tokenRawToUsd } from "./format";

const DEAD_ADDRESS = "0x000000000000000000000000000000000000dead";
const SAFE_FINALITY_BLOCKS = 64n;

export type VaultActivityKind =
  | "deposit"
  | "withdraw"
  | "rebalance"
  | "harvest"
  | "consolidate"
  | "claim"
  | "toggle"
  | "poke"
  | "mode_switch";

export interface VaultActivityItem {
  id: string;
  txHash: `0x${string}`;
  blockNumber: bigint;
  logIndex: number;
  kind: VaultActivityKind;
  actor: Address;
  isAutoCompound?: boolean;
  toggleDirection?: "OFF_TO_ON" | "ON_TO_OFF";
  amount0?: bigint;
  amount1?: bigint;
  shares?: bigint;
  aeroAmount?: bigint;
  coreSharesAdded?: bigint;
  newLower?: number;
  newUpper?: number;
  swapAmountIn?: bigint;
  swapAmountOut?: bigint;
  addedLiquidity?: bigint;
  newYieldState?: number;
}

export interface VaultHistorySummary {
  coreVault: Address;
  scannedFromBlock: bigint;
  scannedToBlock: bigint;
  totalRebalances: number;
  totalHarvests: number;
  totalConsolidations: number;
  totalDeposits: number;
  totalWithdrawals: number;
  totalAeroCompounded: bigint;
  totalAeroClaimedRaw: bigint;
  activities: VaultActivityItem[];
}

export interface UserVaultPerformance {
  userAddress: Address;
  hasHistoricalOrLiveActivity: boolean;
  depositCount: number;
  withdrawCount: number;
  deposited0: bigint;
  deposited1: bigint;
  withdrawn0: bigint;
  withdrawn1: bigint;
  claimedAero: bigint;
  pendingAero: bigint;
  liveAmount0: bigint;
  liveAmount1: bigint;
  livePositionUsd: number;
  depositedAtCurrentPricesUsd: number;
  withdrawnAtCurrentPricesUsd: number;
  netPrincipalAtCurrentPricesUsd: number;
  earnedAeroUsd: number;
  totalStrategyValueUsd: number;
  hodlComparisonUsd: number;
  hodlComparisonPct: number;
}

interface SerializedActivityItem {
  id: string;
  txHash: `0x${string}`;
  blockNumber: string;
  logIndex: number;
  kind: VaultActivityKind;
  actor: Address;
  isAutoCompound?: boolean;
  toggleDirection?: "OFF_TO_ON" | "ON_TO_OFF";
  amount0?: string;
  amount1?: string;
  shares?: string;
  aeroAmount?: string;
  coreSharesAdded?: string;
  newLower?: number;
  newUpper?: number;
  swapAmountIn?: string;
  swapAmountOut?: string;
  addedLiquidity?: string;
  newYieldState?: number;
}

interface CachedVaultLogPayload {
  version: 1;
  fromBlock: string;
  toBlock: string;
  items: SerializedActivityItem[];
}

function serializeItem(item: VaultActivityItem): SerializedActivityItem {
  return {
    id: item.id,
    txHash: item.txHash,
    blockNumber: item.blockNumber.toString(),
    logIndex: item.logIndex,
    kind: item.kind,
    actor: item.actor,
    isAutoCompound: item.isAutoCompound,
    toggleDirection: item.toggleDirection,
    amount0: item.amount0?.toString(),
    amount1: item.amount1?.toString(),
    shares: item.shares?.toString(),
    aeroAmount: item.aeroAmount?.toString(),
    coreSharesAdded: item.coreSharesAdded?.toString(),
    newLower: item.newLower,
    newUpper: item.newUpper,
    swapAmountIn: item.swapAmountIn?.toString(),
    swapAmountOut: item.swapAmountOut?.toString(),
    addedLiquidity: item.addedLiquidity?.toString(),
    newYieldState: item.newYieldState
  };
}

function deserializeItem(raw: SerializedActivityItem): VaultActivityItem {
  return {
    id: raw.id,
    txHash: raw.txHash,
    blockNumber: BigInt(raw.blockNumber),
    logIndex: raw.logIndex,
    kind: raw.kind,
    actor: raw.actor,
    isAutoCompound: raw.isAutoCompound,
    toggleDirection: raw.toggleDirection,
    amount0: raw.amount0 !== undefined ? BigInt(raw.amount0) : undefined,
    amount1: raw.amount1 !== undefined ? BigInt(raw.amount1) : undefined,
    shares: raw.shares !== undefined ? BigInt(raw.shares) : undefined,
    aeroAmount: raw.aeroAmount !== undefined ? BigInt(raw.aeroAmount) : undefined,
    coreSharesAdded:
      raw.coreSharesAdded !== undefined ? BigInt(raw.coreSharesAdded) : undefined,
    newLower: raw.newLower,
    newUpper: raw.newUpper,
    swapAmountIn: raw.swapAmountIn !== undefined ? BigInt(raw.swapAmountIn) : undefined,
    swapAmountOut: raw.swapAmountOut !== undefined ? BigInt(raw.swapAmountOut) : undefined,
    addedLiquidity:
      raw.addedLiquidity !== undefined ? BigInt(raw.addedLiquidity) : undefined,
    newYieldState: raw.newYieldState
  };
}

function getCacheKey(mode: string, coreVault: Address): string {
  return `aeroalm_hist_v1_${mode}_${coreVault.toLowerCase()}`;
}

function loadCachedHistory(
  mode: string,
  coreVault: Address,
  expectedFromBlock: bigint
): { toBlock: bigint; items: VaultActivityItem[] } | null {
  try {
    const raw = localStorage.getItem(getCacheKey(mode, coreVault));
    if (!raw) return null;
    const parsed = JSON.parse(raw) as CachedVaultLogPayload;
    if (parsed.version !== 1 || BigInt(parsed.fromBlock) !== expectedFromBlock) {
      return null;
    }
    return {
      toBlock: BigInt(parsed.toBlock),
      items: parsed.items.map(deserializeItem)
    };
  } catch {
    return null;
  }
}

function saveCachedHistory(
  mode: string,
  coreVault: Address,
  fromBlock: bigint,
  toBlock: bigint,
  items: VaultActivityItem[]
) {
  try {
    const payload: CachedVaultLogPayload = {
      version: 1,
      fromBlock: fromBlock.toString(),
      toBlock: toBlock.toString(),
      items: items.map(serializeItem)
    };
    localStorage.setItem(getCacheKey(mode, coreVault), JSON.stringify(payload));
  } catch {
    // Ignore storage quota errors cleanly
  }
}

async function fetchRawLogsChunked(
  client: ReturnType<typeof buildLogsPublicClient>,
  addresses: Address[],
  fromBlock: bigint,
  toBlock: bigint
) {
  if (fromBlock > toBlock) return [];
  const allLogs: Awaited<ReturnType<typeof client.getLogs>> = [];
  let cursor = fromBlock;
  let chunkSize = 40_000n;

  while (cursor <= toBlock) {
    const end = cursor + chunkSize - 1n > toBlock ? toBlock : cursor + chunkSize - 1n;
    try {
      const chunkLogs = await client.getLogs({
        address: addresses,
        fromBlock: cursor,
        toBlock: end
      });
      allLogs.push(...chunkLogs);
      cursor = end + 1n;
    } catch (err) {
      if (chunkSize > 9_000n) {
        chunkSize = 9_000n;
        continue;
      }
      if (chunkSize > 2_000n) {
        chunkSize = 2_000n;
        continue;
      }
      throw err;
    }
  }
  return allLogs;
}

function parseLogsIntoActivities(
  rawLogs: Awaited<ReturnType<ReturnType<typeof buildLogsPublicClient>["getLogs"]>>,
  coreVault: Address,
  autoVault: Address,
  routerAddress: Address
): VaultActivityItem[] {
  const coreLc = coreVault.toLowerCase();
  const autoLc = autoVault.toLowerCase();
  const routerLc = routerAddress.toLowerCase();
  const zeroLc = zeroAddress.toLowerCase();

  const isInfraAddr = (addr: string) => {
    const lc = addr.toLowerCase();
    return (
      lc === zeroLc ||
      lc === DEAD_ADDRESS ||
      lc === coreLc ||
      lc === autoLc ||
      lc === routerLc
    );
  };

  type DecodedEntry = {
    addressLc: string;
    txHash: `0x${string}`;
    blockNumber: bigint;
    logIndex: number;
    eventName: string;
    args: Record<string, any>;
  };

  const byTx = new Map<`0x${string}`, DecodedEntry[]>();

  for (const log of rawLogs) {
    if (!log.transactionHash || log.blockNumber === null) continue;
    try {
      const decoded = decodeEventLog({
        abi: VAULT_EVENTS_ABI,
        data: log.data,
        topics: log.topics,
        strict: false
      });
      if (!decoded.eventName) continue;
      const entry: DecodedEntry = {
        addressLc: log.address.toLowerCase(),
        txHash: log.transactionHash,
        blockNumber: log.blockNumber,
        logIndex: log.logIndex ?? 0,
        eventName: decoded.eventName,
        args: (decoded.args ?? {}) as Record<string, any>
      };
      const arr = byTx.get(log.transactionHash) ?? [];
      arr.push(entry);
      byTx.set(log.transactionHash, arr);
    } catch {
      // Skip unrelated event topics cleanly
    }
  }

  const activities: VaultActivityItem[] = [];

  for (const [txHash, entries] of byTx.entries()) {
    entries.sort((a, b) => a.logIndex - b.logIndex);

    const harvestEvt = entries.find(
      (e) => e.addressLc === autoLc && e.eventName === "AeroHarvested"
    );
    const depositedEvt = entries.find(
      (e) => e.addressLc === coreLc && e.eventName === "Deposited"
    );
    const withdrawnEvt = entries.find(
      (e) => e.addressLc === coreLc && e.eventName === "Withdrawn"
    );

    // Track user share mints/transfers to attribute Router actions accurately
    const autoMintUser = entries.find(
      (e) =>
        e.addressLc === autoLc &&
        e.eventName === "Transfer" &&
        String(e.args.from ?? "").toLowerCase() === zeroLc &&
        !isInfraAddr(String(e.args.to ?? ""))
    );
    const autoFromUser = entries.find(
      (e) =>
        e.addressLc === autoLc &&
        e.eventName === "Transfer" &&
        !isInfraAddr(String(e.args.from ?? ""))
    );
    const coreFromUser = entries.find(
      (e) =>
        e.addressLc === coreLc &&
        e.eventName === "Transfer" &&
        !isInfraAddr(String(e.args.from ?? ""))
    );
    const coreToUser = entries.find(
      (e) =>
        e.addressLc === coreLc &&
        e.eventName === "Transfer" &&
        !isInfraAddr(String(e.args.to ?? ""))
    );

    // 1. Auto-Compound Harvest (`harvestAero` internally calls `CoreVault.deposit`, so emit only `harvest`)
    if (harvestEvt) {
      activities.push({
        id: `${txHash}_${harvestEvt.logIndex}`,
        txHash,
        blockNumber: harvestEvt.blockNumber,
        logIndex: harvestEvt.logIndex,
        kind: "harvest",
        actor: harvestEvt.args.caller as Address,
        aeroAmount: BigInt(harvestEvt.args.aeroSpent ?? 0n),
        coreSharesAdded: BigInt(harvestEvt.args.coreSharesAdded ?? 0n),
        amount0: depositedEvt ? BigInt(depositedEvt.args.amount0Used ?? 0n) : undefined,
        amount1: depositedEvt ? BigInt(depositedEvt.args.amount1Used ?? 0n) : undefined
      });
    } else if (depositedEvt) {
      // 2. User Deposit / Single-Token Zap
      const receiverRaw = String(depositedEvt.args.receiver ?? zeroAddress) as Address;
      const senderRaw = String(depositedEvt.args.sender ?? zeroAddress) as Address;
      const isAuto = Boolean(autoMintUser) || receiverRaw.toLowerCase() === autoLc;
      const actor: Address = autoMintUser
        ? (autoMintUser.args.to as Address)
        : !isInfraAddr(receiverRaw)
        ? receiverRaw
        : senderRaw;

      activities.push({
        id: `${txHash}_${depositedEvt.logIndex}`,
        txHash,
        blockNumber: depositedEvt.blockNumber,
        logIndex: depositedEvt.logIndex,
        kind: "deposit",
        actor,
        isAutoCompound: isAuto,
        shares: BigInt(depositedEvt.args.shares ?? 0n),
        amount0: BigInt(depositedEvt.args.amount0Used ?? 0n),
        amount1: BigInt(depositedEvt.args.amount1Used ?? 0n)
      });
    }

    // 3. User Withdrawal
    if (withdrawnEvt) {
      const receiverRaw = String(withdrawnEvt.args.receiver ?? zeroAddress) as Address;
      const senderRaw = String(withdrawnEvt.args.sender ?? zeroAddress) as Address;
      const isAuto = Boolean(autoFromUser);
      const actor: Address = autoFromUser
        ? (autoFromUser.args.from as Address)
        : coreFromUser
        ? (coreFromUser.args.from as Address)
        : !isInfraAddr(receiverRaw)
        ? receiverRaw
        : senderRaw;

      activities.push({
        id: `${txHash}_${withdrawnEvt.logIndex}`,
        txHash,
        blockNumber: withdrawnEvt.blockNumber,
        logIndex: withdrawnEvt.logIndex,
        kind: "withdraw",
        actor,
        isAutoCompound: isAuto,
        shares: BigInt(withdrawnEvt.args.shares ?? 0n),
        amount0: BigInt(withdrawnEvt.args.amount0Out ?? 0n),
        amount1: BigInt(withdrawnEvt.args.amount1Out ?? 0n)
      });
    }

    // 4. 1-Click Auto-Compound Toggle (`OFF <-> ON` share wrap without pool deposit/withdraw)
    if (!harvestEvt && !depositedEvt && !withdrawnEvt) {
      if (autoMintUser && coreFromUser) {
        activities.push({
          id: `${txHash}_${autoMintUser.logIndex}`,
          txHash,
          blockNumber: autoMintUser.blockNumber,
          logIndex: autoMintUser.logIndex,
          kind: "toggle",
          actor: autoMintUser.args.to as Address,
          toggleDirection: "OFF_TO_ON",
          shares: BigInt(coreFromUser.args.value ?? 0n)
        });
      } else if (autoFromUser && coreToUser) {
        activities.push({
          id: `${txHash}_${coreToUser.logIndex}`,
          txHash,
          blockNumber: coreToUser.blockNumber,
          logIndex: coreToUser.logIndex,
          kind: "toggle",
          actor: coreToUser.args.to as Address,
          toggleDirection: "ON_TO_OFF",
          shares: BigInt(coreToUser.args.value ?? 0n)
        });
      }
    }

    // 5. Rebalances, Claims, Consolidations, Mode Switches, Pokes
    for (const e of entries) {
      if (e.addressLc === coreLc && e.eventName === "Rebalanced") {
        activities.push({
          id: `${txHash}_${e.logIndex}`,
          txHash,
          blockNumber: e.blockNumber,
          logIndex: e.logIndex,
          kind: "rebalance",
          actor: e.args.caller as Address,
          newLower: Number(e.args.newLower ?? 0),
          newUpper: Number(e.args.newUpper ?? 0),
          swapAmountIn: BigInt(e.args.swapAmountIn ?? 0n),
          swapAmountOut: BigInt(e.args.swapAmountOut ?? 0n)
        });
      } else if (e.addressLc === coreLc && e.eventName === "AeroClaimed") {
        const acct = String(e.args.account ?? zeroAddress) as Address;
        const rec = String(e.args.recipient ?? zeroAddress) as Address;
        // Skip internal AutoVault harvest claims so we don't duplicate `AeroHarvested`
        if (acct.toLowerCase() !== autoLc && rec.toLowerCase() !== autoLc) {
          activities.push({
            id: `${txHash}_${e.logIndex}`,
            txHash,
            blockNumber: e.blockNumber,
            logIndex: e.logIndex,
            kind: "claim",
            actor: !isInfraAddr(rec) ? rec : acct,
            aeroAmount: BigInt(e.args.amount ?? 0n)
          });
        }
      } else if (e.addressLc === coreLc && e.eventName === "StagingConsolidated") {
        activities.push({
          id: `${txHash}_${e.logIndex}`,
          txHash,
          blockNumber: e.blockNumber,
          logIndex: e.logIndex,
          kind: "consolidate",
          actor: zeroAddress,
          addedLiquidity: BigInt(e.args.addedLiquidity ?? 0n)
        });
      } else if (e.addressLc === coreLc && e.eventName === "YieldModeSwitched") {
        activities.push({
          id: `${txHash}_${e.logIndex}`,
          txHash,
          blockNumber: e.blockNumber,
          logIndex: e.logIndex,
          kind: "mode_switch",
          actor: zeroAddress,
          newYieldState: Number(e.args.newState ?? 0)
        });
      } else if (e.addressLc === coreLc && e.eventName === "OutOfRangePoked") {
        activities.push({
          id: `${txHash}_${e.logIndex}`,
          txHash,
          blockNumber: e.blockNumber,
          logIndex: e.logIndex,
          kind: "poke",
          actor: zeroAddress
        });
      }
    }
  }

  activities.sort((a, b) => {
    if (a.blockNumber !== b.blockNumber) {
      return a.blockNumber > b.blockNumber ? -1 : 1;
    }
    return b.logIndex - a.logIndex;
  });

  return activities;
}

export async function fetchVaultHistorySummary(
  settings: ProtocolConnectionSettings,
  vault: Pick<VaultSummaryData, "coreVault" | "autoVault">,
  knownLatestBlock?: bigint | null
): Promise<VaultHistorySummary> {
  const client = buildLogsPublicClient(settings);
  const head = knownLatestBlock ?? (await client.getBlockNumber());
  const genesisBlock =
    settings.mode === "local-fork"
      ? head > 25_000n
        ? head - 25_000n
        : 0n
      : settings.deployBlock ?? PROTOCOL_DEPLOY_BLOCK;

  const fromBlock = head >= genesisBlock ? genesisBlock : 0n;
  const cached = loadCachedHistory(settings.mode, vault.coreVault, fromBlock);

  let finalizedItems: VaultActivityItem[] = [];
  let tailFromBlock = fromBlock;

  if (cached && cached.toBlock >= fromBlock && cached.toBlock <= head) {
    finalizedItems = cached.items;
    tailFromBlock = cached.toBlock + 1n;
  }

  const rawTailLogs = await fetchRawLogsChunked(
    client,
    [vault.coreVault, vault.autoVault],
    tailFromBlock,
    head
  );
  const tailItems = parseLogsIntoActivities(
    rawTailLogs,
    vault.coreVault,
    vault.autoVault,
    settings.router
  );

  // Deduplicate & merge
  const mergedMap = new Map<string, VaultActivityItem>();
  for (const it of finalizedItems) mergedMap.set(it.id, it);
  for (const it of tailItems) mergedMap.set(it.id, it);

  const activities = Array.from(mergedMap.values()).sort((a, b) => {
    if (a.blockNumber !== b.blockNumber) {
      return a.blockNumber > b.blockNumber ? -1 : 1;
    }
    return b.logIndex - a.logIndex;
  });

  // Persist finalized prefix (`<= head - 64`) in localStorage for instant future loads
  const safeBlock = head > SAFE_FINALITY_BLOCKS ? head - SAFE_FINALITY_BLOCKS : 0n;
  if (safeBlock > fromBlock && (!cached || safeBlock > cached.toBlock)) {
    const safeItems = activities.filter((it) => it.blockNumber <= safeBlock);
    saveCachedHistory(settings.mode, vault.coreVault, fromBlock, safeBlock, safeItems);
  }

  let totalRebalances = 0;
  let totalHarvests = 0;
  let totalConsolidations = 0;
  let totalDeposits = 0;
  let totalWithdrawals = 0;
  let totalAeroCompounded = 0n;
  let totalAeroClaimedRaw = 0n;

  for (const it of activities) {
    if (it.kind === "rebalance") totalRebalances++;
    else if (it.kind === "harvest") {
      totalHarvests++;
      totalAeroCompounded += it.aeroAmount ?? 0n;
    } else if (it.kind === "consolidate") totalConsolidations++;
    else if (it.kind === "deposit") totalDeposits++;
    else if (it.kind === "withdraw") totalWithdrawals++;
    else if (it.kind === "claim") totalAeroClaimedRaw += it.aeroAmount ?? 0n;
  }

  return {
    coreVault: vault.coreVault,
    scannedFromBlock: fromBlock,
    scannedToBlock: head,
    totalRebalances,
    totalHarvests,
    totalConsolidations,
    totalDeposits,
    totalWithdrawals,
    totalAeroCompounded,
    totalAeroClaimedRaw,
    activities
  };
}

/**
 * Computes exact wallet cost-basis, realized withdrawals, earned $AERO, and Strategy-vs-HODL alpha
 * by combining on-chain event history with live VaultLens balances.
 */
export function computeUserVaultPerformance(
  vault: VaultSummaryData,
  history: VaultHistorySummary | null,
  userAddress: Address | undefined
): UserVaultPerformance | null {
  if (!userAddress || userAddress === zeroAddress) return null;
  const targetLc = userAddress.toLowerCase();

  let depositCount = 0;
  let withdrawCount = 0;
  let deposited0 = 0n;
  let deposited1 = 0n;
  let withdrawn0 = 0n;
  let withdrawn1 = 0n;
  let claimedAero = 0n;

  if (history) {
    for (const it of history.activities) {
      if (it.actor.toLowerCase() !== targetLc) continue;
      if (it.kind === "deposit") {
        depositCount++;
        deposited0 += it.amount0 ?? 0n;
        deposited1 += it.amount1 ?? 0n;
      } else if (it.kind === "withdraw") {
        withdrawCount++;
        withdrawn0 += it.amount0 ?? 0n;
        withdrawn1 += it.amount1 ?? 0n;
      } else if (it.kind === "claim") {
        claimedAero += it.aeroAmount ?? 0n;
      }
    }
  }

  const liveAmount0 = vault.userAmount0;
  const liveAmount1 = vault.userAmount1;
  const pendingAero = vault.userPendingAero;

  const livePositionUsd =
    tokenRawToUsd(liveAmount0, vault.decimals0, vault.price0UsdX18) +
    tokenRawToUsd(liveAmount1, vault.decimals1, vault.price1UsdX18);

  const depositedAtCurrentPricesUsd =
    tokenRawToUsd(deposited0, vault.decimals0, vault.price0UsdX18) +
    tokenRawToUsd(deposited1, vault.decimals1, vault.price1UsdX18);

  const withdrawnAtCurrentPricesUsd =
    tokenRawToUsd(withdrawn0, vault.decimals0, vault.price0UsdX18) +
    tokenRawToUsd(withdrawn1, vault.decimals1, vault.price1UsdX18);

  const earnedAeroUsd = tokenRawToUsd(
    claimedAero + pendingAero,
    18,
    vault.aeroPriceUsdX18
  );

  const netPrincipalAtCurrentPricesUsd = Math.max(
    0,
    depositedAtCurrentPricesUsd - withdrawnAtCurrentPricesUsd
  );

  const totalStrategyValueUsd =
    livePositionUsd + withdrawnAtCurrentPricesUsd + earnedAeroUsd;

  const hodlComparisonUsd =
    depositedAtCurrentPricesUsd > 0
      ? totalStrategyValueUsd - depositedAtCurrentPricesUsd
      : 0;

  const hodlComparisonPct =
    depositedAtCurrentPricesUsd > 0.0001
      ? (hodlComparisonUsd / depositedAtCurrentPricesUsd) * 100
      : 0;

  const hasHistoricalOrLiveActivity =
    depositCount > 0 ||
    withdrawCount > 0 ||
    claimedAero > 0n ||
    vault.userEffectiveCoreShares > 0n ||
    pendingAero > 0n;

  return {
    userAddress,
    hasHistoricalOrLiveActivity,
    depositCount,
    withdrawCount,
    deposited0,
    deposited1,
    withdrawn0,
    withdrawn1,
    claimedAero,
    pendingAero,
    liveAmount0,
    liveAmount1,
    livePositionUsd,
    depositedAtCurrentPricesUsd,
    withdrawnAtCurrentPricesUsd,
    netPrincipalAtCurrentPricesUsd,
    earnedAeroUsd,
    totalStrategyValueUsd,
    hodlComparisonUsd,
    hodlComparisonPct
  };
}
