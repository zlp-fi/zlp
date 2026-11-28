import type { CdpEnv, PagesFunction } from "./_types";
import { jsonResponse, resolveAllowedOrigin } from "./_jwt";

/**
 * Fail-Closed ERC-7677 Paymaster Proxy for zlp.fi Passkey Smart Wallet (Base Mainnet 8453).
 *
 * Security invariants:
 * - Keeps `CDP_PAYMASTER_URL` strictly server-side (never exposed in client bundle).
 * - Only forwards Base Mainnet (0x2105) ERC-7677 paymaster RPC methods.
 * - Decodes Coinbase Smart Wallet `execute` (0xb61d27f6) and `executeBatch` (0x34fcd5be)
 *   UserOperation callData and rejects any inner call targeting contracts outside the
 *   immutable zlp.fi v4 + Morpho Blue + Base USDC/WETH allowlist.
 * - Zero logging of user addresses, IPs, or signatures.
 */

const ALLOWED_RPC_METHODS = new Set([
  "pm_getPaymasterStubData",
  "pm_getPaymasterData",
  "pm_sponsorUserOperation"
]);

// Canonical immutable Base Mainnet (8453) contracts eligible for gasless sponsorship
const ZLP_USDC_META = "0x7afb6443859db39e42139657b30846089097016b";
const ZLP_ETHBTC_META = "0x36662a82b9eb4217bd5e10e1899822b59df4da75";
const ZLP_SELF_REPAY = "0x3f81dde24c32631af6b494df0681c27a2ef615c6";
const MORPHO_BLUE = "0xbbbbbbbbbb9cc5e90e3b3af64bdaf62c37eeffcb";
const USDC_BASE = "0x833589fcd6edb6e08f4c7c32d4f71b54bda02913";
const WETH_BASE = "0x4200000000000000000000000000000000000006";

const ALLOWED_PROTOCOL_CONTRACTS = new Set([
  ZLP_USDC_META,
  ZLP_ETHBTC_META,
  ZLP_SELF_REPAY,
  MORPHO_BLUE
]);

const ALLOWED_APPROVE_SPENDERS = new Set([
  ZLP_USDC_META,
  ZLP_ETHBTC_META,
  ZLP_SELF_REPAY,
  MORPHO_BLUE
]);

// Function selectors
const SEL_CSW_EXECUTE = "b61d27f6"; // execute(address,uint256,bytes)
const SEL_CSW_EXECUTE_BATCH = "34fcd5be"; // executeBatch((address,uint256,bytes)[])
const SEL_ERC20_APPROVE = "095ea7b3"; // approve(address,uint256)
const SEL_ERC20_TRANSFER = "a9059cbb"; // transfer(address,uint256)
const SEL_WETH_DEPOSIT = "d0e30db0"; // deposit()
const SEL_WETH_WITHDRAW = "2e1a7d4d"; // withdraw(uint256)

// Coinbase Smart Wallet popup executes paymaster RPC from keys.coinbase.com
const SMART_WALLET_ORIGINS = new Set([
  "https://keys.coinbase.com",
  "https://wallet.coinbase.com"
]);

function resolvePaymasterCorsOrigin(request: Request): string | null {
  const origin = request.headers.get("Origin");
  if (origin && SMART_WALLET_ORIGINS.has(origin)) {
    return origin;
  }
  return resolveAllowedOrigin(request);
}

interface DecodedInnerCall {
  target: string;
  value: bigint;
  dataHex: string; // lowercase hex WITHOUT 0x
}

function readWordUint(hexNoPrefix: string, byteOffset: number): number | null {
  const start = byteOffset * 2;
  if (start < 0 || start + 64 > hexNoPrefix.length) return null;
  try {
    const val = BigInt("0x" + hexNoPrefix.slice(start, start + 64));
    if (val > 1_000_000n) return null;
    return Number(val);
  } catch {
    return null;
  }
}

function readWordBigInt(hexNoPrefix: string, byteOffset: number): bigint | null {
  const start = byteOffset * 2;
  if (start < 0 || start + 64 > hexNoPrefix.length) return null;
  try {
    return BigInt("0x" + hexNoPrefix.slice(start, start + 64));
  } catch {
    return null;
  }
}

function readWordAddress(hexNoPrefix: string, byteOffset: number): string | null {
  const start = byteOffset * 2;
  if (start < 0 || start + 64 > hexNoPrefix.length) return null;
  const addrHex = hexNoPrefix.slice(start + 24, start + 64).toLowerCase();
  if (!/^[a-f0-9]{40}$/.test(addrHex)) return null;
  return `0x${addrHex}`;
}

