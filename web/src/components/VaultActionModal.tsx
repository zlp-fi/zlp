import React from "react";
import { BarChart3, X } from "lucide-react";
import { type VaultSummaryData, halfWidthToPct } from "../utils/format";
import { VaultActionPanel, type VaultActionHandlers } from "./VaultActionPanel";

interface VaultActionModalProps extends VaultActionHandlers {
  vault: VaultSummaryData;
  initialTab: "deposit" | "withdraw" | "keeper";
  isConnected: boolean;
  busyAction: string | null;
  onClose: () => void;
  onOpenDetailView?: (vault: VaultSummaryData) => void;
}

export const VaultActionModal: React.FC<VaultActionModalProps> = ({
  vault,
  initialTab,
  isConnected,
  busyAction,
  onClose,
  onOpenDetailView,
  ...handlers
}) => {
  return (
    <div className="fixed inset-0 z-50 flex items-center justify-center bg-slate-950/45 p-4 backdrop-blur-sm">
      <div
        role="dialog"
        aria-modal="true"
        aria-label={`${vault.symbol0}/${vault.symbol1} Vault Actions`}
        className="relative max-h-[92vh] w-full max-w-xl overflow-y-auto rounded-3xl border border-slate-200 bg-white p-6 text-slate-900 shadow-2xl"
      >
        {/* Header */}
        <div className="mb-4 flex items-center justify-between border-b border-slate-200 pb-4">
          <div>
            <h2 className="text-xl font-extrabold text-slate-950">
              {vault.symbol0} / {vault.symbol1}{" "}
              <span className="text-sm font-semibold text-cobalt-700">
                ({halfWidthToPct(vault.halfWidthTicks)})
              </span>
            </h2>
            <p className="text-xs text-slate-500">
              Immutable 0%-Fee Vault ·{" "}
              {vault.oracleTier === 0 ? "Tier 1 Chainlink + TWAP" : "Tier 2 Dual-TWAP"}
            </p>
          </div>
          <div className="flex items-center gap-2">
            {onOpenDetailView && (
              <button
                type="button"
                onClick={() => {
                  onClose();
                  onOpenDetailView(vault);
                }}
                className="inline-flex items-center gap-1.5 rounded-xl border border-cobalt-200 bg-cobalt-50 px-2.5 py-1.5 text-xs font-bold text-cobalt-700 hover:bg-cobalt-100"
              >
                <BarChart3 className="h-3.5 w-3.5" />
                Full Analytics
              </button>
            )}
            <button
              type="button"
              onClick={onClose}
              className="rounded-xl border border-slate-200 p-1.5 text-slate-500 hover:bg-slate-100 hover:text-slate-950"
            >
              <X className="h-5 w-5" />
            </button>
          </div>
        </div>

        <VaultActionPanel
          vault={vault}
          initialTab={initialTab}
          isConnected={isConnected}
          busyAction={busyAction}
          {...handlers}
        />
      </div>
    </div>
  );
};
