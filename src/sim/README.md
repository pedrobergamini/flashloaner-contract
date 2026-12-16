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

## SushiSwap V3 vs Uniswap V3 WBTC/WETH (`SushiUniFlashSim.sol`)

DexPaprika listed SushiSwap V3 WBTC/WETH (0x7486…5324) at $42,817 and Uniswap V3 at $43,909, which looks
like a ~$1,000 gap. This simulation trades it for real: flash-borrow WBTC from Morpho Blue (0 fee), sell it
on Uniswap V3 (the "expensive" pool), buy WBTC back on SushiSwap V3 (the "cheap" pool), repay Morpho.
The swaps run against the live pools, so fees and price impact are included. Reverts with
`Shortfall(borrowed, wethFromSell, wbtcFromBuy)` when the loan can't be repaid.

Rerun: `RPC_URL=<your Ethereum RPC> python3 src/sim/run_sushi_uni_sim.py` (read-only eth_call, nothing sent).
Rebuild `SushiUniFlashSim.runtime.hex` with solc 0.8.26, optimizer 200 runs, evm cancun, if you edit the .sol.

Result at Ethereum block 26,645,491 (2026-12-16): reverts at every size. Gas not included (it would only add to the loss).

| Borrow | Sold on | WETH received | WBTC bought back on Sushi V3 | Net |
|---|---|---|---|---|
| 0.01 WBTC | Uni V3 0.05% (0x4585…20c0) | 0.324200 | 0.00996789 | −0.00003211 WBTC (−0.32%) |
| 0.1 WBTC | Uni V3 0.05% | 3.241800 | 0.09963431 | −0.00036569 WBTC (−0.37%) |
| 1 WBTC | Uni V3 0.05% | 32.397894 | 0.99190553 | −0.00809447 WBTC (−0.81%) |
| 0.01 WBTC | Uni V3 0.3% (0xcbcd…62ed) | 0.323280 | 0.00993960 | −0.00006040 WBTC (−0.60%) |
| 0.1 WBTC | Uni V3 0.3% | 3.232420 | 0.09934615 | −0.00065385 WBTC (−0.65%) |
| 1 WBTC | Uni V3 0.3% | 32.286124 | 0.98849808 | −0.01150192 WBTC (−1.15%) |

Why: DexPaprika's $42,817 is the price of Sushi's last trade, not its current price. On-chain at block
26,645,467, 1 WETH bought 0.03074336 WBTC on Sushi V3 and 0.03074595 WBTC on Uniswap V3 0.3%: the same price.

## BTC loop through Fluid LBTC/cbBTC and Uniswap V3 tBTC/WBTC (`BtcLoopFlashSim.sol`)

The user picked two pools: Fluid LBTC/cbBTC `0xc8f989e9b7ece1b4d092ae4db7faf1294146bda4` and Uniswap V3 tBTC/WBTC
`0x73a38006d23517a1d383c88929b2014f8835b38b`. Closing the loop takes two more pools: Uniswap V3 WBTC/LBTC 0.01%
`0x0b599ebf4e05af48b56d38e2dde520570c366460` and Curve-ng tBTC/cbBTC `0xae6ee608b297305abf3eb609b81febbb8f6a0bb3`.
Each run takes a Morpho WBTC flash loan with a 0% fee. It runs read-only via `eth_call` with a state override, on Ethereum
at block 26,645,593 (Dec 16 2026).

| Route | Borrow | WBTC back | Net WBTC | Result |
|---|---|---|---|---|
| WBTC>LBTC>cbBTC>tBTC>WBTC | 0.01 | 0.00999614 | -0.00000386 | revert |
| same | 0.1 | 0.09993620 | -0.00006380 | revert |
| same | 1 | 0.19192561 | -0.80807439 | revert (tBTC/WBTC pool out of WBTC) |
| WBTC>tBTC>cbBTC>LBTC>WBTC | 0.01 | 0.00999526 | -0.00000474 | revert |

Gas is not included. It only makes every result worse. Run it with `RPC_URL=... python3 src/sim/run_btc_loop_sim.py`.

## Carbon DeFi WBTC/USDC check (Dec 16 2026, block 26,646,053)

`src/sim/CarbonWbtcUsdcLens.sol` (deploy-less `eth_call`) reads every WBTC/USDC strategy on CarbonController
`0xC537e898CD774e2dCBa3B14Ea6f34C93d5eA45e1` and asks Carbon how much USDC it pays for WBTC.

- 46 strategies. Total USDC held on the buy-WBTC side: about $7.50 (largest single order $5, priced far below market).
- `calculateTradeTargetAmount`: 0.001 WBTC (about $44) returns about $0.001 USDC.
- The $45.92K shown on DEX-screener sites is Carbon's ask (the price it sells WBTC at), not a bid.

Result: the loop "flash-borrow USDC/USDT → buy WBTC on Uniswap V3 0x5653…a83b2 → sell WBTC to Carbon → repay"
cannot fill at $1K, $10K, $50K, $100K or $150K. It is not profitable, so no executor contract was written for it.
