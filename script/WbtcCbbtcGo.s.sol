// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Script.sol";
import "../src/live/WbtcCbbtcArb.sol";

interface IV4Quoter {
    struct QuoteExactSingleParams {
        PoolKey poolKey;
        bool zeroForOne;
        uint128 exactAmount;
        bytes hookData;
    }

    function quoteExactInputSingle(QuoteExactSingleParams memory params)
        external
        returns (uint256 amountOut, uint256 gasEstimate);
}

/// Deploys WbtcCbbtcArb (or reuses CB_CONTRACT if set) and calls go().
///
/// AUTO SIZE (default): reads both pools right now and, in BOTH directions, tries WBTC sizes from
/// 0.001 WBTC up to the cap (CAP_WBTC, default 111 WBTC, about $5,000,000):
///   v4First = true:  WBTC -> cbBTC on Uniswap V4, then cbBTC -> WBTC on Fluid 6cda7 (buys Fluid's WBTC)
///   v4First = false: WBTC -> cbBTC on Fluid 6cda7, then cbBTC -> WBTC on Uniswap V4
/// Each pool is asked for its own quote (Uniswap V4 Quoter; Fluid's swapIn result read from a dry call).
/// It keeps the direction and size with the most WBTC left over and prints it. If nothing makes a profit,
/// it sends nothing. FIXED SIZE: set WBTC_AMOUNT and V4_FIRST (true/false) to skip the search.
/// The contract still reverts on-chain if the WBTC loan is not paid back.
contract WbtcCbbtcGo is Script {
    address constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
    address constant FLUID = 0x3C0441B42195F4aD6aa9a0978E06096ea616CDa7;
    address constant V4_QUOTER = 0x52F0E24D1c21C8A0cB1e5a5dD6198556BD9E1203;
    address constant DEAD = 0x000000000000000000000000000000000000dEaD;

    function run() external {
        address existing = vm.envOr("CB_CONTRACT", address(0));
        uint256 wbtc = vm.envOr("WBTC_AMOUNT", uint256(0));
        bool v4First = vm.envOr("V4_FIRST", false);

        if (wbtc == 0) {
            uint256 cap = vm.envOr("CAP_WBTC", uint256(11_100_000_000)); // 111 WBTC
            int256 bestLeft;
            for (uint256 d = 0; d < 2; d++) {
                bool f = d == 0;
                for (uint256 b = 100_000; ; b = b * 11 / 10) {
                    if (b > cap) b = cap;
                    int256 left = _try(b, f);
                    if (left > bestLeft) (bestLeft, wbtc, v4First) = (left, b, f);
                    if (b == cap) break;
                }
            }
            if (wbtc == 0) {
                console.log("No size makes a profit right now, either direction. Nothing sent.");
                return;
            }
            console.log(v4First ? "Direction: buy cbBTC on Uniswap V4, buy WBTC on Fluid" : "Direction: buy cbBTC on Fluid, buy WBTC on Uniswap V4");
            console.log("WBTC to borrow (8 decimals):", wbtc);
            console.log("WBTC profit (8 decimals):   ", uint256(bestLeft));
        }

        vm.startBroadcast();
        WbtcCbbtcArb arb = existing == address(0) ? new WbtcCbbtcArb() : WbtcCbbtcArb(existing);
        arb.go(wbtc, v4First, 0);
        vm.stopBroadcast();
        console.log("contract", address(arb));
    }

    function _try(uint256 b, bool v4First) internal returns (int256) {
        uint256 cb = v4First ? _v4(true, b) : _fluid(true, b);
        if (cb == 0) return 0;
        uint256 back = v4First ? _fluid(false, cb) : _v4(false, cb);
        if (back == 0) return 0;
        return int256(back) - int256(b);
    }

    function _v4(bool wbtcToCb, uint256 amt) internal returns (uint256 out) {
        PoolKey memory key = PoolKey(WBTC, CBBTC, 50, 1, address(0));
        try IV4Quoter(V4_QUOTER).quoteExactInputSingle(IV4Quoter.QuoteExactSingleParams(key, wbtcToCb, uint128(amt), ""))
        returns (uint256 o, uint256) {
            out = o;
        } catch {}
    }

    /// Fluid called from 0x...dEaD reverts with FluidDexSwapResult(amountOut) instead of swapping.
    function _fluid(bool wbtcToCb, uint256 amt) internal returns (uint256 out) {
        vm.prank(DEAD);
        (bool ok, bytes memory ret) =
            FLUID.call(abi.encodeWithSelector(IFluidDex.swapIn.selector, wbtcToCb, amt, uint256(0), DEAD));
        if (!ok && ret.length == 36 && bytes4(ret) == 0xb3bfda99) {
            assembly {
                out := mload(add(ret, 36))
            }
        }
    }
}
