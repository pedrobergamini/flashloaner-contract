# Flash-loan simulations (read-only)

`PcsCurveFlashSim.sol` runs the user's exact route: flash-borrow from PancakeSwap V2 WBTC/WETH
(0x4ab6…b0e8), swap on Curve tricrypto2 (0xd51a…aae46), then repay PancakeSwap. It runs through
`eth_call` with the runtime code injected by a state override, so nothing is deployed and nothing
is sent. If the route can't repay the loan, the call reverts with `Shortfall(borrowed, curveOut, owed)`.

Result at Ethereum block 26,645,384 (2026-12-16): it reverts at every size, in both directions.

| Borrow | Curve paid | Owed to PancakeSwap | Short |
|---|---|---|---|
| 0.01 WBTC | 0.32400 WETH | 0.32592 WETH | −0.59% |
| 0.1 WBTC | 3.23821 WETH | 3.35119 WETH | −3.37% |
| 0.3 WETH | 0.00925289 WBTC | 0.00930544 WBTC | −0.56% |
| 3.2 WETH | 0.09867697 WBTC | 0.10204307 WBTC | −3.30% |
