import crypto from "node:crypto";
import { KeyManagementServiceClient } from "@google-cloud/kms";
import {
  type Address,
  type Hex,
  type LocalAccount,
  getAddress,
  hexToBytes,
  keccak256,
  recoverAddress,
  serializeTransaction,
  toHex
} from "viem";
import { toAccount } from "viem/accounts";

const SECP256K1_N =
  0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141n;
const SECP256K1_HALF_N = SECP256K1_N >> 1n;

export const ALLOWED_KEEPER_SELECTORS = new Set<string>([
  "0xea1ea75e", // rebalance(address,bytes)
  "0xefa7e85c", // pokeOutOfRange()
  "0x67d7dcb8", // pokeDrift() [v4 80/20 Inventory Drift Cap]
  "0x822ed913", // pokeFees() [v3/v4]
  "0x215974df", // consolidateStaging()
  "0x800feb49", // syncYieldMode()
  "0xf6a3bf4d", // stageYieldModeSwitch()
  "0xf25eb42e", // executeYieldModeSwitch()
  "0x036700a0", // harvestAero(address,bytes)
  "0xaf9ecf3b", // pokeHarvestAuction()
  "0x0b15877b", // rotate(uint8)
  "0x3a280094", // compoundAero()
  "0x4beb16de", // pokeVolatility() [v3/v4]
  "0xef5cfb8c", // claimRewards(address)
  "0xe302b982", // repayFromYield(bytes32,address,uint256) [Self-Repay]
  "0x0a12254f"  // softPreLiquidate(bytes32,address,uint256) [Self-Repay]
]);

export function spkiPemToEthAddress(pem: string): Address {
  const pubKey = crypto.createPublicKey(pem);
  const details = pubKey.asymmetricKeyDetails;
  if (pubKey.asymmetricKeyType !== "ec" || details?.namedCurve !== "secp256k1") {
    throw new Error(
      `Unsupported KMS key curve: ${pubKey.asymmetricKeyType}/${details?.namedCurve ?? "unknown"} (expected ec/secp256k1)`
    );
  }
  const der = pubKey.export({ format: "der", type: "spki" });
  if (der.length < 65) {
    throw new Error(`Unexpected SPKI DER length: ${der.length}`);
  }
  const uncompressed = der.subarray(der.length - 65);
  if (uncompressed[0] !== 0x04) {
    throw new Error("Expected uncompressed secp256k1 public key (0x04 prefix)");
  }
  const xy = uncompressed.subarray(1);
  const hash = keccak256(xy);
  return getAddress(`0x${hash.slice(-40)}`);
}

export function parseDerEcdsaSignature(derSig: Uint8Array): { r: bigint; s: bigint } {
  const buf = Buffer.from(derSig);
  let offset = 0;

  const ensureBytes = (n: number, ctx: string) => {
    if (n <= 0 || offset + n > buf.length) {
      throw new Error(`Invalid DER signature: truncated while reading ${ctx}`);
    }
  };

  ensureBytes(2, "SEQUENCE header");
  if (buf[offset++] !== 0x30) {
    throw new Error("Invalid DER signature: missing SEQUENCE tag");
  }
  let seqLen = buf[offset++];
  if (seqLen & 0x80) {
    const lenBytes = seqLen & 0x7f;
    if (lenBytes === 0 || lenBytes > 4) {
      throw new Error(`Invalid DER signature: invalid length-of-length (${lenBytes})`);
    }
    ensureBytes(lenBytes, "SEQUENCE length");
    seqLen = 0;
    for (let i = 0; i < lenBytes; i++) {
      seqLen = seqLen * 256 + buf[offset++];
    }
  }
  if (offset + seqLen !== buf.length) {
    throw new Error("Invalid DER signature: SEQUENCE length mismatch or trailing bytes");
  }

  ensureBytes(2, "r header");
  if (buf[offset++] !== 0x02) {
    throw new Error("Invalid DER signature: missing INTEGER tag for r");
  }
  const rLen = buf[offset++];
  if (rLen === 0 || rLen > 33) {
    throw new Error(`Invalid DER signature: invalid r length (${rLen})`);
  }
  ensureBytes(rLen, "r bytes");
  const rBytes = buf.subarray(offset, offset + rLen);
  offset += rLen;

  ensureBytes(2, "s header");
  if (buf[offset++] !== 0x02) {
    throw new Error("Invalid DER signature: missing INTEGER tag for s");
  }
  const sLen = buf[offset++];
  if (sLen === 0 || sLen > 33) {
    throw new Error(`Invalid DER signature: invalid s length (${sLen})`);
  }
  ensureBytes(sLen, "s bytes");
  const sBytes = buf.subarray(offset, offset + sLen);
  offset += sLen;

  if (offset !== buf.length) {
    throw new Error("Invalid DER signature: unexpected trailing bytes");
  }

  const r = BigInt(`0x${Buffer.from(rBytes).toString("hex")}`);
  let s = BigInt(`0x${Buffer.from(sBytes).toString("hex")}`);

  // EIP-2 canonical low-s normalization
  if (s > SECP256K1_HALF_N) {
    s = SECP256K1_N - s;
  }
  if (r <= 0n || r >= SECP256K1_N || s <= 0n || s > SECP256K1_HALF_N) {
    throw new Error("Invalid secp256k1 scalar bounds in DER signature");
  }
  return { r, s };
}

