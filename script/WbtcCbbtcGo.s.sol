// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Script.sol";
import "../src/live/WbtcCbbtcArb.sol";

/// Deploys WbtcCbbtcArb (or reuses CB_CONTRACT if set) and calls
/// go(111 WBTC, buy on Fluid / sell on Uniswap V4, min profit 0).
/// forge simulates it first; if the trade would not pay back the loan it reverts and nothing is sent.
contract WbtcCbbtcGo is Script {
    uint256 constant WBTC_AMOUNT = 11_100_000_000; // 111 WBTC (8 decimals)

    function run() external {
        address existing = vm.envOr("CB_CONTRACT", address(0));
        vm.startBroadcast();
        WbtcCbbtcArb arb = existing == address(0) ? new WbtcCbbtcArb() : WbtcCbbtcArb(existing);
        arb.go(WBTC_AMOUNT, false, 0);
        vm.stopBroadcast();
        console.log("contract", address(arb));
    }
}
