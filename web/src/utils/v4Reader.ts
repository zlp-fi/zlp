import { type Address, zeroAddress } from "viem";
import {
  CHAINLINK_PRICE_MINI_ABI,
  CL_POOL_MINI_ABI,
  CORE_VAULT_V4_READ_ABI,
  ERC20_ABI,
  ETH_BTC_META_VAULT_V4_ABI,
  FREEVERT_META_ORACLE_ABI,
  USDC_META_VAULT_V4_ABI
} from "../config/abis";
import {
  AERO_BASE,
  CBBTC_BASE,
  type ProtocolConnectionSettings,
  USDC_BASE,
  WETH_BASE
} from "../config/network";
import type { VaultSummaryData } from "./format";
import type { EthBtcSnapshotData, MetaVaultSnapshotData } from "./metaVaultHistory";

const FEED_ETH_USD: Address = "0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70";
const FEED_BTC_USD: Address = "0x64c911996D3c6aC71f9b455B1E8E7266BcbD848F";
const FEED_USDC_USD: Address = "0x7e860098F58bBFC8648a4311b374B1D669a2bc6B";
const FEED_AERO_USD: Address = "0x4EC5970fC728C5f65ba413992CD5fF6FD70fcfF0";

function tokenMeta(addr: Address): { symbol: string; decimals: number } {
  const low = addr.toLowerCase();
  if (low === WETH_BASE.toLowerCase()) return { symbol: "WETH", decimals: 18 };
  if (low === CBBTC_BASE.toLowerCase()) return { symbol: "cbBTC", decimals: 8 };
  if (low === USDC_BASE.toLowerCase()) return { symbol: "USDC", decimals: 6 };
  if (low === AERO_BASE.toLowerCase()) return { symbol: "AERO", decimals: 18 };
  return { symbol: "TOKEN", decimals: 18 };
}

function priceForToken(
  addr: Address,
  prices: { eth: bigint; btc: bigint; usdc: bigint; aero: bigint }
): bigint {
  const low = addr.toLowerCase();
  if (low === WETH_BASE.toLowerCase()) return prices.eth;
  if (low === CBBTC_BASE.toLowerCase()) return prices.btc;
  if (low === USDC_BASE.toLowerCase()) return prices.usdc;
  if (low === AERO_BASE.toLowerCase()) return prices.aero;
  return 0n;
}

