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
import {EthBtcMetaV4ExecLib} from "./EthBtcMetaV4ExecLib.sol";

/// @title EthBtcMetaVaultV4
/// @notice 100% Immutable, ownerless, 0%-fee Freevert v4 Dynamic ETH/BTC Meta-Vault (`fvMETA-ETHBTC v4`).
/// @dev Allocates 100% of capital across 3 regimes:
///      0: WETH/cbBTC CL1  CoreVaultV4 (±1.00%, Zero-Swap Oracle-Anchored Single-Sided + AUTO AERO <-> FEE)
///      1: WETH/cbBTC CL10 CoreVaultV4 (±1.00%, Zero-Swap Oracle-Anchored Single-Sided + AUTO AERO <-> FEE)
///      2: Built-In Idle 50/50 WETH + cbBTC Spot Bunker (0.00% LVR, 0% external protocol risk, 0 NFTs)
///      Driven by Dual-Speed EWMA (12h fast / 24h slow) + Asymmetric Ratio Hurdles:
///      - Fast De-Risk (LP -> Bunker): 1h cooldown, `fastEwmaVarBps` ONLY, `APR/LVR(fast) < 1.0x`.
///      - Re-Entry (Bunker -> LP): 6h cooldown, `max(fast, slow)`, `APR/LVR(max) >= 1.3x` (zero ping-pong invariant).
contract EthBtcMetaVaultV4 is ERC20, ICLSwapCallback {
    using SafeERC20 for IERC20;

    uint8 public constant VAULT_COUNT = 2;
    uint8 public constant BUNKER_INDEX = MetaVaultV4TelemetryLib.ETHBTC_BUNKER_INDEX; // 2
    uint32 public constant RE_ENTRY_COOLDOWN = MetaVaultV4TelemetryLib.ETHBTC_RE_ENTER_COOLDOWN; // 6 hours
    address public constant DEAD_ADDRESS = 0x000000000000000000000000000000000000dEaD;

    uint256 public constant DEAD_SHARES = 1e15;
    uint256 internal constant MIN_INITIAL_USD_X18 = 20e18;
    uint256 internal constant MIN_COMPOUND_AERO = 1e15;
    uint256 internal constant PRE_DEPOSIT_COMPOUND_MIN_USD_X18 = 2e18;
    uint32 internal constant UNLOCK_DURATION = 21_600; // 6h linear profit vesting
    uint64 internal constant INITIAL_ETHBTC_VAR_BPS = 729; // 27% annualized pair vol prior

    bytes32 private constant REENTRANCY_GUARD_SLOT =
        0x74c2e1961fb157be90fb2df5b40812d9b7e2063db37a57f2d61f849d4b7d9901;
    bytes32 private constant EXPECTED_SWAP_POOL_SLOT =
        0x74c2e1961fb157be90fb2df5b40812d9b7e2063db37a57f2d61f849d4b7d9902;

    address public immutable CL_FACTORY;
    address public immutable GAUGE_FACTORY;
    address public immutable USDC;
    address public immutable WETH;
    address public immutable CBBTC;
    address public immutable AERO;
    address public immutable BRIDGE_WETH_USDC;
    address public immutable BRIDGE_USDC_CBBTC;
    address public immutable AERO_WETH_POOL;
    address public immutable SEQUENCER_FEED;

    address public immutable VAULT_0; // ETH/BTC CL1 ±1.0% CoreVaultV4
    address public immutable VAULT_1; // ETH/BTC CL10 ±1.0% CoreVaultV4

    FeedConfig internal _feedEth;
    FeedConfig internal _feedBtc;
    FeedConfig internal _feedUsdc;
    FeedConfig internal _feedAero;

    uint8 public activeIndex; // 0 = CL1, 1 = CL10, 2 = Idle 50/50 Spot Bunker
    uint40 public lastRotationAt;
    uint40 public lastRegimeRotationAt;
    uint32 public totalRotations;

    // Active LP accounting (activeIndex < 2)
    uint256 public accountedCoreShares;
    uint256 public lockedCoreSharesRemaining;

    // Donation-proof Built-In Idle 50/50 Bunker accounting (activeIndex == 2)
    uint256 public bunkerWeth;
    uint256 public bunkerBtc;
    uint256 public lockedBunkerWeth;
    uint256 public lockedBunkerBtc;

    // Donation-proof carryover ledger for post-rotation/compound dust (zero permanently stranded tokens)
    uint256 public residualWeth;
    uint256 public residualBtc;

    uint40 public lastUnlockUpdate;
    uint40 public unlockFinish;

    uint256 public cumulativeAeroCompounded;
    mapping(address => uint256) public sameBlockDepositBlock;
    mapping(address => uint256) public sameBlockDepositShares;

    VolOracleV4Lib.DualVolState public ethBtcVolState;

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
        address aeroWethPool;
        address[2] candidateCoreVaults;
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
        address tokenIn,
        uint256 amountIn,
        uint256 metaSharesOut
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
    event MetaAeroCompounded(address indexed caller, uint8 indexed activeIdx, uint256 aeroSpent, uint256 coreSharesAdded);
    event VolatilityUpdated(uint64 fastVarBps, uint64 slowVarBps, int24 tick);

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
        if (ICoreVault(VAULT_0).isLocked() || ICoreVault(VAULT_1).isLocked()) revert UnderlyingVaultLocked();
        _;
    }

    function isLocked() public view returns (bool locked) {
        assembly {
            locked := tload(REENTRANCY_GUARD_SLOT)
        }
    }

    constructor(InitParams memory init) ERC20("ZLP ETH/BTC Vault", "zlpETHBTC") {
        if (
            init.clFactory == address(0) || init.gaugeFactory == address(0) || init.usdc == address(0)
                || init.weth == address(0) || init.cbbtc == address(0) || init.aero == address(0)
                || init.bridgeWethUsdc == address(0) || init.bridgeUsdcCbBtc == address(0)
                || init.aeroWethPool == address(0) || init.initialActiveIndex > BUNKER_INDEX
                || init.candidateCoreVaults[0] == address(0) || init.candidateCoreVaults[1] == address(0)
                || init.candidateCoreVaults[0] == init.candidateCoreVaults[1]
                || init.feedEth.feed == address(0) || init.feedBtc.feed == address(0) || init.feedUsdc.feed == address(0)
        ) {
            revert InvalidConfiguration();
        }
        if (IERC20Metadata(init.usdc).decimals() != 6 || IERC20Metadata(init.cbbtc).decimals() != 8) {
            revert InvalidConfiguration();
        }

        VAULT_0 = init.candidateCoreVaults[0];
        VAULT_1 = init.candidateCoreVaults[1];
        if (
            !_vaultMatchesPair(VAULT_0, init.weth, init.cbbtc) || !_vaultMatchesPair(VAULT_1, init.weth, init.cbbtc)
                || ICoreVault(VAULT_0).POOL() == ICoreVault(VAULT_1).POOL()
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
        AERO_WETH_POOL = init.aeroWethPool;
        SEQUENCER_FEED = init.sequencerFeed;

        _feedEth = init.feedEth;
        _feedBtc = init.feedBtc;
        _feedUsdc = init.feedUsdc;
        _feedAero = init.feedAero;

        activeIndex = init.initialActiveIndex;
        lastRotationAt = uint40(block.timestamp);
        lastRegimeRotationAt = uint40(block.timestamp);

        address p10 = ICoreVault(VAULT_1).POOL();
        (bool ok, int24 tw5) = OracleGuardLib.tryConsultTwapTick(p10, 300);
        if (!ok) (, tw5,,,,) = ICLPool(p10).slot0();
        ethBtcVolState = VolOracleV4Lib.DualVolState({
            fastEwmaVarBps: INITIAL_ETHBTC_VAR_BPS,
            slowEwmaVarBps: INITIAL_ETHBTC_VAR_BPS,
            lastTick: tw5,
            lastUpdatedAt: uint40(block.timestamp)
        });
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

    function activeCoreVault() public view returns (address) {
        if (activeIndex == 0) return VAULT_0;
        if (activeIndex == 1) return VAULT_1;
        return address(0); // Idle 50/50 Spot Bunker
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

    function unlockedBunkerBalances() public view returns (uint256 uWeth, uint256 uBtc) {
        if (activeIndex != BUNKER_INDEX) return (0, 0);
        uint256 lW = _vestRemaining(lockedBunkerWeth);
        uint256 lB = _vestRemaining(lockedBunkerBtc);
        uWeth = bunkerWeth > lW ? bunkerWeth - lW : 0;
        uBtc = bunkerBtc > lB ? bunkerBtc - lB : 0;
    }

    /// @notice Clean oracle adapter hook for `FreevertMetaOracle` when `activeCoreVault() == address(0)` (Idle Bunker).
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
        (uint256 uW, uint256 uB) = unlockedBunkerBalances();
        return (WETH, uW, CBBTC, uB, _feedEth, _feedBtc);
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
        MetaVaultV4TelemetryLib.EthBtcEval memory ev = _evalRotation();
        return (ev.shouldRotate, ev.bestTargetIndex, ev.currentNetAprBps, ev.bestNetAprBps, ev.reason);
    }

    function evaluateCandidates() external view returns (MetaVaultV4TelemetryLib.EthBtcEval memory) {
        return _evalRotation();
    }

    function totalValueUsdX18() public view returns (uint256) {
        return MetaVaultV4TelemetryLib.computeMetaTvlUsdX18(
            _telemetryCtx(), address(this), activeCoreVault(), accountedCoreShares, bunkerWeth, bunkerBtc, 0, true
        );
    }

    /*//////////////////////////////////////////////////////////////
                      PERMISSIONLESS VOLATILITY POKE
    //////////////////////////////////////////////////////////////*/

    function pokeVolatility() external nonReentrant returns (bool updated) {
        return _tryUpdateVolatility();
    }

    function _tryUpdateVolatility() internal returns (bool updated) {
        VolOracleV4Lib.DualVolState memory nextVol;
        (nextVol, updated) = _previewVol();
        if (updated) {
            ethBtcVolState = nextVol;
            emit VolatilityUpdated(nextVol.fastEwmaVarBps, nextVol.slowEwmaVarBps, nextVol.lastTick);
        }
    }

    function _previewVol() internal view returns (VolOracleV4Lib.DualVolState memory nextVol, bool updated) {
        return VolOracleV4Lib.computeUpdatedDualVol(
            ethBtcVolState,
            CL_FACTORY,
            ICoreVault(VAULT_1).POOL(),
            SEQUENCER_FEED,
            _feedEth,
            _feedBtc,
            WETH,
            VolOracleV4Lib.EWMA12_ALPHA_1H_BPS,
            VolOracleV4Lib.EWMA24_ALPHA_1H_BPS,
            VolOracleV4Lib.MIN_ETHBTC_VAR_BPS
        );
    }

    /*//////////////////////////////////////////////////////////////
                    1-CLICK WETH & USDC ENTRY / EXIT
    //////////////////////////////////////////////////////////////*/

    function depositWeth(uint256 wethAmount, uint256 minMetaSharesOut, address receiver)
        external
        nonReentrant
        checkVaultsUnlocked
        returns (uint256 metaSharesOut)
    {
        return _depositInternal(true, wethAmount, minMetaSharesOut, receiver);
    }

    function depositUsdc(uint256 usdcAmount, uint256 minMetaSharesOut, address receiver)
        external
        nonReentrant
        checkVaultsUnlocked
        returns (uint256 metaSharesOut)
    {
        return _depositInternal(false, usdcAmount, minMetaSharesOut, receiver);
    }

    function _depositInternal(bool isWeth, uint256 amountIn, uint256 minMetaSharesOut, address receiver)
        internal
        returns (uint256 metaSharesOut)
    {
        if (amountIn == 0) revert ZeroAmount();
        if (receiver == address(0) || receiver == DEAD_ADDRESS) revert InvalidReceiver();
        _tryUpdateVolatility();

        uint256 supplyBefore = totalSupply();
        uint8 idx = activeIndex;

        if (idx == BUNKER_INDEX) {
            (uint256 usedW, uint256 usedB, uint256 depUsd, uint256 propShares) = EthBtcMetaV4ExecLib.depositIntoBunker(
                _execCtx(), _telemetryCtx(), isWeth, amountIn, supplyBefore, bunkerWeth, bunkerBtc, receiver
            );
            bunkerWeth += usedW;
            bunkerBtc += usedB;
            if (supplyBefore == 0) {
                if (depUsd < MIN_INITIAL_USD_X18) revert InitialDepositTooSmall(depUsd, MIN_INITIAL_USD_X18);
                metaSharesOut = depUsd - DEAD_SHARES;
                _mint(DEAD_ADDRESS, DEAD_SHARES);
            } else {
                metaSharesOut = propShares;
            }
            if (metaSharesOut == 0 || metaSharesOut < minMetaSharesOut) {
                revert InsufficientMetaSharesOut(metaSharesOut, minMetaSharesOut);
            }
            _mint(receiver, metaSharesOut);
            _recordSameBlockDeposit(receiver, metaSharesOut);
        } else {
            address core = activeCoreVault();
            _preDepositSweepAndCompound(supplyBefore, idx, core);
            uint256 preFullCore = accountedCoreShares;
            (uint256 dCore, uint256 depUsd) =
                EthBtcMetaV4ExecLib.depositIntoCore(_execCtx(), _telemetryCtx(), core, isWeth, amountIn, receiver);
            accountedCoreShares = preFullCore + dCore;
            metaSharesOut = _finalizeCoreDepositMint(supplyBefore, preFullCore, dCore, depUsd, minMetaSharesOut, receiver);
        }
        emit MetaDeposit(msg.sender, receiver, idx, isWeth ? WETH : USDC, amountIn, metaSharesOut);
    }

    function withdrawWeth(uint256 metaShares, uint256 minWethOut, address receiver)
        external
        nonReentrant
        checkVaultsUnlocked
        returns (uint256 wethOut)
    {
        return _withdrawInternal(true, metaShares, minWethOut, receiver);
    }

    function withdrawUsdc(uint256 metaShares, uint256 minUsdcOut, address receiver)
        external
        nonReentrant
        checkVaultsUnlocked
        returns (uint256 usdcOut)
    {
        return _withdrawInternal(false, metaShares, minUsdcOut, receiver);
    }

    function _withdrawInternal(bool toWeth, uint256 metaShares, uint256 minOut, address receiver)
        internal
        returns (uint256 amountOut)
    {
        if (metaShares == 0) revert ZeroAmount();
        if (receiver == address(0)) revert InvalidReceiver();
        _tryUpdateVolatility();

        uint256 supplyBefore = totalSupply();
        uint256 actSupBefore = activeSupply();
        uint8 idx = activeIndex;
        uint256 aeroEligible = _consumeSameBlockTaint(msg.sender, metaShares);

        if (idx == BUNKER_INDEX) {
            (uint256 uW, uint256 uB) = unlockedBunkerBalances();
            uint256 wSlice = Math.mulDiv(metaShares, uW, supplyBefore, Math.Rounding.Floor);
            uint256 bSlice = Math.mulDiv(metaShares, uB, supplyBefore, Math.Rounding.Floor);
            // P8-4 Fix: forbid sub-satoshi single-leg truncation that strips WETH while forfeiting cbBTC into Bunker
            if ((wSlice == 0 && bSlice == 0) || (uW > 0 && wSlice == 0) || (uB > 0 && bSlice == 0)) {
                revert ZeroAmount();
            }
            _burn(msg.sender, metaShares);
            bunkerWeth -= wSlice;
            bunkerBtc -= bSlice;
            amountOut = EthBtcMetaV4ExecLib.withdrawBunker(_execCtx(), _telemetryCtx(), toWeth, wSlice, bSlice);
        } else {
            uint256 coreToBurn = Math.mulDiv(metaShares, unlockedCoreShares(), supplyBefore, Math.Rounding.Floor);
            if (coreToBurn == 0) revert ZeroAmount();
            _burn(msg.sender, metaShares);
            accountedCoreShares -= coreToBurn;
            amountOut = EthBtcMetaV4ExecLib.withdrawCore(
                _execCtx(), _telemetryCtx(), activeCoreVault(), toWeth, coreToBurn, aeroEligible, actSupBefore
            );
        }

        if (amountOut < minOut) revert InsufficientOutput(amountOut, minOut);
        address tokOut = toWeth ? WETH : USDC;
        IERC20(tokOut).safeTransfer(receiver, amountOut);
        emit MetaWithdraw(msg.sender, receiver, idx, tokOut, metaShares, amountOut);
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

        uint256 supplyBefore = totalSupply();
        uint8 idx = activeIndex;
        _consumeSameBlockTaint(msg.sender, metaShares);

        if (idx == BUNKER_INDEX) {
            (uint256 uW, uint256 uB) = unlockedBunkerBalances();
            uint256 wSlice = Math.mulDiv(metaShares, uW, supplyBefore, Math.Rounding.Floor);
            uint256 bSlice = Math.mulDiv(metaShares, uB, supplyBefore, Math.Rounding.Floor);
            // P8-4 Fix: forbid sub-satoshi single-leg truncation that strips WETH while forfeiting cbBTC into Bunker
            if ((wSlice == 0 && bSlice == 0) || (uW > 0 && wSlice == 0) || (uB > 0 && bSlice == 0)) {
                revert ZeroAmount();
            }
            _burn(msg.sender, metaShares);
            bunkerWeth -= wSlice;
            bunkerBtc -= bSlice;
            if (wSlice > 0) IERC20(WETH).safeTransfer(receiver, wSlice);
            if (bSlice > 0) IERC20(CBBTC).safeTransfer(receiver, bSlice);
            emit MetaEmergencyWithdraw(msg.sender, receiver, idx, metaShares, WETH, wSlice, CBBTC, bSlice);
            return (WETH, wSlice, CBBTC, bSlice);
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
        (bool ok, string memory reason, int256 curNet, int256 tgtNet) = MetaVaultV4TelemetryLib.validateOptimalEthBtcV4(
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
            ethBtcVolState
        );
        if (!ok) revert RotationNotEligible(reason);

        uint8 oldIdx = activeIndex;
        uint256 navAfterUsd;

        EthBtcMetaV4ExecLib.ResidualState memory curRes =
            EthBtcMetaV4ExecLib.ResidualState({weth: residualWeth, btc: residualBtc});
        EthBtcMetaV4ExecLib.ResidualState memory nextRes;

        if (targetIndex == BUNKER_INDEX) {
            uint256 oldCoreBal = accountedCoreShares;
            uint256 oldLocked = lockedProfitCoreShares();
            (uint256 newW, uint256 newB, uint256 aeroComp, uint256 aeroUsd, uint256 oldPrincipalUsd, uint256 navUsd) =
                EthBtcMetaV4ExecLib.rotateCoreToBunker(_execCtx(), tctx, activeCoreVault(), oldCoreBal, curRes);
            aeroCompounded = aeroComp;
            navAfterUsd = navUsd;

            // P3-5 Fix: size AERO lock against `oldPrincipalUsd + aeroUsd` (never debit AERO swap slippage from principal!)
            uint256 denomUsd = oldPrincipalUsd + aeroUsd;
            uint256 newAeroBps =
                (aeroUsd > 0 && denomUsd > 0) ? Math.mulDiv(aeroUsd, 10_000, denomUsd, Math.Rounding.Ceil) : 0;
            if (newAeroBps > 10_000) newAeroBps = 10_000;
            uint256 prevFracBps =
                oldCoreBal > 0 ? Math.mulDiv(oldLocked, 10_000 - newAeroBps, oldCoreBal, Math.Rounding.Ceil) : 0;

            accountedCoreShares = 0;
            lockedCoreSharesRemaining = 0;
            bunkerWeth = newW;
            bunkerBtc = newB;
            _updateBunkerLockBps(prevFracBps, newAeroBps, newW, newB);
            activeIndex = BUNKER_INDEX;
            lastRegimeRotationAt = uint40(block.timestamp);
        } else if (oldIdx == BUNKER_INDEX) {
            (uint256 pEth, uint256 pBtc,) = MetaVaultTelemetryLib.readCorePrices(tctx);
            uint256 oldBunkerUsd = Math.mulDiv(bunkerWeth, pEth, 1e18) + Math.mulDiv(bunkerBtc, pBtc, 1e8);
            uint256 oldLockedUsd = Math.mulDiv(_vestRemaining(lockedBunkerWeth), pEth, 1e18)
                + Math.mulDiv(_vestRemaining(lockedBunkerBtc), pBtc, 1e8);
            uint256 aeroUsd;
            uint256 oldPrincipalUsd;
            (newCoreShares, aeroCompounded, aeroUsd, oldPrincipalUsd, navAfterUsd, nextRes) = EthBtcMetaV4ExecLib
                .rotateBunkerToCore(
                    _execCtx(), tctx, targetIndex == 0 ? VAULT_0 : VAULT_1, bunkerWeth, bunkerBtc, curRes
                );
            // P8-3 Fix: 6h-lock any wallet AERO swept on Bunker -> LP re-entry (blocks dilution bypass)
            uint256 denomUsd = oldPrincipalUsd + aeroUsd;
            uint256 newAeroEq =
                (aeroUsd > 0 && denomUsd > 0) ? Math.mulDiv(newCoreShares, aeroUsd, denomUsd, Math.Rounding.Ceil) : 0;
            if (newAeroEq > newCoreShares) newAeroEq = newCoreShares;
            uint256 principalSh = newCoreShares - newAeroEq;
            uint256 scaledLocked =
                oldBunkerUsd > 0 ? Math.mulDiv(principalSh, oldLockedUsd, oldBunkerUsd, Math.Rounding.Ceil) : 0;
            bunkerWeth = 0;
            bunkerBtc = 0;
            lockedBunkerWeth = 0;
            lockedBunkerBtc = 0;
            accountedCoreShares = newCoreShares;
            _updateCoreLock(scaledLocked, newAeroEq, newCoreShares);
            activeIndex = targetIndex;
            lastRegimeRotationAt = uint40(block.timestamp);
        } else {
            uint256 oldCoreBal = accountedCoreShares;
            uint256 oldLocked = lockedProfitCoreShares();
            uint256 aeroUsd;
            uint256 oldPrincipalUsd;
            (newCoreShares, aeroCompounded, aeroUsd, oldPrincipalUsd, navAfterUsd, nextRes) = EthBtcMetaV4ExecLib
                .rotateTwinCore(_execCtx(), tctx, activeCoreVault(), targetIndex == 0 ? VAULT_0 : VAULT_1, oldCoreBal, curRes);
            uint256 denomUsd = oldPrincipalUsd + aeroUsd;
            uint256 newAeroEq =
                (aeroUsd > 0 && denomUsd > 0) ? Math.mulDiv(newCoreShares, aeroUsd, denomUsd, Math.Rounding.Ceil) : 0;
            if (newAeroEq > newCoreShares) newAeroEq = newCoreShares;
            uint256 oldPrincipalNewSh = newCoreShares - newAeroEq;
            uint256 scaledLocked =
                oldCoreBal > 0 ? Math.mulDiv(oldLocked, oldPrincipalNewSh, oldCoreBal, Math.Rounding.Ceil) : 0;

            accountedCoreShares = newCoreShares;
            _updateCoreLock(scaledLocked, newAeroEq, newCoreShares);
            activeIndex = targetIndex;
        }

        residualWeth = nextRes.weth;
        residualBtc = nextRes.btc;

        if (aeroCompounded > 0) cumulativeAeroCompounded += aeroCompounded;
        lastRotationAt = uint40(block.timestamp);
        unchecked {
            ++totalRotations;
        }
        emit MetaRotated(oldIdx, targetIndex, msg.sender, curNet, tgtNet, aeroCompounded, navAfterUsd);
    }

    function compoundAero() external nonReentrant checkVaultsUnlocked returns (uint256 aeroSpent, uint256 coreSharesAdded) {
        if (activeIndex == BUNKER_INDEX) revert RotationNotEligible("In Idle Bunker");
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
                0
            )
        ) {
            _compoundAeroInternal(idx, activeCore, true);
        }
    }

    function _compoundAeroInternal(uint8 idx, address activeCore, bool isPreDepositHook)
        internal
        returns (uint256 aeroSpent, uint256 coreSharesAdded)
    {
        EthBtcMetaV4ExecLib.ResidualState memory curRes =
            EthBtcMetaV4ExecLib.ResidualState({weth: residualWeth, btc: residualBtc});
        EthBtcMetaV4ExecLib.ResidualState memory nextRes;
        (aeroSpent, coreSharesAdded, nextRes) =
            EthBtcMetaV4ExecLib.compoundAeroIntoCore(_execCtx(), _telemetryCtx(), activeCore, isPreDepositHook, curRes);
        if (aeroSpent == 0 && coreSharesAdded == 0) return (0, 0);
        if (coreSharesAdded == 0) revert RotationNotEligible("Zero compound shares");

        residualWeth = nextRes.weth;
        residualBtc = nextRes.btc;
        uint256 curLocked = lockedProfitCoreShares();
        uint256 nextTotal = accountedCoreShares + coreSharesAdded;
        _updateCoreLock(curLocked, coreSharesAdded, nextTotal);
        accountedCoreShares = nextTotal;
        if (aeroSpent > 0) cumulativeAeroCompounded += aeroSpent;
        emit MetaAeroCompounded(msg.sender, idx, aeroSpent, coreSharesAdded);
    }

    function _updateCoreLock(uint256 existingLocked, uint256 newlyAdded, uint256 totalAfter) internal {
        uint256 combined = existingLocked + newlyAdded;
        if (totalAfter > 1 && combined >= totalAfter) combined = totalAfter - 1;
        else if (combined > totalAfter) combined = totalAfter;
        if (combined == 0) {
            lockedCoreSharesRemaining = 0;
            lastUnlockUpdate = uint40(block.timestamp);
            unlockFinish = uint40(block.timestamp);
            return;
        }
        if (newlyAdded > 0) {
            uint256 remSec = block.timestamp < unlockFinish ? unlockFinish - block.timestamp : 0;
            uint256 wDur = (existingLocked * remSec + newlyAdded * uint256(UNLOCK_DURATION)) / combined;
            if (wDur == 0) wDur = 1;
            if (wDur > UNLOCK_DURATION) wDur = UNLOCK_DURATION;
            lockedCoreSharesRemaining = combined;
            lastUnlockUpdate = uint40(block.timestamp);
            unlockFinish = uint40(block.timestamp + wDur);
        } else {
            lockedCoreSharesRemaining = combined;
            lastUnlockUpdate = uint40(block.timestamp);
        }
    }

    function _updateBunkerLockBps(uint256 existingBps, uint256 newBps, uint256 newW, uint256 newB) internal {
        uint256 combBps = existingBps + newBps;
        if (combBps > 10_000) combBps = 10_000;
        if (combBps == 0) {
            lockedBunkerWeth = 0;
            lockedBunkerBtc = 0;
            lastUnlockUpdate = uint40(block.timestamp);
            unlockFinish = uint40(block.timestamp);
            return;
        }
        uint256 lW = Math.mulDiv(newW, combBps, 10_000, Math.Rounding.Ceil);
        uint256 lB = Math.mulDiv(newB, combBps, 10_000, Math.Rounding.Ceil);
        if (newW > 1 && lW >= newW) lW = newW - 1;
        if (newB > 1 && lB >= newB) lB = newB - 1;
        lockedBunkerWeth = lW;
        lockedBunkerBtc = lB;
        if (newBps > 0) {
            uint256 remSec = block.timestamp < unlockFinish ? unlockFinish - block.timestamp : 0;
            uint256 wDur = (existingBps * remSec + newBps * uint256(UNLOCK_DURATION)) / (existingBps + newBps);
            if (wDur == 0) wDur = 1;
            if (wDur > UNLOCK_DURATION) wDur = UNLOCK_DURATION;
            lastUnlockUpdate = uint40(block.timestamp);
            unlockFinish = uint40(block.timestamp + wDur);
        } else {
            lastUnlockUpdate = uint40(block.timestamp);
        }
    }

    function _finalizeCoreDepositMint(
        uint256 supplyBefore,
        uint256 preFullCore,
        uint256 deltaCore,
        uint256 depUsd,
        uint256 minOut,
        address receiver
    ) internal returns (uint256 metaSharesOut) {
        if (supplyBefore == 0) {
            if (depUsd < MIN_INITIAL_USD_X18) revert InitialDepositTooSmall(depUsd, MIN_INITIAL_USD_X18);
            metaSharesOut = depUsd - DEAD_SHARES;
            _mint(DEAD_ADDRESS, DEAD_SHARES);
        } else {
            metaSharesOut = Math.mulDiv(deltaCore, supplyBefore, preFullCore, Math.Rounding.Floor);
        }
        if (metaSharesOut == 0 || metaSharesOut < minOut) revert InsufficientMetaSharesOut(metaSharesOut, minOut);
        _mint(receiver, metaSharesOut);
        _recordSameBlockDeposit(receiver, metaSharesOut);
    }

    function _currentTvlUsdX18(MetaVaultTelemetryLib.TelemetryCtx memory tctx) internal view returns (uint256) {
        (uint256 pEth, uint256 pBtc, uint256 pUsdc) = MetaVaultTelemetryLib.readCorePrices(tctx);
        if (activeIndex == BUNKER_INDEX) {
            return Math.mulDiv(bunkerWeth, pEth, 1e18) + Math.mulDiv(bunkerBtc, pBtc, 1e8);
        }
        return MetaVaultTelemetryLib.computeCoreSharesUsd(tctx, activeCoreVault(), accountedCoreShares, pEth, pBtc, pUsdc);
    }

    function _evalRotation() internal view returns (MetaVaultV4TelemetryLib.EthBtcEval memory) {
        MetaVaultTelemetryLib.TelemetryCtx memory tctx = _telemetryCtx();
        (VolOracleV4Lib.DualVolState memory pv,) = _previewVol();
        return MetaVaultV4TelemetryLib.evaluateEthBtcV4(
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
            pv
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

    function _vaults() internal view returns (address[2] memory) {
        return [VAULT_0, VAULT_1];
    }

    function _execCtx() internal view returns (EthBtcMetaV4ExecLib.ExecCtx memory) {
        return EthBtcMetaV4ExecLib.ExecCtx({
            sequencerFeed: SEQUENCER_FEED,
            usdc: USDC,
            weth: WETH,
            cbbtc: CBBTC,
            aero: AERO,
            bridgeWethUsdc: BRIDGE_WETH_USDC,
            bridgeUsdcCbBtc: BRIDGE_USDC_CBBTC,
            poolCl1: ICoreVault(VAULT_0).POOL(),
            poolCl10: ICoreVault(VAULT_1).POOL(),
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
