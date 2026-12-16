# Wide sweep: every pool for the top tokens, Ethereum + Base

`sweep.py` + `src/scanner/SweepLens.sol` check **every pool** of every pair of the top tokens
in `chains.json`, then rank two-pool round trips (buy on one pool, sell back on another) by the
net result **in the token you start with**.

- **Pools found by factory, per pair:** each Uniswap / SushiSwap / PancakeSwap / BaseSwap V3 fee
  tier, each Aerodrome Slipstream tick spacing, Aerodrome classic volatile and stable, the
  Uniswap / SushiSwap / PancakeSwap / BaseSwap V2 pairs, and (Ethereum) every Curve pool the
  Curve MetaRegistry lists for the pair.
- **Every pool is priced only by its own quote.** V3-style pools run their own swap inside the
  `eth_call`; SweepLens reverts in the swap callback with the exact amounts. V2 pools use their
  own reserves and fee, Aerodrome classic uses `getAmountOut`, and Curve uses `get_dy`. No
  reference price is shared between pools, and no dollar price is used.
- **Costs:** each pool's own swap fee and price impact at the trade size, plus the flash-loan fee
  (`--flash-fee-bps`, default 5 = Aave). Gas is reported separately in ETH, because converting
  it would need an outside price.
- **Read-only:** the lens is injected with an `eth_call` state override. Nothing is deployed and
  nothing is sent. Your RPC must support the state-override parameter (Geth, Reth, Erigon,
  Alchemy, Infura and QuickNode all do).

Not covered yet: Uniswap V4 (singleton pools), Balancer, Fluid, Maverick, and CEX order books.

## Run

```bash
RPC_URL=https://... python3 scanner/sweep/sweep.py --chain ethereum      # one sweep, top 10
RPC_URL=https://... python3 scanner/sweep/sweep.py --chain base --batch 35
RPC_URL=https://... python3 scanner/sweep/sweep.py --chain base --watch --interval 12
```

Watch mode uses the same Telegram / Discord settings as `scanner/base/watch.py`. It alerts only
on routes that clear `MIN_NET_PCT` (default 0.3%) after the flash fee, and it logs every sweep to
`LOG_DIR/sweep-<chain>-<date>.jsonl`. An alert is a lead, not an order. Simulate the exact trade
(see `src/sim/PcsCurveFlashSim.sol` for the pattern) before anything goes live.

Trade sizes are set per token in `chains.json` (about $2,000 each). The sizes come from
Crypto.com tickers on 2026-12-16 and are used for sizing only, never to price a pool.

## Snapshot, 2026-12-16 (in `snapshots/`)

| Chain | Block | Pairs | Pools found | Real quotes |
|---|---|---|---|---|
| Ethereum | 26,645,410 | 120 | 394 | 1,475 |
| Base | 71,321,451 | 105 | 610 | 2,337 |

**Top 10 distinct routes across both chains.** These are net results after pool fees, price
impact and a 5 bp flash fee, before gas:

| # | Chain | Route (start → buy pool → sell pool) | Net |
|---|---|---|---|
| 1 | Ethereum | 1.5 WETH → weETH on Uniswap V3 0.01% → WETH on Curve | −0.000202 WETH (−0.063%) |
| 2 | Base | 2,000 USDC → USDT on Uniswap V3 0.01% → USDC on Slipstream ts1 | −0.287 USDC (−0.064%) |
| 3 | Ethereum | 2,000 USDC → USDT on Uniswap V3 0.01% → USDC on PancakeSwap V3 0.01% | −0.374 USDC (−0.069%) |
| 4 | Ethereum | 2,000 USDC → DAI on Uniswap V3 0.01% → USDC on Curve 3pool | −0.394 USDC (−0.070%) |
| 5 | Base | 2,000 USDC → USDbC on Slipstream ts1 → USDC on Uniswap V3 0.01% | −0.405 USDC (−0.070%) |
| 6 | Ethereum | 2,000 USDC → USDe on Curve → USDC on Uniswap V3 0.01% | −0.421 USDC (−0.071%) |
| 7 | Ethereum | 2,000 USDT → DAI on Curve 3pool → USDT on Uniswap V3 0.01% | −0.475 USDT (−0.074%) |
| 8 | Base | 0.045 cbBTC → WETH on PancakeSwap V3 0.01% → cbBTC on Uniswap V3 0.05% | −0.0000227 cbBTC (−0.101%) |
| 9 | Base | 1.5 WETH → cbETH on Uniswap V3 0.01% → WETH on Slipstream ts1 | −0.000768 WETH (−0.101%) |
| 10 | Base | 2,000 DAI → USDC on Uniswap V3 0.01% → DAI on SushiSwap V3 0.01% | −1.871 DAI (−0.143%) |

Gas on top of that: about 0.000049 ETH per route on Ethereum (350k gas at 0.140 gwei) and about
0.0000021 ETH plus the L1 data fee on Base (at 0.006 gwei).

Even with a zero-fee flash loan (Balancer or Morpho), the best route would be −0.013%. Nothing
comes near the 0.3% minimum. Pool addresses for every route are in the snapshot files:
`python3 sweep.py --chain ethereum --decode snapshots/ethereum-26645410.hex`.

Tests: `python3 scanner/sweep/test_sweep.py` (works offline against a fake RPC).
