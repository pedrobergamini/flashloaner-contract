#!/usr/bin/env python3
"""Morpho flash-loan watcher: checks every Ethereum block and fires go() when a trade pays.

It asks YOUR deployed contracts themselves (eth_call from your owner wallet, nothing is sent) what each
round trip returns at the current block, both directions, several loan sizes:

  weETH      WeethFluidEkuboArb   Fluid weETH/ETH 0x86f874212335af27c41cdb855c2255543d1499ce
                                  vs Ekubo V3 weETH/ETH pool id
                                  0xf6c29ea1f4a750ff0ec1d33a2775a0168013215695f20f66666ba0b3237dbead
                                  (uses the contract's quote(), which reverts Quote(borrowed, back))
  WBTC/cbBTC WbtcCbbtcArb         Fluid 0x3c0441b42195f4ad6aa9a0978e06096ea616cda7
                                  vs Uniswap V4 WBTC/cbBTC fee 0.005% tick spacing 1, no hooks
  WBTC/WETH  WbtcWethTwoPoolArb   the two pools baked into YOUR deployed copy (POOL_A buy, POOL_B sell)
  wstETH     WstethEkuboUniArb    Ekubo V3 ETH/wstETH pool id
                                  0xb89fdd4fd0d3c76a4fd33d668df345c590e66a33a38d33d1a5fce19b441f31a1
                                  vs Uniswap V3 wstETH/WETH 0.05% 0xd340b57aacdd10f96fc1cf10e15921936f41e29c
                                  (quote(), both directions; back-run only, never front-runs anyone)

The two WBTC contracts have no quote(), so the bot eth_calls go() with an impossible minProfit; the
contract then always reverts NotEnough(...) carrying exactly what the trade would bring back.

Profit rule (project defaults, change with env vars):
  net = what comes back - loan - gas (gas in the same token)
  fires only if net >= MIN_PROFIT_PCT (0.3%) of the loan
  the tx it sends sets minProfit so the CONTRACT reverts if that is no longer true when mined.

Run (dry run is the default, it never sends anything):
  pip install eth-account
  export RPC_URL=https://your-node            # your own node, never committed
  export WEETH_CONTRACT=0x...                 # each pair is skipped if its contract is not set
  export CBBTC_CONTRACT=0x...
  export WBTCWETH_CONTRACT=0x...
  export WSTETH_CONTRACT=0x...
  export V3PAIR_CONTRACT=0x...                # V3PairArb: the bot's WBTC/USDT, ETH/USDC, ETH/USDT, WBTC/ETH, USDC/USDT, USDC/USDG pools
  python3 scripts/morpho_watcher.py

Live:
  export AUTO_EXECUTE=true
  export PRIVATE_KEY=0x...                    # env only; must be the contracts' owner wallet
  python3 scripts/morpho_watcher.py

Optional env:
  SEND_RPC_URL        where signed txs go (default Flashbots Protect fast: reverted txs are not mined,
                      so a missed trade costs no gas)
  MIN_PROFIT_PCT      default 0.3
  DAILY_LOSS_CAP_USD  default 500 (gas spent on mined txs that lost money; bot stops sending past it)
  PRIORITY_GWEI       default 1
  WEETH_SIZES_ETH     default 1,5,10,25,50
  CBBTC_SIZES_BTC     default 0.05,0.25,1,3
  WBTCWETH_SIZES_BTC  default 0.05,0.25,0.45,1   (WETH leg = same value at the Uni V3 0.05% price)
  WSTETH_SIZES_ETH    default 1,5,10,25,50
  POLL_SECONDS        default 1
  PENDING_BLOCKS      default 25 (a sent tx with no receipt after this many blocks counts as dropped)
"""
import json, os, sys, time, urllib.request
from datetime import datetime, timezone

from eth_account import Account
from eth_utils import keccak

# ---------------------------------------------------------------- config
RPC_URL = os.environ.get("RPC_URL")
if not RPC_URL:
    sys.exit("Set RPC_URL to your Ethereum mainnet node first.")
