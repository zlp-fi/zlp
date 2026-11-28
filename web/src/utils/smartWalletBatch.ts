import { type Address, type Hex } from "viem";
import { base } from "viem/chains";
import { getCapabilities, sendCalls, waitForCallsStatus } from "wagmi/actions";

import { wagmiConfig } from "../config/network";
import { isCoinbaseRampOriginSupported } from "./coinbaseRamp";

export interface BatchCall {
  to: Address;
  data?: Hex;
  value?: bigint;
}

export interface SmartWalletCapabilities {
  supportsBatching: boolean;
  supportsPaymaster: boolean;
  isSmartWallet: boolean;
  paymasterConfigured: boolean;
  gaslessActive: boolean;
  paymasterUrl: string | null;
}

export interface BatchExecutionResult {
  usedBatch: boolean;
  gaslessSponsored: boolean;
  transactionHash?: Hex;
  blockNumber?: bigint;
}

let cachedPaymasterProbe: { origin: string; configured: boolean; checkedAt: number } | null = null;

/**
 * Probes `/api/cdp/paymaster` once (cached for 5 min) so static Arweave/IPFS gateways or
 * unconfigured Cloudflare deploys cleanly skip `paymasterService` without ever throwing.
 */
export async function checkPaymasterConfigured(): Promise<boolean> {
  if (typeof window === "undefined") return false;
  if (!isCoinbaseRampOriginSupported()) return false;

  const origin = window.location.origin;
  const now = Date.now();
  if (
    cachedPaymasterProbe &&
    cachedPaymasterProbe.origin === origin &&
    now - cachedPaymasterProbe.checkedAt < 5 * 60_000
  ) {
    return cachedPaymasterProbe.configured;
  }

  try {
    const res = await fetch("/api/cdp/paymaster", { method: "GET" });
    const contentType = res.headers.get("content-type") ?? "";
    if (!res.ok || !contentType.includes("application/json")) {
      cachedPaymasterProbe = { origin, configured: false, checkedAt: now };
      return false;
    }
    const data = (await res.json()) as { configured?: boolean };
    const configured = data?.configured === true;
    cachedPaymasterProbe = { origin, configured, checkedAt: now };
    return configured;
  } catch {
    cachedPaymasterProbe = { origin, configured: false, checkedAt: now };
    return false;
  }
}

export function getPaymasterProxyUrl(): string | null {
  if (typeof window === "undefined") return null;
  if (!isCoinbaseRampOriginSupported()) return null;
  return `${window.location.origin}/api/cdp/paymaster`;
}

/**
 * Queries EIP-5792 wallet capabilities on Base (8453) + server paymaster readiness.
 */
export async function detectSmartWalletCapabilities(
  account: Address | undefined,
  connectorId?: string
): Promise<SmartWalletCapabilities> {
  const isCoinbaseSmartConnector =
    connectorId === "coinbaseWalletSDK" ||
    connectorId === "coinbaseWallet" ||
    connectorId === "baseAccount";

  const paymasterConfigured = await checkPaymasterConfigured();
  const paymasterUrl = paymasterConfigured ? getPaymasterProxyUrl() : null;

  if (!account) {
    return {
      supportsBatching: false,
      supportsPaymaster: false,
      isSmartWallet: false,
      paymasterConfigured,
      gaslessActive: false,
      paymasterUrl
    };
  }

  try {
    const rawCaps = (await getCapabilities(wagmiConfig, {
      account,
      chainId: base.id
    })) as Record<string, any> | undefined;

    const baseCaps =
      rawCaps?.[base.id] ?? rawCaps?.["0x2105"] ?? rawCaps?.[String(base.id)] ?? rawCaps ?? {};

    const supportsBatching = Boolean(
      baseCaps?.atomicBatch?.supported === true ||
        baseCaps?.atomic?.status === "supported" ||
        baseCaps?.atomic?.status === "ready"
    );
    const supportsPaymaster = Boolean(baseCaps?.paymasterService?.supported === true);
    const isSmartWallet = isCoinbaseSmartConnector || supportsBatching || supportsPaymaster;

    return {
      supportsBatching,
      supportsPaymaster,
      isSmartWallet,
      paymasterConfigured,
      gaslessActive: supportsPaymaster && paymasterConfigured && Boolean(paymasterUrl),
      paymasterUrl
    };
  } catch {
    // Non-EIP-5792 wallets (legacy MetaMask/Rabby EOAs) throw on wallet_getCapabilities
    return {
      supportsBatching: false,
      supportsPaymaster: false,
      isSmartWallet: isCoinbaseSmartConnector,
      paymasterConfigured,
      gaslessActive: false,
      paymasterUrl
    };
  }
}