export async function resolveSignatureWithRecovery(
  digestHex: Hex,
  derSig: Uint8Array,
  expectedAddress: Address
): Promise<{ r: Hex; s: Hex; yParity: 0 | 1; v: bigint }> {
  const { r, s } = parseDerEcdsaSignature(derSig);
  const rHex = toHex(r, { size: 32 });
  const sHex = toHex(s, { size: 32 });

  for (const yParity of [0, 1] as const) {
    try {
      const recovered = await recoverAddress({
        hash: digestHex,
        signature: { r: rHex, s: sHex, yParity }
      });
      if (recovered.toLowerCase() === expectedAddress.toLowerCase()) {
        return { r: rHex, s: sHex, yParity, v: BigInt(27 + yParity) };
      }
    } catch {
      // Try the alternate parity
    }
  }
  throw new Error(
    `KMS signature recovery mismatch: neither yParity recovered ${expectedAddress}`
  );
}

export interface GcpKmsAccountOptions {
  keyVersionResource: string;
  expectedChainId?: number;
  allowedTargets: ReadonlySet<string>;
  allowedSelectors?: ReadonlySet<string>;
  maxFeeCapWei?: bigint;
  maxGasLimit?: bigint;
  rpcTimeoutMs?: number;
}

export interface GcpKmsAccountHandle {
  account: LocalAccount;
  close: () => Promise<void>;
}

/**
 * Hardware-backed Google Cloud KMS Ethereum signer (zero exportable private keys).
 * Uses Application Default Credentials (GCP VM Service Account IAM — zero API keys on disk).
 * Enforces fail-closed EIP-1559 Base-only, 0-ETH-value, static target + selector + gas policy.
 */