SEND_RPC_URL = os.environ.get("SEND_RPC_URL") or "https://rpc.flashbots.net/fast"
AUTO_EXECUTE = (os.environ.get("AUTO_EXECUTE") or "").lower() == "true"
MIN_PROFIT_PCT = float(os.environ.get("MIN_PROFIT_PCT") or 0.3)
DAILY_LOSS_CAP_USD = float(os.environ.get("DAILY_LOSS_CAP_USD") or 500)
PRIORITY_WEI = int(float(os.environ.get("PRIORITY_GWEI") or 1) * 1e9)
# Builder tip: this share of the expected net profit is added to the priority fee, so the block builder
# picks our tx first. Cut back if needed so what is left still meets the MIN_PROFIT_PCT rule.
TIP_SHARE = float(os.environ.get("TIP_SHARE") or 0.5)
POLL = float(os.environ.get("POLL_SECONDS") or 1)
PENDING_BLOCKS = int(os.environ.get("PENDING_BLOCKS") or 25)


def _floats(name, default):
    return [float(x) for x in (os.environ.get(name) or default).split(",") if x.strip()]


WEETH_SIZES = _floats("WEETH_SIZES_ETH", "1,5,10,25,50")
CBBTC_SIZES = _floats("CBBTC_SIZES_BTC", "0.05,0.25,1,3")
WBTCWETH_SIZES = _floats("WBTCWETH_SIZES_BTC", "0.05,0.25,0.45,1")
WSTETH_SIZES = _floats("WSTETH_SIZES_ETH", "1,5,10,25,50")

CONTRACTS = {
    "weETH": os.environ.get("WEETH_CONTRACT"),
    "WBTC/cbBTC": os.environ.get("CBBTC_CONTRACT"),
    "WBTC/WETH": os.environ.get("WBTCWETH_CONTRACT"),
    "wstETH": os.environ.get("WSTETH_CONTRACT"),
    "V3pairs": os.environ.get("V3PAIR_CONTRACT"),
}

# ---- V3PairArb: every pool the bot 0x654fae4aa229d104cabead47e56703f58b174be4 swapped in, plus every
# Uniswap V3 fee tier found at startup (factory getPool). Loan token = first token of each pair.
WETH = "0xc02aaa39b223fe8d0a0e5c4f27ead9083c756cc2"
USDC = "0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48"
USDT = "0xdac17f958d2ee523a2206206994597c13d831ec7"
WBTC = "0x2260fac5e5542a773aa44fbcfedf7c193bc2c599"
USDG = "0xe343167631d89b6ffc58b88d6b7fb0228795491d"
DEC = {WETH: 18, USDC: 6, USDT: 6, WBTC: 8, USDG: 6}
NAME = {WETH: "WETH", USDC: "USDC", USDT: "USDT", WBTC: "WBTC", USDG: "USDG"}
UNI_V3_FACTORY = "0x1f98431c8ad98523631ae4a59f267346ea31f984"
V3_PAIRS = [  # (loan token, other token, pools the bot used)
    (USDT, WBTC, ["0x941ddc62f8699f448e86c798e62520550616503d", "0x56534741cd8b152df6d48adf7ac51f75169a83b2"]),
    (WETH, USDC, ["0x88e6a0c2ddd26feeb64f039a2c41296fcb3f5640", "0xe0554a476a092703abdb3ef35c80e0d76d32939f"]),
    (WETH, USDT, ["0xc7bbec68d12a0d1830360f8ec58fa599ba1b0e9b"]),
    (WETH, WBTC, ["0xe6ff8b9a37b0fab776134636d9981aa778c4e718", "0x4585fe77225b41b697c938b018e2ac67ac5a20c0"]),
    (USDC, USDT, ["0xdcf7612fca2093a607e797238f47f804eca25728"]),
    (USDC, USDG, ["0x2b604459687aa54bf45cc3cb84313609092ff86c", "0x817097ff6bfbf3e76097fc481e17be155cfd9bd4"]),
]
V3_SIZES_USD = _floats("V3_SIZES_USD", "2000,20000")
V3_POOLS = {}  # filled at startup: index in V3_PAIRS -> list of live pools

# Price pools used only to turn WBTC profit and gas into ETH / USD (read the same block).
UNI_V3_WBTC_WETH_005 = "0x4585fe77225b41b697c938b018e2ac67ac5a20c0"  # token0 WBTC(8)  token1 WETH(18)
UNI_V3_USDC_WETH_005 = "0x88e6a0c2ddd26feeb64f039a2c41296fcb3f5640"  # token0 USDC(6)  token1 WETH(18)

