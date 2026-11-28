import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  type Address,
  type Hex,
  type LocalAccount,
  decodeEventLog,
  formatEther,
  isAddress,
  parseEther,
  zeroAddress
} from "viem";
import { ERC20_BALANCE_ABI } from "./abis.js";
import {
  CHAINLINK_FEED_ABI,
  CL_POOL_SLOT0_ABI,
  CORE_VAULT_V4_KEEPER_ABI,
  ETH_BTC_META_VAULT_V4_KEEPER_ABI,
  FREEVERT_SELF_REPAY_KEEPER_ABI,
  MORPHO_BLUE_KEEPER_ABI,
  USDC_META_VAULT_V4_KEEPER_ABI
} from "./v4Abis.js";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const AERO_BASE = "0x3f5bF3EdAc59d650D8fDf9657a71F2f904A3a4Ee" as Address;
const MORPHO_BLUE_BASE = "0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb" as Address;
const CHAINLINK_ETH_USD_BASE = "0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70" as Address;

export interface V4CoreSpec {
  label: string;
  address: Address;
  metaKind: "ethBtc" | "usdc";
  slotIdx: number;
}

// Immutable canonical Base Mainnet ZLP (zlp.fi) v4 + Morpho Blue Self-Repaying Loan deployment (block 63020811)
export const CANONICAL_V4_DEPLOY = {
  deployBlock: 63020811n,
  ethBtcMetaVault: "0x36662a82b9EB4217BD5E10e1899822b59Df4dA75" as Address, // zlpETHBTC
  usdcMetaVault: "0x7AFB6443859Db39E42139657B30846089097016b" as Address,   // zlpUSDC
  selfRepayController: "0x3f81DdE24c32631AF6b494DF0681C27A2EF615c6" as Address,
  markets: [
    {
      label: "zlpUSDC/USDC",
      marketId: "0xb0fb6f2124ed3c0ce94a698b1efaeffd01a27770965f279be0b85c2000717acf" as Hex
    },
    {
      label: "zlpETHBTC/USDC",
      marketId: "0xaa96f4ba75d7d32c1edff7de7398ef73e4a13c08b05bac0b667d8a0ac4252311" as Hex
    },
    {
      label: "zlpETHBTC/WETH",
      marketId: "0xd413fa51cd4c919e5029ad7be1d76e05c744bdc6dfc86f17dd6e58edd90d6099" as Hex
    }
  ],
  cores: [
    {
      label: "zlpCORE ETH/BTC CL1 ±1%",
      address: "0xCa9381F7603A416CDe61440ef4b184e7d1f1c3cA" as Address,
      metaKind: "ethBtc",
      slotIdx: 0
    },
    {
      label: "zlpCORE ETH/BTC CL10 ±1%",
      address: "0x9EdD724e9B412ea6f522F4Dec8A93f9111763033" as Address,
      metaKind: "ethBtc",
      slotIdx: 1
    },
    {
      label: "zlpCORE ETH/USDC CL50 ±2%",
      address: "0xC02e2cF26E5E04C10A6CbA5aa5fB53a613294E99" as Address,
      metaKind: "usdc",
      slotIdx: 0
    },
    {
      label: "zlpCORE ETH/USDC CL100 ±2%",
      address: "0x81Af5b60616fD80023AE16234d7457d79bCbf470" as Address,
      metaKind: "usdc",
      slotIdx: 1
    },
    {
      label: "zlpCORE BTC/USDC CL50 ±2%",
      address: "0x3C048138eAA7BdA7DF130b424f831A1b7116D3CA" as Address,
      metaKind: "usdc",
      slotIdx: 2
    },
    {
      label: "zlpCORE BTC/USDC CL100 ±2%",
      address: "0x2599Cc223cF7e7Ef9D45Cce5a426e22B9f3e0CBe" as Address,
      metaKind: "usdc",
      slotIdx: 3
    }
  ] as readonly V4CoreSpec[]
} as const;

export const CANONICAL_V4_TARGETS: readonly Address[] = [
  CANONICAL_V4_DEPLOY.ethBtcMetaVault,
  CANONICAL_V4_DEPLOY.usdcMetaVault,
  CANONICAL_V4_DEPLOY.selfRepayController,
  ...CANONICAL_V4_DEPLOY.cores.map((c) => c.address)
];

const V4_USDC_LABELS = [
  "ETH/USDC CL50",
  "ETH/USDC CL100",
  "BTC/USDC CL50",
  "BTC/USDC CL100",
  "Idle 100% USDC Shelter"
] as const;

const V4_ETHBTC_LABELS = [
  "ETH/BTC CL1",
  "ETH/BTC CL10",
  "Idle 50/50 Spot Bunker"
] as const;

interface PendingRotate {
  targetIdx: number;
  sinceSec: number;
  lastOkSec: number;
}

interface SelfRepayBorrowerCache {
  lastScannedBlock: string;
  entries: string[]; // "marketId:userLower"
}

export interface V4KeeperDeps {
  publicClient: any;
  executeTx: (
    label: string,
    target: Address,
    abi: readonly unknown[],
    functionName: string,
    fnArgs?: readonly unknown[],
    opts?: { emergency?: boolean }
  ) => Promise<boolean>;
  account?: LocalAccount;
  dryRun: boolean;
  minActiveTvlUsd: bigint;
  fixedMetaCompoundAero: bigint | null;
  v4RotConfirmSec: number;
  v4PokeFeesIntervalSec: number;
  v4AllowFeeModeSwitch: boolean;
  estimateTxGasUsd: (
    gasPriceWei: bigint,
    ethPriceUsdX18: bigint,
    estGasUnits: number,
    floorUsd?: number
  ) => number;
  computeOptimalHarvestAero: (
    tvlUsdX18: bigint,
    ethPriceUsdX18: bigint,
    aeroPriceUsdX18: bigint,
    gasPriceWei: bigint,
    estGasUnits: number,
    minFloorAero: number
  ) => { thresholdWei: bigint; targetAero: number; targetUsd: number };
}

function sigPct(varBps: bigint | number): string {
  const n = Number(varBps);
  if (!Number.isFinite(n) || n <= 0) return "0";
  return Math.round(Math.sqrt(n / 10_000) * 100).toString();
}