export async function createGcpKmsAccount(
  options: GcpKmsAccountOptions
): Promise<GcpKmsAccountHandle> {
  const {
    keyVersionResource,
    expectedChainId = 8453,
    allowedTargets,
    allowedSelectors = ALLOWED_KEEPER_SELECTORS,
    maxFeeCapWei = 15_000_000_000n, // 15 gwei hard emergency ceiling (allows Fast De-Risk & Soft Pre-Liq in Base spikes)
    maxGasLimit = 16_500_000n, // 16.5M gas ceiling (v3 5-slot rotate estimates ~12.8M, below Base 16.77M cap)
    rpcTimeoutMs = 15_000
  } = options;

  if (!allowedTargets || allowedTargets.size === 0) {
    throw new Error("KMS policy requires a non-empty static allowedTargets allowlist");
  }
  if (!allowedSelectors || allowedSelectors.size === 0) {
    throw new Error("KMS policy requires a non-empty allowedSelectors allowlist");
  }

  const kmsClient = new KeyManagementServiceClient({ fallback: true });

  const [pubResp] = await kmsClient.getPublicKey(
    { name: keyVersionResource },
    { timeout: rpcTimeoutMs }
  );
  if (!pubResp.pem) {
    throw new Error(`GCP KMS returned empty public key PEM for ${keyVersionResource}`);
  }
  if (
    pubResp.algorithm &&
    String(pubResp.algorithm) !== "EC_SIGN_SECP256K1_SHA256"
  ) {
    throw new Error(
      `Unsupported GCP KMS algorithm: ${String(pubResp.algorithm)} (expected EC_SIGN_SECP256K1_SHA256)`
    );
  }
  const address = spkiPemToEthAddress(pubResp.pem);

  const signDigest = async (digestHex: Hex) => {
    const digestBytes = hexToBytes(digestHex);
    if (digestBytes.length !== 32) {
      throw new Error(`Invalid signing digest length: ${digestBytes.length}`);
    }
    const [signResp] = await kmsClient.asymmetricSign(
      {
        name: keyVersionResource,
        digest: { sha256: digestBytes }
      },
      { timeout: rpcTimeoutMs }
    );
    if (!signResp.signature) {
      throw new Error("GCP KMS returned empty signature");
    }
    const sigBytes =
      typeof signResp.signature === "string"
        ? Buffer.from(signResp.signature, "base64")
        : new Uint8Array(signResp.signature);
    return resolveSignatureWithRecovery(digestHex, sigBytes, address);
  };

  const account = toAccount({
    address,
    async signMessage() {
      throw new Error("KMS policy blocked signMessage: off-chain message signing is disabled");
    },
    async signTypedData() {
      throw new Error("KMS policy blocked signTypedData: EIP-712 off-chain signing is disabled");
    },
    async signAuthorization() {
      throw new Error("KMS policy blocked signAuthorization: EIP-7702 delegation is disabled");
    },
    async signTransaction(transaction) {
      // Fail-closed defense-in-depth policy guard: ONLY 0-value Base EIP-1559 maintenance calls
      const txAny = transaction as Record<string, unknown>;
      if (txAny.authorizationList && Array.isArray(txAny.authorizationList) && txAny.authorizationList.length > 0) {
        throw new Error("KMS policy blocked EIP-7702 authorizationList");
      }
      if (transaction.type !== "eip1559") {
        throw new Error(`KMS policy requires type='eip1559' (got '${String(transaction.type)}')`);
      }
      if (transaction.chainId !== expectedChainId) {
        throw new Error(
          `KMS policy blocked wrong/missing chainId: ${String(transaction.chainId)} (expected ${expectedChainId})`
        );
      }
      if ((transaction.value ?? 0n) !== 0n) {
        throw new Error("KMS policy blocked non-zero ETH transfer");
      }
      if (!transaction.to || !allowedTargets.has(transaction.to.toLowerCase())) {
        throw new Error(`KMS policy blocked non-allowlisted target: ${String(transaction.to)}`);
      }
      const dataHex = typeof transaction.data === "string" ? transaction.data.toLowerCase() : "";
      if (dataHex.length < 10 || !allowedSelectors.has(dataHex.slice(0, 10))) {
        throw new Error(`KMS policy blocked non-allowlisted selector: ${dataHex.slice(0, 10) || "empty"}`);
      }
      if (transaction.gas === undefined || transaction.gas <= 0n || transaction.gas > maxGasLimit) {
        throw new Error(
          `KMS policy blocked gas limit: ${String(transaction.gas)} (max ${maxGasLimit})`
        );
      }
      if (
        transaction.maxFeePerGas === undefined ||
        transaction.maxFeePerGas <= 0n ||
        transaction.maxFeePerGas > maxFeeCapWei
      ) {
        throw new Error(
          `KMS policy blocked maxFeePerGas: ${String(transaction.maxFeePerGas)} (cap ${maxFeeCapWei})`
        );
      }

      // Always serialize directly (ignore any external serializer argument)
      const unsignedSerialized = serializeTransaction(transaction);
      const digest = keccak256(unsignedSerialized);
      const { r, s, yParity } = await signDigest(digest);
      return serializeTransaction(transaction, { r, s, yParity });
    }
  });

  return {
    account,
    close: async () => {
      try {
        await kmsClient.close();
      } catch {
        // ignore close errors during shutdown
      }
    }
  };
}