# Gas used per go() before a real estimate is available (replaced by eth_estimateGas before sending).
GAS_GUESS = {"weETH": 330_000, "WBTC/cbBTC": 300_000, "WBTC/WETH": 380_000, "wstETH": 330_000, "V3pairs": 260_000}

HUGE = 1 << 254  # impossible minProfit: forces the contract to revert with its numbers


def sel(sig):
    return keccak(text=sig)[:4].hex()


S_QUOTE_FN = sel("quote(uint256,bool)")
S_GO3 = sel("go(uint256,bool,uint256)")
S_GO4 = sel("go(uint256,uint256,uint256,uint256)")
S_OWNER = sel("owner()")
S_SLOT0 = sel("slot0()")
E_QUOTE = sel("Quote(uint256,uint256)")
E_SHORT = sel("Shortfall(uint256,uint256)")
E_NE2 = sel("NotEnough(uint256,uint256)")
E_NE4 = sel("NotEnough(uint256,uint256,uint256,uint256)")
E_NOTOWNER = sel("NotOwner()")
S_V3_QUOTE = sel("quote(address,address,address,uint256)")
S_V3_GO = sel("go(address,address,address,uint256,uint256)")
S_GETPOOL = sel("getPool(address,address,uint24)")
S_LIQ = sel("liquidity()")


def w(n):
    return hex(n % (1 << 256))[2:].rjust(64, "0")


def words(hexdata):
    h = hexdata[2:] if hexdata.startswith("0x") else hexdata
    return [int(h[i:i + 64], 16) for i in range(0, len(h), 64)]


def log(msg):
    print(f"{datetime.now(timezone.utc).strftime('%H:%M:%S')} {msg}", flush=True)


# ---------------------------------------------------------------- JSON-RPC
_id = 0


def _post(url, payload):
    req = urllib.request.Request(url, json.dumps(payload).encode(),
                                 {"Content-Type": "application/json", "User-Agent": "morpho-watcher"})
    return json.load(urllib.request.urlopen(req, timeout=15))


def rpc(method, params, url=None):
    global _id
    _id += 1
    out = _post(url or RPC_URL, {"jsonrpc": "2.0", "id": _id, "method": method, "params": params})
    if "error" in out:
        raise RuntimeError(out["error"])
    return out["result"]


def batch(calls, chunk=40):
    """calls = [(method, params)]. One HTTP request per chunk. Returns list of raw responses (result or error)."""
    global _id
    out = []
    for i in range(0, len(calls), chunk):
        part = calls[i:i + chunk]
        reqs = []
        for m, p in part:
            _id += 1
            reqs.append({"jsonrpc": "2.0", "id": _id, "method": m, "params": p})
        resp = _post(RPC_URL, reqs)
        by_id = {r["id"]: r for r in resp}
        out.extend(by_id.get(r["id"], {"error": {"message": "missing"}}) for r in reqs)
    return out


def revert_data(resp):
    """Pull revert bytes out of an eth_call error response (geth/erigon/reth/most providers)."""
    err = resp.get("error")
    if not err:
        return None
    d = err.get("data")
    if isinstance(d, dict):
        d = d.get("data") or d.get("result")
    if isinstance(d, str) and d.startswith("0x"):
        return d
    msg = err.get("message", "")
    i = msg.find("0x")
    return msg[i:].split()[0] if i >= 0 else None


# ---------------------------------------------------------------- prices
def sqrt_price(resp):
    return words(resp["result"])[0]


def wbtc_in_eth(sqrtp):  # WETH per 1 WBTC
    return (sqrtp * sqrtp / 2 ** 192) * 1e8 / 1e18


def eth_usd(sqrtp):  # USDC per 1 WETH
    p = (sqrtp * sqrtp / 2 ** 192) * 1e6 / 1e18  # WETH per USDC
    return 1 / p


# ---------------------------------------------------------------- per-pair jobs
class Job:
    """One simulated trade: pair, direction, size, calldata to quote and builder for the real go()."""

    def __init__(self, pair, label, contract, quote_data, decode, build_go):
        self.pair, self.label, self.contract = pair, label, contract
        self.quote_data, self.decode, self.build_go = quote_data, decode, build_go


