// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Script.sol";
import "../src/live/WbtcWethSushiArb.sol";

interface IQuoterV2 {
    struct QuoteExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint24 fee;
        uint160 sqrtPriceLimitX96;
    }

    function quoteExactInputSingle(QuoteExactInputSingleParams memory params)
        external
        returns (uint256 amountOut, uint160 sqrtPriceX96After, uint32 initializedTicksCrossed, uint256 gasEstimate);
}

/// Deploys WbtcWethSushiArb (or reuses SUSHI_CONTRACT if set) and calls go().
///
/// AUTO SIZE (default): reads both pools right now and tries WBTC sizes from 0.001 WBTC up to the cap
/// (CAP_WBTC, default 22.3 WBTC, about $1,000,000). For each size it asks:
///   - SushiSwap: how much WETH do I get for this WBTC?  -> that is the WETH to borrow
///   - Uniswap V3 1% (526F, its own quoter): how much WBTC do I get for that WETH?
/// and keeps the size with the most WBTC left over. If no size makes a profit, it stops and sends nothing.
/// FIXED SIZE: set WBTC_AMOUNT and WETH_AMOUNT to skip the search.
/// The contract still reverts on-chain if the trade does not pay back both loans.
contract WbtcWethSushiGo is Script {
    address constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant SUSHI = 0xCEfF51756c56CeFFCA006cD410B03FFC46dd3a58;
    address constant QUOTER = 0x61fFE014bA17989E743c5F6cB21bF9697530B21e; // Uniswap QuoterV2

    function run() external {
        address existing = vm.envOr("SUSHI_CONTRACT", address(0));
        uint256 wbtc = vm.envOr("WBTC_AMOUNT", uint256(0));
        uint256 weth = vm.envOr("WETH_AMOUNT", uint256(0));

        if (wbtc == 0) {
            uint256 cap = vm.envOr("CAP_WBTC", uint256(2_230_000_000)); // 22.3 WBTC
            int256 bestLeft;
            for (uint256 b = 100_000; b <= cap; b = b * 11 / 10) {
                (uint256 w, int256 left) = _try(b);
                if (left > bestLeft) (bestLeft, wbtc, weth) = (left, b, w);
            }
            (uint256 wc, int256 lc) = _try(cap);
            if (lc > bestLeft) (bestLeft, wbtc, weth) = (lc, cap, wc);

            if (wbtc == 0) {
                console.log("No size makes a profit right now. Nothing sent.");
                return;
            }
            console.log("Best WBTC to borrow (8 decimals):", wbtc);
            console.log("WETH to borrow (18 decimals):   ", weth);
            console.log("WBTC left over (8 decimals):    ", uint256(bestLeft));
        }

        vm.startBroadcast();
        WbtcWethSushiArb arb = existing == address(0) ? new WbtcWethSushiArb() : WbtcWethSushiArb(existing);
        arb.go(wbtc, weth, 0, 0);
        vm.stopBroadcast();
        console.log("contract", address(arb));
    }

    /// Sell b WBTC on Sushi -> WETH w; buy WBTC with w on 526F -> got. Returns w and got - b.
    function _try(uint256 b) internal returns (uint256 w, int256 left) {
        (uint112 r0, uint112 r1,) = IV2Pair(SUSHI).getReserves(); // r0 WBTC, r1 WETH
        uint256 inFee = b * 997;
        w = (inFee * r1) / (uint256(r0) * 1000 + inFee);
        if (w == 0) return (0, 0);
        try IQuoterV2(QUOTER).quoteExactInputSingle(
            IQuoterV2.QuoteExactInputSingleParams(WETH, WBTC, w, 10_000, 0)
        ) returns (uint256 got, uint160, uint32, uint256) {
            left = int256(got) - int256(b);
        } catch {
            left = 0;
        }
    }
}
