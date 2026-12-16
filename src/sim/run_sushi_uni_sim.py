#!/usr/bin/env python3
"""Run SushiUniFlashSim read-only through eth_call + state override. Nothing is deployed or sent.

Usage:
    RPC_URL=https://your-ethereum-rpc python3 src/sim/run_sushi_uni_sim.py
    python3 src/sim/run_sushi_uni_sim.py --print   # print the eth_call params only (no RPC needed)

Needs only the Python standard library. RPC_URL stays in your shell or .env, never in the repo.
"""
import json
import os
import sys
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
CODE = "0x" + (HERE / "SushiUniFlashSim.runtime.hex").read_text().strip()
SIM = "0x00000000000000000000000000000000005eed51"  # empty address; code injected by state override

POOLS = {
    "SushiV3-0.3%": "0x7486ff76f69872d27b22dada4078bd55b36a5324",
    "UniV3-0.05%": "0x4585fe77225b41b697c938b018e2ac67ac5a20c0",
    "UniV3-0.3%": "0xcbcdf9626bc03e24f779434178a73a0b4bad62ed",
}
ROUTES = [  # (sell WBTC on, buy WBTC back on)
    ("UniV3-0.05%", "SushiV3-0.3%"),
    ("UniV3-0.3%", "SushiV3-0.3%"),
    ("SushiV3-0.3%", "UniV3-0.05%"),
]
SIZES = [10**6, 10**7, 10**8]  # 0.01, 0.1, 1 WBTC (8 decimals)

RUN_SEL = "0x8892170a"  # run(address,address,uint256)
SHORTFALL_SEL = "0xfe8048a4"  # Shortfall(uint256,uint256,uint256)


def word(x):
    return hex(x)[2:].rjust(64, "0") if isinstance(x, int) else x.lower()[2:].rjust(64, "0")


def params(sell, buy, amount, block="latest"):
    data = RUN_SEL + word(POOLS[sell]) + word(POOLS[buy]) + word(amount)
    return [{"to": SIM, "data": data, "gas": hex(30_000_000)}, block, {SIM: {"code": CODE}}]


def decode(resp):
    if "result" in resp:
        r = resp["result"][2:]
        b, w, back, profit = (int(r[i:i + 64], 16) for i in range(0, 256, 64))
        return "PROFIT", b, w, back
    err = resp.get("error", {})
    data = err.get("data") or ""
    if isinstance(data, str) and data.startswith(SHORTFALL_SEL):
        r = data[10:]
        b, w, back = (int(r[i:i + 64], 16) for i in range(0, 192, 64))
        return "REVERTS (can't repay)", b, w, back
    return "REVERTS: " + json.dumps(err), None, None, None


def call(rpc, p):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "eth_call", "params": p}).encode()
    req = urllib.request.Request(rpc, body, {"Content-Type": "application/json"})
    return json.load(urllib.request.urlopen(req, timeout=30))


def main():
    rpc = os.environ.get("RPC_URL")
    if "--print" in sys.argv or not rpc:
        for s, b in ROUTES:
            for a in SIZES:
                print(s, "->", b, a, json.dumps(params(s, b, a)))
        return
    for s, b in ROUTES:
        for a in SIZES:
            status, bor, weth, back = decode(call(rpc, params(s, b, a)))
            if bor is None:
                print(f"{a/1e8:g} WBTC  sell {s}, buy {b}: {status}")
                continue
            print(f"{a/1e8:g} WBTC  sell {s} -> {weth/1e18:.6f} WETH, buy {b} -> {back/1e8:.8f} WBTC, "
                  f"net {(back-bor)/1e8:+.8f} WBTC ({(back/bor-1)*100:+.3f}%)  {status}")


if __name__ == "__main__":
    main()