export function createV4KeeperRunner(deps: V4KeeperDeps) {
  const {
    publicClient,
    executeTx,
    account,
    dryRun,
    minActiveTvlUsd,
    fixedMetaCompoundAero,
    v4RotConfirmSec,
    v4PokeFeesIntervalSec,
    v4AllowFeeModeSwitch,
    estimateTxGasUsd,
    computeOptimalHarvestAero
  } = deps;

  const poolByCore = new Map<string, Address>();
  const recentPokeOor = new Map<string, number>();
  const recentPokeDrift = new Map<string, number>();
  const recentAuctionArm = new Map<string, number>();
  const recentPokeFees = new Map<string, number>();
  const recentConsolidate = new Map<string, number>();
  const recentYieldCheck = new Map<string, number>();
  const recentVolPoke = new Map<string, number>();
  const pendingRotByMeta = new Map<string, PendingRotate>();
  const rotFailCounts = new Map<string, number>();
  const rotBackoffUntil = new Map<string, number>();
  const loanActionBackoff = new Map<string, number>();

  // Incremental Self-Repay borrower discovery cache
  const borrowerCacheFile = path.resolve(__dirname, "../.selfrepay-borrowers-v4.json");
  let lastBorrowerScanAt = 0;
  let lastScannedBlock = CANONICAL_V4_DEPLOY.deployBlock - 1n;
  const knownBorrowerPairs = new Set<string>();

  // Load persisted borrower index + optional SELF_REPAY_WATCH_USERS env
  try {
    if (fs.existsSync(borrowerCacheFile)) {
      const parsed = JSON.parse(fs.readFileSync(borrowerCacheFile, "utf8")) as SelfRepayBorrowerCache;
      if (parsed && typeof parsed.lastScannedBlock === "string" && Array.isArray(parsed.entries)) {
        const blk = BigInt(parsed.lastScannedBlock);
        if (blk >= CANONICAL_V4_DEPLOY.deployBlock - 1n) {
          lastScannedBlock = blk;
          for (const e of parsed.entries) knownBorrowerPairs.add(e.toLowerCase());
        }
      }
    }
  } catch {}

  const watchUsersEnv = process.env.SELF_REPAY_WATCH_USERS?.trim();
  if (watchUsersEnv) {
    for (const part of watchUsersEnv.split(",").map((s) => s.trim()).filter(Boolean)) {
      if (isAddress(part)) {
        for (const m of CANONICAL_V4_DEPLOY.markets) {
          knownBorrowerPairs.add(`${m.marketId.toLowerCase()}:${part.toLowerCase()}`);
        }
      }
    }
  }

  const saveBorrowerCache = () => {
    if (dryRun) return;
    try {
      const tmp = `${borrowerCacheFile}.tmp.${process.pid}`;
      const payload: SelfRepayBorrowerCache = {
        lastScannedBlock: lastScannedBlock.toString(),
        entries: Array.from(knownBorrowerPairs)
      };
      fs.writeFileSync(tmp, JSON.stringify(payload));
      fs.renameSync(tmp, borrowerCacheFile);
    } catch {}
  };

  let logChunkSize = 5_000n;
  const canonicalMarketIdSet = new Set(
    CANONICAL_V4_DEPLOY.markets.map((m) => m.marketId.toLowerCase())
  );

  // [C-03] Resilient borrower discovery: dynamic chunk sizing, 32-block overlap, 2-block finality lag,
  //        plus Morpho Blue `Borrow` log discovery across all 3 canonical markets.
  const scanSelfRepayLogs = async (blockNumber: bigint, blockTimestamp: number) => {
    if (blockTimestamp - lastBorrowerScanAt < 60) return;
    lastBorrowerScanAt = blockTimestamp;

    const safeTip = blockNumber > 2n ? blockNumber - 2n : blockNumber;
    const minDeploy = CANONICAL_V4_DEPLOY.deployBlock;
    const overlapFrom =
      lastScannedBlock > minDeploy + 32n ? lastScannedBlock - 32n : minDeploy;
    if (overlapFrom > safeTip) return;

    let cursor = overlapFrom;
    let updated = false;
    let chunksThisCall = 0;
    const maxChunksPerCall = 12;

    while (cursor <= safeTip && chunksThisCall < maxChunksPerCall) {
      const toBlock = cursor + logChunkSize - 1n > safeTip ? safeTip : cursor + logChunkSize - 1n;
      try {
        const [ctrlLogs, morphoBorrowLogs] = await Promise.all([
          publicClient.getLogs({
            address: CANONICAL_V4_DEPLOY.selfRepayController,
            fromBlock: cursor,
            toBlock
          }),
          publicClient.getLogs({
            address: MORPHO_BLUE_BASE,
            event: MORPHO_BLUE_KEEPER_ABI[1],
            fromBlock: cursor,
            toBlock
          })
        ]);
        for (const raw of ctrlLogs) {
          try {
            const dec = decodeEventLog({
              abi: FREEVERT_SELF_REPAY_KEEPER_ABI,
              data: raw.data,
              topics: raw.topics
            }) as { eventName: string; args: { marketId?: Hex; user?: Address } };
            if (
              (dec.eventName === "LoanConfigured" ||
                dec.eventName === "SelfRepayingLoanOpened" ||
                dec.eventName === "LeveragedLoopOpened") &&
              dec.args.marketId &&
              dec.args.user
            ) {
              knownBorrowerPairs.add(
                `${dec.args.marketId.toLowerCase()}:${dec.args.user.toLowerCase()}`
              );
            }
          } catch {}
        }
        for (const raw of morphoBorrowLogs as Array<{ args?: { id?: Hex; onBehalf?: Address } }>) {
          const mId = raw.args?.id?.toLowerCase();
          const onBehalf = raw.args?.onBehalf?.toLowerCase();
          if (mId && onBehalf && canonicalMarketIdSet.has(mId)) {
            knownBorrowerPairs.add(`${mId}:${onBehalf}`);
          }
        }
        if (toBlock > lastScannedBlock) lastScannedBlock = toBlock;
        updated = true;
        cursor = toBlock + 1n;
        chunksThisCall++;
        if (logChunkSize < 5_000n) {
          logChunkSize = logChunkSize * 2n > 5_000n ? 5_000n : logChunkSize * 2n;
        }
      } catch (err) {
        if (logChunkSize > 500n) {
          logChunkSize = logChunkSize / 2n < 500n ? 500n : logChunkSize / 2n;
          console.warn(
            `   -> [WARN] v4 Self-Repay log scan chunk reduced to ${logChunkSize} blocks:`,
            err instanceof Error ? err.message : String(err)
          );
          continue;
        }
        console.warn(
          "   -> [WARN] v4 Self-Repay log scan paused (will retry next minute):",
          err instanceof Error ? err.message : String(err)
        );
        break;
      }
    }
    if (updated) saveBorrowerCache();
  };

  const runV4MetaVault = async (params: {
    kind: "UsdcMetaVaultV4" | "EthBtcMetaVaultV4";
    address: Address;
    abi: typeof USDC_META_VAULT_V4_KEEPER_ABI | typeof ETH_BTC_META_VAULT_V4_KEEPER_ABI;
    labels: readonly string[];
    bunkerIndex: number;
    estCompoundGas: number;
    estRotateGas: number;
    activeIndex: number;
    activeCoreVault: Address;
    totalSupply: bigint;
    tvlUsdX18: bigint;
    evalRes: {
      shouldRotate: boolean;
      bestTargetIndex: number;
      currentGrossAprBps: bigint;
      currentNetAprBps: bigint;
      bestNetAprBps: bigint;
      activeExitLvrBps: bigint;
      reason: string;
      candidateGrossAprs: readonly bigint[];
      candidateLvrBps: readonly bigint[];
      candidateNetAprs: readonly bigint[];
      candidateReady: readonly boolean[];
    };
    volSummary: string;
    minStoredVolUpdatedAt: number;
    pendingAero: bigint;
    walletAero: bigint;
    activeCoreLocked: boolean;
    activeCoreStream: {
      hadLockedDeposit: boolean;
      unstreamedAero: bigint;
      rewardRateX36: bigint;
      lastStreamUpdate: number | bigint;
      streamPeriodFinish: number | bigint;
    } | null;
    rebalancedCoresThisTick: Set<string>;
    blockTimestamp: number;
    gasPriceWei: bigint;
    ethPriceUsdX18: bigint;
    aeroPriceUsdX18: bigint;
  }) => {
    const {
      kind,
      address,
      abi,
      labels,
      bunkerIndex,
      estCompoundGas,
      estRotateGas,
      activeIndex,
      activeCoreVault,
      totalSupply,
      tvlUsdX18,
      evalRes,
      volSummary,
      minStoredVolUpdatedAt,
      pendingAero,
      walletAero,
      activeCoreLocked,
      activeCoreStream,
      blockTimestamp,
      gasPriceWei,
      ethPriceUsdX18,
      aeroPriceUsdX18
    } = params;

    const metaLower = address.toLowerCase();
    const metaIsActive = tvlUsdX18 >= minActiveTvlUsd;
    const inBunker = activeIndex === bunkerIndex;

    // 1. Permissionless Dual-Speed EWMA Volatility Heartbeat (`pokeVolatility()`):
    //    Active MetaVaults poke every 1h; low-TVL seeds poke every 4h.
    if (totalSupply > 0n) {
      const volInterval = metaIsActive ? 3_600 : 14_400;
      const storedAge = Math.max(0, blockTimestamp - minStoredVolUpdatedAt);
      const lastAttempt = recentVolPoke.get(metaLower) ?? 0;
      if (storedAge >= volInterval && blockTimestamp - lastAttempt >= 300) {
        recentVolPoke.set(metaLower, blockTimestamp);
        console.log(
          `   -> [v4 EWMA POKE] ${kind}: vol age ${Math.floor(storedAge / 60)}m >= ${Math.floor(
            volInterval / 60
          )}m; poking dual-speed oracle!`
        );
        await executeTx(`PokeVolatility ${kind}`, address, abi, "pokeVolatility");
      }
    }

    // 2. P0 Stream Flush on active core (when deployed in LP, not in Idle Bunker)
    let rotationBlockedByStream = false;
    if (metaIsActive && !inBunker && activeCoreVault !== zeroAddress && activeCoreStream) {
      if (activeCoreStream.hadLockedDeposit && !activeCoreLocked) {
        const flushRecipient = account?.address ?? zeroAddress;
        if (flushRecipient !== zeroAddress) {
          console.log(
            `   -> [v4 P0 FLUSH] ${kind} active core has hadLockedDeposit=true post-lockup; flushing via claimRewards()`
          );
          await executeTx(
            `FlushLockedAeroStream ${kind}`,
            activeCoreVault,
            CORE_VAULT_V4_KEEPER_ABI,
            "claimRewards",
            [flushRecipient]
          );
        }
      }
      // [H-03] Compute LIVE remaining unstreamed AERO (mirroring MetaVaultTelemetryLib.checkUnstreamedAeroGuard)
      //        so completed 6h streams with stale storage never block rotations!
      let remUnstreamed = activeCoreStream.unstreamedAero;
      const periodFinish = Number(activeCoreStream.streamPeriodFinish ?? 0);
      const lastUpd = Number(activeCoreStream.lastStreamUpdate ?? 0);
      if (remUnstreamed > 0n) {
        if (blockTimestamp >= periodFinish) {
          remUnstreamed = 0n;
        } else if (blockTimestamp > lastUpd && activeCoreStream.rewardRateX36 > 0n) {
          const dripped =
            (activeCoreStream.rewardRateX36 * BigInt(blockTimestamp - lastUpd)) / 10n ** 36n;
          remUnstreamed = dripped >= remUnstreamed ? 0n : remUnstreamed - dripped;
        }
      }
      if (activeCoreStream.hadLockedDeposit || remUnstreamed > parseEther("1")) {
        rotationBlockedByStream = true;
      }
    }

    const tvlNum = Number(formatEther(tvlUsdX18));
    const metaOpt = computeOptimalHarvestAero(
      tvlUsdX18,
      ethPriceUsdX18,
      aeroPriceUsdX18,
      gasPriceWei,
      estCompoundGas,
      4.0
    );
    const effCompoundAero = fixedMetaCompoundAero ?? metaOpt.thresholdWei;
    const recIdx = Number(evalRes.bestTargetIndex);

    console.log(
      ` ★ [${kind}] Active=${labels[activeIndex] ?? activeIndex} (Gross:${(
        Number(evalRes.currentGrossAprBps) / 100
      ).toFixed(1)}% / Net:${(Number(evalRes.currentNetAprBps) / 100).toFixed(
        1
      )}%) | TVL=$${tvlNum.toFixed(2)} | ${volSummary} | AERO=${Number(
        formatEther(pendingAero)
      ).toFixed(2)}/${Number(formatEther(effCompoundAero)).toFixed(1)} (wallet=${Number(
        formatEther(walletAero)
      ).toFixed(2)}) | Best=${labels[recIdx] ?? recIdx} | Ready=${evalRes.shouldRotate} (${
        evalRes.reason
      })`
    );

    const radar = evalRes.candidateNetAprs
      .map((netBps, idx) => {
        const g = Number(evalRes.candidateGrossAprs[idx] ?? 0n) / 100;
        const lvr = Number(evalRes.candidateLvrBps[idx] ?? 0n) / 100;
        const n = Number(netBps) / 100;
        return `${idx}:${labels[idx]}=${n.toFixed(1)}%net(${g.toFixed(1)}-${lvr.toFixed(1)})${
          evalRes.candidateReady[idx] ? "" : "(wait)"
        }`;
      })
      .join(" | ");
    console.log(`   v4 Regime Radar: ${radar}`);

    if (!metaIsActive) return;

    // 3. v4 Asymmetric Regime Rotation Gate (preserves fast 60s crash escape to Idle Bunker!)
    let chosenIdx: number | null = null;
    let reqConfirm = v4RotConfirmSec;
    let skipReason = "";

    const isFastDeRisk = !inBunker && recIdx === bunkerIndex;
    const isReEnterFromBunker = inBunker && recIdx !== bunkerIndex;
    const isCrossAssetUsdc =
      kind === "UsdcMetaVaultV4" && !inBunker && recIdx !== bunkerIndex && (activeIndex <= 1) !== (recIdx <= 1);

    if (rotationBlockedByStream && !isFastDeRisk) {
      skipReason = "Active core has unstreamed/locked-deposit AERO";
    } else if (evalRes.shouldRotate && recIdx !== activeIndex && evalRes.candidateReady[recIdx]) {
      const backoffKey = `${metaLower}:${recIdx}`;
      const backoffUntil = rotBackoffUntil.get(backoffKey) ?? 0;

      // [H-03] Trust on-chain `evalRes.candidateReady[recIdx]` (already checks deadband + ts + 50t)
      //        so v4 single-sided adjacent cores never deadlock rotations!
      if (blockTimestamp < backoffUntil) {
        skipReason = `${labels[recIdx]} in backoff (${Math.ceil((backoffUntil - blockTimestamp) / 60)}m left)`;
      } else if (isFastDeRisk) {
        // NEVER delay or gas-filter crash evacuation into Idle Bunker!
        reqConfirm = 60;
        chosenIdx = recIdx;
      } else {
        const metaUsdNum = Math.max(1, tvlNum);
        const rotGasUsd = estimateTxGasUsd(gasPriceWei, ethPriceUsdX18, estRotateGas, 0.01);
        const gasBps = (rotGasUsd / metaUsdNum) * 10_000;
        const paybackHours = isReEnterFromBunker ? 72 : isCrossAssetUsdc ? 24 : 12;
        const needGasPaybackBps = Math.ceil(gasBps * (8_760 / paybackHours));
        const liveNetSpread = Number(evalRes.bestNetAprBps) - Number(evalRes.currentNetAprBps);

        if (isCrossAssetUsdc) {
          reqConfirm = Math.max(v4RotConfirmSec, 600);
        }
        if (liveNetSpread >= needGasPaybackBps) {
          chosenIdx = recIdx;
        } else {
          skipReason = `Gas payback filter (${labels[recIdx]} +${(liveNetSpread / 100).toFixed(
            1
          )}% net < need +${(needGasPaybackBps / 100).toFixed(1)}%)`;
        }
      }
    }

    const prevPending = pendingRotByMeta.get(metaLower) ?? null;
    let curPending: PendingRotate | null = null;
    if (chosenIdx !== null) {
      if (!prevPending || prevPending.targetIdx !== chosenIdx || blockTimestamp - prevPending.lastOkSec > 180) {
        curPending = { targetIdx: chosenIdx, sinceSec: blockTimestamp, lastOkSec: blockTimestamp };
      } else {
        curPending = { ...prevPending, lastOkSec: blockTimestamp };
      }
      pendingRotByMeta.set(metaLower, curPending);
    } else {
      pendingRotByMeta.delete(metaLower);
    }

    let rotatedThisTick = false;
    if (curPending) {
      const qualSec = Math.max(0, blockTimestamp - curPending.sinceSec);
      const tgtIdx = curPending.targetIdx;
      if (qualSec >= reqConfirm && evalRes.shouldRotate && recIdx === tgtIdx) {
        console.log(
          `   -> Confirmed ${kind} Rotation (${qualSec}s/${reqConfirm}s)! ${labels[activeIndex]} => ${labels[tgtIdx]}`
        );
        const rotOk = await executeTx(
          `${kind} Rotate -> ${labels[tgtIdx]}`,
          address,
          abi,
          "rotate",
          [tgtIdx],
          { emergency: tgtIdx === bunkerIndex }
        );
        const backoffKey = `${metaLower}:${tgtIdx}`;
        if (rotOk) {
          rotatedThisTick = true;
          pendingRotByMeta.delete(metaLower);
          rotFailCounts.delete(backoffKey);
          rotBackoffUntil.delete(backoffKey);
        } else {
          const fails = (rotFailCounts.get(backoffKey) ?? 0) + 1;
          rotFailCounts.set(backoffKey, fails);
          if (fails >= 2) {
            pendingRotByMeta.delete(metaLower);
            rotFailCounts.delete(backoffKey);
            rotBackoffUntil.set(backoffKey, blockTimestamp + 300);
          }
        }
      } else {
        console.log(
          `   -> Pending ${kind} -> ${labels[tgtIdx]} (${qualSec}s / ${reqConfirm}s)`
        );
      }
    } else if (evalRes.shouldRotate || skipReason) {
      console.log(`   -> ${kind} holding (${skipReason || evalRes.reason})`);
    }

    // 4. Auto-Compound $AERO (skipped cleanly when sheltered in Idle Bunker or rotation pending)
    //    [M-03] Gate walletAero sweep on `!curPending` AND USD value >= $2.50 (clears on-chain $2.00 floor, zero 15s spam!)
    if (!inBunker && !rotatedThisTick && !curPending) {
      const aeroUsd = aeroPriceUsdX18 > 0n ? Number(formatEther(aeroPriceUsdX18)) : 0.4;
      const walletAeroUsd = Number(formatEther(walletAero)) * aeroUsd;
      const hasWalletAero = walletAeroUsd >= 2.5;
      const shouldCompound = pendingAero >= effCompoundAero;
      if (hasWalletAero || shouldCompound) {
        console.log(
          `   -> Actionable ${kind} AERO Compound! ${
            hasWalletAero
              ? `Wallet AERO=${Number(formatEther(walletAero)).toFixed(2)} ($${walletAeroUsd.toFixed(2)} >= $2.50)`
              : `Pending=${Number(formatEther(pendingAero)).toFixed(2)} >= ${Number(
                  formatEther(effCompoundAero)
                ).toFixed(1)}`
          }`
        );
        await executeTx(`${kind} CompoundAero`, address, abi, "compoundAero");
      }
    }
  };

  return async function runV4Tick(
    blockNumber: bigint,
    blockTimestamp: number,
    gasPriceWei: bigint,
    ethPriceUsdX18: bigint,
    aeroPriceUsdX18: bigint
  ) {
    // 1. Ensure immutable POOL() addresses are cached once
    if (poolByCore.size < CANONICAL_V4_DEPLOY.cores.length) {
      const poolCalls = CANONICAL_V4_DEPLOY.cores.map((c) => ({
        address: c.address,
        abi: CORE_VAULT_V4_KEEPER_ABI,
        functionName: "POOL" as const
      }));
      const poolRes = await publicClient.multicall({ contracts: poolCalls, allowFailure: false });
      CANONICAL_V4_DEPLOY.cores.forEach((c, i) => {
        poolByCore.set(c.address.toLowerCase(), poolRes[i] as Address);
      });
    }

    // 2. Single batched multicall across both v4 Meta-Vaults + all 6 CoreVaultV4s + 6 CL pools
    const usdcMeta = CANONICAL_V4_DEPLOY.usdcMetaVault;
    const ebMeta = CANONICAL_V4_DEPLOY.ethBtcMetaVault;

    const metaContracts: any[] = [
      // UsdcMetaVaultV4 (indices 0..10)
      { address: usdcMeta, abi: USDC_META_VAULT_V4_KEEPER_ABI, functionName: "activeIndex" },
      { address: usdcMeta, abi: USDC_META_VAULT_V4_KEEPER_ABI, functionName: "activeCoreVault" },
      { address: usdcMeta, abi: USDC_META_VAULT_V4_KEEPER_ABI, functionName: "totalSupply" },
      { address: usdcMeta, abi: USDC_META_VAULT_V4_KEEPER_ABI, functionName: "totalValueUsdX18" },
      { address: usdcMeta, abi: USDC_META_VAULT_V4_KEEPER_ABI, functionName: "ethVolState" },
      { address: usdcMeta, abi: USDC_META_VAULT_V4_KEEPER_ABI, functionName: "btcVolState" },
      { address: usdcMeta, abi: USDC_META_VAULT_V4_KEEPER_ABI, functionName: "evaluateCandidates" },
      { address: AERO_BASE, abi: ERC20_BALANCE_ABI, functionName: "balanceOf", args: [usdcMeta] },
      { address: usdcMeta, abi: USDC_META_VAULT_V4_KEEPER_ABI, functionName: "bunkerUsdc" },
      { address: usdcMeta, abi: USDC_META_VAULT_V4_KEEPER_ABI, functionName: "lockedProfitCoreShares" },
      { address: usdcMeta, abi: USDC_META_VAULT_V4_KEEPER_ABI, functionName: "unlockedBunkerUsdc" },
      // EthBtcMetaVaultV4 (indices 11..21)
      { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_KEEPER_ABI, functionName: "activeIndex" },
      { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_KEEPER_ABI, functionName: "activeCoreVault" },
      { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_KEEPER_ABI, functionName: "totalSupply" },
      { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_KEEPER_ABI, functionName: "totalValueUsdX18" },
      { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_KEEPER_ABI, functionName: "ethBtcVolState" },
      { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_KEEPER_ABI, functionName: "evaluateCandidates" },
      { address: AERO_BASE, abi: ERC20_BALANCE_ABI, functionName: "balanceOf", args: [ebMeta] },
      { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_KEEPER_ABI, functionName: "bunkerWeth" },
      { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_KEEPER_ABI, functionName: "bunkerBtc" },
      { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_KEEPER_ABI, functionName: "lockedProfitCoreShares" },
      { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_KEEPER_ABI, functionName: "unlockedBunkerBalances" },
      // Chainlink ETH/USD independent of legacy v3 lens (index 22)
      { address: CHAINLINK_ETH_USD_BASE, abi: CHAINLINK_FEED_ABI, functionName: "latestRoundData" }
    ];

    const CORE_STRIDE = 11;
    const coreContracts: any[] = [];
    for (const c of CANONICAL_V4_DEPLOY.cores) {
      const poolAddr = poolByCore.get(c.address.toLowerCase())!;
      const ownerMeta = c.metaKind === "ethBtc" ? ebMeta : usdcMeta;
      coreContracts.push(
        { address: c.address, abi: CORE_VAULT_V4_KEEPER_ABI, functionName: "getPositionState" },
        { address: c.address, abi: CORE_VAULT_V4_KEEPER_ABI, functionName: "driftState" },
        { address: c.address, abi: CORE_VAULT_V4_KEEPER_ABI, functionName: "v4Config" },
        { address: c.address, abi: CORE_VAULT_V4_KEEPER_ABI, functionName: "strategyParams" },
        { address: c.address, abi: CORE_VAULT_V4_KEEPER_ABI, functionName: "canRebalance" },
        { address: c.address, abi: CORE_VAULT_V4_KEEPER_ABI, functionName: "totalBuckets" },
        { address: c.address, abi: CORE_VAULT_V4_KEEPER_ABI, functionName: "totalUnderlying" },
        { address: c.address, abi: CORE_VAULT_V4_KEEPER_ABI, functionName: "isLockupActive" },
        { address: c.address, abi: CORE_VAULT_V4_KEEPER_ABI, functionName: "activeSupply" },
        { address: c.address, abi: CORE_VAULT_V4_KEEPER_ABI, functionName: "pendingAero", args: [ownerMeta] },
        { address: poolAddr, abi: CL_POOL_SLOT0_ABI, functionName: "slot0" }
      );
    }

    const allRes = await publicClient.multicall({
      contracts: [...metaContracts, ...coreContracts],
      allowFailure: true
    });

    const getRes = <T>(idx: number, fb: T): T => {
      const r = allRes[idx];
      return r && r.status === "success" ? (r.result as T) : fb;
    };

    const usdcActiveIdx = Number(getRes<number>(0, 4));
    const usdcActiveCore = getRes<Address>(1, zeroAddress);
    const usdcSupply = getRes<bigint>(2, 0n);
    const usdcTvl = getRes<bigint>(3, 0n);
    const ethVol = getRes<readonly [bigint, bigint, number, number]>(4, [0n, 0n, 0, 0]);
    const btcVol = getRes<readonly [bigint, bigint, number, number]>(5, [0n, 0n, 0, 0]);
    const usdcEval = getRes<any>(6, null);
    const usdcWalletAero = getRes<bigint>(7, 0n);
    const usdcBunkerUsdc = getRes<bigint>(8, 0n);
    const usdcLockedCore = getRes<bigint>(9, 0n);
    const usdcUnlockedBunker = getRes<bigint>(10, 0n);

    const ebActiveIdx = Number(getRes<number>(11, 2));
    const ebActiveCore = getRes<Address>(12, zeroAddress);
    const ebSupply = getRes<bigint>(13, 0n);
    const ebTvl = getRes<bigint>(14, 0n);
    const ebVol = getRes<readonly [bigint, bigint, number, number]>(15, [0n, 0n, 0, 0]);
    const ebEval = getRes<any>(16, null);
    const ebWalletAero = getRes<bigint>(17, 0n);
    const ebBunkerWeth = getRes<bigint>(18, 0n);
    const ebBunkerBtc = getRes<bigint>(19, 0n);
    const ebLockedCore = getRes<bigint>(20, 0n);
    const ebUnlockedBunker = getRes<readonly [bigint, bigint]>(21, [0n, 0n]);
    const clEthRound = getRes<readonly [bigint, bigint, bigint, bigint, bigint] | null>(22, null);

    // [H-04] Fallback Chainlink ETH/USD directly inside v4Engine if legacy v3 lens failed
    const effEthPriceUsdX18 =
      ethPriceUsdX18 > 0n
        ? ethPriceUsdX18
        : clEthRound && clEthRound[1] > 0n
          ? BigInt(clEthRound[1]) * 10n ** 10n
          : parseEther("2000");

    // [M-02] Detect active 6h linear profit vesting locks on each Meta-Vault so routine yield sweeps
    //        wait for vesting to complete rather than forfeiting unvested profit & triggering 24h cooldown!
    const usdcHasProfitLock =
      usdcActiveIdx === 4 ? usdcBunkerUsdc > usdcUnlockedBunker : usdcLockedCore > 0n;
    const ebHasProfitLock =
      ebActiveIdx === 2
        ? ebBunkerWeth > ebUnlockedBunker[0] || ebBunkerBtc > ebUnlockedBunker[1]
        : ebLockedCore > 0n;

    const activeCoreAddrs = new Set<string>();
    if (usdcTvl >= minActiveTvlUsd && usdcActiveCore !== zeroAddress) {
      activeCoreAddrs.add(usdcActiveCore.toLowerCase());
    }
    if (ebTvl >= minActiveTvlUsd && ebActiveCore !== zeroAddress) {
      activeCoreAddrs.add(ebActiveCore.toLowerCase());
    }

    // [H-03] Also maintain any rival CoreVaultV4 that a Meta-Vault currently wants to rotate into
    const wantedCoreAddrs = new Set<string>(activeCoreAddrs);
    if (usdcEval?.shouldRotate && Number(usdcEval.bestTargetIndex) < 4) {
      const targetSpec = CANONICAL_V4_DEPLOY.cores.find(
        (x) => x.metaKind === "usdc" && x.slotIdx === Number(usdcEval.bestTargetIndex)
      );
      if (targetSpec) wantedCoreAddrs.add(targetSpec.address.toLowerCase());
    }
    if (ebEval?.shouldRotate && Number(ebEval.bestTargetIndex) < 2) {
      const targetSpec = CANONICAL_V4_DEPLOY.cores.find(
        (x) => x.metaKind === "ethBtc" && x.slotIdx === Number(ebEval.bestTargetIndex)
      );
      if (targetSpec) wantedCoreAddrs.add(targetSpec.address.toLowerCase());
    }

    console.log(`\n[Block ${blockNumber}] [v4/zlp.fi] Scanning 6 zlpCORE + zlpUSDC + zlpETHBTC + Self-Repay:`);

    const rebalancedCoresThisTick = new Set<string>();
    const pendingAeroByMeta = new Map<string, bigint>();
    const lockedByCore = new Map<string, boolean>();
    const baseOffset = metaContracts.length;

    for (let i = 0; i < CANONICAL_V4_DEPLOY.cores.length; i++) {
      const c = CANONICAL_V4_DEPLOY.cores[i];
      const coreLower = c.address.toLowerCase();
      const off = baseOffset + i * CORE_STRIDE;

      const pos = getRes<any>(off, null);
      const drift = getRes<any>(off + 1, null);
      const v4Cfg = getRes<any>(off + 2, null);
      const sParams = getRes<any>(off + 3, null);
      const canReb = getRes<readonly [boolean, string]>(off + 4, [false, "read-err"]);
      const buckets = getRes<readonly [bigint, bigint, bigint, bigint, bigint, bigint]>(off + 5, [
        0n,
        0n,
        0n,
        0n,
        0n,
        0n
      ]);
      const underlying = getRes<readonly [bigint, bigint]>(off + 6, [0n, 0n]);
      const lockStatus = getRes<readonly [boolean, bigint]>(off + 7, [false, 0n]);
      const actSup = getRes<bigint>(off + 8, 0n);
      const pendAero = getRes<bigint>(off + 9, 0n);
      const slot0 = getRes<readonly [bigint, number, number, number, number, boolean]>(off + 10, [
        0n,
        0,
        0,
        0,
        0,
        true
      ]);

      if (!pos || !drift || !v4Cfg || !sParams) continue;

      const sqrtPriceX96 = slot0[0];
      const spotTick = Number(slot0[1]);
      const baseLower = Number(pos.baseLower);
      const baseUpper = Number(pos.baseUpper);
      const inRange = baseLower < baseUpper ? spotTick >= baseLower && spotTick < baseUpper : true;
      const isLocked = Boolean(lockStatus[0]);
      lockedByCore.set(coreLower, isLocked);

      if (c.metaKind === "usdc") {
        if (coreLower === usdcActiveCore.toLowerCase()) pendingAeroByMeta.set(usdcMeta.toLowerCase(), pendAero);
      } else {
        if (coreLower === ebActiveCore.toLowerCase()) pendingAeroByMeta.set(ebMeta.toLowerCase(), pendAero);
      }

      const [liqBase, , , liqStaging] = buckets;
      const [tot0, tot1] = underlying;
      let w0Bps = 5_000;
      if (sqrtPriceX96 > 0n && (tot0 > 0n || tot1 > 0n)) {
        const q192 = 1n << 192n;
        const val0In1 = (tot0 * sqrtPriceX96 * sqrtPriceX96) / q192;
        const totalIn1 = val0In1 + tot1;
        if (totalIn1 > 0n) w0Bps = Number((val0In1 * 10_000n) / totalIn1);
      }

      const isActiveCore = activeCoreAddrs.has(coreLower);
      const stateLabel = Number(pos.yieldState) === 0 ? "AERO" : "FEE";
      const driftTag =
        Number(drift.driftDir) !== 0
          ? `Drift:${Number(drift.driftDir) < 0 ? "T0>80%" : "T1>80%"}`
          : `W0:${(w0Bps / 100).toFixed(0)}%`;

      console.log(
        ` • ${c.label} | ${actSup > 0n ? "LIVE" : "IDLE"} | ${stateLabel}${
          isLocked ? "(LOCK)" : ""
        } | Range:[${baseLower},${baseUpper}] Spot:${spotTick} InRange:${inRange} | ${driftTag} | Reb:${
          canReb[0] ? "READY" : canReb[1]
        }`
      );

      // Never spend gas on empty/unseeded CoreVaultV4s
      if (actSup === 0n) continue;
      const shouldMaintainCore = wantedCoreAddrs.has(coreLower) || liqBase > 1_000_000n;
      if (!shouldMaintainCore) continue;

      // A. Rebalance (Zero-Swap Single-Sided Trail, 1-Tick Straddle, or 80/20 Drift-Cap Center)
      if (canReb[0]) {
        console.log(`   -> Actionable v4 Rebalance (${c.label}): ${canReb[1]}`);
        const rebOk = await executeTx(
          `Rebalance ${c.label}`,
          c.address,
          CORE_VAULT_V4_KEEPER_ABI,
          "rebalance",
          [zeroAddress, "0x"]
        );
        if (rebOk) {
          rebalancedCoresThisTick.add(coreLower);
        } else {
          // [H-02] Check 80/20 Drift-Cap readiness FIRST (single-sided vaults sit OOR in deadband!)
          //        so we arm `pokeDrift()` instead of spamming no-op `pokeOutOfRange()` every 60s!
          const lastArm = recentAuctionArm.get(coreLower) ?? 0;
          if (blockTimestamp - lastArm >= 60) {
            const driftDur = Number(v4Cfg.driftCapDuration);
            const driftCapReady =
              driftDur > 0 &&
              Number(drift.driftDir) !== 0 &&
              Number(drift.driftSince) > 0 &&
              blockTimestamp >= Number(drift.driftSince) + driftDur;
            if (driftCapReady) {
              const dAucStart = Number(drift.driftAuctionStart);
              if (dAucStart === 0 || blockTimestamp > dAucStart + 1_800) {
                const armOk = await executeTx(
                  `ArmDriftAuction ${c.label}`,
                  c.address,
                  CORE_VAULT_V4_KEEPER_ABI,
                  "pokeDrift"
                );
                if (armOk) recentAuctionArm.set(coreLower, blockTimestamp);
              }
            } else if (!inRange) {
              const aucStart = Number(pos.rebalanceAuctionStart);
              if (aucStart === 0 || blockTimestamp > aucStart + 1_800) {
                const armOk = await executeTx(
                  `ArmOorAuction ${c.label}`,
                  c.address,
                  CORE_VAULT_V4_KEEPER_ABI,
                  "pokeOutOfRange"
                );
                if (armOk) recentAuctionArm.set(coreLower, blockTimestamp);
              }
            }
          }
        }
      } else if (!inRange) {
        // B. Out-of-Range Clock Poke
        const lastPoke = recentPokeOor.get(coreLower) ?? 0;
        const expectedSide = spotTick < baseLower ? -1 : spotTick >= baseUpper ? 1 : 0;
        if (
          expectedSide !== 0 &&
          blockTimestamp - lastPoke >= 300 &&
          (Number(pos.outOfRangeSide) !== expectedSide || Number(pos.outOfRangeSince) === 0)
        ) {
          const ok = await executeTx(
            `PokeOutOfRange ${c.label}`,
            c.address,
            CORE_VAULT_V4_KEEPER_ABI,
            "pokeOutOfRange"
          );
          if (ok) recentPokeOor.set(coreLower, blockTimestamp);
        }
      } else if (
        Number(pos.outOfRangeSide) !== 0 ||
        Number(pos.outOfRangeSince) !== 0 ||
        Number(pos.rebalanceAuctionStart) !== 0
      ) {
        // Clear stale OOR clock after price returns inside band
        const lastPoke = recentPokeOor.get(coreLower) ?? 0;
        if (blockTimestamp - lastPoke >= 300) {
          const ok = await executeTx(
            `ClearOor ${c.label}`,
            c.address,
            CORE_VAULT_V4_KEEPER_ABI,
            "pokeOutOfRange"
          );
          if (ok) recentPokeOor.set(coreLower, blockTimestamp);
        }
      }

      // C. [H-02] v4 80/20 Inventory Drift Cap Poke — runs BOTH inRange AND in single-sided deadband!
      if (isActiveCore && Number(v4Cfg.driftCapDuration) > 0) {
        const lastDriftPoke = recentPokeDrift.get(coreLower) ?? 0;
        if (blockTimestamp - lastDriftPoke >= 300) {
          const expectedDir = w0Bps > 8_000 ? -1 : w0Bps < 2_000 ? 1 : 0;
          const storedDir = Number(drift.driftDir);
          const storedSince = Number(drift.driftSince);
          const driftDur = Number(v4Cfg.driftCapDuration);
          const dAucStart = Number(drift.driftAuctionStart);
          const needArmClock = expectedDir !== 0 && (storedDir !== expectedDir || storedSince === 0);
          const needArmAuction =
            expectedDir !== 0 &&
            storedDir === expectedDir &&
            storedSince > 0 &&
            blockTimestamp >= storedSince + driftDur &&
            (dAucStart === 0 || blockTimestamp > dAucStart + 1_800);
          const needResetDrift =
            expectedDir === 0 &&
            w0Bps >= 2_200 &&
            w0Bps <= 7_800 &&
            (storedDir !== 0 || dAucStart !== 0);

          if (needArmClock || needArmAuction || needResetDrift) {
            const ok = await executeTx(
              `PokeDrift ${c.label}`,
              c.address,
              CORE_VAULT_V4_KEEPER_ABI,
              "pokeDrift"
            );
            if (ok) recentPokeDrift.set(coreLower, blockTimestamp);
          }
        }
      }

      if (!isActiveCore) continue;

      // D. Yield Mode Maintenance (AUTO AERO <-> FEE + dead-gauge escape)
      if (!isLocked && Number(sParams.yieldMode) !== 2) {
        const lastYc = recentYieldCheck.get(coreLower) ?? 0;
        const stagedAt = Number(pos.stagedModeAt);
        const lastSwitchAt = Number(pos.lastModeSwitchAt);
        const stagedMode = Number(pos.stagedMode);
        const curYieldState = Number(pos.yieldState);
        const hasActiveStage =
          stagedAt > 0 && stagedMode !== curYieldState && blockTimestamp <= stagedAt + 1_800;

        if (hasActiveStage && blockTimestamp >= stagedAt + 60) {
          if (stagedMode === 0 || v4AllowFeeModeSwitch) {
            await executeTx(
              `ExecuteYieldModeSwitch ${c.label}`,
              c.address,
              CORE_VAULT_V4_KEEPER_ABI,
              "executeYieldModeSwitch"
            );
          }
        } else if (blockTimestamp - lastYc >= 300) {
          recentYieldCheck.set(coreLower, blockTimestamp);
          await executeTx(`SyncYieldMode ${c.label}`, c.address, CORE_VAULT_V4_KEEPER_ABI, "syncYieldMode");
          const inModeCd = lastSwitchAt > 0 && blockTimestamp < lastSwitchAt + 21_600;
          if (Number(sParams.yieldMode) === 0 && !inModeCd) {
            if (curYieldState === 1 || v4AllowFeeModeSwitch) {
              await executeTx(
                `StageYieldModeSwitch ${c.label}`,
                c.address,
                CORE_VAULT_V4_KEEPER_ABI,
                "stageYieldModeSwitch"
              );
            }
          }
        }
      }

      // E. [M-06] TWAP-Guarded Unstaked Fee Collection (`pokeFees`) — ONLY in FEE_EARNING mode where fees compound!
      if (inRange && Number(pos.yieldState) === 1) {
        const lastFees = recentPokeFees.get(coreLower) ?? 0;
        if (blockTimestamp - lastFees >= v4PokeFeesIntervalSec) {
          recentPokeFees.set(coreLower, blockTimestamp);
          await executeTx(`PokeFees ${c.label}`, c.address, CORE_VAULT_V4_KEEPER_ABI, "pokeFees");
        }
      }

      // F. [M-06] Staging NFT Consolidation — skip permanent 0.40% buffer (liqBase / 250) & OOR / FEE mode
      if (inRange && Number(pos.yieldState) === 0 && !isLocked && liqStaging > liqBase / 250n) {
        const stgShare = liqBase > 0n ? Number(liqStaging) / Number(liqBase) : 1;
        const lastCons = recentConsolidate.get(coreLower) ?? 0;
        const sinceLastOnChain = blockTimestamp - Number(pos.lastConsolidateAt);
        if ((stgShare >= 0.05 || sinceLastOnChain >= 1_800) && blockTimestamp - lastCons >= 180) {
          recentConsolidate.set(coreLower, blockTimestamp);
          await executeTx(
            `ConsolidateStaging ${c.label}`,
            c.address,
            CORE_VAULT_V4_KEEPER_ABI,
            "consolidateStaging"
          );
        }
      }
    }

    // 3. Read active core AERO stream states for both Meta-Vaults (only when deployed in LP)
    const [usdcStream, ebStream] = await Promise.all([
      usdcActiveCore !== zeroAddress && usdcActiveIdx !== 4
        ? publicClient
            .readContract({
              address: usdcActiveCore,
              abi: CORE_VAULT_V4_KEEPER_ABI,
              functionName: "getAeroStreamState"
            })
            .catch(() => null)
        : Promise.resolve(null),
      ebActiveCore !== zeroAddress && ebActiveIdx !== 2
        ? publicClient
            .readContract({
              address: ebActiveCore,
              abi: CORE_VAULT_V4_KEEPER_ABI,
              functionName: "getAeroStreamState"
            })
            .catch(() => null)
        : Promise.resolve(null)
    ]);

    if (usdcEval) {
      await runV4MetaVault({
        kind: "UsdcMetaVaultV4",
        address: usdcMeta,
        abi: USDC_META_VAULT_V4_KEEPER_ABI,
        labels: V4_USDC_LABELS,
        bunkerIndex: 4,
        estCompoundGas: 2_200_000,
        estRotateGas: 3_600_000,
        activeIndex: usdcActiveIdx,
        activeCoreVault: usdcActiveCore,
        totalSupply: usdcSupply,
        tvlUsdX18: usdcTvl,
        evalRes: usdcEval,
        volSummary: `DualVol(ETH:${sigPct(ethVol[0])}%/${sigPct(ethVol[1])}%,BTC:${sigPct(
          btcVol[0]
        )}%/${sigPct(btcVol[1])}%)`,
        minStoredVolUpdatedAt: Math.min(Number(ethVol[3]), Number(btcVol[3])),
        pendingAero: pendingAeroByMeta.get(usdcMeta.toLowerCase()) ?? 0n,
        walletAero: usdcWalletAero,
        activeCoreLocked: lockedByCore.get(usdcActiveCore.toLowerCase()) ?? false,
        activeCoreStream: usdcStream,
        rebalancedCoresThisTick,
        blockTimestamp,
        gasPriceWei,
        ethPriceUsdX18: effEthPriceUsdX18,
        aeroPriceUsdX18
      });
    }

    if (ebEval) {
      await runV4MetaVault({
        kind: "EthBtcMetaVaultV4",
        address: ebMeta,
        abi: ETH_BTC_META_VAULT_V4_KEEPER_ABI,
        labels: V4_ETHBTC_LABELS,
        bunkerIndex: 2,
        estCompoundGas: 1_600_000,
        estRotateGas: 3_000_000,
        activeIndex: ebActiveIdx,
        activeCoreVault: ebActiveCore,
        totalSupply: ebSupply,
        tvlUsdX18: ebTvl,
        evalRes: ebEval,
        volSummary: `DualVol(ETH/BTC:${sigPct(ebVol[0])}%/${sigPct(ebVol[1])}%)`,
        minStoredVolUpdatedAt: Number(ebVol[3]),
        pendingAero: pendingAeroByMeta.get(ebMeta.toLowerCase()) ?? 0n,
        walletAero: ebWalletAero,
        activeCoreLocked: lockedByCore.get(ebActiveCore.toLowerCase()) ?? false,
        activeCoreStream: ebStream,
        rebalancedCoresThisTick,
        blockTimestamp,
        gasPriceWei,
        ethPriceUsdX18: effEthPriceUsdX18,
        aeroPriceUsdX18
      });
    }

    // 4. [C-02 / H-01 / M-02] Scalable Two-Stage Morpho Blue Self-Repaying Loans Automation
    await scanSelfRepayLogs(blockNumber, blockTimestamp);
    if (knownBorrowerPairs.size > 0) {
      const allPairs = Array.from(knownBorrowerPairs).map((k) => {
        const [marketId, user] = k.split(":") as [Hex, Address];
        return { key: k, marketId, user };
      });

      // Stage 1: Cheap Morpho `position()` pre-filter in chunks of 50 (prevents RPC eth_call gas-cap DoS!)
      const activeDebtPairs: Array<{ key: string; marketId: Hex; user: Address }> = [];
      let prunedEmpty = 0;
      const POS_BATCH = 50;
      for (let start = 0; start < allPairs.length; start += POS_BATCH) {
        const slice = allPairs.slice(start, start + POS_BATCH);
        const posCalls = slice.map((p) => ({
          address: MORPHO_BLUE_BASE,
          abi: MORPHO_BLUE_KEEPER_ABI,
          functionName: "position" as const,
          args: [p.marketId, p.user] as const
        }));
        const posRes = await publicClient.multicall({ contracts: posCalls, allowFailure: true });
        for (let j = 0; j < slice.length; j++) {
          const r = posRes[j];
          if (!r || r.status !== "success") {
            console.warn(
              `   -> [WARN] Morpho position() read failed for ${slice[j].user.slice(0, 10)}`
            );
            continue;
          }
          const [, borrowShares, collateral] = r.result as readonly [bigint, bigint, bigint];
          if (borrowShares > 0n) {
            activeDebtPairs.push(slice[j]);
          } else if (collateral === 0n) {
            // Evict $0-debt / $0-collateral accounts (prevents LoanConfigured spam bloat; re-added on future Borrow/Open!)
            knownBorrowerPairs.delete(slice[j].key);
            prunedEmpty++;
          }
        }
      }
      if (prunedEmpty > 0) saveBorrowerCache();

      // Stage 2: Chunked `getPositionView()` in batches of 3 ONLY for borrowers with live debt!
      const usdcMktLower = CANONICAL_V4_DEPLOY.markets[0].marketId.toLowerCase();
      const PV_BATCH = 3;
      let pvFailed = 0;

      for (let start = 0; start < activeDebtPairs.length; start += PV_BATCH) {
        const slice = activeDebtPairs.slice(start, start + PV_BATCH);
        const pvCalls = slice.map((p) => ({
          address: CANONICAL_V4_DEPLOY.selfRepayController,
          abi: FREEVERT_SELF_REPAY_KEEPER_ABI,
          functionName: "getPositionView" as const,
          args: [p.marketId, p.user] as const
        }));
        const pvRes = await publicClient.multicall({ contracts: pvCalls, allowFailure: true });

        for (let i = 0; i < slice.length; i++) {
          const r = pvRes[i];
          if (!r || r.status !== "success") {
            pvFailed++;
            console.warn(
              `   -> [WARN] SelfRepay getPositionView failed for ${slice[i].user.slice(0, 10)}:`,
              r && "error" in r ? String(r.error) : "unknown"
            );
            continue;
          }
          const pv = r.result as any;
          if (pv.debtShares === 0n) continue;

          const { key, marketId, user } = slice[i];
          const mktLabel =
            CANONICAL_V4_DEPLOY.markets.find(
              (m) => m.marketId.toLowerCase() === marketId.toLowerCase()
            )?.label ?? marketId.slice(0, 10);
          const backoffUntil = loanActionBackoff.get(key) ?? 0;

          // Priority 1: [H-01] Soft Pre-Liquidation Shield (immediate retry on TWAP revert + emergency gas cap!)
          if (pv.canSoftPreLiquidate && pv.preLiqRepayAmount > 0n && blockTimestamp >= backoffUntil) {
            console.log(
              `   -> [SELF-REPAY PRE-LIQ] ${mktLabel} user=${user.slice(0, 10)} LTV=${(
                Number(pv.ltvBps) / 100
              ).toFixed(1)}% (executing softPreLiquidate)`
            );
            const ok = await executeTx(
              `SoftPreLiquidate ${mktLabel} ${user.slice(0, 8)}`,
              CANONICAL_V4_DEPLOY.selfRepayController,
              FREEVERT_SELF_REPAY_KEEPER_ABI,
              "softPreLiquidate",
              [marketId, user, 0n],
              { emergency: true }
            );
            // Retry immediately next 15s tick if 5m TWAP guard paused it
            loanActionBackoff.set(key, blockTimestamp + (ok ? 30 : 0));
            continue;
          }

          // Priority 2: [M-02] Automated Yield Repayment (`repayFromYield`)
          //             Wait for 6h profit vesting to finish when borrower LTV is comfortably safe so
          //             the full profit sweeps in 1 tx with 0 unvested profit forfeiture!
          if (pv.canRepayNow && pv.repayableLoanAmount > 0n && blockTimestamp >= backoffUntil) {
            const isUsdcCol = marketId.toLowerCase() === usdcMktLower;
            const hasProfitLock = isUsdcCol ? usdcHasProfitLock : ebHasProfitLock;
            const triggerBps = BigInt(pv.config?.preLiqTriggerLtvBps || 6800);
            const ltvSafeFromTrigger = BigInt(pv.ltvBps) + 500n < triggerBps;
            if (hasProfitLock && ltvSafeFromTrigger) {
              console.log(
                `   -> [SELF-REPAY DEFER] ${mktLabel} user=${user.slice(
                  0,
                  10
                )}: waiting for 6h profit vesting to complete (0% forfeiture)`
              );
              continue;
            }
            console.log(
              `   -> [SELF-REPAY YIELD] ${mktLabel} user=${user.slice(0, 10)} LTV=${(
                Number(pv.ltvBps) / 100
              ).toFixed(1)}% (executing repayFromYield)`
            );
            const ok = await executeTx(
              `RepayFromYield ${mktLabel} ${user.slice(0, 8)}`,
              CANONICAL_V4_DEPLOY.selfRepayController,
              FREEVERT_SELF_REPAY_KEEPER_ABI,
              "repayFromYield",
              [marketId, user, 0n]
            );
            loanActionBackoff.set(key, blockTimestamp + (ok ? 60 : 120));
          }
        }
      }
      console.log(
        ` ★ [SelfRepayController v4] Tracked=${knownBorrowerPairs.size} | ActiveDebtLoans=${activeDebtPairs.length}${
          pvFailed > 0 ? ` | ReadErrs=${pvFailed}` : ""
        } | Controller=${CANONICAL_V4_DEPLOY.selfRepayController}`
      );
    } else {
      console.log(
        ` ★ [SelfRepayController v4] ActiveDebtLoans=0 (auto-discovering from block ${CANONICAL_V4_DEPLOY.deployBlock}) | Controller=${CANONICAL_V4_DEPLOY.selfRepayController}`
      );
    }
  };
}
