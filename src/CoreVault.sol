// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICLPool, ICLSwapCallback} from "./interfaces/IAeroCL.sol";
import {ICLGauge, ICLGaugeFactory} from "./interfaces/IAeroGaugeAndTape.sol";
import {
    ActiveYieldState,
    AeroStreamState,
    FeedConfig,
    ICoreVault,
    LockTaint,
    OracleTier,
    PositionState,
    StrategyParams,
    VaultDeploymentArgs,
    YieldModeConfig
} from "./interfaces/IAeroALM.sol";

import {OracleGuardLib} from "./libraries/OracleGuardLib.sol";
import {AeroAdapterLib} from "./libraries/AeroAdapterLib.sol";
import {TapeAnalyticsLib} from "./libraries/TapeAnalyticsLib.sol";
import {CoreVaultLogicLib} from "./libraries/CoreVaultLogicLib.sol";
import {CoreVaultUserOpsLib} from "./libraries/CoreVaultUserOpsLib.sol";

/// @title CoreVault
/// @notice Immutable, 0%-fee, oracle-free-share concentrated LP vault for Aero MetaDEX03 (`Auto-Compound: OFF`).
contract CoreVault is ERC20, IERC721Receiver, ICLSwapCallback, ICoreVault {
    using SafeERC20 for IERC20;

    address public constant DEAD_ADDRESS = 0x000000000000000000000000000000000000dEaD;
    uint256 public constant INITIAL_SHARE_MULTIPLIER = 1_000_000_000;
    uint256 internal constant X36 = 1e36;

    bytes32 private constant REENTRANCY_GUARD_SLOT =
        0x92a8e1961fb157be90fb2df5b40812d9b7e2063db37a57f2d61f849d4b7d9301;
    bytes32 private constant EXPECTED_SWAP_POOL_SLOT =
        0x92a8e1961fb157be90fb2df5b40812d9b7e2063db37a57f2d61f849d4b7d9302;

    address public immutable override FACTORY;
    address public immutable CL_FACTORY;
    address public immutable override POOL;
    address public immutable override GAUGE;
    address public immutable override NFT;
    address public immutable override GAUGE_FACTORY;
    address public immutable override TOKEN0;
    address public immutable override TOKEN1;
    address public immutable override AERO;
    address public immutable override WETH;
    address public immutable override AERO_WETH_POOL;
    address public immutable SEQUENCER_FEED;
    int24 public immutable override TICK_SPACING;
    OracleTier public immutable override ORACLE_TIER;

    FeedConfig internal _feed0;
    FeedConfig internal _feed1;
    FeedConfig internal _aeroFeed;
    StrategyParams internal _params;

    PositionState internal _pos;
    AeroStreamState internal _aeroStream;
    uint64 public stagedModeBlock;

    mapping(address => uint256) public userAeroDebtX36;
    mapping(address => uint256) public claimableAero;
    mapping(address => LockTaint) internal _lockTaint;

    event Deposited(
        address indexed sender,
        address indexed receiver,
        uint256 shares,
        uint256 amount0Used,
        uint256 amount1Used
    );
    event Withdrawn(
        address indexed sender,
        address indexed receiver,
        uint256 shares,
        uint256 amount0Out,
        uint256 amount1Out
    );
    event Rebalanced(
        address indexed caller,
        address indexed solver,
        int24 newLower,
        int24 newUpper,
        uint128 newLiqBase,
        uint128 newLiqLimit,
        uint256 swapAmountIn,
        uint256 swapAmountOut
    );
    event StagingConsolidated(uint176 indexed mainTokenId, uint128 addedLiquidity);
    event AeroClaimed(address indexed account, address indexed recipient, uint256 amount);
    event YieldModeStaged(ActiveYieldState targetState, uint40 timestamp);
    event YieldModeSwitched(ActiveYieldState oldState, ActiveYieldState newState);
    event OutOfRangePoked(int8 side, uint40 since);
    event RebalanceAuctionStarted(int8 side, uint40 startedAt);
    event EmergencyUnstaked(uint176 indexed mainTokenId);

    error ReentrancyLocked();
    error ReadOnlyReentrancy();
    error UnauthorizedNFT(address sender, address from);
    error UnauthorizedSwapCallback(address caller);
    error InvalidReceiver();
    error ZeroDeposit();
    error EmergencyWithdrawNotActive();
    error InRangeCannotPoke();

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

    modifier notLockedView() {
        if (isLocked()) revert ReadOnlyReentrancy();
        _;
    }

    function isLocked() public view override returns (bool locked) {
        assembly {
            locked := tload(REENTRANCY_GUARD_SLOT)
        }
    }

    function _ctx() internal view returns (CoreVaultLogicLib.VaultCtx memory) {
        return CoreVaultLogicLib.VaultCtx({
            clFactory: CL_FACTORY,
            pool: POOL,
            gauge: GAUGE,
            nft: NFT,
            gaugeFactory: GAUGE_FACTORY,
            token0: TOKEN0,
            token1: TOKEN1,
            aero: AERO,
            weth: WETH,
            aeroWethPool: AERO_WETH_POOL,
            sequencerFeed: SEQUENCER_FEED,
            tickSpacing: TICK_SPACING,
            oracleTier: ORACLE_TIER
        });
    }

    constructor(VaultDeploymentArgs memory args) ERC20(args.name, args.symbol) {
        FACTORY = args.factory;
        CL_FACTORY = args.clFactory;
        POOL = args.pool;
        GAUGE = args.gauge;
        NFT = args.nft;
        GAUGE_FACTORY = args.gaugeFactory;
        TOKEN0 = ICLPool(args.pool).token0();
        TOKEN1 = ICLPool(args.pool).token1();
        TICK_SPACING = ICLPool(args.pool).tickSpacing();
        AERO = args.aero;
        WETH = args.weth;
        AERO_WETH_POOL = args.aeroWethPool;
        SEQUENCER_FEED = args.sequencerUptimeFeed;
        ORACLE_TIER = args.oracleTier;

        _feed0 = args.feed0;
        _feed1 = args.feed1;
        _aeroFeed = args.aeroFeed;
        _params = args.params;

        bool canStake = args.gauge != address(0) && args.params.yieldMode != YieldModeConfig.ALWAYS_FEES
            && (
                args.params.yieldMode == YieldModeConfig.ALWAYS_STAKE
                    || !TapeAnalyticsLib.isGaugeZeroCapOrInactive(args.gauge, args.gaugeFactory)
            );
        _pos.yieldState = canStake ? ActiveYieldState.AERO_EARNING : ActiveYieldState.FEE_EARNING;
        _pos.stagedMode = _pos.yieldState;
    }

    function onERC721Received(address, address from, uint256, bytes calldata) external view override returns (bytes4) {
        if (msg.sender != NFT || from != GAUGE || GAUGE == address(0)) {
            revert UnauthorizedNFT(msg.sender, from);
        }
        return IERC721Receiver.onERC721Received.selector;
    }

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
        if (amount0Delta > 0) IERC20(TOKEN0).safeTransfer(msg.sender, uint256(amount0Delta));
        if (amount1Delta > 0) IERC20(TOKEN1).safeTransfer(msg.sender, uint256(amount1Delta));
    }

    function strategyParams() external view override returns (StrategyParams memory) {
        return _params;
    }

    function getPositionState() external view override returns (PositionState memory) {
        return _pos;
    }

    function getAeroStreamState() external view override returns (AeroStreamState memory) {
        return _aeroStream;
    }

    function getFeeds()
        external
        view
        override
        returns (FeedConfig memory feed0, FeedConfig memory feed1, FeedConfig memory aeroFeed, address sequencerFeed)
    {
        return (_feed0, _feed1, _aeroFeed, SEQUENCER_FEED);
    }

    function activeSupply() public view override returns (uint256) {
        return totalSupply() - balanceOf(DEAD_ADDRESS);
    }

    function totalBuckets()
        public
        view
        override
        notLockedView
        returns (uint128 liqBase, uint128 liqLimit, uint128 liqMain, uint128 liqStaging, uint128 idle0, uint128 idle1)
    {
        liqMain = AeroAdapterLib.positionLiquidity(NFT, _pos.mainTokenId);
        liqStaging = AeroAdapterLib.positionLiquidity(NFT, _pos.stagingTokenId);
        liqBase = liqMain + liqStaging;
        liqLimit = AeroAdapterLib.positionLiquidity(NFT, _pos.limitTokenId);
        idle0 = _pos.idle0;
        idle1 = _pos.idle1;
    }

    function effectiveSettledStagingLiq() external view override notLockedView returns (uint128) {
        return AeroAdapterLib.effectiveSettledStagingLiq(NFT, _pos);
    }

    function totalUnderlying() public view override notLockedView returns (uint256 total0, uint256 total1) {
        return AeroAdapterLib.computeTotalUnderlying(POOL, NFT, _pos);
    }

    function isLockupActive() public view override returns (bool locked, uint256 unlockBlock) {
        (, locked, unlockBlock) =
            AeroAdapterLib.checkLockupStatus(address(this), GAUGE, GAUGE_FACTORY, _pos.mainTokenId);
    }

    function pendingAero(address account) public view override notLockedView returns (uint256) {
        if (account == address(0) || account == DEAD_ADDRESS) return 0;
        return AeroAdapterLib.computePendingAero(
            address(this),
            GAUGE,
            GAUGE_FACTORY,
            _pos,
            _aeroStream,
            balanceOf(account),
            activeSupply(),
            claimableAero[account],
            userAeroDebtX36[account]
        );
    }

    function _settleAccountAero(address account) internal {
        if (account == address(0) || account == DEAD_ADDRESS) return;
        uint256 currentPerShare = _aeroStream.aeroPerShareX36;
        uint256 debt = userAeroDebtX36[account];
        if (currentPerShare > debt) {
            uint256 bal = balanceOf(account);
            if (bal > 0) {
                claimableAero[account] += Math.mulDiv(bal, currentPerShare - debt, X36);
            }
        }
        userAeroDebtX36[account] = currentPerShare;
    }

    function _update(address from, address to, uint256 value) internal override {
        // P9-C01 Fix: block transfers to DEAD_ADDRESS (only genesis/re-seed _mint may credit DEAD_ADDRESS),
        // closing activeSupply() zeroing + emptied-reseed exponential share amplification attack.
        if (to == DEAD_ADDRESS && from != address(0)) revert InvalidReceiver();
        uint256 actSup = activeSupply();
        CoreVaultLogicLib.advanceStream(_aeroStream, actSup);
        // M-02(B) Fix: re-anchor idle unstreamedAero smoothly when first new LP mints into an emptied vault (actSup == 0)
        if (from == address(0) && to != DEAD_ADDRESS && actSup == 0 && _aeroStream.unstreamedAero > 0) {
            CoreVaultLogicLib.reanchorIdleStream(_aeroStream);
        }
        _settleAccountAero(from);
        _settleAccountAero(to);
        super._update(from, to, value);
        // P12-H01/H02/H03 Fix: propagate per-account epoch-scoped locked & same-block deposit taint on transfers
        if (from != address(0) && to != address(0) && from != to && value > 0) {
            OracleGuardLib.propagateTaint(_lockTaint, _aeroStream.lockupEpoch, from, to, value);
        }
    }

    function claimRewards(address recipient) external override nonReentrant returns (uint256 claimedAero) {
        if (recipient == address(0)) revert InvalidReceiver();
        (uint256 aeroDelta, bool insideLockup) =
            AeroAdapterLib.claimMatureGaugeAero(GAUGE, GAUGE_FACTORY, AERO, _pos.mainTokenId);
        // P8-M02 & P12 Fix: settle harvest + post-lockup epoch reset + stream advance via CoreVaultLogicLib
        CoreVaultLogicLib.settlePostClaim(_aeroStream, activeSupply(), aeroDelta, insideLockup);
        _settleAccountAero(msg.sender);

        claimedAero = claimableAero[msg.sender];
        if (claimedAero > 0) {
            claimableAero[msg.sender] = 0;
            _aeroStream.accountedAeroBal -= uint128(claimedAero);
            IERC20(AERO).safeTransfer(recipient, claimedAero);
            emit AeroClaimed(msg.sender, recipient, claimedAero);
        }
    }

    function deposit(uint256 amount0Desired, uint256 amount1Desired, uint256 minShares, address receiver)
        external
        override
        nonReentrant
        returns (uint256 shares, uint256 amount0Used, uint256 amount1Used)
    {
        if (receiver == address(0) || receiver == DEAD_ADDRESS) revert InvalidReceiver();
        if (amount0Desired == 0 && amount1Desired == 0) revert ZeroDeposit();

        uint256 deadShares;
        (deadShares, shares, amount0Used, amount1Used) = CoreVaultUserOpsLib.executeDeposit(
            _ctx(),
            _pos,
            _aeroStream,
            _lockTaint,
            _params,
            _feed0,
            _feed1,
            totalSupply(),
            activeSupply(),
            msg.sender,
            receiver,
            amount0Desired,
            amount1Desired,
            minShares
        );

        if (deadShares > 0) _mint(DEAD_ADDRESS, deadShares);
        _mint(receiver, shares);
        emit Deposited(msg.sender, receiver, shares, amount0Used, amount1Used);
    }

    function withdraw(
        uint256 shares,
        uint256 amount0Min,
        uint256 amount1Min,
        address receiver,
        bool reimburseInAero
    ) external override nonReentrant returns (uint256 amount0Out, uint256 amount1Out) {
        if (shares == 0) revert ZeroDeposit();
        if (receiver == address(0)) revert InvalidReceiver();

        CoreVaultUserOpsLib.WithdrawPlan memory plan = CoreVaultUserOpsLib.prepareWithdrawBeforeBurn(
            _ctx(),
            _pos,
            _aeroStream,
            _lockTaint,
            _feed0,
            _feed1,
            _aeroFeed,
            totalSupply(),
            activeSupply(),
            msg.sender,
            balanceOf(msg.sender),
            shares,
            reimburseInAero
        );

        _burn(msg.sender, shares);

        (amount0Out, amount1Out) = CoreVaultUserOpsLib.finishWithdrawAfterBurn(
            _ctx(),
            _pos,
            _aeroStream,
            plan,
            activeSupply(),
            msg.sender,
            receiver,
            amount0Min,
            amount1Min,
            _params.yieldMode == YieldModeConfig.AUTO
        );
        emit Withdrawn(msg.sender, receiver, shares, amount0Out, amount1Out);
    }

    function consolidateStaging() external override nonReentrant {
        uint128 addedLiq = CoreVaultLogicLib.executeConsolidateStaging(_ctx(), _pos, _aeroStream, activeSupply());
        emit StagingConsolidated(_pos.mainTokenId, addedLiq);
    }

    function pokeFees() external override nonReentrant {
        CoreVaultLogicLib.pokeAndCompoundUnstakedFees(_ctx(), _pos);
    }

    function pokeOutOfRange() external override {
        (, int24 spotTick,,,,) = ICLPool(POOL).slot0();
        int8 side = spotTick < _pos.baseLower ? int8(-1) : (spotTick >= _pos.baseUpper ? int8(1) : int8(0));
        (bool ok5m, int24 twap5m) = OracleGuardLib.tryConsultTwapTick(POOL, 300);
        int8 twapSide = twap5m < _pos.baseLower ? int8(-1) : (twap5m >= _pos.baseUpper ? int8(1) : int8(0));

        if (side == 0) {
            // M-02 & M-03(B) Fix: require BOTH spotTick AND 5m TWAP inside range before clearing auction/OOR timers
            if (_pos.outOfRangeSide != 0 || _pos.outOfRangeSince != 0 || _pos.rebalanceAuctionStart != 0) {
                if (ok5m && twapSide == 0) {
                    _pos.outOfRangeSide = 0;
                    _pos.outOfRangeSince = 0;
                    _pos.rebalanceAuctionStart = 0;
                    emit OutOfRangePoked(0, 0);
                    return;
                }
            }
            revert InRangeCannotPoke();
        }

        // M-03(B) Fix: require 5m TWAP to agree on out-of-range side too (blocks opposite-side flash-swap auction wipe & pre-arming)
        if ((!ok5m || twapSide == side) && (_pos.outOfRangeSide != side || _pos.outOfRangeSince == 0)) {
            _pos.outOfRangeSide = side;
            _pos.outOfRangeSince = uint40(block.timestamp);
            _pos.rebalanceAuctionStart = 0;
            emit OutOfRangePoked(side, _pos.outOfRangeSince);
        }

        (bool ready, string memory reason) = canRebalance();
        // P25-A1 Fix: require long TWAP (`_params.twapWindow`) to actually be OOR on `side` before arming the OOR
        // Dutch auction, so in-range `excessIdle || excessLim` readiness cannot pre-arm `rebalanceAuctionStart`
        // while external solvers are still clamped to 0 bps.
        (bool okLong, int24 twapLong) = OracleGuardLib.tryConsultTwapTick(POOL, _params.twapWindow);
        bool longTwapOorOnSide = okLong && (side == -1 ? twapLong < _pos.baseLower : twapLong >= _pos.baseUpper);
        bool expired = _pos.rebalanceAuctionStart != 0
            && block.timestamp > uint256(_pos.rebalanceAuctionStart) + CoreVaultLogicLib.AUCTION_EXPIRY;
        if (!ready || !longTwapOorOnSide) {
            bytes32 rHash = keccak256(bytes(reason));
            if (
                _pos.rebalanceAuctionStart != 0
                    && (
                        (okLong && !longTwapOorOnSide) || rHash == keccak256(bytes("CRASH_DELAY_ACTIVE"))
                            || rHash == keccak256(bytes("TWAP_IN_RANGE"))
                    )
            ) {
                _pos.rebalanceAuctionStart = 0;
            }
        } else if ((_pos.rebalanceAuctionStart == 0 || expired) && _pos.outOfRangeSide == side) {
            _pos.rebalanceAuctionStart = uint40(block.timestamp);
            emit RebalanceAuctionStarted(side, _pos.rebalanceAuctionStart);
        }
    }

    function canRebalance() public view override returns (bool ready, string memory reason) {
        return CoreVaultLogicLib.checkCanRebalance(_ctx(), _pos, _params, _feed0, _feed1, totalSupply(), activeSupply());
    }

    function currentAuctionSlippageBps()
        public
        view
        override
        returns (uint16 slippageBps, uint256 elapsedAuctionSec)
    {
        return CoreVaultLogicLib.computeAuctionSlippageBps(POOL, _pos, _params);
    }

    function rebalance(address solver, bytes calldata solverData)
        external
        override
        nonReentrant
        returns (int24 newLower, int24 newUpper, uint128 newLiqBase)
    {
        CoreVaultLogicLib.RebalanceResult memory res = CoreVaultLogicLib.executeRebalance(
            _ctx(), _pos, _aeroStream, _params, _feed0, _feed1, totalSupply(), activeSupply(), solver, solverData
        );
        emit Rebalanced(
            msg.sender,
            solver,
            res.newLower,
            res.newUpper,
            res.newLiqBase,
            res.newLiqLimit,
            res.swapAmountIn,
            res.swapAmountOut
        );
        return (res.newLower, res.newUpper, res.newLiqBase);
    }

    function syncYieldMode() external override nonReentrant returns (ActiveYieldState newState, bool immediate) {
        ActiveYieldState oldState;
        (oldState, newState) = CoreVaultLogicLib.executeSyncYieldMode(_ctx(), _pos, _aeroStream, _params, activeSupply());
        emit YieldModeSwitched(oldState, newState);
        return (newState, true);
    }

    function stageYieldModeSwitch() external override nonReentrant returns (ActiveYieldState targetState) {
        // P5-A2-M01 Fix: block permissionless infinite timer-reset DoS while an unexpired stage is active
        if (_pos.stagedMode != _pos.yieldState && _pos.stagedModeAt != 0) {
            uint256 minBlocks = GAUGE != address(0) ? ICLGaugeFactory(GAUGE_FACTORY).minStakeBlocks(GAUGE) : 0;
            uint256 blockWin = minBlocks * 2 + 600;
            uint256 maxWin =
                CoreVaultLogicLib.MODE_STAGE_MAX_AGE > blockWin ? CoreVaultLogicLib.MODE_STAGE_MAX_AGE : blockWin;
            if (block.timestamp <= uint256(_pos.stagedModeAt) + maxWin) {
                revert CoreVaultLogicLib.YieldSwitchNotEligible();
            }
        }
        uint64 sBlock;
        (targetState, sBlock) =
            CoreVaultLogicLib.executeStageYieldModeSwitch(_ctx(), _pos, _params, _feed0, _feed1, _aeroFeed);
        stagedModeBlock = sBlock;
        emit YieldModeStaged(targetState, _pos.stagedModeAt);
    }

    function executeYieldModeSwitch() external override nonReentrant returns (ActiveYieldState newState) {
        ActiveYieldState oldState;
        (oldState, newState) = CoreVaultLogicLib.executeConfirmYieldModeSwitch(
            _ctx(), _pos, _aeroStream, _params, _feed0, _feed1, _aeroFeed, stagedModeBlock, activeSupply()
        );
        emit YieldModeSwitched(oldState, newState);
    }

    function emergencyUnstakeToVault() external override nonReentrant {
        if (GAUGE == address(0) || _pos.mainTokenId == 0 || _pos.yieldState != ActiveYieldState.AERO_EARNING) {
            revert EmergencyWithdrawNotActive();
        }
        if (!ICLGaugeFactory(GAUGE_FACTORY).emergencyWithdrawEnabled()) {
            revert EmergencyWithdrawNotActive();
        }
        AeroAdapterLib.requireGaugeGasBudget(GAUGE_FACTORY);
        ICLGauge(GAUGE).emergencyWithdraw(_pos.mainTokenId);
        // P5-A2-M02 Fix: preserve AERO_EARNING on ALWAYS_STAKE vaults so they recover once emergencyWithdrawEnabled clears
        if (_params.yieldMode == YieldModeConfig.AUTO) {
            _pos.yieldState = ActiveYieldState.FEE_EARNING;
            _pos.stagedMode = ActiveYieldState.FEE_EARNING;
            _pos.stagedModeAt = 0;
        }
        emit EmergencyUnstaked(_pos.mainTokenId);
    }
}
