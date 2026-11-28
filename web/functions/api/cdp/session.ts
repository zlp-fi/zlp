import type { CdpEnv, PagesFunction } from "./_types";
import {
  isLocalRequest,
  jsonResponse,
  resolveAllowedOrigin,
  signCdpJwt
} from "./_jwt";

const EVM_ADDRESS_RE = /^0x[a-fA-F0-9]{40}$/;
const CDP_TOKEN_PATH = "/onramp/v1/token";
const CDP_TOKEN_URL = `https://api.developer.coinbase.com${CDP_TOKEN_PATH}`;

export const onRequestOptions: PagesFunction<CdpEnv> = async ({ request }) => {
  const corsOrigin = resolveAllowedOrigin(request);
  if (!corsOrigin) {
    return jsonResponse({ error: "Origin not allowed" }, 403, null);
  }
  return new Response(null, {
    status: 204,
    headers: {
      "Access-Control-Allow-Origin": corsOrigin,
      "Access-Control-Allow-Methods": "POST, OPTIONS",
      "Access-Control-Allow-Headers": "Content-Type",
      "Access-Control-Max-Age": "600",
      Vary: "Origin"
    }
  });
};

export const onRequestPost: PagesFunction<CdpEnv> = async ({ request, env }) => {
  const corsOrigin = resolveAllowedOrigin(request);
  if (!corsOrigin) {
    return jsonResponse({ error: "Origin not allowed" }, 403, null);
  }

  const keyId = env.CDP_API_KEY_ID?.trim();
  const keySecret = env.CDP_API_KEY_SECRET?.trim();
  if (!keyId || !keySecret) {
    return jsonResponse(
      { configured: false, error: "Coinbase CDP fiat rails are not configured yet." },
      503,
      corsOrigin
    );
  }

  let body: { address?: unknown };
  try {
    body = (await request.json()) as { address?: unknown };
  } catch {
    return jsonResponse({ error: "Invalid JSON body" }, 400, corsOrigin);
  }

  const address = typeof body.address === "string" ? body.address.trim() : "";
  if (!EVM_ADDRESS_RE.test(address)) {
    return jsonResponse({ error: "Valid Base EVM wallet address required" }, 400, corsOrigin);
  }

  // Quirk #4: Always read real client IP from Cloudflare header; never trust body IP or log PII.
  const cfIp = request.headers.get("CF-Connecting-IP")?.trim();
  const clientIp = cfIp || (isLocalRequest(request) ? "192.0.2.1" : "");
  if (!clientIp) {
    return jsonResponse({ error: "Missing client IP header" }, 400, corsOrigin);
  }

  try {
    const jwt = await signCdpJwt({
      keyId,
      keySecret,
      method: "POST",
      pathWithoutQuery: CDP_TOKEN_PATH
    });

    // Hardcode Base network + USDC/ETH server-side so this endpoint cannot be abused as an open proxy
    const cdpRes = await fetch(CDP_TOKEN_URL, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${jwt}`,
        "Content-Type": "application/json",
        Accept: "application/json"
      },
      body: JSON.stringify({
        addresses: [
          {
            address,
            blockchains: ["base"]
          }
        ],
        assets: ["USDC", "ETH"],
        clientIp
      })
    });

    if (!cdpRes.ok) {
      return jsonResponse(
        { configured: true, error: `Coinbase session request failed (${cdpRes.status})` },
        cdpRes.status === 429 ? 429 : 502,
        corsOrigin
      );
    }

    const data = (await cdpRes.json()) as { token?: string; channel_id?: string };
    if (!data.token) {
      return jsonResponse(
        { configured: true, error: "Coinbase returned an empty session token" },
        502,
        corsOrigin
      );
    }

    return jsonResponse({ configured: true, token: data.token }, 200, corsOrigin);
  } catch {
    return jsonResponse(
      { configured: true, error: "Failed to initialize Coinbase session" },
      502,
      corsOrigin
    );
  }
};
