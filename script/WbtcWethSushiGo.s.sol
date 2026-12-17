// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Script.sol";
import "../src/live/WbtcWethSushiArb.sol";

/// Deploys WbtcWethSushiArb (or reuses SUSHI_CONTRACT if set) and calls go().
/// Default size: 22.3 WBTC and 720 WETH (about $1,000,000 each). Change with WBTC_AMOUNT / WETH_AMOUNT.
/// forge simulates it first; if either loan can't be repaid it reverts and nothing is sent.
contract WbtcWethSushiGo is Script {
    function run() external {
        address existing = vm.envOr("SUSHI_CONTRACT", address(0));
        uint256 wbtc = vm.envOr("WBTC_AMOUNT", uint256(2_230_000_000));    // 22.3 WBTC
        uint256 weth = vm.envOr("WETH_AMOUNT", uint256(720_000_000_000_000_000_000)); // 720 WETH
        vm.startBroadcast();
        WbtcWethSushiArb arb = existing == address(0) ? new WbtcWethSushiArb() : WbtcWethSushiArb(existing);
        arb.go(wbtc, weth, 0, 0);
        vm.stopBroadcast();
        console.log("contract", address(arb));
    }
}
