#!/usr/bin/env python3
"""Quote-only: Uniswap Trading API /quote vs. each pool's own on-chain quote.

Nothing here signs, swaps or submits an order. It only reads.

  UNISWAP_API_KEY  your Trading API key (env only, never commit it)
  RPC_URL          Ethereum RPC for the on-chain pool quotes (optional; skipped if unset)

Examples:
  python3 scripts/uniswap_api_quote.py ETH WBTC 1
  python3 scripts/uniswap_api_quote.py WBTC ETH 0.03
  python3 scripts/uniswap_api_quote.py tBTC WBTC 0.1
  python3 scripts/uniswap_api_quote.py 0xTokenIn 0xTokenOut 5 --chain 8453 --decimals-in 18 --decimals-out 6

Token args take a symbol from TOKENS below or a raw 0x address.
"""
import argparse
import json
import os
import sys
import urllib.request

API_URL = "https://trade-api.gateway.uniswap.org/v1/quote"
NATIVE = "0x0000000000000000000000000000000000000000"

# chain 1 only; symbol -> (address, decimals)
TOKENS = {
    "ETH": (NATIVE, 18),
    "WETH": ("0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2", 18),
    "WBTC": ("0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599", 8),
    "CBBTC": ("0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf", 8),
    "LBTC": ("0x8236a87084f8B84306f72007F36F2618A5634494", 8),
    "TBTC": ("0x18084fbA666a33d37592fA2633fD49a74DD93a88", 18),
    "USDC": ("0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48", 6),
    "USDT": ("0xdAC17F958D2ee523a2206206994597C13D831ec7", 6),
}

QUOTER_V3 = "0x61fFE014bA17989E743c5F6cB21bF9697530B21e"  # Uniswap QuoterV2, Ethereum
QUOTER_V4 = "0x52f0e24d1c21c8a0cb1e5a5dd6198556bd9e1203"  # Uniswap V4Quoter, Ethereum
WETH = TOKENS["WETH"][0]

# The user's pools (Ethereum). V3 pools: (address). V4 pools: (currency0, currency1, fee, tickSpacing, hooks).
V3_POOLS = {
    "Uniswap V3 WBTC/ETH 0.05%": "0x4585FE77225b41b697C938B018E2Ac67Ac5a20c0",
    "Uniswap V3 WBTC/ETH 0.3%": "0xCBCdF9626bC03E24f779434178A73a0B4bad62eD",
    "Uniswap V3 tBTC/WBTC": "0x73A38006d23517a1d383C88929B2014F8835B38B",
    "Uniswap V3 WBTC/LBTC 0.01%": "0x0b599eBf4E05aF48B56d38e2DDe520570C366460",
}
V4_POOLS = {
    # pool id 0x599326d9cd5e1ea0893305c87d5ec3199e7f05e94d72159f35dea381479a615e
    "Uniswap V4 ETH/WBTC 0.05%": (NATIVE, TOKENS["WBTC"][0], 500, 10, NATIVE),
}


def w(x):
    if isinstance(x, str):
        return x.lower()[2:].rjust(64, "0")
    return (x % (1 << 256)).to_bytes(32, "big").hex()


