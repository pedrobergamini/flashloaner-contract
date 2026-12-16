#!/usr/bin/env python3
"""Run BtcLoopFlashSim read-only (eth_call + state override). Nothing is deployed or sent.

    RPC_URL=https://your-ethereum-rpc python3 src/sim/run_btc_loop_sim.py
    python3 src/sim/run_btc_loop_sim.py --print     # eth_call params only
"""
import json, os, sys, urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
CODE = "0x" + (HERE / "BtcLoopFlashSim.runtime.hex").read_text().strip()
SIM = "0x00000000000000000000000000000000000b10c0"

WBTC = "0x2260fac5e5542a773aa44fbcfedf7c193bc2c599"
LBTC = "0x8236a87084f8b84306f72007f36f2618a5634494"
CBBTC = "0xcbb7c0000ab88b473b1f5afd9ef808440eed33bf"
TBTC = "0x18084fba666a33d37592fa2633fd49a74dd93a88"

UNI_WBTC_LBTC = "0x0b599ebf4e05af48b56d38e2dde520570c366460"  # Uniswap V3 0.01%
FLUID_LBTC_CBBTC = "0xc8f989e9b7ece1b4d092ae4db7faf1294146bda4"  # Fluid (user screenshot)
CURVE_TBTC_CBBTC = "0xae6ee608b297305abf3eb609b81febbb8f6a0bb3"  # Curve stableswap-ng, coins [tBTC, cbBTC]
UNI_TBTC_WBTC = "0x73a38006d23517a1d383c88929b2014f8835b38b"  # Uniswap V3 (user screenshot)

# (kind, pool, tokenIn, tokenOut, zeroForOne, i, j)
ROUTES = {
    "WBTC>LBTC>cbBTC>tBTC>WBTC": [
        (0, UNI_WBTC_LBTC, WBTC, LBTC, True, 0, 0),
        (1, FLUID_LBTC_CBBTC, LBTC, CBBTC, True, 0, 0),
        (2, CURVE_TBTC_CBBTC, CBBTC, TBTC, False, 1, 0),
        (0, UNI_TBTC_WBTC, TBTC, WBTC, True, 0, 0),
    ],
    "WBTC>tBTC>cbBTC>LBTC>WBTC": [
        (0, UNI_TBTC_WBTC, WBTC, TBTC, False, 0, 0),
        (2, CURVE_TBTC_CBBTC, TBTC, CBBTC, True, 0, 1),
        (1, FLUID_LBTC_CBBTC, CBBTC, LBTC, False, 0, 0),
        (0, UNI_WBTC_LBTC, LBTC, WBTC, False, 0, 0),
    ],
}
SIZES = [10**6, 10**7, 10**8]  # 0.01, 0.1, 1 WBTC

def w(x):
    if isinstance(x, bool):
        x = int(x)
    if isinstance(x, str):
        return x.lower()[2:].rjust(64, "0")
    return (x % (1 << 256)).to_bytes(32, "big").hex()


def calldata(route, amount):
    hops = ROUTES[route]
    body = w(0x40) + w(amount) + w(len(hops))
    for h in hops:
        body += "".join(w(v) for v in h)
    return RUN_SEL_HEX + body


RUN_SEL_HEX = "0xf767a0f1"  # run((uint8,address,address,address,bool,int128,int128)[],uint256)
SHORTFALL_HEX = "0xaa1c3db4"  # Shortfall(uint256,uint256[])


def params(route, amount, block="latest"):
    return [{"to": SIM, "data": calldata(route, amount), "gas": hex(30_000_000)}, block, {SIM: {"code": CODE}}]


def decode_words(hexdata):
    return [int(hexdata[i:i + 64], 16) for i in range(0, len(hexdata), 64)]


def decode(resp):
    if "result" in resp:
        ws = decode_words(resp["result"][2:])
        n = ws[2]
        return "PROFIT", ws[0], ws[3:3 + n]
    data = (resp.get("error") or {}).get("data") or ""
    if isinstance(data, str) and data.startswith(SHORTFALL_HEX):
        ws = decode_words(data[10:])
        n = ws[2]
        return "REVERTS (can't repay)", ws[0], ws[3:3 + n]
    return "REVERTS: " + json.dumps(resp.get("error")), None, None


def main():
    rpc = os.environ.get("RPC_URL")
    for route in ROUTES:
        for a in SIZES:
            p = params(route, a)
            if "--print" in sys.argv or not rpc:
                print(route, a, json.dumps(p))
                continue
            body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "eth_call", "params": p}).encode()
            resp = json.load(urllib.request.urlopen(urllib.request.Request(rpc, body, {"Content-Type": "application/json"}), timeout=30))
            status, b, outs = decode(resp)
            if b is None:
                print(route, a / 1e8, status)
                continue
            legs = " -> ".join(f"{o / (1e18 if h[3].lower() == TBTC else 1e8):.8f}" for o, h in zip(outs, ROUTES[route]))  # tBTC has 18 decimals
            print(f"{route}  {b/1e8:g} WBTC -> {legs}  net {(outs[-1]-b)/1e8:+.8f} WBTC  {status}")


if __name__ == "__main__":
    main()
