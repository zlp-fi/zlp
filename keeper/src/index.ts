import "dotenv/config";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  type Address,
  type Hex,
  type LocalAccount,
  createPublicClient,
  createWalletClient,
  fallback,
  formatEther,
  formatUnits,
  http,
  isAddress,
  parseEther,
  parseGwei,
  zeroAddress
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { base } from "viem/chains";
import {
  AUTO_VAULT_KEEPER_ABI,
  CORE_VAULT_KEEPER_ABI,
  CORE_VAULT_V3_KEEPER_ABI,
  ERC20_BALANCE_ABI,
  ETH_BTC_META_VAULT_V3_KEEPER_ABI,
  USDC_META_VAULT_KEEPER_ABI,
  USDC_META_VAULT_V3_KEEPER_ABI,
  VAULT_LENS_ABI
} from "./abis.js";
import { ALLOWED_KEEPER_SELECTORS, createGcpKmsAccount } from "./kmsSigner.js";
import { CANONICAL_V4_TARGETS, createV4KeeperRunner } from "./v4Engine.js";

const __dirname = path.dirname(fileURLToPath(import.meta.url));

const WETH_BASE = "0x4200000000000000000000000000000000000006" as Address;
const AERO_BASE = "0x3f5bF3EdAc59d650D8fDf9657a71F2f904A3a4Ee" as Address;
const CANONICAL_V2_FACTORY = "0x88bBCF3c56A56a5E247169faE10F9acd2D0F6c07" as Address;
const CANONICAL_V2_LENS = "0xb8Ebb97353e01A3b1b7f31f9aCd2079ef095E4dB" as Address;
const CANONICAL_V2_META = "0x473fac20a5dbab6EB0FA79D676F936709C73d9Ec" as Address;
const MAX_TX_GAS = 16_500_000n; // v3 5-slot rotate() estimates ~12.8M (EIP-150 63/64); safely below Base 16.77M EIP-7825 cap
const RECEIPT_TIMEOUT_MS = 45_000;

// Immutable canonical Base Mainnet Freevert v3 contracts (static KMS allowlist — never mutated from RPC)
const CANONICAL_V3_TARGETS: readonly Address[] = [
  "0xdd767c01Af81e8c7ebB0b54694a0b7828AF65563", // UsdcMetaVault v3 (5-slot)
  "0x772253108aAEF02e40fbC5fB099aE327F2c896dE", // EthBtcMetaVault v3 (4-slot)
  "0x0523711c8d7915943e09c3612985F955B1977EC3", // Core: ETH/USDC CL100
  "0x7428a29aB6a1A1A79083201C6b8BC635c029F965", // Auto: ETH/USDC CL100
  "0x71d814E8e6bF681E3564EdaBF11cEF807ECF1067", // Core: ETH/USDC CL50
  "0x57fB572555b3a03C52072BD3bFb192C46555993a", // Auto: ETH/USDC CL50
  "0x0A7050E76750DC6B9FBC05e9f2679d65BAcAc61D", // Core: BTC/USDC CL100
  "0x59A7eBD0807b05F2534F52CfBf970dd5178014fB", // Auto: BTC/USDC CL100
  "0x466b2Ab8d20a28b6158b7a73AFD626Cb7862963E", // Core: BTC/USDC CL50
  "0xb6DA7fC91D5ac5cf2c2415585A53Ce2183145bB2", // Auto: BTC/USDC CL50
  "0x7E23380FF5528FC27eD0974e1078bd9B57d3dE05", // Core: BTC/USDC CL50 Wide (+/-40%)
  "0xf291c515b6a48ea91A690519D92F31379612E190", // Auto: BTC/USDC CL50 Wide
  "0x65a53Cda6d3c5F5fd1f560BDeA5B71A7cb1EEbF3", // Core: ETH/BTC CL1 Tight
  "0x9B4eF80dB3A83d7F446211687fE21C7d6D563360", // Auto: ETH/BTC CL1 Tight
  "0x11BfDF6b7c075beD6400FecD3F8E5da797AA5749", // Core: ETH/BTC CL10 Tight
  "0xbDb43A8C5FaFF9A508A9E89E9FC66Ad31b0B618B", // Auto: ETH/BTC CL10 Tight
  "0xF8c67D9fb067aAe31628359D3F8d1A65Fe506fCf", // Core: ETH/BTC CL1 Wide (+/-25%)
  "0x801F4a92eDc71ED09f9CdbBad720E5d58BcBFB22", // Auto: ETH/BTC CL1 Wide
  "0xA53e4383ee92b638a11744b3848217f93576Cf8A", // Core: ETH/BTC CL10 Wide (+/-25%)
  "0x0BE646D3f17c50bC45521F4a65B4B85B186782a8"  // Auto: ETH/BTC CL10 Wide
];

// Immutable canonical Base Mainnet v2.2.1 AeroALM contracts (static KMS allowlist — never mutated from RPC)
const CANONICAL_V2_TARGETS: readonly Address[] = [
  "0x473fac20a5dbab6EB0FA79D676F936709C73d9Ec", // UsdcMetaVault v2.2.1
  "0xfFa270CCFE5Dcd4BB3497Bb46B5112d7118d801B", // Core: ETH/USDC CL100
  "0x76A57dD51Df0AC583e63206Aff12A7eF5cdc226C", // Auto: ETH/USDC CL100
  "0x79034926ba606aa76b7bA127ab304417520e7D09", // Core: ETH/USDC CL50
  "0x0f512eba767fA2b7B231961723710df223EbDa43", // Auto: ETH/USDC CL50
  "0x025A4b658fDFe7D28cE6ead2A7723fC4Ac03dF7E", // Core: BTC/USDC CL100
  "0xe41a80A958a1AC01B047DE0288C4eB1F107eD6cd", // Auto: BTC/USDC CL100
  "0x50319E28CD686DB482F96D78c7d8B2b723081871", // Core: BTC/USDC CL50
  "0xb1337890c2ed18717DbDd8A1a19dEC871834A09f", // Auto: BTC/USDC CL50
  "0x3bD502638D258f6DC81Fea139BC694D3D61EB41A", // Core: ETH/BTC CL10
  "0x5a50bE0EA69B736d8f94069afD9c22429620e2A8"  // Auto: ETH/BTC CL10
];

const V2_META_CANDIDATE_LABELS = [
  "ETH/USDC CL100",
  "ETH/USDC CL50",
  "BTC/USDC CL100",
  "BTC/USDC CL50",
  "ETH/BTC CL10"
] as const;

const V3_USDC_META_LABELS = [
  "ETH/USDC CL100",
  "ETH/USDC CL50",
  "BTC/USDC CL100",
  "BTC/USDC CL50",
  "BTC/USDC CL50 Wide"
] as const;

const V3_ETHBTC_META_LABELS = [
  "ETH/BTC CL1 Tight",
  "ETH/BTC CL10 Tight",
  "ETH/BTC CL1 Wide",
  "ETH/BTC CL10 Wide"
] as const;

interface LocalDeployConfig {
  protocolVersion?: string;
  chainId: number;
  factory: Address;
  lens: Address;
  router: Address;
  usdcMetaVault?: Address;
  ethBtcMetaVault?: Address;
  ethUsdcCore?: Address;
  ethUsdcAuto?: Address;
  ethUsdcCl50Core?: Address;
  ethUsdcCl50Auto?: Address;
  btcUsdcCore?: Address;
  btcUsdcAuto?: Address;
  btcUsdcCl50Core?: Address;
  btcUsdcCl50Auto?: Address;
  btcUsdcCl50WideCore?: Address;
  btcUsdcCl50WideAuto?: Address;
  ethBtcCore?: Address;
  ethBtcAuto?: Address;
  ethBtcCl1Core?: Address;
  ethBtcCl1Auto?: Address;
  ethBtcCl10Core?: Address;
  ethBtcCl10Auto?: Address;
  ethBtcCl1WideCore?: Address;
  ethBtcCl1WideAuto?: Address;
  ethBtcCl10WideCore?: Address;
  ethBtcCl10WideAuto?: Address;
}

interface RotationEmaState {
  updatedAtSec: number;
  warmSinceSec: number;
  ema: number[];
  pending: { targetIdx: number; sinceSec: number; lastOkSec: number } | null;
  lastActiveIdx?: number;
  lastYieldStates?: number[];
}

interface RegistryTarget {
  tag: string;
  version: "v2" | "v3";
  factory: Address;
  lens: Address;
  usdcMetaVault: Address;
  ethBtcMetaVault: Address;
}

type AnyKeeperAbi =
  | typeof CORE_VAULT_KEEPER_ABI
  | typeof CORE_VAULT_V3_KEEPER_ABI
  | typeof AUTO_VAULT_KEEPER_ABI
  | typeof USDC_META_VAULT_KEEPER_ABI
  | typeof USDC_META_VAULT_V3_KEEPER_ABI
  | typeof ETH_BTC_META_VAULT_V3_KEEPER_ABI;

function parseNumEnv(name: string, fallbackVal: number, minVal = 0): number {
  const raw = process.env[name];
  if (raw === undefined || raw.trim() === "") return fallbackVal;
  const n = Number(raw.trim());
  if (!Number.isFinite(n) || n < minVal) {
    throw new Error(`Invalid numeric env ${name}="${raw}" (must be finite >= ${minVal})`);
  }
  return n;
}

function parseAddressEnv(name: string): Address | null {
  const raw = process.env[name]?.trim();
  if (!raw) return null;
  if (!isAddress(raw)) {
    throw new Error(`Invalid Ethereum address in env ${name}="${raw}"`);
  }
  return raw;
}

function addManifestTargets(parsed: LocalDeployConfig, targetSet: Set<string>) {
  const fields = [
    parsed.usdcMetaVault,
    parsed.ethBtcMetaVault,
    parsed.ethUsdcCore,
    parsed.ethUsdcAuto,
    parsed.ethUsdcCl50Core,
    parsed.ethUsdcCl50Auto,
    parsed.btcUsdcCore,
    parsed.btcUsdcAuto,
    parsed.btcUsdcCl50Core,
    parsed.btcUsdcCl50Auto,
    parsed.btcUsdcCl50WideCore,
    parsed.btcUsdcCl50WideAuto,
    parsed.ethBtcCore,
    parsed.ethBtcAuto,
    parsed.ethBtcCl1Core,
    parsed.ethBtcCl1Auto,
    parsed.ethBtcCl10Core,
    parsed.ethBtcCl10Auto,
    parsed.ethBtcCl1WideCore,
    parsed.ethBtcCl1WideAuto,
    parsed.ethBtcCl10WideCore,
    parsed.ethBtcCl10WideAuto
  ];
  for (const addr of fields) {
    if (addr && isAddress(addr) && addr !== zeroAddress) {
      targetSet.add(addr.toLowerCase());
    }
  }
}

