// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IAggregatorV3} from "./interfaces/IExternalInfra.sol";
import {ICLFactory, ICLPool} from "./interfaces/IAeroCL.sol";
import {ICLGaugeFactory} from "./interfaces/IAeroGaugeAndTape.sol";
import {
    FeedConfig,
    IVaultFactory,
    OracleTier,
    StrategyParams,
    VaultDeploymentArgs,
    YieldModeConfig
} from "./interfaces/IAeroALM.sol";
import {CoreVaultDeployer, AutoVaultDeployer} from "./Deployers.sol";

/// @title VaultFactory
/// @notice Immutable, ownerless Two-Tier permissionless factory for AeroALM `(CoreVault, AutoCompoundVault)` pairs.
contract VaultFactory is IVaultFactory {
    struct CanonicalFeedInit {
        address token;
        address feed;
        uint32 maxStaleness;
    }

    struct FactoryInitParams {
        address clFactory;
        address nft;
        address gaugeFactory;
        address aero;
        address weth;
        address usdc;
        address aeroWethPool;
        address aeroUsdcPool;
        address sequencerUptimeFeed;
        address coreDeployer;
        address autoDeployer;
        address flagshipPoolEthUsdc;
        address flagshipPoolBtcUsdc;
        address flagshipPoolEthBtc;
        CanonicalFeedInit[] feeds;
    }

    /*//////////////////////////////////////////////////////////////
                                IMMUTABLES
    //////////////////////////////////////////////////////////////*/

    address public immutable override CL_FACTORY;
    address public immutable override NFT;
    address public immutable override GAUGE_FACTORY;
    address public immutable override AERO;
    address public immutable override WETH;
    address public immutable USDC;
    address public immutable override AERO_WETH_POOL;
    address public immutable AERO_USDC_POOL;
    address public immutable override SEQUENCER_UPTIME_FEED;

    CoreVaultDeployer public immutable CORE_DEPLOYER;
    AutoVaultDeployer public immutable AUTO_DEPLOYER;

    address public immutable FLAGSHIP_POOL_ETH_USDC;
    address public immutable FLAGSHIP_POOL_BTC_USDC;
    address public immutable FLAGSHIP_POOL_ETH_BTC;

    /*//////////////////////////////////////////////////////////////
                            REGISTRY STORAGE
    //////////////////////////////////////////////////////////////*/

    mapping(address => FeedConfig) internal _canonicalFeeds;
    VaultRecord[] internal _vaults;
    mapping(address => address) public override autoVaultForCore;
    mapping(address => address) public override coreVaultForAuto;
    mapping(address => bool) public override isVault;
    mapping(address => address[]) internal _poolVaults;
    mapping(bytes32 => address) public deployedByConfigHash;
    mapping(address => bool) public flagshipDeployedForPool;

    /*//////////////////////////////////////////////////////////////
                                EVENTS
    //////////////////////////////////////////////////////////////*/

    event VaultCreated(
        address indexed pool,
        address indexed coreVault,
        address indexed autoVault,
        OracleTier oracleTier,
        bool isFlagship,
        StrategyParams params
    );

    /*//////////////////////////////////////////////////////////////
                                ERRORS
    //////////////////////////////////////////////////////////////*/

    error InvalidAddress();
    error InvalidPool(address pool);
    error InvalidGauge(address gauge);
    error UnsupportedTokenDecimals(address token, uint8 decimals);
    error InvalidStrategyParam(string paramName);
    error InvalidAeroHopPool(address hopPool);
    error DuplicateVaultConfiguration(address existingCoreVault);

    /*//////////////////////////////////////////////////////////////
                              CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    constructor(FactoryInitParams memory init) {
        if (
            init.clFactory == address(0) || init.nft == address(0) || init.gaugeFactory == address(0)
                || init.aero == address(0) || init.weth == address(0) || init.coreDeployer == address(0)
                || init.autoDeployer == address(0)
        ) {
            revert InvalidAddress();
        }

        CL_FACTORY = init.clFactory;
        NFT = init.nft;
        GAUGE_FACTORY = init.gaugeFactory;
        AERO = init.aero;
        WETH = init.weth;
        USDC = init.usdc;
        AERO_WETH_POOL = init.aeroWethPool;
        AERO_USDC_POOL = init.aeroUsdcPool;
        SEQUENCER_UPTIME_FEED = init.sequencerUptimeFeed;

        CORE_DEPLOYER = CoreVaultDeployer(init.coreDeployer);
        AUTO_DEPLOYER = AutoVaultDeployer(init.autoDeployer);

        FLAGSHIP_POOL_ETH_USDC = init.flagshipPoolEthUsdc;
        FLAGSHIP_POOL_BTC_USDC = init.flagshipPoolBtcUsdc;
        FLAGSHIP_POOL_ETH_BTC = init.flagshipPoolEthBtc;

        for (uint256 i = 0; i < init.feeds.length; ++i) {
            CanonicalFeedInit memory f = init.feeds[i];
            if (f.token == address(0) || f.feed == address(0) || f.maxStaleness == 0) {
                revert InvalidAddress();
            }
            uint8 tDec = IERC20Metadata(f.token).decimals();
            uint8 fDec = IAggregatorV3(f.feed).decimals();
            _canonicalFeeds[f.token] = FeedConfig({
                feed: f.feed,
                maxStaleness: f.maxStaleness,
                feedDecimals: fDec,
                tokenDecimals: tDec
            });
        }
    }

    /*//////////////////////////////////////////////////////////////
                            REGISTRY VIEWS
    //////////////////////////////////////////////////////////////*/

    function canonicalFeeds(address token) external view override returns (FeedConfig memory) {
        return _canonicalFeeds[token];
    }

    function allVaultsLength() external view override returns (uint256) {
        return _vaults.length;
    }

    function getVaultRecord(uint256 index) external view override returns (VaultRecord memory) {
        return _vaults[index];
    }

    function getVaultRecords(uint256 offset, uint256 limit)
        external
        view
        override
        returns (VaultRecord[] memory records)
    {
        uint256 len = _vaults.length;
        if (offset >= len || limit == 0) return new VaultRecord[](0);
        uint256 count = len - offset < limit ? len - offset : limit;
        records = new VaultRecord[](count);
        for (uint256 i = 0; i < count; ++i) {
            records[i] = _vaults[offset + i];
        }
    }

    function poolVaults(address pool) external view override returns (address[] memory) {
        return _poolVaults[pool];
    }

    /*//////////////////////////////////////////////////////////////
                    PERMISSIONLESS VAULT CREATION
    //////////////////////////////////////////////////////////////*/

    function createVault(
        address pool,
        StrategyParams calldata params,
        string calldata name,
        string calldata symbol
    ) external override returns (address coreVault, address autoVault) {
        if (!ICLFactory(CL_FACTORY).isPool(pool)) revert InvalidPool(pool);

        address token0 = ICLPool(pool).token0();
        address token1 = ICLPool(pool).token1();
        int24 tickSpacing = ICLPool(pool).tickSpacing();
        address gauge = ICLPool(pool).gauge();

        if (gauge != address(0) && !ICLGaugeFactory(GAUGE_FACTORY).isGauge(gauge)) {
            revert InvalidGauge(gauge);
        }
        if (gauge == address(0) && params.yieldMode == YieldModeConfig.ALWAYS_STAKE) {
            revert InvalidStrategyParam("yieldMode");
        }

        uint8 dec0 = IERC20Metadata(token0).decimals();
        uint8 dec1 = IERC20Metadata(token1).decimals();
        if (dec0 < 6 || dec0 > 18) revert UnsupportedTokenDecimals(token0, dec0);
        if (dec1 < 6 || dec1 > 18) revert UnsupportedTokenDecimals(token1, dec1);

        FeedConfig memory feed0 = _canonicalFeeds[token0];
        FeedConfig memory feed1 = _canonicalFeeds[token1];
        if (feed0.feed == address(0)) feed0.tokenDecimals = dec0;
        if (feed1.feed == address(0)) feed1.tokenDecimals = dec1;

        OracleTier tier = (feed0.feed != address(0) && feed1.feed != address(0))
            ? OracleTier.TIER_1_DUAL_ORACLE
            : OracleTier.TIER_2_TWAP_GUARDED;

        FeedConfig memory hopPartnerFeed = _validateParamsAndHop(pool, token0, token1, tickSpacing, tier, feed0, feed1, params);

        bytes32 configHash = keccak256(
            abi.encode(
                pool,
                params.halfWidthTicks,
                params.twapWindow,
                params.maxDeviationTicks,
                params.cooldown,
                params.maxSwapBps,
                params.maxSlippageBps,
                params.skewK,
                params.yieldMode,
                params.aeroHopPool,
                params.crashDelay,
                params.crashVelocityTicks
            )
        );
        if (deployedByConfigHash[configHash] != address(0)) {
            revert DuplicateVaultConfiguration(deployedByConfigHash[configHash]);
        }

        // Expand observation cardinality so TWAP windows never revert on sparse history
        _ensureCardinality(pool, tier == OracleTier.TIER_1_DUAL_ORACLE ? uint16(1800) : uint16(3800));
        if (params.aeroHopPool != address(0)) {
            _ensureCardinality(params.aeroHopPool, 3800);
        }

        string memory vName = bytes(name).length > 0
            ? name
            : string.concat("Freevert ", IERC20Metadata(token0).symbol(), "/", IERC20Metadata(token1).symbol());
        string memory vSym = bytes(symbol).length > 0
            ? symbol
            : string.concat("fv", IERC20Metadata(token0).symbol(), "-", IERC20Metadata(token1).symbol());

        VaultDeploymentArgs memory args = VaultDeploymentArgs({
            factory: address(this),
            clFactory: CL_FACTORY,
            nft: NFT,
            gaugeFactory: GAUGE_FACTORY,
            pool: pool,
            gauge: gauge,
            aero: AERO,
            weth: WETH,
            usdc: USDC,
            aeroWethPool: AERO_WETH_POOL,
            aeroUsdcPool: AERO_USDC_POOL,
            sequencerUptimeFeed: SEQUENCER_UPTIME_FEED,
            feed0: feed0,
            feed1: feed1,
            aeroFeed: _canonicalFeeds[AERO],
            hopPartnerFeed: hopPartnerFeed,
            oracleTier: tier,
            params: params,
            name: vName,
            symbol: vSym
        });

        coreVault = CORE_DEPLOYER.deployCoreVault(configHash, args);
        autoVault = AUTO_DEPLOYER.deployAutoVault(
            configHash,
            coreVault,
            args,
            string.concat("Auto-Compounding ", vName),
            string.concat("ac", vSym)
        );

        bool isFlagship = _checkAndMarkFlagship(pool, params);

        deployedByConfigHash[configHash] = coreVault;
        autoVaultForCore[coreVault] = autoVault;
        coreVaultForAuto[autoVault] = coreVault;
        isVault[coreVault] = true;
        isVault[autoVault] = true;
        _poolVaults[pool].push(coreVault);

        _vaults.push(
            VaultRecord({
                coreVault: coreVault,
                autoVault: autoVault,
                pool: pool,
                gauge: gauge,
                token0: token0,
                token1: token1,
                tickSpacing: tickSpacing,
                oracleTier: tier,
                isFlagship: isFlagship,
                createdAt: uint40(block.timestamp)
            })
        );

        emit VaultCreated(pool, coreVault, autoVault, tier, isFlagship, params);
    }

    /*//////////////////////////////////////////////////////////////
                    TWO-TIER PARAMETER & HOP VALIDATION
    //////////////////////////////////////////////////////////////*/

    function _validateParamsAndHop(
        address pool,
        address token0,
        address token1,
        int24 tickSpacing,
        OracleTier tier,
        FeedConfig memory,
        FeedConfig memory,
        StrategyParams calldata params
    ) internal view returns (FeedConfig memory hopPartnerFeed) {
        if (params.halfWidthTicks <= 0 || params.halfWidthTicks % tickSpacing != 0) {
            revert InvalidStrategyParam("halfWidthTicks");
        }
        if (params.skewK < -2500 || params.skewK > 2500) {
            revert InvalidStrategyParam("skewK");
        }
        if (params.crashDelay > 86_400) {
            revert InvalidStrategyParam("crashDelay");
        }
        if (params.crashVelocityTicks < 0 || params.crashVelocityTicks > 1_000) {
            revert InvalidStrategyParam("crashVelocityTicks");
        }
        if ((params.crashDelay == 0) != (params.crashVelocityTicks == 0)) {
            revert InvalidStrategyParam("crashDelay");
        }

        uint24 poolFeePips = ICLPool(pool).fee();
        uint16 poolBaseFeeBps = uint16(poolFeePips / 100);

        if (tier == OracleTier.TIER_1_DUAL_ORACLE) {
            int24 minW = tickSpacing * 2 > 100 ? tickSpacing * 2 : int24(100);
            if (params.halfWidthTicks < minW || params.halfWidthTicks > 4000) {
                revert InvalidStrategyParam("halfWidthTicks");
            }
            if (params.twapWindow < 600 || params.twapWindow > 7200) {
                revert InvalidStrategyParam("twapWindow");
            }
            int24 maxDevCap = params.halfWidthTicks / 2 < 100 ? params.halfWidthTicks / 2 : int24(100);
            if (params.maxDeviationTicks < 20 || params.maxDeviationTicks > maxDevCap) {
                revert InvalidStrategyParam("maxDeviationTicks");
            }
            if (params.cooldown < 300 || params.cooldown > 86_400) {
                revert InvalidStrategyParam("cooldown");
            }
            if (params.maxSwapBps < 2000 || params.maxSwapBps > 6000) {
                revert InvalidStrategyParam("maxSwapBps");
            }
            uint16 slipCeil = poolBaseFeeBps + 50 > 100 ? poolBaseFeeBps + 50 : 100;
            if (slipCeil > 300) slipCeil = 300;
            if (params.maxSlippageBps < 10 || params.maxSlippageBps > slipCeil) {
                revert InvalidStrategyParam("maxSlippageBps");
            }
            if (params.aeroHopPool != address(0)) {
                revert InvalidAeroHopPool(params.aeroHopPool);
            }
        } else {
            int24 minW = tickSpacing * 2 > 200 ? tickSpacing * 2 : int24(200);
            if (params.halfWidthTicks < minW || params.halfWidthTicks > 6000) {
                revert InvalidStrategyParam("halfWidthTicks");
            }
            if (params.twapWindow < 1800 || params.twapWindow > 7200) {
                revert InvalidStrategyParam("twapWindow");
            }
            int24 maxDevCap = params.halfWidthTicks / 2 < 80 ? params.halfWidthTicks / 2 : int24(80);
            if (params.maxDeviationTicks < 20 || params.maxDeviationTicks > maxDevCap) {
                revert InvalidStrategyParam("maxDeviationTicks");
            }
            if (params.cooldown < 1800 || params.cooldown > 86_400) {
                revert InvalidStrategyParam("cooldown");
            }
            if (params.maxSwapBps < 1500 || params.maxSwapBps > 3500) {
                revert InvalidStrategyParam("maxSwapBps");
            }
            uint16 slipCeil = poolBaseFeeBps + 75 > 150 ? poolBaseFeeBps + 75 : 150;
            if (slipCeil > 350) slipCeil = 350;
            if (params.maxSlippageBps < 10 || params.maxSlippageBps > slipCeil) {
                revert InvalidStrategyParam("maxSlippageBps");
            }

            // Class B vs Class C Hop Validation (P5-A3-L01 Fix: require direct self-compoundable leg AERO/WETH/USDC)
            bool hasDirectQuoteLeg =
                (token0 == AERO || token1 == AERO || token0 == WETH || token1 == WETH || token0 == USDC || token1 == USDC);
            if (!hasDirectQuoteLeg) {
                if (params.aeroHopPool == address(0) || !ICLFactory(CL_FACTORY).isPool(params.aeroHopPool)) {
                    revert InvalidAeroHopPool(params.aeroHopPool);
                }
                address h0 = ICLPool(params.aeroHopPool).token0();
                address h1 = ICLPool(params.aeroHopPool).token1();
                address partner;
                if (h0 == token0 || h0 == token1) partner = h1;
                else if (h1 == token0 || h1 == token1) partner = h0;
                else revert InvalidAeroHopPool(params.aeroHopPool);

                if (partner != AERO) {
                    // M-02(Final) & P5-A3-L01 Fix: AUTO mode converts via AERO/WETH; self-compound routes AERO/WETH/USDC
                    if (partner != WETH && (params.yieldMode == YieldModeConfig.AUTO || partner != USDC)) {
                        revert InvalidAeroHopPool(params.aeroHopPool);
                    }
                    hopPartnerFeed = _canonicalFeeds[partner];
                    if (hopPartnerFeed.feed == address(0)) {
                        revert InvalidAeroHopPool(params.aeroHopPool);
                    }
                }
            } else if (params.aeroHopPool != address(0)) {
                if (!ICLFactory(CL_FACTORY).isPool(params.aeroHopPool)) {
                    revert InvalidAeroHopPool(params.aeroHopPool);
                }
                address h0 = ICLPool(params.aeroHopPool).token0();
                address h1 = ICLPool(params.aeroHopPool).token1();
                if (h0 != token0 && h0 != token1 && h1 != token0 && h1 != token1) {
                    revert InvalidAeroHopPool(params.aeroHopPool);
                }
            }
        }
    }

    function _ensureCardinality(address pool, uint16 targetCard) internal {
        (,,,, uint16 cardNext,) = ICLPool(pool).slot0();
        if (cardNext < targetCard) {
            // M-04(B) Fix: cap step to +150 slots & 4M gas so createVault never OOGs under Base's 16.77M per-tx gas limit
            uint16 stepTarget = uint256(cardNext) + 150 < uint256(targetCard) ? cardNext + 150 : targetCard;
            try ICLPool(pool).increaseObservationCardinalityNext{gas: 4_000_000}(stepTarget) {} catch {}
        }
    }

    function _checkAndMarkFlagship(address pool, StrategyParams calldata p) internal returns (bool) {
        if (flagshipDeployedForPool[pool]) return false;
        if (
            p.twapWindow != 1800 || p.cooldown != 900 || p.maxSwapBps != 5500 || p.skewK != 0
                || p.yieldMode != YieldModeConfig.AUTO || p.aeroHopPool != address(0)
        ) {
            return false;
        }
        if (pool == FLAGSHIP_POOL_ETH_USDC) {
            if (
                p.halfWidthTicks == 300 && p.maxDeviationTicks == 50 && p.maxSlippageBps == 50
                    && p.crashDelay == 21_600 && p.crashVelocityTicks == 300
            ) {
                flagshipDeployedForPool[pool] = true;
                return true;
            }
        } else if (pool == FLAGSHIP_POOL_BTC_USDC) {
            if (
                p.halfWidthTicks == 300 && p.maxDeviationTicks == 50 && p.maxSlippageBps == 50
                    && p.crashDelay == 14_400 && p.crashVelocityTicks == 1
            ) {
                flagshipDeployedForPool[pool] = true;
                return true;
            }
        } else if (pool == FLAGSHIP_POOL_ETH_BTC) {
            if (
                p.halfWidthTicks == 150 && p.maxDeviationTicks == 40 && p.maxSlippageBps == 60
                    && p.crashDelay == 21_600 && p.crashVelocityTicks == 1
            ) {
                flagshipDeployedForPool[pool] = true;
                return true;
            }
        }
        return false;
    }
}
