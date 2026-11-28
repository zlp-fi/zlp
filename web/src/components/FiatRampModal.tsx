import React, { useCallback, useEffect, useMemo, useState } from "react";
import { type Address, encodeFunctionData, formatUnits, isAddress, parseUnits, zeroAddress } from "viem";
import {
  AlertTriangle,
  ArrowDownToLine,
  ArrowRight,
  ArrowUpRight,
  Building2,
  CheckCircle2,
  Clock,
  Copy,
  CreditCard,
  ExternalLink,
  Fingerprint,
  Fuel,
  Loader2,
  RefreshCw,
  Send,
  ShieldAlert,
  ShieldCheck,
  Sparkles,
  Wallet,
  X
} from "lucide-react";

import { ERC20_ABI, WETH9_ABI } from "../config/abis";
import { USDC_BASE, WETH_BASE } from "../config/network";
import { shortAddr } from "../utils/format";
import {
  type BatchCall,
  type SmartWalletCapabilities
} from "../utils/smartWalletBatch";
import {
  buildOfframpUrl,
  buildOnrampUrl,
  clearOfframpReturnParams,
  fetchOfframpStatus,
  formatCountdownMmSs,
  getOfframpRemainingMs,
  getOrCreatePartnerUserRef,
  isCoinbaseRampOriginSupported,
  isStaticPermawebHost,
  isValidPartnerUserRef,
  OFFRAMP_MIN_SAFE_REMAINING_MS,
  type OfframpTransaction,
  openCoinbasePopupSync,
  type RampAsset,
  requestCdpSessionToken
} from "../utils/coinbaseRamp";

export type FiatRampTab = "fund" | "cashout" | "card";

