import { formatEther, formatUnits } from "viem";
import { VAULT_LENS_ABI } from "../config/abis";

export type VaultSummaryData = Awaited<
  ReturnType<any>
> extends never
  ? never
  : {
      coreVault: `0x${string}`;
      autoVault: `0x${string}`;
      pool: `0x${string}`;
      gauge: `0x${string}`;
      token0: `0x${string}`;
      token1: `0x${string}`;
      vaultName: string;
      vaultSymbol: string;
      symbol0: string;
      symbol1: string;
      decimals0: number;
      decimals1: number;
      tickSpacing: number;
      oracleTier: number;
      isFlagship: boolean;
      spotTick: number;
      twapTick: number;
      sqrtPriceX96: bigint;
      poolFeePips: number;
      unstakedFeePips: number;
      baseLower: number;
      baseUpper: number;
      limitLower: number;
      limitUpper: number;
      halfWidthTicks: number;
      twapWindow: number;
      cooldown: number;
      maxSwapBps: number;
      maxSlippageBps: number;
      yieldModeConfig: number;
      yieldState: number;
      inRange: boolean;
      isSeeded: boolean;
      isLockupActive: boolean;
      unlockBlock: bigint;
      liqBase: bigint;
      liqMain: bigint;
      liqStaging: bigint;
      liqLimit: bigint;
      total0: bigint;
      total1: bigint;
      coreTotalSupply: bigint;
      autoTotalSupply: bigint;
      autoSharePriceX18: bigint;
      price0UsdX18: bigint;
      price1UsdX18: bigint;
      aeroPriceUsdX18: bigint;
      tvlUsdX18: bigint;
      poolVolume24hUsdX18: bigint;
      poolFees24hUsdX18: bigint;
      feeAprBps: bigint;
      aeroAprBps: bigint;
      netAprBps: bigint;
      canRebalance: boolean;
      rebalanceReason: string;
      auctionSlippageBps: number;
      harvestableAero: bigint;
      canHarvest: boolean;
      canConsolidate: boolean;
      userCoreShares: bigint;
      userAutoShares: bigint;
      userEffectiveCoreShares: bigint;
      userAmount0: bigint;
      userAmount1: bigint;
      userPositionUsdX18: bigint;
      userPendingAero: bigint;
      userWallet0: bigint;
      userWallet1: bigint;
      userWalletAero: bigint;
      userWalletEth: bigint;
    };

void VAULT_LENS_ABI;

export function formatUsd(usdX18: bigint, compact = false): string {
  const num = Number(formatEther(usdX18));
  if (!Number.isFinite(num) || num <= 0) return "$0.00";
  if (compact && num >= 1_000_000) return `$${(num / 1_000_000).toFixed(2)}M`;
  if (compact && num >= 10_000) return `$${(num / 1_000).toFixed(1)}K`;
  return new Intl.NumberFormat("en-US", {
    style: "currency",
    currency: "USD",
    minimumFractionDigits: 2,
    maximumFractionDigits: 2
  }).format(num);
}

export function formatApr(bps: bigint): string {
  const pct = Number(bps) / 100;
  if (!Number.isFinite(pct) || pct <= 0) return "0.00%";
  if (pct > 9999) return ">9,999%";
  return `${pct.toFixed(2)}%`;
}

export function formatSignedApr(bps: bigint): string {
  const pct = Number(bps) / 100;
  if (!Number.isFinite(pct) || Math.abs(pct) < 0.005) return "0.00%";
  if (pct > 9999) return ">+9,999%";
  if (pct < -9999) return "<-9,999%";
  return `${pct > 0 ? "+" : ""}${pct.toFixed(2)}%`;
}

export function formatToken(raw: bigint, decimals: number, maxDecimals = 4): string {
  const val = Number(formatUnits(raw, decimals));
  if (!Number.isFinite(val) || val === 0) return "0";
  if (val < 0.0001) return "<0.0001";
  return val.toLocaleString("en-US", {
    minimumFractionDigits: 0,
    maximumFractionDigits: maxDecimals
  });
}

