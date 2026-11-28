import React, { useCallback, useEffect, useMemo, useState } from "react";
import { type Address, encodeFunctionData, formatUnits, parseUnits, zeroAddress } from "viem";
import {
  ArrowDownToLine,
  ArrowRight,
  ArrowUpFromLine,
  Award,
  Building2,
  CheckCircle2,
  Coins,
  CreditCard,
  ExternalLink,
  Fingerprint,
  Flame,
  Info,
  Layers,
  PauseCircle,
  PlayCircle,
  RefreshCw,
  Repeat,
  Shield,
  ShieldAlert,
  ShieldCheck,
  ShieldOff,
  Sparkles,
  TrendingDown,
  TrendingUp,
  Unlock,
  Wallet,
  X,
  Zap
} from "lucide-react";

import {
  CORE_VAULT_V4_READ_ABI,
  ERC20_ABI,
  FREEVERT_META_ORACLE_ABI,
  FREEVERT_SELF_REPAY_CONTROLLER_ABI,
  MORPHO_BLUE_ABI,
  MORPHO_IRM_ABI,
  USDC_META_VAULT_V4_ABI
} from "../config/abis";
import {
  MORPHO_BLUE_BASE,
  type ProtocolConnectionSettings
} from "../config/network";
import {
  isStaticPermawebHost,
  readOfframpReturnParams,
  type RampAsset
} from "../utils/coinbaseRamp";
import { formatUsd, shortAddr } from "../utils/format";
import {
  type EthBtcSnapshotData,
  type MetaVaultSnapshotData
} from "../utils/metaVaultHistory";
import {
  type BatchCall,
  type SmartWalletCapabilities
} from "../utils/smartWalletBatch";
import type { FiatRampTab } from "./FiatRampModal";

type MarketKey = "usdc-meta" | "ethbtc-usdc" | "ethbtc-weth";
type StrategyMode = "principal-protected" | "turbo-sweep" | "loop-1-5x";

interface MarketSpec {
  key: MarketKey;
  title: string;
  subtitle: string;
  collateralSymbol: string;
  loanSymbol: "USDC" | "WETH";
  loanDecimals: number;
  lltvPct: number;
  preLiqTriggerPct: number;
  preLiqTargetPct: number;
  maxSafeLtvPct: number;
  defaultYieldAprPct: number;
  defaultBorrowAprPct: number;
  alchemixBenchAprPct: number;
  alchemixAsset: string;
  badge: string;
  badgeTone: "cobalt" | "teal" | "amber";
  likeKind: boolean;
  backtestHighlight: string;
}

const MARKETS: MarketSpec[] = [
  {
    key: "usdc-meta",
    title: "zlpUSDC → Borrow USDC",
    subtitle: "v4 Zero-Swap Auto-Pilot USDC Vault + 100% Cash Shelter · Real native USDC debt",
    collateralSymbol: "zlpUSDC",
    loanSymbol: "USDC",
    loanDecimals: 6,
    lltvPct: 77,
    preLiqTriggerPct: 68,
    preLiqTargetPct: 60,
    maxSafeLtvPct: 50,
    defaultYieldAprPct: 165,
    defaultBorrowAprPct: 8,
    alchemixBenchAprPct: 4.5,
    alchemixAsset: "alUSD",
    badge: "Fastest Payoff · Built-In Cash Shelter",
    badgeTone: "cobalt",
    likeKind: false,
    backtestHighlight: "Paid off 50% LTV in 5.3 mo (Turbo) / 10.5 mo (Principal-Protected) across 363d bear market"
  },
  {
    key: "ethbtc-weth",
    title: "zlpETHBTC → Borrow WETH",
    subtitle: "Like-Kind ETH/BTC LP collateral borrowing native WETH · Near-zero ETH crash liquidation risk",
    collateralSymbol: "zlpETHBTC",
    loanSymbol: "WETH",
    loanDecimals: 18,
    lltvPct: 86,
    preLiqTriggerPct: 78,
    preLiqTargetPct: 68,
    maxSafeLtvPct: 60,
    defaultYieldAprPct: 135,
    defaultBorrowAprPct: 4.5,
    alchemixBenchAprPct: 2.0,
    alchemixAsset: "alETH",
    badge: "Like-Kind Crash Shield · 86% LLTV",
    badgeTone: "teal",
    likeKind: true,
    backtestHighlight: "When ETH drops -50%, your WETH debt drops -50% in USD too — neutralizes Alchemix alETH!"
  },
  {
    key: "ethbtc-usdc",
    title: "zlpETHBTC → Borrow USDC",
    subtitle: "Keep 100% ETH + BTC upside while borrowing real spendable USDC that repays itself",
    collateralSymbol: "zlpETHBTC",
    loanSymbol: "USDC",
    loanDecimals: 6,
    lltvPct: 77,
    preLiqTriggerPct: 68,
    preLiqTargetPct: 60,
    maxSafeLtvPct: 45,
    defaultYieldAprPct: 135,
    defaultBorrowAprPct: 8,
    alchemixBenchAprPct: 4.5,
    alchemixAsset: "alUSD",
    badge: "Keep ETH+BTC Upside · Spend USDC",
    badgeTone: "amber",
    likeKind: false,
    backtestHighlight: "Paid off 35% LTV in 5.5 mo (Turbo) / 10.5 mo (25% LTV Principal-Protected) with 0 liquidations"
  }
];

interface OnChainPositionView {
  collateralShares: bigint;
  collateralUsdX18: bigint;
  collateralInLoanToken: bigint;
  debtAssets: bigint;
  debtShares: bigint;
  ltvBps: bigint;
  lltvBps: bigint;
  healthFactorX18: bigint;
  borrowAprBps: bigint;
  activeNetAprBps: bigint;
  oraclePrice: bigint;
  isAuthorized: boolean;
  canRepayNow: boolean;
  repayableLoanAmount: bigint;
  canSoftPreLiquidate: boolean;
  preLiqRepayAmount: bigint;
  config: {
    mode: number;
    allowNegativeNetSweep: boolean;
    maxWeeklyTrimBps: number;
    preLiqTriggerLtvBps: number;
    preLiqTargetLtvBps: number;
    preLiqBonusBps: number;
    maxRepaySlippageBps: number;
    minRepayInterval: number;
    lastRepayAt: number;
    principalFloorLoanAssets: bigint;
    lastTrackedCollateralShares: bigint;
    initialDebtSnapshot: bigint;
    cumulativeDebtRepaid: bigint;
  };
}

interface SimPoint {
  month: number;
  freevertDebt: number;
  freevertCollateral: number;
  alchemixDebt: number;
}

interface MorphoMarketParams {
  loanToken: Address;
  collateralToken: Address;
  oracle: Address;
  irm: Address;
  lltv: bigint;
}

interface MorphoMarketLiquidity {
  totalSupply: bigint;
  totalSupplyShares: bigint;
  totalBorrow: bigint;
  totalBorrowShares: bigint;
  lastUpdate: bigint;
  fee: bigint;
  available: bigint;
  utilizationPct: number;
  borrowApyPct: number | null;
  supplyApyPct: number | null;
  oracleHaircutPrice: bigint;
  oracleRawPrice: bigint;
  params: MorphoMarketParams | null;
}

interface UserLendState {
  supplyShares: bigint;
  suppliedAssets: bigint;
  walletLoanBalance: bigint;
  walletShareBalance: bigint;
}

type ActionPanelTab = "borrow" | "lend";
type LendSubMode = "supply" | "withdraw";
type CollateralSource = "loan-token" | "shares";

const ORACLE_PRICE_SCALE = 10n ** 36n;
const MORPHO_VIRTUAL_SHARES = 1_000_000n;
const MORPHO_VIRTUAL_ASSETS = 1n;

function safeParseUnits(raw: string, decimals: number): bigint {
  const cleaned = raw.trim().replace(/,/g, "");
  if (!cleaned || cleaned.startsWith("-")) return 0n;
  if (!/^\d*(\.\d*)?$/.test(cleaned)) return 0n;
  const [intPart = "0", fracPart = ""] = cleaned.split(".");
  const normalized =
    decimals > 0 && fracPart.length > 0
      ? `${intPart || "0"}.${fracPart.slice(0, decimals)}`
      : intPart || "0";
  try {
    return parseUnits(normalized, decimals);
  } catch {
    return 0n;
  }
}

function morphoSupplySharesToAssetsDown(
  supplyShares: bigint,
  totalSupplyAssets: bigint,
  totalSupplyShares: bigint
): bigint {
  if (supplyShares === 0n) return 0n;
  return (
    (supplyShares * (totalSupplyAssets + MORPHO_VIRTUAL_ASSETS)) /
    (totalSupplyShares + MORPHO_VIRTUAL_SHARES)
  );
}

// [H-05] Mirrors Morpho Blue's exact `wTaylorCompounded` interest accrual so supplied/borrow/available
//        balances match on-chain execution to the second.
function accrueMorphoInterest(
  totalSupplyAssets: bigint,
  totalBorrowAssets: bigint,
  lastUpdate: bigint,
  feeWad: bigint,
  ratePerSecWad: bigint
): { supplyAssets: bigint; borrowAssets: bigint } {
  const nowSec = BigInt(Math.floor(Date.now() / 1000));
  if (nowSec <= lastUpdate || ratePerSecWad === 0n || totalBorrowAssets === 0n) {
    return { supplyAssets: totalSupplyAssets, borrowAssets: totalBorrowAssets };
  }
  const elapsed = nowSec - lastUpdate;
  const WAD = 10n ** 18n;
  const firstTerm = ratePerSecWad * elapsed;
  const secondTerm = (firstTerm * firstTerm) / (2n * WAD);
  const thirdTerm = (secondTerm * firstTerm) / (3n * WAD);
  const interest = (totalBorrowAssets * (firstTerm + secondTerm + thirdTerm)) / WAD;
  const feeAmount = (interest * feeWad) / WAD;
  return {
    supplyAssets: totalSupplyAssets + interest - feeAmount,
    borrowAssets: totalBorrowAssets + interest
  };
}

function computeRateApyPct(ratePerSecWad: bigint): number {
  const perSec = Number(ratePerSecWad) / 1e18;
  if (!Number.isFinite(perSec) || perSec <= 0) return 0;
  const annual = Math.exp(Math.min(perSec * 31_536_000, 10)) - 1;
  return Math.max(0, annual * 100);
}

function formatTokenPrecise(raw: bigint, decimals: number, maxFrac = 4): string {
  const num = Number(formatUnits(raw, decimals));
  if (!Number.isFinite(num) || num === 0) return "0";
  if (num < 0.0001) return "< 0.0001";
  return num.toLocaleString(undefined, {
    minimumFractionDigits: 0,
    maximumFractionDigits: num >= 1000 ? 2 : maxFrac
  });
}

function trimUnitsForInput(raw: bigint, decimals: number, maxFrac = 6): string {
  const str = formatUnits(raw, decimals);
  const [i, f] = str.split(".");
  if (!f) return i;
  const sliced = f.slice(0, Math.min(decimals, maxFrac)).replace(/0+$/, "");
  return sliced ? `${i}.${sliced}` : i;
}

interface SelfRepayingLoansTabProps {
  settings: ProtocolConnectionSettings;
  publicClient: any;
  userAddress: Address;
  isConnected: boolean;
  busyAction: string | null;
  metaSnap: MetaVaultSnapshotData | null;
  ethBtcSnap: EthBtcSnapshotData | null;
  smartWalletCaps?: SmartWalletCapabilities;
  onJumpToVaults: () => void;
  onSwitchToV4?: () => void;
  onOpenConnectMenu: () => void;
  onQuickPasskeyConnect?: () => void;
  onOpenFiatModal?: (opts: {
    tab: FiatRampTab;
    asset?: RampAsset;
    usdAmount?: string;
    cryptoAmount?: string;
    preferWethUnwrap?: boolean;
    returnRef?: string | null;
  }) => void;
  onExecuteBatchCalls?: (
    label: string,
    calls: BatchCall[],
    successMsg: string
  ) => Promise<boolean>;
  onExecuteTx?: (
    actionKey: string,
    fn: () => Promise<string | undefined>,
    successMsg: string
  ) => Promise<boolean | void>;
  getWalletClient?: () => Promise<any>;
}

function formatNum(val: number, decimals = 0): string {
  if (!Number.isFinite(val)) return "0";
  return val.toLocaleString(undefined, {
    minimumFractionDigits: decimals,
    maximumFractionDigits: decimals
  });
}

function formatLoanVal(val: number, symbol: "USDC" | "WETH"): string {
  if (symbol === "USDC") return `$${formatNum(val, val < 1000 ? 2 : 0)}`;
  return `${formatNum(val, val < 10 ? 2 : 1)} WETH`;
}