export async function fetchZlpV4State(
  publicClient: any,
  settings: ProtocolConnectionSettings,
  userAddress: Address
): Promise<{
  blockNumber: bigint;
  vaults: VaultSummaryData[];
  metaSnap: MetaVaultSnapshotData | null;
  ethBtcSnap: EthBtcSnapshotData | null;
}> {
  const usdcMeta = settings.metaVault;
  const ebMeta = settings.ethBtcMetaVault;
  const cores = settings.v4CoreVaults;
  const queryUser = userAddress;

  // Batch 1: Meta-Vaults + Oracles + Chainlink feeds + CoreVault static/dynamic state + User wallet
  const staticCoreCalls: any[] = [];
  const CORE_STRIDE = 17;
  for (const c of cores) {
    staticCoreCalls.push(
      { address: c.address, abi: CORE_VAULT_V4_READ_ABI, functionName: "name" },
      { address: c.address, abi: CORE_VAULT_V4_READ_ABI, functionName: "symbol" },
      { address: c.address, abi: CORE_VAULT_V4_READ_ABI, functionName: "POOL" },
      { address: c.address, abi: CORE_VAULT_V4_READ_ABI, functionName: "GAUGE" },
      { address: c.address, abi: CORE_VAULT_V4_READ_ABI, functionName: "TOKEN0" },
      { address: c.address, abi: CORE_VAULT_V4_READ_ABI, functionName: "TOKEN1" },
      { address: c.address, abi: CORE_VAULT_V4_READ_ABI, functionName: "TICK_SPACING" },
      { address: c.address, abi: CORE_VAULT_V4_READ_ABI, functionName: "totalSupply" },
      { address: c.address, abi: CORE_VAULT_V4_READ_ABI, functionName: "getPositionState" },
      { address: c.address, abi: CORE_VAULT_V4_READ_ABI, functionName: "strategyParams" },
      { address: c.address, abi: CORE_VAULT_V4_READ_ABI, functionName: "totalBuckets" },
      { address: c.address, abi: CORE_VAULT_V4_READ_ABI, functionName: "totalUnderlying" },
      { address: c.address, abi: CORE_VAULT_V4_READ_ABI, functionName: "isLockupActive" },
      { address: c.address, abi: CORE_VAULT_V4_READ_ABI, functionName: "canRebalance" },
      { address: c.address, abi: CORE_VAULT_V4_READ_ABI, functionName: "currentAuctionSlippageBps" },
      {
        address: c.address,
        abi: CORE_VAULT_V4_READ_ABI,
        functionName: "pendingAero",
        args: [c.metaKind === "ethBtc" ? ebMeta : usdcMeta]
      },
      {
        address: c.address,
        abi: CORE_VAULT_V4_READ_ABI,
        functionName: "balanceOf",
        args: [queryUser]
      }
    );
  }

  const headCalls: any[] = [
    // Chainlink USD feeds (0..3)
    { address: FEED_ETH_USD, abi: CHAINLINK_PRICE_MINI_ABI, functionName: "latestRoundData" },
    { address: FEED_BTC_USD, abi: CHAINLINK_PRICE_MINI_ABI, functionName: "latestRoundData" },
    { address: FEED_USDC_USD, abi: CHAINLINK_PRICE_MINI_ABI, functionName: "latestRoundData" },
    { address: FEED_AERO_USD, abi: CHAINLINK_PRICE_MINI_ABI, functionName: "latestRoundData" },
    // Oracles (4..6)
    { address: settings.oracleUsdcMeta, abi: FREEVERT_META_ORACLE_ABI, functionName: "navPerShareUsdX18" },
    { address: settings.oracleEthBtcUsdc, abi: FREEVERT_META_ORACLE_ABI, functionName: "navPerShareUsdX18" },
    { address: settings.oracleEthBtcWeth, abi: FREEVERT_META_ORACLE_ABI, functionName: "prices" },
    // UsdcMetaVaultV4 (7..20)
    { address: usdcMeta, abi: USDC_META_VAULT_V4_ABI, functionName: "activeIndex" },
    { address: usdcMeta, abi: USDC_META_VAULT_V4_ABI, functionName: "activeCoreVault" },
    { address: usdcMeta, abi: USDC_META_VAULT_V4_ABI, functionName: "totalSupply" },
    { address: usdcMeta, abi: USDC_META_VAULT_V4_ABI, functionName: "accountedCoreShares" },
    { address: usdcMeta, abi: USDC_META_VAULT_V4_ABI, functionName: "unlockedCoreShares" },
    { address: usdcMeta, abi: USDC_META_VAULT_V4_ABI, functionName: "lockedProfitCoreShares" },
    { address: usdcMeta, abi: USDC_META_VAULT_V4_ABI, functionName: "totalValueUsdX18" },
    { address: usdcMeta, abi: USDC_META_VAULT_V4_ABI, functionName: "lastRotationAt" },
    { address: usdcMeta, abi: USDC_META_VAULT_V4_ABI, functionName: "totalRotations" },
    { address: usdcMeta, abi: USDC_META_VAULT_V4_ABI, functionName: "cumulativeAeroCompounded" },
    { address: usdcMeta, abi: USDC_META_VAULT_V4_ABI, functionName: "ethVolState" },
    { address: usdcMeta, abi: USDC_META_VAULT_V4_ABI, functionName: "btcVolState" },
    { address: usdcMeta, abi: USDC_META_VAULT_V4_ABI, functionName: "evaluateCandidates" },
    { address: usdcMeta, abi: USDC_META_VAULT_V4_ABI, functionName: "balanceOf", args: [queryUser] },
    // EthBtcMetaVaultV4 (21..33)
    { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_ABI, functionName: "activeIndex" },
    { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_ABI, functionName: "activeCoreVault" },
    { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_ABI, functionName: "totalSupply" },
    { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_ABI, functionName: "accountedCoreShares" },
    { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_ABI, functionName: "unlockedCoreShares" },
    { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_ABI, functionName: "lockedProfitCoreShares" },
    { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_ABI, functionName: "totalValueUsdX18" },
    { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_ABI, functionName: "lastRotationAt" },
    { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_ABI, functionName: "totalRotations" },
    { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_ABI, functionName: "cumulativeAeroCompounded" },
    { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_ABI, functionName: "ethBtcVolState" },
    { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_ABI, functionName: "evaluateCandidates" },
    { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_ABI, functionName: "balanceOf", args: [queryUser] },
    // User wallet balances (34..37)
    { address: USDC_BASE, abi: ERC20_ABI, functionName: "balanceOf", args: [queryUser] },
    { address: WETH_BASE, abi: ERC20_ABI, functionName: "balanceOf", args: [queryUser] },
    { address: CBBTC_BASE, abi: ERC20_ABI, functionName: "balanceOf", args: [queryUser] },
    { address: AERO_BASE, abi: ERC20_ABI, functionName: "balanceOf", args: [queryUser] },
    // Bunker balances (38..40)
    { address: usdcMeta, abi: USDC_META_VAULT_V4_ABI, functionName: "bunkerUsdc" },
    { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_ABI, functionName: "bunkerWeth" },
    { address: ebMeta, abi: ETH_BTC_META_VAULT_V4_ABI, functionName: "bunkerBtc" }
  ];

  const [blockNumber, ethBal, mc] = await Promise.all([
    publicClient.getBlockNumber(),
    queryUser !== zeroAddress ? publicClient.getBalance({ address: queryUser }).catch(() => 0n) : Promise.resolve(0n),
    publicClient.multicall({ contracts: [...headCalls, ...staticCoreCalls], allowFailure: true })
  ]);

  const g = <T>(idx: number, fb: T): T => {
    const r = mc[idx];
    return r && r.status === "success" ? (r.result as T) : fb;
  };

  const clPx = (idx: number): bigint => {
    const res = g<readonly [bigint, bigint, bigint, bigint, bigint] | null>(idx, null);
    if (!res || res[1] <= 0n) return 0n;
    return res[1] * 10n ** 10n; // 8-dec Chainlink -> 1e18 USD
  };

  const prices = {
    eth: clPx(0) || 2000n * 10n ** 18n,
    btc: clPx(1) || 70000n * 10n ** 18n,
    usdc: clPx(2) || 10n ** 18n,
    aero: clPx(3) || 45n * 10n ** 16n
  };

  const [, usdcNavRaw] = g<readonly [bigint, bigint]>(4, [10n ** 18n, 10n ** 18n]);
  const [, ebNavUsdRaw] = g<readonly [bigint, bigint]>(5, [10n ** 18n, 10n ** 18n]);
  const [, ebWethPriceRawX36] = g<readonly [bigint, bigint]>(6, [0n, 0n]);

  const userWalletUsdc = queryUser !== zeroAddress ? g<bigint>(34, 0n) : 0n;
  const userWalletWeth = queryUser !== zeroAddress ? g<bigint>(35, 0n) : 0n;
  const userWalletCbBtc = queryUser !== zeroAddress ? g<bigint>(36, 0n) : 0n;
  const userWalletAero = queryUser !== zeroAddress ? g<bigint>(37, 0n) : 0n;

  const usdcActiveIdx = Number(g<number>(7, 4));
  const usdcActiveCore = g<Address>(8, zeroAddress);
  const usdcTotalSupply = g<bigint>(9, 0n);
  const usdcAccounted = g<bigint>(10, 0n);
  const usdcUnlocked = g<bigint>(11, 0n);
  const usdcLocked = g<bigint>(12, 0n);
  const usdcTvl = g<bigint>(13, 0n);
  const usdcLastRot = Number(g<number>(14, 0));
  const usdcTotRot = Number(g<number>(15, 0));
  const usdcCumAero = g<bigint>(16, 0n);
  const ethVol = g<readonly [bigint, bigint, number, number]>(17, [0n, 0n, 0, 0]);
  const btcVol = g<readonly [bigint, bigint, number, number]>(18, [0n, 0n, 0, 0]);
  const usdcEval = g<any>(19, null);
  const userUsdcMetaShares = queryUser !== zeroAddress ? g<bigint>(20, 0n) : 0n;

  const ebActiveIdx = Number(g<number>(21, 2));
  const ebActiveCore = g<Address>(22, zeroAddress);
  const ebTotalSupply = g<bigint>(23, 0n);
  const ebAccounted = g<bigint>(24, 0n);
  const ebUnlocked = g<bigint>(25, 0n);
  const ebLocked = g<bigint>(26, 0n);
  const ebTvl = g<bigint>(27, 0n);
  const ebLastRot = Number(g<number>(28, 0));
  const ebTotRot = Number(g<number>(29, 0));
  const ebCumAero = g<bigint>(30, 0n);
  const ebVol = g<readonly [bigint, bigint, number, number]>(31, [0n, 0n, 0, 0]);
  const ebEval = g<any>(32, null);
  const userEbMetaShares = queryUser !== zeroAddress ? g<bigint>(33, 0n) : 0n;

  const bunkerUsdc = g<bigint>(38, 0n);
  const bunkerWeth = g<bigint>(39, 0n);
  const bunkerBtc = g<bigint>(40, 0n);

  // Batch 2: Pool slot0 + fee for each of the 6 CoreVaultV4 pools
  const corePools: Address[] = cores.map((_, i) =>
    g<Address>(headCalls.length + i * CORE_STRIDE + 2, zeroAddress)
  );
  const poolCalls: any[] = [];
  for (const p of corePools) {
    poolCalls.push(
      { address: p, abi: CL_POOL_MINI_ABI, functionName: "slot0" },
      { address: p, abi: CL_POOL_MINI_ABI, functionName: "fee" }
    );
  }
  const poolMc = await publicClient.multicall({ contracts: poolCalls, allowFailure: true });
  const gp = <T>(idx: number, fb: T): T => {
    const r = poolMc[idx];
    return r && r.status === "success" ? (r.result as T) : fb;
  };

  let usdcMetaPendingAero = 0n;
  let ebMetaPendingAero = 0n;
  const vaults: VaultSummaryData[] = [];

  for (let i = 0; i < cores.length; i++) {
    const c = cores[i];
    const off = headCalls.length + i * CORE_STRIDE;
    const vaultName = g<string>(off, c.label);
    const vaultSymbol = g<string>(off + 1, "zlpCORE");
    const pool = g<Address>(off + 2, zeroAddress);
    const gauge = g<Address>(off + 3, zeroAddress);
    const token0 = g<Address>(off + 4, zeroAddress);
    const token1 = g<Address>(off + 5, zeroAddress);
    const tickSpacing = Number(g<number>(off + 6, 10));
    const coreTotalSupply = g<bigint>(off + 7, 0n);
    const pos = g<any>(off + 8, null);
    const sParams = g<any>(off + 9, null);
    const buckets = g<readonly [bigint, bigint, bigint, bigint, bigint, bigint]>(off + 10, [
      0n,
      0n,
      0n,
      0n,
      0n,
      0n
    ]);
    const underlying = g<readonly [bigint, bigint]>(off + 11, [0n, 0n]);
    const lockup = g<readonly [boolean, bigint]>(off + 12, [false, 0n]);
    const canReb = g<readonly [boolean, string]>(off + 13, [false, ""]);
    const aucSlip = g<readonly [number, bigint]>(off + 14, [0, 0n]);
    const metaPendAero = g<bigint>(off + 15, 0n);
    const userCoreShares = queryUser !== zeroAddress ? g<bigint>(off + 16, 0n) : 0n;

    if (c.address.toLowerCase() === usdcActiveCore.toLowerCase()) usdcMetaPendingAero = metaPendAero;
    if (c.address.toLowerCase() === ebActiveCore.toLowerCase()) ebMetaPendingAero = metaPendAero;

    const slot0 = gp<readonly [bigint, number, number, number, number, boolean]>(i * 2, [
      0n,
      0,
      0,
      0,
      0,
      true
    ]);
    const poolFeePips = Number(gp<number>(i * 2 + 1, 500));

    const m0 = tokenMeta(token0);
    const m1 = tokenMeta(token1);
    const p0 = priceForToken(token0, prices);
    const p1 = priceForToken(token1, prices);
    const [total0, total1] = underlying;
    const tvl0 = (total0 * p0) / 10n ** BigInt(m0.decimals);
    const tvl1 = (total1 * p1) / 10n ** BigInt(m1.decimals);
    const tvlUsdX18 = tvl0 + tvl1;

    const baseLower = pos ? Number(pos.baseLower) : 0;
    const baseUpper = pos ? Number(pos.baseUpper) : 0;
    const spotTick = Number(slot0[1]);
    const isSeeded = coreTotalSupply > 0n && buckets[0] > 0n;
    const inRange = !isSeeded || (spotTick >= baseLower && spotTick < baseUpper);

    // Pull live AERO & Fee APRs directly from Meta-Vault's on-chain v4 evaluator
    let aeroAprBps = 0n;
    let feeAprBps = 0n;
    let netAprBps = 0n;
    if (c.metaKind === "usdc" && usdcEval) {
      aeroAprBps = BigInt(usdcEval.candidateAeroAprs[c.slotIdx] ?? 0n);
      feeAprBps = BigInt(usdcEval.candidateFeeAprs[c.slotIdx] ?? 0n);
      netAprBps = BigInt(usdcEval.candidateGrossAprs[c.slotIdx] ?? 0n);
    } else if (c.metaKind === "ethBtc" && ebEval) {
      aeroAprBps = BigInt(ebEval.candidateAeroAprs[c.slotIdx] ?? 0n);
      feeAprBps = BigInt(ebEval.candidateFeeAprs[c.slotIdx] ?? 0n);
      netAprBps = BigInt(ebEval.candidateGrossAprs[c.slotIdx] ?? 0n);
    }

    const userAmount0 = coreTotalSupply > 0n ? (total0 * userCoreShares) / coreTotalSupply : 0n;
    const userAmount1 = coreTotalSupply > 0n ? (total1 * userCoreShares) / coreTotalSupply : 0n;
    const userPositionUsdX18 =
      coreTotalSupply > 0n ? (tvlUsdX18 * userCoreShares) / coreTotalSupply : 0n;

    const walletBalFor = (addr: Address) => {
      const low = addr.toLowerCase();
      if (low === USDC_BASE.toLowerCase()) return userWalletUsdc;
      if (low === WETH_BASE.toLowerCase()) return userWalletWeth;
      if (low === CBBTC_BASE.toLowerCase()) return userWalletCbBtc;
      return 0n;
    };

    vaults.push({
      coreVault: c.address,
      autoVault: zeroAddress,
      pool,
      gauge,
      token0,
      token1,
      vaultName,
      vaultSymbol,
      symbol0: m0.symbol,
      symbol1: m1.symbol,
      decimals0: m0.decimals,
      decimals1: m1.decimals,
      tickSpacing,
      oracleTier: 1,
      isFlagship: true,
      spotTick,
      twapTick: spotTick,
      sqrtPriceX96: slot0[0],
      poolFeePips,
      unstakedFeePips: poolFeePips,
      baseLower,
      baseUpper,
      limitLower: pos ? Number(pos.limitLower) : 0,
      limitUpper: pos ? Number(pos.limitUpper) : 0,
      halfWidthTicks: sParams ? Number(sParams.halfWidthTicks) : 100,
      twapWindow: sParams ? Number(sParams.twapWindow) : 1800,
      cooldown: sParams ? Number(sParams.cooldown) : 900,
      maxSwapBps: sParams ? Number(sParams.maxSwapBps) : 8000,
      maxSlippageBps: sParams ? Number(sParams.maxSlippageBps) : 75,
      yieldModeConfig: sParams ? Number(sParams.yieldMode) : 0,
      yieldState: pos ? Number(pos.yieldState) : 0,
      inRange,
      isSeeded,
      isLockupActive: Boolean(lockup[0]),
      unlockBlock: lockup[1],
      liqBase: buckets[0],
      liqMain: buckets[2],
      liqStaging: buckets[3],
      liqLimit: buckets[1],
      total0,
      total1,
      coreTotalSupply,
      autoTotalSupply: 0n,
      autoSharePriceX18: 10n ** 18n,
      price0UsdX18: p0,
      price1UsdX18: p1,
      aeroPriceUsdX18: prices.aero,
      tvlUsdX18,
      poolVolume24hUsdX18: 0n,
      poolFees24hUsdX18: 0n,
      feeAprBps,
      aeroAprBps,
      netAprBps,
      canRebalance: Boolean(canReb[0]),
      rebalanceReason: canReb[1] || "",
      auctionSlippageBps: Number(aucSlip[0]),
      harvestableAero: 0n,
      canHarvest: false,
      canConsolidate: buckets[3] > 0n && !lockup[0],
      userCoreShares,
      userAutoShares: 0n,
      userEffectiveCoreShares: userCoreShares,
      userAmount0,
      userAmount1,
      userPositionUsdX18,
      userPendingAero: 0n,
      userWallet0: walletBalFor(token0),
      userWallet1: walletBalFor(token1),
      userWalletAero,
      userWalletEth: ethBal
    });
  }

  const usdcSharePxX18 =
    usdcNavRaw > 0n
      ? usdcNavRaw
      : usdcTotalSupply > 0n
      ? (usdcTvl * 10n ** 18n) / usdcTotalSupply
      : 10n ** 18n;
  const usdcCandidates: Address[] = [
    ...cores.filter((c) => c.metaKind === "usdc").map((c) => c.address),
    zeroAddress // Slot 4 = Built-In Idle 100% USDC Cash Shelter
  ];

  const metaSnap: MetaVaultSnapshotData | null = usdcEval
    ? {
        activeIndex: usdcActiveIdx,
        activeCoreVault: usdcActiveCore,
        activePairGroup: usdcActiveIdx <= 1 ? 1 : usdcActiveIdx <= 3 ? 2 : 0,
        totalSupply: usdcTotalSupply,
        accountedCoreShares: usdcAccounted,
        unlockedCoreShares: usdcUnlocked,
        lockedProfitCoreShares: usdcLocked,
        tvlUsdX18: usdcTvl,
        sharePriceUsdcX18: usdcSharePxX18,
        currentLiveAprBps: BigInt(usdcEval.currentGrossAprBps ?? 0n),
        currentNetAprBps: BigInt(usdcEval.currentNetAprBps ?? 0n),
        candidateVaultsAprBps: (usdcEval.candidateGrossAprs as readonly bigint[]).map((x) => BigInt(x)),
        candidateVaultsLvrBps: (usdcEval.candidateLvrBps as readonly bigint[]).map((x) => BigInt(x)),
        candidateVaultsNetAprBps: (usdcEval.candidateNetAprs as readonly bigint[]).map((x) => BigInt(x)),
        candidateEligible: [...(usdcEval.candidateReady as readonly boolean[])],
        candidateCoreVaults: usdcCandidates,
        ethEwmaVarBps: ethVol[0] >= ethVol[1] ? ethVol[0] : ethVol[1],
        btcEwmaVarBps: btcVol[0] >= btcVol[1] ? btcVol[0] : btcVol[1],
        ethFastVarBps: ethVol[0],
        ethSlowVarBps: ethVol[1],
        btcFastVarBps: btcVol[0],
        btcSlowVarBps: btcVol[1],
        ethVolUpdatedAt: Number(ethVol[3]),
        btcVolUpdatedAt: Number(btcVol[3]),
        bunkerUsdc,
        canRotateNow: Boolean(usdcEval.shouldRotate),
        recommendedTargetIndex: Number(usdcEval.bestTargetIndex),
        rotationReason: String(usdcEval.reason || ""),
        lastRotationAt: usdcLastRot,
        totalRotations: usdcTotRot,
        cumulativeAeroCompounded: usdcCumAero,
        pendingAero: usdcMetaPendingAero,
        userMetaShares: userUsdcMetaShares,
        userValueUsdcX18: (userUsdcMetaShares * usdcSharePxX18) / 10n ** 18n,
        userWalletUsdc
      }
    : null;

  const ebShareUsdX18 =
    ebNavUsdRaw > 0n
      ? ebNavUsdRaw
      : ebTotalSupply > 0n
      ? (ebTvl * 10n ** 18n) / ebTotalSupply
      : 10n ** 18n;
  const ebShareWethX18 =
    ebWethPriceRawX36 > 0n
      ? ebWethPriceRawX36 / 10n ** 18n
      : prices.eth > 0n
      ? (ebShareUsdX18 * 10n ** 18n) / prices.eth
      : 0n;
  const ebTvlWethX18 =
    prices.eth > 0n ? (ebTvl * 10n ** 18n) / prices.eth : (ebTotalSupply * ebShareWethX18) / 10n ** 18n;
  const ebCandidates: Address[] = [
    ...cores.filter((c) => c.metaKind === "ethBtc").map((c) => c.address),
    zeroAddress // Slot 2 = Built-In Idle 50/50 Spot Bunker
  ];

  const ethBtcSnap: EthBtcSnapshotData | null = ebEval
    ? {
        activeIndex: ebActiveIdx,
        activeCoreVault: ebActiveCore,
        activeWidthGroup: ebActiveIdx === 2 ? 2 : 0,
        totalSupply: ebTotalSupply,
        accountedCoreShares: ebAccounted,
        unlockedCoreShares: ebUnlocked,
        lockedProfitCoreShares: ebLocked,
        tvlUsdX18: ebTvl,
        tvlWethX18: ebTvlWethX18,
        sharePriceUsdX18: ebShareUsdX18,
        sharePriceWethX18: ebShareWethX18,
        currentLiveAprBps: BigInt(ebEval.currentGrossAprBps ?? 0n),
        currentNetAprBps: BigInt(ebEval.currentNetAprBps ?? 0n),
        candidateVaultsAprBps: (ebEval.candidateGrossAprs as readonly bigint[]).map((x) => BigInt(x)),
        candidateVaultsLvrBps: (ebEval.candidateLvrBps as readonly bigint[]).map((x) => BigInt(x)),
        candidateVaultsNetAprBps: (ebEval.candidateNetAprs as readonly bigint[]).map((x) => BigInt(x)),
        candidateEligible: [...(ebEval.candidateReady as readonly boolean[])],
        candidateCoreVaults: ebCandidates,
        ethBtcEwmaVarBps: ebVol[0] >= ebVol[1] ? ebVol[0] : ebVol[1],
        ethBtcFastVarBps: ebVol[0],
        ethBtcSlowVarBps: ebVol[1],
        ethBtcVolUpdatedAt: Number(ebVol[3]),
        bunkerWeth,
        bunkerBtc,
        canRotateNow: Boolean(ebEval.shouldRotate),
        recommendedTargetIndex: Number(ebEval.bestTargetIndex),
        rotationReason: String(ebEval.reason || ""),
        lastRotationAt: ebLastRot,
        totalRotations: ebTotRot,
        cumulativeAeroCompounded: ebCumAero,
        pendingAero: ebMetaPendingAero,
        userMetaShares: userEbMetaShares,
        userValueUsdX18: (userEbMetaShares * ebShareUsdX18) / 10n ** 18n,
        userValueWethX18: (userEbMetaShares * ebShareWethX18) / 10n ** 18n,
        userWalletWeth,
        userWalletUsdc
      }
    : null;

  return { blockNumber, vaults, metaSnap, ethBtcSnap };
}
