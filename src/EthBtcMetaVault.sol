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
import {EthBtcMetaExecLib} from "./libraries/EthBtcMetaExecLib.sol";

/// @title EthBtcMetaVault
/// @notice 100% Immutable, ownerless, 0%-fee Freevert v3 4-Slot Dynamic ETH/BTC Meta-Vault (`fvMETA-ETHBTC`).
/// @dev Allocates 100% of capital into the highest Net-of-LVR (`Live_APR - LVR(EWMA48)`) live `WETH/cbBTC` `CoreVault`:
///      0: ETH/BTC CL1  Tight (+/-1.5%, 150t)
///      1: ETH/BTC CL10 Tight (+/-1.5%, 150t)
///      2: ETH/BTC CL1  Wide Bunker (+/-25.0%, 2500t, ~16x lower LVR during ETH/BTC decoupling regimes)
///      3: ETH/BTC CL10 Wide Bunker (+/-25.0%, 2500t)
///      Features zero-swap same-width CL1 <-> CL10 hops (15m CD, +15% hurdle), asymmetric Tight <-> Wide regime
///      switches (24h CD, +25% hurdle; widening has no positive net floor, tightening requires >= 0%), 1-hop
///      `$AERO -> WETH` auto-compounding with 6h linear lock, 1-click `WETH` & `USDC` entry/exit, and unstoppable escape hatch.
contract EthBtcMetaVault is ERC20, ICLSwapCallback {
    using SafeERC20 for IERC20;

    /*//////////////////////////////////////////////////////////////
                                CONSTANTS
    //////////////////////////////////////////////////////////////*/

    uint8 public constant VAULT_COUNT = 4;
    address public constant DEAD_ADDRESS = 0x000000000000000000000000000000000000dEaD;

    uint256 public constant DEAD_SHARES = 1e15; // $0.001 permanently locked at genesis (INV-01)
    uint256 public constant MIN_INITIAL_USD_X18 = 2e18; // $2.00 minimum genesis seed (safe to BTC=$320k)
    uint256 public constant MIN_COMPOUND_AERO = 1e15; // 0.001 AERO
    uint256 public constant PRE_DEPOSIT_COMPOUND_MIN_USD_X18 = 2e18; // $2.00 BTC-safe pre-deposit floor

    uint32 public constant UNLOCK_DURATION = 21_600; // 6h linear vest on compounded AERO profit (INV-08)
    uint32 public constant TWIN_HOP_COOLDOWN = 900; // 15m for $0-swap same-width CL1 <-> CL10 hops
    uint32 public constant WIDTH_HOP_COOLDOWN = 86_400; // 24h anti-churn cooldown for Tight <-> Wide switches
    uint32 public constant DEAD_GAUGE_COOLDOWN = 1_800; // 30m emergency fast-track on dead/weak active gauge

    int256 public constant TWIN_HURDLE_NET_BPS = 1_500; // +15.0% Net-of-LVR advantage for same-width twin hop
    int256 public constant WIDTH_HURDLE_NET_BPS = 2_500; // +25.0% Net-of-LVR advantage for Tight <-> Wide hop
    uint256 public constant MIN_ROTATION_TVL_USD_X18 = 1e17; // $0.10 minimum TVL to rotate

    uint64 public constant INITIAL_ETHBTC_VAR_BPS = 729; // 27.0% annualized ETH/BTC pair vol prior (365d median)

    bytes32 private constant REENTRANCY_GUARD_SLOT =
        0x74c2e1961fb157be90fb2df5b40812d9b7e2063db37a57f2d61f849d4b7d9801;
    bytes32 private constant EXPECTED_SWAP_POOL_SLOT =
        0x74c2e1961fb157be90fb2df5b40812d9b7e2063db37a57f2d61f849d4b7d9802;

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
    address public immutable AERO_WETH_POOL;
    address public immutable SEQUENCER_FEED;

    address public immutable VAULT_0; // ETH/BTC CL1  Tight (+/-1.5%)
    address public immutable VAULT_1; // ETH/BTC CL10 Tight (+/-1.5%)
    address public immutable VAULT_2; // ETH/BTC CL1  Wide  (+/-25.0%)
    address public immutable VAULT_3; // ETH/BTC CL10 Wide  (+/-25.0%)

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

    // 1-slot EWMA48 ETH/BTC pair realized-variance oracle (with 6x4h CLPoolTape backfill)
    VolOracleLib.AssetVolState public ethBtcVolState;

    /*//////////////////////////////////////////////////////////////
                            SNAPSHOT STRUCT
    //////////////////////////////////////////////////////////////*/

    struct EthBtcSnapshot {
        uint8 activeIndex;
        address activeCoreVault;
        uint8 activeWidthGroup; // 0 = Tight (+/-1.5%), 1 = Wide (+/-25.0%)
        uint256 totalSupply;
        uint256 accountedCoreShares;
        uint256 unlockedCoreShares;
        uint256 lockedProfitCoreShares;
        uint256 tvlUsdX18;
        uint256 tvlWethX18;
        uint256 sharePriceUsdX18;
        uint256 sharePriceWethX18;
        uint256 currentLiveAprBps;
        int256 currentNetAprBps;
        uint256[4] candidateVaultsAprBps;
        uint256[4] candidateVaultsLvrBps;
        int256[4] candidateVaultsNetAprBps;
        bool[4] candidateEligible;
        address[4] candidateCoreVaults;
        uint64 ethBtcEwmaVarBps;
        uint40 ethBtcVolUpdatedAt;
        bool canRotateNow;
        uint8 recommendedTargetIndex;
        string rotationReason;
        uint40 lastRotationAt;
        uint32 totalRotations;
        uint256 cumulativeAeroCompounded;
        uint256 pendingAero;
        uint256 userMetaShares;
        uint256 userValueUsdX18;
        uint256 userValueWethX18;
        uint256 userWalletWeth;
        uint256 userWalletUsdc;
    }

    struct InitParams {
        address factory;
        address router;
        address usdc;
        address bridgeWethUsdc;
        address bridgeUsdcCbBtc;
        address bridgeWethCbBtc;
        address aeroWethPool;
        address[4] candidateCoreVaults;
        uint8 initialActiveIndex;
    }

    /*//////////////////////////////////////////////////////////////
                                EVENTS
    //////////////////////////////////////////////////////////////*/

    event MetaDeposit(
        address indexed sender,
        address indexed receiver,
        uint8 indexed activeIdx,
        address tokenIn,
        uint256 amountIn,
        uint256 metaSharesOut,
        uint256 coreSharesAdded
    );

    event MetaWithdraw(
        address indexed sender,
        address indexed receiver,
        uint8 indexed activeIdx,
        address tokenOut,
        uint256 metaSharesBurned,
        uint256 amountOut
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

    event VolatilityUpdated(uint64 ethBtcVarBps, int24 ethBtcTick);

    /*//////////////////////////////////////////////////////////////
                                ERRORS
    //////////////////////////////////////////////////////////////*/

    error InvalidConfiguration();
    error InvalidReceiver();
    error ReentrancyLocked();
    error UnderlyingVaultLocked();
    error UnauthorizedSwapCallback(address caller);
    error ZeroAmount();
    error InitialDepositTooSmall(uint256 providedUsdX18, uint256 minRequiredUsdX18);
    error InsufficientMetaSharesOut(uint256 actual, uint256 minRequired);
    error InsufficientOutput(uint256 actual, uint256 minRequired);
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

    constructor(InitParams memory init) ERC20("Freevert Dynamic ETH/BTC Meta-Vault", "fvMETA-ETHBTC") {
        if (
            init.factory == address(0) || init.router == address(0) || init.usdc == address(0)
                || init.bridgeWethUsdc == address(0) || init.bridgeUsdcCbBtc == address(0)
                || init.bridgeWethCbBtc == address(0) || init.aeroWethPool == address(0)
                || init.initialActiveIndex >= VAULT_COUNT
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
        USDC = init.usdc;
        SEQUENCER_FEED = vf.SEQUENCER_UPTIME_FEED();

        BRIDGE_WETH_USDC = init.bridgeWethUsdc;
        BRIDGE_USDC_CBBTC = init.bridgeUsdcCbBtc;
        BRIDGE_WETH_CBBTC = init.bridgeWethCbBtc;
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

        address v0t0 = ICoreVault(VAULT_0).TOKEN0();
        address v0t1 = ICoreVault(VAULT_0).TOKEN1();
        if (v0t0 != WETH && v0t1 != WETH) revert InvalidConfiguration();
        CBBTC = v0t0 == WETH ? v0t1 : v0t0;

        if (
            !_vaultMatchesPair(VAULT_1, WETH, CBBTC) || !_vaultMatchesPair(VAULT_2, WETH, CBBTC)
                || !_vaultMatchesPair(VAULT_3, WETH, CBBTC)
        ) {
            revert InvalidConfiguration();
        }

        // Enforce strict 2x2 twin topology: (0,2) share pool A (CL1), (1,3) share pool B (CL10), pool A != pool B,
        // and Slots 2 & 3 are genuine Wide Bunkers (>= +/-10%, strictly wider than Tight Slots 0 & 1).
        address poolA = ICoreVault(VAULT_0).POOL();
        address poolB = ICoreVault(VAULT_1).POOL();
        if (poolA == poolB || ICoreVault(VAULT_2).POOL() != poolA || ICoreVault(VAULT_3).POOL() != poolB) {
            revert InvalidConfiguration();
        }
        int24 hw0 = ICoreVault(VAULT_0).strategyParams().halfWidthTicks;
        int24 hw1 = ICoreVault(VAULT_1).strategyParams().halfWidthTicks;
        int24 hw2 = ICoreVault(VAULT_2).strategyParams().halfWidthTicks;
        int24 hw3 = ICoreVault(VAULT_3).strategyParams().halfWidthTicks;
        if (hw2 < 1_000 || hw3 < 1_000 || hw2 <= hw0 || hw3 <= hw1) {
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

        _feedEth = vf.canonicalFeeds(WETH);
        _feedBtc = vf.canonicalFeeds(CBBTC);
        _feedUsdc = vf.canonicalFeeds(USDC);
        _feedAero = vf.canonicalFeeds(AERO);

        if (_feedEth.feed == address(0) || _feedBtc.feed == address(0) || _feedUsdc.feed == address(0)) {
            revert InvalidConfiguration();
        }

        activeIndex = init.initialActiveIndex;
        lastRotationAt = uint40(block.timestamp);
        lastRegimeRotationAt = uint40(block.timestamp);

        ethBtcVolState = VolOracleLib.AssetVolState({
            ewmaAnnVarBps: INITIAL_ETHBTC_VAR_BPS,
            lastTick: _readSeedTick(BRIDGE_WETH_CBBTC),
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
        revert InvalidTargetIndex(index);
    }

    function widthGroupOf(uint8 index) public pure returns (uint8) {
        if (index <= 1) return 0; // Tight (+/-1.5%)
        if (index <= 3) return 1; // Wide (+/-25.0%)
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
                PERMISSIONLESS EWMA48 VOLATILITY POKE
    //////////////////////////////////////////////////////////////*/

    function pokeVolatility() external nonReentrant returns (bool updated) {
        return _tryUpdateVolatility();
    }

    function _tryUpdateVolatility() internal returns (bool updated) {
        VolOracleLib.AssetVolState memory nextVol;
        (nextVol, updated) = VolOracleLib.computeUpdatedVolState(
            ethBtcVolState,
            CL_FACTORY,
            BRIDGE_WETH_CBBTC,
            SEQUENCER_FEED,
            _feedEth,
            _feedBtc,
            WETH,
            VolOracleLib.EWMA48_ALPHA_1H_BPS,
            VolOracleLib.MIN_ETHBTC_VAR_BPS
        );
        if (updated) {
            ethBtcVolState = nextVol;
            emit VolatilityUpdated(nextVol.ewmaAnnVarBps, nextVol.lastTick);
        }
    }

    function _previewVolState() internal view returns (VolOracleLib.AssetVolState memory v) {
        (v,) = VolOracleLib.computeUpdatedVolState(
            ethBtcVolState,
            CL_FACTORY,
            BRIDGE_WETH_CBBTC,
            SEQUENCER_FEED,
            _feedEth,
            _feedBtc,
            WETH,
            VolOracleLib.EWMA48_ALPHA_1H_BPS,
            VolOracleLib.MIN_ETHBTC_VAR_BPS
        );
    }

    /*//////////////////////////////////////////////////////////////
                1-CLICK WETH & USDC ENTRY / EXIT + ESCAPE HATCH
    //////////////////////////////////////////////////////////////*/

    function depositWeth(uint256 wethAmount, uint256 minMetaSharesOut, address receiver)
        external
        nonReentrant
        checkVaultsUnlocked
        returns (uint256 metaSharesOut)
    {
        if (wethAmount == 0) revert ZeroAmount();
        if (receiver == address(0) || receiver == DEAD_ADDRESS) revert InvalidReceiver();
        _tryUpdateVolatility();

        uint256 supplyBefore = totalSupply();
        uint8 idx = activeIndex;
        address activeCore = coreVaultAt(idx);

        _preDepositSweepAndCompound(supplyBefore, idx, activeCore);

        (uint256 deltaCore, uint256 depositedUsdX18) =
            EthBtcMetaExecLib.executeDepositWeth(_execCtx(), _telemetryCtx(), activeCore, wethAmount, receiver);

        metaSharesOut = _finalizeDepositMint(supplyBefore, deltaCore, depositedUsdX18, minMetaSharesOut, receiver);
        emit MetaDeposit(msg.sender, receiver, idx, WETH, wethAmount, metaSharesOut, deltaCore);
    }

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
        uint8 idx = activeIndex;
        address activeCore = coreVaultAt(idx);

        _preDepositSweepAndCompound(supplyBefore, idx, activeCore);

        (uint256 deltaCore, uint256 depositedUsdX18) =
            EthBtcMetaExecLib.executeDepositUsdc(_execCtx(), _telemetryCtx(), activeCore, usdcAmount, receiver);

        metaSharesOut = _finalizeDepositMint(supplyBefore, deltaCore, depositedUsdX18, minMetaSharesOut, receiver);
        emit MetaDeposit(msg.sender, receiver, idx, USDC, usdcAmount, metaSharesOut, deltaCore);
    }

    function withdrawWeth(uint256 metaShares, uint256 minWethOut, address receiver)
        external
        nonReentrant
        checkVaultsUnlocked
        returns (uint256 wethOut)
    {
        if (metaShares == 0) revert ZeroAmount();
        if (receiver == address(0)) revert InvalidReceiver();
        _tryUpdateVolatility();

        uint256 supplyBefore = totalSupply();
        uint256 actSupBefore = activeSupply();
        uint256 coreToBurn = Math.mulDiv(metaShares, unlockedCoreShares(), supplyBefore, Math.Rounding.Floor);
        if (coreToBurn == 0) revert ZeroAmount();

        uint256 aeroEligibleShares = _consumeSameBlockTaint(msg.sender, metaShares);
        _burn(msg.sender, metaShares);
        accountedCoreShares -= coreToBurn;
        _advanceSettledCheckpoint(accountedCoreShares, true);

        uint8 idx = activeIndex;
        // Red-team 4-slot fix: even slots (0,2) live on CL1 -> twin is VAULT_1 (CL10); odd slots (1,3) live on CL10 -> VAULT_0 (CL1)
        address altPool = (idx & 1) == 0 ? ICoreVault(VAULT_1).POOL() : ICoreVault(VAULT_0).POOL();
        wethOut = EthBtcMetaExecLib.executeWithdrawToWeth(
            _execCtx(), _telemetryCtx(), coreVaultAt(idx), altPool, coreToBurn, aeroEligibleShares, actSupBefore
        );
        if (wethOut < minWethOut) revert InsufficientOutput(wethOut, minWethOut);

        IERC20(WETH).safeTransfer(receiver, wethOut);
        emit MetaWithdraw(msg.sender, receiver, idx, WETH, metaShares, wethOut);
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
        uint256 coreToBurn = Math.mulDiv(metaShares, unlockedCoreShares(), supplyBefore, Math.Rounding.Floor);
        if (coreToBurn == 0) revert ZeroAmount();

        uint256 aeroEligibleShares = _consumeSameBlockTaint(msg.sender, metaShares);
        _burn(msg.sender, metaShares);
        accountedCoreShares -= coreToBurn;
        _advanceSettledCheckpoint(accountedCoreShares, true);

        uint8 idx = activeIndex;
        usdcOut = EthBtcMetaExecLib.executeWithdrawToUsdc(
            _execCtx(), _telemetryCtx(), coreVaultAt(idx), coreToBurn, aeroEligibleShares, actSupBefore
        );
        if (usdcOut < minUsdcOut) revert InsufficientOutput(usdcOut, minUsdcOut);

        IERC20(USDC).safeTransfer(receiver, usdcOut);
        emit MetaWithdraw(msg.sender, receiver, idx, USDC, metaShares, usdcOut);
    }

    /// @notice Unstoppable, swap-free, oracle-free escape hatch returning raw `WETH + cbBTC` directly to `receiver`.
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
        4-SLOT NET-OF-LVR ROTATION & 1-HOP AERO AUTO-COMPOUNDING
    //////////////////////////////////////////////////////////////*/

    function rotate(uint8 targetIndex)
        external
        nonReentrant
        checkVaultsUnlocked
        returns (uint256 newCoreShares, uint256 aeroCompounded)
    {
        if (targetIndex >= VAULT_COUNT || targetIndex == activeIndex) {
            revert InvalidTargetIndex(targetIndex);
        }
        _tryUpdateVolatility();

        MetaVaultTelemetryLib.TelemetryCtx memory tctx = _telemetryCtx();
        (uint256 settled1h, uint256 settled18h) = _effectiveSettledCoreShares();
        (bool ok, string memory reason, int256 curNetBps, int256 tgtNetBps) = MetaVaultTelemetryLib
            .validateOptimalEthBtcTarget(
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
            ethBtcVolState
        );
        if (!ok) revert RotationNotEligible(reason);

        uint8 oldIdx = activeIndex;
        uint256 oldCoreBal = accountedCoreShares;
        uint256 oldLocked = lockedProfitCoreShares();
        address altTargetPool = (targetIndex & 1) == 0 ? ICoreVault(VAULT_1).POOL() : ICoreVault(VAULT_0).POOL();

        uint256 aeroUsdX18;
        uint256 oldPrincipalUsdX18;
        uint256 usdAfterX18;
        (newCoreShares, aeroCompounded, aeroUsdX18, oldPrincipalUsdX18, usdAfterX18) = EthBtcMetaExecLib
            .executeTwinRotation(
            _execCtx(), tctx, coreVaultAt(oldIdx), coreVaultAt(targetIndex), altTargetPool, oldCoreBal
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
        if (widthGroupOf(oldIdx) != widthGroupOf(targetIndex)) {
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

    /*//////////////////////////////////////////////////////////////
                        LIVE TELEMETRY & SNAPSHOT VIEWS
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
        VolOracleLib.AssetVolState memory v = _previewVolState();
        (uint256 settled1h, uint256 settled18h) = _effectiveSettledCoreShares();
        (shouldRotate, bestTargetIndex,, currentNetAprBps, bestNetAprBps, reason,,,,) = MetaVaultTelemetryLib
            .evaluateEthBtcCandidates(
            _telemetryCtx(),
            _vaultArray(),
            activeIndex,
            accountedCoreShares,
            settled1h,
            settled18h,
            totalValueUsdX18(),
            lastRotationAt,
            lastRegimeRotationAt,
            v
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

    function getMetaVaultSnapshot(address user) external view returns (EthBtcSnapshot memory snap) {
        MetaVaultTelemetryLib.TelemetryCtx memory tctx = _telemetryCtx();
        (uint256 pEth,,,) = MetaVaultTelemetryLib.tryReadPrices(tctx);

        snap.activeIndex = activeIndex;
        snap.activeCoreVault = coreVaultAt(snap.activeIndex);
        snap.activeWidthGroup = widthGroupOf(snap.activeIndex);
        snap.totalSupply = totalSupply();
        snap.accountedCoreShares = accountedCoreShares;
        snap.lockedProfitCoreShares = lockedProfitCoreShares();
        snap.unlockedCoreShares = unlockedCoreShares();

        snap.tvlUsdX18 = totalValueUsdX18();
        snap.tvlWethX18 = pEth > 0 ? Math.mulDiv(snap.tvlUsdX18, 1e18, pEth) : 0;
        snap.sharePriceUsdX18 =
            snap.totalSupply > 0 ? Math.mulDiv(snap.tvlUsdX18, 1e18, snap.totalSupply) : 1e18;
        snap.sharePriceWethX18 =
            (snap.totalSupply > 0 && pEth > 0) ? Math.mulDiv(snap.tvlWethX18, 1e18, snap.totalSupply) : 0;

        VolOracleLib.AssetVolState memory v = _previewVolState();
        snap.ethBtcEwmaVarBps = v.ewmaAnnVarBps;
        snap.ethBtcVolUpdatedAt = v.lastUpdatedAt;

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
        ) = MetaVaultTelemetryLib.evaluateEthBtcCandidates(
            tctx,
            snap.candidateCoreVaults,
            snap.activeIndex,
            snap.accountedCoreShares,
            settled1h,
            settled18h,
            snap.tvlUsdX18,
            lastRotationAt,
            lastRegimeRotationAt,
            v
        );

        snap.lastRotationAt = lastRotationAt;
        snap.totalRotations = totalRotations;
        snap.cumulativeAeroCompounded = cumulativeAeroCompounded;
        snap.pendingAero = ICoreVault(snap.activeCoreVault).pendingAero(address(this))
            + IERC20(AERO).balanceOf(address(this));

        if (user != address(0)) {
            snap.userMetaShares = balanceOf(user);
            snap.userValueUsdX18 =
                snap.totalSupply > 0 ? Math.mulDiv(snap.tvlUsdX18, snap.userMetaShares, snap.totalSupply) : 0;
            snap.userValueWethX18 =
                snap.totalSupply > 0 ? Math.mulDiv(snap.tvlWethX18, snap.userMetaShares, snap.totalSupply) : 0;
            snap.userWalletWeth = IERC20(WETH).balanceOf(user);
            snap.userWalletUsdc = IERC20(USDC).balanceOf(user);
        }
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

    function _finalizeDepositMint(
        uint256 supplyBefore,
        uint256 deltaCore,
        uint256 depositedUsdX18,
        uint256 minMetaSharesOut,
        address receiver
    ) internal returns (uint256 metaSharesOut) {
        if (deltaCore == 0) revert InsufficientMetaSharesOut(0, minMetaSharesOut);

        if (supplyBefore == 0) {
            if (depositedUsdX18 < MIN_INITIAL_USD_X18) {
                revert InitialDepositTooSmall(depositedUsdX18, MIN_INITIAL_USD_X18);
            }
            _mint(DEAD_ADDRESS, DEAD_SHARES);
            metaSharesOut = depositedUsdX18 - DEAD_SHARES;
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
    }

    function _compoundAeroInternal(uint8 idx, address activeCore, bool isPreDepositHook)
        internal
        returns (uint256 aeroSpent, uint256 coreSharesAdded)
    {
        (aeroSpent, coreSharesAdded) =
            EthBtcMetaExecLib.executeCompoundAero(_execCtx(), _telemetryCtx(), activeCore, isPreDepositHook);
        if (aeroSpent == 0 || coreSharesAdded == 0) return (0, 0);

        uint256 existingLocked = lockedProfitCoreShares();
        uint256 nextTotalCore = accountedCoreShares + coreSharesAdded;
        _updateProfitLock(existingLocked, coreSharesAdded, nextTotalCore);

        accountedCoreShares = nextTotalCore;
        _advanceSettledCheckpoint(nextTotalCore, false);
        cumulativeAeroCompounded += aeroSpent;

        emit MetaAeroCompounded(msg.sender, idx, aeroSpent, coreSharesAdded);
    }

    function _vaultArray() internal view returns (address[4] memory arr) {
        arr[0] = VAULT_0;
        arr[1] = VAULT_1;
        arr[2] = VAULT_2;
        arr[3] = VAULT_3;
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

    function _execCtx() internal view returns (EthBtcMetaExecLib.ExecCtx memory) {
        return EthBtcMetaExecLib.ExecCtx({
            router: ROUTER,
            sequencerFeed: SEQUENCER_FEED,
            usdc: USDC,
            weth: WETH,
            cbbtc: CBBTC,
            aero: AERO,
            bridgeWethUsdc: BRIDGE_WETH_USDC,
            bridgeUsdcCbBtc: BRIDGE_USDC_CBBTC,
            bridgeWethCbBtc: BRIDGE_WETH_CBBTC,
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
            uint256 weightedDur = (existingLocked * remSec + newlyAddedProfit * uint256(UNLOCK_DURATION)) / combined;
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
                || ICoreVault(VAULT_3).isLocked()
        ) {
            revert UnderlyingVaultLocked();
        }
    }
}
