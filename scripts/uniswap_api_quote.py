#!/usr/bin/env python3
"""Quote-only, in dollars: Uniswap Trading API /quote vs. each pool's own on-chain quote.

Nothing here signs, swaps or submits an order. It only reads.

  UNISWAP_API_KEY  your Trading API key (env only, never commit it)
  RPC_URL          Ethereum RPC for the on-chain pool quotes (default: https://ethereum-rpc.publicnode.com)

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
RPC_URL = os.environ.get("RPC_URL") or "https://ethereum-rpc.publicnode.com"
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
    url = RPC_URL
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
        if RPC_URL and chain == 1:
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


def pool_list():
    """(name, where, kind, info) for each of the user's pools."""
    out = []
    for name, pool in V3_POOLS.items():
        t0, t1, fee = call(pool, "0x0dfe1681"), call(pool, "0xd21220a7"), call(pool, "0xddca3f43")
        if t0 and t1 and fee:
            out.append((name, pool, "v3", ("0x" + t0[24:], "0x" + t1[24:], int(fee, 16))))
    for name, key in V4_POOLS.items():
        out.append((name, f"{key[0][:6]}/{key[1][:6]} fee {key[2]}", "v4", key))
    return out


def pool_quote(kind, info, tin, tout, amount_raw):
    """The pool's own exact-input quote, or None if the pool doesn't hold this pair."""
    if kind == "v3":
        a3 = WETH if tin == NATIVE else tin
        b3 = WETH if tout == NATIVE else tout
        t0, t1, fee = info
        if {a3.lower(), b3.lower()} != {t0.lower(), t1.lower()}:
            return None
        r = call(QUOTER_V3, "0xc6a5026a" + w(a3) + w(b3) + w(amount_raw) + w(fee) + w(0))
    else:
        c0, c1, fee, ts, hooks = info
        if {tin.lower(), tout.lower()} != {c0.lower(), c1.lower()}:
            return None
        zf = 1 if tin.lower() == c0.lower() else 0
        r = call(QUOTER_V4, "0xaa9d21cb" + w(0x20) + w(c0) + w(c1) + w(fee) + w(ts) + w(hooks)
                 + w(zf) + w(amount_raw) + w(0x100) + w(0))
    return int(r[:64], 16) if r else 0


USDC = TOKENS["USDC"][0]
# native USDC per chain (Circle's official addresses)
USDC_BY_CHAIN = {
    1: USDC,
    8453: "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913",   # Base
    42161: "0xaf88d065e77c8cC2239327C5EDb3A432268e5831",  # Arbitrum
    10: "0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85",     # Optimism
    137: "0x3c499c542cEF5E3811e1192ce70d8cC03d5c3359",    # Polygon
}


def usd_price(addr, dec, chain, swapper):
    """Dollars per 1 token, from the Uniswap API quoting the token into USDC."""
    usdc = USDC_BY_CHAIN.get(chain)
    if usdc is None:
        return None, f"no USDC address known for chain {chain}"
    if addr.lower() == usdc.lower():
        return 1.0, "USDC"
    amt = 10 ** dec // 100  # quote 0.01 token so the price isn't hurt by size
    resp, err = api_quote(addr, usdc, amt, chain, swapper)
    if resp and api_output(resp):
        return api_output(resp) / 1e6 * 100, "Uniswap API quote to USDC"
    return None, err


def money(x):
    return f"-${-x:,.2f}" if x < 0 else f"${x:,.2f}"


def main():
    p = argparse.ArgumentParser(description="Quote-only Uniswap API vs on-chain pool quotes, in dollars")
    p.add_argument("token_in")
    p.add_argument("token_out")
    p.add_argument("amount", type=float, help="amount of token_in, in whole tokens")
    p.add_argument("--chain", type=int, default=1)
    p.add_argument("--decimals-in", type=int)
    p.add_argument("--decimals-out", type=int)
    p.add_argument("--gas", type=int, default=250_000, help="gas units for a flash loan + 2 swaps (estimate)")
    p.add_argument("--swapper", default=os.environ.get("SWAPPER", "0x000000000000000000000000000000000000dEaD"),
                   help="address the API quotes for; no transaction is ever sent")
    a = p.parse_args()

    tin, din = resolve(a.token_in, a.chain, a.decimals_in)
    tout, dout = resolve(a.token_out, a.chain, a.decimals_out)
    amt = int(round(a.amount * 10 ** din))
    have_rpc = bool(RPC_URL) and a.chain == 1

    px_in, src = usd_price(tin, din, a.chain, a.swapper)
    px_out, _ = usd_price(tout, dout, a.chain, a.swapper)
    if px_in is None or px_out is None:
        sys.exit(f"Can't get dollar prices from the Uniswap API: {src}")

    print(f"{a.amount} {a.token_in} -> {a.token_out} (chain {a.chain})", end="")
    if have_rpc:
        print(f", block {int(rpc('eth_blockNumber', [])['result'], 16)}", end="")
    print()
    print(f"Prices ({src}): 1 {a.token_in} = {money(px_in)}, 1 {a.token_out} = {money(px_out)}")
    print(f"You put in: {a.amount} {a.token_in} = {money(a.amount * px_in)}")
    print()

    resp, err = api_quote(tin, tout, amt, a.chain, a.swapper)
    if err:
        print(f"Uniswap API: {err}")
    else:
        out = api_output(resp) / 10 ** dout
        print(f"Uniswap API best route: you get {out:.8f} {a.token_out} = {money(out * px_out)}")

    if not have_rpc:
        print("RPC_URL not set: pool quotes and round trips skipped")
        return

    pools = pool_list()
    buys = []
    for name, where, kind, info in pools:
        o = pool_quote(kind, info, tin, tout, amt)
        if o is None:
            continue
        buys.append((name, kind, info, o))
        print(f"{name}: you get {o / 10**dout:.8f} {a.token_out} = {money(o / 10**dout * px_out)}")

    gp = int(rpc("eth_gasPrice", [])["result"], 16)
    eth_px = px_in if tin == NATIVE or tin.lower() == WETH.lower() else usd_price(NATIVE, 18, a.chain, a.swapper)[0]
    gas_usd = a.gas * gp / 1e18 * (eth_px or 0)
    print()
    print(f"Round trips (buy {a.token_out} in one pool, sell it back in another). "
          f"Gas ~{money(gas_usd)} ({a.gas:,} gas at {gp / 1e9:.3f} gwei, an estimate):")
    results = []
    for bname, _, _, got in buys:
        if not got:
            continue
        for sname, _, kind, info in pools:
            if sname == bname:
                continue
            back = pool_quote(kind, info, tout, tin, got)
            if not back:
                continue
            put = a.amount * px_in
            ret = back / 10 ** din * px_in
            results.append((ret - put - gas_usd, bname, sname, put, ret))
    for pnl, bname, sname, put, ret in sorted(results, reverse=True)[:6]:
        word = "PROFIT" if pnl > 0 else "LOSS"
        print(f"Buy on {bname}, sell on {sname}: put in {money(put)}, get back {money(ret)}, "
              f"{word} {money(pnl)} after gas")
    if not results:
        print("No two of your pools trade this pair both ways.")


if __name__ == "__main__":
    main()
