// Zero-dependency native WebCrypto (crypto.subtle) Coinbase CDP JWT signer
// Runs cleanly in Cloudflare Workers / Pages Functions (`workerd`) AND Node 20+.
// Supports BOTH Ed25519 (64-byte CDP Base64 secret -> 32-byte seed + PKCS#8 DER prefix)
// and ES256 (PKCS#8 or SEC1 EC PEM private key).

const ED25519_PKCS8_PREFIX = new Uint8Array([
  0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06,
  0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20
]);

// PKCS#8 header for P-256 (id-ecPublicKey 1.2.840.10045.2.1 + prime256v1 1.2.840.10045.3.1.7)
const P256_ALG_ID = new Uint8Array([
  0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
  0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07
]);

const PRODUCTION_ORIGINS = new Set(["https://zlp.fi", "https://www.zlp.fi"]);
const PAGES_PREVIEW_RE = /^https:\/\/([a-z0-9-]+\.)?zlp-fi\.pages\.dev$/i;
const LOCALHOST_RE = /^http:\/\/(localhost|127\.0\.0\.1)(:\d+)?$/i;

export function isLocalRequest(request: Request): boolean {
  try {
    const url = new URL(request.url);
    return url.hostname === "localhost" || url.hostname === "127.0.0.1";
  } catch {
    return false;
  }
}

export function isAllowedOrigin(origin: string | null, localDev: boolean): boolean {
  if (!origin) return false;
  if (PRODUCTION_ORIGINS.has(origin)) return true;
  if (PAGES_PREVIEW_RE.test(origin)) return true;
  if (localDev && LOCALHOST_RE.test(origin)) return true;
  return false;
}

/**
 * Validates Origin (or same-origin Referer / Sec-Fetch-Site for browser GET requests)
 * and returns the allowed CORS origin echo, or `null` if rejected.
 */
export function resolveAllowedOrigin(request: Request): string | null {
  const localDev = isLocalRequest(request);
  const origin = request.headers.get("Origin");
  if (origin) {
    return isAllowedOrigin(origin, localDev) ? origin : null;
  }

  // Same-origin GET requests often omit Origin; validate Referer or Sec-Fetch-Site
  const referer = request.headers.get("Referer");
  if (referer) {
    try {
      const refOrigin = new URL(referer).origin;
      if (isAllowedOrigin(refOrigin, localDev)) return refOrigin;
    } catch {
      return null;
    }
  }

  if (request.headers.get("Sec-Fetch-Site") === "same-origin") {
    try {
      const selfOrigin = new URL(request.url).origin;
      if (isAllowedOrigin(selfOrigin, localDev)) return selfOrigin;
    } catch {
      return null;
    }
  }
  return null;
}

export function jsonResponse(
  body: unknown,
  status: number,
  corsOrigin: string | null
): Response {
  const headers: Record<string, string> = {
    "Content-Type": "application/json; charset=utf-8",
    "Cache-Control": "no-store, no-cache, must-revalidate",
    "X-Content-Type-Options": "nosniff",
    Vary: "Origin"
  };
  if (corsOrigin) {
    headers["Access-Control-Allow-Origin"] = corsOrigin;
    headers["Access-Control-Allow-Methods"] = "GET, POST, OPTIONS";
    headers["Access-Control-Allow-Headers"] = "Content-Type";
  }
  return new Response(JSON.stringify(body), { status, headers });
}

function bytesToBase64Url(bytes: Uint8Array): string {
  let binary = "";
  for (let i = 0; i < bytes.length; i++) {
    binary += String.fromCharCode(bytes[i]);
  }
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
}

function jsonToBase64Url(obj: Record<string, unknown>): string {
  return bytesToBase64Url(new TextEncoder().encode(JSON.stringify(obj)));
}

function base64ToBytes(b64: string): Uint8Array {
  const clean = b64.replace(/\s+/g, "").replace(/-/g, "+").replace(/_/g, "/");
  const pad = clean.length % 4 === 0 ? "" : "=".repeat(4 - (clean.length % 4));
  const binary = atob(clean + pad);
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    out[i] = binary.charCodeAt(i);
  }
  return out;
}

function randomHexNonce(byteLen = 16): string {
  const bytes = new Uint8Array(byteLen);
  crypto.getRandomValues(bytes);
  let hex = "";
  for (let i = 0; i < bytes.length; i++) {
    hex += bytes[i].toString(16).padStart(2, "0");
  }
  return hex;
}