function isUserRejection(err: any): boolean {
  const code = err?.code ?? err?.cause?.code;
  const msg = String(err?.shortMessage || err?.message || "").toLowerCase();
  return (
    code === 4001 ||
    msg.includes("user rejected") ||
    msg.includes("user denied") ||
    msg.includes("rejected the request") ||
    msg.includes("cancelled") ||
    msg.includes("canceled")
  );
}

function isPaymasterError(err: any): boolean {
  const msg = String(err?.shortMessage || err?.message || "").toLowerCase();
  return (
    msg.includes("paymaster") ||
    msg.includes("sponsor") ||
    msg.includes("pm_") ||
    msg.includes("allowlist")
  );
}

/**
 * Executes 1 or more on-chain calls as a single atomic EIP-5792 UserOperation (with optional
 * ERC-7677 gasless paymaster sponsorship) when the connected wallet supports it.
 *
 * Returns `{ usedBatch: true, ... }` when executed via EIP-5792, or `{ usedBatch: false }`
 * if the connected wallet does not support EIP-5792 (caller then runs standard EOA path).
 */
export async function tryExecuteSmartWalletBatch(params: {
  account: Address;
  calls: BatchCall[];
  walletCaps: SmartWalletCapabilities;
}): Promise<BatchExecutionResult> {
  const { account, calls, walletCaps } = params;
  if (calls.length === 0) {
    return { usedBatch: false, gaslessSponsored: false };
  }
  if (!walletCaps.supportsBatching && !walletCaps.supportsPaymaster) {
    return { usedBatch: false, gaslessSponsored: false };
  }

  const formattedCalls = calls.map((c) => ({
    to: c.to,
    ...(c.data ? { data: c.data } : {}),
    ...(c.value !== undefined && c.value > 0n ? { value: c.value } : {})
  }));

  const submit = async (withPaymaster: boolean) => {
    const usePm = withPaymaster && walletCaps.gaslessActive && Boolean(walletCaps.paymasterUrl);
    const res = await sendCalls(wagmiConfig, {
      account,
      chainId: base.id,
      calls: formattedCalls,
      ...(usePm && walletCaps.paymasterUrl
        ? {
            capabilities: {
              paymasterService: {
                url: walletCaps.paymasterUrl
              }
            }
          }
        : {})
    });

    const bundleId = typeof res === "string" ? res : res?.id;
    if (!bundleId) {
      throw new Error("Smart Wallet did not return a call bundle ID");
    }

    const status = await waitForCallsStatus(wagmiConfig, {
      id: bundleId,
      timeout: 120_000
    });

    const receipts = status.receipts ?? [];
    const revertedReceipt = receipts.find((r) => r.status === "reverted");
    if (status.status === "failure" || revertedReceipt) {
      throw new Error("Batched Smart Wallet transaction reverted on-chain");
    }
    const lastReceipt = receipts[receipts.length - 1];
    return {
      usedBatch: true,
      gaslessSponsored: usePm,
      transactionHash: lastReceipt?.transactionHash as Hex | undefined,
      blockNumber: lastReceipt?.blockNumber
    };
  };

  try {
    return await submit(true);
  } catch (err: any) {
    if (isUserRejection(err)) {
      throw err;
    }
    // If paymaster sponsorship failed (e.g. policy cap / unavailable), retry unsponsored batch once
    if (walletCaps.gaslessActive && isPaymasterError(err)) {
      return await submit(false);
    }
    throw err;
  }
}
