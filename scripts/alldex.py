"""Every exchange, every pool, both directions: pool discovery + quoting through MultiTokenArb.

Used by all_dex_watcher.py (every block) and backrun_bot.py (after a pending swap).

Exchanges searched for each pair (on-chain, at start-up):
  Uniswap V2 (0x5C69bEe701ef814a2B6a3EDD4B1652CB9cc5aA6f)   SushiSwap V2 (0xC0AEe478e3658e2610c5F7A4A2E1777cE9e4f2Ac)
  PancakeSwap V2 (0x1097053Fd2ea711dad45caCcc45EfF7548fCB362, 0.25%)
  Uniswap V3 (0x1F98431c8aD98523631AE4a59f267346ea31F984)    fee tiers 0.01 0.05 0.3 1%
  SushiSwap V3 (0xbACEB8eC6b9355Dfc0269C18bac9d6E2Bdc29C4F)  fee tiers 0.01 0.05 0.3 1%
  PancakeSwap V3 (0x0BFbCF9fa4f9C56B0F40a671Ad40E0805A091865) fee tiers 0.01 0.05 0.25 1%
  Uniswap V4 (StateView 0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227), no-hook pools, common fee/tick pairs,
             with WETH and with native ETH
  Curve (MetaRegistry 0xF98B45FA17DE75FB1aD0e7aFD971b0ca00e379fC), also ETH (0xEeee...) pools
  Fluid DEX (factory 0x91716C4EDA1Fb55e84Bf8b4c7085f84285c19085), every pool it has deployed
  Ekubo (core 0x00000000000014aA86C5d3c41765bb24e11bd701): the pools the live bots use + EKUBO_POOLS env
  Balancer V2 (Vault 0xBA12222222228d8Ba445958a75a0704d566BF2C8): only pool ids you list in BALANCER_POOLS
             (its composable-stable pools were drained in the Nov 2025 exploit, so none are added blindly)

How a pair is checked (per block, per size, for BOTH loan tokens: start with A, and start with B):
  1. One-leg quote on every venue: sell the loan token for the other token. Rank venues by what they give.
  2. Exact two-leg round trip (flash loan -> buy on X -> sell on Y -> repay) through MultiTokenArb.quote()
     for the TOP_BUY best buy venues X and every other venue Y. These are the contract's real numbers.
"""
import json, os
from eth_abi import encode, decode
from eth_utils import keccak

ZERO = "0x" + "0" * 40
ETH_ALIAS = "0xeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
WETH = "0xc02aaa39b223fe8d0a0e5c4f27ead9083c756cc2"

DEX_UNI_V3, DEX_UNI_V4, DEX_EKUBO, DEX_UNI_V2, DEX_FLUID, DEX_CURVE, DEX_BAL = 0, 1, 2, 3, 4, 5, 6

V2_FACTORIES = [("Uniswap V2", "0x5c69bee701ef814a2b6a3edd4b1652cb9cc5aa6f", 3000),
                ("SushiSwap V2", "0xc0aee478e3658e2610c5f7a4a2e1777ce9e4f2ac", 3000),
                ("PancakeSwap V2", "0x1097053fd2ea711dad45caccc45eff7548fcb362", 2500)]
V3_FACTORIES = [("Uniswap V3", "0x1f98431c8ad98523631ae4a59f267346ea31f984", (100, 500, 3000, 10000)),
                ("SushiSwap V3", "0xbaceb8ec6b9355dfc0269c18bac9d6e2bdc29c4f", (100, 500, 3000, 10000)),
                ("PancakeSwap V3", "0x0bfbcf9fa4f9c56b0f40a671ad40e0805a091865", (100, 500, 2500, 10000))]
V4_STATEVIEW = "0x7ffe42c4a5deea5b0fec41c94c136cf115597227"
V4_KEYS = [(1, 1), (5, 1), (10, 1), (50, 1), (100, 1), (500, 10), (3000, 60), (10000, 200)]
CURVE_META = "0xf98b45fa17de75fb1ad0e7afd971b0ca00e379fc"
FLUID_FACTORY = "0x91716c4eda1fb55e84bf8b4c7085f84285c19085"
BAL_VAULT = "0xba12222222228d8ba445958a75a0704d566bf2c8"
# Ekubo pools the live bots trade: (token0, token1, config). Native ETH = address 0.
EKUBO_KNOWN = [
    (ZERO, "0x7f39c581f595b53c5cb19bd0b3f8da6c935e2ca0",
     "0x0000000000000000000000000000000000000000000346dc5d63886680000064"),  # ETH/wstETH
    (ZERO, "0xcd5fe23c85820f7b72d0926fc9b05b43e359b7ee",
     "0x000000000000000000000000000000000000000000053e2d6238da3c80000050"),  # ETH/weETH
]

