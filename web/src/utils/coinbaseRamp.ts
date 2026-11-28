// Zero-custody Coinbase CDP Onramp & Offramp frontend helpers for ZLP (zlp.fi).
// Handles all 12 production quirks: static Arweave/IPFS detection, unguessable partnerUserRef,
// synchronous popup opening (never iframe), query-string redirectUrl (never #hash),
// presetCryptoAmount-only Offramp URLs, and clean 404/503 graceful degradation.

export type RampAsset = "USDC" | "ETH";

export interface OfframpTransaction {
  transaction_id: string;
  status: string;
  to_address: string;
  from_address: string;
  sell_amount: {
    value: string;
    currency: string;
  };
  sell_network: string;
  tx_hash: string;
  created_at: string;
  updated_at: string;
}

export interface CdpSessionResult {
  ok: boolean;
  configured: boolean;
  token?: string;
  error?: string;
}

export interface OfframpStatusResult {
  ok: boolean;
  configured: boolean;
  transactions: OfframpTransaction[];
  error?: string;
}

const PARTNER_REF_RE = /^zlp_[a-f0-9]{24}$/;
const PARTNER_REF_STORAGE_PREFIX = "zlp_cdp_partner_ref_v1_";
const OFFRAMP_TTL_MS = 30 * 60 * 1000; // Coinbase 30-minute exact-match deposit window
export const OFFRAMP_MIN_SAFE_REMAINING_MS = 2 * 60 * 1000; // Block send if < 2 min remain

export function isStaticPermawebHost(): boolean {
  if (typeof window === "undefined") return false;
  const { protocol, hostname } = window.location;
  if (protocol === "file:") return true;
  const h = hostname.toLowerCase();
  return (
    h === "arweave.net" ||
    h.endsWith(".arweave.net") ||
    h === "gateway.irys.xyz" ||
    h.endsWith(".irys.xyz") ||
    h === "ipfs.io" ||
    h.includes(".ipfs.") ||
    h.endsWith(".eth.limo") ||
    h.endsWith(".eth.link")
  );
}

export function isCoinbaseRampOriginSupported(): boolean {
  return !isStaticPermawebHost();
}

export function getCanonicalRedirectOrigin(): string {
  if (typeof window === "undefined") return "https://zlp.fi";
  const { origin, hostname } = window.location;
  if (hostname === "zlp.fi" || hostname === "www.zlp.fi") return "https://zlp.fi";
  if (
    hostname.endsWith(".zlp-fi.pages.dev") ||
    hostname === "zlp-fi.pages.dev" ||
    hostname === "localhost" ||
    hostname === "127.0.0.1"
  ) {
    return origin;
  }
  return "https://zlp.fi";
}

/**
 * Quirk #8: Generate an unguessable per-wallet partnerUserRef (`zlp_` + 24 random hex chars = 28 chars,
 * well below Coinbase's 50-char cap) stored in localStorage so nobody can snoop orders via raw 0x address.
 */
export function getOrCreatePartnerUserRef(walletAddress: string): string {
  const key = `${PARTNER_REF_STORAGE_PREFIX}${walletAddress.toLowerCase()}`;
  if (typeof window !== "undefined") {
    try {
      const existing = window.localStorage.getItem(key);
      if (existing && PARTNER_REF_RE.test(existing)) return existing;
    } catch {
      // ignore storage access errors
    }
  }
  const bytes = new Uint8Array(12);
  crypto.getRandomValues(bytes);
  let hex = "";
  for (let i = 0; i < bytes.length; i++) {
    hex += bytes[i].toString(16).padStart(2, "0");
  }
  const ref = `zlp_${hex}`;
  if (typeof window !== "undefined") {
    try {
      window.localStorage.setItem(key, ref);
    } catch {
      // ignore storage quota errors
    }
  }
  return ref;
}

export function isValidPartnerUserRef(ref: string | null | undefined): ref is string {
  return typeof ref === "string" && PARTNER_REF_RE.test(ref);
}

/**
 * Quirk #11: Read `?offramp_return=1&ref=<partnerUserRef>` from query string (NEVER `#hash`,
 * which bank/Coinbase auth redirects frequently strip).
 */
