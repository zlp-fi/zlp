import React, { useState } from "react";
import { type Address, isAddress } from "viem";
import { Globe, RotateCcw, Server, ShieldCheck, X } from "lucide-react";
import {
  DEV_LOCAL_FORK_ENABLED,
  type NetworkMode,
  type ProtocolConnectionSettings,
  type ProtocolRelease,
  getRpcUrls,
  hasCustomContractOverrides,
  isValidCustomRpcUrl,
  resetConnectionSettings,
  saveConnectionSettings
} from "../config/network";

interface DecentralizationModalProps {
  settings: ProtocolConnectionSettings;
  latestBlock: bigint | null;
  rpcLatencyMs: number | null;
  onSwitchRelease?: (release: ProtocolRelease) => void;
  onUpdate: (next: ProtocolConnectionSettings) => void;
  onClose: () => void;
}

export const DecentralizationModal: React.FC<DecentralizationModalProps> = ({
  settings,
  latestBlock,
  rpcLatencyMs,
  onSwitchRelease,
  onUpdate,
  onClose
}) => {
  const [mode, setMode] = useState<NetworkMode>(settings.mode);
  const [customRpc, setCustomRpc] = useState(settings.customRpc);
  const [factory, setFactory] = useState<string>(settings.factory);
  const [router, setRouter] = useState<string>(settings.router);
  const [lens, setLens] = useState<string>(settings.lens);
  const [metaVault, setMetaVault] = useState<string>(settings.metaVault);
  const [ethBtcMetaVault, setEthBtcMetaVault] = useState<string>(settings.ethBtcMetaVault);
  const [rpcErr, setRpcErr] = useState<string | null>(null);

  const handleSave = (e: React.FormEvent) => {
    e.preventDefault();
    const cleanedRpc = customRpc.trim();
    if (!isValidCustomRpcUrl(cleanedRpc)) {
      setRpcErr(
        "Remote custom RPC URLs must use https:// (http:// is allowed only for localhost)."
      );
      return;
    }
    setRpcErr(null);
    const next: ProtocolConnectionSettings = {
      ...settings,
      mode: DEV_LOCAL_FORK_ENABLED ? mode : "base-mainnet",
      customRpc: cleanedRpc,
      factory: isAddress(factory) ? (factory as Address) : settings.factory,
      router: isAddress(router) ? (router as Address) : settings.router,
      lens: isAddress(lens) ? (lens as Address) : settings.lens,
      metaVault: isAddress(metaVault) ? (metaVault as Address) : settings.metaVault,
      ethBtcMetaVault: isAddress(ethBtcMetaVault)
        ? (ethBtcMetaVault as Address)
        : settings.ethBtcMetaVault
    };
    saveConnectionSettings(next);
    onUpdate(next);
    onClose();
  };

  const previewHasOverrides = hasCustomContractOverrides({
    ...settings,
    factory: isAddress(factory) ? (factory as Address) : settings.factory,
    router: isAddress(router) ? (router as Address) : settings.router,
    lens: isAddress(lens) ? (lens as Address) : settings.lens,
    metaVault: isAddress(metaVault) ? (metaVault as Address) : settings.metaVault,
    ethBtcMetaVault: isAddress(ethBtcMetaVault)
      ? (ethBtcMetaVault as Address)
      : settings.ethBtcMetaVault
  });

  const handleReset = () => {
    resetConnectionSettings();
    window.location.reload();
  };

  return (
    <div className="fixed inset-0 z-50 flex items-center justify-center bg-slate-950/45 p-4 backdrop-blur-sm">
      <div
        role="dialog"
        aria-modal="true"
        aria-label="Decentralized RPC and Contract Settings"
        className="max-h-[92vh] w-full max-w-lg overflow-y-auto rounded-3xl border border-slate-200 bg-white p-6 text-slate-900 shadow-2xl"
      >
        <div className="flex items-center justify-between border-b border-slate-200 pb-4">
          <div className="flex items-center gap-2">
            <Server className="h-5 w-5 text-[#0052FF]" />
            <h2 className="text-lg font-extrabold text-slate-950">
              Decentralized RPC &amp; Contract Settings
            </h2>
          </div>
          <button
            type="button"
            onClick={onClose}
            className="rounded-xl border border-slate-200 p-1.5 text-slate-500 hover:bg-slate-100 hover:text-slate-950"
          >
            <X className="h-5 w-5" />
          </button>
        </div>

        <form onSubmit={handleSave} className="mt-4 space-y-4 text-xs">
          <div className="rounded-2xl border border-cobalt-200 bg-cobalt-50/70 p-3.5 text-cobalt-950">
            <div className="flex items-center gap-1.5 font-bold">
              <ShieldCheck className="h-4 w-4 text-[#0052FF]" />
              100% Client-Side Serverless Permaweb Architecture
            </div>
            <p className="mt-0.5 leading-relaxed text-cobalt-900/80">
              Zero backend API, zero database, zero subgraph, zero cloud wallet trackers. All
              state is read directly from Base RPCs via 1-call{" "}
              <code className="font-mono font-semibold">VaultLens</code> aggregation.
            </p>
          </div>

          {onSwitchRelease && (
            <div>
              <label className="font-bold text-slate-700">Protocol Deployment Version</label>
              <div className="mt-1.5 grid grid-cols-2 gap-2 sm:grid-cols-4">
                <button
                  type="button"
                  onClick={() => {
                    onSwitchRelease("v4");
                    onClose();
                  }}
                  className={`rounded-xl border p-2.5 text-left transition ${
                    settings.release === "v4"
                      ? "border-[#0052FF] bg-cobalt-50 text-cobalt-950 shadow-sm"
                      : "border-slate-200 bg-slate-50 text-slate-600 hover:border-slate-300"
                  }`}
                >
                  <div className="font-bold">v4 zlp.fi</div>
                  <div className="mt-0.5 text-[10px] text-slate-500">
                    Canonical · zlpUSDC &amp; zlpETHBTC
                  </div>
                </button>
                <button
                  type="button"
                  onClick={() => {
                    onSwitchRelease("v3");
                    onClose();
                  }}
                  className={`rounded-xl border p-2.5 text-left transition ${
                    settings.release === "v3"
                      ? "border-amber-400 bg-amber-50 text-amber-950 shadow-sm"
                      : "border-slate-200 bg-slate-50 text-slate-600 hover:border-slate-300"
                  }`}
                >
                  <div className="font-bold">v3 Legacy</div>
                  <div className="mt-0.5 text-[10px] text-slate-500">
                    fvMETA Dual Vaults
                  </div>
                </button>
                <button
                  type="button"
                  onClick={() => {
                    onSwitchRelease("v2");
                    onClose();
                  }}
                  className={`rounded-xl border p-2.5 text-left transition ${
                    settings.release === "v2"
                      ? "border-amber-400 bg-amber-50 text-amber-950 shadow-sm"
                      : "border-slate-200 bg-slate-50 text-slate-600 hover:border-slate-300"
                  }`}
                >
                  <div className="font-bold">v2.2.1 Legacy</div>
                  <div className="mt-0.5 text-[10px] text-slate-500">
                    4-Pool USDC Cushion
                  </div>
                </button>
                <button
                  type="button"
                  onClick={() => {
                    onSwitchRelease("v1");
                    onClose();
                  }}
                  className={`rounded-xl border p-2.5 text-left transition ${
                    settings.release === "v1"
                      ? "border-amber-400 bg-amber-50 text-amber-950 shadow-sm"
                      : "border-slate-200 bg-slate-50 text-slate-600 hover:border-slate-300"
                  }`}
                >
                  <div className="font-bold">v1 Legacy</div>
                  <div className="mt-0.5 text-[10px] text-slate-500">
                    Original Test Release
                  </div>
                </button>
              </div>
            </div>
          )}

          {DEV_LOCAL_FORK_ENABLED && (
            <div>
              <label className="font-bold text-slate-700">Target Network</label>
              <div className="mt-1.5 grid grid-cols-2 gap-2">
                <button
                  type="button"
                  onClick={() => setMode("local-fork")}
                  className={`rounded-xl border p-2.5 text-left ${
                    mode === "local-fork"
                      ? "border-[#0052FF] bg-cobalt-50 text-cobalt-950"
                      : "border-slate-200 bg-slate-50 text-slate-600"
                  }`}
                >
                  <div className="font-bold">Local Base Fork</div>
                  <div className="font-mono text-[11px] text-slate-500">
                    127.0.0.1:8545 (8453)
                  </div>
                </button>
                <button
                  type="button"
                  onClick={() => setMode("base-mainnet")}
                  className={`rounded-xl border p-2.5 text-left ${
                    mode === "base-mainnet"
                      ? "border-[#0052FF] bg-cobalt-50 text-cobalt-950"
                      : "border-slate-200 bg-slate-50 text-slate-600"
                  }`}
                >
                  <div className="font-bold">Base Mainnet</div>
                  <div className="font-mono text-[11px] text-slate-500">
                    Multi-RPC Fallback (8453)
                  </div>
                </button>
              </div>
            </div>
          )}

          <div>
            <label className="font-bold text-slate-700">
              Custom Primary RPC URL (Optional HTTPS — stored locally in browser)
            </label>
            <input
              type="url"
              value={customRpc}
              onChange={(e) => {
                setCustomRpc(e.target.value);
                setRpcErr(null);
              }}
              placeholder="https://base-mainnet.g.alchemy.com/v2/..."
              className="mt-1 w-full rounded-xl border border-slate-300 bg-white px-3 py-2 font-mono text-slate-900 outline-none focus:border-[#0052FF]"
            />
            {rpcErr && <div className="mt-1 text-[11px] font-medium text-rose-600">{rpcErr}</div>}
            <div className="mt-1 text-[11px] text-slate-500">
              Active Fallback Chain: {getRpcUrls({ ...settings, mode, customRpc }).join(" → ")}
            </div>
          </div>

          {previewHasOverrides && (
            <div className="rounded-xl border border-amber-300 bg-amber-50 p-2.5 text-[11px] text-amber-950">
              Warning: One or more contract addresses differ from the official canonical Base Mainnet{" "}
              {settings.release} deployment. Verify addresses carefully before signing transactions.
            </div>
          )}

          <div className="space-y-2 rounded-2xl border border-slate-200 bg-slate-50/80 p-3.5">
            <div className="font-bold text-slate-800">
              Verified Immutable Contracts (Base 8453)
            </div>
            <div>
              <span className="text-[11px] font-medium text-slate-500">VaultFactory</span>
              <input
                type="text"
                value={factory}
                onChange={(e) => setFactory(e.target.value)}
                className="mt-0.5 w-full rounded-lg border border-slate-200 bg-white px-2.5 py-1.5 font-mono text-[11px] text-slate-800"
              />
            </div>
            <div>
              <span className="text-[11px] font-medium text-slate-500">VaultRouter</span>
              <input
                type="text"
                value={router}
                onChange={(e) => setRouter(e.target.value)}
                className="mt-0.5 w-full rounded-lg border border-slate-200 bg-white px-2.5 py-1.5 font-mono text-[11px] text-slate-800"
              />
            </div>
            <div>
              <span className="text-[11px] font-medium text-slate-500">VaultLens</span>
              <input
                type="text"
                value={lens}
                onChange={(e) => setLens(e.target.value)}
                className="mt-0.5 w-full rounded-lg border border-slate-200 bg-white px-2.5 py-1.5 font-mono text-[11px] text-slate-800"
              />
            </div>
            <div>
              <span className="text-[11px] font-medium text-slate-500">
                Auto-Pilot USDC Vault (
                {settings.release === "v4"
                  ? "zlpUSDC"
                  : settings.release === "v3"
                  ? "fvMETA-USDC"
                  : "almMETA-USDC"}
                )
              </span>
              <input
                type="text"
                value={metaVault}
                onChange={(e) => setMetaVault(e.target.value)}
                className="mt-0.5 w-full rounded-lg border border-slate-200 bg-white px-2.5 py-1.5 font-mono text-[11px] text-slate-800"
              />
            </div>
            {(settings.release === "v4" || settings.release === "v3") && (
              <div>
                <span className="text-[11px] font-medium text-slate-500">
                  Dynamic ETH/BTC Vault (
                  {settings.release === "v4" ? "zlpETHBTC" : "fvMETA-ETHBTC"})
                </span>
                <input
                  type="text"
                  value={ethBtcMetaVault}
                  onChange={(e) => setEthBtcMetaVault(e.target.value)}
                  className="mt-0.5 w-full rounded-lg border border-slate-200 bg-white px-2.5 py-1.5 font-mono text-[11px] text-slate-800"
                />
              </div>
            )}
          </div>

          <div className="flex items-center justify-between text-[11px] text-slate-500">
            <span className="inline-flex items-center gap-1 font-medium">
              <Globe className="h-3.5 w-3.5 text-[#0052FF]" />
              Block: {latestBlock ? latestBlock.toString() : "—"} (
              {rpcLatencyMs !== null ? `${rpcLatencyMs}ms` : "—"})
            </span>
            <button
              type="button"
              onClick={handleReset}
              className="inline-flex items-center gap-1 font-semibold text-slate-500 hover:text-slate-900"
            >
              <RotateCcw className="h-3 w-3" /> Reset Defaults
            </button>
          </div>

          <button
            type="submit"
            className="w-full rounded-xl bg-[#0052FF] py-2.5 text-xs font-bold text-white shadow-md shadow-cobalt-600/20 hover:bg-[#003ECC]"
          >
            Save Connection Settings
          </button>
        </form>
      </div>
    </div>
  );
};