# Pairs the live bots traded (Dec 19 scans). Add more with EXTRA_PAIRS=0xA:0xB,0xC:0xD
USDC = "0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48"
USDT = "0xdac17f958d2ee523a2206206994597c13d831ec7"
WBTC = "0x2260fac5e5542a773aa44fbcfedf7c193bc2c599"
CBBTC = "0xcbb7c0000ab88b473b1f5afd9ef808440eed33bf"
USDG = "0xe343167631d89b6ffc58b88d6b7fb0228795491d"
WSTETH = "0x7f39c581f595b53c5cb19bd0b3f8da6c935e2ca0"
WEETH = "0xcd5fe23c85820f7b72d0926fc9b05b43e359b7ee"
PAIRS = [(WETH, USDC), (WETH, USDT), (WETH, WBTC), (USDT, WBTC), (USDC, USDT), (USDC, USDG),
         (WETH, WSTETH), (WETH, WEETH), (WBTC, CBBTC), (USDC, CBBTC)]

SEL = {k: keccak(text=k)[:4].hex() for k in [
    "getPair(address,address)", "getPool(address,address,uint24)", "getLiquidity(bytes32)",
    "find_pools_for_coins(address,address)", "get_coin_indices(address,address,address)",
    "get_dy(int128,int128,uint256)", "get_dy(uint256,uint256,uint256)", "totalDexes()",
    "getDexAddress(uint256)", "constantsView()", "getPoolTokens(bytes32)", "liquidity()",
    "getReserves()", "decimals()", "symbol()"]}
STEP_T = "(uint256,bytes32,uint8,uint256,bool,address,address,address)"
S_QUOTE = keccak(text=f"quote((uint256,address)[],{STEP_T}[])")[:4]
S_GO = keccak(text=f"go((uint256,address)[],{STEP_T}[],address,uint256)")[:4]
E_QUOTE = keccak(text="Quote(address[],int256[])")[:4].hex()


def a32(addr):
    return addr[2:].lower().rjust(64, "0")


def u32(n):
    return hex(n % (1 << 256))[2:].rjust(64, "0")


def lo(a):
    return a.lower()


class Venue:
    """One pool on one exchange that trades token a <-> token b."""

    def __init__(self, name, dex, pool, a, b, config=0, native=False):
        self.name, self.dex, self.pool, self.native = name, dex, lo(pool), native
        self.a, self.b = lo(a), lo(b)
        self.config = config if isinstance(config, bytes) else int(config).to_bytes(32, "big")

    def step(self, t_in, t_out, amount_in=0):
        return (amount_in, self.config, self.dex, 0, self.native, self.pool, t_in, t_out)

    def where(self):
        extra = "" if self.dex not in (DEX_UNI_V4, DEX_EKUBO, DEX_BAL) else f" config/id 0x{self.config.hex()}"
        return f"{self.name} {self.pool}{extra}{' (native ETH)' if self.native else ''}"


def quote_data(loan_token, amount, steps):
    return "0x" + (S_QUOTE + encode(["(uint256,address)[]", f"{STEP_T}[]"],
                                    [[(amount, loan_token)], steps])).hex()


def go_data(loan_token, amount, steps, min_profit):
    return "0x" + (S_GO + encode(["(uint256,address)[]", f"{STEP_T}[]", "address", "uint256"],
                                 [[(amount, loan_token)], steps, loan_token, min_profit])).hex()


def decode_quote(revert_hex):
    """Quote(tokens, deltas) -> {token: delta}; None if it is some other revert (pool failed, no liquidity...)."""
    if not revert_hex or not revert_hex.startswith("0x" + E_QUOTE):
        return None
    toks, deltas = decode(["address[]", "int256[]"], bytes.fromhex(revert_hex[10:]))
    return {lo(t): d for t, d in zip(toks, deltas)}


# ------------------------------------------------------------------ discovery
def _res(r):
    x = r.get("result")
    return x if isinstance(x, str) and len(x) >= 66 else None