def make_jobs(wbtc_eth_price, usd=0.0):
    jobs = []
    c = CONTRACTS["weETH"]
    if c:
        for eth in WEETH_SIZES:
            amt = int(eth * 1e18)
            for fluid_first, label in ((True, "buy Fluid / sell Ekubo"), (False, "buy Ekubo / sell Fluid")):
                def dec(d, amt=amt):
                    if d and d.startswith("0x" + E_QUOTE):
                        b, back = words(d[10:])[:2]
                        return {"loan": b, "back": back, "token": "ETH"}
                jobs.append(Job("weETH", f"{label} {eth:g} ETH", c,
                                "0x" + S_QUOTE_FN + w(amt) + w(int(fluid_first)), dec,
                                lambda minp, amt=amt, ff=fluid_first: "0x" + S_GO3 + w(amt) + w(int(ff)) + w(minp)))
    c = CONTRACTS["wstETH"]
    if c:
        for eth in WSTETH_SIZES:
            amt = int(eth * 1e18)
            for ekubo_first, label in ((True, "buy Ekubo / sell UniV3 0.05%"), (False, "buy UniV3 0.05% / sell Ekubo")):
                def dec(d, amt=amt):
                    if d and d.startswith("0x" + E_QUOTE):
                        b, back = words(d[10:])[:2]
                        return {"loan": b, "back": back, "token": "ETH"}
                jobs.append(Job("wstETH", f"{label} {eth:g} ETH", c,
                                "0x" + S_QUOTE_FN + w(amt) + w(int(ekubo_first)), dec,
                                lambda minp, amt=amt, ef=ekubo_first: "0x" + S_GO3 + w(amt) + w(int(ef)) + w(minp)))
    c = CONTRACTS["WBTC/cbBTC"]
    if c:
        for btc in CBBTC_SIZES:
            amt = int(btc * 1e8)
            for v4_first, label in ((True, "buy V4 / sell Fluid"), (False, "buy Fluid / sell V4")):
                def dec(d, amt=amt):
                    if d and d.startswith("0x" + E_NE2):
                        b, back = words(d[10:])[:2]
                        return {"loan": b, "back": back, "token": "WBTC"}
                jobs.append(Job("WBTC/cbBTC", f"{label} {btc:g} WBTC", c,
                                "0x" + S_GO3 + w(amt) + w(int(v4_first)) + w(HUGE), dec,
                                lambda minp, amt=amt, v=v4_first: "0x" + S_GO3 + w(amt) + w(int(v)) + w(minp)))
    c = CONTRACTS["WBTC/WETH"]
    if c and wbtc_eth_price:
        for btc in WBTCWETH_SIZES:
            wbtc_amt = int(btc * 1e8)
            weth_amt = int(btc * wbtc_eth_price * 1e18)

            def dec(d):
                if d and d.startswith("0x" + E_NE4):
                    wb, wh, eb, eh = words(d[10:])[:4]
                    return {"loan_wbtc": wb, "have_wbtc": wh, "loan_weth": eb, "have_weth": eh, "token": "MIX"}
            jobs.append(Job("WBTC/WETH", f"buy POOL_A / sell POOL_B {btc:g} WBTC + {weth_amt / 1e18:.3f} WETH", c,
                            "0x" + S_GO4 + w(wbtc_amt) + w(weth_amt) + w(HUGE) + w(0), dec,
                            lambda minp, a=wbtc_amt, b=weth_amt: "0x" + S_GO4 + w(a) + w(b) + w(minp[0]) + w(minp[1])))
    c = CONTRACTS["V3pairs"]
    if c and usd and wbtc_eth_price:
        eth_per = {WETH: 1.0, USDC: 1 / usd, USDT: 1 / usd, USDG: 1 / usd, WBTC: wbtc_eth_price}
        for i, (tok, other, _) in enumerate(V3_PAIRS):
            pools = V3_POOLS.get(i, [])
            for size_usd in V3_SIZES_USD:
                amt = int(size_usd / usd / eth_per[tok] * 10 ** DEC[tok])
                for a in pools:
                    for b in pools:
                        if a == b:
                            continue

                        def dec(d, tok=tok):
                            if d and d.startswith("0x" + E_QUOTE):
                                bo, back = words(d[10:])[:2]
                                return {"loan": bo, "back": back, "token": "V3",
                                        "unit": eth_per[tok] / 10 ** DEC[tok]}
                        jobs.append(Job("V3pairs", f"{NAME[tok]}/{NAME[other]} buy {a} sell {b} ${size_usd:g}", c,
                                        "0x" + S_V3_QUOTE + w(int(a, 16)) + w(int(b, 16)) + w(int(tok, 16)) + w(amt),
                                        dec,
                                        lambda minp, a=a, b=b, t=tok, amt=amt: "0x" + S_V3_GO + w(int(a, 16)) +
                                        w(int(b, 16)) + w(int(t, 16)) + w(amt) + w(minp)))
    return jobs


