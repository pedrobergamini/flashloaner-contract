# Base pool scanner

Read-only. Nothing here signs, sends or deploys anything.

`base_scan.py` makes one `eth_call` on Base (chain 8453). The call carries the creation code of
`src/scanner/BasePoolLens.sol` with no `to` address, so the lens runs as a constructor, reads every
pool and returns the raw state; it is never deployed. One call means every number comes from the
same block.

## What it covers

| DEX | Pools read |
|---|---|
| Uniswap V3 | fee tiers 0.01%, 0.05%, 0.3%, 1% |
| SushiSwap V3 | 0.01%, 0.05%, 0.3%, 1% |
| PancakeSwap V3 | 0.01%, 0.05%, 0.25%, 1% |
| BaseSwap V3 (BaseX) | 0.008%, 0.045%, 0.25%, 1% |
| Aerodrome Slipstream | tick spacings 1, 10, 50, 100, 200, 2000 (fee read from each pool) |
| Aerodrome classic | volatile and stable (fee read from the factory) |
| Uniswap V2, SushiSwap V2, BaseSwap V2 | the one pair each |

Pairs: WETH/USDC, cbBTC/USDC, cbBTC/WETH, AERO/USDC, AERO/WETH, wstETH/WETH, cbETH/WETH.
To change them, edit `tokens()`, `pairs()` or `dexes()` in the lens, rebuild the creation code
(below) and keep the lists at the top of `base_scan.py` in the same order.

Not covered yet: Uniswap V4 (singleton PoolManager), Aerodrome's newer Slipstream factory,
Curve, Balancer.

## What it reports

For each pool: mid price, fee, TVL (both token balances at USD prices) and flags:

- `THIN`: TVL under `--thin-usd` (default $100k). These pools are listed but never used as a route.
- `OFF_MARKET`: price more than `--off-market-pct` (default 2%) from the pair's median pool. Usually dust.
- `NO_LIQUIDITY`, `STABLE_CURVE` (Aerodrome stable pools: the reserve ratio isn't the price, so they're not priced).

For each pair: the widest gap over all pools and over non-thin pools, both net of the two swap
fees; then the best non-thin route at each `--sizes` trade size, net of both swap fees, the flash
loan fee (`--flash-fee-bps`, default 5 = Aave V3), price impact and Base gas.

Gas = `eth_gasPrice` x `--gas-units` (default 350,000, an assumption for one flash-loan tx with two
swaps; measure the real figure on a fork) + the L1 data fee upper bound from the OP-stack
GasPriceOracle for a 600-byte tx.

Price impact uses real reserves for V2 / Aerodrome volatile pools and V3 virtual reserves
(L/sqrtP, L*sqrtP) for concentrated pools. The V3 figure is exact only while the price stays
inside the current tick range; when a trade crosses it the output says the impact is approximate.
Quote anything you plan to trade with the DEX quoter on a fork before acting.

USD values take USDC = $1.

## Run it

```bash
RPC_URL=https://<your Base RPC> python3 scanner/base/base_scan.py
RPC_URL=... python3 scanner/base/base_scan.py --sizes 500,2000,10000 --thin-usd 250000 \
  --save scanner/base/snapshots/base-<block>.json
python3 scanner/base/base_scan.py --replay scanner/base/snapshots/base-71305916.json
python3 -m unittest scanner/base/test_base_scan.py
```

Standard library only. Keep RPC URLs with API keys in `.env` or the shell, never in the repo.

## Rebuilding the creation code

`BasePoolLens.initcode.hex` was built with solc 0.8.26, `viaIR`, optimizer runs 1. Rebuild after
editing the lens (a different compiler build can give different bytes that behave the same):

```bash
forge inspect BasePoolLens bytecode --via-ir --optimizer-runs 1 > scanner/base/BasePoolLens.initcode.hex
```

Snapshots record the SHA-256 of the creation code they were taken with, and `--replay` refuses a
snapshot taken with a different build.

## Live watcher and alerts

`watch.py` runs the same scan on every new block and alerts you when a route between non-thin
pools clears **every** cost (both swap fees, flash loan fee, price impact, gas) by at least
`MIN_NET_PCT` (0.3%) and `MIN_NET_USD` ($1). It is read-only: it never trades, signs or deploys.

What it writes to `LOG_DIR`:

- `scans-YYYY-MM-DD.jsonl`: one line per scanned block with each pair's widest non-thin gap and best net route.
- `opportunities.jsonl`: every block where a route passed, with both pools, prices, TVL, size and net.
- `stats.json`: the hit rate. `python3 scanner/base/watch.py --stats` prints it: blocks scanned and
  skipped, % of blocks with a profitable route, how many separate openings, how long each lasted
  (in blocks), the best net seen per pair, and how often the gap merely beat the swap fees.

Alerts go to Telegram (`TELEGRAM_BOT_TOKEN` + `TELEGRAM_CHAT_ID`) and/or Discord
(`DISCORD_WEBHOOK_URL`): one when a route opens (then quiet for that route for
`ALERT_COOLDOWN_SECONDS`), one at start-up, one after 10 failed scans in a row, and a hit-rate
summary at 00:00 UTC. With no channel set, alerts are printed to the log.

### Set up alerts

- Telegram: message @BotFather, `/newbot`, copy the token. Send your bot any message, then open
  `https://api.telegram.org/bot<token>/getUpdates` and copy `chat.id`.
- Discord: channel settings, Integrations, Webhooks, New Webhook, Copy Webhook URL.
- Check: `python3 scanner/base/watch.py --test-alert`.

### Run it on your server

You need Python 3.9+ (standard library only) or Docker, and a Base RPC URL. Each scanned block
costs 3 RPC requests (`eth_blockNumber`, one heavy `eth_call`, `eth_gasPrice`), about 130k a day at
one scan per block. A free public RPC will rate-limit that, so use a paid endpoint or raise
`BLOCK_STRIDE`.

```bash
cp scanner/base/watch.env.example scanner/base/watch.env   # fill in RPC_URL and an alert channel
chmod 600 scanner/base/watch.env

# quick check: one scan, then exit
set -a; . scanner/base/watch.env; set +a
python3 scanner/base/watch.py --once
```

Docker (restarts on reboot, logs in a named volume):

```bash
docker compose -f deploy/base-watch/docker-compose.yml up -d --build
docker compose -f deploy/base-watch/docker-compose.yml logs -f
docker compose -f deploy/base-watch/docker-compose.yml exec base-watch python3 /app/watch.py --stats
```

systemd (no Docker): follow the steps at the top of `deploy/base-watch/base-watch.service`,
then `journalctl -u base-watch -f`. Stats: `sudo -u basewatch env LOG_DIR=/var/lib/base-watch/logs python3 /opt/flashloaner-contract/scanner/base/watch.py --stats`.

### Reading the results honestly

- An alert means the numbers at that block clear every cost on this model. It is not a fill.
  MEV searchers see the same block and usually close a gap within one or two blocks. The
  episode length in `stats.json` shows how long gaps actually stay open.
- V3 price impact is approximate when the trade crosses a tick; the alert says so. Re-quote on a fork before anything goes live.
- The 350k gas figure is an assumption until measured on a fork. On Base, gas is about $0.003 and rarely decides anything.