def _addr(r):
    x = _res(r)
    if not x:
        return None
    a = "0x" + x[-40:]
    return a if int(a, 16) else None


def discover(batch, a, b, log=print):
    """All venues for pair (a, b) on every exchange above. batch = JSON-RPC batch function."""
    a, b = lo(a), lo(b)
    t0, t1 = sorted([a, b])
    out = []
    # V2-style + V3-style factories
    calls, meta = [], []
    for name, f, fee in V2_FACTORIES:
        calls.append(("eth_call", [{"to": f, "data": "0x" + SEL["getPair(address,address)"] + a32(a) + a32(b)}, "latest"]))
        meta.append((name, DEX_UNI_V2, fee))
    for name, f, tiers in V3_FACTORIES:
        for fee in tiers:
            calls.append(("eth_call", [{"to": f, "data": "0x" + SEL["getPool(address,address,uint24)"] + a32(a) + a32(b) + u32(fee)}, "latest"]))
            meta.append((f"{name} {fee / 10000:g}%", DEX_UNI_V3, 0))
    pools = []
    for r, m in zip(batch(calls), meta):
        p = _addr(r)
        if p:
            pools.append((p, m))
    # keep only pools that hold liquidity
    chk = []
    for p, (name, dex, fee) in pools:
        sig = "getReserves()" if dex == DEX_UNI_V2 else "liquidity()"
        chk.append(("eth_call", [{"to": p, "data": "0x" + SEL[sig]}, "latest"]))
    for (p, (name, dex, fee)), r in zip(pools, batch(chk)):
        x = _res(r)
        if x and int(x[2:66], 16) > 0:
            out.append(Venue(name, dex, p, a, b, fee if dex == DEX_UNI_V2 else 0))

    # Uniswap V4: no-hook pools, WETH and native ETH
    v4 = []
    sides = [(t0, t1, False)]
    if WETH in (a, b):
        other = b if a == WETH else a
        sides.append((ZERO, other, True))
    for c0, c1, native in sides:
        c0, c1 = sorted([c0, c1])
        for fee, ts in V4_KEYS:
            pid = keccak(encode(["address", "address", "uint24", "int24", "address"], [c0, c1, fee, ts, ZERO]))
            v4.append((pid, fee, ts, native))
    res = batch([("eth_call", [{"to": V4_STATEVIEW, "data": "0x" + SEL["getLiquidity(bytes32)"] + pid.hex()}, "latest"])
                 for pid, *_ in v4])
    for (pid, fee, ts, native), r in zip(v4, res):
        x = _res(r)
        if x and int(x, 16) > 0:
            out.append(Venue(f"Uniswap V4 {fee / 10000:g}% ts{ts} id 0x{pid.hex()}", DEX_UNI_V4, ZERO, a, b,
                             fee | (ts << 24), native))

    # Curve (MetaRegistry), plus ETH pools when one side is WETH
    curve_q = [(a, b, False)]
    if WETH in (a, b):
        curve_q.append((ETH_ALIAS if a == WETH else a, ETH_ALIAS if b == WETH else b, True))
    for ca, cb, native in curve_q:
        r = batch([("eth_call", [{"to": CURVE_META, "data": "0x" + SEL["find_pools_for_coins(address,address)"] + a32(ca) + a32(cb)}, "latest"])])[0]
        x = _res(r)
        if not x:
            continue
        for p in decode(["address[]"], bytes.fromhex(x[2:]))[0]:
            p = lo(p)
            ri = batch([("eth_call", [{"to": CURVE_META, "data": "0x" + SEL["get_coin_indices(address,address,address)"] + a32(p) + a32(ca) + a32(cb)}, "latest"])])[0]
            xi = _res(ri)
            if not xi:
                continue
            i, j, underlying = decode(["int128", "int128", "bool"], bytes.fromhex(xi[2:]))
            if underlying:
                continue  # needs the pool's underlying-coin exchange; not supported
            tests = batch([("eth_call", [{"to": p, "data": "0x" + SEL["get_dy(int128,int128,uint256)"] + u32(i) + u32(j) + u32(1000)}, "latest"]),
                           ("eth_call", [{"to": p, "data": "0x" + SEL["get_dy(uint256,uint256,uint256)"] + u32(i) + u32(j) + u32(1000)}, "latest"])])
            kind = 0 if tests[0].get("result") not in (None, "0x") else (1 if tests[1].get("result") not in (None, "0x") else None)
            if kind is None:
                continue
            out.append(Venue(f"Curve i{i} j{j}", DEX_CURVE, p, a, b, i | (j << 8) | (kind << 16), native))

    # Fluid DEX: every deployed pool whose tokens match
    for p, f0, f1 in fluid_pools(batch):
        ff0 = WETH if f0 == ETH_ALIAS else f0
        ff1 = WETH if f1 == ETH_ALIAS else f1
        if {ff0, ff1} == {a, b}:
            out.append(Venue("Fluid", DEX_FLUID, p, a, b, 0, ETH_ALIAS in (f0, f1)))

    # Ekubo: known pools + EKUBO_POOLS=token0:token1:config,...
    ek = list(EKUBO_KNOWN)
    for item in (os.environ.get("EKUBO_POOLS") or "").split(","):
        if item.strip():
            x0, x1, cfg = item.strip().split(":")
            ek.append((lo(x0), lo(x1), cfg))
    for e0, e1, cfg in ek:
        n0, n1 = (WETH if e0 == ZERO else e0), (WETH if e1 == ZERO else e1)
        if {lo(n0), lo(n1)} == {a, b}:
            out.append(Venue("Ekubo", DEX_EKUBO, ZERO, a, b, bytes.fromhex(cfg[2:]), ZERO in (e0, e1)))

    # Balancer V2: only listed pool ids (BALANCER_POOLS=0xid,0xid)
    for pid in (os.environ.get("BALANCER_POOLS") or "").split(","):
        pid = pid.strip()
        if not pid:
            continue
        r = batch([("eth_call", [{"to": BAL_VAULT, "data": "0x" + SEL["getPoolTokens(bytes32)"] + pid[2:]}, "latest"])])[0]
        x = _res(r)
        if x:
            toks = [lo(t) for t in decode(["address[]", "uint256[]", "uint256"], bytes.fromhex(x[2:]))[0]]
            if a in toks and b in toks:
                out.append(Venue("Balancer V2", DEX_BAL, ZERO, a, b, bytes.fromhex(pid[2:])))
    return out


