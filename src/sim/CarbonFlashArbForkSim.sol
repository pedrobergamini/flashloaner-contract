// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {CarbonFlashArb} from "../live/CarbonFlashArb.sol";

/// Read-only fork check, one eth_call with no `to`. Deploys CarbonFlashArb inside the call and runs
/// borrow USDT -> buy WBTC on Uni V3 WBTC/USDT 0.05% -> sell to Carbon WBTC/USDC strategies -> USDC->USDT
/// at $1K, $10K, $50K, $100K and $150K with minProfit 0. Returns each run's revert data (empty = profit).
contract CarbonFlashArbForkSim {
    address constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant WBTC_USDT_V3_05 = 0x56534741CD8B152df6d48AdF7ac51f75169A83b2;
    address constant USDC_USDT_V3_01 = 0x3416cF6C708Da44DB2624D63ea0AAef7113527C6;

    constructor() {
        CarbonFlashArb arb = new CarbonFlashArb();
        // The two WBTC/USDC strategies that held the most USDC at block 26,646,053 ($2.38 and $5.00).
        uint256[] memory ids = new uint256[](2);
        ids[0] = (uint256(0xc) << 128) | 0x1e0;
        ids[1] = (uint256(0xc) << 128) | 0x58a;
        uint128[] memory amts = new uint128[](1);
        amts[0] = 100; // 100 sats to the first, the rest to the second
        uint256[5] memory sizes = [uint256(1_000e6), 10_000e6, 50_000e6, 100_000e6, 150_000e6];
        bytes[] memory res = new bytes[](5);
        for (uint256 i = 0; i < 5; i++) {
            CarbonFlashArb.Params memory p =
                CarbonFlashArb.Params(USDT, sizes[i], WBTC_USDT_V3_05, ids, amts, USDC, USDC_USDT_V3_01, 0);
            try arb.run(p) {
                res[i] = "";
            } catch (bytes memory err) {
                res[i] = err;
            }
        }
        bytes memory ret = abi.encode(block.number, res);
        assembly {
            return(add(ret, 32), mload(ret))
        }
    }
}