def rpc(method, params):
    url = os.environ["RPC_URL"]
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    req = urllib.request.Request(url, body, {"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.load(r)


def call(to, data):
    res = rpc("eth_call", [{"to": to, "data": data}, "latest"])
    if "result" not in res:
        return None
    return res["result"][2:]


def resolve(tok, chain, dec_override):
    if tok.upper() in TOKENS and chain == 1:
        addr, dec = TOKENS[tok.upper()]
    elif tok.startswith("0x") and len(tok) == 42:
        addr, dec = tok, None
        if os.environ.get("RPC_URL") and chain == 1:
            r = call(addr, "0x313ce567")  # decimals()
            dec = int(r, 16) if r else None
    else:
        sys.exit(f"unknown token {tok}: use a symbol from TOKENS or a 0x address")
    if dec_override is not None:
        dec = dec_override
    if dec is None:
        sys.exit(f"decimals unknown for {tok}: pass --decimals-in/--decimals-out")
    return addr, dec


def api_quote(tin, tout, amount_raw, chain, swapper):
    key = os.environ.get("UNISWAP_API_KEY")
    if not key:
        return None, "UNISWAP_API_KEY not set"
    body = {
        "type": "EXACT_INPUT",
        "amount": str(amount_raw),
        "tokenInChainId": chain,
        "tokenOutChainId": chain,
        "tokenIn": tin,
        "tokenOut": tout,
        "swapper": swapper,
        "routingPreference": "BEST_PRICE",
        "protocols": ["V2", "V3", "V4"],
    }
    req = urllib.request.Request(
        API_URL, json.dumps(body).encode(),
        {"Content-Type": "application/json", "Accept": "application/json", "x-api-key": key},
    )
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            return json.load(r), None
    except urllib.error.HTTPError as e:
        return None, f"HTTP {e.code}: {e.read().decode()[:400]}"


def api_output(resp):
    q = resp.get("quote", {})
    out = (q.get("output") or {}).get("amount") or q.get("amountOut") or q.get("quote")
    return int(out) if out is not None else None


def onchain_quotes(tin, tout, amount_raw):
    """Each pool's own exact-input quote. Native ETH is treated as WETH for V3 pools."""
    rows = []
    a3 = WETH if tin == NATIVE else tin
    b3 = WETH if tout == NATIVE else tout
    for name, pool in V3_POOLS.items():
        t0 = call(pool, "0x0dfe1681")
        t1 = call(pool, "0xd21220a7")
        fee = call(pool, "0xddca3f43")
        if not (t0 and t1 and fee):
            continue
        pair = {"0x" + t0[24:], "0x" + t1[24:]}
        if {a3.lower(), b3.lower()} != pair:
            continue
        data = "0xc6a5026a" + w(a3) + w(b3) + w(amount_raw) + w(int(fee, 16)) + w(0)
        r = call(QUOTER_V3, data)
        rows.append((name, pool, int(r[:64], 16) if r else None))
    for name, (c0, c1, fee, ts, hooks) in V4_POOLS.items():
        if {tin.lower(), tout.lower()} != {c0.lower(), c1.lower()}:
            continue
        zero_for_one = 1 if tin.lower() == c0.lower() else 0
        data = ("0xaa9d21cb" + w(0x20) + w(c0) + w(c1) + w(fee) + w(ts) + w(hooks)
                + w(zero_for_one) + w(amount_raw) + w(0x100) + w(0))
        r = call(QUOTER_V4, data)
        rows.append((name, f"{c0[:6]}/{c1[:6]} fee {fee}", int(r[:64], 16) if r else None))
    return rows


def main():
    p = argparse.ArgumentParser(description="Quote-only Uniswap API vs on-chain pool quotes")
    p.add_argument("token_in")
    p.add_argument("token_out")
    p.add_argument("amount", type=float, help="amount of token_in, in whole tokens")
    p.add_argument("--chain", type=int, default=1)
    p.add_argument("--decimals-in", type=int)
    p.add_argument("--decimals-out", type=int)
    p.add_argument("--swapper", default=os.environ.get("SWAPPER", "0x000000000000000000000000000000000000dEaD"),
                   help="address the API quotes for; no transaction is ever sent")
    a = p.parse_args()

    tin, din = resolve(a.token_in, a.chain, a.decimals_in)
    tout, dout = resolve(a.token_out, a.chain, a.decimals_out)
    amt = int(round(a.amount * 10 ** din))

    print(f"{a.amount} {a.token_in} -> {a.token_out}, chain {a.chain}")
    if os.environ.get("RPC_URL"):
        blk = rpc("eth_blockNumber", [])
        print(f"block {int(blk['result'], 16)}")

    resp, err = api_quote(tin, tout, amt, a.chain, a.swapper)
    if err:
        print(f"Uniswap API: {err}")
    else:
        out = api_output(resp)
        q = resp.get("quote", {})
        gas = q.get("gasFeeUSD")
        print(f"Uniswap API ({resp.get('routing')}): {out / 10**dout if out is not None else '?'} {a.token_out}"
              + (f"  gas ~${float(gas):.2f}" if gas else ""))

    if os.environ.get("RPC_URL") and a.chain == 1:
        for name, where, out in onchain_quotes(tin, tout, amt):
            val = f"{out / 10**dout:.8f}" if out is not None else "quote failed"
            print(f"{name} ({where}): {val} {a.token_out}")
    elif a.chain == 1:
        print("RPC_URL not set: on-chain pool quotes skipped")


if __name__ == "__main__":
    main()
