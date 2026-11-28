// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICLPool, ICLSwapCallback} from "../interfaces/IAeroCL.sol";
import {ICLGauge, ICLGaugeFactory} from "../interfaces/IAeroGaugeAndTape.sol";
import {
    ActiveYieldState,
    AeroStreamState,
    FeedConfig,
    ICoreVault,
    IVaultFactory,
    LockTaint,
    OracleTier,
    PositionState,
    StrategyParams,
    VaultDeploymentArgs,
    YieldModeConfig
} from "../interfaces/IAeroALM.sol";

import {OracleGuardLib} from "../libraries/OracleGuardLib.sol";
import {AeroAdapterLib} from "../libraries/AeroAdapterLib.sol";
import {TapeAnalyticsLib} from "../libraries/TapeAnalyticsLib.sol";
import {CoreVaultLogicLib} from "../libraries/CoreVaultLogicLib.sol";
import {CoreVaultUserOpsLib} from "../libraries/CoreVaultUserOpsLib.sol";
import {CoreVaultLogicV4Lib} from "./CoreVaultLogicV4Lib.sol";

/// @title CoreVaultV4
/// @notice Immutable, ownerless, 0%-fee Freevert v4 Concentrated LP Core Vault.
/// @dev Full `ICoreVault` interface compatibility with v3 tooling (`VaultLens`, `FreevertMetaOracle`, `AutoCompoundVault`),
///      upgraded with Oracle-Anchored Zero-Swap Single-Sided Trailing, 80/20 Inventory Drift Cap, and AUTO AERO <-> FEE mode.
contract CoreVaultV4 is ERC20, IERC721Receiver, ICLSwapCallback, ICoreVault {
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
    CoreVaultLogicV4Lib.V4Config internal _v4;

    PositionState internal _pos;
    AeroStreamState internal _aeroStream;
    CoreVaultLogicV4Lib.DriftState internal _drift;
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
    event DriftPoked(int8 dir, uint40 since);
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
    error InvalidV4Config();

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

    constructor(VaultDeploymentArgs memory args, CoreVaultLogicV4Lib.V4Config memory v4Cfg)
        ERC20(args.name, args.symbol)
    {
        int24 ts = ICLPool(args.pool).tickSpacing();
        if (
            args.factory == address(0) || args.factory.code.length == 0
                || args.params.halfWidthTicks <= 0 || args.params.halfWidthTicks % ts != 0
                || v4Cfg.trailDeadbandTicks < 0
                || (v4Cfg.straddleSingleTick && !v4Cfg.singleSidedTrailing)
        ) {
            revert InvalidV4Config();
        }
        try IVaultFactory(args.factory).canonicalFeeds(args.weth) returns (FeedConfig memory wf) {
            if (wf.feed == address(0)) revert InvalidV4Config();
        } catch {
            revert InvalidV4Config();
        }

        FACTORY = args.factory;
        CL_FACTORY = args.clFactory;
        POOL = args.pool;
        GAUGE = args.gauge;
        NFT = args.nft;
        GAUGE_FACTORY = args.gaugeFactory;
        TOKEN0 = ICLPool(args.pool).token0();
        TOKEN1 = ICLPool(args.pool).token1();
        TICK_SPACING = ts;
        AERO = args.aero;
        WETH = args.weth;
        AERO_WETH_POOL = args.aeroWethPool;
        SEQUENCER_FEED = args.sequencerUptimeFeed;
        ORACLE_TIER = args.oracleTier;

        _feed0 = args.feed0;
        _feed1 = args.feed1;
        _aeroFeed = args.aeroFeed;
        _params = args.params;
        _v4 = v4Cfg;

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

    /*//////////////////////////////////////////////////////////////
                              VIEWS
    //////////////////////////////////////////////////////////////*/

    function strategyParams() external view override returns (StrategyParams memory) {
        return _params;
    }

    function v4Config() external view returns (CoreVaultLogicV4Lib.V4Config memory) {
        return _v4;
    }

    function driftState() external view returns (CoreVaultLogicV4Lib.DriftState memory) {
        return _drift;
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

    function canRebalance() external view override notLockedView returns (bool ready, string memory reason) {
        CoreVaultLogicV4Lib.RebalanceEval memory ev = CoreVaultLogicV4Lib.checkCanRebalanceV4(
            _ctx(), _pos, _drift, _params, _v4, _feed0, _feed1, totalSupply(), activeSupply()
        );
        return (ev.ready, ev.reason);
    }

    function currentAuctionSlippageBps()
        external
        view
        override
        notLockedView
        returns (uint16 slippageBps, uint256 elapsedAuctionSec)
    {
        return CoreVaultLogicV4Lib.computeAuctionSlippageV4(POOL, _pos, _drift, _params);
    }

    /*//////////////////////////////////////////////////////////////
                      ACCOUNTING & REWARD CLAIMS
    //////////////////////////////////////////////////////////////*/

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
        if (to == DEAD_ADDRESS && from != address(0)) revert InvalidReceiver();
        uint256 actSup = activeSupply();
        CoreVaultLogicLib.advanceStream(_aeroStream, actSup);
        if (from == address(0) && to != DEAD_ADDRESS && actSup == 0 && _aeroStream.unstreamedAero > 0) {
            CoreVaultLogicLib.reanchorIdleStream(_aeroStream);
        }
        _settleAccountAero(from);
        _settleAccountAero(to);
        super._update(from, to, value);
        if (from != address(0) && to != address(0) && from != to && value > 0) {
            OracleGuardLib.propagateTaint(_lockTaint, _aeroStream.lockupEpoch, from, to, value);
        }
    }

    function claimRewards(address recipient) external override nonReentrant returns (uint256 claimedAero) {
        if (recipient == address(0)) revert InvalidReceiver();
        (uint256 aeroDelta, bool insideLockup) =
            AeroAdapterLib.claimMatureGaugeAero(GAUGE, GAUGE_FACTORY, AERO, _pos.mainTokenId);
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

    /*//////////////////////////////////////////////////////////////
                        DEPOSIT & WITHDRAW
    //////////////////////////////////////////////////////////////*/

    function deposit(uint256 amount0Desired, uint256 amount1Desired, uint256 minShares, address receiver)
        external
        override
        nonReentrant
        returns (uint256 shares, uint256 amount0Used, uint256 amount1Used)
    {
        if (receiver == address(0) || receiver == DEAD_ADDRESS) revert InvalidReceiver();
        if (amount0Desired == 0 && amount1Desired == 0) revert ZeroDeposit();

        uint176 preMainId = _pos.mainTokenId;
        uint256 preActSup = activeSupply();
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
        // P9-4 Fix: on 8-decimal tokens (cbBTC), guarantee permanent DEAD_ADDRESS backing >= 7 * deadLiquidity
        // (>= 28 satoshis across [baseLower, baseUpper], scale-invariant on genesis & re-seed) so 1-satoshi dust-idle
        // can NEVER poison a vault (1 * 20 <= 28) or deadlock MetaVault rotations / Fast De-Risk!
        if (_pos.mainTokenId != preMainId && (_feed0.tokenDecimals == 8 || _feed1.tokenDecimals == 8)) {
            uint256 totPost = totalSupply() + deadShares + shares;
            uint128 liqBasePost = AeroAdapterLib.positionLiquidity(NFT, _pos.mainTokenId)
                + AeroAdapterLib.positionLiquidity(NFT, _pos.stagingTokenId);
            if (liqBasePost > 0) {
                uint256 reqDead = Math.mulDiv(totPost, uint256(_pos.deadLiquidity) * 7, liqBasePost, Math.Rounding.Ceil);
                uint256 curDead = balanceOf(DEAD_ADDRESS) + deadShares;
                if (reqDead > curDead) {
                    uint256 extraDead = reqDead - curDead;
                    if (shares <= extraDead || shares - extraDead < minShares) {
                        revert CoreVaultUserOpsLib.SlippageShares(shares > extraDead ? shares - extraDead : 0, minShares);
                    }
                    deadShares += extraDead;
                    shares -= extraDead;
                }
            }
        }
        if (deadShares > 0) _mint(DEAD_ADDRESS, deadShares);
        // P7-2 / P11-1 Fix: wipe all stale pre-emptying DriftState & OOR/auction fields on re-seed OR non-reseeding
        // empty-vault re-entry (blocks empty-vault FEE_EARNING auction pre-arming!).
        if (_pos.mainTokenId != preMainId || preActSup == 0) {
            delete _drift;
            _pos.outOfRangeSide = 0;
            _pos.outOfRangeSince = 0;
            _pos.rebalanceAuctionStart = 0;
        }
        _mint(receiver, shares);
        CoreVaultLogicV4Lib.updateDriftState(_ctx(), _pos, _drift, _v4, _feed0, _feed1);
        _clearAuctionsIfLocked();
        emit Deposited(msg.sender, receiver, shares, amount0Used, amount1Used);
    }

    function withdraw(
        uint256 shares,
        uint256 amount0Min,
        uint256 amount1Min,
        address receiver,
        bool reimburseInAero
    ) external override nonReentrant returns (uint256 amount0Out, uint256 amount1Out) {
        if (receiver == address(0)) revert InvalidReceiver();
        if (shares == 0) revert ZeroDeposit();

        uint176 preMainId = _pos.mainTokenId;
        (, bool preLocked, uint256 preUnlockBlock) =
            AeroAdapterLib.checkLockupStatus(address(this), GAUGE, GAUGE_FACTORY, preMainId);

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
        // P5-1 Fix: if an OOR withdraw early-unstaked a locked mainTokenId, hold OOR restaking until full unlock + grace!
        if (
            preLocked && preMainId != 0 && _pos.mainTokenId == preMainId && GAUGE != address(0)
                && !ICLGauge(GAUGE).stakedContains(address(this), preMainId)
        ) {
            uint48 minGrace = uint48(preUnlockBlock + CoreVaultLogicLib.CONSOLIDATE_UNLOCK_GRACE_BLOCKS);
            if (minGrace > _drift.oorRestakeNotBefore) _drift.oorRestakeNotBefore = minGrace;
        }
        if (activeSupply() == 0) {
            // P11-1 Fix: wipe drift & OOR auction clocks when vault empties (never preserve against DEAD_ADDRESS dust)
            delete _drift;
            _pos.outOfRangeSide = 0;
            _pos.outOfRangeSince = 0;
            _pos.rebalanceAuctionStart = 0;
        } else {
            CoreVaultLogicV4Lib.updateDriftState(_ctx(), _pos, _drift, _v4, _feed0, _feed1);
            _clearAuctionsIfLocked();
        }
        emit Withdrawn(msg.sender, receiver, shares, amount0Out, amount1Out);
    }

    /*//////////////////////////////////////////////////////////////
              KEEPER OPERATIONS: TRAILING, DRIFT, YIELD MODE
    //////////////////////////////////////////////////////////////*/

    function pokeFees() external override nonReentrant {
        CoreVaultLogicLib.pokeAndCompoundUnstakedFees(_ctx(), _pos);
    }

    function pokeDrift() external nonReentrant returns (int8 dir, uint40 since) {
        if (activeSupply() == 0) revert InRangeCannotPoke();
        (dir, since) = CoreVaultLogicV4Lib.updateDriftState(_ctx(), _pos, _drift, _v4, _feed0, _feed1);
        emit DriftPoked(dir, since);
        CoreVaultLogicV4Lib.RebalanceEval memory ev = CoreVaultLogicV4Lib.checkCanRebalanceV4(
            _ctx(), _pos, _drift, _params, _v4, _feed0, _feed1, totalSupply(), activeSupply()
        );
        if (!ev.ready || !ev.isDriftCap) {
            _clearAuctionsIfLocked();
            if (CoreVaultLogicV4Lib.shouldResetAuctionV4(_ctx(), _pos, _drift, _params, _v4, _feed0, _feed1, true)) {
                _drift.driftAuctionStart = 0;
                _drift.driftAuctionDir = 0;
            }
            return (dir, since);
        }
        bool expired = _drift.driftAuctionStart != 0
            && block.timestamp > uint256(_drift.driftAuctionStart) + CoreVaultLogicLib.AUCTION_EXPIRY;
        if (
            ev.isDriftCap && (_drift.driftAuctionStart == 0 || expired || _drift.driftAuctionDir != dir)
        ) {
            _drift.driftAuctionStart = uint40(block.timestamp);
            _drift.driftAuctionDir = dir;
            // P9-3 / P10-1 Fix: pause in-range restaking for the full 900s (450-block) Drift-Cap Dutch auction ramp when
            // minStakeBlocks > 0 AND record driftAuctionGraceUntil so VolOracleV4Lib never mistakes it for early-exit grace.
            if (
                GAUGE != address(0) && GAUGE_FACTORY != address(0)
                    && ICLGaugeFactory(GAUGE_FACTORY).minStakeBlocks(GAUGE) > 0
            ) {
                uint48 auctionGrace = uint48(block.number + 460);
                if (auctionGrace > _pos.restakeGraceUntilBlock) _pos.restakeGraceUntilBlock = auctionGrace;
                if (auctionGrace > _drift.driftAuctionGraceUntil) _drift.driftAuctionGraceUntil = auctionGrace;
            }
            emit RebalanceAuctionStarted(dir, _drift.driftAuctionStart);
        }
    }

    function pokeOutOfRange() external override nonReentrant {
        if (activeSupply() == 0) revert InRangeCannotPoke();
        (, int24 spotTick,,,,) = ICLPool(POOL).slot0();
        int8 side = spotTick < _pos.baseLower ? int8(-1) : (spotTick >= _pos.baseUpper ? int8(1) : int8(0));
        (bool ok5m, int24 twap5m) = OracleGuardLib.tryConsultTwapTick(POOL, 300);
        int8 twapSide = twap5m < _pos.baseLower ? int8(-1) : (twap5m >= _pos.baseUpper ? int8(1) : int8(0));

        if (side == 0) {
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
        if ((!ok5m || twapSide == side) && (_pos.outOfRangeSide != side || _pos.outOfRangeSince == 0)) {
            _pos.outOfRangeSide = side;
            _pos.outOfRangeSince = uint40(block.timestamp);
            _pos.rebalanceAuctionStart = 0;
            emit OutOfRangePoked(side, _pos.outOfRangeSince);
        }
        CoreVaultLogicV4Lib.RebalanceEval memory ev = CoreVaultLogicV4Lib.checkCanRebalanceV4(
            _ctx(), _pos, _drift, _params, _v4, _feed0, _feed1, totalSupply(), activeSupply()
        );
        // P7-1, P8-1 & P11-2 Fix: clear auctions if locked in minStakeBlocks or blocked by flash-proof oracle/deadband/straddle condition!
        if (!ev.ready) {
            _clearAuctionsIfLocked();
            if (CoreVaultLogicV4Lib.shouldResetAuctionV4(_ctx(), _pos, _drift, _params, _v4, _feed0, _feed1, false)) {
                _pos.rebalanceAuctionStart = 0;
                emit OutOfRangePoked(_pos.outOfRangeSide, _pos.outOfRangeSince);
            }
            return;
        }
        bool expired = _pos.rebalanceAuctionStart != 0
            && block.timestamp > uint256(_pos.rebalanceAuctionStart) + CoreVaultLogicLib.AUCTION_EXPIRY;
        // P5-2 Fix: never arm a phantom Dutch auction when rebalance() will execute in $0-swap zeroSwapMode!
        if (
            ev.ready && !ev.isDriftCap && !ev.isZeroSwap && (_pos.rebalanceAuctionStart == 0 || expired)
                && _pos.outOfRangeSide == side
        ) {
            _pos.rebalanceAuctionStart = uint40(block.timestamp);
            emit RebalanceAuctionStarted(side, _pos.rebalanceAuctionStart);
        }
    }

    function consolidateStaging() external override nonReentrant {
        uint128 added = CoreVaultLogicLib.executeConsolidateStaging(_ctx(), _pos, _aeroStream, activeSupply());
        _clearAuctionsIfLocked();
        emit StagingConsolidated(_pos.mainTokenId, added);
    }

    function rebalance(address solver, bytes calldata solverData)
        external
        override
        nonReentrant
        returns (int24 newLower, int24 newUpper, uint128 newLiqBase)
    {
        CoreVaultLogicLib.RebalanceResult memory res = CoreVaultLogicV4Lib.executeRebalanceV4(
            _ctx(),
            _pos,
            _aeroStream,
            _drift,
            _params,
            _v4,
            _feed0,
            _feed1,
            totalSupply(),
            activeSupply(),
            solver,
            solverData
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
        (oldState, newState) =
            CoreVaultLogicV4Lib.executeSyncYieldModeV4(_ctx(), _pos, _aeroStream, _drift, _params, _v4, activeSupply());
        _clearAuctionsIfLocked();
        immediate = true;
        if (oldState != newState) emit YieldModeSwitched(oldState, newState);
    }

    function stageYieldModeSwitch() external override nonReentrant returns (ActiveYieldState targetState) {
        (targetState, stagedModeBlock) =
            CoreVaultLogicLib.executeStageYieldModeSwitch(_ctx(), _pos, _params, _feed0, _feed1, _aeroFeed);
        emit YieldModeStaged(targetState, _pos.stagedModeAt);
    }

    function executeYieldModeSwitch() external override nonReentrant returns (ActiveYieldState newState) {
        ActiveYieldState oldState;
        (oldState, newState) = CoreVaultLogicLib.executeConfirmYieldModeSwitch(
            _ctx(), _pos, _aeroStream, _params, _feed0, _feed1, _aeroFeed, stagedModeBlock, activeSupply()
        );
        _clearAuctionsIfLocked();
        emit YieldModeSwitched(oldState, newState);
    }

    /// @dev P8-1 Fix: clears active Drift-Cap / OOR Dutch auctions whenever a permissionless operation
    ///      (re-)stakes `mainTokenId` into `CLGauge` and enters a `minStakeBlocks` lockup, preventing
    ///      unstoppable silent auction aging during lockup.
    function _clearAuctionsIfLocked() internal {
        if (_drift.driftAuctionStart != 0 || _pos.rebalanceAuctionStart != 0) {
            (bool locked,) = isLockupActive();
            if (locked) {
                _drift.driftAuctionStart = 0;
                _drift.driftAuctionDir = 0;
                _pos.rebalanceAuctionStart = 0;
            }
        }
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
        if (_params.yieldMode == YieldModeConfig.AUTO) {
            _pos.yieldState = ActiveYieldState.FEE_EARNING;
            _pos.stagedMode = ActiveYieldState.FEE_EARNING;
            _pos.stagedModeAt = 0;
        }
        emit EmergencyUnstaked(_pos.mainTokenId);
    }
}
