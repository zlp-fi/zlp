// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICLPool, ICLSwapCallback} from "../interfaces/IAeroCL.sol";
import {FeedConfig, ICoreVault} from "../interfaces/IAeroALM.sol";
import {OracleGuardLib} from "../libraries/OracleGuardLib.sol";
import {MetaVaultTelemetryLib} from "../libraries/MetaVaultTelemetryLib.sol";
import {VolOracleV4Lib} from "./VolOracleV4Lib.sol";
import {MetaVaultV4TelemetryLib} from "./MetaVaultV4TelemetryLib.sol";
import {UsdcMetaV4ExecLib} from "./UsdcMetaV4ExecLib.sol";

/// @title UsdcMetaVaultV4
/// @notice 100% Immutable, ownerless, 0%-fee Freevert v4 Dynamic USDC Meta-Vault (`fvMETA-USDC v4`).
/// @dev Allocates 100% of capital across 5 regimes:
///      0: ETH/USDC CL50  CoreVaultV4 (±2.0%, Strict Zero-Swap Single-Sided + AUTO AERO <-> FEE)
///      1: ETH/USDC CL100 CoreVaultV4 (±2.0%, 1-Tick Straddle + AUTO AERO <-> FEE)
///      2: BTC/USDC CL50  CoreVaultV4 (±2.0%, Strict Zero-Swap Single-Sided + AUTO AERO <-> FEE)
///      3: BTC/USDC CL100 CoreVaultV4 (±2.0%, 1-Tick Straddle + AUTO AERO <-> FEE)
///      4: Built-In Idle 100% USDC Cash Shelter (0.00% LVR, 0% crypto crash exposure, 0% external risk, 0% slippage)
///      Driven by Dual-Speed EWMA (6h fast / 24h slow) + Asymmetric Ratio Hurdles:
///      - Fast De-Risk (LP -> Cash Shelter): 1h cooldown, `fastEwmaVarBps` ONLY, `APR/LVR(fast) < 1.0x`.
///      - Re-Entry (Cash Shelter -> LP): 12h cooldown, `max(fast, slow)`, `APR/LVR(max) >= 1.3x` (zero ping-pong invariant).
contract UsdcMetaVaultV4 is ERC20, ICLSwapCallback {
    using SafeERC20 for IERC20;

    uint8 public constant VAULT_COUNT = 4;
    uint8 public constant BUNKER_INDEX = MetaVaultV4TelemetryLib.USDC_BUNKER_INDEX; // 4
    uint32 public constant RE_ENTRY_COOLDOWN = MetaVaultV4TelemetryLib.USDC_RE_ENTER_COOLDOWN; // 12 hours
    address public constant DEAD_ADDRESS = 0x000000000000000000000000000000000000dEaD;

    uint256 internal constant INITIAL_SHARES_PER_USDC_RAW = 1e12; // 1.000000 USDC => 1e18 shares
    uint256 public constant DEAD_SHARES = 1e15; // $0.001 permanently locked at genesis
    uint256 internal constant MIN_INITIAL_USDC = 100_000; // $0.10 USDC minimum genesis seed
    uint256 internal constant MIN_COMPOUND_AERO = 1e15;
    uint256 internal constant PRE_DEPOSIT_COMPOUND_MIN_USD_X18 = 2e18;
    uint32 internal constant UNLOCK_DURATION = 21_600; // 6h linear profit vesting
    uint64 internal constant INITIAL_ETH_VAR_BPS = 3_600; // 60% annualized ETH vol prior
    uint64 internal constant INITIAL_BTC_VAR_BPS = 2_025; // 45% annualized BTC vol prior

    bytes32 private constant REENTRANCY_GUARD_SLOT =
        0x84d3e1961fb157be90fb2df5b40812d9b7e2063db37a57f2d61f849d4b7d9a01;
    bytes32 private constant EXPECTED_SWAP_POOL_SLOT =
        0x84d3e1961fb157be90fb2df5b40812d9b7e2063db37a57f2d61f849d4b7d9a02;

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

    address public immutable VAULT_0; // ETH/USDC CL50
    address public immutable VAULT_1; // ETH/USDC CL100
    address public immutable VAULT_2; // BTC/USDC CL50
    address public immutable VAULT_3; // BTC/USDC CL100

    FeedConfig internal _feedEth;
    FeedConfig internal _feedBtc;
    FeedConfig internal _feedUsdc;
    FeedConfig internal _feedAero;

    uint8 public activeIndex; // 0..3 = LP CoreVaultV4, 4 = Built-In Idle 100% USDC Cash Shelter
    uint40 public lastRotationAt;
    uint40 public lastRegimeRotationAt;
    uint32 public totalRotations;

    // Active LP accounting (activeIndex < 4)
    uint256 public accountedCoreShares;
    uint256 public lockedCoreSharesRemaining;

    // Donation-proof Built-In Idle 100% USDC Cash Shelter accounting (activeIndex == 4)
    uint256 public bunkerUsdc;
    uint256 public lockedBunkerUsdc;

    // Donation-proof carryover ledger for post-rotation/compound dust (zero permanently stranded tokens)
    uint256 public residualUsdc;
    uint256 public residualWeth;
    uint256 public residualBtc;

    uint40 public lastUnlockUpdate;
    uint40 public unlockFinish;

    uint256 public cumulativeAeroCompounded;
    mapping(address => uint256) public sameBlockDepositBlock;
    mapping(address => uint256) public sameBlockDepositShares;

    VolOracleV4Lib.DualVolState public ethVolState;
    VolOracleV4Lib.DualVolState public btcVolState;

    struct InitParams {
        address clFactory;
        address gaugeFactory;
        address usdc;
        address weth;
        address cbbtc;
        address aero;
        address sequencerFeed;
        address bridgeWethUsdc;
        address bridgeUsdcCbBtc;
        address bridgeWethCbBtc;
        address bridgeWethCbBtcAlt;
        address aeroWethPool;
        address[4] candidateCoreVaults;
        uint8 initialActiveIndex;
        FeedConfig feedEth;
        FeedConfig feedBtc;
        FeedConfig feedUsdc;
        FeedConfig feedAero;
    }

    event MetaDeposit(
        address indexed sender,
        address indexed receiver,
        uint8 indexed activeIdx,
        uint256 usdcIn,
        uint256 metaSharesOut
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
    event MetaAeroCompounded(address indexed caller, uint8 indexed activeIdx, uint256 aeroSpent, uint256 coreSharesAdded);
    event VolatilityUpdated(uint64 ethFastVarBps, uint64 ethSlowVarBps, uint64 btcFastVarBps, uint64 btcSlowVarBps);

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
        if (
            ICoreVault(VAULT_0).isLocked() || ICoreVault(VAULT_1).isLocked() || ICoreVault(VAULT_2).isLocked()
                || ICoreVault(VAULT_3).isLocked()
        ) {
            revert UnderlyingVaultLocked();
        }
        _;
    }

    function isLocked() public view returns (bool locked) {
        assembly {
            locked := tload(REENTRANCY_GUARD_SLOT)
        }
    }

    constructor(InitParams memory init) ERC20("ZLP USDC Vault", "zlpUSDC") {
        if (
            init.clFactory == address(0) || init.gaugeFactory == address(0) || init.usdc == address(0)
                || init.weth == address(0) || init.cbbtc == address(0) || init.aero == address(0)
                || init.bridgeWethUsdc == address(0) || init.bridgeUsdcCbBtc == address(0)
                || init.bridgeWethCbBtc == address(0) || init.aeroWethPool == address(0)
                || init.initialActiveIndex > BUNKER_INDEX || init.feedEth.feed == address(0)
                || init.feedBtc.feed == address(0) || init.feedUsdc.feed == address(0)
        ) {
            revert InvalidConfiguration();
        }
        if (IERC20Metadata(init.usdc).decimals() != 6 || IERC20Metadata(init.cbbtc).decimals() != 8) {
            revert InvalidConfiguration();
        }

        for (uint8 i = 0; i < VAULT_COUNT; ++i) {
            if (init.candidateCoreVaults[i] == address(0)) revert InvalidConfiguration();
            for (uint8 j = 0; j < i; ++j) {
                if (init.candidateCoreVaults[i] == init.candidateCoreVaults[j]) revert InvalidConfiguration();
                if (ICoreVault(init.candidateCoreVaults[i]).POOL() == ICoreVault(init.candidateCoreVaults[j]).POOL()) {
                    revert InvalidConfiguration();
                }
            }
        }

        VAULT_0 = init.candidateCoreVaults[0];
        VAULT_1 = init.candidateCoreVaults[1];
        VAULT_2 = init.candidateCoreVaults[2];
        VAULT_3 = init.candidateCoreVaults[3];

        if (
            !_vaultMatchesPair(VAULT_0, init.weth, init.usdc) || !_vaultMatchesPair(VAULT_1, init.weth, init.usdc)
                || !_vaultMatchesPair(VAULT_2, init.cbbtc, init.usdc)
                || !_vaultMatchesPair(VAULT_3, init.cbbtc, init.usdc)
        ) {
            revert InvalidConfiguration();
        }

        CL_FACTORY = init.clFactory;
        GAUGE_FACTORY = init.gaugeFactory;
        USDC = init.usdc;
        WETH = init.weth;
        CBBTC = init.cbbtc;
        AERO = init.aero;
        BRIDGE_WETH_USDC = init.bridgeWethUsdc;
        BRIDGE_USDC_CBBTC = init.bridgeUsdcCbBtc;
        BRIDGE_WETH_CBBTC = init.bridgeWethCbBtc;
        BRIDGE_WETH_CBBTC_ALT = init.bridgeWethCbBtcAlt;
        AERO_WETH_POOL = init.aeroWethPool;
        SEQUENCER_FEED = init.sequencerFeed;

        _feedEth = init.feedEth;
        _feedBtc = init.feedBtc;
        _feedUsdc = init.feedUsdc;
        _feedAero = init.feedAero;

        activeIndex = init.initialActiveIndex;
        lastRotationAt = uint40(block.timestamp);
        lastRegimeRotationAt = uint40(block.timestamp);

        ethVolState = VolOracleV4Lib.DualVolState({
            fastEwmaVarBps: INITIAL_ETH_VAR_BPS,
            slowEwmaVarBps: INITIAL_ETH_VAR_BPS,
            lastTick: _readSeedTick(BRIDGE_WETH_USDC),
            lastUpdatedAt: uint40(block.timestamp)
        });
        btcVolState = VolOracleV4Lib.DualVolState({
            fastEwmaVarBps: INITIAL_BTC_VAR_BPS,
            slowEwmaVarBps: INITIAL_BTC_VAR_BPS,
            lastTick: _readSeedTick(BRIDGE_USDC_CBBTC),
            lastUpdatedAt: uint40(block.timestamp)
        });
    }

    function _readSeedTick(address pool) internal view returns (int24 tick) {
        (bool ok, int24 tw5) = OracleGuardLib.tryConsultTwapTick(pool, 300);
        if (ok) return tw5;
        (, tick,,,,) = ICLPool(pool).slot0();
    }

    function _vaultMatchesPair(address v, address a, address b) internal view returns (bool) {
        address t0 = ICoreVault(v).TOKEN0();
        address t1 = ICoreVault(v).TOKEN1();
        return (t0 == a && t1 == b) || (t0 == b && t1 == a);
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external override {
        address expectedPool;
        assembly {
            expectedPool := tload(EXPECTED_SWAP_POOL_SLOT)
        }
        if (msg.sender != expectedPool || expectedPool == address(0)) revert UnauthorizedSwapCallback(msg.sender);
        assembly {
            tstore(EXPECTED_SWAP_POOL_SLOT, 0)
        }
        if (amount0Delta > 0) IERC20(ICLPool(msg.sender).token0()).safeTransfer(msg.sender, uint256(amount0Delta));
        if (amount1Delta > 0) IERC20(ICLPool(msg.sender).token1()).safeTransfer(msg.sender, uint256(amount1Delta));
    }

    /*//////////////////////////////////////////////////////////////
                      VIEWS & MORPHO ORACLE INTERFACE
    //////////////////////////////////////////////////////////////*/

    function coreVaultAt(uint8 index) public view returns (address) {
        if (index == 0) return VAULT_0;
        if (index == 1) return VAULT_1;
        if (index == 2) return VAULT_2;
        if (index == 3) return VAULT_3;
        return address(0);
    }

    function activeCoreVault() public view returns (address) {
        return activeIndex < BUNKER_INDEX ? coreVaultAt(activeIndex) : address(0);
    }

    function activeSupply() public view returns (uint256) {
        uint256 s = totalSupply();
        uint256 dead = balanceOf(DEAD_ADDRESS);
        return s > dead ? s - dead : 0;
    }

    function lockedProfitCoreShares() public view returns (uint256) {
        return _vestRemaining(lockedCoreSharesRemaining);
    }

    function unlockedCoreShares() public view returns (uint256) {
        if (activeIndex == BUNKER_INDEX) return 0;
        uint256 locked = lockedProfitCoreShares();
        return accountedCoreShares > locked ? accountedCoreShares - locked : 0;
    }

    function unlockedBunkerUsdc() public view returns (uint256) {
        if (activeIndex != BUNKER_INDEX) return 0;
        uint256 lU = _vestRemaining(lockedBunkerUsdc);
        return bunkerUsdc > lU ? bunkerUsdc - lU : 0;
    }

    /// @notice Clean oracle adapter hook for `FreevertMetaOracle` when `activeCoreVault() == address(0)` (100% USDC Cash Shelter).
    function bunkerOracleState()
        external
        view
        returns (
            address tokA,
            uint256 unlockedA,
            address tokB,
            uint256 unlockedB,
            FeedConfig memory feedA,
            FeedConfig memory feedB
        )
    {
        return (USDC, unlockedBunkerUsdc(), address(0), 0, _feedUsdc, feedB);
    }

    /// @notice Exact 5-tuple API parity with v3 & `SelfRepayMathLib`.
    function quoteBestRotation()
        external
        view
        returns (
            bool shouldRotate,
            uint8 bestTargetIndex,
            int256 currentNetAprBps,
            int256 bestNetAprBps,
            string memory reason
        )
    {
        MetaVaultV4TelemetryLib.UsdcEval memory ev = _evalRotation();
        return (ev.shouldRotate, ev.bestTargetIndex, ev.currentNetAprBps, ev.bestNetAprBps, ev.reason);
    }

    function evaluateCandidates() external view returns (MetaVaultV4TelemetryLib.UsdcEval memory) {
        return _evalRotation();
    }

    function totalValueUsdX18() public view returns (uint256) {
        return MetaVaultV4TelemetryLib.computeMetaTvlUsdX18(
            _telemetryCtx(), address(this), activeCoreVault(), accountedCoreShares, 0, 0, bunkerUsdc, true
        );
    }

    /*//////////////////////////////////////////////////////////////
                      PERMISSIONLESS VOLATILITY POKE
    //////////////////////////////////////////////////////////////*/

    function pokeVolatility() external nonReentrant returns (bool ethUpdated, bool btcUpdated) {
        return _tryUpdateVolatility();
    }

    function _tryUpdateVolatility() internal returns (bool ethUpdated, bool btcUpdated) {
        VolOracleV4Lib.DualVolState memory nextEth;
        VolOracleV4Lib.DualVolState memory nextBtc;
        (nextEth, ethUpdated) = VolOracleV4Lib.computeUpdatedDualVol(
            ethVolState,
            CL_FACTORY,
            BRIDGE_WETH_USDC,
            SEQUENCER_FEED,
            _feedEth,
            _feedUsdc,
            WETH,
            VolOracleV4Lib.EWMA6_ALPHA_1H_BPS,
            VolOracleV4Lib.EWMA24_ALPHA_1H_BPS,
            VolOracleV4Lib.MIN_USD_PAIR_VAR_BPS
        );
        (nextBtc, btcUpdated) = VolOracleV4Lib.computeUpdatedDualVol(
            btcVolState,
            CL_FACTORY,
            BRIDGE_USDC_CBBTC,
            SEQUENCER_FEED,
            _feedBtc,
            _feedUsdc,
            CBBTC,
            VolOracleV4Lib.EWMA6_ALPHA_1H_BPS,
            VolOracleV4Lib.EWMA24_ALPHA_1H_BPS,
            VolOracleV4Lib.MIN_USD_PAIR_VAR_BPS
        );
        if (ethUpdated) ethVolState = nextEth;
        if (btcUpdated) btcVolState = nextBtc;
        if (ethUpdated || btcUpdated) {
            emit VolatilityUpdated(
                ethVolState.fastEwmaVarBps,
                ethVolState.slowEwmaVarBps,
                btcVolState.fastEwmaVarBps,
                btcVolState.slowEwmaVarBps
            );
        }
    }

    function _previewVols()
        internal
        view
        returns (VolOracleV4Lib.DualVolState memory pvE, VolOracleV4Lib.DualVolState memory pvB)
    {
        (pvE,) = VolOracleV4Lib.computeUpdatedDualVol(
            ethVolState,
            CL_FACTORY,
            BRIDGE_WETH_USDC,
            SEQUENCER_FEED,
            _feedEth,
            _feedUsdc,
            WETH,
            VolOracleV4Lib.EWMA6_ALPHA_1H_BPS,
            VolOracleV4Lib.EWMA24_ALPHA_1H_BPS,
            VolOracleV4Lib.MIN_USD_PAIR_VAR_BPS
        );
        (pvB,) = VolOracleV4Lib.computeUpdatedDualVol(
            btcVolState,
            CL_FACTORY,
            BRIDGE_USDC_CBBTC,
            SEQUENCER_FEED,
            _feedBtc,
            _feedUsdc,
            CBBTC,
            VolOracleV4Lib.EWMA6_ALPHA_1H_BPS,
            VolOracleV4Lib.EWMA24_ALPHA_1H_BPS,
            VolOracleV4Lib.MIN_USD_PAIR_VAR_BPS
        );
    }

    /*//////////////////////////////////////////////////////////////
                      1-CLICK USDC ENTRY / EXIT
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
        if (idx == BUNKER_INDEX) {
            // 0% slippage 100% Idle USDC Cash Shelter deposit; price against FULL bunkerUsdc (P13-H01)!
            uint256 preFullUsdc = bunkerUsdc;
            uint256 uBefore = IERC20(USDC).balanceOf(address(this));
            IERC20(USDC).safeTransferFrom(msg.sender, address(this), usdcAmount);
            uint256 deltaU = IERC20(USDC).balanceOf(address(this)) - uBefore;
            bunkerUsdc = preFullUsdc + deltaU;

            if (supplyBefore == 0) {
                uint256 totalGenesis = deltaU * INITIAL_SHARES_PER_USDC_RAW;
                _mint(DEAD_ADDRESS, DEAD_SHARES);
                metaSharesOut = totalGenesis - DEAD_SHARES;
            } else {
                metaSharesOut = Math.mulDiv(deltaU, supplyBefore, preFullUsdc, Math.Rounding.Floor);
            }
        } else {
            address core = activeCoreVault();
            _preDepositSweepAndCompound(supplyBefore, idx, core);
            uint256 preFullCore = accountedCoreShares;
            (uint256 dCore,) =
                UsdcMetaV4ExecLib.depositUsdcIntoCore(_execCtx(), _telemetryCtx(), idx, core, usdcAmount, receiver);
            if (dCore == 0) revert InsufficientMetaSharesOut(0, minMetaSharesOut);
            accountedCoreShares = preFullCore + dCore;

            if (supplyBefore == 0) {
                uint256 totalGenesis = usdcAmount * INITIAL_SHARES_PER_USDC_RAW;
                _mint(DEAD_ADDRESS, DEAD_SHARES);
                metaSharesOut = totalGenesis - DEAD_SHARES;
            } else {
                metaSharesOut = Math.mulDiv(dCore, supplyBefore, preFullCore, Math.Rounding.Floor);
            }
        }

        if (metaSharesOut == 0 || metaSharesOut < minMetaSharesOut) {
            revert InsufficientMetaSharesOut(metaSharesOut, minMetaSharesOut);
        }
        _mint(receiver, metaSharesOut);
        _recordSameBlockDeposit(receiver, metaSharesOut);
        emit MetaDeposit(msg.sender, receiver, idx, usdcAmount, metaSharesOut);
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
        uint8 idx = activeIndex;
        uint256 aeroEligible = _consumeSameBlockTaint(msg.sender, metaShares);

        if (idx == BUNKER_INDEX) {
            uint256 uFree = unlockedBunkerUsdc();
            usdcOut = Math.mulDiv(metaShares, uFree, supplyBefore, Math.Rounding.Floor);
            if (usdcOut == 0) revert ZeroAmount();
            _burn(msg.sender, metaShares);
            bunkerUsdc -= usdcOut;
        } else {
            uint256 coreToBurn = Math.mulDiv(metaShares, unlockedCoreShares(), supplyBefore, Math.Rounding.Floor);
            if (coreToBurn == 0) revert ZeroAmount();
            _burn(msg.sender, metaShares);
            accountedCoreShares -= coreToBurn;
            usdcOut = UsdcMetaV4ExecLib.withdrawCoreToUsdc(
                _execCtx(), _telemetryCtx(), activeCoreVault(), coreToBurn, aeroEligible, actSupBefore
            );
        }

        if (usdcOut < minUsdcOut) revert InsufficientUsdcOut(usdcOut, minUsdcOut);
        IERC20(USDC).safeTransfer(receiver, usdcOut);
        emit MetaWithdraw(msg.sender, receiver, idx, metaShares, usdcOut);
    }

    /// @notice Unstoppable, swap-free, oracle-free escape hatch returning raw underlying tokens directly to `receiver`.
    function emergencyWithdrawUnderlying(uint256 metaShares, address receiver)
        external
        nonReentrant
        checkVaultsUnlocked
        returns (address token0, uint256 amount0, address token1, uint256 amount1)
    {
        if (metaShares == 0) revert ZeroAmount();
        if (receiver == address(0)) revert InvalidReceiver();

        uint256 supplyBefore = totalSupply();
        uint8 idx = activeIndex;
        _consumeSameBlockTaint(msg.sender, metaShares);

        if (idx == BUNKER_INDEX) {
            uint256 uSlice = Math.mulDiv(metaShares, unlockedBunkerUsdc(), supplyBefore, Math.Rounding.Floor);
            if (uSlice == 0) revert ZeroAmount();
            _burn(msg.sender, metaShares);
            bunkerUsdc -= uSlice;
            IERC20(USDC).safeTransfer(receiver, uSlice);
            emit MetaEmergencyWithdraw(msg.sender, receiver, idx, metaShares, USDC, uSlice, address(0), 0);
            return (USDC, uSlice, address(0), 0);
        }

        uint256 coreToBurn = Math.mulDiv(metaShares, unlockedCoreShares(), supplyBefore, Math.Rounding.Floor);
        if (coreToBurn == 0) revert ZeroAmount();
        _burn(msg.sender, metaShares);
        accountedCoreShares -= coreToBurn;

        address core = activeCoreVault();
        token0 = ICoreVault(core).TOKEN0();
        token1 = ICoreVault(core).TOKEN1();
        (amount0, amount1) = ICoreVault(core).withdraw(coreToBurn, 0, 0, receiver, false);
        emit MetaEmergencyWithdraw(msg.sender, receiver, idx, metaShares, token0, amount0, token1, amount1);
    }

    /*//////////////////////////////////////////////////////////////
              ASYMMETRIC RATIO ROTATION & AERO COMPOUNDING
    //////////////////////////////////////////////////////////////*/

    function rotate(uint8 targetIndex)
        external
        nonReentrant
        checkVaultsUnlocked
        returns (uint256 newCoreShares, uint256 aeroCompounded)
    {
        if (targetIndex > BUNKER_INDEX || targetIndex == activeIndex) revert InvalidTargetIndex(targetIndex);
        _tryUpdateVolatility();

        MetaVaultTelemetryLib.TelemetryCtx memory tctx = _telemetryCtx();
        uint256 tvlUsd = _currentTvlUsdX18(tctx);
        (bool ok, string memory reason, int256 curNet, int256 tgtNet) = MetaVaultV4TelemetryLib.validateOptimalUsdcV4(
            tctx,
            _vaults(),
            activeIndex,
            targetIndex,
            accountedCoreShares,
            accountedCoreShares,
            accountedCoreShares,
            tvlUsd,
            lastRotationAt,
            lastRegimeRotationAt,
            RE_ENTRY_COOLDOWN,
            ethVolState,
            btcVolState
        );
        if (!ok) revert RotationNotEligible(reason);

        uint8 oldIdx = activeIndex;
        uint256 navAfterUsd;

        UsdcMetaV4ExecLib.ResidualState memory curRes =
            UsdcMetaV4ExecLib.ResidualState({usdc: residualUsdc, weth: residualWeth, btc: residualBtc});
        UsdcMetaV4ExecLib.ResidualState memory nextRes;

        if (targetIndex == BUNKER_INDEX) {
            uint256 oldCoreBal = accountedCoreShares;
            uint256 oldLocked = lockedProfitCoreShares();
            (uint256 newU, uint256 aeroComp, uint256 aeroUsd, uint256 oldPrincipalUsd, uint256 navUsd) =
                UsdcMetaV4ExecLib.rotateCoreToCash(_execCtx(), tctx, activeCoreVault(), oldCoreBal, curRes);
            aeroCompounded = aeroComp;
            navAfterUsd = navUsd;

            // P3-5 Fix: size AERO lock against `oldPrincipalUsd + aeroUsd` (never debit AERO swap slippage from principal!)
            uint256 denomUsd = oldPrincipalUsd + aeroUsd;
            uint256 newAeroEq =
                (aeroUsd > 0 && denomUsd > 0) ? Math.mulDiv(newU, aeroUsd, denomUsd, Math.Rounding.Ceil) : 0;
            if (newAeroEq > newU) newAeroEq = newU;
            uint256 principalU = newU - newAeroEq;
            uint256 scaledLocked =
                oldCoreBal > 0 ? Math.mulDiv(oldLocked, principalU, oldCoreBal, Math.Rounding.Ceil) : 0;

            accountedCoreShares = 0;
            lockedCoreSharesRemaining = 0;
            bunkerUsdc = newU;
            _updateLock(true, scaledLocked, newAeroEq, newU);
            activeIndex = BUNKER_INDEX;
            lastRegimeRotationAt = uint40(block.timestamp);
        } else if (oldIdx == BUNKER_INDEX) {
            uint256 oldBunkerU = bunkerUsdc;
            uint256 oldLockedU = _vestRemaining(lockedBunkerUsdc);
            uint256 aeroUsd;
            uint256 oldPrincipalUsd;
            (newCoreShares, aeroCompounded, aeroUsd, oldPrincipalUsd, navAfterUsd, nextRes) = UsdcMetaV4ExecLib
                .rotateCashToCore(
                    _execCtx(), tctx, targetIndex, coreVaultAt(targetIndex), oldBunkerU, curRes
                );
            // P8-3 Fix: 6h-lock any wallet AERO swept on Cash Shelter -> LP re-entry (blocks 0%-slippage dilution bypass)
            uint256 denomUsd = oldPrincipalUsd + aeroUsd;
            uint256 newAeroEq =
                (aeroUsd > 0 && denomUsd > 0) ? Math.mulDiv(newCoreShares, aeroUsd, denomUsd, Math.Rounding.Ceil) : 0;
            if (newAeroEq > newCoreShares) newAeroEq = newCoreShares;
            uint256 principalSh = newCoreShares - newAeroEq;
            uint256 scaledLocked =
                oldBunkerU > 0 ? Math.mulDiv(oldLockedU, principalSh, oldBunkerU, Math.Rounding.Ceil) : 0;
            bunkerUsdc = 0;
            lockedBunkerUsdc = 0;
            accountedCoreShares = newCoreShares;
            _updateLock(false, scaledLocked, newAeroEq, newCoreShares);
            activeIndex = targetIndex;
            lastRegimeRotationAt = uint40(block.timestamp);
        } else {
            uint256 oldCoreBal = accountedCoreShares;
            uint256 oldLocked = lockedProfitCoreShares();
            uint256 aeroUsd;
            uint256 oldPrincipalUsd;
            (newCoreShares, aeroCompounded, aeroUsd, oldPrincipalUsd, navAfterUsd, nextRes) = UsdcMetaV4ExecLib
                .rotateCoreToCore(
                    _execCtx(), tctx, oldIdx, targetIndex, activeCoreVault(), coreVaultAt(targetIndex), oldCoreBal, curRes
                );
            uint256 denomUsd = oldPrincipalUsd + aeroUsd;
            uint256 newAeroEq =
                (aeroUsd > 0 && denomUsd > 0) ? Math.mulDiv(newCoreShares, aeroUsd, denomUsd, Math.Rounding.Ceil) : 0;
            if (newAeroEq > newCoreShares) newAeroEq = newCoreShares;
            uint256 oldPrincipalNewSh = newCoreShares - newAeroEq;
            uint256 scaledLocked =
                oldCoreBal > 0 ? Math.mulDiv(oldLocked, oldPrincipalNewSh, oldCoreBal, Math.Rounding.Ceil) : 0;

            accountedCoreShares = newCoreShares;
            _updateLock(false, scaledLocked, newAeroEq, newCoreShares);
            activeIndex = targetIndex;
            if ((oldIdx <= 1 ? 1 : 2) != (targetIndex <= 1 ? 1 : 2)) {
                lastRegimeRotationAt = uint40(block.timestamp);
            }
        }

        residualUsdc = nextRes.usdc;
        residualWeth = nextRes.weth;
        residualBtc = nextRes.btc;

        if (aeroCompounded > 0) cumulativeAeroCompounded += aeroCompounded;
        lastRotationAt = uint40(block.timestamp);
        unchecked {
            ++totalRotations;
        }
        emit MetaRotated(oldIdx, targetIndex, msg.sender, curNet, tgtNet, aeroCompounded, navAfterUsd);
    }

    function compoundAero()
        external
        nonReentrant
        checkVaultsUnlocked
        returns (uint256 aeroSpent, uint256 coreSharesAdded)
    {
        if (activeIndex == BUNKER_INDEX) revert RotationNotEligible("In USDC Cash Shelter");
        _tryUpdateVolatility();
        return _compoundAeroInternal(activeIndex, activeCoreVault(), false);
    }

    /*//////////////////////////////////////////////////////////////
                          INTERNAL HELPERS
    //////////////////////////////////////////////////////////////*/

    function _preDepositSweepAndCompound(uint256 supplyBefore, uint8 idx, address activeCore) internal {
        if (supplyBefore == 0 || accountedCoreShares == 0) return;
        if (
            ICoreVault(activeCore).pendingAero(address(this)) > 0
                || ICoreVault(activeCore).getAeroStreamState().hadLockedDeposit
        ) {
            ICoreVault(activeCore).claimRewards(address(this));
        }
        if (
            MetaVaultV4TelemetryLib.shouldPreDepositCompound(
                _telemetryCtx(),
                address(this),
                MIN_COMPOUND_AERO,
                PRE_DEPOSIT_COMPOUND_MIN_USD_X18,
                residualWeth,
                residualBtc,
                residualUsdc
            )
        ) {
            _compoundAeroInternal(idx, activeCore, true);
        }
    }

    function _compoundAeroInternal(uint8 idx, address activeCore, bool isPreDepositHook)
        internal
        returns (uint256 aeroSpent, uint256 coreSharesAdded)
    {
        UsdcMetaV4ExecLib.ResidualState memory curRes =
            UsdcMetaV4ExecLib.ResidualState({usdc: residualUsdc, weth: residualWeth, btc: residualBtc});
        UsdcMetaV4ExecLib.ResidualState memory nextRes;
        (aeroSpent, coreSharesAdded, nextRes) =
            UsdcMetaV4ExecLib.compoundAeroIntoCore(_execCtx(), _telemetryCtx(), idx, activeCore, isPreDepositHook, curRes);
        if (aeroSpent == 0 && coreSharesAdded == 0) return (0, 0);
        if (coreSharesAdded == 0) revert RotationNotEligible("Zero compound shares");

        residualUsdc = nextRes.usdc;
        residualWeth = nextRes.weth;
        residualBtc = nextRes.btc;
        uint256 curLocked = lockedProfitCoreShares();
        uint256 nextTotal = accountedCoreShares + coreSharesAdded;
        _updateLock(false, curLocked, coreSharesAdded, nextTotal);
        accountedCoreShares = nextTotal;
        if (aeroSpent > 0) cumulativeAeroCompounded += aeroSpent;
        emit MetaAeroCompounded(msg.sender, idx, aeroSpent, coreSharesAdded);
    }

    function _updateLock(bool isBunker, uint256 existingLocked, uint256 newlyAdded, uint256 totalAfter) internal {
        uint256 combined = existingLocked + newlyAdded;
        if (totalAfter > 1 && combined >= totalAfter) combined = totalAfter - 1;
        else if (combined > totalAfter) combined = totalAfter;
        if (combined == 0) {
            if (isBunker) lockedBunkerUsdc = 0;
            else lockedCoreSharesRemaining = 0;
            lastUnlockUpdate = uint40(block.timestamp);
            unlockFinish = uint40(block.timestamp);
            return;
        }
        if (isBunker) lockedBunkerUsdc = combined;
        else lockedCoreSharesRemaining = combined;
        if (newlyAdded > 0) {
            uint256 remSec = block.timestamp < unlockFinish ? unlockFinish - block.timestamp : 0;
            uint256 wDur = (existingLocked * remSec + newlyAdded * uint256(UNLOCK_DURATION)) / combined;
            if (wDur == 0) wDur = 1;
            if (wDur > UNLOCK_DURATION) wDur = UNLOCK_DURATION;
            lastUnlockUpdate = uint40(block.timestamp);
            unlockFinish = uint40(block.timestamp + wDur);
        } else {
            lastUnlockUpdate = uint40(block.timestamp);
        }
    }

    function _currentTvlUsdX18(MetaVaultTelemetryLib.TelemetryCtx memory tctx) internal view returns (uint256) {
        (uint256 pEth, uint256 pBtc, uint256 pUsdc) = MetaVaultTelemetryLib.readCorePrices(tctx);
        if (activeIndex == BUNKER_INDEX) {
            return Math.mulDiv(bunkerUsdc, pUsdc, 1e6);
        }
        return MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, activeCoreVault(), accountedCoreShares, pEth, pBtc, pUsdc);
    }

    function _evalRotation() internal view returns (MetaVaultV4TelemetryLib.UsdcEval memory) {
        MetaVaultTelemetryLib.TelemetryCtx memory tctx = _telemetryCtx();
        (VolOracleV4Lib.DualVolState memory pvE, VolOracleV4Lib.DualVolState memory pvB) = _previewVols();
        return MetaVaultV4TelemetryLib.evaluateUsdcV4(
            tctx,
            _vaults(),
            activeIndex,
            accountedCoreShares,
            accountedCoreShares,
            accountedCoreShares,
            _currentTvlUsdX18(tctx),
            lastRotationAt,
            lastRegimeRotationAt,
            RE_ENTRY_COOLDOWN,
            pvE,
            pvB
        );
    }

    function _vestRemaining(uint256 rem) internal view returns (uint256) {
        if (rem == 0 || block.timestamp >= unlockFinish) return 0;
        uint256 dur = unlockFinish - lastUnlockUpdate;
        if (dur == 0) return 0;
        return Math.mulDiv(rem, unlockFinish - block.timestamp, dur, Math.Rounding.Ceil);
    }

    function _recordSameBlockDeposit(address receiver, uint256 shares) internal {
        if (sameBlockDepositBlock[receiver] != block.number) {
            sameBlockDepositBlock[receiver] = block.number;
            sameBlockDepositShares[receiver] = shares;
        } else {
            sameBlockDepositShares[receiver] += shares;
        }
    }

    function _consumeSameBlockTaint(address account, uint256 shares) internal returns (uint256 eligible) {
        if (sameBlockDepositBlock[account] != block.number) return shares;
        uint256 tainted = sameBlockDepositShares[account];
        uint256 usedTaint = shares < tainted ? shares : tainted;
        sameBlockDepositShares[account] = tainted - usedTaint;
        return shares - usedTaint;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (to == DEAD_ADDRESS && from != address(0)) revert InvalidReceiver();
        super._update(from, to, value);
        if (from != address(0) && to != address(0) && from != to && value > 0) {
            if (sameBlockDepositBlock[from] == block.number && sameBlockDepositShares[from] > 0) {
                uint256 move = value < sameBlockDepositShares[from] ? value : sameBlockDepositShares[from];
                sameBlockDepositShares[from] -= move;
                _recordSameBlockDeposit(to, move);
            }
        }
    }

    function _vaults() internal view returns (address[4] memory) {
        return [VAULT_0, VAULT_1, VAULT_2, VAULT_3];
    }

    function _execCtx() internal view returns (UsdcMetaV4ExecLib.ExecCtx memory) {
        return UsdcMetaV4ExecLib.ExecCtx({
            sequencerFeed: SEQUENCER_FEED,
            usdc: USDC,
            weth: WETH,
            cbbtc: CBBTC,
            aero: AERO,
            poolEthCl50: ICoreVault(VAULT_0).POOL(),
            poolEthCl100: ICoreVault(VAULT_1).POOL(),
            poolBtcCl50: ICoreVault(VAULT_2).POOL(),
            poolBtcCl100: ICoreVault(VAULT_3).POOL(),
            bridgeWethCbBtc: BRIDGE_WETH_CBBTC,
            bridgeWethCbBtcAlt: BRIDGE_WETH_CBBTC_ALT,
            aeroWethPool: AERO_WETH_POOL
        });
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
}