export interface FiatRampModalProps {
  isOpen: boolean;
  onClose: () => void;
  initialTab?: FiatRampTab;
  initialAsset?: RampAsset;
  initialUsdAmount?: string;
  initialCryptoAmount?: string;
  preferWethUnwrap?: boolean;
  initialReturnRef?: string | null;
  publicClient: any;
  userAddress: Address;
  isConnected: boolean;
  busyAction: string | null;
  smartWalletCaps?: SmartWalletCapabilities;
  onOpenConnectMenu: () => void;
  onQuickPasskeyConnect?: () => void;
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

const LOW_BASE_ETH_WEI = parseUnits("0.0005", 18);

function safeParseAmount(raw: string, decimals: number): bigint {
  const cleaned = raw.trim().replace(/,/g, "");
  if (!cleaned || cleaned.startsWith("-") || !/^\d*(\.\d*)?$/.test(cleaned)) return 0n;
  const [i = "0", f = ""] = cleaned.split(".");
  const normalized =
    decimals > 0 && f.length > 0 ? `${i || "0"}.${f.slice(0, decimals)}` : i || "0";
  try {
    return parseUnits(normalized, decimals);
  } catch {
    return 0n;
  }
}

function fmtBal(raw: bigint, decimals: number, maxFrac = 4): string {
  const n = Number(formatUnits(raw, decimals));
  if (!Number.isFinite(n) || n === 0) return "0";
  if (n < 0.0001) return "< 0.0001";
  return n.toLocaleString(undefined, {
    minimumFractionDigits: 0,
    maximumFractionDigits: n >= 1000 ? 2 : maxFrac
  });
}

function trimBalForInput(raw: bigint, decimals: number, maxFrac = 6): string {
  const str = formatUnits(raw, decimals);
  const [i, f] = str.split(".");
  if (!f) return i;
  const sliced = f.slice(0, Math.min(decimals, maxFrac)).replace(/0+$/, "");
  return sliced ? `${i}.${sliced}` : i;
}

export const FiatRampModal: React.FC<FiatRampModalProps> = ({
  isOpen,
  onClose,
  initialTab = "fund",
  initialAsset = "USDC",
  initialUsdAmount = "",
  initialCryptoAmount = "",
  preferWethUnwrap = false,
  initialReturnRef = null,
  publicClient,
  userAddress,
  isConnected,
  busyAction,
  smartWalletCaps,
  onOpenConnectMenu,
  onQuickPasskeyConnect,
  onExecuteBatchCalls,
  onExecuteTx,
  getWalletClient
}) => {
  const [activeTab, setActiveTab] = useState<FiatRampTab>(initialTab);

  // Fund with USD state
  const [fundAsset, setFundAsset] = useState<RampAsset>(initialAsset);
  const [fundUsdInput, setFundUsdInput] = useState<string>(initialUsdAmount || "500");
  const [waitingForFundsBaseline, setWaitingForFundsBaseline] = useState<bigint | null>(null);
  const [fundsArrivedDelta, setFundsArrivedDelta] = useState<bigint>(0n);

  // Cash Out to Bank state
  const [cashoutAsset, setCashoutAsset] = useState<RampAsset>(initialAsset);
  const [cashoutAmountInput, setCashoutAmountInput] = useState<string>(initialCryptoAmount);
  const [unwrapInput, setUnwrapInput] = useState<string>("");
  const [useMaxUnwrap, setUseMaxUnwrap] = useState<boolean>(false);

  // Direct Send to Card / Exchange state (100% permissionless on-chain — works on Arweave too!)
  const [cardAsset, setCardAsset] = useState<"USDC" | "ETH" | "WETH">(
    preferWethUnwrap ? "WETH" : initialAsset
  );
  const [cardRecipient, setCardRecipient] = useState<string>("");
  const [cardAmountInput, setCardAmountInput] = useState<string>(initialCryptoAmount);
  const [useMaxCard, setUseMaxCard] = useState<boolean>(false);

  // Balances on Base
  const [ethBalance, setEthBalance] = useState<bigint>(0n);
  const [usdcBalance, setUsdcBalance] = useState<bigint>(0n);
  const [wethBalance, setWethBalance] = useState<bigint>(0n);
  const [loadingBalances, setLoadingBalances] = useState<boolean>(false);

  // Coinbase CDP session & Step-2 Offramp state
  const originSupported = useMemo(() => isCoinbaseRampOriginSupported(), []);
  const staticPermaweb = useMemo(() => isStaticPermawebHost(), []);
  const [cdpConfigured, setCdpConfigured] = useState<boolean>(true);
  const [rampError, setRampError] = useState<string | null>(null);
  const [launchingRamp, setLaunchingRamp] = useState<boolean>(false);

  const [activePartnerRef, setActivePartnerRef] = useState<string | null>(initialReturnRef);
  const [offrampTxs, setOfframpTxs] = useState<OfframpTransaction[]>([]);
  const [pollingStatus, setPollingStatus] = useState<boolean>(false);
  const [sentOrderIds, setSentOrderIds] = useState<Record<string, string>>({});
  const [copiedAddr, setCopiedAddr] = useState<boolean>(false);
  const [nowMs, setNowMs] = useState<number>(() => Date.now());

  // Sync initial props when modal opens
  useEffect(() => {
    if (!isOpen) return;
    setActiveTab(initialReturnRef ? "cashout" : initialTab);
    setFundAsset(initialAsset);
    setCashoutAsset(initialAsset);
    setCardAsset(preferWethUnwrap ? "WETH" : initialAsset);
    if (initialUsdAmount && Number(initialUsdAmount) > 0) {
      setFundUsdInput(initialUsdAmount);
    }
    setWaitingForFundsBaseline(null);
    setFundsArrivedDelta(0n);
    if (initialCryptoAmount) {
      setCashoutAmountInput(initialCryptoAmount);
      setCardAmountInput(initialCryptoAmount);
      if (preferWethUnwrap) setUnwrapInput(initialCryptoAmount);
    }
    setRampError(null);
    if (isValidPartnerUserRef(initialReturnRef)) {
      setActivePartnerRef(initialReturnRef);
      clearOfframpReturnParams();
    } else if (isConnected && userAddress !== zeroAddress) {
      setActivePartnerRef(getOrCreatePartnerUserRef(userAddress));
    }
  }, [
    isOpen,
    initialTab,
    initialAsset,
    initialUsdAmount,
    initialCryptoAmount,
    preferWethUnwrap,
    initialReturnRef,
    isConnected,
    userAddress
  ]);

  // 1-second live countdown clock for Step-2 Offramp 30-min window
  useEffect(() => {
    if (!isOpen) return;
    const t = window.setInterval(() => setNowMs(Date.now()), 1_000);
    return () => window.clearInterval(t);
  }, [isOpen]);

  // Fetch wallet Base ETH, USDC, and WETH balances
  const refreshBalances = useCallback(async () => {
    if (!isOpen || !publicClient || !isConnected || userAddress === zeroAddress) {
      setEthBalance(0n);
      setUsdcBalance(0n);
      setWethBalance(0n);
      return;
    }
    setLoadingBalances(true);
    try {
      const [eth, usdc, weth] = await Promise.all([
        publicClient.getBalance({ address: userAddress }).catch(() => 0n),
        publicClient
          .readContract({
            address: USDC_BASE,
            abi: ERC20_ABI,
            functionName: "balanceOf",
            args: [userAddress]
          })
          .catch(() => 0n),
        publicClient
          .readContract({
            address: WETH_BASE,
            abi: ERC20_ABI,
            functionName: "balanceOf",
            args: [userAddress]
          })
          .catch(() => 0n)
      ]);
      setEthBalance(BigInt(eth ?? 0n));
      setUsdcBalance(BigInt(usdc ?? 0n));
      setWethBalance(BigInt(weth ?? 0n));
    } finally {
      setLoadingBalances(false);
    }
  }, [isOpen, publicClient, isConnected, userAddress]);

  useEffect(() => {
    void refreshBalances();
  }, [refreshBalances]);

  // Live arrival polling while waiting for Coinbase Onramp funds to hit the user's wallet
  useEffect(() => {
    if (!isOpen || activeTab !== "fund" || waitingForFundsBaseline === null) return;
    const currentBal = fundAsset === "ETH" ? ethBalance : usdcBalance;
    if (currentBal > waitingForFundsBaseline) {
      setFundsArrivedDelta(currentBal - waitingForFundsBaseline);
      setWaitingForFundsBaseline(null);
      return;
    }
    const id = window.setInterval(() => {
      void refreshBalances();
    }, 5_000);
    return () => window.clearInterval(id);
  }, [
    isOpen,
    activeTab,
    waitingForFundsBaseline,
    fundAsset,
    ethBalance,
    usdcBalance,
    refreshBalances
  ]);

  // Poll /api/cdp/offramp-status when on Cash Out tab with a valid partnerUserRef
  const pollOfframpNow = useCallback(async () => {
    if (!isOpen || !originSupported || !isValidPartnerUserRef(activePartnerRef)) return;
    setPollingStatus(true);
    try {
      const res = await fetchOfframpStatus(activePartnerRef);
      if (!res.configured) {
        setCdpConfigured(false);
        return;
      }
      setCdpConfigured(true);
      if (res.ok) {
        setOfframpTxs(res.transactions);
      }
    } finally {
      setPollingStatus(false);
    }
  }, [isOpen, originSupported, activePartnerRef]);

  useEffect(() => {
    if (!isOpen || activeTab !== "cashout" || !originSupported || !activePartnerRef) return;
    void pollOfframpNow();
    const id = window.setInterval(() => {
      void pollOfframpNow();
    }, 5_000);
    return () => window.clearInterval(id);
  }, [isOpen, activeTab, originSupported, activePartnerRef, pollOfframpNow]);

  // Close on Escape
  useEffect(() => {
    if (!isOpen) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") onClose();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [isOpen, onClose]);

  // Pick the newest actionable CREATED order (or most recent IN_PROGRESS/COMPLETED order for status tracking)
  const latestOfframpTx = useMemo<OfframpTransaction | null>(() => {
    if (offrampTxs.length === 0) return null;
    const pendingCreated = offrampTxs.find((t) => t.status === "TRANSACTION_STATUS_CREATED");
    if (pendingCreated) return pendingCreated;
    return offrampTxs[0] ?? null;
  }, [offrampTxs]);

  const isGaslessWallet = Boolean(smartWalletCaps?.gaslessActive);
  const canUseSmartBatch = Boolean(
    onExecuteBatchCalls &&
      (smartWalletCaps?.supportsBatching || smartWalletCaps?.supportsPaymaster)
  );
  const hasLowBaseGas = isConnected && !isGaslessWallet && ethBalance < LOW_BASE_ETH_WEI;

  // Quirk #5: Synchronous popup open -> await /api/cdp/session -> navigate popup (or same-tab fallback)
  const launchCoinbaseOnramp = async (asset: RampAsset, fiatUsd: number) => {
    if (!isConnected || userAddress === zeroAddress) {
      if (onQuickPasskeyConnect) {
        onQuickPasskeyConnect();
      } else {
        onOpenConnectMenu();
      }
      return;
    }
    setRampError(null);
    if (!originSupported) {
      setCdpConfigured(false);
      return;
    }
    const baseline = asset === "ETH" ? ethBalance : usdcBalance;
    setFundsArrivedDelta(0n);
    setWaitingForFundsBaseline(baseline);
    // MUST open popup synchronously inside click handler before any await!
    const popup = openCoinbasePopupSync(`Funding Base ${asset} via Coinbase…`);
    setLaunchingRamp(true);
    try {
      const session = await requestCdpSessionToken(userAddress);
      if (!session.ok || !session.token) {
        popup?.close();
        if (!session.configured) setCdpConfigured(false);
        setRampError(session.error ?? "Unable to start Coinbase Onramp session.");
        return;
      }
      const url = buildOnrampUrl({
        sessionToken: session.token,
        asset,
        presetFiatAmount: fiatUsd
      });
      if (popup && !popup.closed) {
        popup.location.href = url;
        popup.focus();
      } else {
        window.location.assign(url);
      }
    } catch (err: any) {
      popup?.close();
      setRampError(err?.message || "Failed to open Coinbase Onramp.");
    } finally {
      setLaunchingRamp(false);
    }
  };

  // Quirk #5, #6, #7, #8, #11: Launch Coinbase Offramp (Step 1) with unguessable partnerUserRef & presetCryptoAmount ONLY
  const launchCoinbaseOfframp = async () => {
    if (!isConnected || userAddress === zeroAddress) {
      onOpenConnectMenu();
      return;
    }
    setRampError(null);
    if (!originSupported) {
      setCdpConfigured(false);
      return;
    }
    const ref = getOrCreatePartnerUserRef(userAddress);
    setActivePartnerRef(ref);

    // MUST open popup synchronously inside click handler before any await!
    const popup = openCoinbasePopupSync(`Opening Coinbase ${cashoutAsset} Cash-Out…`);
    setLaunchingRamp(true);
    try {
      const session = await requestCdpSessionToken(userAddress);
      if (!session.ok || !session.token) {
        popup?.close();
        if (!session.configured) setCdpConfigured(false);
        setRampError(session.error ?? "Unable to start Coinbase Offramp session.");
        return;
      }
      const url = buildOfframpUrl({
        sessionToken: session.token,
        partnerUserRef: ref,
        asset: cashoutAsset,
        presetCryptoAmount: cashoutAmountInput
      });
      if (popup && !popup.closed) {
        popup.location.href = url;
        popup.focus();
      } else {
        window.location.assign(url);
      }
    } catch (err: any) {
      popup?.close();
      setRampError(err?.message || "Failed to open Coinbase Offramp.");
    } finally {
      setLaunchingRamp(false);
    }
  };

  // Quirk #10: 1-Click WETH9.withdraw(amount) unwrap helper before Offramping native Base ETH
  const handleUnwrapWeth = async () => {
    if (!isConnected) return;
    const amt = useMaxUnwrap ? wethBalance : safeParseAmount(unwrapInput, 18);
    if (amt === 0n || amt > wethBalance) return;
    const successMsg = `Unwrapped ${fmtBal(amt, 18, 4)} WETH → native Base ETH! Ready for Coinbase Bank Cash-Out.`;
    let ok: boolean | void = false;

    if (canUseSmartBatch && onExecuteBatchCalls) {
      const data = encodeFunctionData({
        abi: WETH9_ABI,
        functionName: "withdraw",
        args: [amt]
      });
      ok = await onExecuteBatchCalls(
        "Unwrapping WETH to Native Base ETH",
        [{ to: WETH_BASE, data }],
        successMsg
      );
    } else if (onExecuteTx && getWalletClient) {
      ok = await onExecuteTx(
        "Unwrapping WETH to Native Base ETH",
        async () => {
          await publicClient.simulateContract({
            account: userAddress,
            address: WETH_BASE,
            abi: WETH9_ABI,
            functionName: "withdraw",
            args: [amt]
          });
          const wc = await getWalletClient();
          return wc.writeContract({
            account: userAddress,
            address: WETH_BASE,
            abi: WETH9_ABI,
            functionName: "withdraw",
            args: [amt]
          });
        },
        successMsg
      );
    }
    if (ok !== false) {
      setCashoutAsset("ETH");
      setCashoutAmountInput(trimBalForInput(amt, 18, 5));
      setUnwrapInput("");
      setUseMaxUnwrap(false);
    }
    await refreshBalances();
  };

  // Quirk #6 & #7: Step-2 Exact On-Chain Transfer to Complete Coinbase Offramp
  const handleCompleteOfframpSend = async (tx: OfframpTransaction) => {
    if (!isConnected || userAddress === zeroAddress) return;
    const remainingMs = getOfframpRemainingMs(tx.created_at, nowMs);
    if (remainingMs < OFFRAMP_MIN_SAFE_REMAINING_MS) {
      setRampError("Less than 2 minutes remain on this Coinbase order. Start a fresh cash-out order.");
      return;
    }
    if (tx.from_address && tx.from_address.toLowerCase() !== userAddress.toLowerCase()) {
      setRampError(
        `Connected wallet (${shortAddr(userAddress)}) does not match order wallet (${shortAddr(
          tx.from_address
        )}). Switch wallets before sending.`
      );
      return;
    }
    if (!isAddress(tx.to_address)) {
      setRampError("Invalid Coinbase deposit address returned.");
      return;
    }

    const currency = (tx.sell_amount.currency || "USDC").toUpperCase();
    const isNativeEth = currency === "ETH";
    const decimals = isNativeEth ? 18 : 6;
    const exactRaw = safeParseAmount(tx.sell_amount.value, decimals);
    if (exactRaw === 0n) {
      setRampError("Order sell amount is zero.");
      return;
    }
    const availableBal = isNativeEth ? ethBalance : usdcBalance;
    if (exactRaw > availableBal) {
      setRampError(`Insufficient Base ${currency} balance for exact transfer (${tx.sell_amount.value} ${currency}).`);
      return;
    }

    setRampError(null);
    let sentHash = "";
    const label = `Sending Exact ${tx.sell_amount.value} ${currency} to Coinbase`;
    const successMsg = `Sent exact ${tx.sell_amount.value} ${currency} to Coinbase! Polling payout settlement…`;
    let ok: boolean | void = false;

    if (canUseSmartBatch && onExecuteBatchCalls) {
      const call: BatchCall = isNativeEth
        ? { to: tx.to_address as Address, value: exactRaw }
        : {
            to: USDC_BASE,
            data: encodeFunctionData({
              abi: ERC20_ABI,
              functionName: "transfer",
              args: [tx.to_address as Address, exactRaw]
            })
          };
      ok = await onExecuteBatchCalls(label, [call], successMsg);
    } else if (onExecuteTx && getWalletClient) {
      ok = await onExecuteTx(
        label,
        async () => {
          const wc = await getWalletClient();
          if (isNativeEth) {
            const h = await wc.sendTransaction({
              account: userAddress,
              to: tx.to_address as Address,
              value: exactRaw
            });
            sentHash = h;
            return h;
          }
          await publicClient.simulateContract({
            account: userAddress,
            address: USDC_BASE,
            abi: ERC20_ABI,
            functionName: "transfer",
            args: [tx.to_address as Address, exactRaw]
          });
          const h = await wc.writeContract({
            account: userAddress,
            address: USDC_BASE,
            abi: ERC20_ABI,
            functionName: "transfer",
            args: [tx.to_address as Address, exactRaw]
          });
          sentHash = h;
          return h;
        },
        successMsg
      );
    }
    if (ok !== false && tx.transaction_id) {
      setSentOrderIds((prev) => ({ ...prev, [tx.transaction_id]: sentHash || "sent" }));
      await refreshBalances();
      await pollOfframpNow();
    }
  };

  // Permissionless Direct Send to Card / Exchange Address (Works on zlp.fi AND static Arweave/IPFS!)
  const cardOrder = useMemo(() => {
    const dec = cardAsset === "USDC" ? 6 : 18;
    const bal =
      cardAsset === "USDC" ? usdcBalance : cardAsset === "ETH" ? ethBalance : wethBalance;
    // Leave tiny ETH gas buffer if clicking MAX on native ETH (unless gasless paymaster is active)
    const maxSafe =
      cardAsset === "ETH" && !isGaslessWallet
        ? bal > parseUnits("0.0003", 18)
          ? bal - parseUnits("0.0003", 18)
          : 0n
        : bal;
    const raw = useMaxCard ? maxSafe : safeParseAmount(cardAmountInput, dec);
    const validRecipient = isAddress(cardRecipient.trim());
    let reason: string | null = null;
    if (!validRecipient) reason = "Enter valid Base 0x card or exchange deposit address";
    else if (raw === 0n) reason = `Enter ${cardAsset} amount to send`;
    else if (isConnected && raw > bal) reason = `Insufficient ${cardAsset} balance`;
    return {
      dec,
      bal,
      maxSafe,
      raw,
      validRecipient,
      canSubmit: reason === null && isConnected,
      reason
    };
  }, [
    cardAsset,
    usdcBalance,
    ethBalance,
    wethBalance,
    useMaxCard,
    cardAmountInput,
    cardRecipient,
    isConnected,
    isGaslessWallet
  ]);

  const handleDirectCardSend = async () => {
    if (!cardOrder.canSubmit) return;
    const to = cardRecipient.trim() as Address;
    const { raw, dec } = cardOrder;
    const label = `Sending ${fmtBal(raw, dec, cardAsset === "USDC" ? 2 : 4)} ${cardAsset} on Base`;
    const successMsg = `Sent ${fmtBal(raw, dec, cardAsset === "USDC" ? 2 : 4)} ${cardAsset} to ${shortAddr(to)} on Base!`;
    let ok: boolean | void = false;

    if (canUseSmartBatch && onExecuteBatchCalls) {
      const tokenAddr = cardAsset === "USDC" ? USDC_BASE : WETH_BASE;
      const call: BatchCall =
        cardAsset === "ETH"
          ? { to, value: raw }
          : {
              to: tokenAddr,
              data: encodeFunctionData({
                abi: ERC20_ABI,
                functionName: "transfer",
                args: [to, raw]
              })
            };
      ok = await onExecuteBatchCalls(label, [call], successMsg);
    } else if (onExecuteTx && getWalletClient) {
      ok = await onExecuteTx(
        label,
        async () => {
          const wc = await getWalletClient();
          if (cardAsset === "ETH") {
            return wc.sendTransaction({
              account: userAddress,
              to,
              value: raw
            });
          }
          const tokenAddr = cardAsset === "USDC" ? USDC_BASE : WETH_BASE;
          await publicClient.simulateContract({
            account: userAddress,
            address: tokenAddr,
            abi: ERC20_ABI,
            functionName: "transfer",
            args: [to, raw]
          });
          return wc.writeContract({
            account: userAddress,
            address: tokenAddr,
            abi: ERC20_ABI,
            functionName: "transfer",
            args: [to, raw]
          });
        },
        successMsg
      );
    }
    if (ok !== false) {
      setCardAmountInput("");
      setUseMaxCard(false);
    }
    await refreshBalances();
  };

  if (!isOpen) return null;

  const unwrapRaw = useMaxUnwrap ? wethBalance : safeParseAmount(unwrapInput, 18);

  return (
    <div
      className="fixed inset-0 z-50 flex items-center justify-center bg-slate-950/80 p-3 backdrop-blur-md sm:p-5"
      onClick={(e) => {
        if (e.target === e.currentTarget) onClose();
      }}
    >
      <div className="zlp-glass relative max-h-[92vh] w-full max-w-xl overflow-y-auto rounded-3xl p-5 text-slate-100 shadow-2xl sm:p-6">
        {/* Header */}
        <div className="flex items-start justify-between gap-3">
          <div>
            <div className="inline-flex items-center gap-1.5 rounded-full border border-cobalt-500/30 bg-cobalt-500/15 px-2.5 py-0.5 text-[10px] font-bold text-sky-300">
              <Building2 className="h-3 w-3" />
              Zero-Custody Fiat Rails · Base Network
            </div>
            <h2 className="mt-1.5 text-lg font-extrabold tracking-tight text-white">
              Fund with USD · Cash Out to Bank · Send to Card
            </h2>
          </div>
          <button
            type="button"
            onClick={onClose}
            aria-label="Close Fiat Rails modal"
            className="rounded-xl border border-slate-700/80 bg-slate-900/90 p-1.5 text-slate-400 hover:border-slate-500 hover:text-white"
          >
            <X className="h-4 w-4" />
          </button>
        </div>

        {/* 3-Tab Switcher */}
        <div className="mt-4 grid grid-cols-3 gap-1.5 rounded-2xl border border-slate-800 bg-slate-950/80 p-1">
          {(
            [
              { id: "fund" as FiatRampTab, label: "Fund USD", icon: ArrowDownToLine },
              { id: "cashout" as FiatRampTab, label: "Cash Out Bank", icon: Building2 },
              { id: "card" as FiatRampTab, label: "Send to Card", icon: CreditCard }
            ] as const
          ).map((tab) => {
            const Icon = tab.icon;
            const active = activeTab === tab.id;
            return (
              <button
                key={tab.id}
                type="button"
                onClick={() => {
                  setActiveTab(tab.id);
                  setRampError(null);
                }}
                className={`flex items-center justify-center gap-1.5 rounded-xl px-2.5 py-2 text-xs font-extrabold transition ${
                  active
                    ? tab.id === "cashout"
                      ? "bg-teal-600 text-white shadow-sm"
                      : "bg-[#0052FF] text-white shadow-sm"
                    : "text-slate-400 hover:text-white"
                }`}
              >
                <Icon className="h-3.5 w-3.5" />
                <span>{tab.label}</span>
              </button>
            );
          })}
        </div>

        {/* Wallet Base Balance Strip */}
        {isConnected && (
          <div className="mt-3 flex flex-wrap items-center justify-between gap-2 rounded-2xl border border-slate-800/90 bg-slate-900/75 px-3.5 py-2.5 text-[11px]">
            <div className="flex flex-wrap items-center gap-3 font-mono">
              <span className="text-slate-400">
                USDC:{" "}
                <strong className="text-white">{fmtBal(usdcBalance, 6, 2)}</strong>
              </span>
              <span className="text-slate-400">
                ETH:{" "}
                <strong className={hasLowBaseGas ? "text-amber-400" : "text-white"}>
                  {fmtBal(ethBalance, 18, 4)}
                </strong>
              </span>
              {wethBalance > 0n && (
                <span className="text-slate-400">
                  WETH:{" "}
                  <strong className="text-sky-300">{fmtBal(wethBalance, 18, 4)}</strong>
                </span>
              )}
            </div>
            <button
              type="button"
              onClick={() => void refreshBalances()}
              className="inline-flex items-center gap-1 font-semibold text-slate-400 hover:text-white"
            >
              <RefreshCw className={`h-3 w-3 ${loadingBalances ? "animate-spin" : ""}`} />
              Refresh
            </button>
          </div>
        )}

        {/* Gasless Paymaster Active Badge OR Quirk #9 Low Base ETH Gas Helper Banner */}
        {isConnected && isGaslessWallet && (
          <div className="mt-3 flex items-center justify-between gap-2 rounded-2xl border border-teal-500/35 bg-teal-500/10 px-3.5 py-2.5 text-xs text-teal-200">
            <div className="flex items-center gap-2">
              <Sparkles className="h-4 w-4 shrink-0 text-teal-400" />
              <span>
                <strong>Gasless Passkey Mode Active:</strong> $0 Base ETH needed — zlp.fi
                sponsors your Base gas fees for deposits, loans, and bank cash-outs.
              </span>
            </div>
          </div>
        )}

        {hasLowBaseGas && activeTab !== "card" && (
          <div className="mt-3 flex flex-col gap-2 rounded-2xl border border-amber-500/35 bg-amber-500/10 p-3 text-xs text-amber-200 sm:flex-row sm:items-center sm:justify-between">
            <div className="flex items-start gap-2">
              <Fuel className="mt-0.5 h-4 w-4 shrink-0 text-amber-400" />
              <span>
                <strong>Low Base ETH Gas ({fmtBal(ethBalance, 18, 5)} ETH):</strong> You need a
                small amount of Base ETH (`~0.0005 ETH`) to sign approvals, loans, or cash-out
                transfers.
              </span>
            </div>
            {originSupported && cdpConfigured && (
              <button
                type="button"
                disabled={launchingRamp}
                onClick={() => void launchCoinbaseOnramp("ETH", 5)}
                className="shrink-0 rounded-xl bg-amber-500 px-3 py-1.5 text-[11px] font-extrabold text-slate-950 hover:bg-amber-400 disabled:opacity-50"
              >
                Top up $5 Base ETH →
              </button>
            )}
          </div>
        )}

        {/* Static Arweave / Unconfigured Coinbase Graceful Banner */}
        {activeTab !== "card" && (!originSupported || !cdpConfigured) && (
          <div className="mt-3 space-y-2.5 rounded-2xl border border-amber-500/35 bg-amber-500/10 p-4 text-xs text-amber-100">
            <div className="flex items-start gap-2">
              <ShieldAlert className="mt-0.5 h-4 w-4 shrink-0 text-amber-400" />
              <div className="space-y-1">
                <div className="font-extrabold text-amber-300">
                  {staticPermaweb
                    ? "Coinbase Fiat Sessions Require https://zlp.fi"
                    : "Coinbase CDP Keys Not Configured Yet"}
                </div>
                <p className="leading-relaxed text-amber-100/90">
                  {staticPermaweb
                    ? "Static Arweave/IPFS gateways cannot run serverless Coinbase session signing. Open zlp.fi for Apple Pay / ACH bank rails, or use the 100% on-chain Send to Card / Exchange tab right here."
                    : "Cloudflare Pages environment secrets (CDP_API_KEY_ID & CDP_API_KEY_SECRET) are not active on this deployment yet. You can still transfer borrowed USDC/ETH straight to any card or exchange address right now."}
                </p>
              </div>
            </div>
            <div className="flex flex-wrap gap-2">
              {staticPermaweb && (
                <a
                  href="https://zlp.fi/#loans"
                  target="_blank"
                  rel="noopener noreferrer"
                  className="inline-flex items-center gap-1 rounded-xl bg-[#0052FF] px-3 py-1.5 text-[11px] font-extrabold text-white hover:bg-[#003ECC]"
                >
                  Open zlp.fi <ExternalLink className="h-3 w-3" />
                </a>
              )}
              <button
                type="button"
                onClick={() => setActiveTab("card")}
                className="inline-flex items-center gap-1 rounded-xl border border-amber-400/40 bg-slate-900/90 px-3 py-1.5 text-[11px] font-extrabold text-amber-200 hover:text-white"
              >
                <CreditCard className="h-3.5 w-3.5" />
                Use Permissionless Send to Card / Exchange →
              </button>
            </div>
          </div>
        )}

        {/* Inline Error Alert */}
        {rampError && (
          <div className="mt-3 flex items-start gap-2 rounded-2xl border border-rose-500/35 bg-rose-500/15 p-3 text-xs text-rose-200">
            <AlertTriangle className="mt-0.5 h-4 w-4 shrink-0 text-rose-400" />
            <span>{rampError}</span>
          </div>
        )}

        {/* ======================== TAB 1: FUND WITH USD (ONRAMP) ======================== */}
        {activeTab === "fund" && (
          <div className="mt-4 space-y-4">
            <div className="rounded-2xl border border-slate-800 bg-slate-900/75 p-4 space-y-3.5">
              <div className="flex items-center justify-between gap-2">
                <span className="text-xs font-extrabold text-slate-200">Receive Asset on Base</span>
                <div className="flex gap-1.5">
                  {(["USDC", "ETH"] as const).map((asset) => (
                    <button
                      key={asset}
                      type="button"
                      onClick={() => setFundAsset(asset)}
                      className={`rounded-xl px-3 py-1 font-mono text-xs font-extrabold transition ${
                        fundAsset === asset
                          ? "bg-[#0052FF] text-white"
                          : "border border-slate-700 bg-slate-950 text-slate-400 hover:text-white"
                      }`}
                    >
                      Base {asset}
                    </button>
                  ))}
                </div>
              </div>

              <div>
                <div className="flex items-center justify-between text-xs font-bold text-slate-300">
                  <span>Amount (USD)</span>
                  <div className="flex gap-1">
                    {["50", "250", "1000", "5000"].map((p) => (
                      <button
                        key={p}
                        type="button"
                        onClick={() => setFundUsdInput(p)}
                        className={`rounded-lg px-2 py-0.5 font-mono text-[10px] font-bold transition ${
                          fundUsdInput === p
                            ? "bg-[#0052FF] text-white"
                            : "bg-slate-800 text-slate-300 hover:bg-slate-700"
                        }`}
                      >
                        ${Number(p) >= 1000 ? `${Number(p) / 1000}k` : p}
                      </button>
                    ))}
                  </div>
                </div>
                <div className="mt-2 flex items-center rounded-xl border border-slate-700 bg-slate-950 px-3 py-2.5 focus-within:border-[#0052FF]">
                  <span className="mr-1.5 font-mono text-sm font-bold text-slate-500">$</span>
                  <input
                    type="number"
                    min={5}
                    step="1"
                    value={fundUsdInput}
                    onChange={(e) => setFundUsdInput(e.target.value)}
                    className="w-full bg-transparent font-mono text-base font-extrabold text-white outline-none"
                  />
                  <span className="ml-2 text-xs font-bold text-slate-400">USD → {fundAsset}</span>
                </div>
              </div>

              <div className="rounded-xl border border-slate-800 bg-slate-950/70 p-3 text-[11px] leading-relaxed text-slate-400">
                Opens Coinbase&apos;s hosted secure checkout popup (supports Apple Pay guest up to
                standard US limits, debit card, ACH bank transfer, or Coinbase balance) and delivers{" "}
                <strong className="text-slate-200">native Base {fundAsset}</strong> directly to your
                connected wallet.
              </div>
            </div>

            {/* Live Onramp Arrival Indicator */}
            {isConnected && fundsArrivedDelta > 0n && (
              <div className="flex flex-wrap items-center justify-between gap-2 rounded-2xl border border-teal-500/40 bg-teal-500/15 p-3.5 text-xs text-teal-100">
                <div className="flex items-center gap-2">
                  <CheckCircle2 className="h-4 w-4 shrink-0 text-teal-400" />
                  <span>
                    <strong>
                      +{fmtBal(fundsArrivedDelta, fundAsset === "ETH" ? 18 : 6, fundAsset === "ETH" ? 4 : 2)}{" "}
                      {fundAsset} arrived in your wallet!
                    </strong>{" "}
                    Ready to deposit in 1 tap.
                  </span>
                </div>
                <button
                  type="button"
                  onClick={onClose}
                  className="rounded-xl bg-teal-500 px-3 py-1.5 text-[11px] font-extrabold text-slate-950 hover:bg-teal-400"
                >
                  Continue to Deposit →
                </button>
              </div>
            )}

            {isConnected && waitingForFundsBaseline !== null && fundsArrivedDelta === 0n && (
              <div className="flex items-center justify-between gap-2 rounded-2xl border border-sky-500/35 bg-sky-500/10 px-3.5 py-2.5 text-xs text-sky-200">
                <span className="flex items-center gap-2">
                  <Loader2 className="h-3.5 w-3.5 animate-spin text-sky-400" />
                  Waiting for Base {fundAsset} to arrive from Coinbase checkout…
                </span>
                <button
                  type="button"
                  onClick={() => void refreshBalances()}
                  className="font-bold text-sky-300 underline hover:text-white"
                >
                  Check Now
                </button>
              </div>
            )}

            {!isConnected ? (
              <div className="space-y-2">
                {onQuickPasskeyConnect && (
                  <button
                    type="button"
                    onClick={onQuickPasskeyConnect}
                    className="flex w-full items-center justify-center gap-2 rounded-2xl bg-[#0052FF] px-5 py-3.5 text-sm font-extrabold text-white shadow-md hover:bg-[#003ECC]"
                  >
                    <Fingerprint className="h-4 w-4" />
                    Sign In with Face ID / Passkey (No Wallet Needed)
                  </button>
                )}
                <button
                  type="button"
                  onClick={onOpenConnectMenu}
                  className={`flex w-full items-center justify-center gap-2 rounded-2xl px-5 py-3 text-xs font-extrabold transition ${
                    onQuickPasskeyConnect
                      ? "border border-slate-700 bg-slate-900 text-slate-200 hover:border-slate-500 hover:text-white"
                      : "bg-[#0052FF] py-3.5 text-sm text-white shadow-md hover:bg-[#003ECC]"
                  }`}
                >
                  <Wallet className="h-4 w-4" />
                  Connect Existing Crypto Wallet
                </button>
              </div>
            ) : (
              <button
                type="button"
                disabled={
                  launchingRamp ||
                  !originSupported ||
                  !cdpConfigured ||
                  !(Number(fundUsdInput) >= 5)
                }
                onClick={() => void launchCoinbaseOnramp(fundAsset, Number(fundUsdInput))}
                className="flex w-full items-center justify-center gap-2 rounded-2xl bg-[#0052FF] px-5 py-3.5 text-sm font-extrabold text-white shadow-md hover:bg-[#003ECC] disabled:cursor-not-allowed disabled:opacity-50"
              >
                {launchingRamp ? (
                  <Loader2 className="h-4 w-4 animate-spin" />
                ) : (
                  <ArrowUpRight className="h-4 w-4" />
                )}
                {Number(fundUsdInput) >= 5
                  ? `Buy $${Number(fundUsdInput).toLocaleString()} of Base ${fundAsset} via Coinbase`
                  : "Minimum $5 USD"}
              </button>
            )}
          </div>
        )}

        {/* ======================== TAB 2: CASH OUT TO BANK (2-STEP OFFRAMP) ======================== */}
        {activeTab === "cashout" && (
          <div className="mt-4 space-y-4">
            {/* Step-2 Offramp Completion Card (surfaces automatically for CREATED / IN_PROGRESS / COMPLETED orders!) */}
            {latestOfframpTx && (
              <div
                className={`space-y-3 rounded-2xl border p-4 ${
                  latestOfframpTx.status === "TRANSACTION_STATUS_CREATED"
                    ? "border-teal-500/45 bg-teal-500/10"
                    : latestOfframpTx.status === "TRANSACTION_STATUS_COMPLETED"
                    ? "border-emerald-500/40 bg-emerald-500/10"
                    : "border-cobalt-500/35 bg-cobalt-500/10"
                }`}
              >
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <div className="flex items-center gap-1.5 text-xs font-extrabold text-white">
                    {latestOfframpTx.status === "TRANSACTION_STATUS_CREATED" ? (
                      <Send className="h-4 w-4 text-teal-400" />
                    ) : latestOfframpTx.status === "TRANSACTION_STATUS_COMPLETED" ? (
                      <CheckCircle2 className="h-4 w-4 text-emerald-400" />
                    ) : (
                      <Loader2 className="h-4 w-4 animate-spin text-sky-400" />
                    )}
                    <span>
                      {latestOfframpTx.status === "TRANSACTION_STATUS_CREATED"
                        ? "Step 2: Send Exact Crypto to Complete Bank Payout"
                        : latestOfframpTx.status === "TRANSACTION_STATUS_COMPLETED"
                        ? "Bank Cash-Out Completed by Coinbase"
                        : `Coinbase Cash-Out Status: ${latestOfframpTx.status.replace(
                            "TRANSACTION_STATUS_",
                            ""
                          )}`}
                    </span>
                  </div>
                  <button
                    type="button"
                    onClick={() => void pollOfframpNow()}
                    className="inline-flex items-center gap-1 rounded-lg border border-slate-700 bg-slate-900 px-2 py-1 text-[10px] font-bold text-slate-300 hover:text-white"
                  >
                    <RefreshCw className={`h-3 w-3 ${pollingStatus ? "animate-spin" : ""}`} />
                    Check
                  </button>
                </div>

                {(() => {
                  const remainingMs = getOfframpRemainingMs(latestOfframpTx.created_at, nowMs);
                  const tooLate = remainingMs < OFFRAMP_MIN_SAFE_REMAINING_MS;
                  const currency = (latestOfframpTx.sell_amount.currency || "USDC").toUpperCase();
                  const isEthOrder = currency === "ETH";
                  const exactRaw = safeParseAmount(
                    latestOfframpTx.sell_amount.value,
                    isEthOrder ? 18 : 6
                  );
                  const walletMatches =
                    !latestOfframpTx.from_address ||
                    (isConnected &&
                      latestOfframpTx.from_address.toLowerCase() === userAddress.toLowerCase());
                  const hasFunds = exactRaw <= (isEthOrder ? ethBalance : usdcBalance);
                  const alreadySent = Boolean(sentOrderIds[latestOfframpTx.transaction_id]);

                  return (
                    <>
                      <div className="grid grid-cols-2 gap-2 text-xs">
                        <div className="rounded-xl border border-slate-800 bg-slate-950/85 p-2.5">
                          <div className="text-[10px] text-slate-400">Exact Locked Amount</div>
                          <div className="mt-0.5 font-mono text-sm font-extrabold text-teal-300">
                            {latestOfframpTx.sell_amount.value} {currency}
                          </div>
                        </div>
                        <div className="rounded-xl border border-slate-800 bg-slate-950/85 p-2.5">
                          <div className="flex items-center gap-1 text-[10px] text-slate-400">
                            <Clock className="h-3 w-3" />
                            30-Min Deposit Timer
                          </div>
                          <div
                            className={`mt-0.5 font-mono text-sm font-extrabold ${
                              tooLate ? "text-rose-400" : "text-white"
                            }`}
                          >
                            {latestOfframpTx.status === "TRANSACTION_STATUS_CREATED"
                              ? tooLate
                                ? "EXPIRED (< 2m)"
                                : `${formatCountdownMmSs(remainingMs)} left`
                              : latestOfframpTx.status.replace("TRANSACTION_STATUS_", "")}
                          </div>
                        </div>
                      </div>

                      {latestOfframpTx.to_address && (
                        <div className="flex items-center justify-between gap-2 rounded-xl border border-slate-800 bg-slate-950/85 px-3 py-2 text-[11px]">
                          <div className="min-w-0">
                            <span className="text-slate-400">Coinbase Base Deposit Address: </span>
                            <span className="font-mono font-bold text-slate-100">
                              {shortAddr(latestOfframpTx.to_address)}
                            </span>
                          </div>
                          <button
                            type="button"
                            onClick={() => {
                              void navigator.clipboard?.writeText(latestOfframpTx.to_address);
                              setCopiedAddr(true);
                              setTimeout(() => setCopiedAddr(false), 1800);
                            }}
                            className="inline-flex shrink-0 items-center gap-1 rounded-lg border border-slate-700 px-2 py-0.5 text-[10px] font-bold text-slate-300 hover:text-white"
                          >
                            <Copy className="h-3 w-3" />
                            {copiedAddr ? "Copied" : "Copy"}
                          </button>
                        </div>
                      )}

                      {latestOfframpTx.status === "TRANSACTION_STATUS_CREATED" && (
                        <>
                          {!walletMatches && (
                            <div className="rounded-xl border border-rose-500/40 bg-rose-500/15 p-2.5 text-[11px] text-rose-200">
                              <strong>Wallet mismatch:</strong> This Coinbase order expects funds
                              strictly from{" "}
                              <code className="font-mono">
                                {shortAddr(latestOfframpTx.from_address)}
                              </code>
                              . Switch wallets before sending.
                            </div>
                          )}
                          {tooLate && (
                            <div className="rounded-xl border border-rose-500/40 bg-rose-500/15 p-2.5 text-[11px] text-rose-200">
                              <strong>Order window nearly expired (&lt;2 min):</strong> Sending
                              blocked for safety so your funds aren&apos;t unmatched. Start a fresh
                              cash-out order below.
                            </div>
                          )}
                          {!isConnected ? (
                            <button
                              type="button"
                              onClick={onOpenConnectMenu}
                              className="flex w-full items-center justify-center gap-2 rounded-xl bg-teal-600 px-4 py-2.5 text-xs font-extrabold text-white hover:bg-teal-500"
                            >
                              <Wallet className="h-3.5 w-3.5" />
                              Connect Wallet to Complete Cash-Out
                            </button>
                          ) : (
                            <button
                              type="button"
                              disabled={
                                Boolean(busyAction) ||
                                tooLate ||
                                !walletMatches ||
                                !hasFunds ||
                                alreadySent ||
                                exactRaw === 0n
                              }
                              onClick={() => void handleCompleteOfframpSend(latestOfframpTx)}
                              className="flex w-full items-center justify-center gap-2 rounded-xl bg-teal-600 px-4 py-3 text-xs font-extrabold text-white shadow-md hover:bg-teal-500 disabled:cursor-not-allowed disabled:opacity-50"
                            >
                              <Send className="h-3.5 w-3.5" />
                              {alreadySent
                                ? "Transfer Broadcast — Waiting for Coinbase Confirmation…"
                                : !hasFunds
                                ? `Need ${latestOfframpTx.sell_amount.value} ${currency} in Wallet`
                                : `Send Exact ${latestOfframpTx.sell_amount.value} ${currency} to Complete Cash-Out`}
                            </button>
                          )}
                        </>
                      )}
                    </>
                  );
                })()}
              </div>
            )}

            {/* Quirk #10: 1-Click WETH -> Native Base ETH Unwrap Card (for 86% zlpETHBTC/WETH borrowers!) */}
            {isConnected && (preferWethUnwrap || wethBalance > 0n) && (
              <div className="space-y-2.5 rounded-2xl border border-sky-500/35 bg-sky-500/10 p-3.5 text-xs">
                <div className="flex items-center justify-between gap-2">
                  <span className="font-extrabold text-sky-200">
                    Unwrap Borrowed WETH → Native Base ETH
                  </span>
                  <span className="font-mono text-[10px] text-sky-300">
                    Bal: {fmtBal(wethBalance, 18, 4)} WETH
                  </span>
                </div>
                <p className="text-[11px] leading-relaxed text-slate-300">
                  Coinbase Offramp accepts native Base <strong>ETH</strong> (not wrapped WETH).
                  Unwrap 1:1 with 0% fee first, then cash out native ETH below.
                </p>
                <div className="flex gap-2">
                  <div className="flex flex-1 items-center rounded-xl border border-slate-700 bg-slate-950 px-2.5 py-1.5">
                    <input
                      type="number"
                      min={0}
                      step="any"
                      placeholder="0.00"
                      value={unwrapInput}
                      onChange={(e) => {
                        setUseMaxUnwrap(false);
                        setUnwrapInput(e.target.value);
                      }}
                      className="w-full bg-transparent font-mono text-sm font-extrabold text-white outline-none"
                    />
                    <button
                      type="button"
                      disabled={wethBalance === 0n}
                      onClick={() => {
                        setUseMaxUnwrap(true);
                        setUnwrapInput(trimBalForInput(wethBalance, 18, 5));
                      }}
                      className="ml-1.5 rounded bg-slate-800 px-1.5 py-0.5 font-mono text-[10px] font-bold text-sky-300 hover:bg-slate-700 disabled:opacity-40"
                    >
                      MAX
                    </button>
                  </div>
                  <button
                    type="button"
                    disabled={Boolean(busyAction) || unwrapRaw === 0n || unwrapRaw > wethBalance}
                    onClick={() => void handleUnwrapWeth()}
                    className="shrink-0 rounded-xl bg-sky-600 px-3.5 py-1.5 text-xs font-extrabold text-white hover:bg-sky-500 disabled:opacity-50"
                  >
                    Unwrap WETH
                  </button>
                </div>
              </div>
            )}

            {/* Step 1: Launch Coinbase Offramp Order */}
            <div className="space-y-3.5 rounded-2xl border border-slate-800 bg-slate-900/75 p-4">
              <div className="flex items-center justify-between gap-2">
                <span className="text-xs font-extrabold text-slate-200">
                  Step 1: Create Bank Cash-Out Order
                </span>
                <div className="flex gap-1.5">
                  {(["USDC", "ETH"] as const).map((asset) => (
                    <button
                      key={asset}
                      type="button"
                      onClick={() => {
                        setCashoutAsset(asset);
                        setCashoutAmountInput("");
                      }}
                      className={`rounded-xl px-3 py-1 font-mono text-xs font-extrabold transition ${
                        cashoutAsset === asset
                          ? "bg-teal-600 text-white"
                          : "border border-slate-700 bg-slate-950 text-slate-400 hover:text-white"
                      }`}
                    >
                      Base {asset}
                    </button>
                  ))}
                </div>
              </div>

              <div>
                <div className="flex items-center justify-between text-xs font-bold text-slate-300">
                  <span>Crypto Amount to Sell ({cashoutAsset})</span>
                  {isConnected && (
                    <div className="flex gap-1">
                      {([25, 50, 75, 100] as const).map((pct) => {
                        const bal = cashoutAsset === "USDC" ? usdcBalance : ethBalance;
                        const maxBase =
                          cashoutAsset === "ETH"
                            ? bal > parseUnits("0.0005", 18)
                              ? bal - parseUnits("0.0005", 18)
                              : 0n
                            : bal;
                        return (
                          <button
                            key={pct}
                            type="button"
                            disabled={maxBase === 0n}
                            onClick={() => {
                              const amt = pct === 100 ? maxBase : (maxBase * BigInt(pct)) / 100n;
                              setCashoutAmountInput(
                                trimBalForInput(
                                  amt,
                                  cashoutAsset === "USDC" ? 6 : 18,
                                  cashoutAsset === "USDC" ? 2 : 5
                                )
                              );
                            }}
                            className="rounded-lg bg-slate-800 px-1.5 py-0.5 font-mono text-[10px] font-bold text-slate-300 hover:bg-slate-700 disabled:opacity-40"
                          >
                            {pct === 100 ? "MAX" : `${pct}%`}
                          </button>
                        );
                      })}
                    </div>
                  )}
                </div>
                <div className="mt-2 flex items-center rounded-xl border border-slate-700 bg-slate-950 px-3 py-2.5 focus-within:border-teal-500">
                  <input
                    type="number"
                    min={0}
                    step="any"
                    placeholder="0.00"
                    value={cashoutAmountInput}
                    onChange={(e) => setCashoutAmountInput(e.target.value)}
                    className="w-full bg-transparent font-mono text-base font-extrabold text-white outline-none"
                  />
                  <span className="ml-2 text-xs font-bold text-slate-400">{cashoutAsset}</span>
                </div>
              </div>

              <div className="rounded-xl border border-slate-800 bg-slate-950/70 p-3 text-[11px] leading-relaxed text-slate-400">
                <strong className="text-slate-200">How 2-step bank cash-out works:</strong> (1)
                Confirm your payout bank in Coinbase&apos;s popup to lock your rate for 30 minutes,
                then (2) return right here and sign the exact Base{" "}
                <strong className="text-teal-300">{cashoutAsset}</strong> transfer to settle to your
                bank.
              </div>
            </div>

            {!isConnected ? (
              <button
                type="button"
                onClick={onOpenConnectMenu}
                className="flex w-full items-center justify-center gap-2 rounded-2xl bg-teal-600 px-5 py-3.5 text-sm font-extrabold text-white shadow-md hover:bg-teal-500"
              >
                <Wallet className="h-4 w-4" />
                Connect Wallet to Cash Out to Bank
              </button>
            ) : (
              <button
                type="button"
                disabled={launchingRamp || !originSupported || !cdpConfigured}
                onClick={() => void launchCoinbaseOfframp()}
                className="flex w-full items-center justify-center gap-2 rounded-2xl bg-teal-600 px-5 py-3.5 text-sm font-extrabold text-white shadow-md hover:bg-teal-500 disabled:cursor-not-allowed disabled:opacity-50"
              >
                {launchingRamp ? (
                  <Loader2 className="h-4 w-4 animate-spin" />
                ) : (
                  <ArrowRight className="h-4 w-4" />
                )}
                Start Bank Cash-Out via Coinbase
              </button>
            )}
          </div>
        )}

        {/* ======================== TAB 3: PERMISSIONLESS DIRECT SEND TO CARD / EXCHANGE ======================== */}
        {activeTab === "card" && (
          <div className="mt-4 space-y-4">
            <div className="space-y-3.5 rounded-2xl border border-slate-800 bg-slate-900/75 p-4">
              <div className="flex items-center justify-between gap-2">
                <span className="text-xs font-extrabold text-slate-200">
                  100% On-Chain Base Transfer
                </span>
                <div className="flex gap-1">
                  {(["USDC", "ETH", "WETH"] as const).map((a) => (
                    <button
                      key={a}
                      type="button"
                      onClick={() => {
                        setCardAsset(a);
                        setCardAmountInput("");
                        setUseMaxCard(false);
                      }}
                      className={`rounded-xl px-2.5 py-1 font-mono text-[11px] font-extrabold transition ${
                        cardAsset === a
                          ? "bg-[#0052FF] text-white"
                          : "border border-slate-700 bg-slate-950 text-slate-400 hover:text-white"
                      }`}
                    >
                      {a}
                    </button>
                  ))}
                </div>
              </div>

              <div>
                <label className="text-xs font-bold text-slate-300">
                  Card / Exchange Base Deposit Address
                </label>
                <input
                  type="text"
                  placeholder="0x… (Coinbase Card, MetaMask Card, Gnosis Pay, or Base Exchange)"
                  value={cardRecipient}
                  onChange={(e) => setCardRecipient(e.target.value)}
                  className="mt-1.5 w-full rounded-xl border border-slate-700 bg-slate-950 px-3 py-2.5 font-mono text-xs font-bold text-white outline-none focus:border-[#0052FF]"
                />
              </div>

              <div>
                <div className="flex items-center justify-between text-xs font-bold text-slate-300">
                  <span>Amount ({cardAsset})</span>
                  {isConnected && (
                    <div className="flex gap-1">
                      {([25, 50, 75, 100] as const).map((pct) => (
                        <button
                          key={pct}
                          type="button"
                          disabled={cardOrder.maxSafe === 0n}
                          onClick={() => {
                            if (pct === 100) {
                              setUseMaxCard(true);
                              setCardAmountInput(
                                trimBalForInput(
                                  cardOrder.maxSafe,
                                  cardOrder.dec,
                                  cardAsset === "USDC" ? 2 : 5
                                )
                              );
                            } else {
                              setUseMaxCard(false);
                              const amt = (cardOrder.maxSafe * BigInt(pct)) / 100n;
                              setCardAmountInput(
                                trimBalForInput(
                                  amt,
                                  cardOrder.dec,
                                  cardAsset === "USDC" ? 2 : 5
                                )
                              );
                            }
                          }}
                          className="rounded-lg bg-slate-800 px-1.5 py-0.5 font-mono text-[10px] font-bold text-slate-300 hover:bg-slate-700 disabled:opacity-40"
                        >
                          {pct === 100 ? "MAX" : `${pct}%`}
                        </button>
                      ))}
                    </div>
                  )}
                </div>
                <div className="mt-1.5 flex items-center rounded-xl border border-slate-700 bg-slate-950 px-3 py-2.5 focus-within:border-[#0052FF]">
                  <input
                    type="number"
                    min={0}
                    step="any"
                    placeholder="0.00"
                    value={cardAmountInput}
                    onChange={(e) => {
                      setUseMaxCard(false);
                      setCardAmountInput(e.target.value);
                    }}
                    className="w-full bg-transparent font-mono text-base font-extrabold text-white outline-none"
                  />
                  <span className="ml-2 text-xs font-bold text-slate-400">{cardAsset}</span>
                </div>
              </div>

              <div className="rounded-xl border border-amber-500/30 bg-amber-500/10 p-2.5 text-[11px] leading-relaxed text-amber-200">
                <strong>Network Check:</strong> Confirm your card provider or exchange supports{" "}
                <strong>Base ({cardAsset})</strong> deposits before sending. Works 100% on-chain
                even on static Arweave/IPFS mirrors.
              </div>
            </div>

            {!isConnected ? (
              <button
                type="button"
                onClick={onOpenConnectMenu}
                className="flex w-full items-center justify-center gap-2 rounded-2xl bg-[#0052FF] px-5 py-3.5 text-sm font-extrabold text-white shadow-md hover:bg-[#003ECC]"
              >
                <Wallet className="h-4 w-4" />
                Connect Wallet to Send
              </button>
            ) : (
              <button
                type="button"
                disabled={Boolean(busyAction) || !cardOrder.canSubmit}
                onClick={() => void handleDirectCardSend()}
                className="flex w-full items-center justify-center gap-2 rounded-2xl bg-[#0052FF] px-5 py-3.5 text-sm font-extrabold text-white shadow-md hover:bg-[#003ECC] disabled:cursor-not-allowed disabled:opacity-50"
              >
                <Send className="h-4 w-4" />
                {cardOrder.canSubmit
                  ? `Send ${fmtBal(
                      cardOrder.raw,
                      cardOrder.dec,
                      cardAsset === "USDC" ? 2 : 4
                    )} ${cardAsset} on Base`
                  : cardOrder.reason ?? "Enter Recipient & Amount"}
              </button>
            )}
          </div>
        )}

        {/* Quirk #12: Honest Non-Custodial Third-Party Disclosure */}
        <div className="mt-4 flex items-start gap-2 rounded-2xl border border-slate-800/90 bg-slate-950/75 p-3 text-[10px] leading-relaxed text-slate-400">
          <ShieldCheck className="mt-0.5 h-3.5 w-3.5 shrink-0 text-teal-400" />
          <span>
            <strong className="text-slate-200">Non-Custodial Disclosure:</strong> Fiat conversion
            and bank payouts are provided independently by Coinbase (third-party regulated service).
            ZLP is immutable, open-source software with 0% protocol fees and never holds fiat.
            Third-party card, bank, or network fees and limits may apply; consult a qualified tax
            advisor regarding crypto and loan tax treatment.
          </span>
        </div>
      </div>
    </div>
  );
};