function resolveRegistries(): {
  registries: RegistryTarget[];
  isMainnet: boolean;
  staticTargets: ReadonlySet<string>;
} {
  const staticTargets = new Set<string>([
    ...CANONICAL_V4_TARGETS.map((a) => a.toLowerCase()),
    ...CANONICAL_V3_TARGETS.map((a) => a.toLowerCase()),
    ...CANONICAL_V2_TARGETS.map((a) => a.toLowerCase())
  ]);

  const envExtra = process.env.ALLOWED_TARGETS?.trim();
  if (envExtra) {
    for (const part of envExtra.split(",").map((s) => s.trim()).filter(Boolean)) {
      if (!isAddress(part)) {
        throw new Error(`Invalid address in ALLOWED_TARGETS: "${part}"`);
      }
      staticTargets.add(part.toLowerCase());
    }
  }

  const envFactory = parseAddressEnv("FACTORY_ADDRESS");
  const envLens = parseAddressEnv("LENS_ADDRESS");
  const envUsdcMeta = parseAddressEnv("META_VAULT_ADDRESS") ?? zeroAddress;
  const envEthBtcMeta = parseAddressEnv("ETH_BTC_META_VAULT_ADDRESS") ?? zeroAddress;
  if (envUsdcMeta !== zeroAddress) staticTargets.add(envUsdcMeta.toLowerCase());
  if (envEthBtcMeta !== zeroAddress) staticTargets.add(envEthBtcMeta.toLowerCase());

  const mainnetV3Path = path.resolve(__dirname, "../../deployments/base-mainnet-v3-8453.json");
  const mainnetV2Path = path.resolve(__dirname, "../../deployments/base-mainnet-8453.json");
  const mainnetV1Path = path.resolve(__dirname, "../../deployments/base-mainnet-v1-8453.json");

  if (envFactory && envLens) {
    // Also populate staticTargets from v3 manifest if present on disk so Core/Auto vaults are allowlisted
    if (fs.existsSync(mainnetV3Path)) {
      try {
        addManifestTargets(JSON.parse(fs.readFileSync(mainnetV3Path, "utf8")) as LocalDeployConfig, staticTargets);
      } catch {}
    }
    const rawVer = process.env.PROTOCOL_VERSION?.trim().toLowerCase();
    const version: "v2" | "v3" =
      rawVer === "v2"
        ? "v2"
        : rawVer === "v3" ||
            envEthBtcMeta !== zeroAddress ||
            envFactory.toLowerCase() !== CANONICAL_V2_FACTORY.toLowerCase()
          ? "v3"
          : "v2";
    const customRegs: RegistryTarget[] = [
      {
        tag: version === "v3" ? "v3-custom" : "v2-custom",
        version,
        factory: envFactory,
        lens: envLens,
        usdcMetaVault: envUsdcMeta,
        ethBtcMetaVault: envEthBtcMeta
      }
    ];
    if (
      version === "v3" &&
      process.env.SCAN_V2_LEGACY === "true" &&
      envFactory.toLowerCase() !== CANONICAL_V2_FACTORY.toLowerCase()
    ) {
      let v2Factory: Address = CANONICAL_V2_FACTORY;
      let v2Lens: Address = CANONICAL_V2_LENS;
      let v2Meta: Address = CANONICAL_V2_META;
      if (fs.existsSync(mainnetV2Path)) {
        try {
          const parsedV2 = JSON.parse(fs.readFileSync(mainnetV2Path, "utf8")) as LocalDeployConfig;
          addManifestTargets(parsedV2, staticTargets);
          v2Factory = parsedV2.factory;
          v2Lens = parsedV2.lens;
          v2Meta = parsedV2.usdcMetaVault ?? CANONICAL_V2_META;
        } catch {}
      }
      customRegs.push({
        tag: "v2",
        version: "v2",
        factory: v2Factory,
        lens: v2Lens,
        usdcMetaVault: v2Meta,
        ethBtcMetaVault: zeroAddress
      });
    }
    return {
      registries: customRegs,
      isMainnet: true,
      staticTargets
    };
  }

  const list: RegistryTarget[] = [];
  const hasV3Manifest = fs.existsSync(mainnetV3Path);
  const forceV2Only = process.env.PROTOCOL_VERSION?.trim().toLowerCase() === "v2";

  if (hasV3Manifest && !forceV2Only) {
    const parsedV3 = JSON.parse(fs.readFileSync(mainnetV3Path, "utf8")) as LocalDeployConfig;
    addManifestTargets(parsedV3, staticTargets);
    list.push({
      tag: "v3",
      version: "v3",
      factory: parsedV3.factory,
      lens: parsedV3.lens,
      usdcMetaVault: envUsdcMeta !== zeroAddress ? envUsdcMeta : (parsedV3.usdcMetaVault ?? zeroAddress),
      ethBtcMetaVault: envEthBtcMeta !== zeroAddress ? envEthBtcMeta : (parsedV3.ethBtcMetaVault ?? zeroAddress)
    });
  }

  if ((forceV2Only || !hasV3Manifest || process.env.SCAN_V2_LEGACY === "true") && fs.existsSync(mainnetV2Path)) {
    const parsedV2 = JSON.parse(fs.readFileSync(mainnetV2Path, "utf8")) as LocalDeployConfig;
    addManifestTargets(parsedV2, staticTargets);
    list.push({
      tag: "v2",
      version: "v2",
      factory: parsedV2.factory,
      lens: parsedV2.lens,
      usdcMetaVault:
        !hasV3Manifest && envUsdcMeta !== zeroAddress ? envUsdcMeta : (parsedV2.usdcMetaVault ?? zeroAddress),
      ethBtcMetaVault: zeroAddress
    });
  }

  if (process.env.SCAN_V1_TEST === "true" && fs.existsSync(mainnetV1Path)) {
    const parsedV1 = JSON.parse(fs.readFileSync(mainnetV1Path, "utf8")) as LocalDeployConfig;
    addManifestTargets(parsedV1, staticTargets);
    list.push({
      tag: "v1-test",
      version: "v2",
      factory: parsedV1.factory,
      lens: parsedV1.lens,
      usdcMetaVault: parsedV1.usdcMetaVault ?? zeroAddress,
      ethBtcMetaVault: zeroAddress
    });
  }

  if (list.length > 0) {
    return { registries: list, isMainnet: true, staticTargets };
  }

  const localPath = path.resolve(__dirname, "../../deployments/local-fork-8453.json");
  if (fs.existsSync(localPath)) {
    const parsed = JSON.parse(fs.readFileSync(localPath, "utf8")) as LocalDeployConfig;
    addManifestTargets(parsed, staticTargets);
    const ver: "v2" | "v3" = parsed.protocolVersion?.startsWith("v3") || parsed.ethBtcMetaVault ? "v3" : "v2";
    return {
      registries: [
        {
          tag: "fork",
          version: ver,
          factory: parsed.factory,
          lens: parsed.lens,
          usdcMetaVault: envUsdcMeta !== zeroAddress ? envUsdcMeta : (parsed.usdcMetaVault ?? zeroAddress),
          ethBtcMetaVault: envEthBtcMeta !== zeroAddress ? envEthBtcMeta : (parsed.ethBtcMetaVault ?? zeroAddress)
        }
      ],
      isMainnet: false,
      staticTargets
    };
  }
  throw new Error(
    "Missing FACTORY_ADDRESS / LENS_ADDRESS. Set env vars or deploy Base Mainnet / local fork first."
  );
}

