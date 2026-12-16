#!/usr/bin/env python3
"""Read-only Base pool scanner: every pool of each pair across the major Base DEXes.

One `eth_call` runs the deploy-less lens in `src/scanner/BasePoolLens.sol` (its creation code is
`scanner/base/BasePoolLens.initcode.hex`). The lens reads, at one block:
  * Uniswap V3, SushiSwap V3, PancakeSwap V3 and BaseSwap V3: every fee tier,
  * Aerodrome Slipstream: every tick spacing,
  * Aerodrome classic: volatile and stable,
  * Uniswap V2, SushiSwap V2, BaseSwap V2,
for WETH/USDC, cbBTC/USDC, cbBTC/WETH, AERO/USDC, AERO/WETH, wstETH/WETH and cbETH/WETH.

This script decodes that, prints each pool's mid price, fee and TVL (token balances x USD
price), flags THIN pools, and works out the widest gap net of both swap fees, the flash loan
fee, Base gas (L2 execution + L1 data fee) and price impact at several trade sizes.
Nothing is signed or sent.

Live:    RPC_URL=https://<base rpc> python3 scanner/base/base_scan.py
Replay:  python3 scanner/base/base_scan.py --replay scanner/base/snapshots/<file>.json
Save:    add --save scanner/base/snapshots/<file>.json to a live run.

Only the Python standard library is needed.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import sys
import urllib.request
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
INITCODE_FILE = HERE / "BasePoolLens.initcode.hex"

# Must match BasePoolLens.tokens() / pairs() / dexes() order.
TOKENS = ["WETH", "USDC", "cbBTC", "AERO", "cbETH", "wstETH", "DAI"]
PAIRS = [("WETH", "USDC"), ("cbBTC", "USDC"), ("cbBTC", "WETH"), ("AERO", "USDC"),
         ("AERO", "WETH"), ("wstETH", "WETH"), ("cbETH", "WETH")]
DEXES = [  # (name, kind)
    ("UniswapV3", "v3"), ("SushiV3", "v3"), ("PancakeV3", "v3"), ("BaseSwapV3", "v3"),
    ("AeroSlipstream", "cl"), ("Aerodrome", "solid"),
    ("UniswapV2", "v2"), ("SushiV2", "v2"), ("BaseSwapV2", "v2"),
]
TOKEN_ADDR = {
    "WETH": "0x4200000000000000000000000000000000000006",
    "USDC": "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913",
    "cbBTC": "0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf",
    "AERO": "0x940181a94A35A4569E4529A3CDfB74e38FD98631",
    "cbETH": "0x2Ae3F1Ec7F1F5012CFEab0185bfc7aa3cf0DEc22",
    "wstETH": "0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452",
    "DAI": "0x50c5725949A6F0c72E6C4a641F24049A917DB0Cb",
}
Q96 = 2**96
HEADER_BYTES = 55
POOL_BYTES = 130
L1_TX_BYTES = 600  # must match BasePoolLens.L1_TX_BYTES


# ---------------------------------------------------------------- decoding
@dataclass
class Pool:
    pair: tuple[str, str]
    dex: str
    kind: str
    param: int
    address: str
    fee_pips: int
    sqrt_price_x96: int
    tick: int
    liquidity: int
    tick_spacing: int
    reserve0: int
    reserve1: int
    bal_base: int
    bal_quote: int
    base_is_0: bool = True
    price: float = 0.0  # quote per 1 base, human units
    tvl_usd: float = 0.0
    flags: list[str] = field(default_factory=list)

    @property
    def label(self) -> str:
        if self.kind == "solid":
            return f"{self.dex} {'stable' if self.param else 'volatile'}"
        if self.kind == "cl":
            return f"{self.dex} ts{self.param}"
        if self.kind == "v3":
            return f"{self.dex} {self.param / 1e4:g}%"
        return self.dex

    @property
    def modelled(self) -> bool:
        """Price impact is modelled for constant-product and in-tick concentrated pools."""
        return self.price > 0 and not (self.kind == "solid" and self.param)


def _int(b: bytes, signed: bool = False) -> int:
    return int.from_bytes(b, "big", signed=signed)


def decode(raw: bytes):
    if (len(raw) - HEADER_BYTES) % POOL_BYTES:
        raise ValueError(f"lens output has unexpected length {len(raw)}")
    header = {
        "block": _int(raw[0:8]),
        "timestamp": _int(raw[8:16]),
        "l1_fee_upper_bound_wei": _int(raw[32:48]),
        "decimals": dict(zip(TOKENS, raw[48:55])),
    }
    pools = []
    for off in range(HEADER_BYTES, len(raw), POOL_BYTES):
        r = raw[off:off + POOL_BYTES]
        dex, kind = DEXES[r[1]]
        p = Pool(
            pair=PAIRS[r[0]], dex=dex, kind=kind, param=_int(r[2:5], signed=True),
            address="0x" + r[5:25].hex(), fee_pips=_int(r[25:28]), sqrt_price_x96=_int(r[28:48]),
            tick=_int(r[48:51], signed=True), liquidity=_int(r[51:67]), tick_spacing=_int(r[67:70]),
            reserve0=_int(r[70:84]), reserve1=_int(r[84:98]), bal_base=_int(r[98:114]),
            bal_quote=_int(r[114:130]),
        )
        base, quote = p.pair
        p.base_is_0 = TOKEN_ADDR[base].lower() < TOKEN_ADDR[quote].lower()
        pools.append(p)
    return header, pools


def price_pools(pools, dec):
    for p in pools:
        base, quote = p.pair
        if p.kind in ("v3", "cl"):
            if p.liquidity == 0 or p.sqrt_price_x96 == 0:
                p.flags.append("NO_LIQUIDITY")
                continue
            p01 = (p.sqrt_price_x96 / Q96) ** 2  # token1 per token0, raw units
            raw = p01 if p.base_is_0 else 1 / p01
        else:
            rb, rq = (p.reserve0, p.reserve1) if p.base_is_0 else (p.reserve1, p.reserve0)
            if rb == 0 or rq == 0:
                p.flags.append("NO_LIQUIDITY")
                continue
            if p.kind == "solid" and p.param:
                p.flags.append("STABLE_CURVE")  # x3y+y3x: reserve ratio is not the price
                continue
            raw = rq / rb
        p.price = raw * 10 ** dec[base] / 10 ** dec[quote]


def usd_prices(pools, dec):
    """USD per token. USDC is taken as $1; every other token is priced from its deepest pool."""
    usd = {"USDC": 1.0}
    for _ in range(3):
        for pair in PAIRS:
            base, quote = pair
            live = [p for p in pools if p.pair == pair and p.price > 0]
            if not live:
                continue
            deep = max(live, key=lambda p: p.bal_quote / 10 ** dec[quote])
            if quote in usd and base not in usd:
                usd[base] = deep.price * usd[quote]
            elif base in usd and quote not in usd:
                usd[quote] = usd[base] / deep.price
    return usd


def set_tvl(pools, dec, usd, thin_usd, max_dev_pct):
    for pair in PAIRS:
        base, quote = pair
        group = [p for p in pools if p.pair == pair]
        prices = sorted(p.price for p in group if p.price > 0)
        median = prices[len(prices) // 2] if prices else 0
        for p in group:
            p.tvl_usd = (p.bal_base / 10 ** dec[base] * usd.get(base, 0)
                         + p.bal_quote / 10 ** dec[quote] * usd.get(quote, 0))
            if p.tvl_usd < thin_usd:
                p.flags.append("THIN")
            if median and p.price and abs(p.price / median - 1) * 100 > max_dev_pct:
                p.flags.append("OFF_MARKET")


# ---------------------------------------------------------------- trade simulation
def virtual_reserves(p: Pool):
    """Raw (base, quote) reserves reproducing the pool's curve at the current price.

    V2 / Aerodrome volatile: the real reserves (exact).
    V3 / Slipstream: L/sqrtP and L*sqrtP. Exact while the price stays inside the current
    tick-spacing range; past it the in-range liquidity may change, so the result is flagged.
    """
    if p.kind in ("v3", "cl"):
        s = p.sqrt_price_x96 / Q96
        x0, x1 = p.liquidity / s, p.liquidity * s
        return (x0, x1) if p.base_is_0 else (x1, x0)
    return (p.reserve0, p.reserve1) if p.base_is_0 else (p.reserve1, p.reserve0)


def in_tick_range(p: Pool, rb: float, rq: float) -> bool:
    if p.kind not in ("v3", "cl") or not p.tick_spacing:
        return True
    p01 = rq / rb if p.base_is_0 else rb / rq
    lower = math.floor(p.tick / p.tick_spacing) * p.tick_spacing
    t = math.log(p01) / math.log(1.0001)
    return lower <= t <= lower + p.tick_spacing


def swap(p: Pool, amount_in: float, base_in: bool):
    rb, rq = virtual_reserves(p)
    a = amount_in * (1 - p.fee_pips / 1e6)
    if base_in:
        out = rq * a / (rb + a)
        return out, in_tick_range(p, rb + a, rq - out)
    out = rb * a / (rq + a)
    return out, in_tick_range(p, rb - out, rq + a)


def simulate(buy: Pool, sell: Pool, size_raw: float, gas_raw: float, flash_fee: float):
    """Flash-borrow `size` of the quote token, buy base on `buy`, sell it on `sell`, repay."""
    base_out, ok1 = swap(buy, size_raw, base_in=False)
    back, ok2 = swap(sell, base_out, base_in=True)
    return back - size_raw * (1 + flash_fee) - gas_raw, ok1 and ok2


# ---------------------------------------------------------------- I/O
def rpc(url: str, method: str, params: list):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    req = urllib.request.Request(url, body, {"content-type": "application/json"})
    with urllib.request.urlopen(req, timeout=60) as resp:
        out = json.loads(resp.read())
    if "error" in out:
        raise RuntimeError(f"{method}: {out['error']}")
    return out["result"]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--rpc-url", default=os.environ.get("RPC_URL"))
    ap.add_argument("--replay", help="snapshot JSON to decode instead of calling an RPC")
    ap.add_argument("--save", help="write the raw call + result to this snapshot JSON")
    ap.add_argument("--block", default="latest", help="block number or tag (live mode)")
    ap.add_argument("--sizes", default="1000,5000,25000", help="trade sizes in USD")
    ap.add_argument("--thin-usd", type=float, default=100_000, help="TVL under this is THIN")
    ap.add_argument("--off-market-pct", type=float, default=2.0,
                    help="price this far from the pair's median pool is OFF_MARKET")
    ap.add_argument("--gas-units", type=int, default=350_000,
                    help="assumed L2 gas for one flash-loan arb tx with two swaps")
    ap.add_argument("--flash-fee-bps", type=float, default=5.0,
                    help="flash loan fee, bps (Aave V3 = 5; Morpho / Balancer = 0)")
    ap.add_argument("--min-net-pct", type=float, default=0.3, help="CLAUDE.md minimum net profit")
    args = ap.parse_args()

    initcode = "0x" + INITCODE_FILE.read_text().strip().removeprefix("0x")
    code_hash = hashlib.sha256(bytes.fromhex(initcode[2:])).hexdigest()

    if args.replay:
        snap = json.loads(Path(args.replay).read_text())
        if snap["lens_initcode_sha256"] != code_hash:
            sys.exit("Snapshot was taken with a different lens build; rebuild or re-run live.")
        result, gas_price = snap["eth_call_result"], int(snap["eth_gasPrice"], 16)
        gas_block = snap.get("eth_gasPrice_block")
    else:
        if not args.rpc_url:
            sys.exit("Set RPC_URL (or --rpc-url) to a Base RPC, or use --replay <snapshot.json>.")
        block = args.block if args.block in ("latest", "pending", "safe", "finalized") else hex(int(args.block))
        result = rpc(args.rpc_url, "eth_call", [{"data": initcode}, block])
        gas_price = int(rpc(args.rpc_url, "eth_gasPrice", []), 16)
        gas_block = rpc(args.rpc_url, "eth_blockNumber", [])

    header, pools = decode(bytes.fromhex(result[2:]))
    if args.save:
        Path(args.save).write_text(json.dumps({
            "chain": "base", "chainId": 8453, "block": header["block"],
            "timestamp": header["timestamp"],
            "lens_initcode_sha256": code_hash,
            "eth_call": {"params": [{"data": "<scanner/base/BasePoolLens.initcode.hex>"}, args.block]},
            "eth_call_result": result,
            "eth_gasPrice": hex(gas_price), "eth_gasPrice_block": gas_block,
        }, indent=1) + "\n")

    dec = header["decimals"]
    price_pools(pools, dec)
    usd = usd_prices(pools, dec)
    set_tvl(pools, dec, usd, args.thin_usd, args.off_market_pct)

    eth_usd = usd.get("WETH", 0.0)
    gas_wei = gas_price * args.gas_units + header["l1_fee_upper_bound_wei"]
    gas_usd = gas_wei / 1e18 * eth_usd
    flash_fee = args.flash_fee_bps / 1e4
    sizes = [float(s) for s in args.sizes.split(",")]

    when = datetime.fromtimestamp(header["timestamp"], timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")
    print(f"# Base pool scan, block {header['block']:,} ({when})")
    print(f"- {len(pools)} pools found across {len(DEXES)} DEX deployments for {len(PAIRS)} pairs.")
    print(f"- USD values take USDC = $1. WETH = ${eth_usd:,.2f} from the deepest WETH/USDC pool.")
    gp_note = f" (read at block {int(gas_block, 16):,})" if isinstance(gas_block, str) else ""
    print(f"- Gas per arb tx: eth_gasPrice {gas_price / 1e9:g} gwei{gp_note} x {args.gas_units:,} gas "
          f"(assumed) + L1 data fee upper bound {header['l1_fee_upper_bound_wei'] / 1e9:g} gwei-ETH "
          f"for {L1_TX_BYTES} bytes (GasPriceOracle 0x4200..000F) = ${gas_usd:.4f}")
    print(f"- Flash loan fee {args.flash_fee_bps:g} bps. THIN = TVL under ${args.thin_usd:,.0f}. "
          f"OFF_MARKET = over {args.off_market_pct:g}% from the pair's median pool.\n")

    rows = []
    for pair in PAIRS:
        base, quote = pair
        group = sorted((p for p in pools if p.pair == pair), key=lambda p: -p.tvl_usd)
        print(f"## {base}/{quote}: {len(group)} pools, price = {quote} per 1 {base}\n")
        print("| pool | address | fee | price | TVL (USD) | flags |")
        print("|---|---|---:|---:|---:|---|")
        for p in group:
            price = f"{p.price:,.6g}" if p.price else "-"
            print(f"| {p.label} | `{p.address}` | {p.fee_pips / 1e4:g}% | {price} | "
                  f"{p.tvl_usd:,.0f} | {' '.join(p.flags)} |")
        print()

        live = [p for p in group if p.modelled and "OFF_MARKET" not in p.flags]
        if len(live) < 2:
            print("Fewer than two pools with a usable price; no gap.\n")
            continue
        lo, hi = min(live, key=lambda p: p.price), max(live, key=lambda p: p.price)
        gross = (hi.price / lo.price - 1) * 100
        fees = (lo.fee_pips + hi.fee_pips) / 1e4
        print(f"- Widest gap, any size of pool: buy on {lo.label}, sell on {hi.label}: gross "
              f"{gross:.4f}%, both fees {fees:.4f}%, net of fees {gross - fees:+.4f}% "
              "(before gas, flash fee and price impact).")

        tradable = [p for p in live if "THIN" not in p.flags]
        ng = nf = None
        if len(tradable) >= 2:
            tlo = min(tradable, key=lambda p: p.price)
            thi = max(tradable, key=lambda p: p.price)
            ng = (thi.price / tlo.price - 1) * 100
            nf = ng - (tlo.fee_pips + thi.fee_pips) / 1e4
            print(f"- Widest gap between non-thin pools: buy on {tlo.label}, sell on {thi.label}: "
                  f"gross {ng:.4f}%, net of both fees {nf:+.4f}%.")
        best = None
        if quote in usd:
            unit = 10 ** dec[quote] / usd[quote]
            for buy in tradable:
                for sell in tradable:
                    if buy is sell or buy.price >= sell.price:
                        continue
                    for size in sizes:
                        net_raw, ok = simulate(buy, sell, size * unit, gas_usd * unit, flash_fee)
                        net = net_raw / unit
                        if best is None or net > best[0]:
                            best = (net, size, buy, sell, ok)
        if best is None:
            print("- No route between two non-thin pools.\n")
            rows.append((f"{base}/{quote}", gross, gross - fees, ng, nf, None, None, None, ""))
            continue
        net, size, buy, sell, ok = best
        pct = net / size * 100
        verdict = "passes" if pct >= args.min_net_pct else "fails"
        print(f"- Best non-thin route: buy on {buy.label}, sell on {sell.label}, ${size:,.0f}: net "
              f"${net:,.2f} ({pct:+.4f}%) after both fees, flash fee, price impact and gas. "
              f"It {verdict} the {args.min_net_pct}% minimum."
              + ("" if ok else " Impact is approximate: the trade crosses a tick boundary."))
        print()
        rows.append((f"{base}/{quote}", gross, gross - fees, ng, nf, net, size, pct,
                     f"{buy.label} -> {sell.label}"))

    print("## Summary\n")
    print("All pools includes THIN and dust pools, which cannot absorb a real trade.\n")
    print("| pair | widest gap, all pools (net of fees) | widest gap, non-thin pools (net of fees) "
          "| best non-thin route | size | net after all costs |")
    print("|---|---:|---:|---|---:|---:|")
    for pair, g, nf_all, ng, nf, net, size, pct, route in rows:
        thin_cell = "only one non-thin pool" if ng is None else f"{ng:.4f}% ({nf:+.4f}%)"
        tail = "none | - | -" if net is None else f"{route} | ${size:,.0f} | ${net:,.2f} ({pct:+.4f}%)"
        print(f"| {pair} | {g:.4f}% ({nf_all:+.4f}%) | {thin_cell} | {tail} |")

if __name__ == "__main__":
    main()
