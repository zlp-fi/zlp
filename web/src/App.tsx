import React, { useCallback, useEffect, useMemo, useState } from "react";
import { type Address, encodeFunctionData, isAddress, maxUint256, zeroAddress } from "viem";
import { base } from "viem/chains";
import { useAccount, useConnect, useDisconnect, useSwitchChain, useWalletClient } from "wagmi";
import {
  Activity,
  Calculator,
  CheckCircle2,
  Compass,
  ExternalLink,
  Eye,
  Fingerprint,
  LockOpen,
  PieChart,
  RefreshCw,
  Server,
  ShieldCheck,
  Sparkles,
  Terminal,
  Wallet,
  Zap
} from "lucide-react";

import {
  AUTO_VAULT_ABI,
  CORE_VAULT_ABI,
  ERC20_ABI,
  ETH_BTC_META_VAULT_V3_ABI,
  ETH_BTC_META_VAULT_V4_ABI,
  USDC_META_VAULT_ABI,
  USDC_META_VAULT_V3_ABI,
  USDC_META_VAULT_V4_ABI,
  VAULT_FACTORY_ABI,
  VAULT_FACTORY_V3_ABI,
  VAULT_LENS_ABI,
  VAULT_ROUTER_ABI
} from "./config/abis";
import { fetchZlpV4State } from "./utils/v4Reader";
import localDeploy from "./config/deployments.json";
import {
  ANVIL_DEV_ACCOUNT,
  DEV_LOCAL_FORK_ENABLED,
  type ProtocolConnectionSettings,
  type ProtocolRelease,
  USDC_BASE,
  WETH_BASE,
  buildLocalDevWalletClient,
  buildPublicClient,
  hasCustomContractOverrides,
  loadConnectionSettings,
  switchProtocolRelease
} from "./config/network";
import {
  type VaultSummaryData,
  formatApr,
  formatSignedApr,
  formatSignedUsd,
  formatUsd,
  shortAddr
} from "./utils/format";
import {
  type EthBtcSnapshotData,
  type MetaVaultHistorySummary,
  type MetaVaultSnapshotData,
  computeUserMetaPerformance,
  fetchEthBtcMetaVaultHistory,
  fetchMetaVaultHistory
} from "./utils/metaVaultHistory";
import {
  type UserVaultPerformance,
  type VaultHistorySummary,
  computeUserVaultPerformance,
  fetchVaultHistorySummary
} from "./utils/vaultHistory";

import { FreevertLogo } from "./components/FreevertLogo";
import { CommandDeckHero } from "./components/CommandDeckHero";
import { AutopilotCinema } from "./components/AutopilotCinema";
import { AutopilotLab } from "./components/AutopilotLab";
import { LiveProofAndCalculator } from "./components/LiveProofAndCalculator";
import { MetaVaultHeroCard } from "./components/MetaVaultHeroCard";
import { EthBtcMetaVaultHeroCard } from "./components/EthBtcMetaVaultHeroCard";
import { LiveRegimeProofChart } from "./components/LiveRegimeProofChart";
import { PortfolioDashboard } from "./components/PortfolioDashboard";
import { VaultCard } from "./components/VaultCard";
import { VaultActionModal } from "./components/VaultActionModal";
import { VaultDetailView } from "./components/VaultDetailView";
import { CreateVaultWizard } from "./components/CreateVaultWizard";
import { DecentralizationModal } from "./components/DecentralizationModal";
import { SelfRepayingLoansTab } from "./components/SelfRepayingLoansTab";
import { FiatRampModal, type FiatRampTab } from "./components/FiatRampModal";
import type { RampAsset } from "./utils/coinbaseRamp";
import {
  type BatchCall,
  type SmartWalletCapabilities,
  detectSmartWalletCapabilities,
  tryExecuteSmartWalletBatch
} from "./utils/smartWalletBatch";

type ActiveNav = "portfolio" | "flagships" | "loans" | "calculator" | "explore";

function readInitialVaultFromHash(): Address | null {
  if (typeof window === "undefined") return null;
  const m = window.location.hash.match(/vault=(0x[0-9a-fA-F]{40})/);
  if (m && isAddress(m[1])) return m[1] as Address;
  return null;
}

function readInitialNavFromHash(): ActiveNav {
  if (typeof window === "undefined") return "flagships";
  // [Fiat Rails Quirk #11] Coinbase Offramp return uses query params (?offramp_return=1&ref=...)
  // because bank / OAuth redirects strip #hash fragments. Auto-open Self-Repaying Loans!
  const search = new URLSearchParams(window.location.search);
  if (search.get("offramp_return") === "1") return "loans";
  if (window.location.hash.includes("loans")) return "loans";
  if (window.location.hash.includes("portfolio")) return "portfolio";
  if (window.location.hash.includes("calculator")) return "calculator";
  if (window.location.hash.includes("explore")) return "explore";
  return "flagships";
}

