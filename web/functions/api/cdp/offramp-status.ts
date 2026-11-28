import type { CdpEnv, PagesFunction } from "./_types";
import { jsonResponse, resolveAllowedOrigin, signCdpJwt } from "./_jwt";

const PARTNER_REF_RE = /^zlp_[a-f0-9]{24}$/;

interface RawCdpSellTx {
  transaction_id?: string;
  status?: string;
  to_address?: string;
  from_address?: string;
  sell_amount?: { value?: string; currency?: string };
  sell_network?: string;
  tx_hash?: string;
  created_at?: string;
  updated_at?: string;
}

export const onRequestOptions: PagesFunction<CdpEnv> = async ({ request }) => {
  const corsOrigin = resolveAllowedOrigin(request);
  if (!corsOrigin) {
    return jsonResponse({ error: "Origin not allowed" }, 403, null);
  }
  return new Response(null, {
    status: 204,
    headers: {
      "Access-Control-Allow-Origin": corsOrigin,
      "Access-Control-Allow-Methods": "GET, OPTIONS",
      "Access-Control-Allow-Headers": "Content-Type",
      "Access-Control-Max-Age": "600",
      Vary: "Origin"
    }
  });
};

export const onRequestGet: PagesFunction<CdpEnv> = async ({ request, env }) => {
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

  const url = new URL(request.url);
  const ref = (url.searchParams.get("ref") ?? "").trim();
  if (!PARTNER_REF_RE.test(ref)) {
    return jsonResponse({ error: "Invalid partner reference" }, 400, corsOrigin);
  }

  // Quirk #3: JWT `uri` MUST NOT include query parameters (`?page_size=5`)!
  const cdpPath = `/onramp/v1/sell/user/${ref}/transactions`;
  const cdpUrl = `https://api.developer.coinbase.com${cdpPath}?page_size=5`;

  try {
    const jwt = await signCdpJwt({
      keyId,
      keySecret,
      method: "GET",
      pathWithoutQuery: cdpPath
    });

    const cdpRes = await fetch(cdpUrl, {
      method: "GET",
      headers: {
        Authorization: `Bearer ${jwt}`,
        Accept: "application/json"
      }
    });

    if (cdpRes.status === 404) {
      return jsonResponse({ configured: true, transactions: [] }, 200, corsOrigin);
    }

    if (!cdpRes.ok) {
      return jsonResponse(
        { configured: true, error: `Coinbase status check failed (${cdpRes.status})` },
        cdpRes.status === 429 ? 429 : 502,
        corsOrigin
      );
    }

    const data = (await cdpRes.json()) as { transactions?: RawCdpSellTx[] };
    const rawList = Array.isArray(data.transactions) ? data.transactions : [];

    // Sanitize response strictly to the fields required for Step-2 verification & settlement polling
    const transactions = rawList.slice(0, 5).map((tx) => ({
      transaction_id: typeof tx.transaction_id === "string" ? tx.transaction_id : "",
      status: typeof tx.status === "string" ? tx.status : "UNKNOWN",
      to_address: typeof tx.to_address === "string" ? tx.to_address : "",
      from_address: typeof tx.from_address === "string" ? tx.from_address : "",
      sell_amount: {
        value: typeof tx.sell_amount?.value === "string" ? tx.sell_amount.value : "0",
        currency: typeof tx.sell_amount?.currency === "string" ? tx.sell_amount.currency : "USDC"
      },
      sell_network: typeof tx.sell_network === "string" ? tx.sell_network : "base",
      tx_hash: typeof tx.tx_hash === "string" ? tx.tx_hash : "",
      created_at: typeof tx.created_at === "string" ? tx.created_at : "",
      updated_at: typeof tx.updated_at === "string" ? tx.updated_at : ""
    }));

    return jsonResponse({ configured: true, transactions }, 200, corsOrigin);
  } catch {
    return jsonResponse(
      { configured: true, error: "Failed to poll Coinbase offramp status" },
      502,
      corsOrigin
    );
  }
};