export function readOfframpReturnParams(): { isReturn: boolean; ref: string | null } {
  if (typeof window === "undefined") return { isReturn: false, ref: null };
  const params = new URLSearchParams(window.location.search);
  const isReturn = params.get("offramp_return") === "1";
  const rawRef = params.get("ref");
  return {
    isReturn,
    ref: isValidPartnerUserRef(rawRef) ? rawRef : null
  };
}

export function clearOfframpReturnParams(): void {
  if (typeof window === "undefined") return;
  const url = new URL(window.location.href);
  if (!url.searchParams.has("offramp_return") && !url.searchParams.has("ref")) return;
  url.searchParams.delete("offramp_return");
  url.searchParams.delete("ref");
  const nextSearch = url.searchParams.toString();
  const nextUrl = `${url.pathname}${nextSearch ? `?${nextSearch}` : ""}${url.hash || "#loans"}`;
  window.history.replaceState(null, "", nextUrl);
}

/**
 * Quirk #5: Open popup synchronously inside onClick BEFORE any await so Chrome/Safari popup blockers
 * allow it. Returns null on strict mobile browsers so caller can cleanly fall back to same-tab redirect.
 */
export function openCoinbasePopupSync(label = "Connecting securely to Coinbase…"): Window | null {
  if (typeof window === "undefined") return null;
  const w = 480;
  const h = 740;
  const left = Math.max(0, Math.round(window.screenX + (window.outerWidth - w) / 2));
  const top = Math.max(0, Math.round(window.screenY + (window.outerHeight - h) / 2));
  const pop = window.open(
    "about:blank",
    "zlp_coinbase_ramp",
    `popup=yes,width=${w},height=${h},left=${left},top=${top},resizable=yes,scrollbars=yes`
  );
  if (!pop) return null;

  try {
    pop.document.open();
    pop.document.write(`<!doctype html>
<html>
  <head>
    <meta charset="utf-8" />
    <title>ZLP · Coinbase</title>
    <style>
      body {
        margin: 0;
        min-height: 100vh;
        display: flex;
        align-items: center;
        justify-content: center;
        background: #060911;
        color: #e2e8f0;
        font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
      }
      .box {
        text-align: center;
        padding: 32px 24px;
        border-radius: 20px;
        border: 1px solid rgba(148,163,184,0.16);
        background: rgba(15,23,42,0.92);
        max-width: 320px;
      }
      .spin {
        width: 34px;
        height: 34px;
        margin: 0 auto 16px;
        border: 3px solid rgba(59,130,246,0.25);
        border-top-color: #3b82f6;
        border-radius: 50%;
        animation: s 0.8s linear infinite;
      }
      @keyframes s { to { transform: rotate(360deg); } }
      h1 { font-size: 15px; margin: 0 0 8px; color: #f8fafc; }
      p { font-size: 12px; margin: 0; color: #94a3b8; line-height: 1.5; }
    </style>
  </head>
  <body>
    <div class="box">
      <div class="spin"></div>
      <h1>${label.replace(/</g, "&lt;")}</h1>
      <p>Creating a single-use Base session token. This window will redirect automatically.</p>
    </div>
  </body>
</html>`);
    pop.document.close();
  } catch {
    // ignore cross-origin write restrictions if already navigated
  }
  return pop;
}

export function buildOnrampUrl(params: {
  sessionToken: string;
  asset: RampAsset;
  presetFiatAmount?: number;
}): string {
  const qs = new URLSearchParams({
    sessionToken: params.sessionToken,
    defaultAsset: params.asset,
    defaultNetwork: "base",
    fiatCurrency: "USD"
  });
  if (params.presetFiatAmount && Number.isFinite(params.presetFiatAmount) && params.presetFiatAmount > 0) {
    qs.set("presetFiatAmount", String(Math.round(params.presetFiatAmount)));
  }
  return `https://pay.coinbase.com/buy/select-asset?${qs.toString()}`;
}

/**
 * Quirk #7 & #11: Offramp URL passes `presetCryptoAmount` ONLY (NEVER paired with `presetFiatAmount`)
 * and uses query string `redirectUrl=https://zlp.fi/?offramp_return=1&ref=<ref>` (NEVER `#hash`).
 */
