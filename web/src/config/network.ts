import {
  type Address,
  createPublicClient,
  createWalletClient,
  fallback,
  http,
  zeroAddress
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { base } from "viem/chains";
import { createConfig } from "wagmi";
import { coinbaseWallet, injected } from "wagmi/connectors";
import localDeploy from "./deployments.json";
import localDeployV3 from "./deployments-v3.json";
import localDeployV2 from "./deployments-v2.json";
import localDeployV1 from "./deployments-v1.json";

export type NetworkMode = "local-fork" | "base-mainnet";
export type ProtocolRelease = "v4" | "v3" | "v2" | "v1";

export const WETH_BASE: Address = "0x4200000000000000000000000000000000000006";
export const AERO_BASE: Address = "0x3f5bF3EdAc59d650D8fDf9657a71F2f904A3a4Ee";
export const USDC_BASE: Address = "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913";
export const CBBTC_BASE: Address = "0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf";
export const MORPHO_BLUE_BASE: Address = "0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb";

export const SAMPLE_SLIPSTREAM_POOLS: { label: string; address: Address; note: string }[] = [
  {
    label: "AERO / WETH (CL200)",
    address: "0xc85D5CB72d1aaD6f152A8decAd228AE4A59Ac9B3",
    note: "Tier 1 · High-Yield $AERO Pair"
  },
  {
    label: "AERO / USDC (CL100)",
    address: "0x422dF9aa896e883c9CDcBad309C0785b7364A1cF",
    note: "Tier 1 · $AERO Stable Pair"
  },
  {
    label: "WETH / USDC (CL100)",
    address: "0x2A430bEbD2082d8e05D56d64DEDE8944279bbC24",
    note: "Tier 1 · Custom Width ETH/USDC"
  },
  {
    label: "WETH / cbBTC (CL10)",
    address: "0xbB5507DaaE822ba89C4dA61BbfDf4b49a1666BAc",
    note: "Tier 1 · Tight Correlated BTC/ETH"
  }
];

export const DEV_LOCAL_FORK_ENABLED: boolean = Boolean(import.meta.env.DEV);

export const ANVIL_DEV_ACCOUNT = import.meta.env.DEV
  ? privateKeyToAccount(
      "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
    )
  : null;

const STORAGE_KEYS = {
  mode: "aeroalm_network_mode",
  release: "zlp_protocol_release_v4",
  customRpc: "aeroalm_custom_rpc",
  customFactory: "aeroalm_custom_factory",
  customRouter: "aeroalm_custom_router",
  customLens: "aeroalm_custom_lens",
  customMetaVault: "aeroalm_custom_metavault",
  customEthBtcMetaVault: "freevert_custom_ethbtc_metavault"
};

export interface V4CoreVaultMeta {
  label: string;
  address: Address;
  metaKind: "ethBtc" | "usdc";
  slotIdx: number;
}

export interface ProtocolConnectionSettings {
  mode: NetworkMode;
  release: ProtocolRelease;
  customRpc: string;
  factory: Address;
  router: Address;
  lens: Address;
  metaVault: Address;
  ethBtcMetaVault: Address;
  selfRepayController: Address;
  oracleUsdcMeta: Address;
  oracleEthBtcUsdc: Address;
  oracleEthBtcWeth: Address;
  v4CoreVaults: V4CoreVaultMeta[];
  deployBlock: bigint;
  metaDeployBlock: bigint;
}

export function isLocalBrowserHost(): boolean {
  if (typeof window === "undefined") return false;
  const h = window.location.hostname;
  return h === "127.0.0.1" || h === "localhost";
}

export function isValidCustomRpcUrl(raw: string): boolean {
  const trimmed = raw.trim();
  if (!trimmed) return true;
  try {
    const parsed = new URL(trimmed);
    if (parsed.protocol === "https:") return true;
    if (
      parsed.protocol === "http:" &&
      (parsed.hostname === "127.0.0.1" || parsed.hostname === "localhost")
    ) {
      return true;
    }
    return false;
  } catch {
    return false;
  }
}

function getReleaseManifest(release: ProtocolRelease) {
  if (release === "v1") return localDeployV1;
  if (release === "v2") return localDeployV2;
  if (release === "v3") return localDeployV3;
  return localDeploy;
}

export function hasCustomContractOverrides(settings: ProtocolConnectionSettings): boolean {
  const manifest = getReleaseManifest(settings.release) as {
    factory?: Address;
    router?: Address;
    lens?: Address;
    usdcMetaVault?: Address;
    ethBtcMetaVault?: Address;
  };
  const eq = (a?: string, b?: string) => (a ?? "").toLowerCase() === (b ?? "").toLowerCase();
  return (
    !eq(settings.factory, manifest.factory ?? zeroAddress) ||
    !eq(settings.router, manifest.router ?? zeroAddress) ||
    !eq(settings.lens, manifest.lens ?? zeroAddress) ||
    !eq(settings.metaVault, manifest.usdcMetaVault ?? zeroAddress) ||
    !eq(settings.ethBtcMetaVault, manifest.ethBtcMetaVault ?? zeroAddress)
  );
}

export function loadConnectionSettings(): ProtocolConnectionSettings {
  const configuredDefault =
    (localDeploy as { defaultMode?: NetworkMode }).defaultMode ?? "base-mainnet";
  const savedMode = localStorage.getItem(STORAGE_KEYS.mode) as NetworkMode | null;
  const rawMode: NetworkMode = savedMode ?? configuredDefault;
  // Never allow local-fork mode in production Permaweb builds
  const mode: NetworkMode = !DEV_LOCAL_FORK_ENABLED
    ? "base-mainnet"
    : !isLocalBrowserHost() && !savedMode
    ? "base-mainnet"
    : rawMode;

  const hashLower = typeof window !== "undefined" ? window.location.hash.toLowerCase() : "";
  const hashWantsV1 = hashLower.includes("v1");
  const hashWantsV2 = hashLower.includes("v2");
  const hashWantsV3 = hashLower.includes("v3");
  const hashWantsV4 = hashLower.includes("v4");
  const savedRelease = localStorage.getItem(STORAGE_KEYS.release) as ProtocolRelease | null;
  const release: ProtocolRelease = hashWantsV1
    ? "v1"
    : hashWantsV2
    ? "v2"
    : hashWantsV3
    ? "v3"
    : hashWantsV4
    ? "v4"
    : savedRelease === "v1" || savedRelease === "v2" || savedRelease === "v3"
    ? savedRelease
    : "v4";

  const manifest = getReleaseManifest(release) as {
    factory?: Address;
    router?: Address;
    lens?: Address;
    usdcMetaVault?: Address;
    ethBtcMetaVault?: Address;
    selfRepayController?: Address;
    oracleUsdcMeta?: Address;
    oracleEthBtcUsdc?: Address;
    oracleEthBtcWeth?: Address;
    ethBtcCl1Core?: Address;
    ethBtcCl10Core?: Address;
    ethUsdcCl50Core?: Address;
    ethUsdcCl100Core?: Address;
    btcUsdcCl50Core?: Address;
    btcUsdcCl100Core?: Address;
    deployBlock?: number;
    metaDeployBlock?: number;
  };

  const v4CoreVaults: V4CoreVaultMeta[] =
    release === "v4"
      ? [
          { label: "ZLP ETH/USDC CL50 ±2%", address: manifest.ethUsdcCl50Core || zeroAddress, metaKind: "usdc" as const, slotIdx: 0 },
          { label: "ZLP ETH/USDC CL100 ±2%", address: manifest.ethUsdcCl100Core || zeroAddress, metaKind: "usdc" as const, slotIdx: 1 },
          { label: "ZLP BTC/USDC CL50 ±2%", address: manifest.btcUsdcCl50Core || zeroAddress, metaKind: "usdc" as const, slotIdx: 2 },
          { label: "ZLP BTC/USDC CL100 ±2%", address: manifest.btcUsdcCl100Core || zeroAddress, metaKind: "usdc" as const, slotIdx: 3 },
          { label: "ZLP ETH/BTC CL1 ±1%", address: manifest.ethBtcCl1Core || zeroAddress, metaKind: "ethBtc" as const, slotIdx: 0 },
          { label: "ZLP ETH/BTC CL10 ±1%", address: manifest.ethBtcCl10Core || zeroAddress, metaKind: "ethBtc" as const, slotIdx: 1 }
        ].filter((c) => c.address !== zeroAddress)
      : [];

  const RETIRED_V20 = new Set([
    "0x74487d18c40c8de4a6829aeb97e7206b4a21d57e",
    "0xe648e75e239bd2d3690e1a1771442298781f009c",
    "0x60fb883cc9df87e59350a7544565c94ad71568c2",
    "0x105d8373480549e6fa08a79e9333cbe3b6848430"
  ]);
  const cleanSaved = (key: string): Address | null => {
    const val = localStorage.getItem(key) as Address | null;
    if (val && RETIRED_V20.has(val.toLowerCase())) {
      localStorage.removeItem(key);
      return null;
    }
    return val;
  };

  const rawCustomRpc = localStorage.getItem(STORAGE_KEYS.customRpc) ?? "";
  const customRpc = isValidCustomRpcUrl(rawCustomRpc) ? rawCustomRpc.trim() : "";
  const savedFactory = cleanSaved(STORAGE_KEYS.customFactory);
  const savedRouter = cleanSaved(STORAGE_KEYS.customRouter);
  const savedLens = cleanSaved(STORAGE_KEYS.customLens);
  const savedMeta = cleanSaved(STORAGE_KEYS.customMetaVault);
  const savedEthBtcMeta = cleanSaved(STORAGE_KEYS.customEthBtcMetaVault);

  return {
    mode,
    release,
    customRpc,
    factory: savedFactory || manifest.factory || zeroAddress,
    router: savedRouter || manifest.router || zeroAddress,
    lens: savedLens || manifest.lens || zeroAddress,
    metaVault: savedMeta || manifest.usdcMetaVault || zeroAddress,
    ethBtcMetaVault: savedEthBtcMeta || manifest.ethBtcMetaVault || zeroAddress,
    selfRepayController: manifest.selfRepayController || zeroAddress,
    oracleUsdcMeta: manifest.oracleUsdcMeta || zeroAddress,
    oracleEthBtcUsdc: manifest.oracleEthBtcUsdc || zeroAddress,
    oracleEthBtcWeth: manifest.oracleEthBtcWeth || zeroAddress,
    v4CoreVaults,
    deployBlock: BigInt(manifest.deployBlock ?? 63020811),
    metaDeployBlock: BigInt(manifest.metaDeployBlock ?? manifest.deployBlock ?? 63020811)
  };
}

export function switchProtocolRelease(release: ProtocolRelease): ProtocolConnectionSettings {
  localStorage.setItem(STORAGE_KEYS.release, release);
  // Clear custom contract overrides when toggling official v3 <-> v2 <-> v1 releases
  localStorage.removeItem(STORAGE_KEYS.customFactory);
  localStorage.removeItem(STORAGE_KEYS.customRouter);
  localStorage.removeItem(STORAGE_KEYS.customLens);
  localStorage.removeItem(STORAGE_KEYS.customMetaVault);
  localStorage.removeItem(STORAGE_KEYS.customEthBtcMetaVault);
  return loadConnectionSettings();
}

export function saveConnectionSettings(next: Partial<ProtocolConnectionSettings>) {
  if (next.mode !== undefined) {
    localStorage.setItem(
      STORAGE_KEYS.mode,
      DEV_LOCAL_FORK_ENABLED ? next.mode : "base-mainnet"
    );
  }
  if (next.release !== undefined) localStorage.setItem(STORAGE_KEYS.release, next.release);
  if (next.customRpc !== undefined) {
    const cleaned = next.customRpc.trim();
    if (isValidCustomRpcUrl(cleaned)) {
      localStorage.setItem(STORAGE_KEYS.customRpc, cleaned);
    }
  }
  if (next.factory !== undefined) localStorage.setItem(STORAGE_KEYS.customFactory, next.factory);
  if (next.router !== undefined) localStorage.setItem(STORAGE_KEYS.customRouter, next.router);
  if (next.lens !== undefined) localStorage.setItem(STORAGE_KEYS.customLens, next.lens);
  if (next.metaVault !== undefined) localStorage.setItem(STORAGE_KEYS.customMetaVault, next.metaVault);
  if (next.ethBtcMetaVault !== undefined) {
    localStorage.setItem(STORAGE_KEYS.customEthBtcMetaVault, next.ethBtcMetaVault);
  }
}

export function resetConnectionSettings() {
  Object.values(STORAGE_KEYS).forEach((k) => localStorage.removeItem(k));
}

export const PROTOCOL_DEPLOY_BLOCK: bigint = BigInt(
  (localDeploy as { deployBlock?: number }).deployBlock ?? 57760000
);

export function getRpcUrls(settings: ProtocolConnectionSettings): string[] {
  const urls: string[] = [];
  if (settings.customRpc && isValidCustomRpcUrl(settings.customRpc)) {
    urls.push(settings.customRpc);
  }
  if (DEV_LOCAL_FORK_ENABLED && settings.mode === "local-fork") {
    urls.push("http://127.0.0.1:8545");
  } else {
    urls.push(
      "https://base-rpc.publicnode.com",
      "https://mainnet.base.org",
      "https://1rpc.io/base"
    );
  }
  return urls;
}

export function buildPublicClient(settings: ProtocolConnectionSettings) {
  const urls = getRpcUrls(settings);
  return createPublicClient({
    chain: base,
    transport: fallback(
      urls.map((u) => http(u, { timeout: 10_000 })),
      { rank: false }
    )
  });
}

export function buildLogsPublicClient(settings: ProtocolConnectionSettings) {
  const urls: string[] = [];
  if (settings.customRpc && isValidCustomRpcUrl(settings.customRpc)) {
    urls.push(settings.customRpc);
  }
  if (DEV_LOCAL_FORK_ENABLED && settings.mode === "local-fork") {
    urls.push("http://127.0.0.1:8545");
  } else {
    // Prioritize archive/log-friendly Base endpoints (`mainnet.base.org` rate-limits eth_getLogs)
    urls.push("https://base-rpc.publicnode.com", "https://1rpc.io/base");
  }
  return createPublicClient({
    chain: base,
    transport: fallback(
      urls.map((u) => http(u, { timeout: 12_000 })),
      { rank: false }
    )
  });
}

export function buildLocalDevWalletClient(settings: ProtocolConnectionSettings) {
  if (!import.meta.env.DEV || !ANVIL_DEV_ACCOUNT) {
    throw new Error("Local Anvil dev signer is disabled in production builds");
  }
  const rpcUrl = settings.customRpc || "http://127.0.0.1:8545";
  return createWalletClient({
    account: ANVIL_DEV_ACCOUNT,
    chain: base,
    transport: http(rpcUrl)
  });
}

export const wagmiConfig = createConfig({
  chains: [base],
  multiInjectedProviderDiscovery: true, // Native EIP-6963 browser wallet discovery (zero cloud tracking)
  connectors: [
    // Self-custodial Face ID / Passkey Smart Wallet on Base (zero seed phrase, zero browser extension!)
    coinbaseWallet({
      appName: "zlp.fi — 0% Fee Autonomous LP & Loans",
      appLogoUrl: "https://zlp.fi/apple-touch-icon.png",
      preference: "smartWalletOnly",
      version: "4"
    }),
    injected()
  ],
  transports: {
    [base.id]: fallback(
      DEV_LOCAL_FORK_ENABLED && isLocalBrowserHost()
        ? [
            http("http://127.0.0.1:8545", { timeout: 3_000 }),
            http("https://base-rpc.publicnode.com", { timeout: 8_000 }),
            http("https://mainnet.base.org", { timeout: 8_000 })
          ]
        : [
            http("https://base-rpc.publicnode.com", { timeout: 10_000 }),
            http("https://mainnet.base.org", { timeout: 10_000 })
          ]
    )
  }
});