_FLUID = None


def fluid_pools(batch):
    global _FLUID
    if _FLUID is not None:
        return _FLUID
    _FLUID = []
    r = batch([("eth_call", [{"to": FLUID_FACTORY, "data": "0x" + SEL["totalDexes()"]}, "latest"])])[0]
    x = _res(r)
    if not x:
        return _FLUID
    n = int(x, 16)
    addrs = [_addr(r) for r in batch([("eth_call", [{"to": FLUID_FACTORY, "data": "0x" + SEL["getDexAddress(uint256)"] + u32(i)}, "latest"]) for i in range(1, n + 1)])]
    addrs = [p for p in addrs if p]
    cons = batch([("eth_call", [{"to": p, "data": "0x" + SEL["constantsView()"]}, "latest"]) for p in addrs])
    for p, r in zip(addrs, cons):
        x = _res(r)
        if x and len(x) >= 2 + 64 * 11:
            w = [x[2 + 64 * k: 2 + 64 * (k + 1)] for k in range(11)]
            _FLUID.append((lo(p), "0x" + w[9][-40:], "0x" + w[10][-40:]))  # token0 word 9, token1 word 10
    return _FLUID


# ------------------------------------------------------------------ quoting
def leg_calls(venues, loan, other, amount, mta, frm):
    """Stage 1: one-leg quote on every venue (sell `amount` of loan for other)."""
    return [{"from": frm, "to": mta, "data": quote_data(loan, amount, [v.step(loan, other)])} for v in venues]


def rank_legs(venues, other, revs):
    got = []
    for v, d in zip(venues, revs):
        q = decode_quote(d)
        if q and q.get(other, 0) > 0:
            got.append((q[other], v))
    got.sort(key=lambda x: -x[0])
    return got


def loop_routes(ranked, venues, loan, other, amount, top_buy):
    """Stage 2: exact round trips: buy on one of the top venues, sell on every other venue."""
    routes = []
    for _, x in ranked[:top_buy]:
        for y in venues:
            if y is x:
                continue
            steps = [x.step(loan, other), y.step(other, loan)]
            routes.append((x, y, steps))
    return routes
