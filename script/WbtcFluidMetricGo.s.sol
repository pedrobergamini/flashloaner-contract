// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Script.sol";
import "../src/live/WbtcFluidMetricArb.sol";

/// Quote helper, only created inside the simulation (never sent): asks a Metric pool what a swap pays.
contract MetricQuoter {
    error Q(int256 a0, int256 a1);

    function q(address pool, bool zeroForOne, uint256 amt) external returns (uint256 out) {
        try IMetricPool(pool).swap(address(this), zeroForOne, int128(int256(amt)), zeroForOne ? 0 : type(uint128).max, "", "") {
        } catch (bytes memory r) {
            if (r.length == 68 && bytes4(r) == Q.selector) {
                int256 a0;
                int256 a1;
                assembly {
                    a0 := mload(add(r, 36))
                    a1 := mload(add(r, 68))
                }
                out = uint256(zeroForOne ? -a1 : -a0);
            }
        }
    }

    function metricOmmSwapCallback(int256 a0, int256 a1, bytes calldata) external pure {
        revert Q(a0, a1);
    }
}

/// Deploys WbtcFluidMetricArb (or reuses METRIC_CONTRACT if set) and calls go().
/// DEFAULT: borrow 5.80 WBTC and buy Fluid's WBTC (Metric WBTC->USDC, Metric USDC->cbBTC, Fluid cbBTC->WBTC).
/// AUTO=true: asks all three pools for their own quotes, in BOTH directions, for WBTC sizes from
/// 0.001 WBTC up to CAP_WBTC (default 6 WBTC; Fluid holds about 5.8 WBTC), keeps the most profitable one,
/// prints it and sends it. If nothing makes a profit (or Metric's price feed is stalled), it sends nothing.
/// Other sizes: set WBTC_AMOUNT and BUY_ON_FLUID (true/false). The contract still reverts if the loan isn't repaid.
contract WbtcFluidMetricGo is Script {
    address constant FLUID = 0x3C0441B42195F4aD6aa9a0978E06096ea616CDa7;
    address constant METRIC_WBTC = 0x167d631C7a1Cb86518a146a29B57528E53319145;
    address constant METRIC_CBBTC = 0x4569F53B00f3250BDA1328240e8e713AFbd1f787;
    address constant DEAD = 0x000000000000000000000000000000000000dEaD;
    MetricQuoter mq;

    function run() external {
        address existing = vm.envOr("METRIC_CONTRACT", address(0));
        // Default: 5.80 WBTC (Fluid 6cda7's WBTC balance in your screenshot), buying Fluid's WBTC.
        uint256 wbtc = vm.envOr("WBTC_AMOUNT", uint256(580_000_000));
        bool buyOnFluid = vm.envOr("BUY_ON_FLUID", true);

        if (vm.envOr("AUTO", false)) {
            wbtc = 0;
            mq = new MetricQuoter(); // simulation only, not broadcast
            uint256 cap = vm.envOr("CAP_WBTC", uint256(600_000_000)); // 6 WBTC
            int256 bestLeft;
            bool anyQuote;
            for (uint256 d = 0; d < 2; d++) {
                bool f = d == 0;
                for (uint256 b = 100_000; ; b = b * 11 / 10) {
                    if (b > cap) b = cap;
                    (int256 left, bool ok) = _try(b, f);
                    anyQuote = anyQuote || ok;
                    if (left > bestLeft) (bestLeft, wbtc, buyOnFluid) = (left, b, f);
                    if (b == cap) break;
                }
            }
            if (!anyQuote) {
                console.log("Metric pools gave no quote (price feed stalled). Nothing sent.");
                return;
            }
            if (wbtc == 0) {
                console.log("No size makes a profit right now, either direction. Nothing sent.");
                return;
            }
            console.log(buyOnFluid ? "Direction: Metric WBTC->USDC, Metric USDC->cbBTC, Fluid cbBTC->WBTC" : "Direction: Fluid WBTC->cbBTC, Metric cbBTC->USDC, Metric USDC->WBTC");
            console.log("WBTC to borrow (8 decimals):", wbtc);
            console.log("WBTC profit (8 decimals):   ", uint256(bestLeft));
        }

        vm.startBroadcast();
        WbtcFluidMetricArb arb = existing == address(0) ? new WbtcFluidMetricArb() : WbtcFluidMetricArb(existing);
        arb.go(wbtc, buyOnFluid, 0);
        vm.stopBroadcast();
        console.log("contract", address(arb));
    }

    function _try(uint256 b, bool buyOnFluid) internal returns (int256 left, bool metricOk) {
        uint256 back;
        if (buyOnFluid) {
            uint256 usdc = mq.q(METRIC_WBTC, true, b);
            metricOk = usdc > 0;
            uint256 cb = usdc > 0 ? mq.q(METRIC_CBBTC, false, usdc) : 0;
            back = cb > 0 ? _fluid(false, cb) : 0;
        } else {
            uint256 cb = _fluid(true, b);
            uint256 usdc = cb > 0 ? mq.q(METRIC_CBBTC, true, cb) : 0;
            metricOk = usdc > 0;
            back = usdc > 0 ? mq.q(METRIC_WBTC, false, usdc) : 0;
        }
        if (back > 0) left = int256(back) - int256(b);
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