export const App: React.FC = () => {
  const [settings, setSettings] = useState<ProtocolConnectionSettings>(() =>
    loadConnectionSettings()
  );
  const [activeNav, setActiveNav] = useState<ActiveNav>(() => readInitialNavFromHash());
  const [selectedDetailVaultAddr, setSelectedDetailVaultAddr] = useState<Address | null>(
    () => readInitialVaultFromHash()
  );
  const [searchQuery, setSearchQuery] = useState("");
  const [useLocalDevSigner, setUseLocalDevSigner] = useState<boolean>(
    () => DEV_LOCAL_FORK_ENABLED && loadConnectionSettings().mode === "local-fork"
  );
  const [watchedAddress, setWatchedAddress] = useState<Address | null>(null);

  const {
    address: wagmiAddress,
    isConnected: wagmiConnected,
    chainId: wagmiChainId,
    connector: activeConnector
  } = useAccount();
  const { connectors, connect } = useConnect();
  const { disconnect } = useDisconnect();
  const { switchChainAsync } = useSwitchChain();
  const { data: wagmiWalletClient } = useWalletClient();

  const effectiveAddress: Address | undefined =
    DEV_LOCAL_FORK_ENABLED && useLocalDevSigner && ANVIL_DEV_ACCOUNT
      ? ANVIL_DEV_ACCOUNT.address
      : wagmiAddress;
  const isConnected = Boolean(effectiveAddress);

  const [smartWalletCaps, setSmartWalletCaps] = useState<SmartWalletCapabilities>({
    supportsBatching: false,
    supportsPaymaster: false,
    isSmartWallet: false,
    paymasterConfigured: false,
    gaslessActive: false,
    paymasterUrl: null
  });

  useEffect(() => {
    let cancelled = false;
    if (DEV_LOCAL_FORK_ENABLED && useLocalDevSigner) {
      setSmartWalletCaps({
        supportsBatching: false,
        supportsPaymaster: false,
        isSmartWallet: false,
        paymasterConfigured: false,
        gaslessActive: false,
        paymasterUrl: null
      });
      return;
    }
    void detectSmartWalletCapabilities(effectiveAddress, activeConnector?.id).then((caps) => {
      if (!cancelled) setSmartWalletCaps(caps);
    });
    return () => {
      cancelled = true;
    };
  }, [effectiveAddress, activeConnector?.id, useLocalDevSigner]);

  const passkeyConnector = useMemo(
    () =>
      connectors.find(
        (c) =>
          c.id === "coinbaseWalletSDK" ||
          c.id === "coinbaseWallet" ||
          c.type === "coinbaseWallet"
      ),
    [connectors]
  );

  const browserConnectors = useMemo(
    () => connectors.filter((c) => c.uid !== passkeyConnector?.uid),
    [connectors, passkeyConnector]
  );

  const handleConnectPasskey = useCallback(() => {
    if (!passkeyConnector) {
      setShowWalletMenu(true);
      return;
    }
    setUseLocalDevSigner(false);
    setWatchedAddress(null);
    connect({ connector: passkeyConnector });
    setShowWalletMenu(false);
  }, [passkeyConnector, connect]);

  const [globalFiatModal, setGlobalFiatModal] = useState<{
    open: boolean;
    tab: FiatRampTab;
    asset: RampAsset;
    usdAmount: string;
    cryptoAmount: string;
    preferWethUnwrap: boolean;
    returnRef: string | null;
  }>({
    open: false,
    tab: "fund",
    asset: "USDC",
    usdAmount: "",
    cryptoAmount: "",
    preferWethUnwrap: false,
    returnRef: null
  });

  const openGlobalFiatModal = useCallback(
    (opts: {
      tab: FiatRampTab;
      asset?: RampAsset;
      usdAmount?: string;
      cryptoAmount?: string;
      preferWethUnwrap?: boolean;
      returnRef?: string | null;
    }) => {
      setGlobalFiatModal({
        open: true,
        tab: opts.tab,
        asset: opts.asset ?? "USDC",
        usdAmount: opts.usdAmount ?? "",
        cryptoAmount: opts.cryptoAmount ?? "",
        preferWethUnwrap: opts.preferWethUnwrap ?? false,
        returnRef: opts.returnRef ?? null
      });
    },
    []
  );

  const lensQueryAddress: Address = effectiveAddress ?? watchedAddress ?? zeroAddress;
  const hasActivePositionView = lensQueryAddress !== zeroAddress;

  const [vaults, setVaults] = useState<VaultSummaryData[]>([]);
  const [loadingVaults, setLoadingVaults] = useState<boolean>(true);
  const [rpcError, setRpcError] = useState<string | null>(null);
  const [latestBlock, setLatestBlock] = useState<bigint | null>(null);
  const [rpcLatencyMs, setRpcLatencyMs] = useState<number | null>(null);

  const [historyByVault, setHistoryByVault] = useState<
    Record<string, VaultHistorySummary>
  >({});
  const [metaSnap, setMetaSnap] = useState<MetaVaultSnapshotData | null>(null);
  const [metaHistory, setMetaHistory] = useState<MetaVaultHistorySummary | null>(null);
  const [ethBtcSnap, setEthBtcSnap] = useState<EthBtcSnapshotData | null>(null);
  const [ethBtcHistory, setEthBtcHistory] = useState<MetaVaultHistorySummary | null>(null);
  const [loadingHistory, setLoadingHistory] = useState<boolean>(false);

  const [busyAction, setBusyAction] = useState<string | null>(null);
  const [txBanner, setTxBanner] = useState<{ type: "ok" | "err"; msg: string } | null>(
    null
  );

  const [modalState, setModalState] = useState<{
    coreVault: Address;
    tab: "deposit" | "withdraw" | "keeper";
  } | null>(null);
  const [showSettingsModal, setShowSettingsModal] = useState(false);
  const [showWalletMenu, setShowWalletMenu] = useState(false);

  const publicClient = useMemo(() => buildPublicClient(settings), [settings]);

  // Sync URL hash for Permaweb / IPFS bookmarkable Detailed Vault View & Portfolio View
  const selectDetailVault = useCallback(
    (addr: Address | null) => {
      setSelectedDetailVaultAddr(addr);
      if (typeof window !== "undefined") {
        const relSuffix = settings.release === "v4" ? "" : `&${settings.release}`;
        if (addr) {
          window.history.replaceState(null, "", `#vault=${addr}${relSuffix}`);
          window.scrollTo({ top: 0, behavior: "smooth" });
        } else {
          window.history.replaceState(
            null,
            "",
            relSuffix
              ? `#${settings.release}`
              : window.location.pathname + window.location.search
          );
        }
      }
    },
    [settings.release]
  );

  const switchNav = useCallback(
    (nav: ActiveNav) => {
      setSelectedDetailVaultAddr(null);
      setActiveNav(nav);
      if (typeof window !== "undefined") {
        const relSuffix = settings.release === "v4" ? "" : `&${settings.release}`;
        window.history.replaceState(
          null,
          "",
          nav === "flagships" && !relSuffix
            ? window.location.pathname + window.location.search
            : `#${nav}${relSuffix}`
        );
        window.scrollTo(0, 0);
      }
    },
    [settings.release]
  );

  const handleSwitchRelease = useCallback(
    (rel: ProtocolRelease) => {
      if (rel === settings.release) return;
      setSelectedDetailVaultAddr(null);
      setLoadingVaults(true);
      setVaults([]);
      setMetaSnap(null);
      setEthBtcSnap(null);
      setHistoryByVault({});
      setMetaHistory(null);
      setEthBtcHistory(null);
      const next = switchProtocolRelease(rel);
      setSettings(next);
      if (typeof window !== "undefined") {
        const relSuffix = rel === "v4" ? "" : `&${rel}`;
        window.history.replaceState(
          null,
          "",
          activeNav === "flagships" && !relSuffix
            ? window.location.pathname + window.location.search
            : `#${activeNav}${relSuffix}`
        );
      }
    },
    [settings.release, activeNav]
  );

  const fetchSummaries = useCallback(async () => {
    const t0 = performance.now();
    if (settings.release === "v4") {
      try {
        const res = await fetchZlpV4State(publicClient, settings, lensQueryAddress);
        setLatestBlock(res.blockNumber);
        setRpcLatencyMs(Math.round(performance.now() - t0));
        setVaults(res.vaults);
        setMetaSnap(res.metaSnap);
        setEthBtcSnap(res.ethBtcSnap);
        setRpcError(null);
      } catch (err: any) {
        setRpcError(err?.shortMessage || err?.message || "Unable to reach Base RPC");
      } finally {
        setLoadingVaults(false);
      }
      return;
    }

    if (settings.factory === zeroAddress || settings.lens === zeroAddress) {
      setVaults([]);
      setLoadingVaults(false);
      return;
    }
    const isV3 = settings.release === "v3";
    try {
      const [blk, rawSummaries, rawMetaSnap, rawEthBtcSnap] = await Promise.all([
        publicClient.getBlockNumber(),
        isV3
          ? publicClient.readContract({
              address: settings.lens,
              abi: VAULT_LENS_ABI,
              functionName: "getVaultSummaries",
              args: [settings.factory, 0n, 32n, lensQueryAddress]
            })
          : publicClient.readContract({
              address: settings.lens,
              abi: VAULT_LENS_ABI,
              functionName: "getAllVaultSummaries",
              args: [settings.factory, lensQueryAddress]
            }),
        settings.metaVault !== zeroAddress
          ? publicClient
              .readContract({
                address: settings.metaVault,
                abi: isV3 ? USDC_META_VAULT_V3_ABI : USDC_META_VAULT_ABI,
                functionName: "getMetaVaultSnapshot",
                args: [lensQueryAddress]
              })
              .catch(() => null)
          : Promise.resolve(null),
        isV3 && settings.ethBtcMetaVault !== zeroAddress
          ? publicClient
              .readContract({
                address: settings.ethBtcMetaVault,
                abi: ETH_BTC_META_VAULT_V3_ABI,
                functionName: "getMetaVaultSnapshot",
                args: [lensQueryAddress]
              })
              .catch(() => null)
          : Promise.resolve(null)
      ]);
      setLatestBlock(blk);
      setRpcLatencyMs(Math.round(performance.now() - t0));
      setVaults(rawSummaries as unknown as VaultSummaryData[]);
      setMetaSnap((rawMetaSnap as unknown as MetaVaultSnapshotData) ?? null);
      setEthBtcSnap((rawEthBtcSnap as unknown as EthBtcSnapshotData) ?? null);
      setRpcError(null);
    } catch (err: any) {
      setRpcError(err?.shortMessage || err?.message || "Unable to reach Base RPC");
    } finally {
      setLoadingVaults(false);
    }
  }, [
    publicClient,
    settings,
    lensQueryAddress
  ]);

  const refreshHistories = useCallback(
    async (targetVaults: VaultSummaryData[], headBlock: bigint | null) => {
      if (targetVaults.length === 0) return;
      setLoadingHistory(true);
      try {
        const toScan = targetVaults.filter(
          (v) =>
            v.isSeeded ||
            (selectedDetailVaultAddr &&
              v.coreVault.toLowerCase() === selectedDetailVaultAddr.toLowerCase())
        );
        const [results, metaHistRes, ethBtcHistRes] = await Promise.all([
          Promise.allSettled(
            toScan.map((v) => fetchVaultHistorySummary(settings, v, headBlock))
          ),
          settings.metaVault !== zeroAddress
            ? fetchMetaVaultHistory(settings, settings.metaVault, headBlock).catch(
                () => null
              )
            : Promise.resolve(null),
          (settings.release === "v4" || settings.release === "v3") && settings.ethBtcMetaVault !== zeroAddress
            ? fetchEthBtcMetaVaultHistory(
                settings,
                settings.ethBtcMetaVault,
                headBlock
              ).catch(() => null)
            : Promise.resolve(null)
        ]);
        if (metaHistRes) {
          setMetaHistory(metaHistRes);
        }
        if (ethBtcHistRes) {
          setEthBtcHistory(ethBtcHistRes);
        }
        setHistoryByVault((prev) => {
          const next = { ...prev };
          results.forEach((res) => {
            if (res.status === "fulfilled") {
              next[res.value.coreVault.toLowerCase()] = res.value;
            }
          });
          // Populate empty summary for unseeded vaults so UI shows 0 cleanly
          targetVaults.forEach((v) => {
            const key = v.coreVault.toLowerCase();
            if (!v.isSeeded && !next[key]) {
              next[key] = {
                coreVault: v.coreVault,
                scannedFromBlock: headBlock ?? 0n,
                scannedToBlock: headBlock ?? 0n,
                totalRebalances: 0,
                totalHarvests: 0,
                totalConsolidations: 0,
                totalDeposits: 0,
                totalWithdrawals: 0,
                totalAeroCompounded: 0n,
                totalAeroClaimedRaw: 0n,
                activities: []
              };
            }
          });
          return next;
        });
      } finally {
        setLoadingHistory(false);
      }
    },
    [settings, selectedDetailVaultAddr]
  );

  useEffect(() => {
    fetchSummaries();
    const id = setInterval(() => {
      if (typeof document !== "undefined" && document.hidden) return;
      void fetchSummaries();
    }, 12_000);
    return () => clearInterval(id);
  }, [fetchSummaries]);

  // Trigger history scan when vaults first load or detail view changes, and refresh every 36s
  const vaultKeysSig = useMemo(
    () => vaults.map((v) => `${v.coreVault}:${v.isSeeded}`).join(","),
    [vaults]
  );

  useEffect(() => {
    if (vaults.length === 0) return;
    refreshHistories(vaults, latestBlock);
    const id = setInterval(() => {
      if (typeof document !== "undefined" && document.hidden) return;
      void refreshHistories(vaults, null);
    }, 36_000);
    return () => clearInterval(id);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [vaultKeysSig, selectedDetailVaultAddr, settings.mode, settings.customRpc]);

  const ensureBaseChain = useCallback(async () => {
    if (DEV_LOCAL_FORK_ENABLED && useLocalDevSigner) return;
    if (wagmiChainId !== undefined && wagmiChainId !== base.id) {
      if (switchChainAsync) {
        await switchChainAsync({ chainId: base.id });
      } else {
        throw new Error("Please switch your wallet to Base Mainnet (Chain ID 8453).");
      }
    }
  }, [useLocalDevSigner, wagmiChainId, switchChainAsync]);

  const getActiveWalletClient = useCallback(() => {
    if (DEV_LOCAL_FORK_ENABLED && useLocalDevSigner) {
      return buildLocalDevWalletClient(settings);
    }
    if (!wagmiWalletClient) {
      throw new Error("Wallet client not ready");
    }
    return wagmiWalletClient;
  }, [useLocalDevSigner, settings, wagmiWalletClient]);

  const ensureAllowance = useCallback(
    async (token: Address, spender: Address, requiredAmount: bigint): Promise<boolean> => {
      if (!effectiveAddress || requiredAmount === 0n) return true;
      try {
        await ensureBaseChain();
        const current = await publicClient.readContract({
          address: token,
          abi: ERC20_ABI,
          functionName: "allowance",
          args: [effectiveAddress, spender]
        });
        if (current < requiredAmount) {
          setBusyAction("Approving exact token amount…");
          setTxBanner(null);
          const wc = getActiveWalletClient();
          const hash = await wc.writeContract({
            account: effectiveAddress,
            address: token,
            abi: ERC20_ABI,
            functionName: "approve",
            args: [spender, requiredAmount]
          });
          const receipt = await publicClient.waitForTransactionReceipt({ hash });
          if (receipt.status !== "success") {
            throw new Error("Token approval reverted on-chain");
          }
        }
        return true;
      } catch (err: any) {
        setTxBanner({
          type: "err",
          msg: err?.shortMessage || err?.message || "Token approval cancelled or failed"
        });
        return false;
      } finally {
        setBusyAction(null);
      }
    },
    [effectiveAddress, publicClient, getActiveWalletClient, ensureBaseChain]
  );

  const runTx = useCallback(
    async (label: string, fn: () => Promise<`0x${string}`>, customSuccessMsg?: string): Promise<boolean> => {
      setBusyAction(label);
      setTxBanner(null);
      try {
        await ensureBaseChain();
        const hash = await fn();
        const receipt = await publicClient.waitForTransactionReceipt({ hash });
        if (receipt.status !== "success") {
          throw new Error(`${label} reverted on-chain (${hash.slice(0, 10)}…)`);
        }
        setTxBanner({
          type: "ok",
          msg: customSuccessMsg
            ? `${customSuccessMsg} (${hash.slice(0, 10)}…)`
            : `${label} confirmed on-chain (${hash.slice(0, 10)}…)`
        });
        await fetchSummaries();
        await refreshHistories(vaults, receipt.blockNumber);
        return true;
      } catch (err: any) {
        setTxBanner({
          type: "err",
          msg: err?.shortMessage || err?.message || `${label} failed`
        });
        return false;
      } finally {
        setBusyAction(null);
      }
    },
    [publicClient, fetchSummaries, refreshHistories, vaults, ensureBaseChain]
  );

  const runBatchCalls = useCallback(
    async (
      label: string,
      calls: BatchCall[],
      customSuccessMsg?: string
    ): Promise<boolean> => {
      if (!effectiveAddress || calls.length === 0) return false;
      setBusyAction(label);
      setTxBanner(null);
      try {
        await ensureBaseChain();
        const res = await tryExecuteSmartWalletBatch({
          account: effectiveAddress,
          calls,
          walletCaps: smartWalletCaps
        });
        if (!res.usedBatch) {
          return false;
        }
        const hashSuffix = res.transactionHash ? ` (${res.transactionHash.slice(0, 10)}…)` : "";
        const gasTag = res.gaslessSponsored ? " · Gasless 1-Tap" : " · 1-Tap Batch";
        setTxBanner({
          type: "ok",
          msg: customSuccessMsg
            ? `${customSuccessMsg}${gasTag}${hashSuffix}`
            : `${label} confirmed on-chain${gasTag}${hashSuffix}`
        });
        await fetchSummaries();
        await refreshHistories(vaults, res.blockNumber ?? null);
        return true;
      } catch (err: any) {
        setTxBanner({
          type: "err",
          msg: err?.shortMessage || err?.message || `${label} failed`
        });
        return false;
      } finally {
        setBusyAction(null);
      }
    },
    [effectiveAddress, ensureBaseChain, smartWalletCaps, fetchSummaries, refreshHistories, vaults]
  );

  /*//////////////////////////////////////////////////////////////
                      VAULT USER & KEEPER ACTIONS
  //////////////////////////////////////////////////////////////*/

  const computeZapNavFloorShares = (
    vault: VaultSummaryData,
    inputUsdX18: bigint,
    autoCompound: boolean
  ): bigint => {
    if (
      !vault.isSeeded ||
      vault.coreTotalSupply === 0n ||
      vault.tvlUsdX18 === 0n ||
      inputUsdX18 === 0n
    ) {
      return 1n;
    }
    const estCore = (inputUsdX18 * vault.coreTotalSupply) / vault.tvlUsdX18;
    const estShares =
      autoCompound && vault.autoTotalSupply > 0n && vault.autoSharePriceX18 > 0n
        ? (estCore * 10n ** 18n) / vault.autoSharePriceX18
        : estCore;
    // 94% oracle-NAV floor blocks large-order price impact while allowing normal Chainlink-vs-spot heartbeat variance
    const minOut = (estShares * 9400n) / 10000n;
    return minOut > 0n ? minOut : 1n;
  };

  const handleZapETH = async (
    vault: VaultSummaryData,
    ethAmount: bigint,
    autoCompound: boolean
  ) => {
    if (!effectiveAddress) return;
    const ethPx =
      vault.token0.toLowerCase() === WETH_BASE.toLowerCase()
        ? vault.price0UsdX18
        : vault.token1.toLowerCase() === WETH_BASE.toLowerCase()
        ? vault.price1UsdX18
        : 0n;
    const inputUsdX18 = (ethAmount * ethPx) / 10n ** 18n;
    let minSharesOut = computeZapNavFloorShares(vault, inputUsdX18, autoCompound);

    try {
      const { result: simShares } = await publicClient.simulateContract({
        account: effectiveAddress,
        address: settings.router,
        abi: VAULT_ROUTER_ABI,
        functionName: "zapInETH",
        args: [vault.coreVault, autoCompound, 35, 1n, effectiveAddress],
        value: ethAmount
      });
      const simFloor = (simShares * 9950n) / 10000n; // 0.5% tight execution floor from exact simulated shares
      minSharesOut = simFloor > 0n ? simFloor : minSharesOut;
    } catch (err: any) {
      setTxBanner({
        type: "err",
        msg: `Zap ETH pre-check failed: ${err?.shortMessage || err?.message || "simulation reverted"}`
      });
      return;
    }
    if (vault.isSeeded && minSharesOut <= 1n) {
      setTxBanner({ type: "err", msg: "Refusing zap with unsafe minimum share floor (try again)." });
      return;
    }

    await runTx(`Zap ETH into ${vault.symbol0}/${vault.symbol1}`, async () => {
      const wc = getActiveWalletClient();
      return wc.writeContract({
        account: effectiveAddress,
        address: settings.router,
        abi: VAULT_ROUTER_ABI,
        functionName: "zapInETH",
        args: [vault.coreVault, autoCompound, 35, minSharesOut, effectiveAddress],
        value: ethAmount,
        ...(autoCompound ? { gas: 3_200_000n } : {})
      });
    });
  };

  const handleZapSingle = async (
    vault: VaultSummaryData,
    tokenIn: Address,
    amountIn: bigint,
    autoCompound: boolean
  ) => {
    if (!effectiveAddress) return;
    const isT0 = tokenIn.toLowerCase() === vault.token0.toLowerCase();
    const px = isT0 ? vault.price0UsdX18 : vault.price1UsdX18;
    const dec = isT0 ? vault.decimals0 : vault.decimals1;
    const inputUsdX18 = (amountIn * px) / 10n ** BigInt(dec);
    let minSharesOut = computeZapNavFloorShares(vault, inputUsdX18, autoCompound);

    if (!(await ensureAllowance(tokenIn, settings.router, amountIn))) return;
    try {
      const { result: simShares } = await publicClient.simulateContract({
        account: effectiveAddress,
        address: settings.router,
        abi: VAULT_ROUTER_ABI,
        functionName: "zapInSingleToken",
        args: [vault.coreVault, autoCompound, tokenIn, amountIn, 35, 1n, effectiveAddress]
      });
      const simFloor = (simShares * 9950n) / 10000n; // 0.5% tight execution floor from exact simulated shares
      minSharesOut = simFloor > 0n ? simFloor : minSharesOut;
    } catch (err: any) {
      setTxBanner({
        type: "err",
        msg: `Zap pre-check failed: ${err?.shortMessage || err?.message || "simulation reverted"}`
      });
      return;
    }
    if (vault.isSeeded && minSharesOut <= 1n) {
      setTxBanner({ type: "err", msg: "Refusing zap with unsafe minimum share floor (try again)." });
      return;
    }

    await runTx(`Zap into ${vault.symbol0}/${vault.symbol1}`, async () => {
      const wc = getActiveWalletClient();
      return wc.writeContract({
        account: effectiveAddress,
        address: settings.router,
        abi: VAULT_ROUTER_ABI,
        functionName: "zapInSingleToken",
        args: [
          vault.coreVault,
          autoCompound,
          tokenIn,
          amountIn,
          35,
          minSharesOut,
          effectiveAddress
        ],
        ...(autoCompound ? { gas: 3_200_000n } : {})
      });
    });
  };

  const handleDepositDual = async (
    vault: VaultSummaryData,
    amount0: bigint,
    amount1: bigint,
    autoCompound: boolean
  ) => {
    if (!effectiveAddress) return;
    let minSharesOut = 1n;
    if (vault.isSeeded && vault.coreTotalSupply > 0n) {
      const s0 =
        vault.total0 > 0n ? (amount0 * vault.coreTotalSupply) / vault.total0 : maxUint256;
      const s1 =
        vault.total1 > 0n ? (amount1 * vault.coreTotalSupply) / vault.total1 : maxUint256;
      const estCore = s0 < s1 ? s0 : s1;
      if (estCore !== maxUint256 && estCore > 0n) {
        const estShares =
          autoCompound && vault.autoTotalSupply > 0n && vault.autoSharePriceX18 > 0n
            ? (estCore * 10n ** 18n) / vault.autoSharePriceX18
            : estCore;
        const floor = (estShares * 9200n) / 10000n;
        if (floor > 0n) minSharesOut = floor;
      }
    }

    if (amount0 > 0n && !(await ensureAllowance(vault.token0, settings.router, amount0))) return;
    if (amount1 > 0n && !(await ensureAllowance(vault.token1, settings.router, amount1))) return;

    if (vault.isSeeded) {
      try {
        const { result } = await publicClient.simulateContract({
          account: effectiveAddress,
          address: settings.router,
          abi: VAULT_ROUTER_ABI,
          functionName: "depositDual",
          args: [vault.coreVault, autoCompound, amount0, amount1, 1n, effectiveAddress]
        });
        const simFloor = (result[0] * 9900n) / 10000n;
        minSharesOut = simFloor > 0n ? simFloor : minSharesOut;
      } catch (err: any) {
        setTxBanner({
          type: "err",
          msg: `Deposit pre-check failed: ${err?.shortMessage || err?.message || "simulation reverted"}`
        });
        return;
      }
    }

    await runTx(`Deposit ${vault.symbol0}+${vault.symbol1}`, async () => {
      const wc = getActiveWalletClient();
      return wc.writeContract({
        account: effectiveAddress,
        address: settings.router,
        abi: VAULT_ROUTER_ABI,
        functionName: "depositDual",
        args: [
          vault.coreVault,
          autoCompound,
          amount0,
          amount1,
          minSharesOut,
          effectiveAddress
        ],
        ...(autoCompound ? { gas: 3_200_000n } : {})
      });
    });
  };

  const handleWithdraw = async (
    vault: VaultSummaryData,
    fromAuto: boolean,
    shares: bigint,
    unwrapETH: boolean
  ) => {
    if (!effectiveAddress) return;
    const shareToken = fromAuto ? vault.autoVault : vault.coreVault;
    if (!(await ensureAllowance(shareToken, settings.router, shares))) return;

    let est0 = 0n;
    let est1 = 0n;
    if (vault.coreTotalSupply > 0n) {
      const effCore = fromAuto
        ? (shares *
            (vault.autoSharePriceX18 > 0n ? vault.autoSharePriceX18 : 10n ** 18n)) /
          10n ** 18n
        : shares;
      est0 = (vault.total0 * effCore) / vault.coreTotalSupply;
      est1 = (vault.total1 * effCore) / vault.coreTotalSupply;
    }

    try {
      const { result } = await publicClient.simulateContract({
        account: effectiveAddress,
        address: settings.router,
        abi: VAULT_ROUTER_ABI,
        functionName: "withdrawToTokens",
        args: [vault.coreVault, fromAuto, shares, 0n, 0n, unwrapETH, false, effectiveAddress]
      });
      est0 = result[0];
      est1 = result[1];
    } catch {
      // Keep pro-rata estimate
    }

    // Concentrated-band-aware slippage floor: allow up to ~12% composition shift across the band
    // during wallet signing so edge-of-range withdrawals never false-revert, while enforcing hard leg floors.
    let amount0Min = 0n;
    let amount1Min = 0n;
    if (vault.price0UsdX18 > 0n && vault.price1UsdX18 > 0n) {
      const usd0 = (est0 * vault.price0UsdX18) / 10n ** BigInt(vault.decimals0);
      const usd1 = (est1 * vault.price1UsdX18) / 10n ** BigInt(vault.decimals1);
      const shiftUsd = ((usd0 + usd1) * 1200n) / 10000n;
      const shift0 = (shiftUsd * 10n ** BigInt(vault.decimals0)) / vault.price0UsdX18;
      const shift1 = (shiftUsd * 10n ** BigInt(vault.decimals1)) / vault.price1UsdX18;
      amount0Min = est0 > shift0 ? ((est0 - shift0) * 9800n) / 10000n : 0n;
      amount1Min = est1 > shift1 ? ((est1 - shift1) * 9800n) / 10000n : 0n;
    } else {
      amount0Min = (est0 * 8500n) / 10000n;
      amount1Min = (est1 * 8500n) / 10000n;
    }

    await runTx(`Withdraw ${vault.symbol0}/${vault.symbol1}`, async () => {
      const wc = getActiveWalletClient();
      return wc.writeContract({
        account: effectiveAddress,
        address: settings.router,
        abi: VAULT_ROUTER_ABI,
        functionName: "withdrawToTokens",
        args: [
          vault.coreVault,
          fromAuto,
          shares,
          amount0Min,
          amount1Min,
          unwrapETH,
          false,
          effectiveAddress
        ]
      });
    });
  };

  const handleToggleAutoCompound = async (
    vault: VaultSummaryData,
    enableAuto: boolean,
    shares?: bigint
  ) => {
    if (!effectiveAddress) return;
    const shareAmount =
      shares ?? (enableAuto ? vault.userCoreShares : vault.userAutoShares);
    if (shareAmount === 0n) return;
    const sourceToken = enableAuto ? vault.coreVault : vault.autoVault;
    if (!(await ensureAllowance(sourceToken, settings.router, shareAmount))) return;
    await runTx(
      `Switch $AERO Auto-Compound ${enableAuto ? "ON" : "OFF"}`,
      async () => {
        const wc = getActiveWalletClient();
        return wc.writeContract({
          account: effectiveAddress,
          address: settings.router,
          abi: VAULT_ROUTER_ABI,
          functionName: "toggleAutoCompound",
          args: [vault.coreVault, enableAuto, shareAmount, effectiveAddress]
        });
      }
    );
  };

  const handleClaimAero = async (vault: VaultSummaryData) => {
    if (!effectiveAddress) return;
    await runTx(`Claim $AERO from ${vault.symbol0}/${vault.symbol1}`, async () => {
      const wc = getActiveWalletClient();
      return wc.writeContract({
        account: effectiveAddress,
        address: vault.coreVault,
        abi: CORE_VAULT_ABI,
        functionName: "claimRewards",
        args: [effectiveAddress]
      });
    });
  };

  const handleSelfKeeperAction = async (
    vault: VaultSummaryData,
    action: "rebalance" | "harvest" | "consolidate" | "poke"
  ) => {
    if (!effectiveAddress) return;
    await runTx(`Self-Keeper ${action}`, async () => {
      const wc = getActiveWalletClient();
      if (action === "rebalance") {
        return wc.writeContract({
          account: effectiveAddress,
          address: vault.coreVault,
          abi: CORE_VAULT_ABI,
          functionName: "rebalance",
          args: [zeroAddress, "0x"]
        });
      }
      if (action === "harvest") {
        return wc.writeContract({
          account: effectiveAddress,
          address: vault.autoVault,
          abi: AUTO_VAULT_ABI,
          functionName: "harvestAero",
          args: [zeroAddress, "0x"]
        });
      }
      if (action === "consolidate") {
        return wc.writeContract({
          account: effectiveAddress,
          address: vault.coreVault,
          abi: CORE_VAULT_ABI,
          functionName: "consolidateStaging",
          args: []
        });
      }
      return wc.writeContract({
        account: effectiveAddress,
        address: vault.coreVault,
        abi: CORE_VAULT_ABI,
        functionName: "pokeOutOfRange",
        args: []
      });
    });
  };

  const handleCreateVault = async (
    pool: Address,
    params: {
      halfWidthTicks: number;
      twapWindow: number;
      maxDeviationTicks: number;
      cooldown: number;
      maxSwapBps: number;
      maxSlippageBps: number;
      skewK: number;
      yieldMode: number;
      aeroHopPool: Address;
    },
    name: string,
    symbol: string
  ) => {
    if (!effectiveAddress) return;
    await runTx("Deploy New Vault Pair", async () => {
      const wc = getActiveWalletClient();
      if (settings.release === "v3") {
        return wc.writeContract({
          account: effectiveAddress,
          address: settings.factory,
          abi: VAULT_FACTORY_V3_ABI,
          functionName: "createVault",
          args: [
            pool,
            { ...params, crashDelay: 0, crashVelocityTicks: 0 },
            name,
            symbol
          ]
        });
      }
      return wc.writeContract({
        account: effectiveAddress,
        address: settings.factory,
        abi: VAULT_FACTORY_ABI,
        functionName: "createVault",
        args: [pool, params, name, symbol]
      });
    });
  };

  /*//////////////////////////////////////////////////////////////
                  USDC & ETH/BTC META-VAULT ACTIONS
  //////////////////////////////////////////////////////////////*/

  const usdcMetaAbi =
    settings.release === "v4"
      ? USDC_META_VAULT_V4_ABI
      : settings.release === "v3"
      ? USDC_META_VAULT_V3_ABI
      : USDC_META_VAULT_ABI;
  const ethBtcMetaAbi =
    settings.release === "v4" ? ETH_BTC_META_VAULT_V4_ABI : ETH_BTC_META_VAULT_V3_ABI;

  const handleMetaDepositUsdc = async (usdcRaw: bigint): Promise<boolean> => {
    if (!effectiveAddress || settings.metaVault === zeroAddress || usdcRaw === 0n) return false;
    let minMetaSharesOut = 1n;
    if (
      metaSnap &&
      metaSnap.totalSupply > 0n &&
      metaSnap.sharePriceUsdcX18 > 0n
    ) {
      const est =
        (usdcRaw * 10n ** 12n * 10n ** 18n) / metaSnap.sharePriceUsdcX18;
      const floor = (est * 9915n) / 10000n; // 0.85% tight NAV fallback floor
      if (floor > 0n) minMetaSharesOut = floor;
    }

    const canBatch = smartWalletCaps.supportsBatching || smartWalletCaps.supportsPaymaster;
    const currentAllowance = (await publicClient
      .readContract({
        address: USDC_BASE,
        abi: ERC20_ABI,
        functionName: "allowance",
        args: [effectiveAddress, settings.metaVault]
      })
      .catch(() => 0n)) as bigint;

    if (canBatch) {
      if (currentAllowance >= usdcRaw) {
        try {
          const { result: simShares } = await publicClient.simulateContract({
            account: effectiveAddress,
            address: settings.metaVault,
            abi: usdcMetaAbi as any,
            functionName: "depositUsdc",
            args: [usdcRaw, 1n, effectiveAddress]
          });
          const simFloor = ((simShares as bigint) * 9960n) / 10000n;
          minMetaSharesOut = simFloor > 0n ? simFloor : minMetaSharesOut;
        } catch {
          // Keep live NAV-derived 99.15% floor
        }
      }
      if (metaSnap && metaSnap.totalSupply > 0n && minMetaSharesOut <= 1n) {
        setTxBanner({ type: "err", msg: "Refusing deposit with unsafe slippage floor (try again)." });
        return false;
      }
      const calls: BatchCall[] = [];
      if (currentAllowance < usdcRaw) {
        calls.push({
          to: USDC_BASE,
          data: encodeFunctionData({
            abi: ERC20_ABI,
            functionName: "approve",
            args: [settings.metaVault, usdcRaw]
          })
        });
      }
      calls.push({
        to: settings.metaVault,
        data: encodeFunctionData({
          abi: usdcMetaAbi as any,
          functionName: "depositUsdc",
          args: [usdcRaw, minMetaSharesOut, effectiveAddress]
        })
      });
      return runBatchCalls(
        "Deposit USDC into Meta-Vault",
        calls,
        "Deposited USDC into zlpUSDC Auto-Pilot Vault!"
      );
    }

    if (!(await ensureAllowance(USDC_BASE, settings.metaVault, usdcRaw))) return false;
    try {
      const { result: simShares } = await publicClient.simulateContract({
        account: effectiveAddress,
        address: settings.metaVault,
        abi: usdcMetaAbi as any,
        functionName: "depositUsdc",
        args: [usdcRaw, 1n, effectiveAddress]
      });
      const simFloor = ((simShares as bigint) * 9960n) / 10000n;
      minMetaSharesOut = simFloor > 0n ? simFloor : minMetaSharesOut;
    } catch (err: any) {
      setTxBanner({
        type: "err",
        msg: `Meta-Vault deposit pre-check failed: ${err?.shortMessage || err?.message || "simulation reverted"}`
      });
      return false;
    }
    if (metaSnap && metaSnap.totalSupply > 0n && minMetaSharesOut <= 1n) {
      setTxBanner({ type: "err", msg: "Refusing deposit with unsafe slippage floor (try again)." });
      return false;
    }

    return runTx("Deposit USDC into Meta-Vault", async () => {
      const wc = getActiveWalletClient();
      return wc.writeContract({
        account: effectiveAddress,
        address: settings.metaVault,
        abi: usdcMetaAbi as any,
        functionName: "depositUsdc",
        args: [usdcRaw, minMetaSharesOut, effectiveAddress]
      });
    });
  };

  const handleMetaWithdrawUsdc = async (metaShares: bigint): Promise<boolean> => {
    if (!effectiveAddress || settings.metaVault === zeroAddress || metaShares === 0n)
      return false;
    let minUsdcOut = 0n;
    if (metaSnap && metaSnap.sharePriceUsdcX18 > 0n) {
      const estUsdcX18 = (metaShares * metaSnap.sharePriceUsdcX18) / 10n ** 18n;
      const estUsdc6 = estUsdcX18 / 10n ** 12n;
      minUsdcOut = (estUsdc6 * 9915n) / 10000n;
    }

    try {
      const { result: simUsdc } = await publicClient.simulateContract({
        account: effectiveAddress,
        address: settings.metaVault,
        abi: usdcMetaAbi as any,
        functionName: "withdrawUsdc",
        args: [metaShares, 0n, effectiveAddress]
      });
      const simFloor = ((simUsdc as bigint) * 9960n) / 10000n;
      minUsdcOut = simFloor > 0n ? simFloor : minUsdcOut;
    } catch (err: any) {
      setTxBanner({
        type: "err",
        msg: `Meta-Vault withdraw pre-check failed: ${err?.shortMessage || err?.message || "simulation reverted"}`
      });
      return false;
    }
    if (minUsdcOut === 0n) {
      setTxBanner({
        type: "err",
        msg: "Refusing withdraw with $0 minimum USDC floor. Try again or use Emergency Raw Underlying Exit."
      });
      return false;
    }

    if (smartWalletCaps.supportsBatching || smartWalletCaps.supportsPaymaster) {
      return runBatchCalls(
        "Withdraw USDC from Meta-Vault",
        [
          {
            to: settings.metaVault,
            data: encodeFunctionData({
              abi: usdcMetaAbi as any,
              functionName: "withdrawUsdc",
              args: [metaShares, minUsdcOut, effectiveAddress]
            })
          }
        ],
        "Withdrew pure USDC straight to your wallet!"
      );
    }

    return runTx("Withdraw USDC from Meta-Vault", async () => {
      const wc = getActiveWalletClient();
      return wc.writeContract({
        account: effectiveAddress,
        address: settings.metaVault,
        abi: usdcMetaAbi as any,
        functionName: "withdrawUsdc",
        args: [metaShares, minUsdcOut, effectiveAddress]
      });
    });
  };

  const handleMetaEmergencyWithdraw = async (metaShares: bigint) => {
    if (!effectiveAddress || settings.metaVault === zeroAddress || metaShares === 0n)
      return;
    await runTx("Emergency Raw LP Exit", async () => {
      const wc = getActiveWalletClient();
      return wc.writeContract({
        account: effectiveAddress,
        address: settings.metaVault,
        abi: usdcMetaAbi as any,
        functionName: "emergencyWithdrawUnderlying",
        args: [metaShares, effectiveAddress]
      });
    });
  };

  const handleMetaRotate = async (targetIndex: number) => {
    if (!effectiveAddress || settings.metaVault === zeroAddress) return;
    await runTx("Self-Keeper Rotate Meta-Vault", async () => {
      const wc = getActiveWalletClient();
      return wc.writeContract({
        account: effectiveAddress,
        address: settings.metaVault,
        abi: usdcMetaAbi as any,
        functionName: "rotate",
        args: [targetIndex]
      });
    });
  };

  const handleMetaCompoundAero = async () => {
    if (!effectiveAddress || settings.metaVault === zeroAddress) return;
    await runTx("Compound Meta-Vault $AERO", async () => {
      const wc = getActiveWalletClient();
      return wc.writeContract({
        account: effectiveAddress,
        address: settings.metaVault,
        abi: usdcMetaAbi as any,
        functionName: "compoundAero",
        args: []
      });
    });
  };

  const handleMetaPokeVol = async () => {
    if (
      !effectiveAddress ||
      settings.metaVault === zeroAddress ||
      (settings.release !== "v4" && settings.release !== "v3")
    )
      return;
    await runTx(
      `Poke ${settings.release === "v4" ? "zlpUSDC" : "fvMETA-USDC"} Volatility Oracle`,
      async () => {
        const wc = getActiveWalletClient();
        return wc.writeContract({
          account: effectiveAddress,
          address: settings.metaVault,
          abi: usdcMetaAbi as any,
          functionName: "pokeVolatility",
          args: []
        });
      }
    );
  };

  const handleEthBtcDepositWeth = async (wethRaw: bigint): Promise<boolean> => {
    if (!effectiveAddress || settings.ethBtcMetaVault === zeroAddress || wethRaw === 0n) return false;
    const canBatch = smartWalletCaps.supportsBatching || smartWalletCaps.supportsPaymaster;
    const vaultLabel = settings.release === "v4" ? "zlpETHBTC" : "fvMETA-ETHBTC";

    if (canBatch) {
      const currentAllowance = (await publicClient
        .readContract({
          address: WETH_BASE,
          abi: ERC20_ABI,
          functionName: "allowance",
          args: [effectiveAddress, settings.ethBtcMetaVault]
        })
        .catch(() => 0n)) as bigint;
      let minSharesOut = 1n;
      if (ethBtcSnap && ethBtcSnap.totalSupply > 0n && ethBtcSnap.tvlWethX18 > 0n) {
        const est = (wethRaw * ethBtcSnap.totalSupply) / ethBtcSnap.tvlWethX18;
        minSharesOut = (est * 9900n) / 10000n || 1n;
      }
      if (currentAllowance >= wethRaw) {
        try {
          const { result: simShares } = await publicClient.simulateContract({
            account: effectiveAddress,
            address: settings.ethBtcMetaVault,
            abi: ethBtcMetaAbi as any,
            functionName: "depositWeth",
            args: [wethRaw, 1n, effectiveAddress]
          });
          minSharesOut = ((simShares as bigint) * 9950n) / 10000n || minSharesOut;
        } catch {
          // Keep live NAV-derived floor
        }
      }
      const calls: BatchCall[] = [];
      if (currentAllowance < wethRaw) {
        calls.push({
          to: WETH_BASE,
          data: encodeFunctionData({
            abi: ERC20_ABI,
            functionName: "approve",
            args: [settings.ethBtcMetaVault, wethRaw]
          })
        });
      }
      calls.push({
        to: settings.ethBtcMetaVault,
        data: encodeFunctionData({
          abi: ethBtcMetaAbi as any,
          functionName: "depositWeth",
          args: [wethRaw, minSharesOut, effectiveAddress]
        })
      });
      return runBatchCalls(`Deposit WETH into ${vaultLabel}`, calls, `Deposited WETH into ${vaultLabel}!`);
    }

    if (!(await ensureAllowance(WETH_BASE, settings.ethBtcMetaVault, wethRaw))) return false;
    let minSharesOut = 1n;
    try {
      const { result: simShares } = await publicClient.simulateContract({
        account: effectiveAddress,
        address: settings.ethBtcMetaVault,
        abi: ethBtcMetaAbi as any,
        functionName: "depositWeth",
        args: [wethRaw, 1n, effectiveAddress]
      });
      minSharesOut = ((simShares as bigint) * 9950n) / 10000n || 1n;
    } catch (err: any) {
      setTxBanner({
        type: "err",
        msg: `ETH/BTC deposit pre-check failed: ${err?.shortMessage || err?.message || "reverted"}`
      });
      return false;
    }
    return runTx(`Deposit WETH into ${vaultLabel}`, async () => {
      const wc = getActiveWalletClient();
      return wc.writeContract({
        account: effectiveAddress,
        address: settings.ethBtcMetaVault,
        abi: ethBtcMetaAbi as any,
        functionName: "depositWeth",
        args: [wethRaw, minSharesOut, effectiveAddress]
      });
    });
  };

  const handleEthBtcDepositUsdc = async (usdcRaw: bigint): Promise<boolean> => {
    if (!effectiveAddress || settings.ethBtcMetaVault === zeroAddress || usdcRaw === 0n) return false;
    const canBatch = smartWalletCaps.supportsBatching || smartWalletCaps.supportsPaymaster;
    const vaultLabel = settings.release === "v4" ? "zlpETHBTC" : "fvMETA-ETHBTC";

    if (canBatch) {
      const currentAllowance = (await publicClient
        .readContract({
          address: USDC_BASE,
          abi: ERC20_ABI,
          functionName: "allowance",
          args: [effectiveAddress, settings.ethBtcMetaVault]
        })
        .catch(() => 0n)) as bigint;
      let minSharesOut = 1n;
      if (ethBtcSnap && ethBtcSnap.totalSupply > 0n && ethBtcSnap.sharePriceUsdX18 > 0n) {
        const est = (usdcRaw * 10n ** 12n * 10n ** 18n) / ethBtcSnap.sharePriceUsdX18;
        minSharesOut = (est * 9850n) / 10000n || 1n;
      }
      if (currentAllowance >= usdcRaw) {
        try {
          const { result: simShares } = await publicClient.simulateContract({
            account: effectiveAddress,
            address: settings.ethBtcMetaVault,
            abi: ethBtcMetaAbi as any,
            functionName: "depositUsdc",
            args: [usdcRaw, 1n, effectiveAddress]
          });
          minSharesOut = ((simShares as bigint) * 9950n) / 10000n || minSharesOut;
        } catch {
          // Keep live NAV-derived floor
        }
      }
      const calls: BatchCall[] = [];
      if (currentAllowance < usdcRaw) {
        calls.push({
          to: USDC_BASE,
          data: encodeFunctionData({
            abi: ERC20_ABI,
            functionName: "approve",
            args: [settings.ethBtcMetaVault, usdcRaw]
          })
        });
      }
      calls.push({
        to: settings.ethBtcMetaVault,
        data: encodeFunctionData({
          abi: ethBtcMetaAbi as any,
          functionName: "depositUsdc",
          args: [usdcRaw, minSharesOut, effectiveAddress]
        })
      });
      return runBatchCalls(`Deposit USDC into ${vaultLabel}`, calls, `Deposited USDC into ${vaultLabel}!`);
    }

    if (!(await ensureAllowance(USDC_BASE, settings.ethBtcMetaVault, usdcRaw))) return false;
    let minSharesOut = 1n;
    try {
      const { result: simShares } = await publicClient.simulateContract({
        account: effectiveAddress,
        address: settings.ethBtcMetaVault,
        abi: ethBtcMetaAbi as any,
        functionName: "depositUsdc",
        args: [usdcRaw, 1n, effectiveAddress]
      });
      minSharesOut = ((simShares as bigint) * 9950n) / 10000n || 1n;
    } catch (err: any) {
      setTxBanner({
        type: "err",
        msg: `ETH/BTC USDC deposit pre-check failed: ${err?.shortMessage || err?.message || "reverted"}`
      });
      return false;
    }
    return runTx(`Deposit USDC into ${vaultLabel}`, async () => {
      const wc = getActiveWalletClient();
      return wc.writeContract({
        account: effectiveAddress,
        address: settings.ethBtcMetaVault,
        abi: ethBtcMetaAbi as any,
        functionName: "depositUsdc",
        args: [usdcRaw, minSharesOut, effectiveAddress]
      });
    });
  };

  const handleEthBtcWithdrawWeth = async (metaShares: bigint): Promise<boolean> => {
    if (!effectiveAddress || settings.ethBtcMetaVault === zeroAddress || metaShares === 0n) return false;
    let minWethOut = 0n;
    try {
      const { result: simOut } = await publicClient.simulateContract({
        account: effectiveAddress,
        address: settings.ethBtcMetaVault,
        abi: ethBtcMetaAbi as any,
        functionName: "withdrawWeth",
        args: [metaShares, 0n, effectiveAddress]
      });
      minWethOut = ((simOut as bigint) * 9950n) / 10000n;
    } catch (err: any) {
      setTxBanner({
        type: "err",
        msg: `ETH/BTC WETH withdraw pre-check failed: ${err?.shortMessage || err?.message || "reverted"}`
      });
      return false;
    }
    if (minWethOut === 0n) {
      setTxBanner({ type: "err", msg: "Refusing withdraw with 0 WETH floor. Use Emergency Raw Exit." });
      return false;
    }
    const vaultLabel = settings.release === "v4" ? "zlpETHBTC" : "fvMETA-ETHBTC";
    if (smartWalletCaps.supportsBatching || smartWalletCaps.supportsPaymaster) {
      return runBatchCalls(
        `Withdraw WETH from ${vaultLabel}`,
        [
          {
            to: settings.ethBtcMetaVault,
            data: encodeFunctionData({
              abi: ethBtcMetaAbi as any,
              functionName: "withdrawWeth",
              args: [metaShares, minWethOut, effectiveAddress]
            })
          }
        ],
        `Withdrew WETH from ${vaultLabel} straight to your wallet!`
      );
    }
    return runTx(`Withdraw WETH from ${vaultLabel}`, async () => {
      const wc = getActiveWalletClient();
      return wc.writeContract({
        account: effectiveAddress,
        address: settings.ethBtcMetaVault,
        abi: ethBtcMetaAbi as any,
        functionName: "withdrawWeth",
        args: [metaShares, minWethOut, effectiveAddress]
      });
    });
  };

  const handleEthBtcWithdrawUsdc = async (metaShares: bigint): Promise<boolean> => {
    if (!effectiveAddress || settings.ethBtcMetaVault === zeroAddress || metaShares === 0n) return false;
    let minUsdcOut = 0n;
    try {
      const { result: simOut } = await publicClient.simulateContract({
        account: effectiveAddress,
        address: settings.ethBtcMetaVault,
        abi: ethBtcMetaAbi as any,
        functionName: "withdrawUsdc",
        args: [metaShares, 0n, effectiveAddress]
      });
      minUsdcOut = ((simOut as bigint) * 9950n) / 10000n;
    } catch (err: any) {
      setTxBanner({
        type: "err",
        msg: `ETH/BTC USDC withdraw pre-check failed: ${err?.shortMessage || err?.message || "reverted"}`
      });
      return false;
    }
    if (minUsdcOut === 0n) {
      setTxBanner({ type: "err", msg: "Refusing withdraw with $0 USDC floor. Use Emergency Raw Exit." });
      return false;
    }
    const vaultLabel = settings.release === "v4" ? "zlpETHBTC" : "fvMETA-ETHBTC";
    if (smartWalletCaps.supportsBatching || smartWalletCaps.supportsPaymaster) {
      return runBatchCalls(
        `Withdraw USDC from ${vaultLabel}`,
        [
          {
            to: settings.ethBtcMetaVault,
            data: encodeFunctionData({
              abi: ethBtcMetaAbi as any,
              functionName: "withdrawUsdc",
              args: [metaShares, minUsdcOut, effectiveAddress]
            })
          }
        ],
        `Withdrew pure USDC from ${vaultLabel} straight to your wallet!`
      );
    }
    return runTx(`Withdraw USDC from ${vaultLabel}`, async () => {
      const wc = getActiveWalletClient();
      return wc.writeContract({
        account: effectiveAddress,
        address: settings.ethBtcMetaVault,
        abi: ethBtcMetaAbi as any,
        functionName: "withdrawUsdc",
        args: [metaShares, minUsdcOut, effectiveAddress]
      });
    });
  };

  const handleEthBtcEmergencyWithdraw = async (metaShares: bigint) => {
    if (!effectiveAddress || settings.ethBtcMetaVault === zeroAddress || metaShares === 0n) return;
    await runTx("Emergency Raw WETH+cbBTC Exit", async () => {
      const wc = getActiveWalletClient();
      return wc.writeContract({
        account: effectiveAddress,
        address: settings.ethBtcMetaVault,
        abi: ethBtcMetaAbi as any,
        functionName: "emergencyWithdrawUnderlying",
        args: [metaShares, effectiveAddress]
      });
    });
  };

  const handleEthBtcRotate = async (targetIndex: number) => {
    if (!effectiveAddress || settings.ethBtcMetaVault === zeroAddress) return;
    await runTx(`Self-Keeper Rotate ${settings.release === "v4" ? "zlpETHBTC" : "fvMETA-ETHBTC"}`, async () => {
      const wc = getActiveWalletClient();
      return wc.writeContract({
        account: effectiveAddress,
        address: settings.ethBtcMetaVault,
        abi: ethBtcMetaAbi as any,
        functionName: "rotate",
        args: [targetIndex]
      });
    });
  };

  const handleEthBtcCompoundAero = async () => {
    if (!effectiveAddress || settings.ethBtcMetaVault === zeroAddress) return;
    await runTx(`Compound ${settings.release === "v4" ? "zlpETHBTC" : "fvMETA-ETHBTC"} $AERO`, async () => {
      const wc = getActiveWalletClient();
      return wc.writeContract({
        account: effectiveAddress,
        address: settings.ethBtcMetaVault,
        abi: ethBtcMetaAbi as any,
        functionName: "compoundAero",
        args: []
      });
    });
  };

  const handleEthBtcPokeVol = async () => {
    if (!effectiveAddress || settings.ethBtcMetaVault === zeroAddress) return;
    await runTx(`Poke ${settings.release === "v4" ? "zlpETHBTC" : "fvMETA-ETHBTC"} Volatility Oracle`, async () => {
      const wc = getActiveWalletClient();
      return wc.writeContract({
        account: effectiveAddress,
        address: settings.ethBtcMetaVault,
        abi: ethBtcMetaAbi as any,
        functionName: "pokeVolatility",
        args: []
      });
    });
  };

  /*//////////////////////////////////////////////////////////////
                      COMPUTED AGGREGATES
  //////////////////////////////////////////////////////////////*/

  const metaCandidateOrder = useMemo(() => {
    const out: string[] = [];
    if (metaSnap && metaSnap.candidateCoreVaults.length > 0) {
      out.push(...metaSnap.candidateCoreVaults.map((a) => a.toLowerCase()));
    }
    if (ethBtcSnap && ethBtcSnap.candidateCoreVaults.length > 0) {
      out.push(...ethBtcSnap.candidateCoreVaults.map((a) => a.toLowerCase()));
    }
    if (out.length > 0) return out;
    const d = localDeploy as Record<string, string | number | undefined>;
    return [
      d.ethUsdcCore,
      d.ethUsdcCl50Core,
      d.btcUsdcCore,
      d.btcUsdcCl50Core,
      d.btcUsdcCl50WideCore,
      d.ethBtcCl1Core,
      d.ethBtcCl10Core,
      d.ethBtcCl1WideCore,
      d.ethBtcCl10WideCore
    ]
      .filter((v): v is string => typeof v === "string" && v.startsWith("0x"))
      .map((v) => v.toLowerCase());
  }, [metaSnap, ethBtcSnap]);

  const metaCandidateSet = useMemo(
    () => new Set<string>(metaCandidateOrder),
    [metaCandidateOrder]
  );

  const flagshipVaults = useMemo(() => {
    const filtered = vaults.filter(
      (v) => v.isFlagship || metaCandidateSet.has(v.coreVault.toLowerCase())
    );
    return filtered.sort((a, b) => {
      const ia = metaCandidateOrder.indexOf(a.coreVault.toLowerCase());
      const ib = metaCandidateOrder.indexOf(b.coreVault.toLowerCase());
      const ra = ia === -1 ? 999 : ia;
      const rb = ib === -1 ? 999 : ib;
      return ra - rb;
    });
  }, [vaults, metaCandidateSet, metaCandidateOrder]);

  const communityVaults = useMemo(() => {
    const q = searchQuery.trim().toLowerCase();
    return vaults.filter((v) => {
      const isCoreFlagship =
        v.isFlagship || metaCandidateSet.has(v.coreVault.toLowerCase());
      if (isCoreFlagship && activeNav === "explore" && !q) return false;
      if (!q) return !isCoreFlagship;
      return (
        v.symbol0.toLowerCase().includes(q) ||
        v.symbol1.toLowerCase().includes(q) ||
        v.vaultName.toLowerCase().includes(q) ||
        v.pool.toLowerCase().includes(q) ||
        v.coreVault.toLowerCase().includes(q)
      );
    });
  }, [vaults, searchQuery, activeNav, metaCandidateSet]);

  const userPerfByVault = useMemo(() => {
    const out: Record<string, UserVaultPerformance | null> = {};
    const targetAddr = lensQueryAddress !== zeroAddress ? lensQueryAddress : undefined;
    for (const v of vaults) {
      const k = v.coreVault.toLowerCase();
      out[k] = computeUserVaultPerformance(v, historyByVault[k] ?? null, targetAddr);
    }
    return out;
  }, [vaults, historyByVault, lensQueryAddress]);

  const userMetaPerf = useMemo(
    () => computeUserMetaPerformance(metaSnap, metaHistory, lensQueryAddress),
    [metaSnap, metaHistory, lensQueryAddress]
  );

  const totalTvlUsdX18 = useMemo(() => {
    let sum = vaults.reduce((acc, v) => acc + v.tvlUsdX18, 0n);
    // In v4, when a Meta-Vault shelters in its Built-In Idle Bunker (not held inside any CoreVaultV4),
    // include its bunker TVL directly with zero double-counting.
    if (settings.release === "v4") {
      if (metaSnap && metaSnap.activeIndex === 4) {
        sum += metaSnap.tvlUsdX18;
      }
      if (ethBtcSnap && ethBtcSnap.activeIndex === 2) {
        sum += ethBtcSnap.tvlUsdX18;
      }
    }
    return sum;
  }, [vaults, settings.release, metaSnap, ethBtcSnap]);
  const totalUserUsdX18 = useMemo(
    () =>
      vaults.reduce((acc, v) => acc + v.userPositionUsdX18, 0n) +
      (metaSnap?.userValueUsdcX18 ?? 0n) +
      (ethBtcSnap?.userValueUsdX18 ?? 0n),
    [vaults, metaSnap, ethBtcSnap]
  );
  const totalUserHodlDiffUsd = useMemo(() => {
    let diff = 0;
    let any = false;
    for (const p of Object.values(userPerfByVault)) {
      if (p && p.hasHistoricalOrLiveActivity) {
        diff += p.hodlComparisonUsd;
        any = true;
      }
    }
    if (userMetaPerf && userMetaPerf.hasActivity) {
      diff += userMetaPerf.netUsdcPnl;
      any = true;
    }
    return any ? diff : null;
  }, [userPerfByVault, userMetaPerf]);

  const avgAprBps = useMemo(() => {
    if (vaults.length === 0) return 0n;
    if (totalTvlUsdX18 > 0n) {
      const weighted = vaults.reduce(
        (acc, v) => acc + v.netAprBps * (v.tvlUsdX18 / 1000000000000n),
        0n
      );
      const denom = totalTvlUsdX18 / 1000000000000n;
      return denom > 0n ? weighted / denom : 0n;
    }
    return vaults.reduce((acc, v) => acc + v.netAprBps, 0n) / BigInt(vaults.length);
  }, [vaults, totalTvlUsdX18]);

  const weightedNetOfLvrAprBps = useMemo(() => {
    if (settings.release === "v4" || settings.release === "v3") {
      const mUsdcTvl = metaSnap?.tvlUsdX18 ?? 0n;
      const mEbTvl = ethBtcSnap?.tvlUsdX18 ?? 0n;
      const denom = (mUsdcTvl + mEbTvl) / 1000000000000n;
      if (denom > 0n) {
        const num =
          (metaSnap?.currentNetAprBps ?? 0n) * (mUsdcTvl / 1000000000000n) +
          (ethBtcSnap?.currentNetAprBps ?? 0n) * (mEbTvl / 1000000000000n);
        return num / denom;
      }
    }
    return avgAprBps;
  }, [settings.release, metaSnap, ethBtcSnap, avgAprBps]);

  const selectedModalVault = useMemo(
    () =>
      modalState
        ? vaults.find(
            (v) => v.coreVault.toLowerCase() === modalState.coreVault.toLowerCase()
          ) ?? null
        : null,
    [modalState, vaults]
  );

  const activePositionCount = useMemo(() => {
    if (!hasActivePositionView) return 0;
    let count = metaSnap && metaSnap.userMetaShares > 0n ? 1 : 0;
    if (ethBtcSnap && ethBtcSnap.userMetaShares > 0n) count += 1;
    for (const v of vaults) {
      if (v.userEffectiveCoreShares > 0n) count += 1;
    }
    return count;
  }, [hasActivePositionView, metaSnap, ethBtcSnap, vaults]);

  const selectedDetailVault = useMemo(
    () =>
      selectedDetailVaultAddr
        ? vaults.find(
            (v) =>
              v.coreVault.toLowerCase() === selectedDetailVaultAddr.toLowerCase()
          ) ?? null
        : null,
    [selectedDetailVaultAddr, vaults]
  );

  return (
    <div className="zlp-obsidian min-h-screen text-slate-100">
      {/* Top Navbar — Deep Obsidian Frosted Glass */}
      <header className="sticky top-0 z-40 border-b border-white/[0.08] bg-[#070B14]/85 backdrop-blur-xl">
        <div className="mx-auto flex max-w-7xl flex-wrap items-center justify-between gap-2 px-4 py-2.5 sm:px-6 xl:flex-nowrap">
          <div className="flex shrink-0 items-center gap-2">
            <button
              type="button"
              onClick={() => switchNav("flagships")}
              className="text-left transition hover:opacity-90"
            >
              <FreevertLogo size="sm" />
            </button>
            {settings.release !== "v4" ? (
              <button
                type="button"
                onClick={() => setShowSettingsModal(true)}
                title="Currently inspecting legacy contracts — click to switch back to zlp.fi v4 Canonical"
                className="rounded-full border border-amber-300 bg-amber-50 px-2.5 py-0.5 text-[11px] font-bold text-amber-800 hover:bg-amber-100"
              >
                {settings.release} Legacy
              </button>
            ) : (
              <button
                type="button"
                onClick={() => setShowSettingsModal(true)}
                title="zlp.fi v4 Canonical on Base Mainnet — click to switch release or RPC"
                className="rounded-full border border-cobalt-200 bg-cobalt-50 px-2.5 py-0.5 text-[11px] font-bold text-cobalt-700 hover:bg-cobalt-100"
              >
                v4 Live
              </button>
            )}
          </div>

          {/* Center Navigation Pill Bar */}
          <nav className="flex flex-wrap items-center gap-1 rounded-2xl border border-slate-200/90 bg-slate-100/90 p-1">
            <button
              type="button"
              onClick={() => switchNav("flagships")}
              className={`inline-flex items-center gap-1.5 rounded-xl px-2.5 py-1.5 text-xs font-semibold transition-colors ${
                activeNav === "flagships" && !selectedDetailVault
                  ? "bg-[#0052FF] text-white shadow-sm"
                  : "text-slate-600 hover:bg-white/70 hover:text-slate-950"
              }`}
            >
              <Sparkles className="h-3.5 w-3.5" />
              Vaults ({flagshipVaults.length})
            </button>
            <button
              type="button"
              onClick={() => switchNav("loans")}
              className={`inline-flex items-center gap-1.5 rounded-xl px-2.5 py-1.5 text-xs font-semibold transition-colors ${
                activeNav === "loans" && !selectedDetailVault
                  ? "bg-[#0052FF] text-white shadow-sm"
                  : "text-slate-700 hover:bg-white/70 hover:text-slate-950"
              }`}
            >
              <Zap className="h-3.5 w-3.5" />
              Self-Repay
              <span
                className={`rounded-full px-1.5 py-0.2 text-[9px] font-extrabold uppercase ${
                  activeNav === "loans" && !selectedDetailVault
                    ? "bg-white/20 text-white"
                    : "bg-teal-100 text-teal-800"
                }`}
              >
                New
              </span>
            </button>
            <button
              type="button"
              onClick={() => switchNav("calculator")}
              className={`inline-flex items-center gap-1.5 rounded-xl px-2.5 py-1.5 text-xs font-semibold transition-colors ${
                activeNav === "calculator" && !selectedDetailVault
                  ? "bg-[#0052FF] text-white shadow-sm"
                  : "text-slate-600 hover:bg-white/70 hover:text-slate-950"
              }`}
            >
              <Calculator className="h-3.5 w-3.5" />
              0% Savings
            </button>
            <button
              type="button"
              onClick={() => switchNav("portfolio")}
              className={`inline-flex items-center gap-1.5 rounded-xl px-2.5 py-1.5 text-xs font-semibold transition-colors ${
                activeNav === "portfolio" && !selectedDetailVault
                  ? "bg-[#0052FF] text-white shadow-sm"
                  : activePositionCount > 0
                  ? "border border-cobalt-200 bg-cobalt-50 text-cobalt-700 hover:bg-cobalt-100"
                  : "text-slate-600 hover:bg-white/70 hover:text-slate-950"
              }`}
            >
              <PieChart className="h-3.5 w-3.5" />
              Portfolio
              {activePositionCount > 0 && (
                <span
                  className={`ml-0.5 inline-flex items-center gap-1 rounded-full px-1.5 py-0.2 font-mono text-[10px] font-bold ${
                    activeNav === "portfolio" && !selectedDetailVault
                      ? "bg-white/20 text-white"
                      : "bg-cobalt-600/15 text-cobalt-700"
                  }`}
                >
                  <span className="h-1.5 w-1.5 animate-pulse rounded-full bg-amber-400" />
                  {activePositionCount}
                </span>
              )}
            </button>
            <button
              type="button"
              onClick={() => switchNav("explore")}
              className={`inline-flex items-center gap-1.5 rounded-xl px-2.5 py-1.5 text-xs font-semibold transition-colors ${
                activeNav === "explore" && !selectedDetailVault
                  ? "bg-[#0052FF] text-white shadow-sm"
                  : "text-slate-600 hover:bg-white/70 hover:text-slate-950"
              }`}
            >
              <Compass className="h-3.5 w-3.5" />
              Factory ({Math.max(0, vaults.length - flagshipVaults.length)})
            </button>
          </nav>

          {/* Right RPC Status & Wallet Controls */}
          <div className="flex shrink-0 items-center gap-2">
            <button
              type="button"
              onClick={() => setShowSettingsModal(true)}
              className="inline-flex items-center gap-1.5 rounded-xl border border-slate-200 bg-white px-2.5 py-2 text-xs font-semibold text-slate-700 shadow-sm transition hover:border-cobalt-400 hover:text-slate-950"
              title="Configure Base RPC endpoints, Permaweb settings, and protocol contract addresses"
            >
              <span className="h-2 w-2 rounded-full bg-[#0052FF]" />
              <span className="whitespace-nowrap">
                {settings.mode === "local-fork" ? "Base Fork" : "Base"}
              </span>
              {latestBlock !== null && (
                <span className="hidden font-mono text-[11px] font-normal text-slate-400 xl:inline">
                  #{latestBlock.toString()}
                </span>
              )}
              <Server className="h-3.5 w-3.5 text-slate-400" />
            </button>

            <div className="relative">
              <button
                type="button"
                onClick={() => setShowWalletMenu((v) => !v)}
                className="inline-flex items-center gap-2 rounded-xl bg-[#0052FF] px-4 py-2 text-xs font-bold text-white shadow-md shadow-cobalt-600/20 transition hover:bg-[#003ECC]"
              >
                {watchedAddress && !effectiveAddress ? (
                  <Eye className="h-3.5 w-3.5" />
                ) : smartWalletCaps.isSmartWallet && effectiveAddress ? (
                  <Fingerprint className="h-3.5 w-3.5" />
                ) : (
                  <Wallet className="h-3.5 w-3.5" />
                )}
                {effectiveAddress ? (
                  <span className="inline-flex items-center gap-1.5 font-mono">
                    {useLocalDevSigner ? "Fork Dev " : ""}
                    {shortAddr(effectiveAddress)}
                    {smartWalletCaps.gaslessActive ? (
                      <span className="rounded-md bg-teal-400/25 px-1.5 py-0.5 font-sans text-[9px] font-extrabold text-teal-100">
                        Gasless
                      </span>
                    ) : smartWalletCaps.isSmartWallet ? (
                      <span className="rounded-md bg-white/20 px-1.5 py-0.5 font-sans text-[9px] font-extrabold text-white">
                        Passkey
                      </span>
                    ) : null}
                  </span>
                ) : watchedAddress ? (
                  <span className="font-mono">Watch {shortAddr(watchedAddress)}</span>
                ) : (
                  "Sign In / Connect"
                )}
              </button>

              {showWalletMenu && (
                <div className="absolute right-0 mt-2 w-80 rounded-2xl border border-slate-200 bg-white p-3.5 shadow-2xl">
                  <div className="mb-2 text-[11px] font-bold uppercase tracking-wider text-slate-500">
                    100% Self-Custodial Sign In
                  </div>

                  {/* Primary Non-Crypto Passkey Smart Wallet CTA */}
                  {passkeyConnector && (
                    <button
                      type="button"
                      onClick={handleConnectPasskey}
                      className="mb-2.5 flex w-full flex-col gap-1 rounded-xl border border-cobalt-300 bg-[#0052FF] p-3 text-left text-white shadow-md transition hover:bg-[#003ECC]"
                    >
                      <div className="flex items-center justify-between gap-2">
                        <span className="inline-flex items-center gap-1.5 text-xs font-extrabold">
                          <Fingerprint className="h-4 w-4" />
                          Continue with Face ID / Passkey
                        </span>
                        <span className="rounded-md bg-white/20 px-1.5 py-0.5 text-[9px] font-bold">
                          No Wallet Needed
                        </span>
                      </div>
                      <span className="text-[10px] leading-snug text-cobalt-100">
                        Creates a self-custodial Base Smart Wallet on your device — zero seed
                        phrase, zero browser extension, 1-tap batched actions.
                      </span>
                    </button>
                  )}

                  {DEV_LOCAL_FORK_ENABLED && settings.mode === "local-fork" && (
                    <button
                      type="button"
                      onClick={() => {
                        setUseLocalDevSigner((v) => !v);
                        setShowWalletMenu(false);
                      }}
                      className={`mb-2 flex w-full items-center justify-between rounded-xl border p-2.5 text-left text-xs ${
                        useLocalDevSigner
                          ? "border-cobalt-300 bg-cobalt-50 text-cobalt-800"
                          : "border-slate-200 bg-slate-50 text-slate-700 hover:border-slate-300"
                      }`}
                    >
                      <span className="flex items-center gap-1.5 font-semibold">
                        <Terminal className="h-3.5 w-3.5" />
                        Anvil Fork Dev Wallet (#0)
                      </span>
                      <span className="text-[10px] font-bold">
                        {useLocalDevSigner ? "Active" : "Use"}
                      </span>
                    </button>
                  )}

                  <div className="mb-1.5 mt-1 text-[10px] font-bold uppercase tracking-wider text-slate-400">
                    Or Connect Existing Crypto Wallet
                  </div>

                  <div className="space-y-1.5">
                    {browserConnectors.map((connector) => (
                      <button
                        key={connector.uid}
                        type="button"
                        onClick={() => {
                          setUseLocalDevSigner(false);
                          setWatchedAddress(null);
                          connect({ connector });
                          setShowWalletMenu(false);
                        }}
                        className="flex w-full items-center justify-between rounded-xl border border-slate-200 bg-slate-50/70 px-3 py-2 text-xs font-semibold text-slate-800 transition hover:border-cobalt-400 hover:bg-cobalt-50/60"
                      >
                        <span>{connector.name} (EIP-6963)</span>
                        <span className="text-[10px] font-bold text-cobalt-600">Connect</span>
                      </button>
                    ))}
                  </div>

                  {!effectiveAddress && watchedAddress && (
                    <div className="mt-2.5 border-t border-slate-100 pt-2.5">
                      <button
                        type="button"
                        onClick={() => {
                          setWatchedAddress(null);
                          setShowWalletMenu(false);
                        }}
                        className="flex w-full items-center justify-between rounded-xl border border-cobalt-200 bg-cobalt-50 px-3 py-2 text-left text-xs font-semibold text-cobalt-700 hover:bg-cobalt-100"
                      >
                        <span className="flex items-center gap-1.5">
                          <Eye className="h-3.5 w-3.5" />
                          Clear Read-Only Preview
                        </span>
                        <span className="font-mono text-[10px]">
                          {shortAddr(watchedAddress)}
                        </span>
                      </button>
                    </div>
                  )}

                  {wagmiConnected && (
                    <button
                      type="button"
                      onClick={() => {
                        disconnect();
                        setShowWalletMenu(false);
                      }}
                      className="mt-2 w-full rounded-xl border border-rose-200 bg-rose-50 py-1.5 text-xs font-semibold text-rose-700 hover:bg-rose-100"
                    >
                      Disconnect Browser Wallet
                    </button>
                  )}
                </div>
              )}
            </div>
          </div>
        </div>
      </header>

      {/* Main Content */}
      <main className="mx-auto max-w-7xl px-4 py-7 sm:px-6">
        {/* Transaction Feedback Banner */}
        {txBanner && (
          <div
            className={`mb-5 flex items-center justify-between rounded-2xl border px-4 py-3 text-xs font-semibold shadow-sm ${
              txBanner.type === "ok"
                ? "border-teal-200 bg-teal-50 text-teal-900"
                : "border-rose-200 bg-rose-50 text-rose-900"
            }`}
          >
            <span className="flex items-center gap-2">
              <CheckCircle2 className="h-4 w-4 shrink-0" />
              {txBanner.msg}
            </span>
            <button
              type="button"
              onClick={() => setTxBanner(null)}
              className="text-slate-600 hover:text-slate-950"
            >
              Dismiss
            </button>
          </div>
        )}

        {/* Custom Contract Override Warning */}
        {hasCustomContractOverrides(settings) && (
          <div className="mb-5 flex flex-wrap items-center justify-between gap-2 rounded-2xl border border-amber-300 bg-amber-50 px-4 py-3 text-xs text-amber-950 shadow-sm">
            <span>
              <strong>Custom Contract Override Active:</strong> Your browser is using non-canonical
              contract addresses from local storage. Verify addresses before signing any transaction.
            </span>
            <button
              type="button"
              onClick={() => setShowSettingsModal(true)}
              className="rounded-lg bg-amber-200/80 px-3 py-1.5 font-bold text-amber-950 hover:bg-amber-300"
            >
              Inspect / Reset
            </button>
          </div>
        )}

        {/* RPC Warning or Unconfigured Registry */}
        {(rpcError || (settings.release !== "v4" && settings.factory === zeroAddress)) && (
          <div className="mb-5 rounded-2xl border border-amber-300 bg-amber-50 p-4 text-xs text-amber-950 shadow-sm">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <span>
                {settings.release !== "v4" && settings.factory === zeroAddress
                  ? "No VaultFactory address configured yet. Deploy to local Base fork or configure Base Mainnet registry addresses."
                  : `RPC Connection Notice: ${rpcError}`}
              </span>
              <button
                type="button"
                onClick={() => setShowSettingsModal(true)}
                className="rounded-lg bg-amber-200/80 px-3 py-1.5 font-bold text-amber-950 hover:bg-amber-300"
              >
                Configure RPC / Addresses
              </button>
            </div>
          </div>
        )}

        {/* DETAILED VAULT ANALYTICS VIEW */}
        {selectedDetailVault ? (
          <VaultDetailView
            vault={selectedDetailVault}
            allVaults={vaults}
            history={
              historyByVault[selectedDetailVault.coreVault.toLowerCase()] ?? null
            }
            loadingHistory={loadingHistory}
            userPerf={
              userPerfByVault[selectedDetailVault.coreVault.toLowerCase()] ?? null
            }
            latestBlock={latestBlock}
            isConnected={isConnected}
            watchedAddress={watchedAddress}
            onSetWatchedAddress={setWatchedAddress}
            busyAction={busyAction}
            onBack={() => selectDetailVault(null)}
            onSelectVault={(addr) => selectDetailVault(addr)}
            onRefresh={async () => {
              await fetchSummaries();
              await refreshHistories(vaults, null);
            }}
            onClaimAero={handleClaimAero}
            onZapETH={handleZapETH}
            onZapSingle={handleZapSingle}
            onDepositDual={handleDepositDual}
            onWithdraw={handleWithdraw}
            onToggleAutoCompound={handleToggleAutoCompound}
            onSelfKeeperAction={handleSelfKeeperAction}
          />
        ) : activeNav === "portfolio" ? (
          <PortfolioDashboard
            settings={settings}
            userAddress={lensQueryAddress}
            isConnected={isConnected}
            watchedAddress={watchedAddress}
            onSetWatchedAddress={setWatchedAddress}
            onOpenConnectMenu={() => setShowWalletMenu(true)}
            vaults={vaults}
            metaSnap={metaSnap}
            historyByVault={historyByVault}
            metaHistory={metaHistory}
            userPerfByVault={userPerfByVault}
            userMetaPerf={userMetaPerf}
            latestBlock={latestBlock}
            onJumpToMetaVault={() => switchNav("flagships")}
            onOpenVaultModal={(v, tab) => setModalState({ coreVault: v.coreVault, tab })}
            onOpenVaultDetail={(addr) => selectDetailVault(addr)}
            onRefreshAll={async () => {
              await fetchSummaries();
              await refreshHistories(vaults, null);
            }}
          />
        ) : activeNav === "loans" ? (
          <SelfRepayingLoansTab
            settings={settings}
            publicClient={publicClient}
            userAddress={lensQueryAddress}
            isConnected={isConnected}
            busyAction={busyAction}
            metaSnap={metaSnap}
            ethBtcSnap={ethBtcSnap}
            smartWalletCaps={smartWalletCaps}
            onJumpToVaults={() => switchNav("flagships")}
            onSwitchToV4={() => handleSwitchRelease("v4")}
            onOpenConnectMenu={() => setShowWalletMenu(true)}
            onQuickPasskeyConnect={passkeyConnector ? handleConnectPasskey : undefined}
            onOpenFiatModal={openGlobalFiatModal}
            onExecuteBatchCalls={runBatchCalls}
            onExecuteTx={async (label, fn, successMsg) => {
              return runTx(
                label,
                async () => {
                  const h = await fn();
                  if (!h) throw new Error("Transaction hash unavailable");
                  return h as `0x${string}`;
                },
                successMsg
              );
            }}
            getWalletClient={async () => getActiveWalletClient()}
          />
        ) : activeNav === "calculator" ? (
          <>
            <section className="rounded-3xl border border-slate-200/90 bg-white p-6 shadow-card">
              <div className="flex flex-wrap items-center justify-between gap-4">
                <div className="max-w-2xl">
                  <div className="inline-flex items-center gap-1.5 rounded-full border border-cobalt-200 bg-cobalt-50 px-3 py-1 text-xs font-bold text-cobalt-700">
                    <ShieldCheck className="h-3.5 w-3.5" />
                    zlp.fi · 0% Protocol Fees Forever · Immutable &amp; Ownerless
                  </div>
                  <h1 className="mt-3 text-2xl font-extrabold tracking-tight text-slate-950 sm:text-3xl">
                    Live Base Mainnet Proof &amp;{" "}
                    <span className="bg-gradient-to-r from-[#0052FF] to-sky-600 bg-clip-text text-transparent">
                      0% Fee-Savings Calculator
                    </span>
                  </h1>
                  <p className="mt-2 text-sm leading-relaxed text-slate-600">
                    Model exactly how much yield tight-band liquidity providers lose to{" "}
                    <strong className="text-slate-900">0.15% per-rebalance</strong> and{" "}
                    <strong className="text-slate-900">2%–20% compounding / performance fees</strong>{" "}
                    — verified alongside zlp.fi&apos;s live immutable Base Mainnet vault telemetry.
                  </p>
                </div>
                <button
                  type="button"
                  onClick={() => switchNav("flagships")}
                  className="inline-flex items-center gap-2 rounded-xl bg-[#0052FF] px-4 py-2.5 text-xs font-bold text-white shadow-md shadow-cobalt-600/20 hover:bg-[#003ECC]"
                >
                  <Sparkles className="h-4 w-4" />
                  Explore Live Vaults →
                </button>
              </div>
            </section>

            <LiveProofAndCalculator
              metaSnap={metaSnap}
              metaHistory={metaHistory}
              vaults={vaults}
              historyByVault={historyByVault}
              latestBlock={latestBlock}
              metaDeployBlock={settings.metaDeployBlock}
              metaVaultAddress={settings.metaVault}
              totalTvlUsdX18={totalTvlUsdX18}
              weightedAprBps={avgAprBps}
              userHodlDiffUsd={totalUserHodlDiffUsd}
              standalone
              onJumpToVaults={() => switchNav("flagships")}
            />
          </>
        ) : (
          <>
            {/* Live Autopilot Mission Control Command Deck Hero */}
            <CommandDeckHero
              release={settings.release}
              metaSnap={metaSnap}
              ethBtcSnap={ethBtcSnap}
              totalTvlUsdX18={totalTvlUsdX18}
              weightedNetOfLvrAprBps={weightedNetOfLvrAprBps}
              avgAprBps={avgAprBps}
              totalUserUsdX18={totalUserUsdX18}
              totalUserHodlDiffUsd={totalUserHodlDiffUsd}
              hasActivePositionView={hasActivePositionView}
              isConnected={isConnected}
              watchedAddress={watchedAddress}
              onJumpToUsdc={() => {
                if (activeNav !== "flagships") switchNav("flagships");
                setTimeout(
                  () =>
                    document
                      .getElementById("zlp-usdc-vault")
                      ?.scrollIntoView({ behavior: "smooth" }),
                  50
                );
              }}
              onJumpToEthBtc={() => {
                if (activeNav !== "flagships") switchNav("flagships");
                setTimeout(
                  () =>
                    document
                      .getElementById("zlp-ethbtc-vault")
                      ?.scrollIntoView({ behavior: "smooth" }),
                  50
                );
              }}
              onJumpToLab={() => {
                if (activeNav !== "flagships") switchNav("flagships");
                setTimeout(
                  () =>
                    document
                      .getElementById("zlp-cinema")
                      ?.scrollIntoView({ behavior: "smooth" }),
                  50
                );
              }}
              onOpenLoans={() => switchNav("loans")}
              onOpenPortfolio={() => switchNav("portfolio")}
              onOpenCalculator={() => switchNav("calculator")}
              onClearWatch={() => setWatchedAddress(null)}
            />

            {/* Quick Callout Bar When Active Positions Exist */}
            {activePositionCount > 0 && (
              <div className="mt-4 flex flex-wrap items-center justify-between gap-3 rounded-2xl border border-cobalt-200 bg-gradient-to-r from-cobalt-50 via-sky-50/70 to-amber-50/50 px-5 py-3 text-xs shadow-sm">
                <div className="flex items-center gap-2.5 text-slate-700">
                  <span className="h-2.5 w-2.5 animate-pulse rounded-full bg-[#0052FF]" />
                  <span>
                    <strong className="text-slate-950">
                      {activePositionCount} Active Vault Position
                      {activePositionCount === 1 ? "" : "s"}
                    </strong>{" "}
                    ({formatUsd(totalUserUsdX18, true)} live value) earning 0%-fee autonomous yield
                  </span>
                </div>
                <button
                  type="button"
                  onClick={() => switchNav("portfolio")}
                  className="inline-flex items-center gap-1.5 rounded-xl bg-[#0052FF] px-3.5 py-1.5 text-xs font-bold text-white shadow-sm hover:bg-[#003ECC]"
                >
                  <PieChart className="h-3.5 w-3.5" />
                  View Portfolio &amp; Performance Chart →
                </button>
              </div>
            )}

            {/* VIEW 1: AUTOPILOT CINEMA + DUAL AUTO-PILOT META-VAULTS + LAB + UNDERLYING VAULTS */}
            {activeNav === "flagships" && (
              <>
                <AutopilotCinema
                  onDepositVault={(kind) =>
                    document
                      .getElementById(kind === "usdc" ? "zlp-usdc-vault" : "zlp-ethbtc-vault")
                      ?.scrollIntoView({ behavior: "smooth" })
                  }
                />

                {settings.metaVault !== zeroAddress && (
                  <MetaVaultHeroCard
                    protocolRelease={settings.release}
                    metaVaultAddress={settings.metaVault}
                    snap={metaSnap}
                    candidateVaults={vaults}
                    history={metaHistory}
                    userPerf={userMetaPerf}
                    latestBlock={latestBlock}
                    hasActivePositionView={hasActivePositionView}
                    isConnected={isConnected}
                    busyAction={busyAction}
                    smartWalletCaps={smartWalletCaps}
                    onOpenConnectMenu={() => setShowWalletMenu(true)}
                    onQuickPasskeyConnect={passkeyConnector ? handleConnectPasskey : undefined}
                    onOpenFiatModal={openGlobalFiatModal}
                    onDepositUsdc={handleMetaDepositUsdc}
                    onWithdrawUsdc={handleMetaWithdrawUsdc}
                    onEmergencyWithdraw={handleMetaEmergencyWithdraw}
                    onRotate={handleMetaRotate}
                    onCompoundAero={handleMetaCompoundAero}
                    onPokeVolatility={
                      settings.release === "v4" || settings.release === "v3"
                        ? handleMetaPokeVol
                        : undefined
                    }
                    onOpenUnderlyingVault={(addr) => selectDetailVault(addr)}
                  />
                )}

                {(settings.release === "v4" || settings.release === "v3") &&
                  settings.ethBtcMetaVault !== zeroAddress && (
                    <EthBtcMetaVaultHeroCard
                      protocolRelease={settings.release}
                      metaVaultAddress={settings.ethBtcMetaVault}
                      snap={ethBtcSnap}
                      candidateVaults={vaults}
                      history={ethBtcHistory}
                      latestBlock={latestBlock}
                      hasActivePositionView={hasActivePositionView}
                      isConnected={isConnected}
                      busyAction={busyAction}
                      smartWalletCaps={smartWalletCaps}
                      onOpenConnectMenu={() => setShowWalletMenu(true)}
                      onQuickPasskeyConnect={passkeyConnector ? handleConnectPasskey : undefined}
                      onOpenFiatModal={openGlobalFiatModal}
                      onDepositWeth={handleEthBtcDepositWeth}
                      onDepositUsdc={handleEthBtcDepositUsdc}
                      onWithdrawWeth={handleEthBtcWithdrawWeth}
                      onWithdrawUsdc={handleEthBtcWithdrawUsdc}
                      onEmergencyWithdraw={handleEthBtcEmergencyWithdraw}
                      onRotate={handleEthBtcRotate}
                      onCompoundAero={handleEthBtcCompoundAero}
                      onPokeVolatility={handleEthBtcPokeVol}
                      onOpenUnderlyingVault={(addr) => selectDetailVault(addr)}
                    />
                  )}

                {/* Live ETH/USD, BTC/USD & ETH/BTC Price Charts with On-Chain Active LP vs. Idle Bunker Proof */}
                {(settings.release === "v4" || settings.release === "v3") &&
                  settings.metaVault !== zeroAddress && (
                    <LiveRegimeProofChart
                      settings={settings}
                      publicClient={publicClient}
                      latestBlock={latestBlock}
                      metaSnap={metaSnap}
                      metaHistory={metaHistory}
                      ethBtcSnap={ethBtcSnap}
                      ethBtcHistory={ethBtcHistory}
                    />
                  )}

                {/* Interactive ZLP v4 Autopilot Sandbox: Regime Brain, Zero-Swap Trailing & Real Crash Replay */}
                <AutopilotLab
                  metaSnap={metaSnap}
                  ethBtcSnap={ethBtcSnap}
                  onJumpToVault={(kind) =>
                    document
                      .getElementById(kind === "usdc" ? "zlp-usdc-vault" : "zlp-ethbtc-vault")
                      ?.scrollIntoView({ behavior: "smooth" })
                  }
                />

                {/* Viral Launch Showcase: Live On-Chain Proof + 0% Fee-Savings Calculator */}
                <LiveProofAndCalculator
                  metaSnap={metaSnap}
                  metaHistory={metaHistory}
                  vaults={vaults}
                  historyByVault={historyByVault}
                  latestBlock={latestBlock}
                  metaDeployBlock={settings.metaDeployBlock}
                  metaVaultAddress={settings.metaVault}
                  totalTvlUsdX18={totalTvlUsdX18}
                  weightedAprBps={avgAprBps}
                  userHodlDiffUsd={totalUserHodlDiffUsd}
                />

                <section className="mt-9">
                  <div className="mb-4 flex flex-wrap items-center justify-between gap-2">
                    <div>
                      <h2 className="text-lg font-extrabold tracking-tight text-slate-950">
                        {settings.release === "v4"
                          ? "Underlying Automated LP Vaults (6-Vault Zero-Swap zlpCORE Universe)"
                          : settings.release === "v3"
                          ? "Individual Automated LP Vaults (9-Vault Tight & Wide Bunker Universe)"
                          : "Individual Automated LP Vaults (CL100 & CL50 Universe)"}
                      </h2>
                      <p className="text-xs text-slate-500">
                        Direct concentrated LP vaults powering the Auto-Pilot Meta-Vault — open any
                        vault for live range telemetry, cost-basis PnL vs. HODL, and on-chain logs
                      </p>
                    </div>
                    <button
                      type="button"
                      onClick={async () => {
                        await fetchSummaries();
                        await refreshHistories(vaults, null);
                      }}
                      className="inline-flex items-center gap-1.5 rounded-xl border border-slate-200 bg-white px-3.5 py-1.5 text-xs font-semibold text-slate-700 shadow-sm transition hover:border-cobalt-400 hover:text-slate-950"
                    >
                      <RefreshCw
                        className={`h-3.5 w-3.5 ${
                          loadingVaults || loadingHistory ? "animate-spin text-[#0052FF]" : ""
                        }`}
                      />
                      Refresh On-Chain
                    </button>
                  </div>

                  {loadingVaults && vaults.length === 0 ? (
                    <div className="grid gap-5 md:grid-cols-3">
                      {[0, 1, 2].map((i) => (
                        <div
                          key={i}
                          className="h-96 animate-pulse rounded-2xl border border-slate-200 bg-white/80"
                        />
                      ))}
                    </div>
                  ) : (
                    <div className="grid gap-5 md:grid-cols-2 lg:grid-cols-3">
                      {flagshipVaults.map((v) => {
                        const k = v.coreVault.toLowerCase();
                        return (
                          <VaultCard
                            key={v.coreVault}
                            vault={v}
                            history={historyByVault[k] ?? null}
                            userPerf={userPerfByVault[k] ?? null}
                            isMetaCandidate={metaCandidateSet.has(k)}
                            isMetaActiveTarget={Boolean(
                              (metaSnap && metaSnap.activeCoreVault.toLowerCase() === k) ||
                                (ethBtcSnap && ethBtcSnap.activeCoreVault.toLowerCase() === k)
                            )}
                            hasActivePositionView={hasActivePositionView}
                            isConnected={isConnected}
                            busyAction={busyAction}
                            onOpenModal={(vault, tab) =>
                              setModalState({ coreVault: vault.coreVault, tab })
                            }
                            onOpenDetail={(vault) => selectDetailVault(vault.coreVault)}
                            onQuickToggleAutoCompound={(vault, enable) =>
                              handleToggleAutoCompound(vault, enable)
                            }
                            onQuickClaimAero={handleClaimAero}
                          />
                        );
                      })}
                    </div>
                  )}
                </section>
              </>
            )}

            {/* VIEW 2: EXPLORE COMMUNITY VAULTS & FACTORY WIZARD */}
            {activeNav === "explore" && (
              <section className="mt-7 space-y-8">
                <div>
                  <div className="mb-4 flex flex-wrap items-center justify-between gap-3">
                    <div>
                      <h2 className="text-lg font-extrabold tracking-tight text-slate-950">
                        Community &amp; Ecosystem Vaults
                      </h2>
                      <p className="text-xs text-slate-500">
                        Permissionlessly deployed 0%-fee vaults across Base Slipstream pools
                      </p>
                    </div>
                    <input
                      type="text"
                      value={searchQuery}
                      onChange={(e) => setSearchQuery(e.target.value)}
                      placeholder="Filter by token symbol or address…"
                      className="w-full rounded-xl border border-slate-200 bg-white px-3.5 py-2 text-xs text-slate-900 shadow-sm outline-none focus:border-[#0052FF] sm:w-72"
                    />
                  </div>

                  {communityVaults.length === 0 ? (
                    <div className="rounded-2xl border border-slate-200 bg-white p-8 text-center text-sm text-slate-500 shadow-sm">
                      No matching community vaults yet — deploy one below using the
                      Permissionless Two-Tier Factory.
                    </div>
                  ) : (
                    <div className="grid gap-5 md:grid-cols-2 lg:grid-cols-3">
                      {communityVaults.map((v) => {
                        const k = v.coreVault.toLowerCase();
                        return (
                          <VaultCard
                            key={v.coreVault}
                            vault={v}
                            history={historyByVault[k] ?? null}
                            userPerf={userPerfByVault[k] ?? null}
                            hasActivePositionView={hasActivePositionView}
                            isConnected={isConnected}
                            busyAction={busyAction}
                            onOpenModal={(vault, tab) =>
                              setModalState({ coreVault: vault.coreVault, tab })
                            }
                            onOpenDetail={(vault) => selectDetailVault(vault.coreVault)}
                            onQuickToggleAutoCompound={(vault, enable) =>
                              handleToggleAutoCompound(vault, enable)
                            }
                            onQuickClaimAero={handleClaimAero}
                          />
                        );
                      })}
                    </div>
                  )}
                </div>

                <CreateVaultWizard
                  settings={settings}
                  isConnected={isConnected}
                  busyAction={busyAction}
                  onCreateVault={handleCreateVault}
                />
              </section>
            )}
          </>
        )}
      </main>

      {/* Public Anti-Phishing & Independent Protocol Disclosure Footer */}
      <footer className="mt-16 border-t border-slate-200/90 bg-white/85">
        <div className="mx-auto max-w-7xl px-4 py-8 sm:px-6">
          <div className="flex flex-col justify-between gap-6 md:flex-row md:items-start">
            <div className="max-w-xl space-y-2">
              <FreevertLogo size="sm" />
              <p className="text-xs leading-relaxed text-slate-600">
                <strong className="text-slate-900">
                  zlp.fi · 0% Protocol Fees Forever · Immutable &amp; Ownerless.
                </strong>{" "}
                zlp.fi is an open-source, static Permaweb interface to immutable, ownerless Base
                Mainnet smart contracts (
                {settings.release === "v4" ? (
                  <>
                    <code className="font-mono text-slate-700">zlp.fi v4</code> /{" "}
                    <code className="font-mono text-slate-700">zlpUSDC</code> /{" "}
                    <code className="font-mono text-slate-700">zlpETHBTC</code>
                  </>
                ) : settings.release === "v3" ? (
                  <>
                    <code className="font-mono text-slate-700">v3 Legacy</code> /{" "}
                    <code className="font-mono text-slate-700">fvMETA-USDC</code> /{" "}
                    <code className="font-mono text-slate-700">fvMETA-ETHBTC</code>
                  </>
                ) : (
                  <code className="font-mono text-slate-700">{settings.release} Legacy</code>
                )}
                ). No admin keys, no upgradable proxies, and Emergency Raw Exit is unconditionally
                open on-chain.
              </p>
              <div className="flex flex-wrap items-center gap-x-4 gap-y-1.5 pt-1 text-[11px] font-medium text-slate-500">
                <a
                  href="https://x.com/zlp_fi"
                  target="_blank"
                  rel="noopener noreferrer"
                  className="inline-flex items-center gap-1 hover:text-slate-900"
                >
                  X (@zlp_fi) <ExternalLink className="h-2.5 w-2.5" />
                </a>
                <a
                  href="https://github.com/zlp-fi/zlp"
                  target="_blank"
                  rel="noopener noreferrer"
                  className="inline-flex items-center gap-1 hover:text-slate-900"
                >
                  GitHub <ExternalLink className="h-2.5 w-2.5" />
                </a>
                <a
                  href="https://github.com/zlp-fi/zlp/blob/main/docs/WHITEPAPER.md"
                  target="_blank"
                  rel="noopener noreferrer"
                  className="inline-flex items-center gap-1 hover:text-slate-900"
                >
                  Whitepaper <ExternalLink className="h-2.5 w-2.5" />
                </a>
                <a
                  href="https://github.com/zlp-fi/zlp/blob/main/docs/USER_GUIDE.md"
                  target="_blank"
                  rel="noopener noreferrer"
                  className="inline-flex items-center gap-1 hover:text-slate-900"
                >
                  User Guide <ExternalLink className="h-2.5 w-2.5" />
                </a>
                <a
                  href="https://gateway.irys.xyz/CLP1V1qN2prQNhQYd4vxLBnsGeZ9TwxMU6hrmPeQCKxe/"
                  target="_blank"
                  rel="noopener noreferrer"
                  className="inline-flex items-center gap-1 hover:text-slate-900"
                >
                  Arweave Mirror <ExternalLink className="h-2.5 w-2.5" />
                </a>
              </div>
            </div>

            <div className="flex flex-wrap items-center gap-2 text-xs">
              {settings.metaVault !== zeroAddress && (
                <a
                  href={`https://basescan.org/address/${settings.metaVault}`}
                  target="_blank"
                  rel="noopener noreferrer"
                  className="inline-flex items-center gap-1 rounded-lg border border-slate-200 bg-slate-50 px-2.5 py-1.5 font-mono text-[11px] font-medium text-slate-700 hover:border-cobalt-400 hover:text-cobalt-700"
                >
                  {settings.release === "v4" ? "zlpUSDC" : "fvMETA-USDC"}{" "}
                  <ExternalLink className="h-3 w-3" />
                </a>
              )}
              {(settings.release === "v4" || settings.release === "v3") &&
                settings.ethBtcMetaVault !== zeroAddress && (
                  <a
                    href={`https://basescan.org/address/${settings.ethBtcMetaVault}`}
                    target="_blank"
                    rel="noopener noreferrer"
                    className="inline-flex items-center gap-1 rounded-lg border border-slate-200 bg-slate-50 px-2.5 py-1.5 font-mono text-[11px] font-medium text-slate-700 hover:border-teal-400 hover:text-teal-700"
                  >
                    {settings.release === "v4" ? "zlpETHBTC" : "fvMETA-ETHBTC"}{" "}
                    <ExternalLink className="h-3 w-3" />
                  </a>
                )}
              {settings.selfRepayController !== zeroAddress && (
                <a
                  href={`https://basescan.org/address/${settings.selfRepayController}`}
                  target="_blank"
                  rel="noopener noreferrer"
                  className="inline-flex items-center gap-1 rounded-lg border border-slate-200 bg-slate-50 px-2.5 py-1.5 font-mono text-[11px] font-medium text-slate-700 hover:border-cobalt-400 hover:text-cobalt-700"
                >
                  Self-Repay <ExternalLink className="h-3 w-3" />
                </a>
              )}
              {settings.factory !== zeroAddress && (
                <a
                  href={`https://basescan.org/address/${settings.factory}`}
                  target="_blank"
                  rel="noopener noreferrer"
                  className="inline-flex items-center gap-1 rounded-lg border border-slate-200 bg-slate-50 px-2.5 py-1.5 font-mono text-[11px] font-medium text-slate-700 hover:border-cobalt-400 hover:text-cobalt-700"
                >
                  Factory <ExternalLink className="h-3 w-3" />
                </a>
              )}
              {settings.router !== zeroAddress && (
                <a
                  href={`https://basescan.org/address/${settings.router}`}
                  target="_blank"
                  rel="noopener noreferrer"
                  className="inline-flex items-center gap-1 rounded-lg border border-slate-200 bg-slate-50 px-2.5 py-1.5 font-mono text-[11px] font-medium text-slate-700 hover:border-cobalt-400 hover:text-cobalt-700"
                >
                  Router <ExternalLink className="h-3 w-3" />
                </a>
              )}
              <button
                type="button"
                onClick={() => setShowSettingsModal(true)}
                className="inline-flex items-center gap-1 rounded-lg border border-cobalt-200 bg-cobalt-50 px-2.5 py-1.5 text-[11px] font-semibold text-cobalt-700 hover:bg-cobalt-100"
              >
                <Server className="h-3 w-3" />
                RPC &amp; Contracts ({settings.release})
              </button>
            </div>
          </div>

          <div className="mt-6 flex flex-wrap items-center justify-between gap-2 border-t border-slate-100 pt-4 text-[11px] text-slate-400">
            <span>
              Base Mainnet (Chain ID 8453) · 100% Client-Side Static Bundle · Zero Analytics or
              Wallet Trackers
            </span>
            <span>
              Use at your own risk · Smart contract &amp; impermanent loss risks apply
            </span>
          </div>
        </div>
      </footer>

      {/* Modals */}
      {selectedModalVault && modalState && (
        <VaultActionModal
          vault={selectedModalVault}
          initialTab={modalState.tab}
          isConnected={isConnected}
          busyAction={busyAction}
          onClose={() => setModalState(null)}
          onOpenDetailView={(vault) => selectDetailVault(vault.coreVault)}
          onZapETH={handleZapETH}
          onZapSingle={handleZapSingle}
          onDepositDual={handleDepositDual}
          onWithdraw={handleWithdraw}
          onToggleAutoCompound={handleToggleAutoCompound}
          onSelfKeeperAction={handleSelfKeeperAction}
        />
      )}

      {showSettingsModal && (
        <DecentralizationModal
          settings={settings}
          latestBlock={latestBlock}
          rpcLatencyMs={rpcLatencyMs}
          onSwitchRelease={handleSwitchRelease}
          onUpdate={(next) => {
            setSettings(next);
            setUseLocalDevSigner(DEV_LOCAL_FORK_ENABLED && next.mode === "local-fork");
          }}
          onClose={() => setShowSettingsModal(false)}
        />
      )}

      {/* Global Zero-Custody Fiat Onramp / Offramp / Card Transfer Modal */}
      <FiatRampModal
        isOpen={globalFiatModal.open}
        onClose={() => {
          setGlobalFiatModal((prev) => ({ ...prev, open: false, returnRef: null }));
          void fetchSummaries();
        }}
        initialTab={globalFiatModal.tab}
        initialAsset={globalFiatModal.asset}
        initialUsdAmount={globalFiatModal.usdAmount}
        initialCryptoAmount={globalFiatModal.cryptoAmount}
        preferWethUnwrap={globalFiatModal.preferWethUnwrap}
        initialReturnRef={globalFiatModal.returnRef}
        publicClient={publicClient}
        userAddress={lensQueryAddress}
        isConnected={isConnected}
        busyAction={busyAction}
        smartWalletCaps={smartWalletCaps}
        onOpenConnectMenu={() => setShowWalletMenu(true)}
        onQuickPasskeyConnect={passkeyConnector ? handleConnectPasskey : undefined}
        onExecuteBatchCalls={runBatchCalls}
        onExecuteTx={async (label, fn, successMsg) => {
          return runTx(
            label,
            async () => {
              const h = await fn();
              if (!h) throw new Error("Transaction hash unavailable");
              return h as `0x${string}`;
            },
            successMsg
          );
        }}
        getWalletClient={async () => getActiveWalletClient()}
      />
    </div>
  );
};