def find_v3_pools():
    """Bot's pools + every Uniswap V3 fee tier for each pair; keep only pools with liquidity."""
    for i, (tok, other, extra) in enumerate(V3_PAIRS):
        calls = [("eth_call", [{"to": UNI_V3_FACTORY, "data": "0x" + S_GETPOOL + w(int(tok, 16)) + w(int(other, 16)) + w(f)},
                               "latest"]) for f in (100, 500, 3000, 10000)]
        found = ["0x" + r["result"][-40:] for r in batch(calls) if r.get("result") and int(r["result"], 16)]
        cand = list(dict.fromkeys([p.lower() for p in extra + found]))
        liq = batch([("eth_call", [{"to": p, "data": "0x" + S_LIQ}, "latest"]) for p in cand])
        V3_POOLS[i] = [p for p, r in zip(cand, liq) if r.get("result") and int(r["result"], 16) > 0]
        log(f"V3pairs {NAME[tok]}/{NAME[other]}: {len(V3_POOLS[i])} pools: {' '.join(V3_POOLS[i])}")


# ---------------------------------------------------------------- main loop
def main():
    owners = {}
    for pair, c in CONTRACTS.items():
        if not c:
            log(f"{pair}: no contract set, skipped")
            continue
        owners[pair] = "0x" + rpc("eth_call", [{"to": c, "data": "0x" + S_OWNER}, "latest"])[-40:]
        log(f"{pair}: contract {c}  owner {owners[pair]}")
    if not owners:
        sys.exit("Set at least one of WEETH_CONTRACT, CBBTC_CONTRACT, WBTCWETH_CONTRACT, WSTETH_CONTRACT, "
                 "V3PAIR_CONTRACT.")
    if "V3pairs" in owners:
        find_v3_pools()

    acct = None
    if AUTO_EXECUTE:
        pk = os.environ.get("PRIVATE_KEY")
        if not pk:
            sys.exit("AUTO_EXECUTE=true needs PRIVATE_KEY in the environment.")
        acct = Account.from_key(pk)
        for pair, o in owners.items():
            if o.lower() != acct.address.lower():
                sys.exit(f"{pair}: key {acct.address} is not the contract owner {o}; go() would revert NotOwner.")
        log(f"LIVE: will send from {acct.address} via {SEND_RPC_URL}")
    else:
        log("DRY RUN: prints opportunities, sends nothing (AUTO_EXECUTE=true to send)")
    log(f"rule: net after gas >= {MIN_PROFIT_PCT}% of loan; daily loss cap ${DAILY_LOSS_CAP_USD:g}")

    chain_id = int(rpc("eth_chainId", []), 16)
    last_block = 0
    day, spent_usd = None, 0.0
    pending = None  # (tx_hash, gas_price_wei, eth_usd, pair) waiting for receipt

    while True:
        try:
            bn = int(rpc("eth_blockNumber", []), 16)
            if bn == last_block:
                time.sleep(POLL)
                continue
            last_block = bn
            tag = hex(bn)
            today = datetime.now(timezone.utc).date()
            if today != day:
                day, spent_usd = today, 0.0

            # prices + gas for this block (one batch)
            head = batch([
                ("eth_getBlockByNumber", [tag, False]),
                ("eth_call", [{"to": UNI_V3_WBTC_WETH_005, "data": "0x" + S_SLOT0}, tag]),
                ("eth_call", [{"to": UNI_V3_USDC_WETH_005, "data": "0x" + S_SLOT0}, tag]),
            ])
            base_fee = int(head[0]["result"]["baseFeePerGas"], 16)
            gas_price = base_fee + PRIORITY_WEI
            btc_eth = wbtc_in_eth(sqrt_price(head[1]))
            usd = eth_usd(sqrt_price(head[2]))

            # pending tx bookkeeping (loss cap)
            if pending:
                try:
                    rc = rpc("eth_getTransactionReceipt", [pending[0]])
                except Exception:
                    rc = None
                if rc:
                    cost = int(rc["gasUsed"], 16) * int(rc.get("effectiveGasPrice", hex(pending[1])), 16) / 1e18
                    ok = rc["status"] == "0x1"
                    if not ok:
                        spent_usd += cost * pending[2]
                    log(f"tx {pending[0]} {'MINED OK' if ok else 'REVERTED'} gas {cost:.6f} ETH "
                        f"(${cost * pending[2]:.2f}); lost today ${spent_usd:.2f}")
                    pending = None
                elif bn - pending[4] > PENDING_BLOCKS:
                    # Flashbots drops a tx it could not land (e.g. it would revert); no receipt ever comes.
                    log(f"tx {pending[0]} not mined after {PENDING_BLOCKS} blocks; treating as dropped")
                    pending = None

            # simulate every job at this block (one batch)
            jobs = make_jobs(btc_eth, usd)
            resps = batch([("eth_call", [{"from": owners[j.pair], "to": j.contract, "data": j.quote_data}, tag])
                           for j in jobs])

            best = None
            closest = None  # best result this block even if under the rule, so misses are visible
            for j, r in zip(jobs, resps):
                d = revert_data(r)
                q = j.decode(d)
                if q is None:
                    if d and d.startswith("0x" + E_NOTOWNER):
                        log(f"{j.pair}: NotOwner — eth_call 'from' is not the owner")
                    continue  # pool reverted (e.g. not enough liquidity at this size)
                gas_eth = GAS_GUESS.get(j.pair, 300_000) * gas_price / 1e18
                if q["token"] == "ETH":
                    gross = (q["back"] - q["loan"]) / 1e18
                    net_eth = gross - gas_eth
                    loan_eth = q["loan"] / 1e18
                    minp = None
                elif q["token"] == "V3":
                    gross = (q["back"] - q["loan"]) * q["unit"]
                    net_eth = gross - gas_eth
                    loan_eth = q["loan"] * q["unit"]
                elif q["token"] == "WBTC":
                    gross = (q["back"] - q["loan"]) / 1e8 * btc_eth
                    net_eth = gross - gas_eth
                    loan_eth = q["loan"] / 1e8 * btc_eth
                else:  # WBTC/WETH: two loans, two surpluses
                    s_wbtc = q["have_wbtc"] - q["loan_wbtc"]
                    s_weth = q["have_weth"] - q["loan_weth"]
                    if s_wbtc < 0 or s_weth < 0:
                        gross = (s_wbtc / 1e8 * btc_eth) + s_weth / 1e18
                        net_eth = gross - gas_eth
                        loan_eth = q["loan_wbtc"] / 1e8 * btc_eth + q["loan_weth"] / 1e18
                        q["neg_leg"] = True
                    else:
                        gross = s_wbtc / 1e8 * btc_eth + s_weth / 1e18
                        net_eth = gross - gas_eth
                        loan_eth = q["loan_wbtc"] / 1e8 * btc_eth + q["loan_weth"] / 1e18
                pct = 100 * net_eth / loan_eth if loan_eth else 0
                if closest is None or pct > closest[1]:
                    closest = (j, pct, net_eth)
                if net_eth > 0 or os.environ.get("VERBOSE"):
                    log(f"#{bn} {j.pair:10} {j.label:45} gross {gross:+.6f} ETH  gas {gas_eth:.6f}  "
                        f"net {net_eth:+.6f} ETH (${net_eth * usd:+.2f}, {pct:+.3f}%)")
                if pct >= MIN_PROFIT_PCT and not q.get("neg_leg") and (best is None or net_eth > best[2]):
                    best = (j, q, net_eth, loan_eth, gas_eth)

            if best is None:
                if bn % 25 == 0:
                    near = (f"closest: {closest[0].pair} {closest[0].label} net {closest[2]:+.6f} ETH "
                            f"(${closest[2] * usd:+.2f}, {closest[1]:+.3f}%)") if closest else "no quotes answered"
                    log(f"#{bn} no trade >= {MIN_PROFIT_PCT}% (ETH ${usd:,.0f}, WBTC {btc_eth:.4f} ETH, "
                        f"base fee {base_fee / 1e9:.3f} gwei, {len(jobs)} quotes); {near}")
                continue

            j, q, net_eth, loan_eth, gas_eth = best
            log(f"#{bn} OPPORTUNITY {j.pair} {j.label}: net {net_eth:+.6f} ETH (${net_eth * usd:+.2f})")

            if not AUTO_EXECUTE:
                continue
            if pending:
                log("previous tx still pending, not sending another")
                continue
            if spent_usd >= DAILY_LOSS_CAP_USD:
                log(f"daily loss cap hit (${spent_usd:.2f}), not sending")
                continue

            sender = acct.address

            def min_profit(gas_eth_now):
                # minProfit the contract enforces on-chain: the % rule plus gas, in the loan token.
                need_eth = loan_eth * MIN_PROFIT_PCT / 100 + gas_eth_now
                if q["token"] == "ETH":
                    return int(need_eth * 1e18)
                if q["token"] == "WBTC":
                    return int(need_eth / btc_eth * 1e8)
                if q["token"] == "V3":
                    return int(need_eth / q["unit"])
                # split the requirement over the two legs in proportion to what each one returned
                s_wbtc_eth = (q["have_wbtc"] - q["loan_wbtc"]) / 1e8 * btc_eth
                s_weth_eth = (q["have_weth"] - q["loan_weth"]) / 1e18
                tot = s_wbtc_eth + s_weth_eth
                return (int(need_eth * s_wbtc_eth / tot / btc_eth * 1e8), int(need_eth * s_weth_eth / tot * 1e18))

            minp = min_profit(gas_eth)
            data = j.build_go(minp)
            try:
                gas = int(rpc("eth_estimateGas", [{"from": sender, "to": j.contract, "data": data}, tag]), 16)
            except Exception as e:
                log(f"estimateGas reverted, skipping: {e}")
                continue
            gas_limit = int(gas * 1.2)
            # Redo the profit check and minProfit with the real gas, not the guess.
            real_gas_eth = gas_limit * gas_price / 1e18
            real_net = net_eth + gas_eth - real_gas_eth
            if 100 * real_net / loan_eth < MIN_PROFIT_PCT:
                log(f"with real gas {gas_limit} net is {real_net:+.6f} ETH, below {MIN_PROFIT_PCT}%; skipping")
                continue
            rule_eth = loan_eth * MIN_PROFIT_PCT / 100
            tip_eth = max(0.0, min(TIP_SHARE * real_net, real_net - rule_eth))
            prio = PRIORITY_WEI + int(tip_eth * 1e18 / gas_limit)
            log(f"tip {tip_eth:.6f} ETH (${tip_eth * usd:.2f}) = priority {prio / 1e9:.3f} gwei; "
                f"we keep {real_net - tip_eth:+.6f} ETH (${(real_net - tip_eth) * usd:+.2f})")
            # minProfit now also covers the tip, so the contract reverts if the trade can't pay it.
            minp = min_profit(real_gas_eth + tip_eth)
            data = j.build_go(minp)
            nonce = int(rpc("eth_getTransactionCount", [sender, "pending"]), 16)
            tx = {"chainId": chain_id, "nonce": nonce, "to": j.contract, "data": data, "value": 0,
                  "gas": gas_limit, "maxFeePerGas": base_fee * 2 + prio,
                  "maxPriorityFeePerGas": prio, "type": 2}
            signed = acct.sign_transaction(tx)
            raw = "0x" + bytes(signed.raw_transaction).hex()
            h = rpc("eth_sendRawTransaction", [raw], url=SEND_RPC_URL)
            pending = (h, base_fee + prio, usd, j.pair, bn)
            log(f"SENT {h}  go() on {j.contract}  minProfit {minp}")
        except KeyboardInterrupt:
            raise
        except Exception as e:
            log(f"error: {e}")
            time.sleep(2)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\nstopped")