export const SelfRepayingLoansTab: React.FC<SelfRepayingLoansTabProps> = ({
  settings,
  publicClient,
  userAddress,
  isConnected,
  busyAction,
  metaSnap,
  ethBtcSnap,
  smartWalletCaps,
  onJumpToVaults,
  onSwitchToV4,
  onOpenConnectMenu,
  onQuickPasskeyConnect,
  onOpenFiatModal,
  onExecuteBatchCalls,
  onExecuteTx,
  getWalletClient
}) => {
  const [selectedKey, setSelectedKey] = useState<MarketKey>("usdc-meta");
  const [actionTab, setActionTab] = useState<ActionPanelTab>("borrow");
  const [railMode, setRailMode] = useState<"crypto" | "usd">("crypto");
  const [lendSubMode, setLendSubMode] = useState<LendSubMode>("supply");
  const [lendInput, setLendInput] = useState<string>("");
  const [useMaxLend, setUseMaxLend] = useState<boolean>(false);

  const [strategyMode, setStrategyMode] = useState<StrategyMode>("principal-protected");
  const [collateralSource, setCollateralSource] = useState<CollateralSource>("loan-token");
  const [depositInput, setDepositInput] = useState<string>("50000");
  const [useMaxDeposit, setUseMaxDeposit] = useState<boolean>(false);
  const [sharesInput, setSharesInput] = useState<string>("");
  const [useMaxShares, setUseMaxShares] = useState<boolean>(false);

  const [ltvPct, setLtvPct] = useState<number>(35);
  const [yieldAprPct, setYieldAprPct] = useState<number>(165);
  const [borrowAprPct, setBorrowAprPct] = useState<number>(8);
  const [showAdvanced, setShowAdvanced] = useState<boolean>(false);
  const [hoverMonth, setHoverMonth] = useState<number | null>(null);

  // On-chain controller & Morpho Blue state
  const [marketIds, setMarketIds] = useState<Record<MarketKey, `0x${string}` | null>>({
    "usdc-meta": null,
    "ethbtc-usdc": null,
    "ethbtc-weth": null
  });
  const [marketLiquidity, setMarketLiquidity] = useState<
    Record<MarketKey, MorphoMarketLiquidity | null>
  >({
    "usdc-meta": null,
    "ethbtc-usdc": null,
    "ethbtc-weth": null
  });
  const [userLendState, setUserLendState] = useState<UserLendState>({
    supplyShares: 0n,
    suppliedAssets: 0n,
    walletLoanBalance: 0n,
    walletShareBalance: 0n
  });
  const [isAuthorizedOnMorpho, setIsAuthorizedOnMorpho] = useState<boolean | null>(null);
  const [activeCoreLocked, setActiveCoreLocked] = useState<boolean>(false);
  const [manualMode, setManualMode] = useState<"none" | "repay" | "reclaim">("none");
  const [manualInput, setManualInput] = useState<string>("");
  const [useMaxManual, setUseMaxManual] = useState<boolean>(false);
  const [positionView, setPositionView] = useState<OnChainPositionView | null>(null);
  const [loadingPosition, setLoadingPosition] = useState<boolean>(false);

  const [recentBorrowBanner, setRecentBorrowBanner] = useState<{
    amount: string;
    symbol: "USDC" | "WETH";
  } | null>(null);
  const isPermawebOrigin = useMemo(() => isStaticPermawebHost(), []);
  const canUseSmartBatch = Boolean(
    onExecuteBatchCalls &&
      (smartWalletCaps?.supportsBatching || smartWalletCaps?.supportsPaymaster)
  );

  const market = useMemo(
    () => MARKETS.find((m) => m.key === selectedKey) ?? MARKETS[0],
    [selectedKey]
  );

  const openFiatModal = useCallback(
    (opts: {
      tab: FiatRampTab;
      asset?: RampAsset;
      usdAmount?: string;
      amount?: string;
      preferWethUnwrap?: boolean;
      returnRef?: string | null;
    }) => {
      if (!onOpenFiatModal) return;
      const defaultAsset: RampAsset = market.loanSymbol === "WETH" ? "ETH" : "USDC";
      onOpenFiatModal({
        tab: opts.tab,
        asset: opts.asset ?? defaultAsset,
        usdAmount: opts.usdAmount ?? "",
        cryptoAmount: opts.amount ?? "",
        preferWethUnwrap: opts.preferWethUnwrap ?? market.loanSymbol === "WETH",
        returnRef: opts.returnRef ?? null
      });
    },
    [market.loanSymbol, onOpenFiatModal]
  );

  // [Quirk #11] Auto-resume Step 2 Offramp Send Card when returning from pay.coinbase.com
  useEffect(() => {
    const { isReturn, ref } = readOfframpReturnParams();
    if (isReturn && onOpenFiatModal) {
      onOpenFiatModal({
        tab: "cashout",
        asset: "USDC",
        cryptoAmount: "",
        preferWethUnwrap: false,
        returnRef: ref
      });
    }
  }, [onOpenFiatModal]);

  const controllerAddress = settings.selfRepayController;
  const isControllerLive = controllerAddress !== zeroAddress;
  const effectiveCollateralSource: CollateralSource =
    strategyMode === "loop-1-5x" ? "loan-token" : collateralSource;
  const activeMarketState = marketLiquidity[selectedKey];
  const activeMarketParams = activeMarketState?.params ?? null;

  // Live Base Mainnet APRs straight from deployed Meta-Vaults
  const liveUsdcMetaNetApr = metaSnap ? Number(metaSnap.currentNetAprBps) / 100 : null;
  const liveUsdcMetaGrossApr = metaSnap ? Number(metaSnap.currentLiveAprBps) / 100 : null;
  const liveEthBtcNetApr = ethBtcSnap ? Number(ethBtcSnap.currentNetAprBps) / 100 : null;
  const liveEthBtcGrossApr = ethBtcSnap ? Number(ethBtcSnap.currentLiveAprBps) / 100 : null;

  const activeLiveNetApr = selectedKey === "usdc-meta" ? liveUsdcMetaNetApr : liveEthBtcNetApr;
  const activeLiveGrossApr = selectedKey === "usdc-meta" ? liveUsdcMetaGrossApr : liveEthBtcGrossApr;

  const handleSelectMarket = (key: MarketKey) => {
    setSelectedKey(key);
    const next = MARKETS.find((m) => m.key === key) ?? MARKETS[0];
    setYieldAprPct(next.defaultYieldAprPct);
    setBorrowAprPct(next.defaultBorrowAprPct);
    setLtvPct((prev) => Math.min(prev, next.maxSafeLtvPct));
    setLendInput("");
    setUseMaxLend(false);
    setSharesInput("");
    setUseMaxShares(false);
    setUseMaxDeposit(false);
    setManualMode("none");
    setManualInput("");
    setUseMaxManual(false);
    setIsAuthorizedOnMorpho(null);
    if (next.loanSymbol === "WETH") {
      setDepositInput("20");
    } else if (market.loanSymbol === "WETH") {
      setDepositInput("50000");
    }
  };

  // Load on-chain market IDs, Morpho Blue liquidity/params/IRM rates, oracle prices, wallet balances & live position
  const refreshOnChainPosition = useCallback(async () => {
    if (!isControllerLive || !publicClient) return;
    setLoadingPosition(true);
    try {
      const [id1, id2, id3] = await Promise.all([
        publicClient.readContract({
          address: controllerAddress,
          abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
          functionName: "MARKET_ID_USDC_META"
        }),
        publicClient.readContract({
          address: controllerAddress,
          abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
          functionName: "MARKET_ID_ETHBTC_USDC"
        }),
        publicClient.readContract({
          address: controllerAddress,
          abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
          functionName: "MARKET_ID_ETHBTC_WETH"
        })
      ]);
      const ids: Record<MarketKey, `0x${string}`> = {
        "usdc-meta": id1 as `0x${string}`,
        "ethbtc-usdc": id2 as `0x${string}`,
        "ethbtc-weth": id3 as `0x${string}`
      };
      setMarketIds(ids);

      const readMarket = async (mId: `0x${string}`): Promise<MorphoMarketLiquidity | null> => {
        try {
          const [res, rawParams] = (await Promise.all([
            publicClient.readContract({
              address: MORPHO_BLUE_BASE,
              abi: MORPHO_BLUE_ABI,
              functionName: "market",
              args: [mId]
            }),
            publicClient.readContract({
              address: MORPHO_BLUE_BASE,
              abi: MORPHO_BLUE_ABI,
              functionName: "idToMarketParams",
              args: [mId]
            })
          ])) as [
            readonly [bigint, bigint, bigint, bigint, bigint, bigint],
            readonly [Address, Address, Address, Address, bigint]
          ];
          const rawTotalSupply = BigInt(res[0]);
          const totalSupplyShares = BigInt(res[1]);
          const rawTotalBorrow = BigInt(res[2]);
          const totalBorrowShares = BigInt(res[3]);
          const lastUpdate = BigInt(res[4]);
          const fee = BigInt(res[5]);

          const params: MorphoMarketParams = {
            loanToken: rawParams[0],
            collateralToken: rawParams[1],
            oracle: rawParams[2],
            irm: rawParams[3],
            lltv: BigInt(rawParams[4])
          };

          const [oraclePricesRes, rateRes] = await Promise.all([
            params.oracle !== zeroAddress
              ? publicClient
                  .readContract({
                    address: params.oracle,
                    abi: FREEVERT_META_ORACLE_ABI,
                    functionName: "prices"
                  })
                  .catch(() => null)
              : Promise.resolve(null),
            params.irm !== zeroAddress
              ? publicClient
                  .readContract({
                    address: params.irm,
                    abi: MORPHO_IRM_ABI,
                    functionName: "borrowRateView",
                    args: [
                      params,
                      {
                        totalSupplyAssets: rawTotalSupply,
                        totalSupplyShares,
                        totalBorrowAssets: rawTotalBorrow,
                        totalBorrowShares,
                        lastUpdate,
                        fee
                      }
                    ]
                  })
                  .catch(() => null)
              : Promise.resolve(null)
          ]);

          const ratePerSec = rateRes !== null ? BigInt(rateRes as bigint) : 0n;
          const accrued = accrueMorphoInterest(
            rawTotalSupply,
            rawTotalBorrow,
            lastUpdate,
            fee,
            ratePerSec
          );
          const totalSupply = accrued.supplyAssets;
          const totalBorrow = accrued.borrowAssets;
          const available = totalSupply > totalBorrow ? totalSupply - totalBorrow : 0n;
          const utilization = totalSupply > 0n ? Number(totalBorrow) / Number(totalSupply) : 0;

          const oracleHaircutPrice = oraclePricesRes
            ? BigInt((oraclePricesRes as readonly [bigint, bigint])[0])
            : 0n;
          const oracleRawPrice = oraclePricesRes
            ? BigInt((oraclePricesRes as readonly [bigint, bigint])[1])
            : 0n;
          const borrowApyPct = rateRes !== null ? computeRateApyPct(ratePerSec) : null;
          const feeFrac = Number(fee) / 1e18;
          const supplyApyPct =
            borrowApyPct !== null
              ? Math.max(0, borrowApyPct * utilization * (1 - feeFrac))
              : null;

          return {
            totalSupply,
            totalSupplyShares,
            totalBorrow,
            totalBorrowShares,
            lastUpdate,
            fee,
            available,
            utilizationPct: utilization * 100,
            borrowApyPct,
            supplyApyPct,
            oracleHaircutPrice,
            oracleRawPrice,
            params
          };
        } catch {
          return null;
        }
      };

      const targetId = ids[selectedKey];
      const [liq1, liq2, liq3, pv] = await Promise.all([
        readMarket(ids["usdc-meta"]),
        readMarket(ids["ethbtc-usdc"]),
        readMarket(ids["ethbtc-weth"]),
        targetId && userAddress !== zeroAddress
          ? publicClient
              .readContract({
                address: controllerAddress,
                abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
                functionName: "getPositionView",
                args: [targetId, userAddress]
              })
              .catch(() => null)
          : Promise.resolve(null)
      ]);
      const allLiq: Record<MarketKey, MorphoMarketLiquidity | null> = {
        "usdc-meta": liq1,
        "ethbtc-usdc": liq2,
        "ethbtc-weth": liq3
      };
      setMarketLiquidity(allLiq);
      setPositionView(pv ? (pv as unknown as OnChainPositionView) : null);

      const selLiq = allLiq[selectedKey];
      // [M-04] Check if the selected collateral vault's active core is inside Aerodrome's 70-block lockup
      if (selLiq?.params?.collateralToken) {
        try {
          const activeCore = (await publicClient.readContract({
            address: selLiq.params.collateralToken,
            abi: USDC_META_VAULT_V4_ABI,
            functionName: "activeCoreVault"
          })) as Address;
          if (activeCore && activeCore !== zeroAddress) {
            const lockTuple = (await publicClient.readContract({
              address: activeCore,
              abi: CORE_VAULT_V4_READ_ABI,
              functionName: "isLockupActive"
            })) as readonly [boolean, bigint];
            setActiveCoreLocked(Boolean(lockTuple[0]));
          } else {
            setActiveCoreLocked(false);
          }
        } catch {
          setActiveCoreLocked(false);
        }
      }

      if (userAddress !== zeroAddress && selLiq?.params && targetId) {
        const [posRes, loanBalRes, shareBalRes, authRes] = await Promise.all([
          publicClient
            .readContract({
              address: MORPHO_BLUE_BASE,
              abi: MORPHO_BLUE_ABI,
              functionName: "position",
              args: [targetId, userAddress]
            })
            .catch(() => null),
          publicClient
            .readContract({
              address: selLiq.params.loanToken,
              abi: ERC20_ABI,
              functionName: "balanceOf",
              args: [userAddress]
            })
            .catch(() => 0n),
          publicClient
            .readContract({
              address: selLiq.params.collateralToken,
              abi: ERC20_ABI,
              functionName: "balanceOf",
              args: [userAddress]
            })
            .catch(() => 0n),
          publicClient
            .readContract({
              address: MORPHO_BLUE_BASE,
              abi: MORPHO_BLUE_ABI,
              functionName: "isAuthorized",
              args: [userAddress, controllerAddress]
            })
            .catch(() => null)
        ]);
        const supplyShares = posRes ? BigInt((posRes as readonly [bigint, bigint, bigint])[0]) : 0n;
        const suppliedAssets = morphoSupplySharesToAssetsDown(
          supplyShares,
          selLiq.totalSupply,
          selLiq.totalSupplyShares
        );
        setUserLendState({
          supplyShares,
          suppliedAssets,
          walletLoanBalance: BigInt((loanBalRes as bigint) ?? 0n),
          walletShareBalance: BigInt((shareBalRes as bigint) ?? 0n)
        });
        setIsAuthorizedOnMorpho(authRes !== null ? Boolean(authRes) : null);
      } else {
        setUserLendState({
          supplyShares: 0n,
          suppliedAssets: 0n,
          walletLoanBalance: 0n,
          walletShareBalance: 0n
        });
        setIsAuthorizedOnMorpho(null);
      }
    } catch {
      setPositionView(null);
    } finally {
      setLoadingPosition(false);
    }
  }, [isControllerLive, publicClient, controllerAddress, selectedKey, userAddress]);

  // [M-07] Live 15s auto-polling so Morpho liquidity, debt, LTV, and yield sweep status stay fresh
  useEffect(() => {
    refreshOnChainPosition();
    if (!isControllerLive) return;
    const id = window.setInterval(() => {
      void refreshOnChainPosition();
    }, 15_000);
    return () => window.clearInterval(id);
  }, [refreshOnChainPosition, isControllerLive]);

  // Exact BigInt on-chain order sizing & pre-flight safety verification
  const onChainOrder = useMemo(() => {
    const oracleHaircut = activeMarketState?.oracleHaircutPrice ?? 0n;
    const oracleRaw = activeMarketState?.oracleRawPrice ?? 0n;
    const availLiq = activeMarketState?.available ?? 0n;

    let depRaw = 0n;
    let borRaw = 0n;
    let newColHaircutRaw = 0n;
    let totalLoanIn = 0n;

    if (effectiveCollateralSource === "shares") {
      depRaw = useMaxShares
        ? userLendState.walletShareBalance
        : safeParseUnits(sharesInput, 18);
      newColHaircutRaw =
        oracleHaircut > 0n ? (depRaw * oracleHaircut) / ORACLE_PRICE_SCALE : 0n;
      borRaw = (newColHaircutRaw * BigInt(ltvPct)) / 100n;
    } else {
      depRaw = useMaxDeposit
        ? userLendState.walletLoanBalance
        : safeParseUnits(depositInput, market.loanDecimals);
      if (strategyMode === "loop-1-5x") {
        borRaw = depRaw / 2n;
        totalLoanIn = depRaw + borRaw;
      } else {
        borRaw = (depRaw * BigInt(ltvPct)) / 100n;
        totalLoanIn = depRaw;
      }
      // Conservative post-deposit collateral value in loan units (accounts for 1% oracle haircut + ~0.2% zap spread)
      newColHaircutRaw = (totalLoanIn * 9880n) / 10000n;
    }

    const existingColInLoan = positionView?.collateralInLoanToken ?? 0n;
    const existingDebt = positionView?.debtAssets ?? 0n;
    const totalColAfter = existingColInLoan + newColHaircutRaw;
    const totalDebtAfter = existingDebt + borRaw;
    const projectedLtvBps =
      totalColAfter > 0n ? (totalDebtAfter * 10_000n) / totalColAfter : 0n;

    const maxInitLtvBps = BigInt((market.lltvPct - 7) * 100); // FreevertSelfRepayController INITIAL_LTV_BUFFER_BPS = 700
    const preLiqTriggerBps = BigInt(market.preLiqTriggerPct * 100);
    const activeWalletBal =
      effectiveCollateralSource === "shares"
        ? userLendState.walletShareBalance
        : userLendState.walletLoanBalance;

    const hasEnoughLiquidity = borRaw === 0n || availLiq >= borRaw;
    const hasEnoughBalance = !isConnected || depRaw <= activeWalletBal;
    const ltvWithinLimit =
      borRaw === 0n ||
      (projectedLtvBps <= maxInitLtvBps && projectedLtvBps < preLiqTriggerBps);
    const oracleReady =
      effectiveCollateralSource === "shares" ? oracleHaircut > 0n : oracleRaw > 0n;

    let minMetaSharesOut = 1n;
    if (effectiveCollateralSource === "shares") {
      minMetaSharesOut = depRaw > 0n ? depRaw : 1n;
    } else if (oracleRaw > 0n && totalLoanIn > 0n) {
      const expShares = (totalLoanIn * ORACLE_PRICE_SCALE) / oracleRaw;
      const guarded = (expShares * 9850n) / 10_000n;
      minMetaSharesOut = guarded > 1n ? guarded : 1n;
    }

    let blockReason: string | null = null;
    if (depRaw === 0n) {
      blockReason =
        effectiveCollateralSource === "shares"
          ? `Enter ${market.collateralSymbol} share amount`
          : `Enter ${market.loanSymbol} deposit amount`;
    } else if (strategyMode === "loop-1-5x" && borRaw === 0n) {
      blockReason = `Deposit too small for 1.5× loop`;
    } else if (!oracleReady) {
      blockReason = "Waiting for live Chainlink oracle price…";
    } else if (!hasEnoughBalance) {
      blockReason = `Insufficient ${
        effectiveCollateralSource === "shares" ? market.collateralSymbol : market.loanSymbol
      } wallet balance`;
    } else if (!hasEnoughLiquidity) {
      blockReason = `Needs ${formatLoanVal(
        Number(formatUnits(borRaw, market.loanDecimals)),
        market.loanSymbol
      )} Morpho lend liquidity`;
    } else if (!ltvWithinLimit) {
      blockReason = `Projected LTV (${(Number(projectedLtvBps) / 100).toFixed(1)}%) exceeds safe limit`;
    }

    return {
      depRaw,
      borRaw,
      newColHaircutRaw,
      minMetaSharesOut,
      projectedLtvBps,
      availLiq,
      activeWalletBal,
      hasEnoughLiquidity,
      hasEnoughBalance,
      ltvWithinLimit,
      canSubmit: blockReason === null && activeMarketParams !== null,
      blockReason
    };
  }, [
    activeMarketState,
    activeMarketParams,
    effectiveCollateralSource,
    useMaxShares,
    sharesInput,
    useMaxDeposit,
    depositInput,
    strategyMode,
    ltvPct,
    market,
    userLendState,
    positionView,
    isConnected
  ]);

  // [C-01] Sovereign Manual Repay & Collateral Reclaim sizing (works at $0 debt & even after Revoke Auth!)
  const manualOrder = useMemo(() => {
    const colShares = positionView?.collateralShares ?? 0n;
    const debtShares = positionView?.debtShares ?? 0n;
    const debtAssets = positionView?.debtAssets ?? 0n;
    const oracleHaircut = activeMarketState?.oracleHaircutPrice ?? 0n;

    // Max safe collateral withdraw: 100% when debt === 0; otherwise keep LTV <= (preLiqTrigger - 2%)
    let maxWithdrawableCol = 0n;
    if (colShares > 0n) {
      if (debtShares === 0n) {
        maxWithdrawableCol = colShares;
      } else if (oracleHaircut > 0n) {
        const safeCapBps = BigInt(Math.max(10, market.preLiqTriggerPct - 2) * 100);
        const minColInLoan = (debtAssets * 10_000n + safeCapBps - 1n) / safeCapBps;
        const minColShares =
          (minColInLoan * ORACLE_PRICE_SCALE + oracleHaircut - 1n) / oracleHaircut;
        maxWithdrawableCol = colShares > minColShares ? colShares - minColShares : 0n;
      }
    }

    const repayMaxWalletCap =
      userLendState.walletLoanBalance < debtAssets
        ? userLendState.walletLoanBalance
        : debtAssets;
    const canFullRepayShares =
      manualMode === "repay" &&
      useMaxManual &&
      debtShares > 0n &&
      userLendState.walletLoanBalance >= (debtAssets * 1005n) / 1000n;

    const rawAmount =
      manualMode === "repay"
        ? useMaxManual
          ? repayMaxWalletCap
          : safeParseUnits(manualInput, market.loanDecimals)
        : manualMode === "reclaim"
        ? useMaxManual
          ? maxWithdrawableCol
          : safeParseUnits(manualInput, 18)
        : 0n;

    let blockReason: string | null = null;
    if (manualMode === "repay") {
      if (debtShares === 0n) blockReason = "Debt is already $0";
      else if (!canFullRepayShares && rawAmount === 0n)
        blockReason = `Enter ${market.loanSymbol} repay amount`;
      else if (!canFullRepayShares && rawAmount > userLendState.walletLoanBalance)
        blockReason = `Insufficient ${market.loanSymbol} balance`;
      else if (!canFullRepayShares && rawAmount > debtAssets)
        blockReason = "Amount exceeds current debt (click MAX for exact 100% payoff)";
    } else if (manualMode === "reclaim") {
      if (colShares === 0n) blockReason = "No collateral in Morpho";
      else if (maxWithdrawableCol === 0n)
        blockReason = "Repay debt first to unlock additional collateral";
      else if (rawAmount === 0n) blockReason = `Enter ${market.collateralSymbol} amount`;
      else if (rawAmount > maxWithdrawableCol)
        blockReason =
          debtShares === 0n
            ? "Exceeds collateral balance"
            : `Exceeds safe max (keeps LTV ≤ ${market.preLiqTriggerPct - 2}%)`;
    }

    return {
      rawAmount,
      maxWithdrawableCol,
      canFullRepayShares,
      canSubmit: blockReason === null && activeMarketParams !== null && isConnected,
      blockReason
    };
  }, [
    positionView,
    activeMarketState,
    activeMarketParams,
    manualMode,
    useMaxManual,
    manualInput,
    market,
    userLendState.walletLoanBalance,
    isConnected
  ]);

  // Exact BigInt Lend / Withdraw pre-flight check
  const lendOrder = useMemo(() => {
    const availLiq = activeMarketState?.available ?? 0n;
    const totalBorrow = activeMarketState?.totalBorrow ?? 0n;
    const supplied = userLendState.suppliedAssets;
    const maxWithdrawable = supplied < availLiq ? supplied : availLiq;

    const rawAmount =
      lendSubMode === "supply"
        ? useMaxLend
          ? userLendState.walletLoanBalance
          : safeParseUnits(lendInput, market.loanDecimals)
        : useMaxLend
        ? maxWithdrawable
        : safeParseUnits(lendInput, market.loanDecimals);

    const canBurnAllShares =
      lendSubMode === "withdraw" &&
      useMaxLend &&
      userLendState.supplyShares > 0n &&
      availLiq >= supplied &&
      (totalBorrow === 0n || availLiq * 1000n > supplied * 1005n);

    let blockReason: string | null = null;
    if (lendSubMode === "supply") {
      if (rawAmount === 0n) blockReason = `Enter ${market.loanSymbol} amount to supply`;
      else if (isConnected && rawAmount > userLendState.walletLoanBalance)
        blockReason = `Insufficient ${market.loanSymbol} wallet balance`;
    } else {
      if (userLendState.supplyShares === 0n) blockReason = "No supplied balance in this market";
      else if (maxWithdrawable === 0n)
        blockReason = "Pool is 100% utilized — withdraw available once borrowers repay";
      else if (!canBurnAllShares && rawAmount === 0n)
        blockReason = `Enter ${market.loanSymbol} amount to withdraw`;
      else if (!canBurnAllShares && rawAmount > maxWithdrawable)
        blockReason = `Exceeds available withdrawable liquidity (${formatTokenPrecise(
          maxWithdrawable,
          market.loanDecimals
        )} ${market.loanSymbol})`;
    }

    return {
      rawAmount,
      maxWithdrawable,
      canBurnAllShares,
      canSubmit: blockReason === null && activeMarketParams !== null,
      blockReason
    };
  }, [
    activeMarketState,
    activeMarketParams,
    lendSubMode,
    useMaxLend,
    lendInput,
    market,
    userLendState,
    isConnected
  ]);

  // Real-time mathematical simulation (syncs automatically when pledging existing vault shares!)
  const simulation = useMemo(() => {
    let deposit = 0;
    if (effectiveCollateralSource === "shares" && onChainOrder.newColHaircutRaw > 0n) {
      deposit = Number(formatUnits(onChainOrder.newColHaircutRaw, market.loanDecimals));
    } else {
      const rawDeposit = Math.max(0, Number.parseFloat(depositInput) || 0);
      deposit = rawDeposit > 0 ? rawDeposit : market.loanSymbol === "WETH" ? 20 : 50000;
    }

    const isLoop = strategyMode === "loop-1-5x";
    const startCollateral = isLoop ? deposit * 1.5 : deposit;
    const startDebt = isLoop ? deposit * 0.5 : (deposit * ltvPct) / 100;
    const effectiveLtvPct = startCollateral > 0 ? (startDebt / startCollateral) * 100 : 0;

    const weeklyYield = yieldAprPct / 100 / 52;
    const weeklyBorrow = borrowAprPct / 100 / 52;
    const alchemixWeeklyYield = market.alchemixBenchAprPct / 100 / 52;

    let col = startCollateral;
    let debt = startDebt;
    let alchDebt = startDebt;
    let totalInterestPaid = 0;
    let totalYieldEarned = 0;
    let payoffWeek: number | null = null;
    let alchPayoffMonths: number | null = null;

    const points: SimPoint[] = [
      {
        month: 0,
        freevertDebt: startDebt,
        freevertCollateral: startCollateral,
        alchemixDebt: startDebt
      }
    ];

    // Simulate 78 weeks (18 months) for chart, and continue analytically for payoff estimation
    for (let w = 1; w <= 78; w++) {
      const earned = col * weeklyYield;
      totalYieldEarned += earned;
      col += earned;

      const interest = debt * weeklyBorrow;
      totalInterestPaid += interest;
      debt += interest;

      if (debt > 0) {
        let repay = 0;
        if (strategyMode === "principal-protected") {
          const excess = Math.max(0, col - startCollateral);
          repay = Math.min(debt, excess);
        } else {
          // Turbo Yield-Sweep / 1.5x Loop: 2.5%/wk cap, trimmed strictly from yield flow
          const turboCap = Math.min(col * 0.025, earned * 0.95);
          repay = Math.min(debt, Math.max(0, turboCap));
        }
        debt -= repay;
        col -= repay;
        if (debt <= 0.01) {
          debt = 0;
          if (payoffWeek === null) payoffWeek = w;
        }
      }

      // Alchemix v3 baseline: 0% borrow interest, 10% yield fee (0.9x net yield), synthetic alAsset
      const alchYield = startCollateral * alchemixWeeklyYield * 0.9;
      alchDebt = Math.max(0, alchDebt - alchYield);

      if (w % 4 === 0 || w === 78) {
        const month = Number(((w / 52) * 12).toFixed(1));
        points.push({
          month,
          freevertDebt: debt,
          freevertCollateral: col,
          alchemixDebt: alchDebt
        });
      }
    }

    // Estimate Alchemix payoff in years (startDebt / (startCollateral * alchemixApr * 0.9))
    const alchAnnualRepay = startCollateral * (market.alchemixBenchAprPct / 100) * 0.9;
    const alchYears = alchAnnualRepay > 0 ? startDebt / alchAnnualRepay : 99;
    alchPayoffMonths = alchYears * 12;

    const payoffMonths = payoffWeek !== null ? Number(((payoffWeek / 52) * 12).toFixed(1)) : null;
    const monthlyRepay =
      payoffMonths && payoffMonths > 0
        ? startDebt / payoffMonths
        : (startCollateral * (yieldAprPct / 100)) / 12;

    const netSpreadPct = yieldAprPct - borrowAprPct * (effectiveLtvPct / 100);
    const speedMultiple =
      payoffMonths && payoffMonths > 0 ? Math.round(alchPayoffMonths / payoffMonths) : 15;

    // Crash buffer before Soft Pre-Liquidation Shield wakes up
    const crashToShieldPct =
      effectiveLtvPct > 0
        ? Math.max(0, (1 - effectiveLtvPct / market.preLiqTriggerPct) * 100)
        : 100;
    const crashToHardLiqPct =
      effectiveLtvPct > 0 ? Math.max(0, (1 - effectiveLtvPct / market.lltvPct) * 100) : 100;

    return {
      deposit,
      startCollateral,
      startDebt,
      effectiveLtvPct,
      points,
      payoffMonths,
      alchYears,
      monthlyRepay,
      totalInterestPaid,
      totalYieldEarned,
      endCollateral18m: col,
      speedMultiple,
      netSpreadPct,
      crashToShieldPct,
      crashToHardLiqPct
    };
  }, [
    depositInput,
    ltvPct,
    yieldAprPct,
    borrowAprPct,
    strategyMode,
    market,
    effectiveCollateralSource,
    onChainOrder.newColHaircutRaw
  ]);

  // [M-01] Tightened default maxRepaySlippageBps from 150 -> 100 bps (cuts collateral over-trim by 33%)
  const buildActiveAutomationConfig = useCallback(
    () => ({
      mode: strategyMode === "principal-protected" ? 1 : 2,
      allowNegativeNetSweep: false,
      maxWeeklyTrimBps: strategyMode === "principal-protected" ? 0 : 250,
      preLiqTriggerLtvBps: market.preLiqTriggerPct * 100,
      preLiqTargetLtvBps: market.preLiqTargetPct * 100,
      preLiqBonusBps: 75,
      maxRepaySlippageBps: 100,
      minRepayInterval: 86400,
      principalFloorLoanAssets: 0n
    }),
    [strategyMode, market]
  );

  // [M-05] Verified ERC-20 approve helper: checks receipt.status === "success" before continuing
  const ensureTokenAllowance = async (
    wc: any,
    tokenAddr: Address,
    spender: Address,
    needed: bigint
  ) => {
    const allowance = (await publicClient.readContract({
      address: tokenAddr,
      abi: ERC20_ABI,
      functionName: "allowance",
      args: [userAddress, spender]
    })) as bigint;
    if (allowance < needed) {
      const appTx = await wc.writeContract({
        account: userAddress,
        address: tokenAddr,
        abi: ERC20_ABI,
        functionName: "approve",
        args: [spender, needed]
      });
      const receipt = await publicClient.waitForTransactionReceipt({ hash: appTx });
      if (receipt.status !== "success") {
        throw new Error("ERC-20 token approval reverted on-chain");
      }
      // Small propagation grace for fallback RPC nodes before eth_call simulation
      await new Promise((r) => setTimeout(r, 800));
    }
  };

  // Pre-simulated, allowance-checked on-chain write handlers
  const handleAuthorizeMorpho = async () => {
    if (!onExecuteTx || !getWalletClient || !isControllerLive) return;
    await onExecuteTx(
      "Authorizing Morpho Blue Self-Repay Controller",
      async () => {
        await publicClient.simulateContract({
          account: userAddress,
          address: MORPHO_BLUE_BASE,
          abi: MORPHO_BLUE_ABI,
          functionName: "setAuthorization",
          args: [controllerAddress, true]
        });
        const wc = await getWalletClient();
        return wc.writeContract({
          account: userAddress,
          address: MORPHO_BLUE_BASE,
          abi: MORPHO_BLUE_ABI,
          functionName: "setAuthorization",
          args: [controllerAddress, true]
        });
      },
      "Authorized ZLP Self-Repay Controller on Morpho Blue!"
    );
    await refreshOnChainPosition();
  };

  const handleRevokeMorpho = async () => {
    if (!onExecuteTx || !getWalletClient || !isControllerLive) return;
    await onExecuteTx(
      "Revoking Morpho Blue Controller Authorization",
      async () => {
        await publicClient.simulateContract({
          account: userAddress,
          address: MORPHO_BLUE_BASE,
          abi: MORPHO_BLUE_ABI,
          functionName: "setAuthorization",
          args: [controllerAddress, false]
        });
        const wc = await getWalletClient();
        return wc.writeContract({
          account: userAddress,
          address: MORPHO_BLUE_BASE,
          abi: MORPHO_BLUE_ABI,
          functionName: "setAuthorization",
          args: [controllerAddress, false]
        });
      },
      "Revoked controller authorization on Morpho Blue — use Manual Repay / Reclaim Collateral anytime."
    );
    await refreshOnChainPosition();
  };

  const handleOpenLoanOnChain = async () => {
    if (!isControllerLive || !activeMarketParams) return;
    const mId = marketIds[selectedKey];
    if (!mId || !onChainOrder.canSubmit) return;

    const depositTokenAddr =
      effectiveCollateralSource === "shares"
        ? activeMarketParams.collateralToken
        : activeMarketParams.loanToken;
    const { depRaw, borRaw, minMetaSharesOut } = onChainOrder;
    const cfg = buildActiveAutomationConfig();

    const actionLabel =
      strategyMode === "loop-1-5x"
        ? "Opening 1.5x Yield Loop"
        : effectiveCollateralSource === "shares"
        ? `Pledging ${market.collateralSymbol} & Borrowing ${market.loanSymbol}`
        : "Opening Self-Repaying Loan";
    const successMsg =
      strategyMode === "loop-1-5x"
        ? "Opened 1.5x Self-Repaying Yield Loop on Morpho Blue!"
        : effectiveCollateralSource === "shares"
        ? `Pledged ${market.collateralSymbol} & borrowed ${market.loanSymbol} on Morpho Blue!`
        : "Opened Self-Repaying Loan on Morpho Blue!";

    let ok: boolean | void = false;

    // 1-Tap Batched Gasless Smart Wallet path: combines Morpho Authorize + ERC-20 Approve + Open Loan!
    if (canUseSmartBatch && onExecuteBatchCalls) {
      const currentAllowance = (await publicClient
        .readContract({
          address: depositTokenAddr,
          abi: ERC20_ABI,
          functionName: "allowance",
          args: [userAddress, controllerAddress]
        })
        .catch(() => 0n)) as bigint;

      let tightMin = effectiveCollateralSource === "shares" ? depRaw : minMetaSharesOut;
      if (isAuthorizedOnMorpho === true && currentAllowance >= depRaw) {
        try {
          if (strategyMode === "loop-1-5x") {
            const { result: simShares } = await publicClient.simulateContract({
              account: userAddress,
              address: controllerAddress,
              abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
              functionName: "openLeveragedLoop",
              args: [mId, depRaw, borRaw, 1n, cfg]
            });
            if (typeof simShares === "bigint" && simShares > 0n) {
              tightMin = (simShares * 9920n) / 10_000n || 1n;
            }
          } else {
            const simProbeMin = effectiveCollateralSource === "shares" ? depRaw : 1n;
            const { result: simShares } = await publicClient.simulateContract({
              account: userAddress,
              address: controllerAddress,
              abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
              functionName: "openSelfRepayingLoan",
              args: [mId, depositTokenAddr, depRaw, borRaw, simProbeMin, cfg]
            });
            if (effectiveCollateralSource !== "shares" && typeof simShares === "bigint" && simShares > 0n) {
              tightMin = (simShares * 9920n) / 10_000n || 1n;
            }
          }
        } catch {
          // Keep live oracle-derived 98.5% floor
        }
      }

      const calls: BatchCall[] = [];
      if (isAuthorizedOnMorpho !== true) {
        calls.push({
          to: MORPHO_BLUE_BASE,
          data: encodeFunctionData({
            abi: MORPHO_BLUE_ABI,
            functionName: "setAuthorization",
            args: [controllerAddress, true]
          })
        });
      }
      if (currentAllowance < depRaw) {
        calls.push({
          to: depositTokenAddr,
          data: encodeFunctionData({
            abi: ERC20_ABI,
            functionName: "approve",
            args: [controllerAddress, depRaw]
          })
        });
      }
      calls.push({
        to: controllerAddress,
        data:
          strategyMode === "loop-1-5x"
            ? encodeFunctionData({
                abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
                functionName: "openLeveragedLoop",
                args: [mId, depRaw, borRaw, tightMin, cfg]
              })
            : encodeFunctionData({
                abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
                functionName: "openSelfRepayingLoan",
                args: [mId, depositTokenAddr, depRaw, borRaw, tightMin, cfg]
              })
      });

      ok = await onExecuteBatchCalls(actionLabel, calls, successMsg);
    } else if (onExecuteTx && getWalletClient) {
      ok = await onExecuteTx(
        actionLabel,
        async () => {
          const wc = await getWalletClient();
          await ensureTokenAllowance(wc, depositTokenAddr, controllerAddress, depRaw);

          // [M-02] For fresh USDC/WETH deposits & 1.5x Loop, derive tight 99.2% minMetaSharesOut from
          //        exact live simulation (blocks MEV sandwiches AND eliminates 6h profit-vesting reverts!)
          if (strategyMode === "loop-1-5x") {
            const { result: simShares } = await publicClient.simulateContract({
              account: userAddress,
              address: controllerAddress,
              abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
              functionName: "openLeveragedLoop",
              args: [mId, depRaw, borRaw, 1n, cfg]
            });
            const tightMin =
              typeof simShares === "bigint" && simShares > 0n
                ? (simShares * 9920n) / 10_000n || 1n
                : minMetaSharesOut;
            await publicClient.simulateContract({
              account: userAddress,
              address: controllerAddress,
              abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
              functionName: "openLeveragedLoop",
              args: [mId, depRaw, borRaw, tightMin, cfg]
            });
            return wc.writeContract({
              account: userAddress,
              address: controllerAddress,
              abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
              functionName: "openLeveragedLoop",
              args: [mId, depRaw, borRaw, tightMin, cfg]
            });
          }

          const simProbeMin = effectiveCollateralSource === "shares" ? depRaw : 1n;
          const { result: simShares } = await publicClient.simulateContract({
            account: userAddress,
            address: controllerAddress,
            abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
            functionName: "openSelfRepayingLoan",
            args: [mId, depositTokenAddr, depRaw, borRaw, simProbeMin, cfg]
          });
          const tightMin =
            effectiveCollateralSource === "shares"
              ? depRaw
              : typeof simShares === "bigint" && simShares > 0n
              ? (simShares * 9920n) / 10_000n || 1n
              : minMetaSharesOut;
          if (tightMin !== simProbeMin) {
            await publicClient.simulateContract({
              account: userAddress,
              address: controllerAddress,
              abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
              functionName: "openSelfRepayingLoan",
              args: [mId, depositTokenAddr, depRaw, borRaw, tightMin, cfg]
            });
          }
          return wc.writeContract({
            account: userAddress,
            address: controllerAddress,
            abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
            functionName: "openSelfRepayingLoan",
            args: [mId, depositTokenAddr, depRaw, borRaw, tightMin, cfg]
          });
        },
        successMsg
      );
    }

    if (ok !== false) {
      if (strategyMode !== "loop-1-5x" && borRaw > 0n) {
        const borrowedStr = trimUnitsForInput(
          borRaw,
          market.loanDecimals,
          market.loanSymbol === "USDC" ? 2 : 5
        );
        setRecentBorrowBanner({
          amount: borrowedStr,
          symbol: market.loanSymbol
        });
        // In USD (Bank / Card) mode, immediately offer Bank Cash-Out for the borrowed amount!
        if (railMode === "usd" && !isPermawebOrigin) {
          openFiatModal({
            tab: "cashout",
            asset: market.loanSymbol === "WETH" ? "ETH" : "USDC",
            amount: borrowedStr,
            preferWethUnwrap: market.loanSymbol === "WETH"
          });
        }
      }
      setSharesInput("");
      setUseMaxShares(false);
      setUseMaxDeposit(false);
    }
    await refreshOnChainPosition();
  };

  // Full-cycle debt-free exit to bank: Reclaim Morpho collateral + Redeem meta-vault shares -> USDC -> Open Bank Cash-Out!
  const handleReclaimAndCashOutToBank = async () => {
    if (!isControllerLive || !activeMarketParams || !isConnected || !positionView) return;
    if (positionView.debtShares > 0n || positionView.collateralShares === 0n) return;

    const shares = positionView.collateralShares;
    const metaVaultAddr = activeMarketParams.collateralToken;
    const estUsdcX18 = positionView.collateralUsdX18;
    const estUsdc6 = estUsdcX18 / 10n ** 12n;
    const minUsdcOut = (estUsdc6 * 9850n) / 10_000n || 1n;
    const estUsdStr = Number(formatUnits(estUsdc6, 6)).toFixed(2);

    let ok: boolean | void = false;
    if (canUseSmartBatch && onExecuteBatchCalls) {
      ok = await onExecuteBatchCalls(
        `Reclaiming & Converting ${market.collateralSymbol} to USDC`,
        [
          {
            to: MORPHO_BLUE_BASE,
            data: encodeFunctionData({
              abi: MORPHO_BLUE_ABI,
              functionName: "withdrawCollateral",
              args: [activeMarketParams, shares, userAddress, userAddress]
            })
          },
          {
            to: metaVaultAddr,
            data: encodeFunctionData({
              abi: USDC_META_VAULT_V4_ABI,
              functionName: "withdrawUsdc",
              args: [shares, minUsdcOut, userAddress]
            })
          }
        ],
        `Unlocked ~$${estUsdStr} USDC straight to your wallet — ready for bank cash-out!`
      );
    } else if (onExecuteTx && getWalletClient) {
      const ok1 = await onExecuteTx(
        `Step 1/2: Reclaiming ${market.collateralSymbol} from Morpho`,
        async () => {
          await publicClient.simulateContract({
            account: userAddress,
            address: MORPHO_BLUE_BASE,
            abi: MORPHO_BLUE_ABI,
            functionName: "withdrawCollateral",
            args: [activeMarketParams, shares, userAddress, userAddress]
          });
          const wc = await getWalletClient();
          return wc.writeContract({
            account: userAddress,
            address: MORPHO_BLUE_BASE,
            abi: MORPHO_BLUE_ABI,
            functionName: "withdrawCollateral",
            args: [activeMarketParams, shares, userAddress, userAddress]
          });
        },
        `Step 1/2 done: reclaimed ${market.collateralSymbol}! Converting to USDC…`
      );
      if (ok1 !== false) {
        ok = await onExecuteTx(
          `Step 2/2: Converting ${market.collateralSymbol} to Pure USDC`,
          async () => {
            const { result: simUsdc } = await publicClient.simulateContract({
              account: userAddress,
              address: metaVaultAddr,
              abi: USDC_META_VAULT_V4_ABI,
              functionName: "withdrawUsdc",
              args: [shares, 0n, userAddress]
            });
            const tightMin = ((simUsdc as bigint) * 9950n) / 10_000n || minUsdcOut;
            const wc = await getWalletClient();
            return wc.writeContract({
              account: userAddress,
              address: metaVaultAddr,
              abi: USDC_META_VAULT_V4_ABI,
              functionName: "withdrawUsdc",
              args: [shares, tightMin, userAddress]
            });
          },
          `Unlocked pure USDC straight to your wallet — opening Bank Cash-Out!`
        );
      }
    }

    await refreshOnChainPosition();
    if (ok !== false) {
      openFiatModal({
        tab: isPermawebOrigin ? "card" : "cashout",
        asset: "USDC",
        amount: estUsdStr,
        preferWethUnwrap: false
      });
    }
  };

  const handleSupplyMorpho = async () => {
    if (!isControllerLive || !activeMarketParams) return;
    if (!lendOrder.canSubmit || lendSubMode !== "supply") return;
    const supplyRaw = lendOrder.rawAmount;
    const loanTok = activeMarketParams.loanToken;
    const label = `Supplying ${market.loanSymbol} to Morpho Blue`;
    const successMsg = `Supplied ${formatTokenPrecise(supplyRaw, market.loanDecimals)} ${market.loanSymbol} into Morpho Blue (${market.title})!`;
    let ok: boolean | void = false;

    if (canUseSmartBatch && onExecuteBatchCalls) {
      const currentAllowance = (await publicClient
        .readContract({
          address: loanTok,
          abi: ERC20_ABI,
          functionName: "allowance",
          args: [userAddress, MORPHO_BLUE_BASE]
        })
        .catch(() => 0n)) as bigint;
      const calls: BatchCall[] = [];
      if (currentAllowance < supplyRaw) {
        calls.push({
          to: loanTok,
          data: encodeFunctionData({
            abi: ERC20_ABI,
            functionName: "approve",
            args: [MORPHO_BLUE_BASE, supplyRaw]
          })
        });
      }
      calls.push({
        to: MORPHO_BLUE_BASE,
        data: encodeFunctionData({
          abi: MORPHO_BLUE_ABI,
          functionName: "supply",
          args: [activeMarketParams, supplyRaw, 0n, userAddress, "0x"]
        })
      });
      ok = await onExecuteBatchCalls(label, calls, successMsg);
    } else if (onExecuteTx && getWalletClient) {
      ok = await onExecuteTx(
        label,
        async () => {
          const wc = await getWalletClient();
          await ensureTokenAllowance(wc, loanTok, MORPHO_BLUE_BASE, supplyRaw);
          await publicClient.simulateContract({
            account: userAddress,
            address: MORPHO_BLUE_BASE,
            abi: MORPHO_BLUE_ABI,
            functionName: "supply",
            args: [activeMarketParams, supplyRaw, 0n, userAddress, "0x"]
          });
          return wc.writeContract({
            account: userAddress,
            address: MORPHO_BLUE_BASE,
            abi: MORPHO_BLUE_ABI,
            functionName: "supply",
            args: [activeMarketParams, supplyRaw, 0n, userAddress, "0x"]
          });
        },
        successMsg
      );
    }
    if (ok !== false) {
      setLendInput("");
      setUseMaxLend(false);
    }
    await refreshOnChainPosition();
  };

  const handleWithdrawMorpho = async () => {
    if (!isControllerLive || !activeMarketParams) return;
    if (!lendOrder.canSubmit || lendSubMode !== "withdraw") return;

    let withdrawAssets = lendOrder.canBurnAllShares ? 0n : lendOrder.rawAmount;
    let withdrawShares = lendOrder.canBurnAllShares ? userLendState.supplyShares : 0n;
    const label = `Withdrawing ${market.loanSymbol} from Morpho Blue`;
    const successMsg = `Withdrew ${market.loanSymbol} (plus accrued Morpho interest) straight to your wallet!`;
    let ok: boolean | void = false;

    if (canUseSmartBatch && onExecuteBatchCalls) {
      try {
        await publicClient.simulateContract({
          account: userAddress,
          address: MORPHO_BLUE_BASE,
          abi: MORPHO_BLUE_ABI,
          functionName: "withdraw",
          args: [activeMarketParams, withdrawAssets, withdrawShares, userAddress, userAddress]
        });
      } catch {
        if (lendOrder.canBurnAllShares && lendOrder.maxWithdrawable > 0n) {
          withdrawAssets = lendOrder.maxWithdrawable;
          withdrawShares = 0n;
        }
      }
      ok = await onExecuteBatchCalls(
        label,
        [
          {
            to: MORPHO_BLUE_BASE,
            data: encodeFunctionData({
              abi: MORPHO_BLUE_ABI,
              functionName: "withdraw",
              args: [activeMarketParams, withdrawAssets, withdrawShares, userAddress, userAddress]
            })
          }
        ],
        successMsg
      );
    } else if (onExecuteTx && getWalletClient) {
      ok = await onExecuteTx(
        label,
        async () => {
          // [H-05] If exact 100% share burn hits tight available liquidity, automatically fall back to exact available assets!
          try {
            await publicClient.simulateContract({
              account: userAddress,
              address: MORPHO_BLUE_BASE,
              abi: MORPHO_BLUE_ABI,
              functionName: "withdraw",
              args: [activeMarketParams, withdrawAssets, withdrawShares, userAddress, userAddress]
            });
          } catch (simErr) {
            if (lendOrder.canBurnAllShares && lendOrder.maxWithdrawable > 0n) {
              withdrawAssets = lendOrder.maxWithdrawable;
              withdrawShares = 0n;
              await publicClient.simulateContract({
                account: userAddress,
                address: MORPHO_BLUE_BASE,
                abi: MORPHO_BLUE_ABI,
                functionName: "withdraw",
                args: [activeMarketParams, withdrawAssets, 0n, userAddress, userAddress]
              });
            } else {
              throw simErr;
            }
          }
          const wc = await getWalletClient();
          return wc.writeContract({
            account: userAddress,
            address: MORPHO_BLUE_BASE,
            abi: MORPHO_BLUE_ABI,
            functionName: "withdraw",
            args: [activeMarketParams, withdrawAssets, withdrawShares, userAddress, userAddress]
          });
        },
        successMsg
      );
    }
    if (ok !== false) {
      setLendInput("");
      setUseMaxLend(false);
    }
    await refreshOnChainPosition();
  };

  // [C-01] Direct Sovereign Collateral Reclaim (`MORPHO.withdrawCollateral`) — works at $0 debt & even after Revoke Auth!
  const handleWithdrawCollateralMorpho = async (overrideShares?: bigint) => {
    if (!isControllerLive || !activeMarketParams || !isConnected) return;
    const sharesToPull = overrideShares ?? manualOrder.rawAmount;
    if (sharesToPull === 0n) return;
    const label = `Reclaiming ${market.collateralSymbol} Collateral`;
    const successMsg = `Reclaimed ${formatTokenPrecise(sharesToPull, 18, 3)} ${market.collateralSymbol} straight to your wallet!`;
    let ok: boolean | void = false;

    if (canUseSmartBatch && onExecuteBatchCalls) {
      ok = await onExecuteBatchCalls(
        label,
        [
          {
            to: MORPHO_BLUE_BASE,
            data: encodeFunctionData({
              abi: MORPHO_BLUE_ABI,
              functionName: "withdrawCollateral",
              args: [activeMarketParams, sharesToPull, userAddress, userAddress]
            })
          }
        ],
        successMsg
      );
    } else if (onExecuteTx && getWalletClient) {
      ok = await onExecuteTx(
        label,
        async () => {
          await publicClient.simulateContract({
            account: userAddress,
            address: MORPHO_BLUE_BASE,
            abi: MORPHO_BLUE_ABI,
            functionName: "withdrawCollateral",
            args: [activeMarketParams, sharesToPull, userAddress, userAddress]
          });
          const wc = await getWalletClient();
          return wc.writeContract({
            account: userAddress,
            address: MORPHO_BLUE_BASE,
            abi: MORPHO_BLUE_ABI,
            functionName: "withdrawCollateral",
            args: [activeMarketParams, sharesToPull, userAddress, userAddress]
          });
        },
        successMsg
      );
    }
    if (ok !== false) {
      setManualInput("");
      setUseMaxManual(false);
      if (overrideShares) setManualMode("none");
    }
    await refreshOnChainPosition();
  };

  // [C-01] Direct Sovereign Manual Repay (`MORPHO.repay`) — supports 100% zero-dust share burn & partial cash repay!
  const handleManualRepayMorpho = async () => {
    if (!isControllerLive || !activeMarketParams || !positionView) return;
    if (!manualOrder.canSubmit || manualMode !== "repay") return;

    const loanTok = activeMarketParams.loanToken;
    const isFullBurn = manualOrder.canFullRepayShares;
    const approveAmt = isFullBurn
      ? (positionView.debtAssets * 1005n) / 1000n + 1n
      : manualOrder.rawAmount;
    const repayAssetsArg = isFullBurn ? 0n : manualOrder.rawAmount;
    const repaySharesArg = isFullBurn ? positionView.debtShares : 0n;
    const label = isFullBurn
      ? `Repaying 100% ${market.loanSymbol} Debt`
      : `Repaying ${market.loanSymbol} Debt`;
    const successMsg = isFullBurn
      ? `Debt repaid to $0.00! You can now reclaim 100% of your ${market.collateralSymbol} collateral.`
      : `Repaid ${formatTokenPrecise(manualOrder.rawAmount, market.loanDecimals)} ${market.loanSymbol} directly on Morpho Blue!`;
    let ok: boolean | void = false;

    if (canUseSmartBatch && onExecuteBatchCalls) {
      const currentAllowance = (await publicClient
        .readContract({
          address: loanTok,
          abi: ERC20_ABI,
          functionName: "allowance",
          args: [userAddress, MORPHO_BLUE_BASE]
        })
        .catch(() => 0n)) as bigint;
      const calls: BatchCall[] = [];
      if (currentAllowance < approveAmt) {
        calls.push({
          to: loanTok,
          data: encodeFunctionData({
            abi: ERC20_ABI,
            functionName: "approve",
            args: [MORPHO_BLUE_BASE, approveAmt]
          })
        });
      }
      calls.push({
        to: MORPHO_BLUE_BASE,
        data: encodeFunctionData({
          abi: MORPHO_BLUE_ABI,
          functionName: "repay",
          args: [activeMarketParams, repayAssetsArg, repaySharesArg, userAddress, "0x"]
        })
      });
      ok = await onExecuteBatchCalls(label, calls, successMsg);
    } else if (onExecuteTx && getWalletClient) {
      ok = await onExecuteTx(
        label,
        async () => {
          const wc = await getWalletClient();
          await ensureTokenAllowance(wc, loanTok, MORPHO_BLUE_BASE, approveAmt);
          await publicClient.simulateContract({
            account: userAddress,
            address: MORPHO_BLUE_BASE,
            abi: MORPHO_BLUE_ABI,
            functionName: "repay",
            args: [activeMarketParams, repayAssetsArg, repaySharesArg, userAddress, "0x"]
          });
          return wc.writeContract({
            account: userAddress,
            address: MORPHO_BLUE_BASE,
            abi: MORPHO_BLUE_ABI,
            functionName: "repay",
            args: [activeMarketParams, repayAssetsArg, repaySharesArg, userAddress, "0x"]
          });
        },
        successMsg
      );
    }
    if (ok !== false) {
      setManualInput("");
      setUseMaxManual(false);
      if (isFullBurn) setManualMode("none");
    }
    await refreshOnChainPosition();
  };

  const handleDisarmAutomation = async () => {
    if (!onExecuteTx || !getWalletClient || !isControllerLive) return;
    const mId = marketIds[selectedKey];
    if (!mId) return;
    // All-zero config triggers unconditional sequencer-free disarm (zero oracle calls!)
    const disarmCfg = {
      mode: 0,
      allowNegativeNetSweep: false,
      maxWeeklyTrimBps: 0,
      preLiqTriggerLtvBps: 0,
      preLiqTargetLtvBps: 0,
      preLiqBonusBps: 0,
      maxRepaySlippageBps: 0,
      minRepayInterval: 0,
      principalFloorLoanAssets: 0n
    };
    await onExecuteTx(
      "Pausing & Disarming Loan Automation",
      async () => {
        await publicClient.simulateContract({
          account: userAddress,
          address: controllerAddress,
          abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
          functionName: "configurePosition",
          args: [mId, disarmCfg]
        });
        const wc = await getWalletClient();
        return wc.writeContract({
          account: userAddress,
          address: controllerAddress,
          abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
          functionName: "configurePosition",
          args: [mId, disarmCfg]
        });
      },
      "Automation disarmed (auto-repay & soft pre-liq paused cleanly)."
    );
    await refreshOnChainPosition();
  };

  const handleEnableAutomation = async () => {
    if (!onExecuteTx || !getWalletClient || !isControllerLive) return;
    const mId = marketIds[selectedKey];
    if (!mId) return;
    const cfg = buildActiveAutomationConfig();
    await onExecuteTx(
      "Enabling Self-Repay & Crash Shield Automation",
      async () => {
        await publicClient.simulateContract({
          account: userAddress,
          address: controllerAddress,
          abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
          functionName: "configurePosition",
          args: [mId, cfg]
        });
        const wc = await getWalletClient();
        return wc.writeContract({
          account: userAddress,
          address: controllerAddress,
          abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
          functionName: "configurePosition",
          args: [mId, cfg]
        });
      },
      "Self-repaying yield sweep & Soft Pre-Liquidation Shield re-enabled!"
    );
    await refreshOnChainPosition();
  };

  const handleTriggerYieldRepay = async () => {
    if (!onExecuteTx || !getWalletClient || !isControllerLive) return;
    const mId = marketIds[selectedKey];
    if (!mId) return;
    await onExecuteTx(
      "Sweeping Yield into Morpho Repayment",
      async () => {
        await publicClient.simulateContract({
          account: userAddress,
          address: controllerAddress,
          abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
          functionName: "repayFromYield",
          args: [mId, userAddress, 0n]
        });
        const wc = await getWalletClient();
        return wc.writeContract({
          account: userAddress,
          address: controllerAddress,
          abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
          functionName: "repayFromYield",
          args: [mId, userAddress, 0n]
        });
      },
      "Yield automatically swept & repaid directly against your Morpho loan!"
    );
    await refreshOnChainPosition();
  };

  const handleFlashClose = async () => {
    if (!onExecuteTx || !getWalletClient || !isControllerLive) return;
    const mId = marketIds[selectedKey];
    if (!mId) return;
    await onExecuteTx(
      "Flash-Closing Morpho Loan",
      async () => {
        // [M-01] Simulate first to derive tight maxSharesToTrim (100.5%) & minLoanSurplusOut (99.5%) against MEV!
        const { result: simRes } = await publicClient.simulateContract({
          account: userAddress,
          address: controllerAddress,
          abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
          functionName: "flashCloseLoan",
          args: [mId, 0n, 0n, true, 0n]
        });
        const simTuple = simRes as readonly [bigint, bigint, bigint, bigint] | undefined;
        const simTrim = simTuple ? BigInt(simTuple[1]) : 0n;
        const simSurplus = simTuple ? BigInt(simTuple[3]) : 0n;
        const maxTrim = simTrim > 0n ? (simTrim * 1005n) / 1000n : 0n;
        const minSurplus = simSurplus > 0n ? (simSurplus * 9950n) / 10_000n : 0n;

        await publicClient.simulateContract({
          account: userAddress,
          address: controllerAddress,
          abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
          functionName: "flashCloseLoan",
          args: [mId, 0n, maxTrim, true, minSurplus]
        });
        const wc = await getWalletClient();
        return wc.writeContract({
          account: userAddress,
          address: controllerAddress,
          abi: FREEVERT_SELF_REPAY_CONTROLLER_ABI,
          functionName: "flashCloseLoan",
          args: [mId, 0n, maxTrim, true, minSurplus]
        });
      },
      "Loan 100% flash-closed with zero outside cash & remaining ZLP shares returned!"
    );
    await refreshOnChainPosition();
  };

  // SVG Chart Geometry
  const chartW = 640;
  const chartH = 248;
  const padL = 56;
  const padR = 20;
  const padT = 22;
  const padB = 34;
  const innerW = chartW - padL - padR;
  const innerH = chartH - padT - padB;

  const maxY = useMemo(() => {
    const peak = Math.max(
      ...simulation.points.map((p) =>
        Math.max(p.freevertCollateral, p.freevertDebt, p.alchemixDebt)
      ),
      1
    );
    return peak * 1.12;
  }, [simulation.points]);

  const toX = (m: number) => padL + (Math.min(18, Math.max(0, m)) / 18) * innerW;
  const toY = (v: number) => padT + innerH - (Math.max(0, v) / maxY) * innerH;

  const debtPath = simulation.points
    .map((p, i) => `${i === 0 ? "M" : "L"}${toX(p.month).toFixed(1)},${toY(p.freevertDebt).toFixed(1)}`)
    .join(" ");
  const debtAreaPath = `${debtPath} L${toX(18).toFixed(1)},${toY(0).toFixed(1)} L${toX(0).toFixed(
    1
  )},${toY(0).toFixed(1)} Z`;
  const colPath = simulation.points
    .map(
      (p, i) =>
        `${i === 0 ? "M" : "L"}${toX(p.month).toFixed(1)},${toY(p.freevertCollateral).toFixed(1)}`
    )
    .join(" ");
  const alchPath = simulation.points
    .map(
      (p, i) => `${i === 0 ? "M" : "L"}${toX(p.month).toFixed(1)},${toY(p.alchemixDebt).toFixed(1)}`
    )
    .join(" ");

  const activeHoverPoint =
    hoverMonth !== null
      ? simulation.points.reduce((best, p) =>
          Math.abs(p.month - hoverMonth) < Math.abs(best.month - hoverMonth) ? p : best
        )
      : null;

  return (
    <div className="space-y-8">
      {/* HERO BANNER */}
      <section className="relative overflow-hidden rounded-3xl border border-slate-200/90 bg-white p-6 shadow-card sm:p-8">
        <div
          aria-hidden="true"
          className="pointer-events-none absolute -right-24 -top-24 h-80 w-80 rounded-full bg-cobalt-500/[0.08] blur-3xl"
        />
        <div
          aria-hidden="true"
          className="pointer-events-none absolute -bottom-24 left-1/3 h-64 w-64 rounded-full bg-teal-500/[0.07] blur-3xl"
        />

        <div className="relative flex flex-col justify-between gap-6 lg:flex-row lg:items-center">
          <div className="max-w-2xl">
            <div className="inline-flex flex-wrap items-center gap-2 rounded-full border border-cobalt-200 bg-cobalt-50/90 px-3 py-1 text-xs font-bold text-cobalt-800">
              <Zap className="h-3.5 w-3.5 text-[#0052FF]" />
              Morpho Blue Native · 0% Vault Fee · 0% Flash-Repay Fee · Immutable
            </div>
            <h1 className="mt-3.5 text-2xl font-extrabold tracking-tight text-slate-950 sm:text-4xl">
              Self-Repaying Loans That Pay Off in{" "}
              <span className="bg-gradient-to-r from-[#0052FF] via-cobalt-500 to-teal-600 bg-clip-text text-transparent">
                Months — Not Decades.
              </span>
            </h1>
            <p className="mt-2.5 text-sm leading-relaxed text-slate-600">
              Borrow real native <strong className="text-slate-900">USDC</strong> or{" "}
              <strong className="text-slate-900">WETH</strong> against your auto-compounding{" "}
              <strong className="text-slate-900">zlp.fi v4 Vaults (zlpUSDC &amp; zlpETHBTC)</strong>. High-velocity
              Aerodrome LP yield automatically sweeps down your loan via{" "}
              <strong className="text-slate-900">0%-fee Morpho flash loans</strong> — protected by
              a Chainlink-only flash-loan-proof oracle and a{" "}
              <strong className="text-slate-900">Soft Pre-Liquidation Crash Shield</strong>.
            </p>

            {/* Zero-Custody Fiat Onramp / Offramp & Card Rails Trigger Strip */}
            <div className="mt-4 flex flex-wrap items-center gap-2">
              {!isPermawebOrigin && (
                <>
                  <button
                    type="button"
                    onClick={() => openFiatModal({ tab: "fund" })}
                    className="inline-flex items-center gap-1.5 rounded-xl bg-[#0052FF] px-3.5 py-2 text-xs font-extrabold text-white shadow-sm shadow-cobalt-600/20 transition hover:bg-[#003ECC]"
                  >
                    <Building2 className="h-3.5 w-3.5" />
                    Fund with USD
                  </button>
                  <button
                    type="button"
                    onClick={() => openFiatModal({ tab: "cashout" })}
                    className="inline-flex items-center gap-1.5 rounded-xl border border-teal-300 bg-teal-50/75 px-3.5 py-2 text-xs font-extrabold text-teal-800 transition hover:bg-teal-100"
                  >
                    <ArrowUpFromLine className="h-3.5 w-3.5" />
                    Cash Out to Bank
                  </button>
                </>
              )}
              <button
                type="button"
                onClick={() => openFiatModal({ tab: "card" })}
                className="inline-flex items-center gap-1.5 rounded-xl border border-slate-200 bg-slate-50 px-3 py-2 text-xs font-bold text-slate-700 transition hover:border-cobalt-300 hover:text-cobalt-700"
              >
                <CreditCard className="h-3.5 w-3.5" />
                Send to Card / Exchange
              </button>
              <span className="text-[10px] font-semibold text-slate-500">
                {isPermawebOrigin
                  ? "Static Permaweb mode · 100% on-chain Base transfer"
                  : "Zero-custody Base fiat rails · Powered by Coinbase"}
              </span>
            </div>
          </div>

          {/* 4 Instant Headline Proof Metrics */}
          <div className="grid grid-cols-2 gap-3 sm:grid-cols-2 lg:min-w-[380px]">
            <div className="rounded-2xl border border-cobalt-200/90 bg-cobalt-50/60 p-3.5">
              <div className="text-[11px] font-semibold text-cobalt-800">Backtested Payoff (50% LTV)</div>
              <div className="mt-1 text-xl font-extrabold text-[#0052FF] tabular-nums">
                5.3 – 10.5 mo
              </div>
              <div className="mt-0.5 text-[10px] font-semibold text-slate-500">
                vs. 9–25+ yrs on Alchemix v3
              </div>
            </div>
            <div className="rounded-2xl border border-teal-200/90 bg-teal-50/60 p-3.5">
              <div className="text-[11px] font-semibold text-teal-800">Borrowed Asset</div>
              <div className="mt-1 text-xl font-extrabold text-teal-700">Native USDC / ETH</div>
              <div className="mt-0.5 text-[10px] font-semibold text-slate-500">
                Zero synthetic depeg risk
              </div>
            </div>
            <div className="rounded-2xl border border-slate-200/90 bg-slate-50/80 p-3.5">
              <div className="text-[11px] font-semibold text-slate-600">zlp.fi Protocol Fee</div>
              <div className="mt-1 text-xl font-extrabold text-slate-950 tabular-nums">0.00%</div>
              <div className="mt-0.5 text-[10px] font-semibold text-teal-700">
                0% vault · 0% keeper repay
              </div>
            </div>
            <div className="rounded-2xl border border-amber-200/90 bg-amber-50/75 p-3.5">
              <div className="text-[11px] font-semibold text-amber-900">Crash Protection</div>
              <div className="mt-1 text-xl font-extrabold text-amber-700">Soft Shield</div>
              <div className="mt-0.5 text-[10px] font-semibold text-amber-800/80">
                68%→60% + 86% Like-Kind ETH
              </div>
            </div>
          </div>
        </div>

        {/* 3-MARKET SELECTOR CARDS */}
        <div className="relative mt-6 grid gap-3.5 md:grid-cols-3">
          {MARKETS.map((m) => {
            const active = m.key === selectedKey;
            const liveApr =
              m.key === "usdc-meta"
                ? liveUsdcMetaNetApr
                : liveEthBtcNetApr;
            const liveTvl =
              m.key === "usdc-meta"
                ? metaSnap?.tvlUsdX18 ?? null
                : ethBtcSnap?.tvlUsdX18 ?? null;
            return (
              <button
                key={m.key}
                type="button"
                onClick={() => handleSelectMarket(m.key)}
                className={`group flex flex-col justify-between rounded-2xl border p-4 text-left transition ${
                  active
                    ? "border-[#0052FF] bg-cobalt-50/50 ring-2 ring-[#0052FF]/20 shadow-sm"
                    : "border-slate-200 bg-slate-50/60 hover:border-cobalt-300 hover:bg-white"
                }`}
              >
                <div>
                  <div className="flex items-center justify-between gap-2">
                    <span
                      className={`inline-flex items-center gap-1 rounded-full px-2.5 py-0.5 text-[10px] font-bold ${
                        m.badgeTone === "teal"
                          ? "bg-teal-100 text-teal-800"
                          : m.badgeTone === "amber"
                          ? "bg-amber-100 text-amber-800"
                          : "bg-cobalt-100 text-cobalt-800"
                      }`}
                    >
                      {m.likeKind && <ShieldCheck className="h-3 w-3" />}
                      {m.badge}
                    </span>
                    <span className="font-mono text-[11px] font-bold text-slate-500">
                      LLTV {m.lltvPct}%
                    </span>
                  </div>
                  <div className="mt-2.5 text-sm font-extrabold text-slate-950">{m.title}</div>
                  <p className="mt-1 text-xs leading-relaxed text-slate-600">{m.subtitle}</p>
                </div>

                <div className="mt-3 space-y-1.5 border-t border-slate-200/70 pt-2.5 text-[11px]">
                  <div className="flex items-center justify-between">
                    <span className="font-semibold text-slate-500">
                      Vault TVL:{" "}
                      <strong className="font-mono text-slate-900">
                        {liveTvl !== null ? formatUsd(liveTvl, true) : "Live Base"}
                      </strong>
                    </span>
                    <span className="font-semibold text-slate-500">
                      Live Net APR:{" "}
                      <strong
                        className={`font-mono ${
                          liveApr !== null && liveApr >= 0 ? "text-teal-700" : "text-amber-700"
                        }`}
                      >
                        {liveApr !== null ? `${liveApr.toFixed(1)}%` : `${m.defaultYieldAprPct}% est`}
                      </strong>
                    </span>
                  </div>
                  {isControllerLive && (
                    <div className="flex items-center justify-between text-[10px]">
                      <span className="font-semibold text-slate-500">Morpho Borrow Liquidity:</span>
                      {(() => {
                        const liq = marketLiquidity[m.key];
                        if (!liq) {
                          return <span className="font-mono text-slate-400">Loading…</span>;
                        }
                        const availNum = Number(formatUnits(liq.available, m.loanDecimals));
                        return availNum > 0 ? (
                          <strong className="font-mono text-teal-700">
                            {formatLoanVal(availNum, m.loanSymbol)} avail
                          </strong>
                        ) : (
                          <span className="rounded-md bg-amber-100/90 px-1.5 py-0.5 font-mono font-bold text-amber-800">
                            {m.loanSymbol === "USDC" ? "$0" : "0 WETH"} · Needs Lend Supply
                          </span>
                        );
                      })()}
                    </div>
                  )}
                </div>
              </button>
            );
          })}
        </div>
      </section>

      {/* INTERACTIVE LOAN SIMULATOR + LIVE PAYOFF CURVE + 1-CLICK EXECUTION PANEL */}
      <section className="grid gap-6 lg:grid-cols-12">
        {/* LEFT 7 COLS: INTERACTIVE CONTROLS & SVG PAYOFF CURVE */}
        <div className="space-y-5 rounded-3xl border border-slate-200/90 bg-white p-6 shadow-card lg:col-span-7">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <div>
              <h2 className="text-lg font-extrabold tracking-tight text-slate-950">
                Interactive Self-Repaying Loan Simulator
              </h2>
              <p className="text-xs text-slate-500">
                Watch your zlp.fi loan pay itself down to{" "}
                <strong className="text-slate-800">$0</strong> vs. Alchemix v3&apos;s multi-decade curve
              </p>
            </div>
            <button
              type="button"
              onClick={() => setShowAdvanced((v) => !v)}
              className="inline-flex items-center gap-1 rounded-xl border border-slate-200 bg-slate-50 px-3 py-1.5 text-[11px] font-bold text-slate-700 hover:border-cobalt-300 hover:text-cobalt-700"
            >
              <Info className="h-3.5 w-3.5" />
              {showAdvanced ? "Hide Rate Sliders" : "Tune APR Assumptions"}
            </button>
          </div>

          {activeLiveNetApr !== null && activeLiveNetApr <= 0 && (
            <div className="flex items-start gap-2 rounded-2xl border border-amber-200/90 bg-amber-50/75 px-3.5 py-2.5 text-[11px] leading-relaxed text-amber-950">
              <Shield className="mt-0.5 h-3.5 w-3.5 shrink-0 text-amber-700" />
              <span>
                <strong>Idle Shelter Regime Active ({activeLiveNetApr.toFixed(1)}% instant Net-of-LVR):</strong>{" "}
                On-chain Turbo Sweep automatically pauses during Idle Cash Shelter / Spot Bunker
                regimes so you never sell collateral into volatile drawdowns. Curve below models
                full-cycle average APR ({yieldAprPct}%).
              </span>
            </div>
          )}

          {/* Strategy Mode Pills */}
          <div className="grid grid-cols-1 gap-2 sm:grid-cols-3">
            {(
              [
                {
                  id: "principal-protected" as StrategyMode,
                  label: "Principal-Protected",
                  desc: "Trims ONLY profit above deposit",
                  icon: Shield
                },
                {
                  id: "turbo-sweep" as StrategyMode,
                  label: "Turbo Yield-Sweep",
                  desc: "Fastest payoff · Pauses if Net ≤ 0",
                  icon: Flame
                },
                {
                  id: "loop-1-5x" as StrategyMode,
                  label: "1.5× Yield Loop",
                  desc: "0%-fee flash loop · 1.5× APR",
                  icon: Repeat
                }
              ] as const
            ).map((opt) => {
              const Icon = opt.icon;
              const active = strategyMode === opt.id;
              return (
                <button
                  key={opt.id}
                  type="button"
                  onClick={() => setStrategyMode(opt.id)}
                  className={`flex items-start gap-2.5 rounded-2xl border p-3 text-left transition ${
                    active
                      ? "border-[#0052FF] bg-[#0052FF] text-white shadow-sm"
                      : "border-slate-200 bg-slate-50/80 text-slate-800 hover:border-cobalt-300 hover:bg-white"
                  }`}
                >
                  <Icon
                    className={`mt-0.5 h-4 w-4 shrink-0 ${
                      active ? "text-white" : "text-[#0052FF]"
                    }`}
                  />
                  <div>
                    <div className="text-xs font-extrabold">{opt.label}</div>
                    <div
                      className={`text-[10px] leading-snug ${
                        active ? "text-cobalt-100" : "text-slate-500"
                      }`}
                    >
                      {opt.desc}
                    </div>
                  </div>
                </button>
              );
            })}
          </div>

          {/* Deposit & LTV Sliders */}
          <div className="grid gap-4 rounded-2xl border border-slate-200/80 bg-slate-50/70 p-4 sm:grid-cols-2">
            <div>
              {effectiveCollateralSource === "shares" ? (
                <>
                  <div className="flex items-center justify-between gap-2 text-xs font-bold text-slate-700">
                    <span>Pledge {market.collateralSymbol} Shares</span>
                    {isConnected && userLendState.walletShareBalance > 0n && (
                      <div className="flex gap-1">
                        {([25, 50, 75, 100] as const).map((pct) => (
                          <button
                            key={pct}
                            type="button"
                            onClick={() => {
                              if (pct === 100) {
                                setUseMaxShares(true);
                                setSharesInput(
                                  trimUnitsForInput(userLendState.walletShareBalance, 18, 4)
                                );
                              } else {
                                setUseMaxShares(false);
                                const amt = (userLendState.walletShareBalance * BigInt(pct)) / 100n;
                                setSharesInput(trimUnitsForInput(amt, 18, 4));
                              }
                            }}
                            className="rounded-lg bg-white px-1.5 py-0.5 font-mono text-[10px] font-bold text-slate-600 transition hover:bg-cobalt-50 hover:text-cobalt-700"
                          >
                            {pct === 100 ? "MAX" : `${pct}%`}
                          </button>
                        ))}
                      </div>
                    )}
                  </div>
                  <div className="mt-2 flex items-center rounded-xl border border-slate-300 bg-white px-3 py-2 focus-within:border-[#0052FF]">
                    <input
                      type="number"
                      min={0}
                      step="any"
                      placeholder="0.00"
                      value={sharesInput}
                      onChange={(e) => {
                        setUseMaxShares(false);
                        setSharesInput(e.target.value);
                      }}
                      className="w-full bg-transparent font-mono text-base font-extrabold text-slate-950 outline-none"
                    />
                    <span className="ml-2 text-xs font-bold text-slate-500">
                      {market.collateralSymbol}
                    </span>
                  </div>
                  <div className="mt-1.5 flex items-center justify-between font-mono text-[10px] font-semibold text-slate-500">
                    <span>
                      Wallet:{" "}
                      <strong className="text-slate-700">
                        {formatTokenPrecise(userLendState.walletShareBalance, 18, 3)}{" "}
                        {market.collateralSymbol}
                      </strong>
                    </span>
                    {onChainOrder.newColHaircutRaw > 0n && (
                      <span className="text-teal-700">
                        ≈{" "}
                        {formatLoanVal(
                          Number(formatUnits(onChainOrder.newColHaircutRaw, market.loanDecimals)),
                          market.loanSymbol
                        )}{" "}
                        oracle val
                      </span>
                    )}
                  </div>
                </>
              ) : (
                <>
                  <div className="flex items-center justify-between gap-2 text-xs font-bold text-slate-700">
                    <span>Your Deposit ({market.loanSymbol})</span>
                    <div className="flex gap-1">
                      {(market.loanSymbol === "WETH"
                        ? ["5", "20", "50"]
                        : ["10000", "50000", "100000"]
                      ).map((preset) => (
                        <button
                          key={preset}
                          type="button"
                          onClick={() => {
                            setUseMaxDeposit(false);
                            setDepositInput(preset);
                          }}
                          className={`rounded-lg px-2 py-0.5 font-mono text-[10px] font-bold transition ${
                            !useMaxDeposit && depositInput === preset
                              ? "bg-[#0052FF] text-white"
                              : "bg-white text-slate-600 hover:bg-cobalt-50 hover:text-cobalt-700"
                          }`}
                        >
                          {market.loanSymbol === "WETH"
                            ? `${preset} ETH`
                            : `$${Number(preset) / 1000}k`}
                        </button>
                      ))}
                      {isConnected && userLendState.walletLoanBalance > 0n && (
                        <button
                          type="button"
                          onClick={() => {
                            setUseMaxDeposit(true);
                            setDepositInput(
                              trimUnitsForInput(
                                userLendState.walletLoanBalance,
                                market.loanDecimals,
                                market.loanSymbol === "USDC" ? 2 : 4
                              )
                            );
                          }}
                          className={`rounded-lg px-2 py-0.5 font-mono text-[10px] font-bold transition ${
                            useMaxDeposit
                              ? "bg-teal-600 text-white"
                              : "bg-teal-50 text-teal-800 hover:bg-teal-100"
                          }`}
                        >
                          MAX
                        </button>
                      )}
                    </div>
                  </div>
                  <div className="mt-2 flex items-center rounded-xl border border-slate-300 bg-white px-3 py-2 focus-within:border-[#0052FF]">
                    <span className="mr-1.5 font-mono text-sm font-bold text-slate-400">
                      {market.loanSymbol === "USDC" ? "$" : "Ξ"}
                    </span>
                    <input
                      type="number"
                      min={0}
                      step="any"
                      value={depositInput}
                      onChange={(e) => {
                        setUseMaxDeposit(false);
                        setDepositInput(e.target.value);
                      }}
                      className="w-full bg-transparent font-mono text-base font-extrabold text-slate-950 outline-none"
                    />
                    <span className="ml-2 text-xs font-bold text-slate-500">
                      {market.loanSymbol}
                    </span>
                  </div>
                  {isConnected && (
                    <div className="mt-1.5 flex items-center justify-between font-mono text-[10px] font-semibold text-slate-500">
                      <span>
                        Wallet:{" "}
                        <strong className="text-slate-700">
                          {formatTokenPrecise(
                            userLendState.walletLoanBalance,
                            market.loanDecimals,
                            market.loanSymbol === "USDC" ? 2 : 4
                          )}{" "}
                          {market.loanSymbol}
                        </strong>
                      </span>
                      {userLendState.walletShareBalance > 0n && strategyMode !== "loop-1-5x" && (
                        <button
                          type="button"
                          onClick={() => {
                            setCollateralSource("shares");
                            setUseMaxShares(true);
                            setSharesInput(
                              trimUnitsForInput(userLendState.walletShareBalance, 18, 4)
                            );
                          }}
                          className="font-bold text-[#0052FF] hover:underline"
                        >
                          Use {formatTokenPrecise(userLendState.walletShareBalance, 18, 2)}{" "}
                          {market.collateralSymbol} →
                        </button>
                      )}
                    </div>
                  )}
                </>
              )}
            </div>

            <div>
              <div className="flex items-center justify-between text-xs font-bold text-slate-700">
                <span>{strategyMode === "loop-1-5x" ? "Loop LTV (Fixed 1.5×)" : "Borrow LTV"}</span>
                <span className="font-mono text-sm font-extrabold text-[#0052FF]">
                  {simulation.effectiveLtvPct.toFixed(1)}% ·{" "}
                  {formatLoanVal(simulation.startDebt, market.loanSymbol)}
                </span>
              </div>
              <input
                type="range"
                min={10}
                max={market.maxSafeLtvPct}
                step={1}
                disabled={strategyMode === "loop-1-5x"}
                value={strategyMode === "loop-1-5x" ? 33 : ltvPct}
                onChange={(e) => setLtvPct(Number(e.target.value))}
                className="mt-3 h-2 w-full cursor-pointer accent-[#0052FF] disabled:opacity-50"
              />
              <div className="mt-1.5 flex justify-between font-mono text-[10px] font-semibold text-slate-400">
                <span>10% Ultra-Safe</span>
                <span>35% Sweet Spot</span>
                <span>{market.maxSafeLtvPct}% Max Rec.</span>
              </div>
            </div>
          </div>

          {/* Optional Rate Sliders */}
          {showAdvanced && (
            <div className="grid gap-4 rounded-2xl border border-cobalt-200/80 bg-cobalt-50/40 p-4 sm:grid-cols-2">
              <div>
                <div className="flex items-center justify-between text-xs font-bold text-slate-700">
                  <span>Expected Vault Net APR</span>
                  <span className="font-mono font-extrabold text-teal-700">{yieldAprPct}%</span>
                </div>
                <input
                  type="range"
                  min={25}
                  max={240}
                  step={5}
                  value={yieldAprPct}
                  onChange={(e) => setYieldAprPct(Number(e.target.value))}
                  className="mt-2 h-2 w-full cursor-pointer accent-teal-600"
                />
                <div className="mt-1 flex items-center justify-between text-[10px] text-slate-500">
                  <span>Conservative 25%</span>
                  {activeLiveGrossApr !== null && (
                    <button
                      type="button"
                      onClick={() =>
                        setYieldAprPct(Math.max(25, Math.min(240, Math.round(activeLiveGrossApr))))
                      }
                      className="font-bold text-[#0052FF] hover:underline"
                    >
                      Use Live Gross ({activeLiveGrossApr.toFixed(0)}%)
                    </button>
                  )}
                  <span>Bull 240%</span>
                </div>
              </div>
              <div>
                <div className="flex items-center justify-between text-xs font-bold text-slate-700">
                  <span>Morpho Borrow Rate</span>
                  <span className="font-mono font-extrabold text-slate-900">
                    {borrowAprPct.toFixed(1)}%
                  </span>
                </div>
                <input
                  type="range"
                  min={2}
                  max={15}
                  step={0.5}
                  value={borrowAprPct}
                  onChange={(e) => setBorrowAprPct(Number(e.target.value))}
                  className="mt-2 h-2 w-full cursor-pointer accent-slate-700"
                />
                <div className="mt-1 flex justify-between text-[10px] text-slate-500">
                  <span>2% Low Util</span>
                  <span>8% Target</span>
                  <span>15% Peak</span>
                </div>
              </div>
            </div>
          )}

          {/* LIVE INTERACTIVE DUAL-CURVE SVG PAYOFF TRAJECTORY CHART */}
          <div className="rounded-2xl border border-slate-200/90 bg-gradient-to-b from-slate-50/60 to-white p-4">
            <div className="mb-2 flex flex-wrap items-center justify-between gap-2">
              <div className="flex flex-wrap items-center gap-3 text-[11px] font-bold">
                <span className="inline-flex items-center gap-1.5 text-[#0052FF]">
                  <span className="h-2.5 w-2.5 rounded-full bg-[#0052FF]" />
                  zlp.fi Remaining Debt
                </span>
                <span className="inline-flex items-center gap-1.5 text-teal-700">
                  <span className="h-0.5 w-4 border-t-2 border-dashed border-teal-600" />
                  zlp.fi Collateral
                </span>
                <span className="inline-flex items-center gap-1.5 text-rose-500">
                  <span className="h-0.5 w-4 border-t-2 border-dotted border-rose-400" />
                  Alchemix v3 Debt ({market.alchemixAsset})
                </span>
              </div>
              {activeHoverPoint ? (
                <span className="rounded-lg bg-slate-900 px-2.5 py-1 font-mono text-[10px] font-bold text-white">
                  Mo {activeHoverPoint.month}: Debt{" "}
                  {formatLoanVal(activeHoverPoint.freevertDebt, market.loanSymbol)} · Col{" "}
                  {formatLoanVal(activeHoverPoint.freevertCollateral, market.loanSymbol)}
                </span>
              ) : (
                <span className="rounded-lg bg-teal-50 px-2.5 py-1 font-mono text-[10px] font-extrabold text-teal-800">
                  {simulation.payoffMonths !== null
                    ? `DEBT-FREE IN ${simulation.payoffMonths} MONTHS (~${simulation.speedMultiple}× faster than Alchemix!)`
                    : "Paying down steadily"}
                </span>
              )}
            </div>

            <svg
              viewBox={`0 0 ${chartW} ${chartH}`}
              className="h-auto w-full select-none overflow-visible"
              onMouseLeave={() => setHoverMonth(null)}
            >
              <defs>
                <linearGradient id="fvDebtGrad" x1="0" y1="0" x2="0" y2="1">
                  <stop offset="0%" stopColor="#0052FF" stopOpacity="0.24" />
                  <stop offset="100%" stopColor="#0052FF" stopOpacity="0.01" />
                </linearGradient>
              </defs>

              {/* Horizontal gridlines */}
              {[0, 0.25, 0.5, 0.75, 1].map((frac) => {
                const yVal = maxY * frac;
                const y = toY(yVal);
                return (
                  <g key={frac}>
                    <line
                      x1={padL}
                      x2={chartW - padR}
                      y1={y}
                      y2={y}
                      stroke="#e2e8f0"
                      strokeDasharray={frac === 0 ? undefined : "3 3"}
                    />
                    <text
                      x={padL - 8}
                      y={y + 3.5}
                      textAnchor="end"
                      className="fill-slate-400 font-mono text-[10px]"
                    >
                      {market.loanSymbol === "USDC"
                        ? yVal >= 1000
                          ? `$${(yVal / 1000).toFixed(0)}k`
                          : `$${yVal.toFixed(0)}`
                        : `${yVal.toFixed(0)}Ξ`}
                    </text>
                  </g>
                );
              })}

              {/* X-axis month labels */}
              {[0, 3, 6, 9, 12, 15, 18].map((m) => (
                <text
                  key={m}
                  x={toX(m)}
                  y={chartH - 10}
                  textAnchor="middle"
                  className="fill-slate-500 font-mono text-[10px] font-semibold"
                >
                  Mo {m}
                </text>
              ))}

              {/* Curves */}
              <path d={debtAreaPath} fill="url(#fvDebtGrad)" />
              <path
                d={colPath}
                fill="none"
                stroke="#0d9488"
                strokeWidth="2.2"
                strokeDasharray="6 4"
              />
              <path
                d={alchPath}
                fill="none"
                stroke="#f43f5e"
                strokeWidth="2.2"
                strokeDasharray="2 4"
              />
              <path d={debtPath} fill="none" stroke="#0052FF" strokeWidth="3.2" strokeLinecap="round" />

              {/* Glowing DEBT-FREE milestone marker */}
              {simulation.payoffMonths !== null && simulation.payoffMonths <= 18 && (
                <g>
                  <line
                    x1={toX(simulation.payoffMonths)}
                    x2={toX(simulation.payoffMonths)}
                    y1={padT}
                    y2={toY(0)}
                    stroke="#0052FF"
                    strokeWidth="1.2"
                    strokeDasharray="3 3"
                    opacity="0.6"
                  />
                  <circle
                    cx={toX(simulation.payoffMonths)}
                    cy={toY(0)}
                    r="6"
                    fill="#0052FF"
                    stroke="#ffffff"
                    strokeWidth="2.5"
                  />
                  <rect
                    x={Math.min(toX(simulation.payoffMonths) - 48, chartW - padR - 102)}
                    y={padT + 2}
                    width="102"
                    height="22"
                    rx="7"
                    fill="#0052FF"
                  />
                  <text
                    x={Math.min(toX(simulation.payoffMonths) + 3, chartW - padR - 51)}
                    y={padT + 16}
                    textAnchor="middle"
                    className="fill-white font-mono text-[10px] font-bold"
                  >
                    $0 Debt · Mo {simulation.payoffMonths}
                  </text>
                </g>
              )}

              {/* Interactive invisible hover targets */}
              {simulation.points.map((pt) => (
                <rect
                  key={pt.month}
                  x={toX(pt.month) - 16}
                  y={padT}
                  width="32"
                  height={innerH}
                  fill="transparent"
                  onMouseEnter={() => setHoverMonth(pt.month)}
                />
              ))}
            </svg>

            {/* 4 Instant KPI Tiles Below Chart */}
            <div className="mt-3 grid grid-cols-2 gap-2.5 sm:grid-cols-4">
              <div className="rounded-xl border border-cobalt-200/80 bg-cobalt-50/50 p-2.5">
                <div className="text-[10px] font-semibold text-cobalt-800">Debt-Free In</div>
                <div className="mt-0.5 font-mono text-sm font-extrabold text-[#0052FF]">
                  {simulation.payoffMonths !== null ? `${simulation.payoffMonths} mo` : "> 18 mo"}
                </div>
              </div>
              <div className="rounded-xl border border-slate-200 bg-white p-2.5">
                <div className="text-[10px] font-semibold text-slate-500">Alchemix v3 Time</div>
                <div className="mt-0.5 font-mono text-sm font-extrabold text-rose-600">
                  {simulation.alchYears.toFixed(1)} yrs
                </div>
              </div>
              <div className="rounded-xl border border-slate-200 bg-white p-2.5">
                <div className="text-[10px] font-semibold text-slate-500">Est. Interest Paid</div>
                <div className="mt-0.5 font-mono text-sm font-extrabold text-slate-900">
                  {formatLoanVal(simulation.totalInterestPaid, market.loanSymbol)}
                </div>
              </div>
              <div className="rounded-xl border border-teal-200/80 bg-teal-50/60 p-2.5">
                <div className="text-[10px] font-semibold text-teal-800">18-Mo Collateral</div>
                <div className="mt-0.5 font-mono text-sm font-extrabold text-teal-700">
                  {formatLoanVal(simulation.endCollateral18m, market.loanSymbol)}
                </div>
              </div>
            </div>
          </div>

          {/* SOFT PRE-LIQUIDATION SHIELD VISUAL GAUGE */}
          <div className="rounded-2xl border border-slate-200/90 bg-slate-50/70 p-4">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <div className="flex items-center gap-2 text-xs font-extrabold text-slate-900">
                <ShieldCheck className="h-4 w-4 text-[#0052FF]" />
                Soft Pre-Liquidation Crash Shield Gauge
              </div>
              <span className="rounded-full bg-white px-2.5 py-0.5 font-mono text-[11px] font-bold text-slate-700 shadow-sm">
                {market.likeKind
                  ? "Like-Kind ETH Debt: Immune to USD ETH Crashes!"
                  : `-${simulation.crashToShieldPct.toFixed(0)}% drop before Shield · -${simulation.crashToHardLiqPct.toFixed(0)}% before Hard Liq`}
              </span>
            </div>

            <div className="relative mt-4 h-4 w-full overflow-hidden rounded-full bg-slate-200">
              {/* Safe zone */}
              <div
                className="absolute inset-y-0 left-0 bg-gradient-to-r from-teal-500 to-[#0052FF]"
                style={{ width: `${market.preLiqTriggerPct}%` }}
              />
              {/* Soft pre-liq shield zone */}
              <div
                className="absolute inset-y-0 bg-amber-400"
                style={{
                  left: `${market.preLiqTriggerPct}%`,
                  width: `${market.lltvPct - market.preLiqTriggerPct}%`
                }}
              />
              {/* Hard liquidation zone */}
              <div
                className="absolute inset-y-0 right-0 bg-rose-500"
                style={{ width: `${100 - market.lltvPct}%` }}
              />
              {/* Current LTV marker */}
              <div
                className="absolute top-1/2 h-5 w-1.5 -translate-x-1/2 -translate-y-1/2 rounded-full border border-white bg-slate-950 shadow"
                style={{ left: `${Math.min(98, simulation.effectiveLtvPct)}%` }}
              />
            </div>

            <div className="mt-2 flex flex-wrap items-center justify-between gap-2 text-[10px] font-bold">
              <span className="text-[#0052FF]">
                Your LTV: {simulation.effectiveLtvPct.toFixed(1)}% (Safe)
              </span>
              <span className="text-amber-700">
                Soft Shield: {market.preLiqTriggerPct}% → auto-restores {market.preLiqTargetPct}% (0.75% fee)
              </span>
              <span className="text-rose-600">Hard Morpho LLTV: {market.lltvPct}%</span>
            </div>
          </div>
        </div>

        {/* RIGHT 5 COLS: 1-CLICK BORROW / SHARE-PLEDGE / LEND & EARN / LIVE POSITION */}
        <div className="flex flex-col justify-between space-y-5 rounded-3xl border border-slate-200/90 bg-white p-6 shadow-card lg:col-span-5">
          <div className="space-y-4">
            {/* Top Mode Switcher: Borrow / Loop vs Lend & Earn */}
            {isControllerLive && (
              <div className="grid grid-cols-2 gap-1.5 rounded-2xl border border-slate-200/90 bg-slate-100 p-1">
                <button
                  type="button"
                  onClick={() => setActionTab("borrow")}
                  className={`flex items-center justify-center gap-1.5 rounded-xl px-3 py-2 text-xs font-extrabold transition ${
                    actionTab === "borrow"
                      ? "bg-[#0052FF] text-white shadow-sm"
                      : "text-slate-600 hover:text-slate-900"
                  }`}
                >
                  <Zap className="h-3.5 w-3.5" />
                  Borrow / Loop
                </button>
                <button
                  type="button"
                  onClick={() => setActionTab("lend")}
                  className={`flex items-center justify-center gap-1.5 rounded-xl px-3 py-2 text-xs font-extrabold transition ${
                    actionTab === "lend"
                      ? "bg-teal-600 text-white shadow-sm"
                      : "text-slate-600 hover:text-slate-900"
                  }`}
                >
                  <Coins className="h-3.5 w-3.5" />
                  Lend &amp; Earn
                  {activeMarketState && activeMarketState.available === 0n ? (
                    <span
                      className={`rounded-full px-1.5 py-0.5 font-mono text-[9px] font-bold ${
                        actionTab === "lend"
                          ? "bg-white/20 text-white"
                          : "bg-amber-100 text-amber-800"
                      }`}
                    >
                      Seed
                    </span>
                  ) : userLendState.suppliedAssets > 0n ? (
                    <span
                      className={`rounded-full px-1.5 py-0.5 font-mono text-[9px] font-bold ${
                        actionTab === "lend"
                          ? "bg-white/20 text-white"
                          : "bg-teal-100 text-teal-800"
                      }`}
                    >
                      Active
                    </span>
                  ) : null}
                </button>
              </div>
            )}

            <div className="flex items-center justify-between gap-2">
              <h2 className="text-lg font-extrabold tracking-tight text-slate-950">
                {actionTab === "lend" && isControllerLive
                  ? `Lend ${market.loanSymbol} on Morpho Blue`
                  : strategyMode === "loop-1-5x"
                  ? "1-Click 1.5× Yield Loop"
                  : "Open Self-Repaying Loan"}
              </h2>
              <div className="flex items-center gap-1.5">
                {isControllerLive && (
                  <button
                    type="button"
                    onClick={refreshOnChainPosition}
                    title="Refresh live Morpho Blue state"
                    className="rounded-lg border border-slate-200 bg-slate-50 p-1.5 text-slate-500 hover:border-cobalt-300 hover:text-cobalt-700"
                  >
                    <RefreshCw className={`h-3.5 w-3.5 ${loadingPosition ? "animate-spin" : ""}`} />
                  </button>
                )}
                <span
                  className={`inline-flex items-center gap-1 rounded-full px-2.5 py-1 text-[10px] font-bold ${
                    isControllerLive
                      ? "bg-teal-100 text-teal-800"
                      : "bg-amber-100 text-amber-800"
                  }`}
                >
                  <span
                    className={`h-1.5 w-1.5 rounded-full ${
                      isControllerLive ? "bg-teal-600 animate-pulse" : "bg-amber-500"
                    }`}
                  />
                  {isControllerLive ? "Live on Base" : "v3 Legacy View"}
                </span>
              </div>
            </div>

            {actionTab === "lend" && isControllerLive ? (
              /* ==================== LEND & EARN PANEL (MORPHO BLUE DIRECT) ==================== */
              <div className="space-y-4">
                {/* Supply vs Withdraw Sub-Toggle */}
                <div className="grid grid-cols-2 gap-2">
                  <button
                    type="button"
                    onClick={() => {
                      setLendSubMode("supply");
                      setLendInput("");
                      setUseMaxLend(false);
                    }}
                    className={`flex items-center justify-center gap-1.5 rounded-xl border px-3 py-2 text-xs font-extrabold transition ${
                      lendSubMode === "supply"
                        ? "border-teal-600 bg-teal-600 text-white shadow-sm"
                        : "border-slate-200 bg-slate-50 text-slate-700 hover:border-teal-300"
                    }`}
                  >
                    <ArrowDownToLine className="h-3.5 w-3.5" />
                    Supply {market.loanSymbol}
                  </button>
                  <button
                    type="button"
                    onClick={() => {
                      setLendSubMode("withdraw");
                      setLendInput("");
                      setUseMaxLend(false);
                    }}
                    className={`flex items-center justify-center gap-1.5 rounded-xl border px-3 py-2 text-xs font-extrabold transition ${
                      lendSubMode === "withdraw"
                        ? "border-[#0052FF] bg-[#0052FF] text-white shadow-sm"
                        : "border-slate-200 bg-slate-50 text-slate-700 hover:border-cobalt-300"
                    }`}
                  >
                    <ArrowUpFromLine className="h-3.5 w-3.5" />
                    Withdraw {market.loanSymbol}
                  </button>
                </div>

                {/* Live Morpho Market Telemetry Grid */}
                <div className="grid grid-cols-2 gap-2 rounded-2xl border border-slate-200/90 bg-slate-50/75 p-3.5 text-xs">
                  <div className="rounded-xl bg-white p-2.5">
                    <div className="text-[10px] font-semibold text-slate-500">Total Supplied</div>
                    <div className="mt-0.5 font-mono text-sm font-extrabold text-slate-950">
                      {activeMarketState
                        ? formatLoanVal(
                            Number(formatUnits(activeMarketState.totalSupply, market.loanDecimals)),
                            market.loanSymbol
                          )
                        : "—"}
                    </div>
                  </div>
                  <div className="rounded-xl bg-white p-2.5">
                    <div className="text-[10px] font-semibold text-slate-500">Available Cash</div>
                    <div className="mt-0.5 font-mono text-sm font-extrabold text-teal-700">
                      {activeMarketState
                        ? formatLoanVal(
                            Number(formatUnits(activeMarketState.available, market.loanDecimals)),
                            market.loanSymbol
                          )
                        : "—"}
                    </div>
                  </div>
                  <div className="rounded-xl bg-white p-2.5">
                    <div className="text-[10px] font-semibold text-slate-500">Utilization</div>
                    <div className="mt-0.5 font-mono text-sm font-extrabold text-slate-900">
                      {activeMarketState ? `${activeMarketState.utilizationPct.toFixed(1)}%` : "—"}
                    </div>
                  </div>
                  <div className="rounded-xl bg-white p-2.5">
                    <div className="text-[10px] font-semibold text-slate-500">
                      Supply / Borrow APY
                    </div>
                    <div className="mt-0.5 font-mono text-sm font-extrabold text-[#0052FF]">
                      {activeMarketState?.supplyApyPct !== null &&
                      activeMarketState?.supplyApyPct !== undefined
                        ? `${activeMarketState.supplyApyPct.toFixed(2)}%`
                        : "—"}{" "}
                      <span className="text-[11px] font-semibold text-slate-400">/</span>{" "}
                      <span className="text-slate-700">
                        {activeMarketState?.borrowApyPct !== null &&
                        activeMarketState?.borrowApyPct !== undefined
                          ? `${activeMarketState.borrowApyPct.toFixed(2)}%`
                          : "—"}
                      </span>
                    </div>
                  </div>
                </div>

                {/* User's Current Lending Position Card */}
                {isConnected && (
                  <div className="flex items-center justify-between rounded-2xl border border-teal-200 bg-teal-50/50 px-4 py-3 text-xs">
                    <div>
                      <div className="text-[10px] font-bold uppercase tracking-wider text-teal-800">
                        Your Supplied Position
                      </div>
                      <div className="mt-0.5 font-mono text-base font-extrabold text-teal-700">
                        {formatTokenPrecise(
                          userLendState.suppliedAssets,
                          market.loanDecimals,
                          market.loanSymbol === "USDC" ? 2 : 4
                        )}{" "}
                        {market.loanSymbol}
                      </div>
                    </div>
                    <div className="text-right">
                      <div className="text-[10px] font-semibold text-slate-500">
                        Withdrawable Now
                      </div>
                      <div className="mt-0.5 font-mono text-xs font-extrabold text-slate-900">
                        {formatTokenPrecise(
                          lendOrder.maxWithdrawable,
                          market.loanDecimals,
                          market.loanSymbol === "USDC" ? 2 : 4
                        )}{" "}
                        {market.loanSymbol}
                      </div>
                    </div>
                  </div>
                )}

                {/* Supply / Withdraw Input Box */}
                <div className="space-y-2 rounded-2xl border border-slate-200/90 bg-slate-50/75 p-4">
                  <div className="flex items-center justify-between text-xs font-bold text-slate-700">
                    <span>
                      {lendSubMode === "supply"
                        ? `Amount to Supply (${market.loanSymbol})`
                        : `Amount to Withdraw (${market.loanSymbol})`}
                    </span>
                    {isConnected && (
                      <div className="flex gap-1">
                        {([25, 50, 75, 100] as const).map((pct) => {
                          const base =
                            lendSubMode === "supply"
                              ? userLendState.walletLoanBalance
                              : lendOrder.maxWithdrawable;
                          return (
                            <button
                              key={pct}
                              type="button"
                              disabled={base === 0n}
                              onClick={() => {
                                if (pct === 100) {
                                  setUseMaxLend(true);
                                  setLendInput(
                                    trimUnitsForInput(
                                      base,
                                      market.loanDecimals,
                                      market.loanSymbol === "USDC" ? 2 : 4
                                    )
                                  );
                                } else {
                                  setUseMaxLend(false);
                                  const amt = (base * BigInt(pct)) / 100n;
                                  setLendInput(
                                    trimUnitsForInput(
                                      amt,
                                      market.loanDecimals,
                                      market.loanSymbol === "USDC" ? 2 : 4
                                    )
                                  );
                                }
                              }}
                              className="rounded-lg bg-white px-2 py-0.5 font-mono text-[10px] font-bold text-slate-600 transition hover:bg-teal-50 hover:text-teal-700 disabled:opacity-40"
                            >
                              {pct === 100 ? "MAX" : `${pct}%`}
                            </button>
                          );
                        })}
                      </div>
                    )}
                  </div>
                  <div className="flex items-center rounded-xl border border-slate-300 bg-white px-3 py-2.5 focus-within:border-teal-500">
                    <span className="mr-1.5 font-mono text-sm font-bold text-slate-400">
                      {market.loanSymbol === "USDC" ? "$" : "Ξ"}
                    </span>
                    <input
                      type="number"
                      min={0}
                      step="any"
                      placeholder="0.00"
                      value={lendInput}
                      onChange={(e) => {
                        setUseMaxLend(false);
                        setLendInput(e.target.value);
                      }}
                      className="w-full bg-transparent font-mono text-base font-extrabold text-slate-950 outline-none"
                    />
                    <span className="ml-2 text-xs font-bold text-slate-500">
                      {market.loanSymbol}
                    </span>
                  </div>
                  <div className="flex items-center justify-between font-mono text-[10px] font-semibold text-slate-500">
                    <span>
                      {lendSubMode === "supply" ? "Wallet Balance:" : "Max Withdrawable:"}{" "}
                      <strong className="text-slate-700">
                        {formatTokenPrecise(
                          lendSubMode === "supply"
                            ? userLendState.walletLoanBalance
                            : lendOrder.maxWithdrawable,
                          market.loanDecimals,
                          market.loanSymbol === "USDC" ? 2 : 4
                        )}{" "}
                        {market.loanSymbol}
                      </strong>
                    </span>
                    {lendSubMode === "withdraw" && lendOrder.canBurnAllShares && (
                      <span className="text-teal-700">100% Share Burn (0 Dust)</span>
                    )}
                  </div>
                </div>

                {/* Lend Submit Button */}
                {!isConnected ? (
                  <button
                    type="button"
                    onClick={onOpenConnectMenu}
                    className="flex w-full items-center justify-center gap-2 rounded-2xl bg-teal-600 px-5 py-3.5 text-sm font-extrabold text-white shadow-md hover:bg-teal-700"
                  >
                    <Wallet className="h-4 w-4" />
                    Connect Wallet to {lendSubMode === "supply" ? "Supply" : "Withdraw"}
                  </button>
                ) : (
                  <button
                    type="button"
                    disabled={Boolean(busyAction) || !lendOrder.canSubmit}
                    onClick={lendSubMode === "supply" ? handleSupplyMorpho : handleWithdrawMorpho}
                    className={`flex w-full items-center justify-center gap-2 rounded-2xl px-5 py-3.5 text-sm font-extrabold text-white shadow-md transition disabled:cursor-not-allowed disabled:opacity-50 ${
                      lendSubMode === "supply"
                        ? "bg-teal-600 hover:bg-teal-700"
                        : "bg-[#0052FF] hover:bg-[#003ECC]"
                    }`}
                  >
                    {lendSubMode === "supply" ? (
                      <>
                        <ArrowDownToLine className="h-4 w-4" />
                        {lendOrder.canSubmit
                          ? `Supply ${formatTokenPrecise(
                              lendOrder.rawAmount,
                              market.loanDecimals,
                              market.loanSymbol === "USDC" ? 2 : 4
                            )} ${market.loanSymbol} to Morpho`
                          : lendOrder.blockReason ?? `Supply ${market.loanSymbol}`}
                      </>
                    ) : (
                      <>
                        <ArrowUpFromLine className="h-4 w-4" />
                        {lendOrder.canSubmit
                          ? lendOrder.canBurnAllShares
                            ? `Withdraw 100% ${market.loanSymbol} (+ Interest)`
                            : `Withdraw ${formatTokenPrecise(
                                lendOrder.rawAmount,
                                market.loanDecimals,
                                market.loanSymbol === "USDC" ? 2 : 4
                              )} ${market.loanSymbol}`
                          : lendOrder.blockReason ?? `Withdraw ${market.loanSymbol}`}
                      </>
                    )}
                  </button>
                )}

                <div className="rounded-2xl border border-slate-200/80 bg-slate-50/70 p-3.5 text-[11px] leading-relaxed text-slate-600">
                  <strong className="text-slate-900">Direct Immutable Morpho Blue Supply:</strong>{" "}
                  Your {market.loanSymbol} goes straight into Morpho Blue (
                  <span className="font-mono text-[10px]">{shortAddr(MORPHO_BLUE_BASE)}</span>) at{" "}
                  <strong className="text-teal-700">0% zlp.fi fee</strong> — backed by{" "}
                  {market.collateralSymbol} collateral with a Chainlink-only 1%-haircut oracle &amp;{" "}
                  {market.preLiqTriggerPct}% Soft Pre-Liquidation Shield. Withdraw anytime liquidity
                  is unborrowed.
                </div>
              </div>
            ) : (
              /* ==================== BORROW / LOOP / SHARE-PLEDGE PANEL ==================== */
              <>
                {/* Post-Borrow Instant Cash-Out CTA Banner */}
                {recentBorrowBanner && (
                  <div className="space-y-2.5 rounded-2xl border border-teal-300 bg-teal-50/75 p-3.5 text-xs">
                    <div className="flex items-start justify-between gap-2">
                      <div className="flex items-start gap-2">
                        <CheckCircle2 className="mt-0.5 h-4 w-4 shrink-0 text-teal-700" />
                        <div>
                          <div className="font-extrabold text-teal-900">
                            Borrowed{" "}
                            {recentBorrowBanner.symbol === "USDC"
                              ? `$${recentBorrowBanner.amount} USDC`
                              : `${recentBorrowBanner.amount} WETH`}{" "}
                            is now in your wallet
                          </div>
                          <p className="mt-0.5 text-[11px] leading-relaxed text-slate-600">
                            {recentBorrowBanner.symbol === "WETH"
                              ? "Unwrap WETH → native Base ETH in 1 click and cash out straight to your bank, or transfer to a card/exchange."
                              : "Cash out straight to your bank via Coinbase Offramp, or send directly to Coinbase Card / MetaMask Card / Gnosis Pay."}
                          </p>
                        </div>
                      </div>
                      <button
                        type="button"
                        onClick={() => setRecentBorrowBanner(null)}
                        aria-label="Dismiss borrow banner"
                        className="rounded-lg p-1 text-slate-500 hover:bg-slate-200/60 hover:text-slate-800"
                      >
                        <X className="h-3.5 w-3.5" />
                      </button>
                    </div>
                    <div className="flex flex-wrap gap-2">
                      {!isPermawebOrigin && (
                        <button
                          type="button"
                          onClick={() =>
                            openFiatModal({
                              tab: "cashout",
                              asset: recentBorrowBanner.symbol === "WETH" ? "ETH" : "USDC",
                              amount: recentBorrowBanner.amount,
                              preferWethUnwrap: recentBorrowBanner.symbol === "WETH"
                            })
                          }
                          className="inline-flex flex-1 items-center justify-center gap-1.5 rounded-xl bg-teal-600 px-3 py-2 text-xs font-extrabold text-white shadow-sm hover:bg-teal-700"
                        >
                          <Building2 className="h-3.5 w-3.5" />
                          {recentBorrowBanner.symbol === "WETH"
                            ? "Unwrap & Cash Out to Bank →"
                            : "Cash Out to Bank →"}
                        </button>
                      )}
                      <button
                        type="button"
                        onClick={() =>
                          openFiatModal({
                            tab: "card",
                            asset: recentBorrowBanner.symbol === "WETH" ? "ETH" : "USDC",
                            amount: recentBorrowBanner.amount,
                            preferWethUnwrap: recentBorrowBanner.symbol === "WETH"
                          })
                        }
                        className="inline-flex items-center justify-center gap-1.5 rounded-xl border border-slate-300 bg-white px-3 py-2 text-xs font-bold text-slate-800 hover:border-cobalt-400"
                      >
                        <CreditCard className="h-3.5 w-3.5" />
                        Send to Card
                      </button>
                    </div>
                  </div>
                )}

                {/* Unified Funding / Payout Rail Switcher: Crypto (Wallet) vs USD (Bank / Card) */}
                {isControllerLive && !isPermawebOrigin && (
                  <div className="grid grid-cols-2 gap-1.5">
                    <button
                      type="button"
                      onClick={() => setRailMode("crypto")}
                      className={`inline-flex items-center justify-center gap-1.5 rounded-xl border px-2.5 py-1.5 text-[11px] font-bold transition ${
                        railMode === "crypto"
                          ? "border-[#0052FF] bg-cobalt-50/70 text-cobalt-800"
                          : "border-slate-200 bg-white text-slate-600 hover:border-slate-300"
                      }`}
                    >
                      <Wallet className="h-3.5 w-3.5" />
                      Crypto (Wallet)
                    </button>
                    <button
                      type="button"
                      onClick={() => {
                        setRailMode("usd");
                        setCollateralSource("loan-token");
                        if (market.loanSymbol === "USDC" && (!depositInput || depositInput === "50000")) {
                          setDepositInput("1000");
                        }
                      }}
                      className={`inline-flex items-center justify-center gap-1.5 rounded-xl border px-2.5 py-1.5 text-[11px] font-bold transition ${
                        railMode === "usd"
                          ? "border-teal-500 bg-teal-50/75 text-teal-800"
                          : "border-slate-200 bg-white text-slate-600 hover:border-teal-300"
                      }`}
                    >
                      <Building2 className="h-3.5 w-3.5" />
                      USD (Bank / Card)
                    </button>
                  </div>
                )}

                {/* Guided Non-Custodial USD Self-Repaying Loan Journey */}
                {isControllerLive && railMode === "usd" && !isPermawebOrigin && (
                  <div className="space-y-1.5 rounded-2xl border border-teal-200 bg-teal-50/55 p-3 text-[11px]">
                    <div className="flex items-center justify-between font-extrabold text-teal-900">
                      <span>3-Step Non-Custodial USD Loan</span>
                      {smartWalletCaps?.gaslessActive ? (
                        <span className="rounded-md bg-teal-100 px-1.5 py-0.5 text-[9px] font-extrabold text-teal-800">
                          Gasless 1-Tap
                        </span>
                      ) : canUseSmartBatch ? (
                        <span className="rounded-md bg-cobalt-100 px-1.5 py-0.5 text-[9px] font-extrabold text-cobalt-800">
                          1-Tap Batched
                        </span>
                      ) : null}
                    </div>
                    <div className="space-y-1 text-slate-600">
                      <div className="flex items-center justify-between">
                        <span>
                          1. Fund{" "}
                          <strong className="text-slate-900">
                            {formatLoanVal(simulation.deposit, market.loanSymbol)}
                          </strong>{" "}
                          via Bank / Apple Pay
                        </span>
                        {isConnected && onChainOrder.depRaw > 0n && onChainOrder.hasEnoughBalance ? (
                          <span className="font-bold text-teal-700">Ready</span>
                        ) : (
                          <span className="font-mono text-[10px] text-slate-500">
                            {isConnected ? "Needs funds" : "Passkey sign in"}
                          </span>
                        )}
                      </div>
                      <div>
                        2. 1-Tap Deposit &amp; Borrow{" "}
                        <strong className="text-[#0052FF]">
                          {formatLoanVal(simulation.startDebt, market.loanSymbol)}
                        </strong>{" "}
                        to your wallet
                      </div>
                      <div>
                        3. Cash Out{" "}
                        <strong className="text-teal-700">
                          {formatLoanVal(simulation.startDebt, market.loanSymbol)}
                        </strong>{" "}
                        straight to your bank — yield repays debt automatically!
                      </div>
                    </div>
                  </div>
                )}

                {/* Collateral Source Toggle (Fresh USDC/WETH vs Existing Wallet zlpUSDC/zlpETHBTC Shares) */}
                {isControllerLive && strategyMode !== "loop-1-5x" && (
                  <div className="space-y-1.5">
                    <div className="text-[10px] font-extrabold uppercase tracking-wider text-slate-500">
                      Collateral Source
                    </div>
                    <div className="grid grid-cols-2 gap-2">
                      <button
                        type="button"
                        onClick={() => setCollateralSource("loan-token")}
                        className={`rounded-xl border px-3 py-2 text-left transition ${
                          effectiveCollateralSource === "loan-token"
                            ? "border-[#0052FF] bg-cobalt-50/60"
                            : "border-slate-200 bg-slate-50/70 hover:border-cobalt-300"
                        }`}
                      >
                        <div className="text-[11px] font-extrabold text-slate-950">
                          Fresh {market.loanSymbol}
                        </div>
                        <div className="mt-0.5 font-mono text-[10px] text-slate-500">
                          {isConnected
                            ? `Bal: ${formatTokenPrecise(
                                userLendState.walletLoanBalance,
                                market.loanDecimals,
                                market.loanSymbol === "USDC" ? 2 : 4
                              )}`
                            : `Zaps → ${market.collateralSymbol}`}
                        </div>
                      </button>
                      <button
                        type="button"
                        onClick={() => {
                          setCollateralSource("shares");
                          if (!sharesInput && userLendState.walletShareBalance > 0n) {
                            setUseMaxShares(true);
                            setSharesInput(
                              trimUnitsForInput(userLendState.walletShareBalance, 18, 4)
                            );
                          }
                        }}
                        className={`rounded-xl border px-3 py-2 text-left transition ${
                          effectiveCollateralSource === "shares"
                            ? "border-teal-500 bg-teal-50/60"
                            : "border-slate-200 bg-slate-50/70 hover:border-teal-300"
                        }`}
                      >
                        <div className="flex items-center justify-between gap-1 text-[11px] font-extrabold text-slate-950">
                          <span>Wallet {market.collateralSymbol}</span>
                          {userLendState.walletShareBalance > 0n && (
                            <span className="rounded bg-teal-100 px-1 py-0.5 font-mono text-[9px] font-bold text-teal-800">
                              Held
                            </span>
                          )}
                        </div>
                        <div className="mt-0.5 font-mono text-[10px] text-slate-500">
                          {isConnected
                            ? `Bal: ${formatTokenPrecise(userLendState.walletShareBalance, 18, 2)}`
                            : "Pledge existing shares"}
                        </div>
                      </button>
                    </div>
                  </div>
                )}

                {/* Order Summary Card */}
                <div className="space-y-2.5 rounded-2xl border border-slate-200/90 bg-slate-50/75 p-4 text-xs">
                  <div className="flex items-center justify-between">
                    <span className="text-slate-500">Collateral Market</span>
                    <span className="font-bold text-slate-950">{market.collateralSymbol}</span>
                  </div>
                  {isControllerLive && activeMarketState && (
                    <div className="flex items-center justify-between">
                      <span className="text-slate-500">Available Morpho Liquidity</span>
                      <span
                        className={`font-mono font-extrabold ${
                          onChainOrder.hasEnoughLiquidity ? "text-teal-700" : "text-amber-700"
                        }`}
                      >
                        {formatLoanVal(
                          Number(formatUnits(activeMarketState.available, market.loanDecimals)),
                          market.loanSymbol
                        )}
                      </span>
                    </div>
                  )}
                  <div className="flex items-center justify-between">
                    <span className="text-slate-500">
                      {effectiveCollateralSource === "shares" ? "You Pledge" : "You Supply"}
                    </span>
                    <span className="font-mono font-extrabold text-slate-950">
                      {effectiveCollateralSource === "shares"
                        ? `${formatTokenPrecise(onChainOrder.depRaw, 18, 3)} ${market.collateralSymbol}`
                        : formatLoanVal(
                            Number(formatUnits(onChainOrder.depRaw, market.loanDecimals)),
                            market.loanSymbol
                          )}
                    </span>
                  </div>
                  <div className="flex items-center justify-between">
                    <span className="text-slate-500">
                      {strategyMode === "loop-1-5x"
                        ? "0%-Fee Flash Loop Borrow"
                        : "You Borrow (To Your Wallet)"}
                    </span>
                    <span className="font-mono font-extrabold text-[#0052FF]">
                      {formatLoanVal(
                        Number(formatUnits(onChainOrder.borRaw, market.loanDecimals)),
                        market.loanSymbol
                      )}
                    </span>
                  </div>
                  <div className="flex items-center justify-between">
                    <span className="text-slate-500">
                      {effectiveCollateralSource === "shares"
                        ? "Oracle Haircut Value (1% Guard)"
                        : "Total Yield-Earning Collateral"}
                    </span>
                    <span className="font-mono font-extrabold text-teal-700">
                      {effectiveCollateralSource === "shares" && onChainOrder.newColHaircutRaw > 0n
                        ? formatLoanVal(
                            Number(formatUnits(onChainOrder.newColHaircutRaw, market.loanDecimals)),
                            market.loanSymbol
                          )
                        : formatLoanVal(simulation.startCollateral, market.loanSymbol)}
                    </span>
                  </div>
                  {isControllerLive && onChainOrder.depRaw > 0n && (
                    <div className="flex items-center justify-between">
                      <span className="text-slate-500">Projected On-Chain LTV</span>
                      <span
                        className={`font-mono font-extrabold ${
                          onChainOrder.ltvWithinLimit ? "text-teal-700" : "text-rose-600"
                        }`}
                      >
                        {(Number(onChainOrder.projectedLtvBps) / 100).toFixed(1)}%{" "}
                        <span className="font-normal text-slate-400">
                          (max {market.preLiqTriggerPct - 1}%)
                        </span>
                      </span>
                    </div>
                  )}
                  <div className="my-1 border-t border-slate-200/80" />
                  <div className="flex items-center justify-between">
                    <span className="text-slate-500">Auto-Repay Engine</span>
                    <span className="font-bold text-slate-900">
                      {strategyMode === "principal-protected"
                        ? "Principal-Protected (Profit Only)"
                        : "Turbo Yield-Sweep (2.5%/wk, Net>0)"}
                    </span>
                  </div>
                  <div className="flex items-center justify-between">
                    <span className="text-slate-500">Soft Pre-Liquidation Shield</span>
                    <span className="font-mono font-bold text-amber-700">
                      {market.preLiqTriggerPct}% → {market.preLiqTargetPct}% LTV
                    </span>
                  </div>
                  <div className="flex items-center justify-between">
                    <span className="text-slate-500">Oracle Guard</span>
                    <span className="font-bold text-slate-900">Chainlink-Only (1% Haircut)</span>
                  </div>
                  <div className="flex items-center justify-between">
                    <span className="text-slate-500">zlp.fi Fee / Flash Fee</span>
                    <span className="font-mono font-extrabold text-teal-700">0.00% / 0.00%</span>
                  </div>
                </div>

                {/* Missing Liquidity Helper Banner */}
                {isControllerLive &&
                  activeMarketState &&
                  !onChainOrder.hasEnoughLiquidity &&
                  onChainOrder.borRaw > 0n && (
                    <div className="flex flex-col gap-2 rounded-2xl border border-amber-200 bg-amber-50/75 p-3.5 text-xs text-amber-900">
                      <div className="flex items-start gap-2">
                        <ShieldAlert className="mt-0.5 h-4 w-4 shrink-0 text-amber-600" />
                        <span>
                          This Morpho market currently has{" "}
                          <strong className="font-mono">
                            {formatLoanVal(
                              Number(formatUnits(activeMarketState.available, market.loanDecimals)),
                              market.loanSymbol
                            )}
                          </strong>{" "}
                          available — seed lend-side {market.loanSymbol} first so borrowers can draw
                          liquidity.
                        </span>
                      </div>
                      <button
                        type="button"
                        onClick={() => {
                          setActionTab("lend");
                          setLendSubMode("supply");
                        }}
                        className="inline-flex w-full items-center justify-center gap-1.5 rounded-xl bg-teal-600 px-3 py-2 text-xs font-extrabold text-white shadow-sm hover:bg-teal-700"
                      >
                        <Coins className="h-3.5 w-3.5" />
                        Switch to Lend &amp; Earn to Supply {market.loanSymbol} →
                      </button>
                    </div>
                  )}

                {/* [LOW-4] Cash-Shelter Warning on 1.5x Yield Loop */}
                {isControllerLive &&
                  strategyMode === "loop-1-5x" &&
                  activeLiveNetApr !== null &&
                  activeLiveNetApr <= 0 && (
                    <div className="flex items-start gap-2 rounded-2xl border border-amber-200 bg-amber-50/75 p-3 text-[11px] leading-relaxed text-amber-900">
                      <ShieldAlert className="mt-0.5 h-3.5 w-3.5 shrink-0 text-amber-600" />
                      <span>
                        <strong>Idle Shelter Active ({activeLiveNetApr.toFixed(1)}% instant APR):</strong>{" "}
                        A 1.5× Loop has slight negative borrow carry until the vault rotates back
                        into calm LP.
                      </span>
                    </div>
                  )}

                {/* Live On-Chain Position Status (when controller deployed & user has debt/collateral) */}
                {isControllerLive &&
                  positionView &&
                  (positionView.collateralShares > 0n || positionView.debtShares > 0n) && (
                    <div className="space-y-3 rounded-2xl border border-cobalt-200 bg-cobalt-50/50 p-4">
                      <div className="flex items-center justify-between gap-2">
                        <span className="text-xs font-extrabold text-cobalt-900">
                          Your Live Morpho Position
                        </span>
                        <span
                          className={`rounded-full px-2 py-0.5 font-mono text-[10px] font-bold ${
                            positionView.debtShares === 0n
                              ? "bg-teal-100 text-teal-800"
                              : positionView.config.mode === 0
                              ? "bg-amber-100 text-amber-800"
                              : "bg-teal-100 text-teal-800"
                          }`}
                        >
                          {positionView.debtShares === 0n
                            ? "$0 Debt · Ready to Reclaim"
                            : positionView.config.mode === 0
                            ? "Automation Paused"
                            : positionView.config.mode === 1
                            ? "Principal-Protected"
                            : "Turbo Sweep Active"}
                        </span>
                      </div>

                      <div className="grid grid-cols-2 gap-2 text-xs">
                        <div className="rounded-xl bg-white p-2.5">
                          <div className="text-[10px] text-slate-500">Collateral Value</div>
                          <div className="font-mono font-extrabold text-slate-950">
                            {formatUsd(positionView.collateralUsdX18, true)}
                          </div>
                          <div className="font-mono text-[10px] text-slate-500">
                            {formatTokenPrecise(positionView.collateralShares, 18, 2)}{" "}
                            {market.collateralSymbol}
                          </div>
                        </div>
                        <div className="rounded-xl bg-white p-2.5">
                          <div className="text-[10px] text-slate-500">Remaining Debt</div>
                          <div className="font-mono font-extrabold text-[#0052FF]">
                            {Number(
                              formatUnits(positionView.debtAssets, market.loanDecimals)
                            ).toLocaleString(undefined, { maximumFractionDigits: 4 })}{" "}
                            {market.loanSymbol}
                          </div>
                          <div className="font-mono text-[10px] text-slate-500">
                            Rate: {(Number(positionView.borrowAprBps) / 100).toFixed(2)}% APR
                          </div>
                        </div>
                        <div className="rounded-xl bg-white p-2.5">
                          <div className="text-[10px] text-slate-500">Live LTV / LLTV</div>
                          <div className="font-mono font-extrabold text-slate-950">
                            {(Number(positionView.ltvBps) / 100).toFixed(1)}% /{" "}
                            {(Number(positionView.lltvBps) / 100).toFixed(0)}%
                          </div>
                          {positionView.config.principalFloorLoanAssets > 0n && (
                            <div className="font-mono text-[10px] text-slate-500">
                              Floor:{" "}
                              {formatLoanVal(
                                Number(
                                  formatUnits(
                                    positionView.config.principalFloorLoanAssets,
                                    market.loanDecimals
                                  )
                                ),
                                market.loanSymbol
                              )}
                            </div>
                          )}
                        </div>
                        <div className="rounded-xl bg-white p-2.5">
                          <div className="text-[10px] text-slate-500">Auto-Repaid To Date</div>
                          <div className="font-mono font-extrabold text-teal-700">
                            {Number(
                              formatUnits(
                                positionView.config.cumulativeDebtRepaid,
                                market.loanDecimals
                              )
                            ).toLocaleString(undefined, { maximumFractionDigits: 2 })}{" "}
                            {market.loanSymbol}
                          </div>
                          <div className="font-mono text-[10px] text-slate-500">
                            HF:{" "}
                            {positionView.debtShares === 0n
                              ? "∞"
                              : `${(Number(positionView.healthFactorX18) / 1e18).toFixed(2)}×`}
                          </div>
                        </div>
                      </div>

                      {/* [M-04] 70-Block Aerodrome Gauge Lockup Warning before Flash-Close */}
                      {activeCoreLocked && positionView.debtShares > 0n && (
                        <div className="flex items-start gap-2 rounded-xl border border-amber-200 bg-amber-50/75 p-2.5 text-[10px] leading-relaxed text-amber-900">
                          <ShieldAlert className="mt-0.5 h-3.5 w-3.5 shrink-0 text-amber-600" />
                          <span>
                            <strong>70-Block Gauge Lockup Active (~2 min):</strong> Wait ~2 minutes
                            before Flash-Closing so you avoid Aerodrome&apos;s early-exit fee.
                          </span>
                        </div>
                      )}

                      {/* [C-01] Prominent 1-Click Reclaim Collateral CTA once loan hits $0 debt! */}
                      {isConnected ? (
                        <>
                          {positionView.debtShares === 0n && positionView.collateralShares > 0n && (
                            <div className="space-y-2">
                              {!isPermawebOrigin && (
                                <button
                                  type="button"
                                  disabled={Boolean(busyAction)}
                                  onClick={() => void handleReclaimAndCashOutToBank()}
                                  className="flex w-full items-center justify-center gap-1.5 rounded-xl bg-teal-600 px-3 py-2.5 text-xs font-extrabold text-white shadow-sm hover:bg-teal-700 disabled:opacity-50"
                                >
                                  <Building2 className="h-3.5 w-3.5" />
                                  Withdraw 100% ({formatUsd(positionView.collateralUsdX18, true)}) → Bank (USD)
                                </button>
                              )}
                              <button
                                type="button"
                                disabled={Boolean(busyAction)}
                                onClick={() =>
                                  handleWithdrawCollateralMorpho(positionView.collateralShares)
                                }
                                className={`flex w-full items-center justify-center gap-1.5 rounded-xl px-3 py-2 text-xs font-extrabold transition disabled:opacity-50 ${
                                  !isPermawebOrigin
                                    ? "border border-teal-300 bg-white text-teal-800 hover:bg-teal-50"
                                    : "bg-teal-600 py-2.5 text-white shadow-sm hover:bg-teal-700"
                                }`}
                              >
                                <ArrowUpFromLine className="h-3.5 w-3.5" />
                                Reclaim 100% Collateral (
                                {formatTokenPrecise(positionView.collateralShares, 18, 2)}{" "}
                                {market.collateralSymbol} to Wallet)
                              </button>
                            </div>
                          )}

                          {positionView.debtShares > 0n && (
                            <div className="flex flex-wrap gap-2">
                              <button
                                type="button"
                                disabled={Boolean(busyAction) || !positionView.canRepayNow}
                                onClick={handleTriggerYieldRepay}
                                className="flex-1 rounded-xl bg-teal-600 px-3 py-2 text-xs font-bold text-white shadow-sm hover:bg-teal-700 disabled:opacity-50"
                              >
                                {positionView.canRepayNow
                                  ? "Sweep Yield Now"
                                  : activeCoreLocked
                                  ? "Lockup (~2m)"
                                  : "Yield Accruing"}
                              </button>
                              <button
                                type="button"
                                disabled={
                                  Boolean(busyAction) ||
                                  positionView.debtShares === 0n ||
                                  !positionView.isAuthorized
                                }
                                onClick={handleFlashClose}
                                className="flex-1 rounded-xl border border-slate-300 bg-white px-3 py-2 text-xs font-bold text-slate-900 hover:border-cobalt-400 disabled:opacity-50"
                              >
                                1-Click Flash-Close
                              </button>
                            </div>
                          )}

                          {/* [C-01] Direct Manual Sovereignty Controls (works even if Controller Auth is Revoked!) */}
                          <div className="flex flex-wrap gap-2 border-t border-slate-200/70 pt-2.5">
                            {positionView.debtShares > 0n && (
                              <button
                                type="button"
                                onClick={() => {
                                  setManualMode((prev) => (prev === "repay" ? "none" : "repay"));
                                  setManualInput("");
                                  setUseMaxManual(false);
                                }}
                                className={`inline-flex flex-1 items-center justify-center gap-1 rounded-xl border px-2.5 py-1.5 text-[11px] font-bold transition ${
                                  manualMode === "repay"
                                    ? "border-[#0052FF] bg-[#0052FF] text-white"
                                    : "border-slate-300 bg-white text-slate-700 hover:border-cobalt-400"
                                }`}
                              >
                                <ArrowDownToLine className="h-3.5 w-3.5" />
                                Manual Repay
                              </button>
                            )}
                            {positionView.collateralShares > 0n && (
                              <button
                                type="button"
                                onClick={() => {
                                  setManualMode((prev) =>
                                    prev === "reclaim" ? "none" : "reclaim"
                                  );
                                  setManualInput("");
                                  setUseMaxManual(false);
                                }}
                                className={`inline-flex flex-1 items-center justify-center gap-1 rounded-xl border px-2.5 py-1.5 text-[11px] font-bold transition ${
                                  manualMode === "reclaim"
                                    ? "border-teal-600 bg-teal-600 text-white"
                                    : "border-slate-300 bg-white text-slate-700 hover:border-teal-400"
                                }`}
                              >
                                <ArrowUpFromLine className="h-3.5 w-3.5" />
                                Withdraw Collateral
                              </button>
                            )}
                          </div>

                          {/* Expandable Manual Repay / Collateral Reclaim Drawer */}
                          {manualMode !== "none" && (
                            <div className="space-y-2 rounded-xl border border-slate-200 bg-white p-3 text-xs">
                              <div className="flex items-center justify-between gap-2 text-[11px] font-bold text-slate-700">
                                <span>
                                  {manualMode === "repay"
                                    ? `Repay ${market.loanSymbol} Directly`
                                    : `Withdraw ${market.collateralSymbol}`}
                                </span>
                                <div className="flex gap-1">
                                  {([25, 50, 75, 100] as const).map((pct) => {
                                    const base =
                                      manualMode === "repay"
                                        ? positionView.debtAssets < userLendState.walletLoanBalance
                                          ? positionView.debtAssets
                                          : userLendState.walletLoanBalance
                                        : manualOrder.maxWithdrawableCol;
                                    const dec = manualMode === "repay" ? market.loanDecimals : 18;
                                    return (
                                      <button
                                        key={pct}
                                        type="button"
                                        disabled={base === 0n}
                                        onClick={() => {
                                          if (pct === 100) {
                                            setUseMaxManual(true);
                                            setManualInput(
                                              trimUnitsForInput(
                                                base,
                                                dec,
                                                manualMode === "repay" &&
                                                  market.loanSymbol === "USDC"
                                                  ? 2
                                                  : 4
                                              )
                                            );
                                          } else {
                                            setUseMaxManual(false);
                                            const amt = (base * BigInt(pct)) / 100n;
                                            setManualInput(
                                              trimUnitsForInput(
                                                amt,
                                                dec,
                                                manualMode === "repay" &&
                                                  market.loanSymbol === "USDC"
                                                  ? 2
                                                  : 4
                                              )
                                            );
                                          }
                                        }}
                                        className="rounded-md bg-slate-100 px-1.5 py-0.5 font-mono text-[10px] font-bold text-slate-600 hover:bg-cobalt-50 hover:text-cobalt-700 disabled:opacity-40"
                                      >
                                        {pct === 100 ? "MAX" : `${pct}%`}
                                      </button>
                                    );
                                  })}
                                </div>
                              </div>
                              <div className="flex items-center rounded-lg border border-slate-300 bg-slate-50 px-2.5 py-1.5">
                                <input
                                  type="number"
                                  min={0}
                                  step="any"
                                  placeholder="0.00"
                                  value={manualInput}
                                  onChange={(e) => {
                                    setUseMaxManual(false);
                                    setManualInput(e.target.value);
                                  }}
                                  className="w-full bg-transparent font-mono text-sm font-extrabold text-slate-950 outline-none"
                                />
                                <span className="ml-2 text-[11px] font-bold text-slate-500">
                                  {manualMode === "repay"
                                    ? market.loanSymbol
                                    : market.collateralSymbol}
                                </span>
                              </div>
                              <div className="flex items-center justify-between font-mono text-[10px] text-slate-500">
                                <span>
                                  {manualMode === "repay"
                                    ? `Wallet: ${formatTokenPrecise(
                                        userLendState.walletLoanBalance,
                                        market.loanDecimals,
                                        market.loanSymbol === "USDC" ? 2 : 4
                                      )} ${market.loanSymbol}`
                                    : `Safe Max: ${formatTokenPrecise(
                                        manualOrder.maxWithdrawableCol,
                                        18,
                                        3
                                      )} ${market.collateralSymbol}`}
                                </span>
                                {manualMode === "repay" && manualOrder.canFullRepayShares && (
                                  <span className="text-teal-700">Exact 100% Payoff (0 Dust)</span>
                                )}
                              </div>
                              <button
                                type="button"
                                disabled={Boolean(busyAction) || !manualOrder.canSubmit}
                                onClick={() =>
                                  manualMode === "repay"
                                    ? handleManualRepayMorpho()
                                    : handleWithdrawCollateralMorpho()
                                }
                                className={`w-full rounded-xl px-3 py-2 text-xs font-extrabold text-white transition disabled:cursor-not-allowed disabled:opacity-50 ${
                                  manualMode === "repay"
                                    ? "bg-[#0052FF] hover:bg-[#003ECC]"
                                    : "bg-teal-600 hover:bg-teal-700"
                                }`}
                              >
                                {!manualOrder.canSubmit
                                  ? manualOrder.blockReason ?? "Enter Amount"
                                  : manualMode === "repay"
                                  ? manualOrder.canFullRepayShares
                                    ? `Repay 100% ${market.loanSymbol} Debt`
                                    : `Repay ${formatTokenPrecise(
                                        manualOrder.rawAmount,
                                        market.loanDecimals,
                                        market.loanSymbol === "USDC" ? 2 : 4
                                      )} ${market.loanSymbol}`
                                  : `Withdraw ${formatTokenPrecise(
                                      manualOrder.rawAmount,
                                      18,
                                      3
                                    )} ${market.collateralSymbol}`}
                              </button>
                            </div>
                          )}

                          {/* Sovereignty Controls: Unconditional Pause/Disarm + Re-Enable + Revoke Auth */}
                          <div className="flex flex-wrap gap-2 border-t border-slate-200/70 pt-2.5">
                            {positionView.config.mode !== 0 ||
                            positionView.config.preLiqTriggerLtvBps !== 0 ? (
                              <button
                                type="button"
                                disabled={Boolean(busyAction)}
                                onClick={handleDisarmAutomation}
                                className="inline-flex flex-1 items-center justify-center gap-1 rounded-xl border border-amber-300 bg-amber-50 px-2.5 py-1.5 text-[11px] font-bold text-amber-800 hover:bg-amber-100 disabled:opacity-50"
                              >
                                <PauseCircle className="h-3.5 w-3.5" />
                                Pause / Disarm Auto
                              </button>
                            ) : (
                              <button
                                type="button"
                                disabled={Boolean(busyAction)}
                                onClick={handleEnableAutomation}
                                title="Applies the strategy mode selected in the simulator and re-anchors Principal Floor to current collateral"
                                className="inline-flex flex-1 items-center justify-center gap-1 rounded-xl border border-teal-300 bg-teal-50 px-2.5 py-1.5 text-[11px] font-bold text-teal-800 hover:bg-teal-100 disabled:opacity-50"
                              >
                                <PlayCircle className="h-3.5 w-3.5" />
                                Re-Enable ({strategyMode === "principal-protected" ? "PP" : "Turbo"}
                                )
                              </button>
                            )}
                            {positionView.isAuthorized && (
                              <button
                                type="button"
                                disabled={Boolean(busyAction)}
                                onClick={handleRevokeMorpho}
                                className="inline-flex items-center justify-center gap-1 rounded-xl border border-slate-300 bg-white px-2.5 py-1.5 text-[11px] font-bold text-slate-600 hover:border-rose-400 hover:text-rose-600 disabled:opacity-50"
                              >
                                <ShieldOff className="h-3.5 w-3.5" />
                                Revoke Auth
                              </button>
                            )}
                          </div>
                        </>
                      ) : (
                        <div className="rounded-xl bg-white p-2.5 text-center text-[11px] font-semibold text-slate-500">
                          Read-only watch view — connect wallet to manage or reclaim collateral.
                        </div>
                      )}
                    </div>
                  )}

                {/* Action Buttons */}
                {isControllerLive ? (
                  !isConnected ? (
                    <div className="space-y-2">
                      {onQuickPasskeyConnect && (
                        <button
                          type="button"
                          onClick={onQuickPasskeyConnect}
                          className="flex w-full items-center justify-center gap-2 rounded-2xl bg-[#0052FF] px-5 py-3.5 text-sm font-extrabold text-white shadow-md shadow-cobalt-600/20 hover:bg-[#003ECC]"
                        >
                          <Fingerprint className="h-4 w-4" />
                          Sign In with Face ID / Passkey (No Wallet Needed)
                        </button>
                      )}
                      <button
                        type="button"
                        onClick={onOpenConnectMenu}
                        className={`flex w-full items-center justify-center gap-2 rounded-2xl px-5 font-extrabold transition ${
                          onQuickPasskeyConnect
                            ? "border border-slate-200 bg-slate-50 py-2.5 text-xs text-slate-700 hover:border-cobalt-300 hover:text-cobalt-700"
                            : "bg-[#0052FF] py-3.5 text-sm text-white shadow-md shadow-cobalt-600/20 hover:bg-[#003ECC]"
                        }`}
                      >
                        <Wallet className="h-4 w-4" />
                        Connect Existing Crypto Wallet
                      </button>
                    </div>
                  ) : railMode === "usd" &&
                    !isPermawebOrigin &&
                    effectiveCollateralSource === "loan-token" &&
                    !onChainOrder.hasEnoughBalance &&
                    onChainOrder.depRaw > 0n ? (
                    <button
                      type="button"
                      onClick={() =>
                        openFiatModal({
                          tab: "fund",
                          asset: market.loanSymbol === "WETH" ? "ETH" : "USDC",
                          usdAmount:
                            market.loanSymbol === "USDC" ? depositInput || "1000" : "1000"
                        })
                      }
                      className="flex w-full items-center justify-center gap-2 rounded-2xl bg-[#0052FF] px-5 py-3.5 text-sm font-extrabold text-white shadow-md shadow-cobalt-600/20 hover:bg-[#003ECC]"
                    >
                      <Building2 className="h-4 w-4" />
                      Step 1: Add{" "}
                      {market.loanSymbol === "USDC"
                        ? `$${Number(depositInput || 1000).toLocaleString()} USD`
                        : "Base ETH (USD)"}{" "}
                      via Bank / Apple Pay →
                    </button>
                  ) : !canUseSmartBatch && isAuthorizedOnMorpho !== true ? (
                    <button
                      type="button"
                      disabled={Boolean(busyAction) || isAuthorizedOnMorpho === null}
                      onClick={handleAuthorizeMorpho}
                      className="flex w-full items-center justify-center gap-2 rounded-2xl bg-[#0052FF] px-5 py-3.5 text-sm font-extrabold text-white shadow-md shadow-cobalt-600/20 hover:bg-[#003ECC] disabled:opacity-60"
                    >
                      <Unlock className="h-4 w-4" />
                      {isAuthorizedOnMorpho === null
                        ? "Checking Morpho Authorization…"
                        : "Step 1: Authorize Controller on Morpho Blue"}
                    </button>
                  ) : (
                    <button
                      type="button"
                      disabled={Boolean(busyAction) || !onChainOrder.canSubmit}
                      onClick={handleOpenLoanOnChain}
                      className="flex w-full items-center justify-center gap-2 rounded-2xl bg-[#0052FF] px-5 py-3.5 text-sm font-extrabold text-white shadow-md shadow-cobalt-600/20 hover:bg-[#003ECC] disabled:cursor-not-allowed disabled:opacity-50"
                    >
                      <Zap className="h-4 w-4" />
                      {!onChainOrder.canSubmit
                        ? onChainOrder.blockReason ?? "Enter Valid Amount"
                        : strategyMode === "loop-1-5x"
                        ? `${canUseSmartBatch ? "1-Tap " : ""}Open 1.5× Loop (${formatLoanVal(
                            Number(formatUnits(onChainOrder.depRaw, market.loanDecimals)),
                            market.loanSymbol
                          )})`
                        : effectiveCollateralSource === "shares"
                        ? `${canUseSmartBatch ? "1-Tap " : ""}Pledge ${market.collateralSymbol} & Borrow ${formatLoanVal(
                            Number(formatUnits(onChainOrder.borRaw, market.loanDecimals)),
                            market.loanSymbol
                          )}`
                        : `${
                            smartWalletCaps?.gaslessActive
                              ? "Gasless 1-Tap "
                              : canUseSmartBatch
                              ? "1-Tap "
                              : ""
                          }Deposit & Borrow ${formatLoanVal(
                            Number(formatUnits(onChainOrder.borRaw, market.loanDecimals)),
                            market.loanSymbol
                          )}`}
                    </button>
                  )
                ) : (
                  <div className="space-y-3 rounded-2xl border border-cobalt-200/90 bg-gradient-to-br from-cobalt-50/70 via-white to-teal-50/50 p-4">
                    <div className="flex items-start gap-2.5">
                      <CheckCircle2 className="mt-0.5 h-4 w-4 shrink-0 text-[#0052FF]" />
                      <div className="text-xs leading-relaxed text-slate-700">
                        <strong className="text-slate-950">
                          Self-Repaying Loans Are Live on zlp.fi v4!
                        </strong>{" "}
                        You are currently viewing legacy{" "}
                        <code className="font-mono text-[11px] text-cobalt-700">
                          {settings.release}
                        </code>{" "}
                        contracts. Switch to{" "}
                        <code className="font-mono text-[11px] text-cobalt-700">zlp.fi v4</code> to
                        open Morpho Blue Self-Repaying Loans against{" "}
                        <strong className="text-slate-900">zlpUSDC</strong> and{" "}
                        <strong className="text-slate-900">zlpETHBTC</strong>.
                      </div>
                    </div>
                    <div className="flex flex-wrap gap-2">
                      <button
                        type="button"
                        onClick={onSwitchToV4 ?? onJumpToVaults}
                        className="inline-flex flex-1 items-center justify-center gap-1.5 rounded-xl bg-[#0052FF] px-4 py-2.5 text-xs font-extrabold text-white shadow-sm hover:bg-[#003ECC]"
                      >
                        <Sparkles className="h-3.5 w-3.5" />
                        {onSwitchToV4 ? "Switch to zlp.fi v4 →" : "Earn in Live Vaults →"}
                      </button>
                      <a
                        href={`https://basescan.org/address/${MORPHO_BLUE_BASE}`}
                        target="_blank"
                        rel="noopener noreferrer"
                        className="inline-flex items-center gap-1 rounded-xl border border-slate-200 bg-white px-3 py-2.5 font-mono text-[11px] font-bold text-slate-700 hover:border-cobalt-400"
                      >
                        Morpho Base <ExternalLink className="h-3 w-3" />
                      </a>
                    </div>
                  </div>
                )}

                {/* Quick Zero-Custody Fiat Rails Row (Fund USD / Cash Out to Bank / Card) */}
                {isControllerLive && (
                  <div className="grid grid-cols-2 gap-2 pt-0.5">
                    <button
                      type="button"
                      onClick={() =>
                        openFiatModal({
                          tab: isPermawebOrigin ? "card" : "fund"
                        })
                      }
                      className="inline-flex items-center justify-center gap-1.5 rounded-xl border border-slate-200 bg-slate-50 px-3 py-2 text-[11px] font-bold text-slate-700 transition hover:border-cobalt-300 hover:text-cobalt-700"
                    >
                      <Building2 className="h-3.5 w-3.5 text-[#0052FF]" />
                      {isPermawebOrigin
                        ? "Send to Card / CEX"
                        : `Fund ${market.loanSymbol === "WETH" ? "ETH" : "USDC"} (USD)`}
                    </button>
                    <button
                      type="button"
                      onClick={() =>
                        openFiatModal({
                          tab: isPermawebOrigin ? "card" : "cashout",
                          asset: market.loanSymbol === "WETH" ? "ETH" : "USDC",
                          preferWethUnwrap: market.loanSymbol === "WETH"
                        })
                      }
                      className="inline-flex items-center justify-center gap-1.5 rounded-xl border border-teal-200 bg-teal-50/50 px-3 py-2 text-[11px] font-bold text-teal-800 transition hover:bg-teal-100"
                    >
                      <ArrowUpFromLine className="h-3.5 w-3.5 text-teal-700" />
                      {isPermawebOrigin ? "On-Chain Transfer" : "Cash Out to Bank"}
                    </button>
                  </div>
                )}
              </>
            )}
          </div>

          {/* On-Chain Enforced Safety Rules Grid (eliminates vertical dead space & builds trust) */}
          <div className="space-y-2.5">
            <div className="text-[11px] font-extrabold uppercase tracking-wider text-slate-500">
              Immutable On-Chain Safety Protections
            </div>
            <div className="grid grid-cols-2 gap-2.5 text-[11px]">
              <div className="rounded-xl border border-slate-200/80 bg-slate-50/70 p-3">
                <div className="font-extrabold text-slate-900">Negative-Net Auto-Pause</div>
                <p className="mt-0.5 text-[10px] leading-relaxed text-slate-600">
                  Turbo Sweep pauses automatically whenever vault Net-of-LVR ≤ 0% in Idle Shelter mode.
                </p>
              </div>
              <div className="rounded-xl border border-slate-200/80 bg-slate-50/70 p-3">
                <div className="font-extrabold text-slate-900">70-Block Lockup Guard</div>
                <p className="mt-0.5 text-[10px] leading-relaxed text-slate-600">
                  Routine yield sweeps wait outside Aerodrome gauge lockups — zero early-exit penalties.
                </p>
              </div>
              <div className="rounded-xl border border-slate-200/80 bg-slate-50/70 p-3">
                <div className="font-extrabold text-slate-900">Zero Stranded Residuals</div>
                <p className="mt-0.5 text-[10px] leading-relaxed text-slate-600">
                  All zap dust (USDC, WETH &amp; cbBTC) sweeps straight back to your wallet atomically.
                </p>
              </div>
              <div className="rounded-xl border border-slate-200/80 bg-slate-50/70 p-3">
                <div className="font-extrabold text-slate-900">Sequencer-Free Disarm</div>
                <p className="mt-0.5 text-[10px] leading-relaxed text-slate-600">
                  Disable automation anytime with zero oracle dependency, even during L2 outages.
                </p>
              </div>
            </div>
          </div>

          {/* Sovereign Ownership Footer Note */}
          <div className="rounded-2xl border border-slate-200/80 bg-slate-50/80 p-3.5 text-[11px] leading-relaxed text-slate-600">
            <strong className="text-slate-900">100% Non-Custodial Sovereignty:</strong> Your{" "}
            <code className="font-mono text-slate-800">{market.collateralSymbol}</code> collateral
            sits directly inside your own Morpho Blue position — never pooled in a controller.
            Revoke automation in 1 click anytime, even during Base sequencer outages.
            {isControllerLive && (
              <span className="mt-1 block font-mono text-[10px] text-slate-400">
                Controller: {shortAddr(controllerAddress)}
              </span>
            )}
          </div>
        </div>
      </section>

      {/* GRAPHIC 1: VISUAL PAYOFF SPEED RACE — FREEVERT v3 vs ALCHEMIX v3 */}
      <section className="rounded-3xl border border-slate-200/90 bg-white p-6 shadow-card sm:p-7">
        <div className="flex flex-col justify-between gap-4 md:flex-row md:items-center">
          <div className="max-w-2xl">
            <div className="inline-flex items-center gap-1.5 rounded-full bg-cobalt-50 px-2.5 py-0.5 text-[11px] font-bold text-cobalt-700">
              <Award className="h-3.5 w-3.5" />
              Visual Comparison · 50% LTV Self-Repaying Loan Payoff Speed
            </div>
            <h2 className="mt-2 text-xl font-extrabold tracking-tight text-slate-950">
              Why zlp.fi Pays Off 20× – 30× Faster Than Alchemix v3
            </h2>
            <p className="mt-1 text-xs text-slate-600">
              Alchemix relies on low-yield single-sided vaults (2%–6% APY), so a 50% LTV loan takes
              a decade+. zlp.fi channels active Aerodrome CL yield (0% protocol fee) directly into
              automated Morpho debt reduction.
            </p>
          </div>
          <div className="rounded-2xl border border-teal-200 bg-teal-50/70 px-4 py-2.5 text-right">
            <div className="text-[10px] font-bold uppercase tracking-wider text-teal-800">
              Speed Advantage
            </div>
            <div className="font-mono text-xl font-extrabold text-teal-700">20× – 30× Faster</div>
          </div>
        </div>

        {/* Custom Horizontal Race Graphic */}
        <div className="mt-6 space-y-4">
          {[
            {
              name: "zlpUSDC (Turbo Yield-Sweep)",
              sub: "Real USDC · 363d Bear-Market Backtest · 0 Liquidations",
              timeLabel: "5.3 Months",
              barPct: 6.5,
              color: "from-[#0052FF] to-sky-500",
              textTone: "text-[#0052FF]",
              tag: "FASTEST"
            },
            {
              name: "zlpETHBTC (Turbo Yield-Sweep)",
              sub: "ETH+BTC LP Collateral · Borrow USDC or Like-Kind WETH",
              timeLabel: "9.2 Months",
              barPct: 11,
              color: "from-teal-600 to-teal-400",
              textTone: "text-teal-700",
              tag: "ETH+BTC"
            },
            {
              name: "zlpUSDC (Principal-Protected Mode)",
              sub: "Never touches principal · $147.2k ending wealth on $100k start",
              timeLabel: "10.5 Months",
              barPct: 13,
              color: "from-sky-600 to-cyan-400",
              textTone: "text-sky-700",
              tag: "100% PRINCIPAL INTACT"
            },
            {
              name: "Alchemix v3 — alUSD (Single-Sided Stable Yield ~4.5% APY)",
              sub: "0% interest, zero liquidation, synthetic alUSD · 10% yield fee",
              timeLabel: "11 – 15+ Years",
              barPct: 76,
              color: "from-slate-400 to-slate-300",
              textTone: "text-slate-600",
              tag: "132+ MONTHS"
            },
            {
              name: "Alchemix v3 — alETH (ETH Staking Yield ~2.0% APY)",
              sub: "0% interest, zero liquidation, synthetic alETH · 10% yield fee",
              timeLabel: "25+ Years",
              barPct: 100,
              color: "from-rose-400/80 to-rose-300/80",
              textTone: "text-rose-600",
              tag: "300+ MONTHS"
            }
          ].map((row) => (
            <div key={row.name} className="space-y-1.5">
              <div className="flex flex-wrap items-baseline justify-between gap-2">
                <div>
                  <span className="text-xs font-extrabold text-slate-900">{row.name}</span>
                  <span className="ml-2 hidden text-[11px] text-slate-500 sm:inline">
                    {row.sub}
                  </span>
                </div>
                <div className="flex items-center gap-2">
                  <span className="rounded-md bg-slate-100 px-1.5 py-0.5 font-mono text-[9px] font-bold text-slate-600">
                    {row.tag}
                  </span>
                  <span className={`font-mono text-xs font-extrabold ${row.textTone}`}>
                    {row.timeLabel}
                  </span>
                </div>
              </div>
              <div className="h-4 w-full overflow-hidden rounded-full bg-slate-100">
                <div
                  className={`h-full rounded-full bg-gradient-to-r ${row.color} transition-all duration-500`}
                  style={{ width: `${row.barPct}%` }}
                />
              </div>
            </div>
          ))}
        </div>
      </section>

      {/* GRAPHIC 2: 4-STEP VISUAL ARCHITECTURE FLOW DIAGRAM (SVG) */}
      <section className="rounded-3xl border border-slate-200/90 bg-white p-6 shadow-card sm:p-7">
        <div className="mb-5">
          <div className="inline-flex items-center gap-1.5 rounded-full bg-slate-100 px-2.5 py-0.5 text-[11px] font-bold text-slate-700">
            <Layers className="h-3.5 w-3.5 text-[#0052FF]" />
            Under the Hood · Zero Custodial Risk
          </div>
          <h2 className="mt-2 text-xl font-extrabold tracking-tight text-slate-950">
            How the 0%-Fee Atomic Flash-Repay Engine Works
          </h2>
        </div>

        <div className="grid gap-4 md:grid-cols-4">
          {[
            {
              step: "01",
              title: "Sovereign Collateral",
              desc: "Your zlpUSDC or zlpETHBTC shares sit directly in your own Morpho Blue position, continuously auto-compounding Aerodrome $AERO rewards at 0% fee.",
              accent: "border-cobalt-200 bg-cobalt-50/50",
              badge: "bg-[#0052FF] text-white"
            },
            {
              step: "02",
              title: "Flash-Loan-Proof Oracle",
              desc: "ZLP's immutable MetaOracle values LP & Idle Bunker reserves strictly at Chainlink prices (ZERO pool.slot0() use!), excludes 6h profit locks, and applies an immutable 1% haircut.",
              accent: "border-teal-200 bg-teal-50/50",
              badge: "bg-teal-600 text-white"
            },
            {
              step: "03",
              title: "0%-Fee Flash Repayment",
              desc: "Controller borrows exact USDC/WETH from Morpho at 0% fee → repays your debt → trims ONLY earned yield shares → closes flash loan → sends any surplus straight to you.",
              accent: "border-sky-200 bg-sky-50/50",
              badge: "bg-sky-600 text-white"
            },
            {
              step: "04",
              title: "Soft Shield + Real Lenders",
              desc: "Lenders earn real variable Morpho Blue APY while your Soft Shield (68%→60%) protects gradual drawdowns (active LP swaps wait for 5m TWAP during rapid >0.65% spikes).",
              accent: "border-amber-200 bg-amber-50/60",
              badge: "bg-amber-600 text-white"
            }
          ].map((s, idx) => (
            <div key={s.step} className="relative flex flex-col">
              <div className={`flex-1 rounded-2xl border p-4 ${s.accent}`}>
                <div className="flex items-center justify-between">
                  <span className={`rounded-lg px-2 py-0.5 font-mono text-[11px] font-extrabold ${s.badge}`}>
                    STEP {s.step}
                  </span>
                  {idx < 3 && (
                    <ArrowRight className="hidden h-4 w-4 text-slate-400 md:block" />
                  )}
                </div>
                <h3 className="mt-3 text-sm font-extrabold text-slate-950">{s.title}</h3>
                <p className="mt-1.5 text-xs leading-relaxed text-slate-600">{s.desc}</p>
              </div>
            </div>
          ))}
        </div>
      </section>

      {/* GRAPHIC 3: HONEST FEATURE COMPARISON TABLE (FREEVERT v3 vs ALCHEMIX v3 vs REVERT LEND) */}
      <section className="rounded-3xl border border-slate-200/90 bg-white p-6 shadow-card sm:p-7">
        <div className="mb-5">
          <div className="inline-flex items-center gap-1.5 rounded-full bg-teal-50 px-2.5 py-0.5 text-[11px] font-bold text-teal-800">
            <ShieldCheck className="h-3.5 w-3.5" />
            100% Honest Protocol Breakdown
          </div>
          <h2 className="mt-2 text-xl font-extrabold tracking-tight text-slate-950">
            zlp.fi Self-Repay vs. Alchemix v3 vs. Revert Lend
          </h2>
          <p className="mt-1 text-xs text-slate-600">
            No hype — here is an honest look at where zlp.fi dominates AND the exact trade-offs vs.
            Alchemix v3&apos;s synthetic debt model and Revert Lend&apos;s manual LP lending.
          </p>
        </div>

        <div className="overflow-x-auto">
          <table className="w-full min-w-[680px] border-collapse text-left text-xs">
            <thead>
              <tr className="border-b border-slate-200 text-[11px] font-extrabold uppercase tracking-wider text-slate-500">
                <th className="py-3 pr-4">Feature</th>
                <th className="rounded-t-xl bg-cobalt-50/70 px-4 py-3 text-[#0052FF]">
                  zlp.fi v4 Self-Repay (Morpho)
                </th>
                <th className="px-4 py-3 text-slate-700">Alchemix v3</th>
                <th className="px-4 py-3 text-slate-700">Revert Lend</th>
              </tr>
            </thead>
            <tbody className="divide-y divide-slate-100">
              {[
                {
                  feature: "What You Borrow",
                  fv: "Real Native USDC & WETH (1:1 liquid everywhere)",
                  alch: "Synthetic alUSD / alETH (historical peg discount risk)",
                  rev: "Real Native USDC"
                },
                {
                  feature: "Typical 50% LTV Payoff Time",
                  fv: "5 – 11 Months (high-velocity LP yield)",
                  alch: "9 – 25+ Years (low single-sided DeFi yield)",
                  rev: "Never automatic (manual repayment only)"
                },
                {
                  feature: "Liquidation Risk (Honest!)",
                  fv: "Soft Pre-Liq Shield (68%→60%) + Like-Kind WETH (86% LLTV) greatly reduces risk; hard liq exists if extreme",
                  alch: "Zero Liquidation (Alchemix's true superpower — collateral & debt are same synthetic asset)",
                  rev: "Hard liquidation directly on LP NFT"
                },
                {
                  feature: "Borrow Interest Rate",
                  fv: "Market Morpho Rate (~4.5%–8% APY; vastly out-earned by 100%+ vault APR)",
                  alch: "0% explicit interest (paid indirectly via low ~2–5% yield + 10% protocol fee)",
                  rev: "Variable market rate (~6%–14% APY)"
                },
                {
                  feature: "Vault / Rebalance / Yield Fees",
                  fv: "0.00% Forever (immutable, ownerless, no fee switch)",
                  alch: "10% fee on all harvested yield",
                  rev: "0.15% per rebalance + 2% auto-compound fee"
                },
                {
                  feature: "Principal Protection Mode",
                  fv: "Built-in on-chain floor: trims ONLY profit above starting collateral",
                  alch: "Yes (principal untouched while debt decays slowly)",
                  rev: "No"
                },
                {
                  feature: "1-Click Leverage & Exit",
                  fv: "1-Click 1.5× Loop + 1-Click 0% Flash-Close (zero outside cash)",
                  alch: "Self-liquidate or buy alAsset / Transmuter queue",
                  rev: "Manual repay + NFT withdraw"
                }
              ].map((row) => (
                <tr key={row.feature} className="hover:bg-slate-50/70">
                  <td className="py-3 pr-4 font-bold text-slate-900">{row.feature}</td>
                  <td className="bg-cobalt-50/40 px-4 py-3 font-semibold text-slate-900">
                    {row.fv}
                  </td>
                  <td className="px-4 py-3 text-slate-600">{row.alch}</td>
                  <td className="px-4 py-3 text-slate-600">{row.rev}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </section>

      {/* GRAPHIC 4: VERIFIED 363-DAY BEAR-MARKET BACKTEST PROOF & LENDER ENGINE */}
      <section className="grid gap-6 lg:grid-cols-12">
        {/* Backtest Proof Cards */}
        <div className="space-y-4 rounded-3xl border border-slate-200/90 bg-white p-6 shadow-card lg:col-span-7">
          <div>
            <div className="inline-flex items-center gap-1.5 rounded-full bg-amber-50 px-2.5 py-0.5 text-[11px] font-bold text-amber-800">
              <TrendingDown className="h-3.5 w-3.5" />
              Stress-Tested Through Real 363-Day Bear Market (ETH -42%, BTC -31%)
            </div>
            <h2 className="mt-2 text-lg font-extrabold tracking-tight text-slate-950">
              Historical Self-Repayment Proof ($100k Collateral · 8% Morpho Borrow APR)
            </h2>
          </div>

          <div className="grid gap-3 sm:grid-cols-2">
            {[
              {
                title: "zlpUSDC · 50% LTV ($50k Loan)",
                mode: "Turbo 80% Yield-Sweep",
                stat: "Paid Off in 161 Days",
                detail: "5.3 months to $0 debt · 0 liquidations even while ETH crashed -42% & BTC crashed -31%.",
                tone: "border-cobalt-200 bg-cobalt-50/40"
              },
              {
                title: "zlpUSDC · 50% LTV ($50k Loan)",
                mode: "Principal-Protected Mode",
                stat: "Paid Off in 315 Days",
                detail: "Ended with $0 debt + $97.2k intact collateral + $50k borrowed cash = $147.2k wealth!",
                tone: "border-teal-200 bg-teal-50/40"
              },
              {
                title: "zlpETHBTC · 35% LTV ($35k Loan)",
                mode: "Turbo Yield-Sweep",
                stat: "Paid Off in 168 Days",
                detail: "5.5 months to $0 debt while holding 100% ETH + BTC LP exposure · Max LTV stayed 38%.",
                tone: "border-sky-200 bg-sky-50/40"
              },
              {
                title: "Oct 22 – Nov 25 Live Crash Stress Test",
                mode: "Day-1 Launch Into -31% BTC Crash",
                stat: "$14,870 Repaid in 34 Days",
                detail: "Even launching on the worst possible day, LTV actually DROPPED from 35.0% → 29.1%!",
                tone: "border-amber-200 bg-amber-50/50"
              }
            ].map((card) => (
              <div key={card.title + card.mode} className={`rounded-2xl border p-4 ${card.tone}`}>
                <div className="text-[10px] font-bold uppercase tracking-wider text-slate-500">
                  {card.mode}
                </div>
                <div className="mt-1 text-xs font-extrabold text-slate-900">{card.title}</div>
                <div className="mt-2 font-mono text-lg font-extrabold text-[#0052FF]">
                  {card.stat}
                </div>
                <p className="mt-1 text-[11px] leading-relaxed text-slate-600">{card.detail}</p>
              </div>
            ))}
          </div>
        </div>

        {/* How Liquidity & Lender Yield Works Card */}
        <div className="flex flex-col justify-between space-y-4 rounded-3xl border border-slate-200/90 bg-gradient-to-br from-slate-900 via-slate-900 to-cobalt-950 p-6 text-white shadow-card lg:col-span-5">
          <div className="space-y-3">
            <div className="inline-flex items-center gap-1.5 rounded-full bg-white/10 px-3 py-1 text-[11px] font-bold text-sky-300">
              <TrendingUp className="h-3.5 w-3.5" />
              Where Does Borrow Liquidity Come From?
            </div>
            <h2 className="text-lg font-extrabold tracking-tight text-white">
              Multi-Market MetaMorpho Lender Vaults = Zero Idle Capital
            </h2>
            <p className="text-xs leading-relaxed text-slate-300">
              Passive USDC &amp; WETH lenders deposit into a standard ERC-4626{" "}
              <strong className="text-white">MetaMorpho Curator Vault</strong> that earns baseline
              yield from blue-chip Base markets (like WETH/USDC) on Day 1 and automatically routes
              liquidity into zlp.fi&apos;s self-repaying markets the instant borrowers demand it.
            </p>

            <ul className="space-y-2.5 pt-2 text-xs text-slate-200">
              <li className="flex items-start gap-2">
                <CheckCircle2 className="mt-0.5 h-4 w-4 shrink-0 text-teal-400" />
                <span>
                  <strong className="text-white">Day-1 Lender Yield:</strong> Zero cold-start drag
                  — idle USDC earns Morpho blue-chip APY until zlp.fi borrowers pay 6%–10% APY.
                </span>
              </li>
              <li className="flex items-start gap-2">
                <CheckCircle2 className="mt-0.5 h-4 w-4 shrink-0 text-teal-400" />
                <span>
                  <strong className="text-white">Ultra-Safe Collateral Backing:</strong> Over-collateralized
                  by live, liquid Aerodrome CL LP vaults with a 1% oracle haircut &amp; 68% Soft
                  Pre-Liquidation Shield.
                </span>
              </li>
              <li className="flex items-start gap-2">
                <CheckCircle2 className="mt-0.5 h-4 w-4 shrink-0 text-teal-400" />
                <span>
                  <strong className="text-white">Sustainable Curator Revenue (0% Vault Tax):</strong>{" "}
                  zlp.fi vaults remain 0.00% fee forever — optional MetaMorpho lender curator fees
                  only apply to lender interest if enabled.
                </span>
              </li>
            </ul>
          </div>

          <div className="rounded-2xl border border-white/10 bg-white/5 p-3.5 text-[11px] text-slate-300">
            <div className="flex items-center gap-1.5 font-bold text-amber-300">
              <ShieldAlert className="h-3.5 w-3.5" />
              Transparent Risk Disclosure
            </div>
            <p className="mt-1 leading-relaxed">
              Unlike Alchemix&apos;s synthetic debt, Morpho loans carry variable borrow rates and
              liquidation risk if collateral drops sharply faster than yield repays debt. Keep LTV
              ≤ 35% (or use the Like-Kind WETH market) and leave the Soft Pre-Liquidation Shield
              enabled.
            </p>
          </div>
        </div>
      </section>
    </div>
  );
};
