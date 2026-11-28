// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICLPool, ICLSwapCallback} from "./interfaces/IAeroCL.sol";
import {
    FeedConfig,
    IAutoCompoundVault,
    ICoreVault,
    IHarvestCallback,
    OracleTier,
    PositionState,
    StrategyParams,
    VaultDeploymentArgs
} from "./interfaces/IAeroALM.sol";

import {StrategyMathLib} from "./libraries/StrategyMathLib.sol";
import {OracleGuardLib} from "./libraries/OracleGuardLib.sol";

/// @title AutoCompoundVault
/// @notice Immutable, 0%-fee ERC-4626 wrapper over `CoreVault` shares (`Auto-Compound: ON`).
/// @dev Compounds `$AERO` into additional `CoreVault` shares via 3-class oracle-floor Dutch auction and
///      Value-Weighted 6h Linear Profit Unlock (sandwich-proof & dust-griefing-proof, INV-08).
contract AutoCompoundVault is ERC4626, ICLSwapCallback, IAutoCompoundVault {
    using SafeERC20 for IERC20;

    /*//////////////////////////////////////////////////////////////
                                CONSTANTS
    //////////////////////////////////////////////////////////////*/

    address public constant DEAD_ADDRESS = 0x000000000000000000000000000000000000dEaD;
    uint256 public constant override DEAD_SHARES = 1_000_000_000; // 1e9
    uint256 public constant MIN_INITIAL_DEPOSIT = 1_000_000_000_000; // 1e12 CoreVault shares
    uint256 public constant MIN_HARVEST_AERO = 1e15; // 0.001 AERO minimum manual harvest floor
    uint256 public constant PRE_DEPOSIT_HARVEST_MIN_USD_X18 = 2e18; // P5-H01/H02 Fix: $2.00 USD floor kills BTC satoshi DoS
    uint256 public constant PRE_DEPOSIT_HARVEST_FALLBACK_AERO = 5e18; // 5 AERO fallback on Tier-2 / stale feed
    uint32 public constant UNLOCK_DURATION = 21_600; // 6 hours linear profit unlock
    uint32 public constant HARVEST_AUCTION_DURATION = 900; // 15 minutes
    uint32 public constant HARVEST_AUCTION_EXPIRY = 1_800; // P5-M01 Fix: 30m expiry defeats $0.0005 pre-arming

    bytes32 private constant REENTRANCY_GUARD_SLOT =
        0xa7b8e1961fb157be90fb2df5b40812d9b7e2063db37a57f2d61f849d4b7d9401;
    bytes32 private constant EXPECTED_SWAP_POOL_SLOT =
        0xa7b8e1961fb157be90fb2df5b40812d9b7e2063db37a57f2d61f849d4b7d9402;

    /*//////////////////////////////////////////////////////////////
                                IMMUTABLES
    //////////////////////////////////////////////////////////////*/

    ICoreVault public immutable override CORE_VAULT;
    address public immutable override AERO;
    address public immutable WETH;
    address public immutable USDC;
    address public immutable AERO_WETH_POOL;
    address public immutable AERO_USDC_POOL;
    address public immutable POOL;
    address public immutable TOKEN0;
    address public immutable TOKEN1;
    uint8 public immutable DEC0;
    uint8 public immutable DEC1;
    address public immutable SEQUENCER_FEED;
    OracleTier public immutable ORACLE_TIER;
    address public immutable AERO_HOP_POOL;
    uint16 public immutable MAX_HARVEST_SLIPPAGE_BPS;

    FeedConfig internal _feed0;
    FeedConfig internal _feed1;
    FeedConfig internal _aeroFeed;
    FeedConfig internal _hopPartnerFeed;

    /*//////////////////////////////////////////////////////////////
                            MUTABLE STATE
    //////////////////////////////////////////////////////////////*/

    uint256 public override accountedCoreShares;
    uint256 public override lockedSharesRemaining;
    uint40 public override lastUnlockUpdate;
    uint40 public override unlockFinish;
    uint40 public override lastHarvestAt;
    uint40 public harvestAuctionStartedAt;

    /*//////////////////////////////////////////////////////////////
                                EVENTS
    //////////////////////////////////////////////////////////////*/

    event AeroHarvested(
        address indexed caller,
        address indexed solver,
        uint256 aeroSpent,
        uint256 coreSharesAdded,
        uint40 newUnlockFinish
    );
    event HarvestAuctionPoked(uint40 startedAt);

    /*//////////////////////////////////////////////////////////////
                                ERRORS
    //////////////////////////////////////////////////////////////*/

    error ReentrancyLocked();
    error CoreVaultLocked();
    error UnauthorizedSwapCallback(address caller);
    error InitialSeedMustUseDeposit();
    error InitialDepositTooSmall(uint256 provided, uint256 required);
    error HarvestBelowMinThreshold(uint256 availableAero, uint256 minRequired);
    error InsufficientCoreSharesOut(uint256 actualCoreShares, uint256 minCoreSharesOut);
    error InsufficientGasForPreHarvest();

    /*//////////////////////////////////////////////////////////////
                            TRANSIENT GUARDS
    //////////////////////////////////////////////////////////////*/

    modifier nonReentrant() {
        bool locked;
        assembly {
            locked := tload(REENTRANCY_GUARD_SLOT)
        }
        if (locked) revert ReentrancyLocked();
        assembly {
            tstore(REENTRANCY_GUARD_SLOT, 1)
        }
        _;
        assembly {
            tstore(REENTRANCY_GUARD_SLOT, 0)
        }
    }

    modifier checkCoreNotLocked() {
        if (CORE_VAULT.isLocked()) revert CoreVaultLocked();
        _;
    }

    modifier preDepositHarvestGuard() {
        bool locked;
        assembly {
            locked := tload(REENTRANCY_GUARD_SLOT)
        }
        if (!locked && totalSupply() > 0 && _meetsPreDepositHarvestThreshold(harvestableAero())) {
            if (gasleft() < 2_200_000) revert InsufficientGasForPreHarvest();
            // P5-M02, P6-A-M01 & P10-M02 Fix: settle CoreVault rewards directly WITHOUT bare try/catch
            // (CoreVault.claimRewards never reverts inside lockup; calling directly strictly enforces fail-closed
            // InsufficientGasForGaugeTape protection regardless of future governance clGaugeTapeGasLimit increases).
            CORE_VAULT.claimRewards(address(this));
            if (_meetsPreDepositHarvestThreshold(IERC20(AERO).balanceOf(address(this)))) {
                try this.harvestAero(address(0), "") {} catch (bytes memory reason) {
                    if (gasleft() < 250_000) revert InsufficientGasForPreHarvest();
                    // P5-A1-H02 & P5-M02 Fix: allow-list ONLY genuine oracle/threshold reverts; re-throw all manipulation/slippage reverts
                    if (!_isBenignPreHarvestRevert(reason)) {
                        assembly {
                            revert(add(reason, 32), mload(reason))
                        }
                    }
                }
            }
        }
        _;
    }

    function _meetsPreDepositHarvestThreshold(uint256 availAero) internal view returns (bool) {
        if (availAero < MIN_HARVEST_AERO) return false;
        if (ORACLE_TIER == OracleTier.TIER_1_DUAL_ORACLE) {
            // P9-F01 Fix: Chainlink -> AERO/WETH dual-TWAP fallback so preDepositHarvestGuard never degrades on stale AERO feed
            uint256 pAero = OracleGuardLib.tryReadAeroPriceFromVault(address(CORE_VAULT), _aeroFeed);
            if (pAero > 0) {
                return Math.mulDiv(availAero, pAero, 1e18) >= PRE_DEPOSIT_HARVEST_MIN_USD_X18;
            }
        }
        return availAero >= PRE_DEPOSIT_HARVEST_FALLBACK_AERO;
    }

    function _isBenignPreHarvestRevert(bytes memory reason) internal pure returns (bool) {
        if (reason.length < 4) return false;
        // Pass-6 F-02 Fix: fail closed on deposits when material wallet AERO cannot be harvested
        // (blocks Tier-2 TWAP-divergence & Tier-1 sequencer-grace AERO dilution; withdraw/redeem stay 100% open!)
        return bytes4(reason) == HarvestBelowMinThreshold.selector;
    }

    /*//////////////////////////////////////////////////////////////
                              CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    constructor(address coreVault, VaultDeploymentArgs memory args, string memory acName, string memory acSymbol)
        ERC20(acName, acSymbol)
        ERC4626(IERC20(coreVault))
    {
        CORE_VAULT = ICoreVault(coreVault);
        AERO = args.aero;
        WETH = args.weth;
        USDC = args.usdc;
        AERO_WETH_POOL = args.aeroWethPool;
        AERO_USDC_POOL = args.aeroUsdcPool;
        POOL = args.pool;
        TOKEN0 = ICLPool(args.pool).token0();
        TOKEN1 = ICLPool(args.pool).token1();
        DEC0 = IERC20Metadata(TOKEN0).decimals();
        DEC1 = IERC20Metadata(TOKEN1).decimals();
        SEQUENCER_FEED = args.sequencerUptimeFeed;
        ORACLE_TIER = args.oracleTier;
        AERO_HOP_POOL = args.params.aeroHopPool;
        MAX_HARVEST_SLIPPAGE_BPS = args.params.maxSlippageBps + 75;

        _feed0 = args.feed0;
        _feed1 = args.feed1;
        _aeroFeed = args.aeroFeed;
        _hopPartnerFeed = args.hopPartnerFeed;
    }

    /*//////////////////////////////////////////////////////////////
                            SWAP CALLBACK AUTH
    //////////////////////////////////////////////////////////////*/

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external override {
        address expectedPool;
        assembly {
            expectedPool := tload(EXPECTED_SWAP_POOL_SLOT)
        }
        if (msg.sender != expectedPool || expectedPool == address(0)) {
            revert UnauthorizedSwapCallback(msg.sender);
        }
        assembly {
            tstore(EXPECTED_SWAP_POOL_SLOT, 0)
        }
        address t0 = ICLPool(msg.sender).token0();
        address t1 = ICLPool(msg.sender).token1();
        if (amount0Delta > 0) {
            IERC20(t0).safeTransfer(msg.sender, uint256(amount0Delta));
        }
        if (amount1Delta > 0) {
            IERC20(t1).safeTransfer(msg.sender, uint256(amount1Delta));
        }
    }

    /*//////////////////////////////////////////////////////////////
            ERC-4626 ACCOUNTING & VALUE-WEIGHTED PROFIT UNLOCK
    //////////////////////////////////////////////////////////////*/

    function lockedProfitShares() public view override checkCoreNotLocked returns (uint256) {
        uint256 rem = lockedSharesRemaining;
        if (rem == 0 || block.timestamp >= unlockFinish) return 0;
        uint256 totalRemDur = unlockFinish - lastUnlockUpdate;
        if (totalRemDur == 0) return 0;
        return Math.mulDiv(rem, unlockFinish - block.timestamp, totalRemDur, Math.Rounding.Ceil);
    }

    function totalAssets() public view override(ERC4626, IERC4626) checkCoreNotLocked returns (uint256) {
        uint256 locked = lockedProfitShares();
        return accountedCoreShares > locked ? accountedCoreShares - locked : 0;
    }

    function _convertToShares(uint256 assets, Math.Rounding rounding) internal view override returns (uint256) {
        uint256 supply = totalSupply();
        if (supply == 0) {
            return assets >= MIN_INITIAL_DEPOSIT ? assets - DEAD_SHARES : 0;
        }
        return Math.mulDiv(assets, supply, totalAssets(), rounding);
    }

    function _convertToAssets(uint256 shares, Math.Rounding rounding) internal view override returns (uint256) {
        uint256 supply = totalSupply();
        if (supply == 0) return shares;
        return Math.mulDiv(shares, totalAssets(), supply, rounding);
    }

    /// @dev P13-H01 Fix: price deposits & mints against full `accountedCoreShares` (including vesting profit)
    ///      so new depositors / 6h snipers NEVER dilute existing LPs' pre-deposit compounded AERO, while
    ///      `withdraw`/`redeem`/`previewWithdraw`/`previewRedeem` remain strictly capped at unlocked `totalAssets()`.
    function previewDeposit(uint256 assets)
        public
        view
        override(ERC4626, IERC4626)
        checkCoreNotLocked
        returns (uint256)
    {
        uint256 supply = totalSupply();
        if (supply == 0) {
            return assets >= MIN_INITIAL_DEPOSIT ? assets - DEAD_SHARES : 0;
        }
        return Math.mulDiv(assets, supply, accountedCoreShares, Math.Rounding.Floor);
    }

    function previewMint(uint256 shares)
        public
        view
        override(ERC4626, IERC4626)
        checkCoreNotLocked
        returns (uint256)
    {
        uint256 supply = totalSupply();
        if (supply == 0) return shares + DEAD_SHARES;
        return Math.mulDiv(shares, accountedCoreShares, supply, Math.Rounding.Ceil);
    }

    function deposit(uint256 assets, address receiver)
        public
        override(ERC4626, IERC4626)
        preDepositHarvestGuard
        nonReentrant
        checkCoreNotLocked
        returns (uint256 shares)
    {
        if (totalSupply() == 0) {
            if (assets < MIN_INITIAL_DEPOSIT) {
                revert InitialDepositTooSmall(assets, MIN_INITIAL_DEPOSIT);
            }
            IERC20(asset()).safeTransferFrom(msg.sender, address(this), assets);
            accountedCoreShares += assets;
            shares = assets - DEAD_SHARES;
            _mint(DEAD_ADDRESS, DEAD_SHARES);
            _mint(receiver, shares);
            emit Deposit(msg.sender, receiver, assets, shares);
            return shares;
        }
        return super.deposit(assets, receiver);
    }

    function mint(uint256 shares, address receiver)
        public
        override(ERC4626, IERC4626)
        preDepositHarvestGuard
        nonReentrant
        checkCoreNotLocked
        returns (uint256 assets)
    {
        if (totalSupply() == 0) revert InitialSeedMustUseDeposit();
        return super.mint(shares, receiver);
    }

    function withdraw(uint256 assets, address receiver, address owner)
        public
        override(ERC4626, IERC4626)
        nonReentrant
        checkCoreNotLocked
        returns (uint256 shares)
    {
        return super.withdraw(assets, receiver, owner);
    }

    function redeem(uint256 shares, address receiver, address owner)
        public
        override(ERC4626, IERC4626)
        nonReentrant
        checkCoreNotLocked
        returns (uint256 assets)
    {
        return super.redeem(shares, receiver, owner);
    }

    function _deposit(address caller, address receiver, uint256 assets, uint256 shares) internal override {
        _syncProfitUnlock();
        IERC20(asset()).safeTransferFrom(caller, address(this), assets);
        accountedCoreShares += assets;
        _mint(receiver, shares);
        emit Deposit(caller, receiver, assets, shares);
    }

    function _withdraw(address caller, address receiver, address owner, uint256 assets, uint256 shares)
        internal
        override
    {
        _syncProfitUnlock();
        if (caller != owner) {
            _spendAllowance(owner, caller, shares);
        }
        _burn(owner, shares);
        accountedCoreShares -= assets;
        IERC20(asset()).safeTransfer(receiver, assets);
        emit Withdraw(caller, receiver, owner, assets, shares);
    }

    function _syncProfitUnlock() internal {
        uint256 currentLocked = lockedProfitShares();
        lockedSharesRemaining = currentLocked;
        lastUnlockUpdate = uint40(block.timestamp);
        if (currentLocked == 0) {
            unlockFinish = uint40(block.timestamp);
        }
    }

    /*//////////////////////////////////////////////////////////////
            AERO HARVEST & COMPOUND ENGINE (3-CLASS + AUCTION)
    //////////////////////////////////////////////////////////////*/

    function harvestableAero() public view override returns (uint256) {
        return IERC20(AERO).balanceOf(address(this)) + CORE_VAULT.pendingAero(address(this));
    }

    function pokeHarvestAuction() external {
        uint256 avail = harvestableAero();
        // P5-M01 Fix: require meaningful harvestable value (>= $2 USD / 5 AERO) before arming & allow re-arm after 30m expiry
        if (!_meetsPreDepositHarvestThreshold(avail)) {
            revert HarvestBelowMinThreshold(avail, PRE_DEPOSIT_HARVEST_FALLBACK_AERO);
        }
        if (
            harvestAuctionStartedAt == 0
                || block.timestamp > uint256(harvestAuctionStartedAt) + HARVEST_AUCTION_EXPIRY
        ) {
            harvestAuctionStartedAt = uint40(block.timestamp);
            emit HarvestAuctionPoked(harvestAuctionStartedAt);
        }
    }

    function currentHarvestSlippageBps() public view returns (uint16 slippageBps) {
        // M-04(R2) & P5-M01 Fix: external solver Dutch auction starts at 15 bps and expires back to 15 bps after 30m
        uint16 startBps = MAX_HARVEST_SLIPPAGE_BPS < 15 ? MAX_HARVEST_SLIPPAGE_BPS : 15;
        if (harvestAuctionStartedAt == 0 || block.timestamp <= harvestAuctionStartedAt) {
            return startBps;
        }
        uint256 elapsed = block.timestamp - harvestAuctionStartedAt;
        if (elapsed > HARVEST_AUCTION_EXPIRY) return startBps;
        if (elapsed >= HARVEST_AUCTION_DURATION) return MAX_HARVEST_SLIPPAGE_BPS;

        uint256 extra = Math.mulDiv(
            uint256(MAX_HARVEST_SLIPPAGE_BPS - startBps), elapsed, HARVEST_AUCTION_DURATION
        );
        return uint16(startBps + extra);
    }

    function quoteMinCoreSharesOut(uint256 aeroAmount)
        public
        view
        override
        checkCoreNotLocked
        returns (uint256 minCoreSharesOut, uint16 auctionSlippageBps)
    {
        uint256 coreSupply = CORE_VAULT.totalSupply();

        uint256 fairShares = OracleGuardLib.quoteFairCoreSharesForAero(
            aeroAmount,
            coreSupply,
            address(CORE_VAULT),
            POOL,
            TOKEN0,
            TOKEN1,
            DEC0,
            DEC1,
            AERO,
            ORACLE_TIER,
            _feed0,
            _feed1,
            _aeroFeed,
            SEQUENCER_FEED,
            AERO_HOP_POOL,
            _hopPartnerFeed
        );

        auctionSlippageBps = currentHarvestSlippageBps();
        minCoreSharesOut = Math.mulDiv(fairShares, 10_000 - uint256(auctionSlippageBps), 10_000);
    }

    function harvestAero(address solver, bytes calldata solverData)
        external
        override
        nonReentrant
        checkCoreNotLocked
        returns (uint256 aeroSpent, uint256 coreSharesAdded)
    {
        if (totalSupply() == 0) revert InsufficientCoreSharesOut(0, 1);
        _syncProfitUnlock();

        try CORE_VAULT.pokeFees() {} catch {}
        (uint128 u0, bool l0) = OracleGuardLib.readStreamCommitSnapshot(address(CORE_VAULT));
        CORE_VAULT.claimRewards(address(this));
        aeroSpent = IERC20(AERO).balanceOf(address(this));
        if (aeroSpent < MIN_HARVEST_AERO) {
            // P11-M01 Fix: if claimRewards committed a 6h locked stream or cleared stale hadLockedDeposit,
            // return (0, 0) cleanly so the CoreVault stream state change is NOT rolled back!
            (uint128 u1, bool l1) = OracleGuardLib.readStreamCommitSnapshot(address(CORE_VAULT));
            if (u1 > u0 || (l0 && !l1)) {
                harvestAuctionStartedAt = 0;
                return (0, 0);
            }
            revert HarvestBelowMinThreshold(aeroSpent, MIN_HARVEST_AERO);
        }

        (uint256 minCoreSharesOut, uint16 auctionBps) = quoteMinCoreSharesOut(aeroSpent);
        if (solver == address(0)) {
            // P6-A-H01 Fix: tightened on-chain self-compound floor (200 bps USDC/AERO direct, 250 bps WETH/hop)
            // paired with strict pre- & post-swap 5m TWAP guards in _swapExactIn (defeats atomic MEV sandwich!).
            uint16 selfBps = (TOKEN0 == AERO || TOKEN1 == AERO || TOKEN0 == USDC || TOKEN1 == USDC) ? 200 : 250;
            if (selfBps > auctionBps) {
                minCoreSharesOut = Math.mulDiv(minCoreSharesOut, 10_000 - uint256(selfBps), 10_000 - uint256(auctionBps));
            }
        }
        if (minCoreSharesOut == 0) revert InsufficientCoreSharesOut(0, 1);

        uint256 coreBalBefore = IERC20(address(CORE_VAULT)).balanceOf(address(this));

        if (solver != address(0)) {
            IERC20(AERO).safeTransfer(solver, aeroSpent);
            IHarvestCallback(solver).onHarvestCallback(AERO, aeroSpent, minCoreSharesOut, solverData);
        } else {
            _selfCompoundOnChain(aeroSpent);
        }

        uint256 coreBalAfter = IERC20(address(CORE_VAULT)).balanceOf(address(this));
        coreSharesAdded = coreBalAfter - coreBalBefore;
        if (coreSharesAdded < minCoreSharesOut) {
            revert InsufficientCoreSharesOut(coreSharesAdded, minCoreSharesOut);
        }

        // Value-Weighted 6h Profit Unlock (INV-08 + L-01-R2 Fix: floor division blocks +1s/dust griefing)
        uint256 remLocked = lockedSharesRemaining; // already synced at start of tx
        uint256 remDur = unlockFinish > block.timestamp ? uint256(unlockFinish - block.timestamp) : 0;
        uint256 newLocked = remLocked + coreSharesAdded;
        uint256 newDur = (remLocked * remDur + coreSharesAdded * uint256(UNLOCK_DURATION)) / newLocked;
        if (newDur == 0) newDur = 1;
        if (newDur > UNLOCK_DURATION) newDur = UNLOCK_DURATION;

        accountedCoreShares += coreSharesAdded;
        lockedSharesRemaining = newLocked;
        lastUnlockUpdate = uint40(block.timestamp);
        unlockFinish = uint40(block.timestamp + newDur);
        lastHarvestAt = uint40(block.timestamp);
        harvestAuctionStartedAt = 0;

        emit AeroHarvested(msg.sender, solver, aeroSpent, coreSharesAdded, unlockFinish);
    }

    /*//////////////////////////////////////////////////////////////
            BUILT-IN PERMISSIONLESS ON-CHAIN SELF-COMPOUNDER
    //////////////////////////////////////////////////////////////*/

    function _selfCompoundOnChain(uint256 aeroAmount) internal {
        // Step 1: Convert AERO into one of CoreVault's underlying tokens (1b: prioritize AERO_WETH_POOL 12-38x deeper than AERO_USDC_POOL)
        if (TOKEN0 != AERO && TOKEN1 != AERO) {
            if (AERO_WETH_POOL != address(0) && (TOKEN0 == WETH || TOKEN1 == WETH)) {
                _swapExactIn(AERO_WETH_POOL, AERO, aeroAmount, 80);
            } else if (AERO_USDC_POOL != address(0) && (TOKEN0 == USDC || TOKEN1 == USDC)) {
                _swapExactIn(AERO_USDC_POOL, AERO, aeroAmount, 80);
            } else if (AERO_HOP_POOL != address(0)) {
                address h0 = ICLPool(AERO_HOP_POOL).token0();
                address h1 = ICLPool(AERO_HOP_POOL).token1();
                if (h0 == AERO || h1 == AERO) {
                    _swapExactIn(AERO_HOP_POOL, AERO, aeroAmount, 80);
                } else if (h0 == WETH || h1 == WETH) {
                    uint256 wethOut = _swapExactIn(AERO_WETH_POOL, AERO, aeroAmount, 80);
                    _swapExactIn(AERO_HOP_POOL, WETH, wethOut, 80);
                } else if (h0 == USDC || h1 == USDC) {
                    uint256 usdcOut = _swapExactIn(AERO_USDC_POOL, AERO, aeroAmount, 80);
                    _swapExactIn(AERO_HOP_POOL, USDC, usdcOut, 80);
                }
            }
        }

        // Step 2: Split available (TOKEN0, TOKEN1) to match CoreVault's current 4-bucket ratio
        // P5-A1-H02 & P9-F02 Fix: evaluate buckets with roundUp = true AND exact L=1 per-bucket Ceil reserves (min0, min1),
        // with one boundary-tick re-check if swapping the minority leg moved sqrtP inward leaving >2% imbalance.
        uint160 prevSqrt;
        for (uint8 pass = 0; pass < 2; ++pass) {
            (bool zeroForOne, uint256 swapIn, uint160 sqrtP) = OracleGuardLib.computeAutoCompoundSwap(
                address(CORE_VAULT),
                POOL,
                IERC20(TOKEN0).balanceOf(address(this)),
                IERC20(TOKEN1).balanceOf(address(this)),
                pass == 1
            );
            if ((pass == 1 && sqrtP == prevSqrt) || swapIn == 0) break;
            prevSqrt = sqrtP;
            _swapExactIn(POOL, zeroForOne ? TOKEN0 : TOKEN1, swapIn, 50);
        }

        // Step 3: Deposit into CoreVault
        uint256 bal0 = IERC20(TOKEN0).balanceOf(address(this));
        uint256 bal1 = IERC20(TOKEN1).balanceOf(address(this));
        if (bal0 > 0) IERC20(TOKEN0).forceApprove(address(CORE_VAULT), bal0);
        if (bal1 > 0) IERC20(TOKEN1).forceApprove(address(CORE_VAULT), bal1);
        CORE_VAULT.deposit(bal0, bal1, 0, address(this));
        if (bal0 > 0) IERC20(TOKEN0).forceApprove(address(CORE_VAULT), 0);
        if (bal1 > 0) IERC20(TOKEN1).forceApprove(address(CORE_VAULT), 0);
    }

    function _swapExactIn(address pool, address tokenIn, uint256 amountIn, uint16 maxTwapDiff)
        internal
        returns (uint256 amountOut)
    {
        if (amountIn == 0) return 0;
        // P6-A-H01 Fix: enforce strict 5m TWAP spot-manipulation guard BEFORE and AFTER every self-compound swap
        OracleGuardLib.requireSpotWithinTwap5m(pool, maxTwapDiff);

        address t0 = ICLPool(pool).token0();
        address t1 = ICLPool(pool).token1();
        bool zeroForOne = (tokenIn == t0);
        address tokenOut = zeroForOne ? t1 : t0;

        uint256 balBefore = IERC20(tokenOut).balanceOf(address(this));
        assembly {
            tstore(EXPECTED_SWAP_POOL_SLOT, pool)
        }
        uint160 priceLimit =
            zeroForOne ? StrategyMathLib.MIN_SQRT_RATIO + 1 : StrategyMathLib.MAX_SQRT_RATIO - 1;
        ICLPool(pool).swap(address(this), zeroForOne, int256(amountIn), priceLimit, "");
        address leftover;
        assembly {
            leftover := tload(EXPECTED_SWAP_POOL_SLOT)
        }
        if (leftover != address(0)) revert UnauthorizedSwapCallback(pool);

        OracleGuardLib.requireSpotWithinTwap5m(pool, maxTwapDiff);

        amountOut = IERC20(tokenOut).balanceOf(address(this)) - balBefore;
    }
}