export function decodeSmartWalletCalls(callDataHex: string): DecodedInnerCall[] | null {
  if (typeof callDataHex !== "string" || !callDataHex.startsWith("0x")) return null;
  const raw = callDataHex.slice(2).toLowerCase();
  if (raw.length < 8 || !/^[a-f0-9]+$/.test(raw)) return null;
  const selector = raw.slice(0, 8);
  const body = raw.slice(8); // ABI params start at byte 0 of `body`

  if (selector === SEL_CSW_EXECUTE) {
    const target = readWordAddress(body, 0);
    const value = readWordBigInt(body, 32);
    const dataOffset = readWordUint(body, 64);
    if (!target || value === null || dataOffset === null) return null;
    const dataLen = readWordUint(body, dataOffset);
    if (dataLen === null) return null;
    const dataStart = (dataOffset + 32) * 2;
    const dataEnd = dataStart + dataLen * 2;
    if (dataEnd > body.length) return null;
    return [{ target, value, dataHex: body.slice(dataStart, dataEnd) }];
  }

  if (selector === SEL_CSW_EXECUTE_BATCH) {
    const arrOffset = readWordUint(body, 0);
    if (arrOffset === null) return null;
    const arrLen = readWordUint(body, arrOffset);
    if (arrLen === null || arrLen === 0 || arrLen > 8) return null;

    const offsetsBase = arrOffset + 32;
    const calls: DecodedInnerCall[] = [];
    for (let i = 0; i < arrLen; i++) {
      const elemRelOffset = readWordUint(body, offsetsBase + i * 32);
      if (elemRelOffset === null) return null;
      const elemBase = offsetsBase + elemRelOffset;
      const target = readWordAddress(body, elemBase);
      const value = readWordBigInt(body, elemBase + 32);
      const dataRelOffset = readWordUint(body, elemBase + 64);
      if (!target || value === null || dataRelOffset === null) return null;
      const dataAbsOffset = elemBase + dataRelOffset;
      const dataLen = readWordUint(body, dataAbsOffset);
      if (dataLen === null) return null;
      const dataStart = (dataAbsOffset + 32) * 2;
      const dataEnd = dataStart + dataLen * 2;
      if (dataEnd > body.length) return null;
      calls.push({ target, value, dataHex: body.slice(dataStart, dataEnd) });
    }
    return calls;
  }

  return null;
}

export function isInnerCallAllowed(call: DecodedInnerCall): boolean {
  const target = call.target.toLowerCase();
  const sel = call.dataHex.slice(0, 8);

  // 1. Direct calls to immutable zlp.fi v4 Vaults, SelfRepayController, or Morpho Blue
  if (ALLOWED_PROTOCOL_CONTRACTS.has(target)) {
    if (sel === SEL_ERC20_APPROVE) {
      const spender = readWordAddress(call.dataHex.slice(8), 0);
      return spender !== null && ALLOWED_APPROVE_SPENDERS.has(spender);
    }
    return true;
  }

  // 2. Native Base USDC: strictly approve(allowedProtocol) or transfer(to, amount) for Offramp/Card send
  if (target === USDC_BASE) {
    if (sel === SEL_ERC20_APPROVE) {
      const spender = readWordAddress(call.dataHex.slice(8), 0);
      return spender !== null && ALLOWED_APPROVE_SPENDERS.has(spender);
    }
    if (sel === SEL_ERC20_TRANSFER) {
      return call.dataHex.length === 8 + 128;
    }
    return false;
  }

  // 3. Base WETH9: deposit, withdraw (unwrap for ETH offramp), approve(allowedProtocol), or transfer
  if (target === WETH_BASE) {
    if (sel === SEL_WETH_DEPOSIT || sel === SEL_WETH_WITHDRAW) return true;
    if (sel === SEL_ERC20_APPROVE) {
      const spender = readWordAddress(call.dataHex.slice(8), 0);
      return spender !== null && ALLOWED_APPROVE_SPENDERS.has(spender);
    }
    if (sel === SEL_ERC20_TRANSFER) {
      return call.dataHex.length === 8 + 128;
    }
    return false;
  }

  // 4. Plain native Base ETH transfer (empty calldata) for Offramp/Card ETH cash-out
  if (call.dataHex.length === 0 && call.value > 0n) {
    return true;
  }

  return false;
}

function isBaseMainnetChainId(chainIdRaw: unknown): boolean {
  if (typeof chainIdRaw === "number") return chainIdRaw === 8453;
  if (typeof chainIdRaw !== "string") return false;
  const norm = chainIdRaw.trim().toLowerCase();
  return norm === "0x2105" || norm === "8453";
}