async function main() {
  const args = new Set(process.argv.slice(2));
  const runOnce = args.has("--once");
  const doubleTick = args.has("--double-tick");
  const dryRun = args.has("--dry-run");
  const printAddressOnly = args.has("--print-address");

  const { registries, isMainnet, staticTargets } = resolveRegistries();

  const defaultRpcs = isMainnet
    ? "https://base-rpc.publicnode.com,https://mainnet.base.org,https://1rpc.io/base"
    : "http://127.0.0.1:8545,https://base-rpc.publicnode.com,https://mainnet.base.org";

  const rpcList = (process.env.RPC_URLS || defaultRpcs)
    .split(",")
    .map((u) => u.trim())
    .filter(Boolean);

  const transport = fallback(
    rpcList.map((url) => http(url, { timeout: 10_000 })),
    { rank: false }
  );

  const publicClient = createPublicClient({ chain: base, transport });

  const parseOptionalAeroOverride = (raw?: string): bigint | null => {
    if (!raw || raw.trim() === "" || raw.trim().toLowerCase() === "auto") return null;
    return parseEther(raw.trim());
  };

  const fixedHarvestAero = parseOptionalAeroOverride(process.env.MIN_HARVEST_AERO);
  const fixedMetaCompoundAero = parseOptionalAeroOverride(process.env.MIN_META_COMPOUND_AERO);
  const minActiveTvlUsd = parseEther(String(parseNumEnv("MIN_ACTIVE_TVL_USD", 20, 0)));
  const maxGasWei = parseGwei(String(parseNumEnv("MAX_GAS_GWEI", 2.0, 0.01)));
  const emergencyMaxGasWei = parseGwei(String(parseNumEnv("EMERGENCY_MAX_GAS_GWEI", 15.0, 2.0)));
  const pollIntervalMs = parseNumEnv("POLL_INTERVAL_SEC", 15, 5) * 1000;
  const allowKeeperFeeModeStage = process.env.ALLOW_KEEPER_FEE_MODE_STAGE === "true";

  // v2 Legacy Smoothed EMA Rotation Policy
  const rotEmaHalfLifeMin = parseNumEnv("ROT_EMA_HALFLIFE_MIN", 30, 1);
  const rotConfirmSec = parseNumEnv("ROT_CONFIRM_SEC", 300, 0);
  const rotWarmupSec = parseNumEnv("ROT_WARMUP_SEC", 1800, 0);
  const twinMinRatio = parseNumEnv("TWIN_MIN_RATIO", 1.25, 1.0);
  const twinMinSpreadBps = parseNumEnv("TWIN_MIN_SPREAD_BPS", 5000, 1500);
  const twinMinWaitSec = parseNumEnv("TWIN_MIN_WAIT_SEC", 3600, 900);
  const crossMinRatio = parseNumEnv("CROSS_MIN_RATIO", 1.6, 1.0);
  const crossMinWaitSec = parseNumEnv("CROSS_MIN_WAIT_SEC", 7200, 1800);
  const twinFrictionBps = parseNumEnv("TWIN_FRICTION_BPS", 0.65, 0);
  const crossFrictionBps = parseNumEnv("CROSS_FRICTION_BPS", 13.0, 0);
  const twinPaybackHours = parseNumEnv("TWIN_PAYBACK_HOURS", 2, 1);
  const crossPaybackHours = parseNumEnv("CROSS_PAYBACK_HOURS", 12, 1);

  // v3 / v4 Meta-Vault Tuning (on-chain enforces exact Milionis LVR + asymmetric hurdles + strict optimality)
  const v3RotConfirmSec = parseNumEnv("V3_ROT_CONFIRM_SEC", 180, 0);
  const v3PokeFeesIntervalSec = parseNumEnv("V3_POKE_FEES_INTERVAL_SEC", 1_800, 300);
  const scanV4 = process.env.SCAN_V4 !== "false";
  const v4RotConfirmSec = parseNumEnv("V4_ROT_CONFIRM_SEC", 180, 0);
  const v4PokeFeesIntervalSec = parseNumEnv("V4_POKE_FEES_INTERVAL_SEC", 1_800, 300);
  const v4AllowFeeModeSwitch = process.env.V4_ALLOW_FEE_MODE_SWITCH !== "false";

  let account: LocalAccount | undefined;
  let closeKms: (() => Promise<void>) | undefined;
  let signerMode = "None (Read-Only)";

  const gcpKmsKey = process.env.GCP_KMS_KEY_RESOURCE?.trim();
  if (gcpKmsKey) {
    const kmsHandle = await createGcpKmsAccount({
      keyVersionResource: gcpKmsKey,
      expectedChainId: 8453,
      allowedTargets: staticTargets,
      allowedSelectors: ALLOWED_KEEPER_SELECTORS,
      maxFeeCapWei: emergencyMaxGasWei,
      maxGasLimit: MAX_TX_GAS
    });
    account = kmsHandle.account;
    closeKms = kmsHandle.close;
    signerMode = "GCP Cloud KMS (Hardware/IAM — Fail-Closed Static Allowlist)";
  } else {
    let pk = process.env.KEEPER_PRIVATE_KEY as Hex | undefined;
    if (!pk && process.env.KEEPER_KEYSTORE) {
      const home = process.env.USERPROFILE || process.env.HOME || "";
      const castBin = path.join(
        home,
        ".foundry",
        "bin",
        process.platform === "win32" ? "cast.exe" : "cast"
      );
      const passFile =
        process.env.KEEPER_PASS_FILE ||
        path.join(home, ".foundry", "keystores", `.${process.env.KEEPER_KEYSTORE}.pass`);
      const pass = fs.readFileSync(passFile, "utf8").trim();
      const out = execFileSync(castBin, ["wallet", "decrypt-keystore", process.env.KEEPER_KEYSTORE], {
        env: { ...process.env, CAST_UNSAFE_PASSWORD: pass, FOUNDRY_DISABLE_NIGHTLY_WARNING: "1" },
        encoding: "utf8",
        stdio: ["ignore", "pipe", "pipe"]
      });
      const m = out.match(/0x[0-9a-fA-F]{64}/);
      if (m) pk = m[0] as Hex;
    }
    if (pk) {
      account = privateKeyToAccount(pk);
      signerMode = process.env.KEEPER_KEYSTORE
        ? `Encrypted Foundry Keystore (${process.env.KEEPER_KEYSTORE})`
        : "Raw Key Env";
    }
  }

  let shuttingDown = false;
  const shutdown = async () => {
    shuttingDown = true;
    if (closeKms) await closeKms();
  };
  process.once("SIGINT", () => {
    void shutdown().finally(() => process.exit(0));
  });
  process.once("SIGTERM", () => {
    void shutdown().finally(() => process.exit(0));
  });

  if (printAddressOnly) {
    console.log(`Signer Mode    : ${signerMode}`);
    console.log(`Keeper Address : ${account?.address ?? "None"}`);
    await shutdown();
    return;
  }

  const walletClient = account
    ? createWalletClient({ account, chain: base, transport })
    : undefined;

  // In-memory throttle maps (keyed by contract address or "metaAddr:slotIdx")
  const recentPokeByCore = new Map<string, number>();
  const recentAuctionArmByCore = new Map<string, number>();
  const recentPokeFeesByCore = new Map<string, number>();
  const recentVolPokeByMeta = new Map<string, number>();
  const lastIdleYieldCheckByCore = new Map<string, number>();
  const rotateFailCounts = new Map<string, number>();
  const rotateBackoffUntil = new Map<string, number>();

  const estimateTxGasUsd = (
    gasPriceWei: bigint,
    ethPriceUsdX18: bigint,
    estGasUnits: number,
    floorUsd = 0.035
  ): number => {
    const ethUsd = ethPriceUsdX18 > 0n ? Number(formatEther(ethPriceUsdX18)) : 2000;
    const l2ExecUsd = Number(formatEther(gasPriceWei * BigInt(estGasUnits))) * ethUsd;
    return Math.max(floorUsd, l2ExecUsd + 0.015);
  };

  // Dynamic gas-optimal harvest threshold: H* = sqrt(2 * liveTxGasUsd * liveVaultTvlUsd)
  const computeOptimalHarvestAero = (
    tvlUsdX18: bigint,
    ethPriceUsdX18: bigint,
    aeroPriceUsdX18: bigint,
    gasPriceWei: bigint,
    estGasUnits: number,
    minFloorAero: number
  ): { thresholdWei: bigint; targetAero: number; targetUsd: number } => {
    const tvlUsd = Math.max(0, Number(formatEther(tvlUsdX18)));
    const ethUsd = ethPriceUsdX18 > 0n ? Number(formatEther(ethPriceUsdX18)) : 2000;
    const aeroUsd = aeroPriceUsdX18 > 0n ? Number(formatEther(aeroPriceUsdX18)) : 0.45;
    const l2ExecUsd = Number(formatEther(gasPriceWei * BigInt(estGasUnits))) * ethUsd;
    // Include Base L1 blob/calldata + follow-up staging consolidation overhead (true Base L2 floor: $0.008)
    const totalGasUsd = Math.max(0.008, l2ExecUsd + 0.004);
    const optimalUsd = Math.sqrt(2 * totalGasUsd * tvlUsd);
    const minUsdFloorAero = 2.5 / Math.max(0.01, aeroUsd);
    const targetAero = Math.max(minFloorAero, minUsdFloorAero, optimalUsd / Math.max(0.01, aeroUsd));
    return {
      thresholdWei: parseEther(targetAero.toFixed(4)),
      targetAero,
      targetUsd: optimalUsd
    };
  };

  console.log("=========================================================");
  console.log(" ZLP (zlp.fi) v4 + Self-Repay + v3 Stateless Keeper (Base 8453)");
  console.log(` Mode       : ${dryRun ? "DRY-RUN (Simulation Only)" : "LIVE EXECUTION"}`);
  console.log(` [v4/zlp]   : ${isMainnet && scanV4 ? "ENABLED (zlpUSDC + zlpETHBTC + 6 zlpCORE + SelfRepayController)" : "DISABLED"}`);
  for (const r of registries) {
    console.log(
      ` [${r.tag}/${r.version}] Factory=${r.factory} | UsdcMeta=${r.usdcMetaVault} | EthBtcMeta=${r.ethBtcMetaVault}`
    );
  }
  console.log(` Keeper EOA : ${account?.address ?? "None (Read-Only)"}`);
  console.log(` Signer     : ${signerMode}`);
  console.log(` Allowlist  : ${staticTargets.size} static contract(s)`);
  console.log(` RPCs       : ${rpcList.join(" -> ")}`);
  console.log("=========================================================");

  const executeTx = async (
    label: string,
    target: Address,
    abi: AnyKeeperAbi | readonly unknown[],
    functionName: string,
    fnArgs: readonly unknown[] = [],
    opts?: { emergency?: boolean }
  ): Promise<boolean> => {
    if (!staticTargets.has(target.toLowerCase())) {
      console.warn(`  [BLOCKED] ${label}: target ${target} not in static allowlist`);
      return false;
    }

    try {
      const simAccount = account ?? ("0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266" as Address);
      const { request, result } = await publicClient.simulateContract({
        account: simAccount,
        address: target,
        abi: abi as any,
        functionName: functionName as any,
        args: fnArgs as any
      });

      // Avoid broadcasting wasted no-op pokeVolatility() txs if Chainlink guard or <1h spacing returned false
      if (
        functionName === "pokeVolatility" &&
        (result === false || (Array.isArray(result) && result.every((x) => !x)))
      ) {
        return false;
      }

      if (dryRun || !walletClient || !account) {
        console.log(`  [DRY-RUN READY] ${label} (${target}) simulated cleanly.`);
        return true;
      }

      const effGasCap = opts?.emergency ? emergencyMaxGasWei : maxGasWei;
      const latestBlock = await publicClient.getBlock();
      const baseFee = latestBlock.baseFeePerGas ?? (await publicClient.getGasPrice());
      if (baseFee > effGasCap) {
        console.log(`  [SKIP GAS] ${label}: baseFee ${formatUnits(baseFee, 9)} gwei > max`);
        return false;
      }

      const estGas = await publicClient.estimateContractGas({
        account,
        address: target,
        abi: abi as any,
        functionName: functionName as any,
        args: fnArgs as any
      });
      if (estGas > MAX_TX_GAS) {
        console.warn(`  [SKIP GAS LIMIT] ${label}: estGas ${estGas} > cap ${MAX_TX_GAS}`);
        return false;
      }
      const rawPadded = (estGas * 135n) / 100n;
      const paddedGas = rawPadded > MAX_TX_GAS ? MAX_TX_GAS : rawPadded;

      const priorityTip = opts?.emergency ? parseGwei("0.01") : parseGwei("0.002");
      const rawMaxFee = baseFee * 2n + priorityTip * 2n;
      const maxFeePerGas = rawMaxFee > effGasCap ? effGasCap : rawMaxFee;
      if (maxFeePerGas < baseFee) {
        console.log(`  [SKIP GAS] ${label}: clamped maxFeePerGas < baseFee`);
        return false;
      }
      const effPriorityTip = priorityTip > maxFeePerGas ? maxFeePerGas : priorityTip;

      const hash = await walletClient.writeContract({
        ...(request as any),
        account,
        type: "eip1559",
        chainId: 8453,
        value: 0n,
        gas: paddedGas,
        maxFeePerGas,
        maxPriorityFeePerGas: effPriorityTip
      });
      const receipt = await publicClient.waitForTransactionReceipt({
        hash,
        timeout: RECEIPT_TIMEOUT_MS
      });
      console.log(`  [TX CONFIRMED] ${label} -> ${hash} (status: ${receipt.status})`);
      return receipt.status === "success";
    } catch (err) {
      const msg =
        (err as { shortMessage?: string })?.shortMessage ||
        (err instanceof Error ? err.message : String(err));
      // Expected benign simulation reverts (zero gas spent)
      if (
        msg.includes("NothingToCompound") ||
        msg.includes("YieldSwitchNotEligible") ||
        msg.includes("0x148b91d8") ||
        msg.includes("ConsolidateNotEligible") ||
        msg.includes("0xf4ac4e84") ||
        msg.includes("InRangeCannotPoke") ||
        msg.includes("RepayNotEligible") ||
        msg.includes("SoftPreLiqNotEligible") ||
        msg.includes("RotationNotEligible")
      ) {
        return false;
      }
      if (msg.includes("RebalanceInsufficientOut")) {
        console.log(`  [AUCTION RAMP] ${label}: waiting for 0-bps Dutch auction to clear live pool fee`);
        return false;
      }
      if (msg.includes("0x8d461788") || msg.includes("SpotManipulationDetected")) {
        console.log(`  [TWAP GUARD] ${label}: waiting ~5m for fast spot move to settle vs TWAP`);
        return false;
      }
      console.warn(`  [WARN] ${label} failed:`, msg);
      return false;
    }
  };

  interface V3MetaInput {
    kind: "UsdcMetaVault" | "EthBtcMetaVault";
    address: Address;
    abi: typeof USDC_META_VAULT_V3_KEEPER_ABI | typeof ETH_BTC_META_VAULT_V3_KEEPER_ABI;
    labels: readonly string[];
    wideSlotIndices: ReadonlySet<number>;
    estCompoundGas: number;
    estRotateGas: number;
    activeIndex: number;
    activeCoreVault: Address;
    totalSupply: bigint;
    tvlUsdX18: bigint;
    currentLiveAprBps: number;
    currentNetAprBps: number;
    candidateGrossAprs: number[];
    candidateLvrBps: number[];
    candidateNetAprs: number[];
    candidateEligible: boolean[];
    candidateCoreVaults: Address[];
    canRotateNow: boolean;
    recommendedTargetIndex: number;
    rotationReason: string;
    lastRotationAt: number;
    pendingAero: bigint;
    volSummary: string;
    minStoredVolUpdatedAt: number;
  }

  const runV3MetaVault = async (
    m: V3MetaInput,
    blockTimestamp: number,
    gasPriceWei: bigint,
    ethPriceUsdX18: bigint,
    aeroPriceUsdX18: bigint,
    summaryByCore: Map<string, any>,
    rebalancedCoresThisTick: Set<string>
  ) => {
    const metaLower = m.address.toLowerCase();
    const metaIsActive = m.tvlUsdX18 >= minActiveTvlUsd;
    const curIdx = m.activeIndex;
    const activeSummary = summaryByCore.get(m.activeCoreVault.toLowerCase());

    // 1. Permissionless EWMA Volatility Oracle Heartbeat (`pokeVolatility()`):
    //    Active MetaVaults poke every 1h (fast 1-step EWMA); seeded low-TVL vaults poke every 4h.
    if (m.totalSupply > 0n) {
      const volInterval = metaIsActive ? 3_600 : 14_400;
      const storedAge = Math.max(0, blockTimestamp - m.minStoredVolUpdatedAt);
      const lastPokeAttempt = recentVolPokeByMeta.get(metaLower) ?? 0;
      if (storedAge >= volInterval && blockTimestamp - lastPokeAttempt >= 300) {
        recentVolPokeByMeta.set(metaLower, blockTimestamp);
        console.log(
          `   -> [EWMA POKE] ${m.kind}: stored vol age ${Math.floor(storedAge / 60)}m >= ${Math.floor(
            volInterval / 60
          )}m; poking on-chain volatility!`
        );
        await executeTx(`PokeVolatility ${m.kind}`, m.address, m.abi, "pokeVolatility");
      }
    }

    // 2. P0 Stream Flush & Wallet AERO Read
    let rotationBlockedByStream = false;
    let metaWalletAero = 0n;
    if (metaIsActive) {
      try {
        const [stream, walletAero] = await Promise.all([
          publicClient.readContract({
            address: m.activeCoreVault,
            abi: CORE_VAULT_V3_KEEPER_ABI,
            functionName: "getAeroStreamState"
          }),
          publicClient.readContract({
            address: AERO_BASE,
            abi: ERC20_BALANCE_ABI,
            functionName: "balanceOf",
            args: [m.address]
          })
        ]);
        metaWalletAero = walletAero;

        if (stream.hadLockedDeposit && !(activeSummary?.isLockupActive ?? true)) {
          console.log(
            `   -> [P0 FLUSH] ${m.kind} active core has hadLockedDeposit=true after lockup; flushing via claimRewards()!`
          );
          const flushRecipient = account?.address ?? zeroAddress;
          if (flushRecipient !== zeroAddress) {
            await executeTx(
              `FlushLockedAeroStream ${m.kind} (${m.labels[curIdx]})`,
              m.activeCoreVault,
              CORE_VAULT_V3_KEEPER_ABI,
              "claimRewards",
              [flushRecipient]
            );
          }
        }
        if (stream.hadLockedDeposit || stream.unstreamedAero > parseEther("1")) {
          rotationBlockedByStream = true;
          console.log(
            `   -> [P0 GUARD] ${m.kind} rotation paused while active core has hadLockedDeposit=${stream.hadLockedDeposit} / unstreamedAero=${Number(
              formatEther(stream.unstreamedAero)
            ).toFixed(2)}`
          );
        }
        if (stream.lockedCompLiq > 0n && blockTimestamp < Number(stream.compLockFinish)) {
          const remMin = Math.ceil((Number(stream.compLockFinish) - blockTimestamp) / 60);
          console.log(
            `   -> [COMP LOCK] ${m.kind} active core has vesting lockedCompLiq (${remMin}m left; on-chain materiality guard active)`
          );
        }
      } catch (err) {
        console.warn(
          `   -> [WARN] ${m.kind} failed reading activeCore stream / wallet AERO:`,
          err instanceof Error ? err.message : String(err)
        );
      }
    }

    const metaTvl = Number(formatEther(m.tvlUsdX18)).toFixed(2);
    const metaOpt = computeOptimalHarvestAero(
      m.tvlUsdX18,
      ethPriceUsdX18,
      aeroPriceUsdX18,
      gasPriceWei,
      m.estCompoundGas,
      4.0
    );
    const effMetaCompoundAero = fixedMetaCompoundAero ?? metaOpt.thresholdWei;
    const pendStr = Number(formatEther(m.pendingAero)).toFixed(2);
    const targetStr = Number(formatEther(effMetaCompoundAero)).toFixed(1);
    const recIdx = m.recommendedTargetIndex;

    console.log(
      ` ★ [${m.kind}] Active=${m.labels[curIdx]} (Gross:${(m.currentLiveAprBps / 100).toFixed(1)}% / Net:${(
        m.currentNetAprBps / 100
      ).toFixed(1)}%) | TVL=$${metaTvl} | ${m.volSummary} | AERO=${pendStr}/${targetStr} (wallet=${Number(
        formatEther(metaWalletAero)
      ).toFixed(2)}) | Best=${m.labels[recIdx]} (Net:${((m.candidateNetAprs[recIdx] ?? 0) / 100).toFixed(
        1
      )}%) | Ready=${m.canRotateNow} (${m.rotationReason})`
    );

    const radar = m.candidateNetAprs
      .map((netBps, idx) => {
        const g = (m.candidateGrossAprs[idx] ?? 0) / 100;
        const lvr = (m.candidateLvrBps[idx] ?? 0) / 100;
        const n = netBps / 100;
        return `${idx}:${m.labels[idx]}=${n.toFixed(1)}%net(${g.toFixed(1)}-${lvr.toFixed(1)})${
          m.candidateEligible[idx] ? "" : "(excl)"
        }`;
      })
      .join(" | ");
    console.log(`   v3 Net-of-LVR Radar: ${radar}`);

    // 3. Persist Net-of-LVR EMA state per MetaVault
    const nowSec = blockTimestamp;
    const nSlots = m.labels.length;
    const stateShort = m.address.slice(2, 10).toLowerCase();
    const stateFile = path.resolve(__dirname, `../.rotation-state-v3-${stateShort}.json`);
    const yieldStates = m.candidateCoreVaults.map((addr) =>
      Number(summaryByCore.get(addr.toLowerCase())?.yieldState ?? 0)
    );

    let st: RotationEmaState | null = null;
    try {
      if (fs.existsSync(stateFile)) {
        const parsed = JSON.parse(fs.readFileSync(stateFile, "utf8")) as RotationEmaState;
        const pendingValid =
          parsed.pending === null ||
          (typeof parsed.pending === "object" &&
            Number.isInteger(parsed.pending.targetIdx) &&
            parsed.pending.targetIdx >= 0 &&
            parsed.pending.targetIdx < nSlots &&
            Number.isFinite(parsed.pending.sinceSec) &&
            Number.isFinite(parsed.pending.lastOkSec));
        if (
          parsed &&
          Number.isFinite(parsed.updatedAtSec) &&
          Number.isFinite(parsed.warmSinceSec) &&
          Array.isArray(parsed.ema) &&
          parsed.ema.length === nSlots &&
          parsed.ema.every((x) => Number.isFinite(x)) &&
          pendingValid
        ) {
          st = parsed;
        }
      }
    } catch {}

    const dtSec = st ? nowSec - st.updatedAtSec : -1;
    if (!st || dtSec > 1_800 || dtSec < 0) {
      st = {
        updatedAtSec: nowSec,
        warmSinceSec: nowSec,
        ema: m.candidateNetAprs.slice(),
        pending: null,
        lastActiveIdx: curIdx,
        lastYieldStates: yieldStates.slice()
      };
    } else {
      const prevActive = st.lastActiveIdx;
      const prevYieldStates = st.lastYieldStates;
      if (dtSec > 0) {
        const alpha = 1 - Math.pow(0.5, dtSec / (rotEmaHalfLifeMin * 60));
        st.ema = st.ema.map((e, k) => {
          const flippedYield =
            Array.isArray(prevYieldStates) && prevYieldStates[k] !== undefined && prevYieldStates[k] !== yieldStates[k];
          const flippedActive = prevActive !== undefined && prevActive !== curIdx && (k === curIdx || k === prevActive);
          if (flippedYield || flippedActive) return m.candidateNetAprs[k];
          return e + alpha * (m.candidateNetAprs[k] - e);
        });
        st.updatedAtSec = nowSec;
      }
      st.lastActiveIdx = curIdx;
      st.lastYieldStates = yieldStates.slice();
    }

    const saveRotState = () => {
      if (dryRun) return;
      try {
        const tmpFile = `${stateFile}.tmp.${process.pid}`;
        fs.writeFileSync(tmpFile, JSON.stringify(st));
        fs.renameSync(tmpFile, stateFile);
      } catch (err) {
        console.warn("   -> [WARN] Failed saving v3 rotation state:", err instanceof Error ? err.message : String(err));
      }
    };

    if (!metaIsActive) {
      saveRotState();
      return;
    }

    // 4. v3 Strict-Optimality Rotation Gate:
    //    On-chain `MetaVaultTelemetryLib` enforces exact LVR, asymmetric cooldowns/hurdles, and `targetIdx == bestIdx`.
    //    Keeper adds gas-payback filtering + confirmation dwell (fast 60s on dead-gauge / Wide Bunker evacuation).
    let chosenIdx: number | null = null;
    let skipReason = "";
    let reqConfirm = v3RotConfirmSec;

    if (rotationBlockedByStream) {
      skipReason = "Active core has unstreamed/locked-deposit AERO";
    } else if (m.canRotateNow && recIdx !== curIdx && m.candidateEligible[recIdx]) {
      const backoffKey = `${metaLower}:${recIdx}`;
      const backoffUntil = rotateBackoffUntil.get(backoffKey) ?? 0;
      const candCoreAddr = m.candidateCoreVaults[recIdx]?.toLowerCase() ?? "";
      const candSummary = summaryByCore.get(candCoreAddr);

      if (nowSec < backoffUntil) {
        skipReason = `${m.labels[recIdx]} in failure backoff (${Math.ceil((backoffUntil - nowSec) / 60)}m left)`;
      } else if (candSummary && !candSummary.inRange && !rebalancedCoresThisTick.has(candCoreAddr)) {
        skipReason = `${m.labels[recIdx]} range out-of-bounds (awaiting rebalance)`;
      } else {
        const isDeadGauge = m.currentLiveAprBps < 200;
        const isWideningToBunker = !m.wideSlotIndices.has(curIdx) && m.wideSlotIndices.has(recIdx);
        const isCrossAssetUsdc = m.kind === "UsdcMetaVault" && (curIdx <= 1) !== (recIdx <= 1);
        const metaUsdNum = Math.max(1, Number(formatEther(m.tvlUsdX18)));
        const rotGasUsd = estimateTxGasUsd(gasPriceWei, ethPriceUsdX18, m.estRotateGas, 0.055);
        const gasBps = (rotGasUsd / metaUsdNum) * 10_000;
        const isWideMove = m.wideSlotIndices.has(curIdx) !== m.wideSlotIndices.has(recIdx);
        const paybackHours = isWideMove ? 24 : 12;
        const needGasPaybackBps = Math.ceil(gasBps * (8_760 / paybackHours));
        const liveNetSpread = (m.candidateNetAprs[recIdx] ?? 0) - m.currentNetAprBps;
        const emaNetSpread = (st.ema[recIdx] ?? 0) - (st.ema[curIdx] ?? 0);

        if (isDeadGauge) {
          reqConfirm = Math.min(v3RotConfirmSec, 60);
          chosenIdx = recIdx;
        } else if (isWideningToBunker) {
          // Require sustained EMA30 + 30m (ETH/BTC) or 15m (USDC) dwell before locking into a 24h Wide Bunker
          reqConfirm = m.kind === "EthBtcMetaVault" ? 1_800 : 900;
          if (emaNetSpread > 0) {
            chosenIdx = recIdx;
          } else {
            skipReason = `Wide bunker EMA30 guard (${m.labels[recIdx]} EMA ${(emaNetSpread / 100).toFixed(1)}% <= 0%)`;
          }
        } else if (isCrossAssetUsdc) {
          // Cross-asset ETH <-> BTC pays bridge swap + 24h lock: require 20m dwell + >= +40% EMA30 lead
          reqConfirm = 1_200;
          if (liveNetSpread >= needGasPaybackBps && emaNetSpread >= 4_000) {
            chosenIdx = recIdx;
          } else {
            skipReason = `Cross-asset EMA30 guard (${m.labels[recIdx]} live +${(liveNetSpread / 100).toFixed(
              1
            )}% / EMA +${(emaNetSpread / 100).toFixed(1)}%, need EMA >= +40%)`;
          }
        } else if (liveNetSpread >= needGasPaybackBps && emaNetSpread > 0) {
          // Same-asset $0-swap twin hops & Wide -> Tight yield recovery stay fast (3m)
          chosenIdx = recIdx;
        } else {
          skipReason = `Gas/EMA payback filter (${m.labels[recIdx]} live +${(liveNetSpread / 100).toFixed(
            1
          )}% / EMA +${(emaNetSpread / 100).toFixed(1)}%, need >=+${(needGasPaybackBps / 100).toFixed(1)}%)`;
        }
      }
    }

    if (chosenIdx === null) {
      st.pending = null;
    } else if (!st.pending || st.pending.targetIdx !== chosenIdx || nowSec - st.pending.lastOkSec > 180) {
      st.pending = { targetIdx: chosenIdx, sinceSec: nowSec, lastOkSec: nowSec };
    } else {
      st.pending.lastOkSec = nowSec;
    }

    let rotatedThisTick = false;
    if (st.pending) {
      const qualSec = Math.max(0, nowSec - st.pending.sinceSec);
      const tgtIdx = st.pending.targetIdx;
      const fmtDur = (s: number) => `${Math.floor(s / 60)}m${String(s % 60).padStart(2, "0")}s`;

      if (qualSec >= reqConfirm && m.canRotateNow && m.recommendedTargetIndex === tgtIdx) {
        console.log(
          `   -> Confirmed v3 ${m.kind} Rotation (${fmtDur(qualSec)} / ${fmtDur(reqConfirm)})! ${
            m.labels[curIdx]
          } (${(m.currentNetAprBps / 100).toFixed(1)}% net) => ${m.labels[tgtIdx]} (${(
            (m.candidateNetAprs[tgtIdx] ?? 0) / 100
          ).toFixed(1)}% net)`
        );
        const rotOk = await executeTx(
          `${m.kind} Rotate -> ${m.labels[tgtIdx]}`,
          m.address,
          m.abi,
          "rotate",
          [tgtIdx]
        );
        const backoffKey = `${metaLower}:${tgtIdx}`;
        if (rotOk) {
          rotatedThisTick = true;
          st.pending = null;
          rotateFailCounts.delete(backoffKey);
          rotateBackoffUntil.delete(backoffKey);
        } else {
          const fails = (rotateFailCounts.get(backoffKey) ?? 0) + 1;
          rotateFailCounts.set(backoffKey, fails);
          if (fails >= 2) {
            console.warn(
              `   -> [BACKOFF] ${m.kind} Rotate -> ${m.labels[tgtIdx]} failed ${fails}x; backing off 5m so compounding is never starved.`
            );
            st.pending = null;
            rotateFailCounts.delete(backoffKey);
            rotateBackoffUntil.set(backoffKey, nowSec + 300);
          }
        }
      } else {
        console.log(
          `   -> Pending ${m.kind} -> ${m.labels[tgtIdx]} (${fmtDur(qualSec)} / ${fmtDur(reqConfirm)})`
        );
      }
    } else if (m.canRotateNow || skipReason) {
      console.log(`   -> ${m.kind} holding (${skipReason || m.rotationReason})`);
    }

    saveRotState();

    // 5. Auto-Compounding (`compoundAero()`): immediate >=0.5 wallet AERO sweep OR pendingAero >= H*
    const hasWalletAeroToSweep = metaWalletAero >= parseEther("0.5");
    const shouldNormalCompound = !st.pending && m.pendingAero >= effMetaCompoundAero;
    if (!rotatedThisTick && (hasWalletAeroToSweep || shouldNormalCompound)) {
      console.log(
        `   -> Actionable ${m.kind} AERO Compound! ${
          hasWalletAeroToSweep
            ? `Wallet-stranded AERO=${Number(formatEther(metaWalletAero)).toFixed(2)} >= 0.50`
            : `Pending=${pendStr} AERO >= optimal ${targetStr} AERO ($${metaOpt.targetUsd.toFixed(2)})`
        }`
      );
      await executeTx(`${m.kind} CompoundAero`, m.address, m.abi, "compoundAero");
    }
  };

  const runSingleRegistry = async (
    blockNumber: bigint,
    blockTimestamp: number,
    gasPriceWei: bigint,
    reg: RegistryTarget
  ) => {
    const { tag, version, factory, lens, usdcMetaVault, ethBtcMetaVault } = reg;
    const isV3 = version === "v3";
    const coreAbi = isV3 ? CORE_VAULT_V3_KEEPER_ABI : CORE_VAULT_KEEPER_ABI;

    const readSummaries = async () => {
      if (isV3) {
        return publicClient.readContract({
          address: lens,
          abi: VAULT_LENS_ABI,
          functionName: "getVaultSummaries",
          args: [factory, 0n, 32n, zeroAddress]
        });
      }
      return publicClient.readContract({
        address: lens,
        abi: VAULT_LENS_ABI,
        functionName: "getAllVaultSummaries",
        args: [factory, zeroAddress]
      });
    };

    const [summaries, v2Snap, v3UsdcPack, v3EthBtcPack] = await Promise.all([
      readSummaries(),
      !isV3 && usdcMetaVault !== zeroAddress
        ? publicClient.readContract({
            address: usdcMetaVault,
            abi: USDC_META_VAULT_KEEPER_ABI,
            functionName: "getMetaVaultSnapshot",
            args: [zeroAddress]
          })
        : Promise.resolve(null),
      isV3 && usdcMetaVault !== zeroAddress
        ? Promise.all([
            publicClient.readContract({
              address: usdcMetaVault,
              abi: USDC_META_VAULT_V3_KEEPER_ABI,
              functionName: "getMetaVaultSnapshot",
              args: [zeroAddress]
            }),
            publicClient.readContract({
              address: usdcMetaVault,
              abi: USDC_META_VAULT_V3_KEEPER_ABI,
              functionName: "ethVolState"
            }),
            publicClient.readContract({
              address: usdcMetaVault,
              abi: USDC_META_VAULT_V3_KEEPER_ABI,
              functionName: "btcVolState"
            })
          ])
        : Promise.resolve(null),
      isV3 && ethBtcMetaVault !== zeroAddress
        ? Promise.all([
            publicClient.readContract({
              address: ethBtcMetaVault,
              abi: ETH_BTC_META_VAULT_V3_KEEPER_ABI,
              functionName: "getMetaVaultSnapshot",
              args: [zeroAddress]
            }),
            publicClient.readContract({
              address: ethBtcMetaVault,
              abi: ETH_BTC_META_VAULT_V3_KEEPER_ABI,
              functionName: "ethBtcVolState"
            })
          ])
        : Promise.resolve(null)
    ]);

    const summaryByCore = new Map(summaries.map((s) => [s.coreVault.toLowerCase(), s]));
    const metaCandidateCores = new Set<string>();
    const addEligibleCandidates = (
      tvl: bigint,
      addrs: readonly Address[],
      elig: readonly boolean[]
    ) => {
      if (tvl < minActiveTvlUsd) return;
      addrs.forEach((a, idx) => {
        if (elig[idx]) metaCandidateCores.add(a.toLowerCase());
      });
    };
    if (v2Snap) addEligibleCandidates(v2Snap.tvlUsdX18, v2Snap.candidateCoreVaults, v2Snap.candidateEligible);
    if (v3UsdcPack) {
      addEligibleCandidates(
        v3UsdcPack[0].tvlUsdX18,
        v3UsdcPack[0].candidateCoreVaults,
        v3UsdcPack[0].candidateEligible
      );
    }
    if (v3EthBtcPack) {
      addEligibleCandidates(
        v3EthBtcPack[0].tvlUsdX18,
        v3EthBtcPack[0].candidateCoreVaults,
        v3EthBtcPack[0].candidateEligible
      );
    }

    const rebalancedCoresThisTick = new Set<string>();

    // Extract live Chainlink ETH/USD & AERO/USD by canonical WETH address (never string symbol)
    let ethPriceUsdX18 = 0n;
    let aeroPriceUsdX18 = 0n;
    for (const s of summaries) {
      if (aeroPriceUsdX18 === 0n && s.aeroPriceUsdX18 > 0n) aeroPriceUsdX18 = s.aeroPriceUsdX18;
      if (ethPriceUsdX18 === 0n && s.token0.toLowerCase() === WETH_BASE.toLowerCase() && s.price0UsdX18 > 0n) {
        ethPriceUsdX18 = s.price0UsdX18;
      } else if (ethPriceUsdX18 === 0n && s.token1.toLowerCase() === WETH_BASE.toLowerCase() && s.price1UsdX18 > 0n) {
        ethPriceUsdX18 = s.price1UsdX18;
      }
    }

    if (ethPriceUsdX18 > 0n) lastKnownEthUsdX18 = ethPriceUsdX18;
    if (aeroPriceUsdX18 > 0n) lastKnownAeroUsdX18 = aeroPriceUsdX18;

    console.log(
      `\n[Block ${blockNumber}] [${tag}/${version}] Scanned ${summaries.length} vault(s):`
    );

    for (const v of summaries) {
      const coreLower = v.coreVault.toLowerCase();
      // Ignore permissionless non-allowlisted community vaults (closes VaultFactory gas-drain spam vector)
      if (!staticTargets.has(coreLower)) continue;

      const tvl = Number(formatEther(v.tvlUsdX18)).toFixed(2);
      const netApr = (Number(v.netAprBps) / 100).toFixed(2);
      const stateLabel = v.yieldState === 0 ? "AERO_EARNING" : "FEE_EARNING";

      console.log(
        ` • ${v.vaultName} (${v.symbol0}/${v.symbol1} CL${v.tickSpacing}) | TVL: $${tvl} | APR: ${netApr}% | ${stateLabel} | Range: [${v.baseLower}, ${v.baseUpper}] (Spot: ${v.spotTick}) | InRange: ${v.inRange}`
      );

      const isDirectActive = v.tvlUsdX18 >= minActiveTvlUsd;
      // K-1: Keep eligible Meta-Vault candidate ranges centered even when idle (~$2 seed)
      const isMetaCandidate = metaCandidateCores.has(coreLower);
      if (!v.isSeeded || (!isDirectActive && !isMetaCandidate)) continue;

      // 1. Rebalance or Out-of-Range / v3 Dutch Auction Poke
      if (v.canRebalance) {
        console.log(
          `   -> Actionable Rebalance${
            !isDirectActive ? " (Meta-Vault Candidate Range Sync)" : ""
          }! Auction slippage cap: ${v.auctionSlippageBps} bps`
        );
        const rebOk = await executeTx(
          `Rebalance ${v.vaultSymbol}`,
          v.coreVault,
          coreAbi,
          "rebalance",
          [zeroAddress, "0x"]
        );
        if (rebOk) {
          rebalancedCoresThisTick.add(coreLower);
        } else if (isV3 && !v.inRange) {
          // v3 Dutch auction starts strictly at 0 bps ONLY AFTER canRebalance() unlocks AND pokeOutOfRange() is called!
          const lastArm = recentAuctionArmByCore.get(coreLower) ?? 0;
          if (blockTimestamp - lastArm >= 60) {
            try {
              const pos = await publicClient.readContract({
                address: v.coreVault,
                abi: CORE_VAULT_V3_KEEPER_ABI,
                functionName: "getPositionState"
              });
              const aucStart = Number(pos.rebalanceAuctionStart);
              const aucExpired = aucStart > 0 && blockTimestamp > aucStart + 1_800;
              if (aucStart === 0 || aucExpired) {
                console.log(`   -> [v3 AUCTION ARM] Arming 0-bps Dutch auction via pokeOutOfRange() for ${v.vaultSymbol}`);
                const armOk = await executeTx(
                  `ArmAuction ${v.vaultSymbol}`,
                  v.coreVault,
                  CORE_VAULT_V3_KEEPER_ABI,
                  "pokeOutOfRange"
                );
                if (armOk) recentAuctionArmByCore.set(coreLower, blockTimestamp);
              }
            } catch {}
          }
        }
      } else if (!v.inRange) {
        const lastPoke = recentPokeByCore.get(coreLower) ?? 0;
        if (blockTimestamp - lastPoke >= 300) {
          try {
            const pos = await publicClient.readContract({
              address: v.coreVault,
              abi: coreAbi as any,
              functionName: "getPositionState"
            }) as { outOfRangeSide: number; outOfRangeSince: number };
            const expectedSide = v.spotTick < v.baseLower ? -1 : v.spotTick >= v.baseUpper ? 1 : 0;
            if (expectedSide !== 0 && (pos.outOfRangeSide !== expectedSide || pos.outOfRangeSince === 0)) {
              const pokeOk = await executeTx(
                `PokeOutOfRange ${v.vaultSymbol}`,
                v.coreVault,
                coreAbi,
                "pokeOutOfRange"
              );
              if (pokeOk) recentPokeByCore.set(coreLower, blockTimestamp);
            }
          } catch {}
        }
      }

      // 2. Yield Mode Maintenance
      const idleNeedsFeeRecovery =
        !isDirectActive &&
        isMetaCandidate &&
        v.yieldState === 1 &&
        blockTimestamp - (lastIdleYieldCheckByCore.get(coreLower) ?? 0) >= 300;

      if ((isDirectActive || idleNeedsFeeRecovery) && v.yieldModeConfig !== 2 && !v.isLockupActive) {
        if (idleNeedsFeeRecovery) {
          lastIdleYieldCheckByCore.set(coreLower, blockTimestamp);
        }
        if (isDirectActive) {
          await executeTx(`SyncYieldMode ${v.vaultSymbol}`, v.coreVault, coreAbi, "syncYieldMode");
        }
        if (v.yieldModeConfig === 0) {
          try {
            const pos = await publicClient.readContract({
              address: v.coreVault,
              abi: coreAbi as any,
              functionName: "getPositionState"
            }) as { stagedModeAt: number; lastModeSwitchAt: number; stagedMode: number; yieldState: number };
            const stagedAt = Number(pos.stagedModeAt);
            const lastSwitchAt = Number(pos.lastModeSwitchAt);
            const hasActiveStage =
              stagedAt > 0 && pos.stagedMode !== pos.yieldState && blockTimestamp <= stagedAt + 1_800;
            const inModeCooldown = lastSwitchAt > 0 && blockTimestamp < lastSwitchAt + 21_600;

            if (hasActiveStage) {
              const allowExecute = pos.stagedMode === 0 || allowKeeperFeeModeStage;
              if (allowExecute && blockTimestamp >= stagedAt + 60) {
                await executeTx(
                  `ExecuteYieldModeSwitch ${v.vaultSymbol}`,
                  v.coreVault,
                  coreAbi,
                  "executeYieldModeSwitch"
                );
              }
            } else if (!inModeCooldown) {
              const shouldStage = pos.yieldState === 1 || allowKeeperFeeModeStage;
              if (shouldStage) {
                await executeTx(
                  `StageYieldModeSwitch ${v.vaultSymbol}`,
                  v.coreVault,
                  coreAbi,
                  "stageYieldModeSwitch"
                );
              }
            }
          } catch {}
        }
      }

      // Idle candidate pools skip harvest/consolidate/pokeFees below minActiveTvlUsd
      if (!isDirectActive) continue;

      // 3. v3 TWAP-Guarded Unstaked Fee Collection & Auto-Compound (30m when FEE_EARNING; 6h when staked AERO_EARNING)
      if (isV3 && v.inRange && (v.yieldState === 1 || v.liqStaging > 0n)) {
        const feeInterval = v.yieldState === 1 ? v3PokeFeesIntervalSec : Math.max(v3PokeFeesIntervalSec, 21_600);
        const lastFees = recentPokeFeesByCore.get(coreLower) ?? 0;
        if (blockTimestamp - lastFees >= feeInterval) {
          recentPokeFeesByCore.set(coreLower, blockTimestamp);
          await executeTx(`PokeFees ${v.vaultSymbol}`, v.coreVault, CORE_VAULT_V3_KEEPER_ABI, "pokeFees");
        }
      }

      // 4. AutoCompoundVault Harvest (using AutoVault's own TVL share)
      if (v.autoTotalSupply > 0n && v.coreTotalSupply > 0n && staticTargets.has(v.autoVault.toLowerCase())) {
        const autoCoreShares = (v.autoTotalSupply * v.autoSharePriceX18) / 10n ** 18n;
        const autoTvlUsdX18 = (v.tvlUsdX18 * autoCoreShares) / v.coreTotalSupply;
        if (autoTvlUsdX18 >= minActiveTvlUsd) {
          const autoOpt = computeOptimalHarvestAero(
            autoTvlUsdX18,
            ethPriceUsdX18,
            v.aeroPriceUsdX18 > 0n ? v.aeroPriceUsdX18 : aeroPriceUsdX18,
            gasPriceWei,
            1_900_000,
            3.0
          );
          const effMinHarvestAero = fixedHarvestAero ?? autoOpt.thresholdWei;
          if (v.canHarvest && v.harvestableAero >= effMinHarvestAero) {
            console.log(
              `   -> Actionable Auto-Compound! Harvestable: ${Number(formatEther(v.harvestableAero)).toFixed(
                2
              )} AERO >= optimal ${autoOpt.targetAero.toFixed(2)} AERO ($${autoOpt.targetUsd.toFixed(2)})`
            );
            const harvOk = await executeTx(
              `HarvestAero ${v.vaultSymbol}`,
              v.autoVault,
              AUTO_VAULT_KEEPER_ABI,
              "harvestAero",
              [zeroAddress, "0x"]
            );
            if (!harvOk) {
              await executeTx(
                `PokeHarvestAuction ${v.vaultSymbol}`,
                v.autoVault,
                AUTO_VAULT_KEEPER_ABI,
                "pokeHarvestAuction"
              );
            }
          }
        }
      }

      // 5. Staging NFT Consolidation (Gas-optimal: >=5% of vault or 24h AERO yield >= 2x tx gas)
      if (v.canConsolidate) {
        const vaultUsd = Number(formatEther(v.tvlUsdX18));
        const stgShare = v.liqBase > 0n ? Number(v.liqStaging) / Number(v.liqBase) : 1;
        const stgUsd = vaultUsd * stgShare;
        const consGasUsd = estimateTxGasUsd(gasPriceWei, ethPriceUsdX18, 1_500_000, 0.035);
        const exp24hAeroUsd = stgUsd * (Number(v.aeroAprBps) / 10_000) * (1 / 365);
        if (stgShare >= 0.05 || exp24hAeroUsd >= consGasUsd * 2) {
          console.log(
            `   -> Actionable Staging Consolidation ($${stgUsd.toFixed(2)} staging, ${(stgShare * 100).toFixed(
              1
            )}% of vault)`
          );
          await executeTx(`ConsolidateStaging ${v.vaultSymbol}`, v.coreVault, coreAbi, "consolidateStaging");
        }
      }
    }

    // 6. Freevert v3 Dual Meta-Vaults (`fvMETA-USDC` 5-slot + `fvMETA-ETHBTC` 4-slot)
    if (v3UsdcPack) {
      const [s, ethVol, btcVol] = v3UsdcPack;
      const ethSig = (Math.sqrt(Number(s.ethEwmaVarBps) / 10_000) * 100).toFixed(0);
      const btcSig = (Math.sqrt(Number(s.btcEwmaVarBps) / 10_000) * 100).toFixed(0);
      await runV3MetaVault(
        {
          kind: "UsdcMetaVault",
          address: usdcMetaVault,
          abi: USDC_META_VAULT_V3_KEEPER_ABI,
          labels: V3_USDC_META_LABELS,
          wideSlotIndices: new Set([4]),
          estCompoundGas: 2_200_000,
          estRotateGas: 3_800_000,
          activeIndex: Number(s.activeIndex),
          activeCoreVault: s.activeCoreVault,
          totalSupply: s.totalSupply,
          tvlUsdX18: s.tvlUsdX18,
          currentLiveAprBps: Number(s.currentLiveAprBps),
          currentNetAprBps: Number(s.currentNetAprBps),
          candidateGrossAprs: s.candidateVaultsAprBps.map((x) => Number(x)),
          candidateLvrBps: s.candidateVaultsLvrBps.map((x) => Number(x)),
          candidateNetAprs: s.candidateVaultsNetAprBps.map((x) => Number(x)),
          candidateEligible: [...s.candidateEligible],
          candidateCoreVaults: [...s.candidateCoreVaults],
          canRotateNow: s.canRotateNow,
          recommendedTargetIndex: Number(s.recommendedTargetIndex),
          rotationReason: s.rotationReason,
          lastRotationAt: Number(s.lastRotationAt),
          pendingAero: s.pendingAero,
          volSummary: `Vol(ETH:${ethSig}%,BTC:${btcSig}%)`,
          minStoredVolUpdatedAt: Math.min(Number(ethVol[2]), Number(btcVol[2]))
        },
        blockTimestamp,
        gasPriceWei,
        ethPriceUsdX18,
        aeroPriceUsdX18,
        summaryByCore,
        rebalancedCoresThisTick
      );
    }

    if (v3EthBtcPack) {
      const [s, ebVol] = v3EthBtcPack;
      const ebSig = (Math.sqrt(Number(s.ethBtcEwmaVarBps) / 10_000) * 100).toFixed(0);
      await runV3MetaVault(
        {
          kind: "EthBtcMetaVault",
          address: ethBtcMetaVault,
          abi: ETH_BTC_META_VAULT_V3_KEEPER_ABI,
          labels: V3_ETHBTC_META_LABELS,
          wideSlotIndices: new Set([2, 3]),
          estCompoundGas: 1_600_000, // 1-hop AERO -> WETH compound
          estRotateGas: 3_200_000,
          activeIndex: Number(s.activeIndex),
          activeCoreVault: s.activeCoreVault,
          totalSupply: s.totalSupply,
          tvlUsdX18: s.tvlUsdX18,
          currentLiveAprBps: Number(s.currentLiveAprBps),
          currentNetAprBps: Number(s.currentNetAprBps),
          candidateGrossAprs: s.candidateVaultsAprBps.map((x) => Number(x)),
          candidateLvrBps: s.candidateVaultsLvrBps.map((x) => Number(x)),
          candidateNetAprs: s.candidateVaultsNetAprBps.map((x) => Number(x)),
          candidateEligible: [...s.candidateEligible],
          candidateCoreVaults: [...s.candidateCoreVaults],
          canRotateNow: s.canRotateNow,
          recommendedTargetIndex: Number(s.recommendedTargetIndex),
          rotationReason: s.rotationReason,
          lastRotationAt: Number(s.lastRotationAt),
          pendingAero: s.pendingAero,
          volSummary: `Vol(ETH/BTC:${ebSig}%)`,
          minStoredVolUpdatedAt: Number(ebVol[2])
        },
        blockTimestamp,
        gasPriceWei,
        ethPriceUsdX18,
        aeroPriceUsdX18,
        summaryByCore,
        rebalancedCoresThisTick
      );
    }

    // 7. Legacy v2.2.1 UsdcMetaVault Radar & Rotation (preserved verbatim for backward compatibility)
    if (v2Snap) {
      const snap = v2Snap;
      const metaVault = usdcMetaVault;
      const metaLower = metaVault.toLowerCase();
      const metaIsActive = snap.tvlUsdX18 >= minActiveTvlUsd;
      const curIdx = Number(snap.activeIndex);
      const activeSummary = summaryByCore.get(snap.activeCoreVault.toLowerCase());

      let rotationBlockedByStream = false;
      let metaWalletAero = 0n;
      if (metaIsActive) {
        try {
          const [stream, walletAero] = await Promise.all([
            publicClient.readContract({
              address: snap.activeCoreVault,
              abi: CORE_VAULT_KEEPER_ABI,
              functionName: "getAeroStreamState"
            }),
            publicClient.readContract({
              address: AERO_BASE,
              abi: ERC20_BALANCE_ABI,
              functionName: "balanceOf",
              args: [metaVault]
            })
          ]);
          metaWalletAero = walletAero;

          if (stream.hadLockedDeposit && !(activeSummary?.isLockupActive ?? true)) {
            console.log(
              `   -> [P0 FLUSH] Active core has hadLockedDeposit=true after lockup; flushing via permissionless claimRewards()!`
            );
            const flushRecipient = account?.address ?? zeroAddress;
            if (flushRecipient !== zeroAddress) {
              await executeTx(
                `FlushLockedAeroStream ${V2_META_CANDIDATE_LABELS[curIdx]}`,
                snap.activeCoreVault,
                CORE_VAULT_KEEPER_ABI,
                "claimRewards",
                [flushRecipient]
              );
            }
          }
          if (stream.hadLockedDeposit || stream.unstreamedAero > parseEther("1")) {
            rotationBlockedByStream = true;
            console.log(
              `   -> [P0 GUARD] Rotation paused while active core has hadLockedDeposit=${stream.hadLockedDeposit} / unstreamedAero=${Number(
                formatEther(stream.unstreamedAero)
              ).toFixed(2)}`
            );
          }
        } catch (err) {
          console.warn(
            "   -> [WARN] Failed reading activeCore stream / MetaVault wallet AERO:",
            err instanceof Error ? err.message : String(err)
          );
        }
      }

      const metaTvl = Number(formatEther(snap.tvlUsdX18)).toFixed(2);
      const curApr = (Number(snap.currentLiveAprBps) / 100).toFixed(2);
      const recIdx = Number(snap.recommendedTargetIndex);
      const recApr = (Number(snap.candidateVaultsAprBps[recIdx] ?? 0n) / 100).toFixed(2);
      const rawAprBps = snap.candidateVaultsAprBps.map((x) => Number(x));

      const yieldStates: number[] = [0, 1, 2, 3, 4].map((idx) => {
        const addr = snap.candidateCoreVaults[idx]?.toLowerCase() ?? "";
        return Number(summaryByCore.get(addr)?.yieldState ?? 0);
      });
      const effectiveAprBps = rawAprBps.map((raw, idx) => {
        if (idx >= 4 || idx === curIdx) return raw;
        const addr = snap.candidateCoreVaults[idx]?.toLowerCase() ?? "";
        const sum = summaryByCore.get(addr);
        if (sum && sum.yieldState === 1) {
          return Math.min(raw, Number(sum.feeAprBps));
        }
        return raw;
      });

      const leaderboard = rawAprBps
        .map((bps, idx) => {
          const eff = effectiveAprBps[idx] ?? bps;
          const clampedNote =
            eff !== bps ? `->eff:${(eff / 100).toFixed(1)}%(FEE)` : yieldStates[idx] === 1 ? "(FEE)" : "";
          return `${idx}:${V2_META_CANDIDATE_LABELS[idx]}=${(bps / 100).toFixed(1)}%${clampedNote}${
            snap.candidateEligible[idx] ? "" : "(excluded)"
          }`;
        })
        .join(" | ");

      const metaOpt = computeOptimalHarvestAero(
        snap.tvlUsdX18,
        ethPriceUsdX18,
        aeroPriceUsdX18,
        gasPriceWei,
        2_200_000,
        4.0
      );
      const effMetaCompoundAero = fixedMetaCompoundAero ?? metaOpt.thresholdWei;
      const pendStr = Number(formatEther(snap.pendingAero)).toFixed(2);
      const targetStr = Number(formatEther(effMetaCompoundAero)).toFixed(1);

      console.log(
        ` ★ [UsdcMetaVault v2] Active=${V2_META_CANDIDATE_LABELS[curIdx]} (${curApr}%${
          yieldStates[curIdx] === 1 ? " FEE" : ""
        }) | TVL=$${metaTvl} | AERO=${pendStr}/${targetStr} (wallet=${Number(
          formatEther(metaWalletAero)
        ).toFixed(2)}) | Best=${V2_META_CANDIDATE_LABELS[recIdx]} (${recApr}%) | Ready=${
          snap.canRotateNow
        } (${snap.rotationReason})`
      );
      console.log(`   15m Radar: ${leaderboard}`);

      const nowSec = blockTimestamp;
      const stateShort = metaVault.slice(2, 10).toLowerCase();
      const stateFile = path.resolve(__dirname, `../.rotation-state-${stateShort}.json`);
      const legacyGuardFile = path.resolve(__dirname, `../.rotation-guard-${stateShort}.json`);

      let st: RotationEmaState | null = null;
      try {
        if (fs.existsSync(stateFile)) {
          const parsed = JSON.parse(fs.readFileSync(stateFile, "utf8")) as RotationEmaState;
          const pendingValid =
            parsed.pending === null ||
            (typeof parsed.pending === "object" &&
              Number.isInteger(parsed.pending.targetIdx) &&
              parsed.pending.targetIdx >= 0 &&
              parsed.pending.targetIdx < 4 &&
              Number.isFinite(parsed.pending.sinceSec) &&
              Number.isFinite(parsed.pending.lastOkSec));
          if (
            parsed &&
            Number.isFinite(parsed.updatedAtSec) &&
            Number.isFinite(parsed.warmSinceSec) &&
            Array.isArray(parsed.ema) &&
            parsed.ema.length === 5 &&
            parsed.ema.every((x) => Number.isFinite(x)) &&
            pendingValid
          ) {
            st = parsed;
          }
        }
      } catch {}

      const dtSec = st ? nowSec - st.updatedAtSec : -1;
      if (!st || dtSec > 1_800 || dtSec < 0) {
        st = {
          updatedAtSec: nowSec,
          warmSinceSec: nowSec,
          ema: effectiveAprBps.slice(),
          pending: null,
          lastActiveIdx: curIdx,
          lastYieldStates: yieldStates.slice()
        };
      } else {
        const prevActive = st.lastActiveIdx;
        const prevYieldStates = st.lastYieldStates;
        if (dtSec > 0) {
          const alpha = 1 - Math.pow(0.5, dtSec / (rotEmaHalfLifeMin * 60));
          st.ema = st.ema.map((e, k) => {
            const flippedYield =
              Array.isArray(prevYieldStates) && prevYieldStates[k] !== undefined && prevYieldStates[k] !== yieldStates[k];
            const flippedActive = prevActive !== undefined && prevActive !== curIdx && (k === curIdx || k === prevActive);
            if (flippedYield || flippedActive) return effectiveAprBps[k];
            return e + alpha * (effectiveAprBps[k] - e);
          });
          st.updatedAtSec = nowSec;
        }
        st.lastActiveIdx = curIdx;
        st.lastYieldStates = yieldStates.slice();
      }

      const saveRotState = () => {
        if (dryRun) return;
        try {
          const tmpFile = `${stateFile}.tmp.${process.pid}`;
          fs.writeFileSync(tmpFile, JSON.stringify(st));
          fs.renameSync(tmpFile, stateFile);
          if (fs.existsSync(legacyGuardFile)) fs.unlinkSync(legacyGuardFile);
        } catch {}
      };

      const emaLeaderboard = st.ema
        .slice(0, 4)
        .map((bps, idx) => `${idx}:${V2_META_CANDIDATE_LABELS[idx]}=${(bps / 100).toFixed(1)}%`)
        .join(" | ");
      console.log(`   EMA${rotEmaHalfLifeMin} Radar: ${emaLeaderboard}`);

      if (!metaIsActive) {
        saveRotState();
        return;
      }

      const curEma = st.ema[curIdx] ?? 0;
      const curRaw = rawAprBps[curIdx] ?? 0;
      const elapsedSec = Math.max(0, nowSec - Number(snap.lastRotationAt));
      const warmElapsedSec = Math.max(0, nowSec - st.warmSinceSec);
      const pairGroup = (i: number) => (i <= 1 ? 1 : i <= 3 ? 2 : 3);

      let chosenIdx: number | null = null;
      let skipReason = "";

      if (rotationBlockedByStream) {
        skipReason = "Active core has unstreamed/locked-deposit AERO (waiting for stream flush)";
      } else if (warmElapsedSec < rotWarmupSec) {
        skipReason = `EMA${rotEmaHalfLifeMin} warming up (${Math.floor(warmElapsedSec / 60)}m / ${Math.round(
          rotWarmupSec / 60
        )}m)`;
      } else {
        const metaUsdNum = Math.max(1, Number(formatEther(snap.tvlUsdX18)));
        const rotGasUsd = estimateTxGasUsd(gasPriceWei, ethPriceUsdX18, 3_800_000, 0.055);
        const gasBps = (rotGasUsd / metaUsdNum) * 10_000;

        const candidates = [0, 1, 2, 3]
          .filter((i) => i !== curIdx && snap.candidateEligible[i])
          .sort((a, b) => (st!.ema[b] ?? 0) - (st!.ema[a] ?? 0));

        for (const c of candidates) {
          const backoffKey = `${metaLower}:${c}`;
          const backoffUntil = rotateBackoffUntil.get(backoffKey) ?? 0;
          if (nowSec < backoffUntil) {
            if (!skipReason) {
              skipReason = `${V2_META_CANDIDATE_LABELS[c]} in failure backoff (${Math.ceil(
                (backoffUntil - nowSec) / 60
              )}m left)`;
            }
            continue;
          }

          const candEma = st.ema[c] ?? 0;
          const emaSpread = candEma - curEma;
          if (emaSpread <= 0) continue;

          const candCoreAddr = snap.candidateCoreVaults[c]?.toLowerCase() ?? "";
          const candSummary = summaryByCore.get(candCoreAddr);
          if (candSummary && !candSummary.inRange && !rebalancedCoresThisTick.has(candCoreAddr)) {
            if (!skipReason) {
              skipReason = `${V2_META_CANDIDATE_LABELS[c]} range out-of-bounds (awaiting rebalance)`;
            }
            continue;
          }

          const rawSpread = (rawAprBps[c] ?? 0) - curRaw;
          const emaRatio = curEma > 0 ? candEma / curEma : Number.POSITIVE_INFINITY;
          const isTwin = pairGroup(curIdx) === pairGroup(c);

          if (isTwin) {
            const paybackTwinBps = Math.ceil((twinFrictionBps + gasBps) * (8760 / twinPaybackHours));
            const needTwinBps = Math.max(1_500, twinMinSpreadBps, paybackTwinBps);
            const reqWaitSec = Math.max(900, twinMinWaitSec);
            if (elapsedSec >= reqWaitSec && emaRatio >= twinMinRatio && emaSpread >= needTwinBps && rawSpread >= 1_500) {
              chosenIdx = c;
              break;
            } else if (!skipReason) {
              skipReason = `Twin EMA guard (${V2_META_CANDIDATE_LABELS[c]} ${emaRatio.toFixed(2)}x / +${(
                emaSpread / 100
              ).toFixed(1)}% EMA)`;
            }
          } else {
            const onChainFloorBps = elapsedSec >= 7_200 ? 7_500 : 15_000;
            const paybackCrossBps = Math.ceil((crossFrictionBps + gasBps) * (8760 / crossPaybackHours));
            const needCrossBps = Math.max(onChainFloorBps, paybackCrossBps);
            if (
              elapsedSec >= crossMinWaitSec &&
              emaRatio >= crossMinRatio &&
              emaSpread >= needCrossBps &&
              rawSpread >= onChainFloorBps
            ) {
              chosenIdx = c;
              break;
            } else if (!skipReason) {
              skipReason = `Cross EMA guard (${V2_META_CANDIDATE_LABELS[c]} ${emaRatio.toFixed(2)}x / +${(
                emaSpread / 100
              ).toFixed(1)}% EMA)`;
            }
          }
        }
      }

      if (chosenIdx === null) {
        st.pending = null;
      } else if (!st.pending || st.pending.targetIdx !== chosenIdx || nowSec - st.pending.lastOkSec > 180) {
        st.pending = { targetIdx: chosenIdx, sinceSec: nowSec, lastOkSec: nowSec };
      } else {
        st.pending.lastOkSec = nowSec;
      }

      let rotatedThisTick = false;
      if (st.pending) {
        const qualSec = Math.max(0, nowSec - st.pending.sinceSec);
        const tgtIdx = st.pending.targetIdx;
        const fmtDur = (s: number) => `${Math.floor(s / 60)}m${String(s % 60).padStart(2, "0")}s`;

        if (qualSec >= rotConfirmSec && snap.canRotateNow) {
          const rotOk = await executeTx(
            `MetaVault v2 Rotate -> ${V2_META_CANDIDATE_LABELS[tgtIdx]}`,
            metaVault,
            USDC_META_VAULT_KEEPER_ABI,
            "rotate",
            [tgtIdx]
          );
          const backoffKey = `${metaLower}:${tgtIdx}`;
          if (rotOk) {
            rotatedThisTick = true;
            st.pending = null;
            rotateFailCounts.delete(backoffKey);
            rotateBackoffUntil.delete(backoffKey);
          } else {
            const fails = (rotateFailCounts.get(backoffKey) ?? 0) + 1;
            rotateFailCounts.set(backoffKey, fails);
            if (fails >= 2) {
              st.pending = null;
              rotateFailCounts.delete(backoffKey);
              rotateBackoffUntil.set(backoffKey, nowSec + 300);
            }
          }
        } else {
          console.log(
            `   -> Pending v2 -> ${V2_META_CANDIDATE_LABELS[tgtIdx]} (${fmtDur(qualSec)} / ${fmtDur(rotConfirmSec)})`
          );
        }
      } else if (snap.canRotateNow || skipReason) {
        console.log(`   -> Holding v2 position (${skipReason || "Active pool leads EMA radar"})`);
      }

      saveRotState();

      const hasWalletAeroToSweep = metaWalletAero >= parseEther("0.5");
      const shouldNormalCompound = !st.pending && snap.pendingAero >= effMetaCompoundAero;
      if (!rotatedThisTick && (hasWalletAeroToSweep || shouldNormalCompound)) {
        await executeTx(`MetaVault v2 CompoundAero`, metaVault, USDC_META_VAULT_KEEPER_ABI, "compoundAero");
      }
    }
  };

  let lastKnownEthUsdX18 = 0n;
  let lastKnownAeroUsdX18 = 0n;

  const runV4Tick = createV4KeeperRunner({
    publicClient,
    executeTx,
    account,
    dryRun,
    minActiveTvlUsd,
    fixedMetaCompoundAero,
    v4RotConfirmSec,
    v4PokeFeesIntervalSec,
    v4AllowFeeModeSwitch,
    estimateTxGasUsd,
    computeOptimalHarvestAero
  });

  const runTick = async () => {
    const [latestBlock, gasPriceWei] = await Promise.all([
      publicClient.getBlock(),
      publicClient.getGasPrice()
    ]);
    const blockNumber = latestBlock.number;
    const blockTimestamp = Number(latestBlock.timestamp);
    // [H-04] Isolate legacy v3/v2 registries so an RPC/lens hiccup NEVER aborts v4 + Self-Repay!
    for (const reg of registries) {
      try {
        await runSingleRegistry(blockNumber, blockTimestamp, gasPriceWei, reg);
      } catch (err) {
        console.warn(
          `[WARN] Registry ${reg.tag}/${reg.version} tick failed (continuing to v4):`,
          err instanceof Error ? err.message : String(err)
        );
      }
    }
    if (isMainnet && scanV4) {
      try {
        await runV4Tick(blockNumber, blockTimestamp, gasPriceWei, lastKnownEthUsdX18, lastKnownAeroUsdX18);
      } catch (err) {
        console.error(
          `[WARN] v4/Self-Repay tick error:`,
          err instanceof Error ? err.message : String(err)
        );
      }
    }
  };

  try {
    if (doubleTick) {
      await runTick();
      await new Promise((r) => setTimeout(r, 28_000));
      await runTick();
      return;
    }

    do {
      try {
        await runTick();
      } catch (err) {
        console.error(
          `[TICK ERROR] Recovering on next poll:`,
          err instanceof Error ? err.message : String(err)
        );
      }
      if (!runOnce && !shuttingDown) {
        await new Promise((r) => setTimeout(r, pollIntervalMs));
      }
    } while (!runOnce && !shuttingDown);
  } finally {
    await shutdown();
  }
}

main().catch((err) => {
  console.error("Keeper fatal error:", err);
  process.exit(1);
});
