import React from "react";

interface FreevertLogoProps {
  size?: "sm" | "md" | "lg";
  showSubtitle?: boolean;
  inverted?: boolean;
}

/**
 * Official ZLP (zlp.fi) wordmark lockup (`./zlp-wordmark.svg`), floating natively on Obsidian dark surfaces.
 */
export const FreevertLogo: React.FC<FreevertLogoProps> = ({
  size = "md",
  showSubtitle = false
}) => {
  const imgHeightClass = size === "sm" ? "h-7" : size === "lg" ? "h-10" : "h-8";

  return (
    <div className="inline-flex items-center gap-2.5 select-none">
      <div className="leading-none">
        <div className="flex items-center gap-2">
          <img
            src="./zlp-wordmark.svg"
            alt="ZLP.fi"
            className={`${imgHeightClass} w-auto shrink-0 drop-shadow-[0_0_16px_rgba(59,130,246,0.35)]`}
          />
          <span className="rounded-full border border-emerald-400/30 bg-emerald-500/15 px-2 py-0.5 text-[10px] font-extrabold uppercase tracking-wider text-emerald-300">
            0% Fee
          </span>
        </div>
        {showSubtitle && (
          <p className="mt-1 text-[11px] font-medium text-slate-400">
            Zero-Fee Autonomous Liquidity Protocol on Base
          </p>
        )}
      </div>
    </div>
  );
};

export const ZlpLogo = FreevertLogo;