/**
 * Converts a Uniswap V3 / Slipstream tick into human-readable price of token0 in token1,
 * or inverted when token0 is USDC (e.g. USDC/cbBTC -> displays cbBTC price in USDC).
 */
export function formatTickPrice(
  tick: number,
  decimals0: number,
  decimals1: number,
  symbol0: string,
  symbol1: string
): { value: string; unit: string } {
  const rawRatio = Math.pow(1.0001, tick) * Math.pow(10, decimals0 - decimals1);
  // If token0 is a USD stablecoin and token1 is volatile (e.g. USDC / cbBTC), invert so users see $90,000 BTC/USDC
  const invert = symbol0.toUpperCase().includes("USD") && !symbol1.toUpperCase().includes("USD");
  const p = invert ? (rawRatio > 0 ? 1 / rawRatio : 0) : rawRatio;
  const unit = invert ? `${symbol0}/${symbol1}` : `${symbol1}/${symbol0}`;

  if (!Number.isFinite(p) || p <= 0) return { value: "—", unit };
  if (p >= 100) {
    return {
      value: p.toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: 2 }),
      unit
    };
  }
  if (p >= 1) {
    return {
      value: p.toLocaleString("en-US", { minimumFractionDigits: 4, maximumFractionDigits: 4 }),
      unit
    };
  }
  return {
    value: p.toLocaleString("en-US", { minimumFractionDigits: 5, maximumFractionDigits: 6 }),
    unit
  };
}

export function halfWidthToPct(halfWidthTicks: number): string {
  const pct = (Math.pow(1.0001, halfWidthTicks) - 1) * 100;
  return `±${pct.toFixed(2)}%`;
}

export function shortAddr(addr: string): string {
  if (!addr || addr.length < 10) return addr;
  return `${addr.slice(0, 6)}…${addr.slice(-4)}`;
}

export function formatUsdNumber(num: number, compact = false): string {
  if (!Number.isFinite(num)) return "$0.00";
  const abs = Math.abs(num);
  const sign = num < -0.0005 ? "-" : "";
  if (compact && abs >= 1_000_000) return `${sign}$${(abs / 1_000_000).toFixed(2)}M`;
  if (compact && abs >= 10_000) return `${sign}$${(abs / 1_000).toFixed(1)}K`;
  return (
    sign +
    new Intl.NumberFormat("en-US", {
      style: "currency",
      currency: "USD",
      minimumFractionDigits: 2,
      maximumFractionDigits: abs > 0 && abs < 0.1 ? 4 : 2
    }).format(abs)
  );
}

export function formatSignedUsd(num: number): string {
  if (!Number.isFinite(num) || Math.abs(num) < 0.0005) return "$0.00";
  const prefix = num > 0 ? "+" : "-";
  const abs = Math.abs(num);
  return `${prefix}${new Intl.NumberFormat("en-US", {
    style: "currency",
    currency: "USD",
    minimumFractionDigits: 2,
    maximumFractionDigits: abs < 0.1 ? 4 : 2
  }).format(abs)}`;
}

export function formatSignedPct(pct: number): string {
  if (!Number.isFinite(pct) || Math.abs(pct) < 0.005) return "0.00%";
  return `${pct > 0 ? "+" : ""}${pct.toFixed(2)}%`;
}

export function tokenRawToUsd(raw: bigint, decimals: number, priceUsdX18: bigint): number {
  if (raw === 0n || priceUsdX18 === 0n) return 0;
  const tok = Number(formatUnits(raw, decimals));
  const px = Number(formatEther(priceUsdX18));
  if (!Number.isFinite(tok) || !Number.isFinite(px)) return 0;
  return tok * px;
}

export function formatShareMultiplier(autoSharePriceX18: bigint): {
  multiplier: number;
  label: string;
  boostPct: number;
} {
  if (autoSharePriceX18 === 0n) {
    return { multiplier: 1, label: "1.0000x", boostPct: 0 };
  }
  const m = Number(formatEther(autoSharePriceX18));
  if (!Number.isFinite(m) || m <= 0) {
    return { multiplier: 1, label: "1.0000x", boostPct: 0 };
  }
  return {
    multiplier: m,
    label: `${m.toFixed(4)}x`,
    boostPct: (m - 1) * 100
  };
}