function encodeDerLength(len: number): Uint8Array {
  if (len < 0x80) return new Uint8Array([len]);
  if (len < 0x100) return new Uint8Array([0x81, len]);
  return new Uint8Array([0x82, (len >> 8) & 0xff, len & 0xff]);
}

function concatBytes(...chunks: Uint8Array[]): Uint8Array {
  let total = 0;
  for (const c of chunks) total += c.length;
  const out = new Uint8Array(total);
  let offset = 0;
  for (const c of chunks) {
    out.set(c, offset);
    offset += c.length;
  }
  return out;
}

/**
 * Wraps a SEC1 EC PRIVATE KEY (P-256) DER buffer in a PKCS#8 PrivateKeyInfo envelope
 * so WebCrypto `crypto.subtle.importKey("pkcs8", ...)` imports it cleanly.
 */
function wrapSec1P256ToPkcs8(sec1Der: Uint8Array): Uint8Array {
  const version = new Uint8Array([0x02, 0x01, 0x00]);
  const octetKey = concatBytes(new Uint8Array([0x04]), encodeDerLength(sec1Der.length), sec1Der);
  const inner = concatBytes(version, P256_ALG_ID, octetKey);
  return concatBytes(new Uint8Array([0x30]), encodeDerLength(inner.length), inner);
}

function toArrayBuffer(bytes: Uint8Array): ArrayBuffer {
  const copy = new Uint8Array(bytes.byteLength);
  copy.set(bytes);
  return copy.buffer;
}

export interface SignCdpJwtParams {
  keyId: string;
  keySecret: string;
  method: "GET" | "POST";
  pathWithoutQuery: string;
}

export async function signCdpJwt(params: SignCdpJwtParams): Promise<string> {
  const { keyId, method } = params;
  const normalizedSecret = params.keySecret.replace(/\\n/g, "\n").trim();
  const cleanPath = params.pathWithoutQuery.split("?")[0];
  const now = Math.floor(Date.now() / 1000);

  const isPem = normalizedSecret.includes("-----BEGIN");
  const alg: "EdDSA" | "ES256" = isPem ? "ES256" : "EdDSA";

  const header = {
    alg,
    typ: "JWT",
    kid: keyId,
    nonce: randomHexNonce(16)
  };
  const payload = {
    sub: keyId,
    iss: "cdp",
    nbf: now,
    exp: now + 120,
    uri: `${method.toUpperCase()} api.developer.coinbase.com${cleanPath}`
  };

  const signingInput = `${jsonToBase64Url(header)}.${jsonToBase64Url(payload)}`;
  const signingBytes = toArrayBuffer(new TextEncoder().encode(signingInput));

  let signatureBuffer: ArrayBuffer;
  if (alg === "EdDSA") {
    const raw = base64ToBytes(normalizedSecret);
    // Quirk #3: CDP Ed25519 keys are 64-byte Base64 (32-byte seed + 32-byte pubkey).
    // WebCrypto PKCS#8 import requires ONLY the 32-byte seed with the 16-byte ASN.1 DER header.
    let seed: Uint8Array;
    if (raw.length === 64) {
      seed = raw.slice(0, 32);
    } else if (raw.length === 32) {
      seed = raw;
    } else {
      throw new Error(`Invalid Ed25519 CDP secret length: ${raw.length} bytes (expected 64 or 32)`);
    }
    const pkcs8 = concatBytes(ED25519_PKCS8_PREFIX, seed);
    const key = await crypto.subtle.importKey(
      "pkcs8",
      toArrayBuffer(pkcs8),
      { name: "Ed25519" },
      false,
      ["sign"]
    );
    signatureBuffer = await crypto.subtle.sign("Ed25519", key, signingBytes);
  } else {
    const isSec1 = normalizedSecret.includes("BEGIN EC PRIVATE KEY");
    const pemBody = normalizedSecret
      .replace(/-----BEGIN [A-Z0-9 ]+-----/g, "")
      .replace(/-----END [A-Z0-9 ]+-----/g, "")
      .replace(/\s+/g, "");
    const rawDer = base64ToBytes(pemBody);
    const pkcs8 = isSec1 ? wrapSec1P256ToPkcs8(rawDer) : rawDer;
    const key = await crypto.subtle.importKey(
      "pkcs8",
      toArrayBuffer(pkcs8),
      { name: "ECDSA", namedCurve: "P-256" },
      false,
      ["sign"]
    );
    signatureBuffer = await crypto.subtle.sign(
      { name: "ECDSA", hash: "SHA-256" },
      key,
      signingBytes
    );
  }

  const sigB64Url = bytesToBase64Url(new Uint8Array(signatureBuffer));
  return `${signingInput}.${sigB64Url}`;
}