export function buildOfframpUrl(params: {
  sessionToken: string;
  partnerUserRef: string;
  asset: RampAsset;
  presetCryptoAmount?: string;
}): string {
  const redirectOrigin = getCanonicalRedirectOrigin();
  const redirectUrl = `${redirectOrigin}/?offramp_return=1&ref=${params.partnerUserRef}`;
  const qs = new URLSearchParams({
    sessionToken: params.sessionToken,
    partnerUserRef: params.partnerUserRef,
    redirectUrl,
    defaultAsset: params.asset,
    defaultNetwork: "base",
    fiatCurrency: "USD"
  });
  const cleanedCrypto = params.presetCryptoAmount?.trim();
  if (cleanedCrypto && Number(cleanedCrypto) > 0) {
    qs.set("presetCryptoAmount", cleanedCrypto);
  }
  return `https://pay.coinbase.com/v3/sell/input?${qs.toString()}`;
}

export async function requestCdpSessionToken(address: string): Promise<CdpSessionResult> {
  if (!isCoinbaseRampOriginSupported()) {
    return {
      ok: false,
      configured: false,
      error: "Static Arweave/IPFS gateway cannot execute serverless Coinbase sessions. Open https://zlp.fi or use Direct Send."
    };
  }
  try {
    const res = await fetch("/api/cdp/session", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ address })
    });
    const contentType = res.headers.get("content-type") ?? "";
    if (!contentType.includes("application/json")) {
      return {
        ok: false,
        configured: false,
        error: "Coinbase CDP API route is unavailable on this static host. Open https://zlp.fi or use Direct Send."
      };
    }
    const data = (await res.json()) as {
      token?: string;
      configured?: boolean;
      error?: string;
    };
    if (res.status === 404 || res.status === 503 || data.configured === false) {
      return {
        ok: false,
        configured: false,
        error: data.error || "Coinbase CDP keys are not configured yet on Cloudflare Pages."
      };
    }
    if (!res.ok || !data.token) {
      return {
        ok: false,
        configured: true,
        error: data.error || `Session token request failed (${res.status}).`
      };
    }
    return { ok: true, configured: true, token: data.token };
  } catch {
    return {
      ok: false,
      configured: false,
      error: "Unable to reach /api/cdp/session. Use https://zlp.fi or the Direct Send tab."
    };
  }
}

export async function fetchOfframpStatus(ref: string): Promise<OfframpStatusResult> {
  if (!isCoinbaseRampOriginSupported() || !isValidPartnerUserRef(ref)) {
    return { ok: false, configured: false, transactions: [] };
  }
  try {
    const res = await fetch(`/api/cdp/offramp-status?ref=${encodeURIComponent(ref)}`, {
      method: "GET",
      headers: { Accept: "application/json" }
    });
    const contentType = res.headers.get("content-type") ?? "";
    if (!contentType.includes("application/json")) {
      return { ok: false, configured: false, transactions: [] };
    }
    const data = (await res.json()) as {
      configured?: boolean;
      transactions?: OfframpTransaction[];
      error?: string;
    };
    if (res.status === 404 || res.status === 503 || data.configured === false) {
      return { ok: false, configured: false, transactions: [], error: data.error };
    }
    if (!res.ok) {
      return {
        ok: false,
        configured: true,
        transactions: [],
        error: data.error || `Status check failed (${res.status})`
      };
    }
    return {
      ok: true,
      configured: true,
      transactions: Array.isArray(data.transactions) ? data.transactions : []
    };
  } catch {
    return { ok: false, configured: false, transactions: [] };
  }
}

export function getOfframpRemainingMs(createdAtIso: string, nowMs = Date.now()): number {
  const parsed = Date.parse(createdAtIso);
  if (!Number.isFinite(parsed)) return OFFRAMP_TTL_MS;
  return Math.max(0, parsed + OFFRAMP_TTL_MS - nowMs);
}

export function formatCountdownMmSs(ms: number): string {
  const totalSec = Math.max(0, Math.floor(ms / 1000));
  const m = Math.floor(totalSec / 60);
  const s = totalSec % 60;
  return `${String(m).padStart(2, "0")}:${String(s).padStart(2, "0")}`;
}
