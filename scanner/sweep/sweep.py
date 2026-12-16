#!/usr/bin/env python3
"""Wide, read-only arbitrage sweep over every pool of the top tokens on Ethereum and Base.

For every token pair it finds every pool on the configured DEXes (each Uniswap/Sushi/Pancake/
BaseSwap V3 fee tier, Aerodrome Slipstream tick spacings, Aerodrome classic volatile/stable,
V2 forks, Curve pools from the MetaRegistry), quotes a real trade in every pool, and ranks
two-pool round trips (buy on one pool, sell on another) by the net result in the starting token.

Rules this follows (see CLAUDE.md):
  * Every pool is priced only by its own quote: V3-style pools run their own swap math inside an
    eth_call (SweepLens reverts in the swap callback), V2 pools use their own reserves and fee,
    Aerodrome and Curve use their own getAmountOut / get_dy. No shared reference price.
  * Results are in the tokens actually traded. Gas is shown separately in ETH.
  * Read-only. It sends nothing; SweepLens runs through eth_call with a state override
    (your RPC must support the third eth_call parameter, as Geth, Erigon, Reth, Alchemy,
    Infura and QuickNode do).

Usage:
  RPC_URL=... python3 sweep.py --chain ethereum            # one sweep, print the top routes
  python3 sweep.py --chain base --calldata 0 20            # print the eth_call for pairs 0..19
  python3 sweep.py --chain base --decode result.hex        # decode a saved SweepLens result
  RPC_URL=... python3 sweep.py --chain base --watch         # sweep every N seconds, alert on hits

Watch mode reuses the Telegram/Discord alerter from scanner/base/watch.py (same env vars:
TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID, DISCORD_WEBHOOK_URL). It alerts only when a route's net
result, after the flash fee, is at least MIN_NET_PCT (default 0.3%) of the trade, and logs every
sweep to LOG_DIR/sweep-<chain>-YYYY-MM-DD.jsonl.
"""
from __future__ import annotations

import argparse
import itertools
import json
import os
import sys
import urllib.request
from dataclasses import dataclass
from decimal import Decimal
from pathlib import Path

HERE = Path(__file__).resolve().parent
LENS_ADDR = "0x00000000000000000000000000000000005ee9a1"  # empty address the code is placed at
SELECTOR = "a1dd3e68"  # sweep(bytes,uint256,uint256,uint16,uint256)
ROUTE_BYTES = 4 + 2 + 1 + (1 + 3 + 20) * 2 + 16 * 3


def load_chain(name: str) -> dict:
    cfg = json.loads((HERE / "chains.json").read_text())[name]
    cfg["name"] = name
    return cfg


def all_pairs(cfg: dict) -> list[tuple[int, int]]:
    return list(itertools.combinations(range(len(cfg["tokens"])), 2))


# ------------------------------------------------------------------ ABI encoding (stdlib only)

def _w(v: int) -> str:
    return format(v % (1 << 256), "064x")


def _addr(a: str) -> str:
    return a.lower().replace("0x", "").rjust(64, "0")


def pack_config(cfg: dict) -> bytes:
    """Packed config SweepLens._parse() reads (see SweepLens.sol)."""
    out = bytearray([len(cfg["tokens"])])
    for _, addr, dec, size in cfg["tokens"]:
        out += bytes.fromhex(addr[2:]) + int(Decimal(str(size)) * (10 ** dec)).to_bytes(16, "big")
    out.append(len(cfg["dexes"]))
    for _, kind, factory, params in cfg["dexes"]:
        out += bytes([kind]) + bytes.fromhex(factory[2:]) + bytes([len(params)])
        for prm in params:
            out += (prm % (1 << 24)).to_bytes(3, "big")
    return bytes(out)


def encode_call(cfg: dict, pair_from: int, pair_to: int, flash_bps: int, top_n: int) -> str:
    c = pack_config(cfg)
    padded = c + b"\0" * (-len(c) % 32)
    return ("0x" + SELECTOR + _w(0xA0) + _w(pair_from) + _w(pair_to) + _w(flash_bps) + _w(top_n)
            + _w(len(c)) + padded.hex())


def lens_code() -> str:
    return "0x" + (HERE / "SweepLens.runtime.hex").read_text().strip()


def eth_call_params(cfg: dict, pair_from: int, pair_to: int, flash_bps: int, top_n: int, gas: int) -> list:
    return [
        {"to": LENS_ADDR, "data": encode_call(cfg, pair_from, pair_to, flash_bps, top_n), "gas": hex(gas)},
        "latest",
        {LENS_ADDR: {"code": lens_code()}},
    ]


# ------------------------------------------------------------------ decoding

