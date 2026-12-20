// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Script.sol";
import "../src/live/WeethFluidEkuboArb.sol";

/// Deploys WeethFluidEkuboArb (or reuses WE_CONTRACT if set) and calls go().
///
/// Pools:
///   Fluid weETH/ETH     0x86f874212335af27c41cdb855c2255543d1499ce (fee 0.008%)
///   Ekubo V3 weETH/ETH  pool id 0xf6c29ea1f4a750ff0ec1d33a2775a0168013215695f20f66666ba0b3237dbead
///                       in core 0x00000000000014aA86C5d3c41765bb24e11bd701 (fee 0.008%)
///
/// AUTO SIZE (default): before sending anything it runs the contract's own quote() (the full loop,
/// Morpho loan included, then reverts) against the live chain, in BOTH directions, for ETH sizes from
/// 0.01 ETH up to the cap (CAP_ETH in wei, default 500 ETH):
///   fluidFirst = true:  buy weETH on Fluid, sell it on Ekubo
///   fluidFirst = false: buy weETH on Ekubo, sell it on Fluid
/// It keeps the direction and size with the most ETH left over and prints it. If nothing makes a
/// profit it sends nothing (no deploy, no gas spent).
/// FIXED SIZE: set ETH_AMOUNT (wei) and FLUID_FIRST (true/false) to skip the search.
/// The contract still reverts on-chain with Shortfall if the loan is not paid back plus MIN_PROFIT.
///
/// Dry run (sends nothing):  forge script script/WeethFluidEkuboGo.s.sol --rpc-url $RPC_URL
/// Live (only after you approve): add --broadcast --private-key <key from your .env>
contract WeethFluidEkuboGo is Script {
    function run() external {
        address existing = vm.envOr("WE_CONTRACT", address(0));
        uint256 eth = vm.envOr("ETH_AMOUNT", uint256(0));
        bool fluidFirst = vm.envOr("FLUID_FIRST", false);
        uint256 minProfit = vm.envOr("MIN_PROFIT", uint256(0));

        if (eth == 0) {
            // Local copy, never broadcast: only used to run quote().
            WeethFluidEkuboArb q = existing == address(0) ? new WeethFluidEkuboArb() : WeethFluidEkuboArb(payable(existing));
            uint256 cap = vm.envOr("CAP_ETH", uint256(500 ether));
            int256 bestLeft;
            for (uint256 d = 0; d < 2; d++) {
                bool f = d == 0;
                for (uint256 b = 0.01 ether; ; b = b * 12 / 10) {
                    if (b > cap) b = cap;
                    int256 left = _quote(q, b, f);
                    if (left > bestLeft) (bestLeft, eth, fluidFirst) = (left, b, f);
                    if (b == cap) break;
                }
            }
            if (eth == 0) {
                console.log("No size makes a profit right now, either direction. Nothing sent.");
                return;
            }
            console.log(fluidFirst ? "Direction: buy weETH on Fluid, sell on Ekubo" : "Direction: buy weETH on Ekubo, sell on Fluid");
            console.log("ETH to borrow (wei):", eth);
            console.log("ETH profit (wei):   ", uint256(bestLeft));
        }

        vm.startBroadcast();
        WeethFluidEkuboArb arb = existing == address(0) ? new WeethFluidEkuboArb() : WeethFluidEkuboArb(payable(existing));
        arb.go(eth, fluidFirst, minProfit);
        vm.stopBroadcast();
        console.log("contract", address(arb));
    }

    /// ETH left over (can be negative) for one size and direction, from the contract's quote().
    function _quote(WeethFluidEkuboArb q, uint256 amt, bool fluidFirst) internal returns (int256) {
        try q.quote(amt, fluidFirst) {} catch (bytes memory ret) {
            if (ret.length == 68 && bytes4(ret) == WeethFluidEkuboArb.Quote.selector) {
                uint256 borrowed;
                uint256 back;
                assembly {
                    borrowed := mload(add(ret, 36))
                    back := mload(add(ret, 68))
                }
                return int256(back) - int256(borrowed);
            }
        }
        return type(int256).min;
    }
}
