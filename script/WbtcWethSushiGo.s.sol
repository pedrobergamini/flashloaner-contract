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
/// AUTO SIZE (default): reads both pools right now and, in BOTH directions, tries WBTC sizes from
/// 0.001 WBTC up to the cap (CAP_WBTC, default 22.3 WBTC, about $1,000,000):
///   normal: sell the WBTC on SushiSwap -> WETH, buy WBTC back with that WETH on 526F (its own quoter)
///   flip:   sell the WBTC on 526F -> WETH, buy WBTC back with that WETH on SushiSwap
/// It keeps the direction and size with the most WBTC left over. If nothing makes a profit, it sends nothing.
/// FIXED SIZE: set WBTC_AMOUNT, WETH_AMOUNT and FLIP (true/false) to skip the search.
/// The contract still reverts on-chain if the trade does not pay back both loans. Profit is paid in WBTC.
contract WbtcWethSushiGo is Script {
    address constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant SUSHI = 0xCEfF51756c56CeFFCA006cD410B03FFC46dd3a58;
    address constant QUOTER = 0x61fFE014bA17989E743c5F6cB21bF9697530B21e; // Uniswap QuoterV2

    function run() external {
        address existing = vm.envOr("SUSHI_CONTRACT", address(0));
        uint256 wbtc = vm.envOr("WBTC_AMOUNT", uint256(0));
        uint256 weth = vm.envOr("WETH_AMOUNT", uint256(0));
        bool flip = vm.envOr("FLIP", false);

        if (wbtc == 0) {
            uint256 cap = vm.envOr("CAP_WBTC", uint256(2_230_000_000)); // 22.3 WBTC
            int256 bestLeft;
            for (uint256 d = 0; d < 2; d++) {
                bool f = d == 1;
                for (uint256 b = 100_000; ; b = b * 11 / 10) {
                    if (b > cap) b = cap;
                    (uint256 w, int256 left) = _try(b, f);
                    if (left > bestLeft) (bestLeft, wbtc, weth, flip) = (left, b, w, f);
                    if (b == cap) break;
                }
            }
            if (wbtc == 0) {
                console.log("No size makes a profit right now, either direction. Nothing sent.");
                return;
            }
            console.log(flip ? "Direction: FLIP (sell WBTC on 526F, buy on Sushi)" : "Direction: NORMAL (sell WBTC on Sushi, buy on 526F)");
            console.log("WBTC to borrow (8 decimals): ", wbtc);
            console.log("WETH to borrow (18 decimals):", weth);
            console.log("WBTC profit (8 decimals):    ", uint256(bestLeft));
        }

        vm.startBroadcast();
        WbtcWethSushiArb arb = existing == address(0) ? new WbtcWethSushiArb() : WbtcWethSushiArb(existing);
        arb.go(wbtc, weth, flip, 0);
        vm.stopBroadcast();
        console.log("contract", address(arb));
    }

    /// Returns the WETH to borrow (= what selling b WBTC pays) and the WBTC left after buying back with it.
    function _try(uint256 b, bool flip) internal returns (uint256 w, int256 left) {
        (uint112 r0, uint112 r1,) = IV2Pair(SUSHI).getReserves(); // r0 WBTC, r1 WETH
        if (!flip) {
            w = _v2Out(b, r0, r1);
            uint256 got = _quote(WETH, WBTC, w);
            left = int256(got) - int256(b);
        } else {
            w = _quote(WBTC, WETH, b);
            uint256 got = _v2Out(w, r1, r0);
            left = int256(got) - int256(b);
        }
        if (w == 0) left = 0;
    }

    function _v2Out(uint256 amtIn, uint256 rIn, uint256 rOut) internal pure returns (uint256) {
        uint256 inFee = amtIn * 997;
        return (inFee * rOut) / (rIn * 1000 + inFee);
    }

    function _quote(address tin, address tout, uint256 amt) internal returns (uint256 out) {
        if (amt == 0) return 0;
        try IQuoterV2(QUOTER).quoteExactInputSingle(IQuoterV2.QuoteExactInputSingleParams(tin, tout, amt, 10_000, 0))
        returns (uint256 o, uint160, uint32, uint256) {
            out = o;
        } catch {}
    }
}
