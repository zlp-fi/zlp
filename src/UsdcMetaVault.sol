// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICLPool, ICLSwapCallback} from "./interfaces/IAeroCL.sol";
import {FeedConfig, ICoreVault, IVaultFactory} from "./interfaces/IAeroALM.sol";
import {OracleGuardLib} from "./libraries/OracleGuardLib.sol";
import {VolOracleLib} from "./libraries/VolOracleLib.sol";
import {MetaVaultTelemetryLib} from "./libraries/MetaVaultTelemetryLib.sol";
import {MetaVaultExecLib} from "./libraries/MetaVaultExecLib.sol";

/// @title UsdcMetaVault
/// @notice 100% Immutable, ownerless, 0%-fee Freevert v3 Dynamic USDC Meta-Vault (`fvMETA-USDC`).
/// @dev Allocates 100% of capital into the single highest Net-of-LVR (`Live_APR - LVR(EWMA24)`)
///      5-slot USDC-cushioned AeroALM `CoreVault` universe:
///      0: ETH/USDC CL100 Tight (+/-3.0%, pairGroup 1)
///      1: ETH/USDC CL50  Tight (+/-3.0%, pairGroup 1)
///      2: BTC/USDC CL100 Tight (+/-3.0%, pairGroup 2)
///      3: BTC/USDC CL50  Tight (+/-3.0%, pairGroup 2)
///      4: BTC/USDC CL50  Wide Bunker (+/-40.0%, pairGroup 2, ~13x lower LVR crash/winter shelter)
contract UsdcMetaVault is ERC20, ICLSwapCallback {
    using SafeERC20 for IERC20;

    /*//////////////////////////////////////////////////////////////
                                CONSTANTS
    //////////////////////////////////////////////////////////////*/

    uint8 public constant VAULT_COUNT = 5;
    address public constant DEAD_ADDRESS = 0x000000000000000000000000000000000000dEaD;

    uint256 public constant INITIAL_SHARES_PER_USDC_RAW = 1e12; // 1.000000 USDC (1e6) => 1.0e18 fvMETA-USDC shares
    uint256 public constant DEAD_SHARES = 1e15; // $0.001 USDC permanently locked at genesis (INV-01)
    uint256 public constant MIN_INITIAL_USDC = 100_000; // $0.10 USDC minimum genesis seed
    uint256 public constant MIN_ROTATION_TVL_USD_X18 = 1e17; // $0.10 minimum TVL to rotate
    uint256 public constant MIN_COMPOUND_AERO = 1e15; // 0.001 AERO
    uint256 public constant PRE_DEPOSIT_COMPOUND_MIN_USD_X18 = 2e18; // $2.00 BTC-safe pre-deposit floor

    uint32 public constant UNLOCK_DURATION = 21_600; // 6h linear vest on compounded AERO profit (INV-08)
    uint32 public constant TWIN_HOP_COOLDOWN = 900; // 15m for $0-swap same-pair same-width hops
    uint32 public constant WIDTH_HOP_COOLDOWN = 86_400; // 24h anti-churn cooldown for BTC Tight <-> Wide Bunker
    uint32 public constant CROSS_HOP_COOLDOWN = 86_400; // 24h anti-churn cooldown for ETH <-> BTC hops
    uint32 public constant DEAD_GAUGE_COOLDOWN = 1_800; // 30m emergency fast-track if active gross < 30%

    int256 public constant TWIN_HURDLE_NET_BPS = 1_500; // +15.0% Net-of-LVR advantage for twin hop
    int256 public constant WIDTH_HURDLE_NET_BPS = 4_000; // +40.0% Net-of-LVR advantage for BTC Tight <-> Wide
    int256 public constant CROSS_HURDLE_NET_BPS = 8_000; // +80.0% Net-of-LVR advantage for cross-asset hop

    uint64 public constant INITIAL_ETH_VAR_BPS = 3_600; // 60% annualized ETH vol genesis prior
    uint64 public constant INITIAL_BTC_VAR_BPS = 2_025; // 45% annualized BTC vol genesis prior

    bytes32 private constant REENTRANCY_GUARD_SLOT =
        0x91e3a764c3d5910b6819a33d78e02f491ab6f23c1b849e72f38471c5a4d2c901;
    bytes32 private constant EXPECTED_SWAP_POOL_SLOT =
        0x91e3a764c3d5910b6819a33d78e02f491ab6f23c1b849e72f38471c5a4d2c902;

    /*//////////////////////////////////////////////////////////////
                                IMMUTABLES
    //////////////////////////////////////////////////////////////*/

    IVaultFactory public immutable FACTORY;
    address public immutable ROUTER;
    address public immutable CL_FACTORY;
    address public immutable GAUGE_FACTORY;

    address public immutable USDC;
    address public immutable WETH;
    address public immutable CBBTC;
    address public immutable AERO;

    address public immutable BRIDGE_WETH_USDC;
    address public immutable BRIDGE_USDC_CBBTC;
    address public immutable BRIDGE_WETH_CBBTC;
    address public immutable BRIDGE_WETH_CBBTC_ALT;
    address public immutable AERO_WETH_POOL;
    address public immutable SEQUENCER_FEED;

    address public immutable VAULT_0; // ETH/USDC CL100 Tight
    address public immutable VAULT_1; // ETH/USDC CL50  Tight
    address public immutable VAULT_2; // BTC/USDC CL100 Tight
    address public immutable VAULT_3; // BTC/USDC CL50  Tight
    address public immutable VAULT_4; // BTC/USDC CL50  Wide Bunker (+/-40%)

    FeedConfig internal _feedEth;
    FeedConfig internal _feedBtc;
    FeedConfig internal _feedUsdc;
    FeedConfig internal _feedAero;

    /*//////////////////////////////////////////////////////////////
                                STATE
    //////////////////////////////////////////////////////////////*/

    uint8 public activeIndex;
    uint40 public lastRotationAt;
    uint40 public lastRegimeRotationAt;
    uint32 public totalRotations;

    uint256 public accountedCoreShares;
    uint256 public settledCoreShares;
    uint256 public pendingSettledCoreShares;
    uint256 public settled18hCoreShares;
    uint256 public pending18hCoreShares;
    uint256 public lockedCoreSharesRemaining;
    uint40 public lastUnlockUpdate;
    uint40 public unlockFinish;
    uint40 public pendingSettledAt;
    uint40 public pending18hAt;
    uint40 public constant SETTLE_EXCLUSION_WINDOW = 2_700; // 45m (3/4 of 1h tape subwindows)
    uint40 public constant SETTLE_24H_WINDOW = 64_800; // 18h (3/4 of 24h tape subwindows)

    uint256 public cumulativeAeroCompounded;
    mapping(address => uint256) public sameBlockDepositBlock;
    mapping(address => uint256) public sameBlockDepositShares;

    // v3 Pillar 1: 2 packed 32-byte EWMA24 realized-variance oracle slots (with 6x4h CLPoolTape backfill)
    VolOracleLib.AssetVolState public ethVolState;
    VolOracleLib.AssetVolState public btcVolState;

    /*//////////////////////////////////////////////////////////////
                            SNAPSHOT STRUCT
    //////////////////////////////////////////////////////////////*/

    struct MetaVaultSnapshot {
        uint8 activeIndex;
        address activeCoreVault;
        uint8 activePairGroup;
        uint256 totalSupply;
        uint256 accountedCoreShares;
        uint256 unlockedCoreShares;
        uint256 lockedProfitCoreShares;
        uint256 tvlUsdX18;
        uint256 sharePriceUsdcX18;
        uint256 currentLiveAprBps;
        int256 currentNetAprBps;
        uint256[5] candidateVaultsAprBps;
        uint256[5] candidateVaultsLvrBps;
        int256[5] candidateVaultsNetAprBps;
        bool[5] candidateEligible;
        address[5] candidateCoreVaults;
        uint64 ethEwmaVarBps;
        uint64 btcEwmaVarBps;
        uint40 ethVolUpdatedAt;
        uint40 btcVolUpdatedAt;
        bool canRotateNow;
        uint8 recommendedTargetIndex;
        string rotationReason;
        uint40 lastRotationAt;
        uint32 totalRotations;
        uint256 cumulativeAeroCompounded;
        uint256 pendingAero;
        uint256 userMetaShares;
        uint256 userValueUsdcX18;
        uint256 userWalletUsdc;
    }

    struct InitParams {
        address factory;
        address router;
        address bridgeWethUsdc;
        address bridgeUsdcCbBtc;
        address bridgeWethCbBtc;
        address bridgeWethCbBtcAlt; // Optional secondary ETH/BTC twin (e.g. CL10 alongside CL1)
        address aeroWethPool;
        address[5] candidateCoreVaults;
        uint8 initialActiveIndex;
    }

    /*//////////////////////////////////////////////////////////////
                                EVENTS
    //////////////////////////////////////////////////////////////*/

    event MetaDeposit(
        address indexed sender,
        address indexed receiver,
        uint8 indexed activeIdx,
        uint256 usdcIn,
        uint256 metaSharesOut,
        uint256 coreSharesAdded
    );

    event MetaWithdraw(
        address indexed sender,
        address indexed receiver,
        uint8 indexed activeIdx,
        uint256 metaSharesBurned,
        uint256 usdcOut
    );

    event MetaEmergencyWithdraw(
        address indexed sender,
        address indexed receiver,
        uint8 indexed activeIdx,
        uint256 metaSharesBurned,
        address token0,
        uint256 amount0,
        address token1,
        uint256 amount1
    );

    event MetaRotated(
        uint8 indexed fromIndex,
        uint8 indexed toIndex,
        address indexed caller,
        int256 fromNetAprBps,
        int256 toNetAprBps,
        uint256 aeroCompounded,
        uint256 navAfterUsdX18
    );

    event MetaAeroCompounded(
        address indexed caller,
        uint8 indexed activeIdx,
        uint256 aeroSpent,
        uint256 coreSharesAdded
    );

    event VolatilityUpdated(uint64 ethVarBps, int24 ethTick, uint64 btcVarBps, int24 btcTick);

    /*//////////////////////////////////////////////////////////////
                                ERRORS
    //////////////////////////////////////////////////////////////*/

    error InvalidConfiguration();
    error InvalidReceiver();
    error ReentrancyLocked();
    error UnderlyingVaultLocked();
    error UnauthorizedSwapCallback(address caller);
    error ZeroAmount();
    error InitialDepositTooSmall(uint256 provided, uint256 minRequired);
    error InsufficientMetaSharesOut(uint256 actual, uint256 minRequired);
    error InsufficientUsdcOut(uint256 actual, uint256 minRequired);
    error InvalidTargetIndex(uint8 targetIndex);
    error RotationNotEligible(string reason);
    error NothingToCompound(uint256 availableAero);

    /*//////////////////////////////////////////////////////////////
                                MODIFIERS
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

    modifier checkVaultsUnlocked() {
        _requireAllVaultsUnlocked();
        _;
    }

    /*//////////////////////////////////////////////////////////////
                              CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    constructor(InitParams memory init) ERC20("Freevert Dynamic USDC Meta-Vault", "fvMETA-USDC") {
        if (
            init.factory == address(0) || init.router == address(0) || init.bridgeWethUsdc == address(0)
                || init.bridgeUsdcCbBtc == address(0) || init.bridgeWethCbBtc == address(0)
                || init.aeroWethPool == address(0) || init.initialActiveIndex >= VAULT_COUNT
        ) {
            revert InvalidConfiguration();
        }

        IVaultFactory vf = IVaultFactory(init.factory);
        FACTORY = vf;
        ROUTER = init.router;
        CL_FACTORY = vf.CL_FACTORY();
        GAUGE_FACTORY = vf.GAUGE_FACTORY();
        AERO = vf.AERO();
        WETH = vf.WETH();
        SEQUENCER_FEED = vf.SEQUENCER_UPTIME_FEED();

        BRIDGE_WETH_USDC = init.bridgeWethUsdc;
        BRIDGE_USDC_CBBTC = init.bridgeUsdcCbBtc;
        BRIDGE_WETH_CBBTC = init.bridgeWethCbBtc;
        BRIDGE_WETH_CBBTC_ALT = init.bridgeWethCbBtcAlt;
        AERO_WETH_POOL = init.aeroWethPool;

        for (uint8 i = 0; i < VAULT_COUNT; ++i) {
            address cand = init.candidateCoreVaults[i];
            if (cand == address(0) || !vf.isVault(cand) || vf.coreVaultForAuto(cand) != address(0)) {
                revert InvalidConfiguration();
            }
            for (uint8 j = 0; j < i; ++j) {
                if (cand == init.candidateCoreVaults[j]) revert InvalidConfiguration();
            }
        }

        VAULT_0 = init.candidateCoreVaults[0];
        VAULT_1 = init.candidateCoreVaults[1];
        VAULT_2 = init.candidateCoreVaults[2];
        VAULT_3 = init.candidateCoreVaults[3];
        VAULT_4 = init.candidateCoreVaults[4];

        address v0t0 = ICoreVault(VAULT_0).TOKEN0();
        address v0t1 = ICoreVault(VAULT_0).TOKEN1();
        if (v0t0 != WETH && v0t1 != WETH) revert InvalidConfiguration();
        USDC = v0t0 == WETH ? v0t1 : v0t0;

        if (!_vaultMatchesPair(VAULT_1, WETH, USDC)) revert InvalidConfiguration();

        address v2t0 = ICoreVault(VAULT_2).TOKEN0();
        address v2t1 = ICoreVault(VAULT_2).TOKEN1();
        if (v2t0 != USDC && v2t1 != USDC) revert InvalidConfiguration();
        CBBTC = v2t0 == USDC ? v2t1 : v2t0;

        if (!_vaultMatchesPair(VAULT_3, CBBTC, USDC) || !_vaultMatchesPair(VAULT_4, CBBTC, USDC)) {
            revert InvalidConfiguration();
        }
        // Slot 4 must be a genuine Wide Volatility Bunker (>= +/-10%, canonical +/-40% = 4_000t)
        if (ICoreVault(VAULT_4).strategyParams().halfWidthTicks < 1_000) {
            revert InvalidConfiguration();
        }

        if (IERC20Metadata(USDC).decimals() != 6 || IERC20Metadata(CBBTC).decimals() != 8) {
            revert InvalidConfiguration();
        }
        if (
            !_poolMatchesPair(BRIDGE_WETH_USDC, WETH, USDC) || !_poolMatchesPair(BRIDGE_USDC_CBBTC, USDC, CBBTC)
                || !_poolMatchesPair(BRIDGE_WETH_CBBTC, WETH, CBBTC) || !_poolMatchesPair(AERO_WETH_POOL, AERO, WETH)
        ) {
            revert InvalidConfiguration();
        }
        if (BRIDGE_WETH_CBBTC_ALT != address(0) && !_poolMatchesPair(BRIDGE_WETH_CBBTC_ALT, WETH, CBBTC)) {
            revert InvalidConfiguration();
        }

        _feedEth = vf.canonicalFeeds(WETH);
        _feedBtc = vf.canonicalFeeds(CBBTC);
        _feedUsdc = vf.canonicalFeeds(USDC);
        _feedAero = vf.canonicalFeeds(AERO);

        activeIndex = init.initialActiveIndex;
        lastRotationAt = uint40(block.timestamp);
        lastRegimeRotationAt = uint40(block.timestamp);

        ethVolState = VolOracleLib.AssetVolState({
            ewmaAnnVarBps: INITIAL_ETH_VAR_BPS,
            lastTick: _readSeedTick(BRIDGE_WETH_USDC),
            lastUpdatedAt: uint40(block.timestamp)
        });
        btcVolState = VolOracleLib.AssetVolState({
            ewmaAnnVarBps: INITIAL_BTC_VAR_BPS,
            lastTick: _readSeedTick(BRIDGE_USDC_CBBTC),
            lastUpdatedAt: uint40(block.timestamp)
        });
    }

    function _readSeedTick(address pool) internal view returns (int24 tick) {
        (bool ok, int24 twap5m) = OracleGuardLib.tryConsultTwapTick(pool, 300);
        if (ok) return twap5m;
        (, tick,,,,) = ICLPool(pool).slot0();
    }

    function _vaultMatchesPair(address vault, address a, address b) internal view returns (bool) {
        address t0 = ICoreVault(vault).TOKEN0();
        address t1 = ICoreVault(vault).TOKEN1();
        return (t0 == a && t1 == b) || (t0 == b && t1 == a);
    }

    function _poolMatchesPair(address pool, address a, address b) internal view returns (bool) {
        address t0 = ICLPool(pool).token0();
        address t1 = ICLPool(pool).token1();
        return (t0 == a && t1 == b) || (t0 == b && t1 == a);
    }

    /*//////////////////////////////////////////////////////////////
                        SWAP CALLBACK AUTH (EIP-1153)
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
        if (amount0Delta > 0) {
            IERC20(ICLPool(msg.sender).token0()).safeTransfer(msg.sender, uint256(amount0Delta));
        }
        if (amount1Delta > 0) {
            IERC20(ICLPool(msg.sender).token1()).safeTransfer(msg.sender, uint256(amount1Delta));
        }
    }

    /*//////////////////////////////////////////////////////////////
                        CANDIDATE & SHARE VIEWS
    //////////////////////////////////////////////////////////////*/

    function coreVaultAt(uint8 index) public view returns (address) {
        if (index == 0) return VAULT_0;
        if (index == 1) return VAULT_1;
        if (index == 2) return VAULT_2;
        if (index == 3) return VAULT_3;
        if (index == 4) return VAULT_4;
        revert InvalidTargetIndex(index);
    }

    function pairGroupOf(uint8 index) public pure returns (uint8) {
        if (index <= 1) return 1;
        if (index <= 4) return 2;
        revert InvalidTargetIndex(index);
    }

    function activeCoreVault() public view returns (address) {
        return coreVaultAt(activeIndex);
    }

    function activeSupply() public view returns (uint256) {
        uint256 s = totalSupply();
        uint256 dead = balanceOf(DEAD_ADDRESS);
        return s > dead ? s - dead : 0;
    }

    function lockedProfitCoreShares() public view returns (uint256) {
        uint256 rem = lockedCoreSharesRemaining;
        if (rem == 0 || block.timestamp >= unlockFinish) return 0;
        uint256 dur = unlockFinish - lastUnlockUpdate;
        if (dur == 0) return 0;
        return Math.mulDiv(rem, unlockFinish - block.timestamp, dur, Math.Rounding.Ceil);
    }

    function unlockedCoreShares() public view returns (uint256) {
        uint256 locked = lockedProfitCoreShares();
        return accountedCoreShares > locked ? accountedCoreShares - locked : 0;
    }

    /*//////////////////////////////////////////////////////////////
                    PERMISSIONLESS EWMA24 VOLATILITY POKE
    //////////////////////////////////////////////////////////////*/

    function pokeVolatility() external nonReentrant returns (bool ethUpdated, bool btcUpdated) {
        return _tryUpdateVolatility();
    }

    function _tryUpdateVolatility() internal returns (bool ethUpdated, bool btcUpdated) {
        VolOracleLib.AssetVolState memory nextEth;
        VolOracleLib.AssetVolState memory nextBtc;
        (nextEth, ethUpdated) = VolOracleLib.computeUpdatedVolState(
            ethVolState,
            CL_FACTORY,
            BRIDGE_WETH_USDC,
            SEQUENCER_FEED,
            _feedEth,
            _feedUsdc,
            WETH,
            VolOracleLib.EWMA24_ALPHA_1H_BPS,
            VolOracleLib.MIN_USD_PAIR_VAR_BPS
        );
        (nextBtc, btcUpdated) = VolOracleLib.computeUpdatedVolState(
            btcVolState,
            CL_FACTORY,
            BRIDGE_USDC_CBBTC,
            SEQUENCER_FEED,
            _feedBtc,
            _feedUsdc,
            CBBTC,
            VolOracleLib.EWMA24_ALPHA_1H_BPS,
            VolOracleLib.MIN_USD_PAIR_VAR_BPS
        );
        if (ethUpdated) ethVolState = nextEth;
        if (btcUpdated) btcVolState = nextBtc;
        if (ethUpdated || btcUpdated) {
            emit VolatilityUpdated(
                ethVolState.ewmaAnnVarBps, ethVolState.lastTick, btcVolState.ewmaAnnVarBps, btcVolState.lastTick
            );
        }
    }

    function _previewVolStates()
        internal
        view
        returns (VolOracleLib.AssetVolState memory ethV, VolOracleLib.AssetVolState memory btcV)
    {
        (ethV,) = VolOracleLib.computeUpdatedVolState(
            ethVolState,
            CL_FACTORY,
            BRIDGE_WETH_USDC,
            SEQUENCER_FEED,
            _feedEth,
            _feedUsdc,
            WETH,
            VolOracleLib.EWMA24_ALPHA_1H_BPS,
            VolOracleLib.MIN_USD_PAIR_VAR_BPS
        );
        (btcV,) = VolOracleLib.computeUpdatedVolState(
            btcVolState,
            CL_FACTORY,
            BRIDGE_USDC_CBBTC,
            SEQUENCER_FEED,
            _feedBtc,
            _feedUsdc,
            CBBTC,
            VolOracleLib.EWMA24_ALPHA_1H_BPS,
            VolOracleLib.MIN_USD_PAIR_VAR_BPS
        );
    }

    /*//////////////////////////////////////////////////////////////
                    1-CLICK USDC DEPOSIT & WITHDRAW
    //////////////////////////////////////////////////////////////*/

    function depositUsdc(uint256 usdcAmount, uint256 minMetaSharesOut, address receiver)
        external
        nonReentrant
        checkVaultsUnlocked
        returns (uint256 metaSharesOut)
    {
        if (usdcAmount == 0) revert ZeroAmount();
        if (receiver == address(0) || receiver == DEAD_ADDRESS) revert InvalidReceiver();
        _tryUpdateVolatility();

        uint256 supplyBefore = totalSupply();
        if (supplyBefore == 0 && usdcAmount < MIN_INITIAL_USDC) {
            revert InitialDepositTooSmall(usdcAmount, MIN_INITIAL_USDC);
        }

        uint8 idx = activeIndex;
        address activeCore = coreVaultAt(idx);

        if (supplyBefore > 0 && accountedCoreShares > 0) {
            if (
                ICoreVault(activeCore).pendingAero(address(this)) > 0
                    || ICoreVault(activeCore).getAeroStreamState().hadLockedDeposit
            ) {
                ICoreVault(activeCore).claimRewards(address(this));
            }
            uint256 walletAero = IERC20(AERO).balanceOf(address(this));
            if (walletAero >= MIN_COMPOUND_AERO) {
                MetaVaultTelemetryLib.TelemetryCtx memory tctx = _telemetryCtx();
                (uint256 pEth,,,) = MetaVaultTelemetryLib.tryReadPrices(tctx);
                uint256 pAero = OracleGuardLib.tryReadAeroPriceWithFallback(_feedAero, AERO, AERO_WETH_POOL, pEth);
                if (pAero == 0) {
                    if (walletAero >= 1e18) revert OracleGuardLib.StaleOrInvalidChainlinkFeed(_feedAero.feed);
                } else if (Math.mulDiv(walletAero, pAero, 1e18) >= PRE_DEPOSIT_COMPOUND_MIN_USD_X18) {
                    _compoundAeroInternal(idx, activeCore, true);
                }
            }
        }

        uint256 deltaCore =
            MetaVaultExecLib.executeDepositZap(_execCtx(), _telemetryCtx(), idx, activeCore, usdcAmount, receiver);
        if (deltaCore == 0) revert InsufficientMetaSharesOut(0, minMetaSharesOut);

        if (supplyBefore == 0) {
            uint256 totalGenesis = usdcAmount * INITIAL_SHARES_PER_USDC_RAW;
            _mint(DEAD_ADDRESS, DEAD_SHARES);
            metaSharesOut = totalGenesis - DEAD_SHARES;
            _mint(receiver, metaSharesOut);
        } else {
            // P13-H01 Fix: price new deposit mints against full `accountedCoreShares` (including vesting profit)
            // so new depositors / 6h snipers NEVER dilute existing LPs' pre-deposit compounded AERO!
            metaSharesOut = Math.mulDiv(deltaCore, supplyBefore, accountedCoreShares, Math.Rounding.Floor);
            if (metaSharesOut == 0) revert InsufficientMetaSharesOut(0, minMetaSharesOut);
            _mint(receiver, metaSharesOut);
        }

        if (metaSharesOut < minMetaSharesOut) {
            revert InsufficientMetaSharesOut(metaSharesOut, minMetaSharesOut);
        }

        if (sameBlockDepositBlock[receiver] != block.number) {
            sameBlockDepositBlock[receiver] = block.number;
            sameBlockDepositShares[receiver] = metaSharesOut;
        } else {
            sameBlockDepositShares[receiver] += metaSharesOut;
        }
        accountedCoreShares += deltaCore;
        _advanceSettledCheckpoint(accountedCoreShares, false);
        emit MetaDeposit(msg.sender, receiver, idx, usdcAmount, metaSharesOut, deltaCore);
    }

    function _update(address from, address to, uint256 value) internal override {
        // P9-C01 Defense-in-Depth: block non-mint transfers to DEAD_ADDRESS so activeSupply can never be forged
        if (to == DEAD_ADDRESS && from != address(0)) revert InvalidReceiver();
        super._update(from, to, value);
        if (from != address(0) && to != address(0) && from != to && value > 0 && sameBlockDepositBlock[from] == block.number)
        {
            uint256 availTainted = sameBlockDepositShares[from];
            if (availTainted > 0) {
                uint256 moved = value < availTainted ? value : availTainted;
                sameBlockDepositShares[from] = availTainted - moved;
                if (sameBlockDepositBlock[to] != block.number) {
                    sameBlockDepositBlock[to] = block.number;
                    sameBlockDepositShares[to] = moved;
                } else {
                    sameBlockDepositShares[to] += moved;
                }
            }
        }
    }

    function _consumeSameBlockTaint(address account, uint256 burnedShares)
        internal
        returns (uint256 aeroEligibleShares)
    {
        if (sameBlockDepositBlock[account] == block.number) {
            uint256 tainted = sameBlockDepositShares[account];
            if (tainted > 0) {
                uint256 consumed = burnedShares < tainted ? burnedShares : tainted;
                sameBlockDepositShares[account] = tainted - consumed;
                return burnedShares - consumed;
            }
        }
        return burnedShares;
    }

    function withdrawUsdc(uint256 metaShares, uint256 minUsdcOut, address receiver)
        external
        nonReentrant
        checkVaultsUnlocked
        returns (uint256 usdcOut)
    {
        if (metaShares == 0) revert ZeroAmount();
        if (receiver == address(0)) revert InvalidReceiver();
        _tryUpdateVolatility();

        uint256 supplyBefore = totalSupply();
        uint256 actSupBefore = activeSupply();

        uint256 freeCore = unlockedCoreShares();
        uint256 coreToBurn = Math.mulDiv(metaShares, freeCore, supplyBefore, Math.Rounding.Floor);
        if (coreToBurn == 0) revert ZeroAmount();

        uint256 aeroEligibleShares = _consumeSameBlockTaint(msg.sender, metaShares);
        _burn(msg.sender, metaShares);
        accountedCoreShares -= coreToBurn;
        _advanceSettledCheckpoint(accountedCoreShares, true);

        uint8 idx = activeIndex;
        usdcOut = MetaVaultExecLib.executeWithdrawToUsdc(
            _execCtx(), _telemetryCtx(), coreVaultAt(idx), coreToBurn, aeroEligibleShares, actSupBefore
        );
        if (usdcOut < minUsdcOut) revert InsufficientUsdcOut(usdcOut, minUsdcOut);

        IERC20(USDC).safeTransfer(receiver, usdcOut);
        emit MetaWithdraw(msg.sender, receiver, idx, metaShares, usdcOut);
    }

    function emergencyWithdrawUnderlying(uint256 metaShares, address receiver)
        external
        nonReentrant
        checkVaultsUnlocked
        returns (address token0, uint256 amount0, address token1, uint256 amount1)
    {
        if (metaShares == 0) revert ZeroAmount();
        if (receiver == address(0)) revert InvalidReceiver();
        uint256 coreToBurn = Math.mulDiv(metaShares, unlockedCoreShares(), totalSupply(), Math.Rounding.Floor);
        if (coreToBurn == 0) revert ZeroAmount();

        _consumeSameBlockTaint(msg.sender, metaShares);
        _burn(msg.sender, metaShares);
        accountedCoreShares -= coreToBurn;
        _advanceSettledCheckpoint(accountedCoreShares, true);

        uint8 idx = activeIndex;
        address activeCore = coreVaultAt(idx);
        token0 = ICoreVault(activeCore).TOKEN0();
        token1 = ICoreVault(activeCore).TOKEN1();
        (amount0, amount1) = ICoreVault(activeCore).withdraw(coreToBurn, 0, 0, receiver, false);

        emit MetaEmergencyWithdraw(msg.sender, receiver, idx, metaShares, token0, amount0, token1, amount1);
    }

    /*//////////////////////////////////////////////////////////////
            AUTONOMOUS NET-OF-LVR POOL ROTATION & COMPOUNDING
    //////////////////////////////////////////////////////////////*/

    function rotate(uint8 targetIndex)
        external
        nonReentrant
        checkVaultsUnlocked
        returns (uint256 newCoreShares, uint256 aeroCompounded)
    {
        _tryUpdateVolatility();

        MetaVaultTelemetryLib.TelemetryCtx memory tctx = _telemetryCtx();
        (uint256 settled1h, uint256 settled18h) = _effectiveSettledCoreShares();
        (bool ok, string memory reason, int256 curNetBps, int256 tgtNetBps) = MetaVaultTelemetryLib
            .validateOptimalUsdcTarget(
            tctx,
            _vaultArray(),
            activeIndex,
            targetIndex,
            accountedCoreShares,
            settled1h,
            settled18h,
            totalValueUsdX18(),
            lastRotationAt,
            lastRegimeRotationAt,
            ethVolState,
            btcVolState
        );
        if (!ok) revert RotationNotEligible(reason);

        uint8 oldIdx = activeIndex;
        uint256 oldCoreBal = accountedCoreShares;
        uint256 oldLocked = lockedProfitCoreShares();
        address altTargetPool = _twinPoolForTarget(targetIndex);

        uint256 aeroUsdX18;
        uint256 oldPrincipalUsdX18;
        uint256 usdAfterX18;
        (newCoreShares, aeroCompounded, aeroUsdX18, oldPrincipalUsdX18, usdAfterX18) = MetaVaultExecLib.executeRotation(
            _execCtx(),
            tctx,
            oldIdx,
            targetIndex,
            coreVaultAt(oldIdx),
            coreVaultAt(targetIndex),
            altTargetPool,
            oldCoreBal
        );

        if (aeroCompounded > 0) {
            cumulativeAeroCompounded += aeroCompounded;
        }

        uint256 denomUsd = oldPrincipalUsdX18 + aeroUsdX18;
        uint256 newAeroShareEq = (aeroUsdX18 > 0 && denomUsd > 0)
            ? Math.mulDiv(newCoreShares, aeroUsdX18, denomUsd, Math.Rounding.Ceil)
            : 0;
        if (newAeroShareEq > newCoreShares) newAeroShareEq = newCoreShares;
        uint256 oldPrincipalNewShares = newCoreShares - newAeroShareEq;
        uint256 scaledLocked = oldCoreBal > 0
            ? Math.mulDiv(oldLocked, oldPrincipalNewShares, oldCoreBal, Math.Rounding.Ceil)
            : 0;
        _updateProfitLock(scaledLocked, newAeroShareEq, newCoreShares);

        activeIndex = targetIndex;
        accountedCoreShares = newCoreShares;
        settledCoreShares = 0;
        pendingSettledCoreShares = newCoreShares;
        pendingSettledAt = uint40(block.timestamp);
        settled18hCoreShares = 0;
        pending18hCoreShares = newCoreShares;
        pending18hAt = uint40(block.timestamp);
        lastRotationAt = uint40(block.timestamp);
        if (pairGroupOf(oldIdx) != pairGroupOf(targetIndex) || oldIdx == 4 || targetIndex == 4) {
            lastRegimeRotationAt = uint40(block.timestamp);
        }
        unchecked {
            ++totalRotations;
        }

        emit MetaRotated(oldIdx, targetIndex, msg.sender, curNetBps, tgtNetBps, aeroCompounded, usdAfterX18);
    }

    function compoundAero()
        external
        nonReentrant
        checkVaultsUnlocked
        returns (uint256 aeroSpent, uint256 coreSharesAdded)
    {
        if (accountedCoreShares == 0) revert NothingToCompound(0);
        _tryUpdateVolatility();

        uint8 idx = activeIndex;
        return _compoundAeroInternal(idx, coreVaultAt(idx), false);
    }

    function _compoundAeroInternal(uint8 idx, address activeCore, bool isPreDepositHook)
        internal
        returns (uint256 aeroSpent, uint256 coreSharesAdded)
    {
        (aeroSpent, coreSharesAdded) =
            MetaVaultExecLib.executeCompoundAero(_execCtx(), _telemetryCtx(), idx, activeCore, isPreDepositHook);
        if (aeroSpent == 0 || coreSharesAdded == 0) return (0, 0);

        uint256 existingLocked = lockedProfitCoreShares();
        uint256 nextTotalCore = accountedCoreShares + coreSharesAdded;
        _updateProfitLock(existingLocked, coreSharesAdded, nextTotalCore);

        accountedCoreShares = nextTotalCore;
        _advanceSettledCheckpoint(nextTotalCore, false);
        cumulativeAeroCompounded += aeroSpent;

        emit MetaAeroCompounded(msg.sender, idx, aeroSpent, coreSharesAdded);
    }

    /*//////////////////////////////////////////////////////////////
                15-MINUTE LIVE TELEMETRY & SNAPSHOT VIEWS
    //////////////////////////////////////////////////////////////*/

    function quoteBestRotation()
        public
        view
        returns (
            bool shouldRotate,
            uint8 bestTargetIndex,
            int256 currentNetAprBps,
            int256 bestNetAprBps,
            string memory reason
        )
    {
        (VolOracleLib.AssetVolState memory ethV, VolOracleLib.AssetVolState memory btcV) = _previewVolStates();
        (uint256 settled1h, uint256 settled18h) = _effectiveSettledCoreShares();
        (shouldRotate, bestTargetIndex,, currentNetAprBps, bestNetAprBps, reason,,,,) = MetaVaultTelemetryLib
            .evaluateRotationCandidates(
            _telemetryCtx(),
            _vaultArray(),
            activeIndex,
            accountedCoreShares,
            settled1h,
            settled18h,
            totalValueUsdX18(),
            lastRotationAt,
            lastRegimeRotationAt,
            ethV,
            btcV
        );
    }

    function previewCandidateLiveAprBps(uint8 index, uint256 evalUsdX18) public view returns (uint256) {
        bool isCurrent = (index == activeIndex && accountedCoreShares > 0);
        return MetaVaultTelemetryLib.previewCandidateLiveAprBps(
            _telemetryCtx(), coreVaultAt(index), evalUsdX18, isCurrent
        );
    }

    function totalValueUsdX18() public view returns (uint256) {
        MetaVaultTelemetryLib.TelemetryCtx memory tctx = _telemetryCtx();
        (uint256 pEth, uint256 pBtc, uint256 pUsdc,) = MetaVaultTelemetryLib.tryReadPrices(tctx);
        if (pEth == 0 || pBtc == 0 || pUsdc == 0) return 0;
        uint256 pAero = OracleGuardLib.tryReadAeroPriceWithFallback(_feedAero, AERO, AERO_WETH_POOL, pEth);

        address curCore = coreVaultAt(activeIndex);
        uint256 val = MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, curCore, accountedCoreShares, pEth, pBtc, pUsdc);

        if (pAero > 0 && accountedCoreShares > 0) {
            uint256 totalAero = ICoreVault(curCore).pendingAero(address(this)) + IERC20(AERO).balanceOf(address(this));
            val += Math.mulDiv(totalAero, pAero, 1e18);
        }
        return val;
    }

    function getMetaVaultSnapshot(address user) external view returns (MetaVaultSnapshot memory snap) {
        snap.activeIndex = activeIndex;
        snap.activeCoreVault = coreVaultAt(snap.activeIndex);
        snap.activePairGroup = pairGroupOf(snap.activeIndex);
        snap.totalSupply = totalSupply();
        snap.accountedCoreShares = accountedCoreShares;
        snap.lockedProfitCoreShares = lockedProfitCoreShares();
        snap.unlockedCoreShares = unlockedCoreShares();

        snap.tvlUsdX18 = totalValueUsdX18();
        snap.sharePriceUsdcX18 = snap.totalSupply > 0
            ? Math.mulDiv(snap.tvlUsdX18, 1e18, snap.totalSupply)
            : 1e18;

        (VolOracleLib.AssetVolState memory ethV, VolOracleLib.AssetVolState memory btcV) = _previewVolStates();
        snap.ethEwmaVarBps = ethV.ewmaAnnVarBps;
        snap.btcEwmaVarBps = btcV.ewmaAnnVarBps;
        snap.ethVolUpdatedAt = ethV.lastUpdatedAt;
        snap.btcVolUpdatedAt = btcV.lastUpdatedAt;

        snap.candidateCoreVaults = _vaultArray();
        (uint256 settled1h, uint256 settled18h) = _effectiveSettledCoreShares();
        (
            snap.canRotateNow,
            snap.recommendedTargetIndex,
            snap.currentLiveAprBps,
            snap.currentNetAprBps,
            ,
            snap.rotationReason,
            snap.candidateVaultsAprBps,
            snap.candidateVaultsLvrBps,
            snap.candidateVaultsNetAprBps,
            snap.candidateEligible
        ) = MetaVaultTelemetryLib.evaluateRotationCandidates(
            _telemetryCtx(),
            snap.candidateCoreVaults,
            snap.activeIndex,
            snap.accountedCoreShares,
            settled1h,
            settled18h,
            snap.tvlUsdX18,
            lastRotationAt,
            lastRegimeRotationAt,
            ethV,
            btcV
        );

        snap.lastRotationAt = lastRotationAt;
        snap.totalRotations = totalRotations;
        snap.cumulativeAeroCompounded = cumulativeAeroCompounded;
        snap.pendingAero = ICoreVault(snap.activeCoreVault).pendingAero(address(this))
            + IERC20(AERO).balanceOf(address(this));

        if (user != address(0)) {
            snap.userMetaShares = balanceOf(user);
            snap.userValueUsdcX18 = snap.totalSupply > 0
                ? Math.mulDiv(snap.tvlUsdX18, snap.userMetaShares, snap.totalSupply)
                : 0;
            snap.userWalletUsdc = IERC20(USDC).balanceOf(user);
        }
    }

    /*//////////////////////////////////////////////////////////////
                        INTERNAL CONTEXT HELPERS
    //////////////////////////////////////////////////////////////*/

    function _vaultArray() internal view returns (address[5] memory arr) {
        arr[0] = VAULT_0;
        arr[1] = VAULT_1;
        arr[2] = VAULT_2;
        arr[3] = VAULT_3;
        arr[4] = VAULT_4;
    }

    function _twinPoolForTarget(uint8 targetIdx) internal view returns (address) {
        if (targetIdx == 0) return ICoreVault(VAULT_1).POOL();
        if (targetIdx == 1) return ICoreVault(VAULT_0).POOL();
        if (targetIdx == 2) return ICoreVault(VAULT_3).POOL();
        return ICoreVault(VAULT_2).POOL();
    }

    function _telemetryCtx() internal view returns (MetaVaultTelemetryLib.TelemetryCtx memory) {
        return MetaVaultTelemetryLib.TelemetryCtx({
            clFactory: CL_FACTORY,
            gaugeFactory: GAUGE_FACTORY,
            sequencerFeed: SEQUENCER_FEED,
            bridgeWethUsdc: BRIDGE_WETH_USDC,
            bridgeUsdcCbBtc: BRIDGE_USDC_CBBTC,
            aeroWethPool: AERO_WETH_POOL,
            weth: WETH,
            cbbtc: CBBTC,
            usdc: USDC,
            aero: AERO,
            feedEth: _feedEth,
            feedBtc: _feedBtc,
            feedUsdc: _feedUsdc,
            feedAero: _feedAero
        });
    }

    function _execCtx() internal view returns (MetaVaultExecLib.ExecCtx memory) {
        return MetaVaultExecLib.ExecCtx({
            router: ROUTER,
            sequencerFeed: SEQUENCER_FEED,
            usdc: USDC,
            weth: WETH,
            cbbtc: CBBTC,
            aero: AERO,
            bridgeWethUsdc: BRIDGE_WETH_USDC,
            bridgeUsdcCbBtc: BRIDGE_USDC_CBBTC,
            bridgeWethCbBtc: BRIDGE_WETH_CBBTC,
            bridgeWethCbBtcAlt: BRIDGE_WETH_CBBTC_ALT,
            aeroWethPool: AERO_WETH_POOL
        });
    }

    function _effectiveSettledCoreShares() internal view returns (uint256 s1h, uint256 s18h) {
        if (lastRotationAt == 0 || block.timestamp >= uint256(lastRotationAt) + 3_600) {
            s1h = (pendingSettledAt != 0 && block.timestamp >= uint256(pendingSettledAt) + SETTLE_EXCLUSION_WINDOW)
                ? pendingSettledCoreShares
                : settledCoreShares;
            if (s1h > accountedCoreShares) s1h = accountedCoreShares;
        }
        if (lastRotationAt == 0 || block.timestamp >= uint256(lastRotationAt) + SETTLE_24H_WINDOW) {
            s18h = (pending18hAt != 0 && block.timestamp >= uint256(pending18hAt) + SETTLE_24H_WINDOW)
                ? pending18hCoreShares
                : settled18hCoreShares;
            if (s18h > s1h) s18h = s1h;
        }
    }

    function _advanceSettledCheckpoint(uint256 nextAccounted, bool isWithdraw) internal {
        if (pendingSettledAt == 0) {
            settledCoreShares = 0;
            pendingSettledCoreShares = nextAccounted;
            pendingSettledAt = uint40(block.timestamp);
        } else if (block.timestamp >= uint256(pendingSettledAt) + SETTLE_EXCLUSION_WINDOW) {
            settledCoreShares = pendingSettledCoreShares;
            pendingSettledCoreShares = nextAccounted;
            pendingSettledAt = uint40(block.timestamp);
        }
        if (pending18hAt == 0) {
            settled18hCoreShares = 0;
            pending18hCoreShares = nextAccounted;
            pending18hAt = uint40(block.timestamp);
        } else if (block.timestamp >= uint256(pending18hAt) + SETTLE_24H_WINDOW) {
            settled18hCoreShares = pending18hCoreShares;
            pending18hCoreShares = nextAccounted;
            pending18hAt = uint40(block.timestamp);
        }
        if (isWithdraw) {
            if (settledCoreShares > nextAccounted) settledCoreShares = nextAccounted;
            if (pendingSettledCoreShares > nextAccounted) pendingSettledCoreShares = nextAccounted;
            if (settled18hCoreShares > nextAccounted) settled18hCoreShares = nextAccounted;
            if (pending18hCoreShares > nextAccounted) pending18hCoreShares = nextAccounted;
        }
    }

    function _updateProfitLock(uint256 existingLocked, uint256 newlyAddedProfit, uint256 totalCoreAfter) internal {
        uint256 combined = existingLocked + newlyAddedProfit;
        if (totalCoreAfter > 1 && combined >= totalCoreAfter) {
            combined = totalCoreAfter - 1;
        } else if (combined > totalCoreAfter) {
            combined = totalCoreAfter;
        }
        if (combined == 0) {
            lockedCoreSharesRemaining = 0;
            lastUnlockUpdate = uint40(block.timestamp);
            unlockFinish = uint40(block.timestamp);
            return;
        }

        if (newlyAddedProfit > 0) {
            uint256 remSec = block.timestamp < unlockFinish ? unlockFinish - block.timestamp : 0;
            uint256 weightedDur =
                (existingLocked * remSec + newlyAddedProfit * uint256(UNLOCK_DURATION)) / combined;
            if (weightedDur == 0) weightedDur = 1;
            if (weightedDur > UNLOCK_DURATION) weightedDur = UNLOCK_DURATION;
            lockedCoreSharesRemaining = combined;
            lastUnlockUpdate = uint40(block.timestamp);
            unlockFinish = uint40(block.timestamp + weightedDur);
        } else {
            lockedCoreSharesRemaining = combined;
            lastUnlockUpdate = uint40(block.timestamp);
        }
    }

    function _requireAllVaultsUnlocked() internal view {
        if (
            ICoreVault(VAULT_0).isLocked() || ICoreVault(VAULT_1).isLocked() || ICoreVault(VAULT_2).isLocked()
                || ICoreVault(VAULT_3).isLocked() || ICoreVault(VAULT_4).isLocked()
        ) {
            revert UnderlyingVaultLocked();
        }
    }
}