function jsonRpcError(
  id: unknown,
  code: number,
  message: string,
  status: number,
  corsOrigin: string | null
): Response {
  return jsonResponse(
    { jsonrpc: "2.0", id: id ?? null, error: { code, message } },
    status,
    corsOrigin
  );
}

export const onRequestOptions: PagesFunction<CdpEnv> = async ({ request }) => {
  const corsOrigin = resolvePaymasterCorsOrigin(request);
  if (!corsOrigin) {
    return jsonResponse({ error: "Origin not allowed" }, 403, null);
  }
  return new Response(null, {
    status: 204,
    headers: {
      "Access-Control-Allow-Origin": corsOrigin,
      "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
      "Access-Control-Allow-Headers": "Content-Type, Authorization",
      "Access-Control-Max-Age": "600",
      Vary: "Origin"
    }
  });
};

// Lightweight capability probe so the frontend knows whether gasless sponsorship is live
export const onRequestGet: PagesFunction<CdpEnv> = async ({ request, env }) => {
  const corsOrigin = resolvePaymasterCorsOrigin(request);
  if (!corsOrigin) {
    return jsonResponse({ error: "Origin not allowed" }, 403, null);
  }
  const configured = Boolean(env.CDP_PAYMASTER_URL?.trim().startsWith("https://"));
  return jsonResponse({ configured, chainId: 8453 }, 200, corsOrigin);
};

export const onRequestPost: PagesFunction<CdpEnv> = async ({ request, env }) => {
  const corsOrigin = resolvePaymasterCorsOrigin(request);
  if (!corsOrigin) {
    return jsonRpcError(null, -32001, "Origin not allowed", 403, null);
  }

  const paymasterUrl = env.CDP_PAYMASTER_URL?.trim();
  if (!paymasterUrl || !paymasterUrl.startsWith("https://")) {
    return jsonRpcError(
      null,
      -32002,
      "Gasless paymaster is not configured yet on Cloudflare Pages.",
      503,
      corsOrigin
    );
  }

  let rpcBody: { id?: unknown; jsonrpc?: string; method?: string; params?: unknown[] };
  try {
    rpcBody = (await request.json()) as typeof rpcBody;
  } catch {
    return jsonRpcError(null, -32700, "Invalid JSON-RPC payload", 400, corsOrigin);
  }

  const rpcId = rpcBody?.id ?? null;
  const method = typeof rpcBody?.method === "string" ? rpcBody.method : "";
  if (!ALLOWED_RPC_METHODS.has(method)) {
    return jsonRpcError(rpcId, -32601, `Method not allowed: ${method}`, 403, corsOrigin);
  }

  const params = Array.isArray(rpcBody.params) ? rpcBody.params : [];
  const userOp = (params[0] ?? null) as { callData?: unknown } | null;

  // ERC-7677: [userOp, entryPoint, chainId, context]
  if (method === "pm_getPaymasterStubData" || method === "pm_getPaymasterData") {
    if (!isBaseMainnetChainId(params[2])) {
      return jsonRpcError(
        rpcId,
        -32602,
        "Paymaster sponsorship is restricted to Base Mainnet (8453)",
        403,
        corsOrigin
      );
    }
  }

  const callData = typeof userOp?.callData === "string" ? userOp.callData : "";
  const decodedCalls = decodeSmartWalletCalls(callData);
  if (!decodedCalls || decodedCalls.length === 0) {
    return jsonRpcError(
      rpcId,
      -32602,
      "Unsupported smart wallet callData format for sponsorship",
      403,
      corsOrigin
    );
  }

  for (const call of decodedCalls) {
    if (!isInnerCallAllowed(call)) {
      return jsonRpcError(
        rpcId,
        -32602,
        "Target contract or action is not in the zlp.fi sponsorship allowlist",
        403,
        corsOrigin
      );
    }
  }

  try {
    const upstreamRes = await fetch(paymasterUrl, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Accept: "application/json"
      },
      body: JSON.stringify({
        jsonrpc: "2.0",
        id: rpcId,
        method,
        params
      })
    });

    const upstreamText = await upstreamRes.text();
    const headers: Record<string, string> = {
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "no-store, max-age=0",
      Vary: "Origin",
      "Access-Control-Allow-Origin": corsOrigin
    };
    return new Response(upstreamText, { status: upstreamRes.status, headers });
  } catch {
    return jsonRpcError(rpcId, -32603, "Upstream paymaster request failed", 502, corsOrigin);
  }
};