/**
 * Computes distance (%) from current spot price to the displayed Min & Max range boundaries,
 * plus Spot-vs-TWAP spread in bps.
 */
export function computeRangeTelemetry(vault: VaultSummaryData): {
  isInvertedDisplay: boolean;
  spotPctInBar: number;
  twapPctInBar: number;
  cushionToMinPct: number;
  cushionToMaxPct: number;
  twapSpreadBps: number;
} {
  const isInvertedDisplay =
    vault.symbol0.toUpperCase().includes("USD") && !vault.symbol1.toUpperCase().includes("USD");

  const span = Math.max(1, vault.baseUpper - vault.baseLower);
  const rawSpot = ((vault.spotTick - vault.baseLower) / span) * 100;
  const rawTwap = ((vault.twapTick - vault.baseLower) / span) * 100;

  const spotPctInBar = Math.max(
    2,
    Math.min(98, isInvertedDisplay ? 100 - rawSpot : rawSpot)
  );
  const twapPctInBar = Math.max(
    2,
    Math.min(98, isInvertedDisplay ? 100 - rawTwap : rawTwap)
  );

  const cushionToMinPct = !vault.isSeeded
    ? -(Math.pow(1.0001, vault.halfWidthTicks) - 1) * 100
    : isInvertedDisplay
    ? (Math.pow(1.0001, vault.spotTick - vault.baseUpper) - 1) * 100
    : (Math.pow(1.0001, vault.baseLower - vault.spotTick) - 1) * 100;

  const cushionToMaxPct = !vault.isSeeded
    ? (Math.pow(1.0001, vault.halfWidthTicks) - 1) * 100
    : isInvertedDisplay
    ? (Math.pow(1.0001, vault.spotTick - vault.baseLower) - 1) * 100
    : (Math.pow(1.0001, vault.baseUpper - vault.spotTick) - 1) * 100;

  const twapSpreadBps = Math.round(Math.abs(vault.spotTick - vault.twapTick));

  return {
    isInvertedDisplay,
    spotPctInBar,
    twapPctInBar,
    cushionToMinPct,
    cushionToMaxPct,
    twapSpreadBps
  };
}

/**
 * Estimates the one-time INV-01 dead-liquidity initial seed floor in USD when `!vault.isSeeded`.
 * Once seeded, any user can deposit arbitrary small amounts ($0.50+).
 */
export function estimateInitialSeedMinUsd(vault: VaultSummaryData): number {
  if (vault.isSeeded) return 0;
  const p0 = Number(formatEther(vault.price0UsdX18));
  const p1 = Number(formatEther(vault.price1UsdX18));
  // 100 * deadLiq across a symmetric band requires ~50,000 raw units on the stricter decimal leg;
  // add 25% safety margin for tick rounding & skew so the first seed never hits InitialSeedTooSmall.
  const leg0MinUsd = (50_000 / Math.pow(10, vault.decimals0)) * p0;
  const leg1MinUsd = (50_000 / Math.pow(10, vault.decimals1)) * p1;
  const twoSidedUsd = Math.max(leg0MinUsd, leg1MinUsd) * 2 * 1.25;
  return Math.max(0.5, Math.ceil(twoSidedUsd));
}

export function formatRelativeBlockAge(
  eventBlock: bigint,
  latestBlock: bigint | null
): string {
  if (!latestBlock || latestBlock <= eventBlock) return "Just now";
  // Base Flashblocks increment 5x/sec (~0.2s per block)
  const sec = Math.max(1, Math.round(Number(latestBlock - eventBlock) * 0.2));
  if (sec < 60) return `${sec}s ago`;
  if (sec < 3600) return `${Math.floor(sec / 60)}m ago`;
  if (sec < 86400) {
    const h = Math.floor(sec / 3600);
    const m = Math.floor((sec % 3600) / 60);
    return m > 0 ? `${h}h ${m}m ago` : `${h}h ago`;
  }
  const d = Math.floor(sec / 86400);
  const h = Math.floor((sec % 86400) / 3600);
  return h > 0 ? `${d}d ${h}h ago` : `${d}d ago`;
}