@dataclass
class Route:
    ppm: int
    pair: tuple[int, int]
    start: str
    other: str
    start_dec: int
    other_dec: int
    buy: str
    buy_pool: str
    sell: str
    sell_pool: str
    amount_in: int
    mid: int
    amount_out: int

    @property
    def net(self) -> Decimal:  # before flash fee
        return Decimal(self.amount_out - self.amount_in) / (10 ** self.start_dec)

    def describe(self) -> str:
        ai = Decimal(self.amount_in) / 10 ** self.start_dec
        md = Decimal(self.mid) / 10 ** self.other_dec
        ao = Decimal(self.amount_out) / 10 ** self.start_dec
        return (f"{ai:.6g} {self.start} -> {self.buy} -> {md:.6g} {self.other} -> {self.sell} -> "
                f"{ao:.6g} {self.start}  | net {self.net:+.6g} {self.start} ({self.ppm / 1e4:+.3f}% after flash fee)")


def dex_label(cfg: dict, idx: int, param: int) -> str:
    name, kind, _, _ = cfg["dexes"][idx]
    if kind == 0:
        return f"{name}"
    if kind == 1:
        return f"{name} {param / 10000:g}%"
    if kind == 2:
        return f"{name} ts{param}"
    if kind == 3:
        return f"{name} {'stable' if param else 'volatile'}"
    return name


def unwrap(result_hex: str) -> str:
    """eth_call returns sweep()'s `bytes` ABI-encoded; return the packed body."""
    b = bytes.fromhex(result_hex.replace("0x", ""))
    off = int.from_bytes(b[0:32], "big")
    n = int.from_bytes(b[off:off + 32], "big")
    return b[off + 32:off + 32 + n].hex()


def decode(cfg: dict, hexstr: str, pairs: list[tuple[int, int]]) -> tuple[dict, list[Route]]:
    b = bytes.fromhex(hexstr.replace("0x", ""))
    head = {
        "block": int.from_bytes(b[0:32], "big"),
        "pools": int.from_bytes(b[32:36], "big"),
        "quotes": int.from_bytes(b[36:40], "big"),
        "routes": int.from_bytes(b[40:44], "big"),
    }
    out, o = [], 44
    toks = cfg["tokens"]
    for _ in range(head["routes"]):
        r = b[o:o + ROUTE_BYTES]
        o += ROUTE_BYTES
        ppm = int.from_bytes(r[0:4], "big", signed=True)
        pair_i = int.from_bytes(r[4:6], "big")
        start_b = r[6] == 1
        bd, bp = r[7], int.from_bytes(r[8:11], "big", signed=True)
        bpool = "0x" + r[11:31].hex()
        sd, sp = r[31], int.from_bytes(r[32:35], "big", signed=True)
        spool = "0x" + r[35:55].hex()
        ai, mid, ao = (int.from_bytes(r[55 + 16 * k:71 + 16 * k], "big") for k in range(3))
        a, bb = pairs[pair_i]
        s, t = (bb, a) if start_b else (a, bb)
        out.append(Route(ppm, (a, bb), toks[s][0], toks[t][0], toks[s][2], toks[t][2],
                         dex_label(cfg, bd, bp), bpool, dex_label(cfg, sd, sp), spool, ai, mid, ao))
    return head, out


# ------------------------------------------------------------------ live mode

