// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";
import {ICLFactory, ICLPool} from "../src/interfaces/IAeroCL.sol";
import {ICLPoolTape} from "../src/interfaces/IAeroGaugeAndTape.sol";
import {BaseAddresses} from "../src/BaseAddresses.sol";

/// @notice Liveness probe for v2.2 L-02: does CLPoolTape serve 900s / 3600s slot2 (seconds-per-liquidity)
///         windows on the live Meta-Vault pools at the latest block? If not, v2.2 silently disables
///         yield-mode switching (3600s) and zeroes Meta-Vault APR telemetry (900s/3600s).
contract V22TapeLivenessProbe is Test {
    function test_LiveTapeSlot2Windows() public {
        vm.createSelectFork("https://mainnet.base.org");
        address tape = ICLFactory(BaseAddresses.CL_FACTORY).clPoolTape();
        address[5] memory pools = [
            BaseAddresses.POOL_WETH_USDC_CL100,
            BaseAddresses.POOL_WETH_USDC_CL50,
            BaseAddresses.POOL_USDC_CBBTC_CL100,
            BaseAddresses.POOL_USDC_CBBTC_CL50,
            BaseAddresses.POOL_WETH_CBBTC_CL10
        ];
        uint48[3] memory windows = [uint48(900), uint48(3600), uint48(86_400)];
        for (uint256 i = 0; i < pools.length; ++i) {
            (, uint16 card,) = ICLPoolTape(tape).observationBuffers(pools[i]);
            console2.log("pool", i, "tape cardinality", uint256(card));
            console2.log("   spot liquidity", uint256(ICLPool(pools[i]).liquidity()));
            for (uint256 w = 0; w < windows.length; ++w) {
                uint48[] memory secs = new uint48[](2);
                secs[0] = windows[w];
                secs[1] = 0;
                try ICLPoolTape(tape).observe(
                    pools[i], secs, ICLPoolTape.ObservationSlots(true, false, false, false, false)
                ) returns (ICLPoolTape.Observation[] memory obs) {
                    uint256 dt = obs[1].blockTimestamp - obs[0].blockTimestamp;
                    uint160 d;
                    unchecked {
                        d = obs[1].secondsPerLiquidityCumulativeX128 - obs[0].secondsPerLiquidityCumulativeX128;
                    }
                    uint256 liq = d > 0 ? (dt << 128) / uint256(d) : 0;
                    console2.log("   window", uint256(windows[w]), "twapLiq", liq);
                } catch {
                    console2.log("   window", uint256(windows[w]), "OBSERVE REVERTED");
                }
            }
        }
    }
}