def rpc(url: str, method: str, params: list):
    req = urllib.request.Request(url, json.dumps({"jsonrpc": "2.0", "id": 1, "method": method,
                                                  "params": params}).encode(),
                                 {"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=120) as r:
        res = json.loads(r.read())
    if "error" in res:
        raise RuntimeError(res["error"])
    return res["result"]


def sweep(cfg: dict, url: str, batch: int, flash_bps: int, top_n: int, gas: int):
    pairs = all_pairs(cfg)
    block = rpc(url, "eth_blockNumber", [])
    routes, pools, quotes = [], 0, 0
    for i in range(0, len(pairs), batch):
        params = eth_call_params(cfg, i, min(i + batch, len(pairs)), flash_bps, top_n, gas)
        params[1] = block  # pin every batch to the same block
        head, rs = decode(cfg, unwrap(rpc(url, "eth_call", params)), pairs)
        pools += head["pools"]
        quotes += head["quotes"]
        routes += rs
    routes.sort(key=lambda r: r.ppm, reverse=True)
    gas_price = int(rpc(url, "eth_gasPrice", []), 16)
    return int(block, 16), pools, quotes, routes, gas_price


def watch(cfg: dict, args) -> int:
    import time
    from datetime import datetime, timezone
    sys.path.insert(0, str(HERE.parent / "base"))
    from watch import Alerter  # noqa: E402  (same alert channels as the Base watcher)

    alerter = Alerter(dry=args.dry_alerts)
    log_dir = Path(os.environ.get("LOG_DIR", "watch-logs"))
    log_dir.mkdir(parents=True, exist_ok=True)
    min_ppm = int(args.min_net_pct * 1e4)
    sweeps = hits = 0
    while True:
        try:
            block, pools, quotes, routes, gp = sweep(cfg, args.rpc_url, args.batch, args.flash_fee_bps,
                                                     args.top, args.gas)
        except Exception as e:  # keep running through RPC hiccups
            print(f"sweep failed: {e}", file=sys.stderr)
            time.sleep(args.interval)
            continue
        sweeps += 1
        good = [r for r in routes if r.ppm >= min_ppm]
        hits += bool(good)
        day = datetime.now(timezone.utc).strftime("%Y-%m-%d")
        with open(log_dir / f"sweep-{cfg['name']}-{day}.jsonl", "a") as f:
            f.write(json.dumps({"block": block, "pools": pools, "quotes": quotes, "gas_price": gp,
                                "best": [{"pct": r.ppm / 1e4, "route": r.describe(), "buy_pool": r.buy_pool,
                                          "sell_pool": r.sell_pool} for r in routes[:args.top]]}) + "\n")
        for r in good:
            alerter.send(f"[{cfg['name']} block {block}] {r.ppm / 1e4:+.3f}% after flash fee\n{r.describe()}\n"
                         f"buy {r.buy_pool}\nsell {r.sell_pool}\nSimulate before acting. Nothing was executed.")
        best = routes[0] if routes else None
        print(f"block {block}: {pools} pools, {quotes} quotes, best "
              f"{(best.ppm / 1e4 if best else float('nan')):+.3f}%, hit rate {hits}/{sweeps}", flush=True)
        time.sleep(args.interval)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--chain", default="ethereum", choices=["ethereum", "base"])
    ap.add_argument("--rpc-url", default=os.environ.get("RPC_URL"))
    ap.add_argument("--batch", type=int, default=int(os.environ.get("SWEEP_BATCH", "20")))
    ap.add_argument("--flash-fee-bps", type=int, default=int(os.environ.get("FLASH_FEE_BPS", "5")))
    ap.add_argument("--top", type=int, default=10)
    ap.add_argument("--gas", type=int, default=int(os.environ.get("SWEEP_GAS", "400000000")))
    ap.add_argument("--calldata", nargs=2, type=int, metavar=("FROM", "TO"),
                    help="print eth_call params for pairs FROM..TO-1 and exit")
    ap.add_argument("--decode", metavar="HEXFILE", help="decode a saved SweepLens result")
    ap.add_argument("--watch", action="store_true", help="sweep in a loop and alert on routes above MIN_NET_PCT")
    ap.add_argument("--interval", type=float, default=float(os.environ.get("SWEEP_INTERVAL", "12")))
    ap.add_argument("--min-net-pct", type=float, default=float(os.environ.get("MIN_NET_PCT", "0.3")))
    ap.add_argument("--dry-alerts", action="store_true", help="print alerts instead of sending them")
    args = ap.parse_args()
    cfg = load_chain(args.chain)
    pairs = all_pairs(cfg)

    if args.calldata:
        print(json.dumps(eth_call_params(cfg, *args.calldata, args.flash_fee_bps, args.top, args.gas)))
        return 0
    if args.decode:
        head, routes = decode(cfg, Path(args.decode).read_text(), pairs)
        print(json.dumps(head))
        for r in routes:
            print(f"{r.ppm / 1e4:+8.3f}%  {r.describe()}  buy {r.buy_pool} sell {r.sell_pool}")
        return 0
    if not args.rpc_url:
        ap.error("set RPC_URL or --rpc-url")
    if args.watch:
        return watch(cfg, args)
    block, pools, quotes, routes, gp = sweep(cfg, args.rpc_url, args.batch, args.flash_fee_bps, args.top, args.gas)
    gas_eth = Decimal(cfg["gas_units"] * gp) / Decimal(10 ** 18)
    print(f"{cfg['name']} block {block}: {len(pairs)} pairs, {pools} pools found, {quotes} quotes; "
          f"gas per route ~{gas_eth:.6f} ETH ({cfg['gas_units']} gas at {gp / 1e9:.3f} gwei)")
    for i, r in enumerate(routes[:args.top], 1):
        print(f"{i:2d}. {r.ppm / 1e4:+8.3f}%  {r.describe()}\n      buy {r.buy_pool}  sell {r.sell_pool}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
