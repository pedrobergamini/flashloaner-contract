"""Learn routes from every flash-loan arbitrage on Ethereum and save them for the Rust bot.

Each block it finds every flash loan (Morpho, Aave V3, Balancer V2 FlashLoan events), reads the swaps the
transaction made in order, and turns them into MultiTokenArb steps. It keeps a route only when:
  - the swaps form one chain that starts and ends in the same token (borrow X -> ... -> X),
  - every swap is on an exchange MultiTokenArb can trade (Uni/Sushi/Pancake V2+V3, Uni V4, Curve, Balancer V2),
  - the bot really made money after gas and builder tip: what its wallet and contract got and paid in
    this tx (token Transfer logs, WETH wrap/unwrap, internal ETH transfers incl. tips, gas paid),
  - it does not look like a sandwich (the same bot sending another tx in that block).
Routes go to learned_routes.json (ROUTES_FILE). The Rust bot re-reads that file and quotes every route
through YOUR contract each block a pool on it trades. Read-only: this script sends nothing.

    python3 learner.py      # reads Etherscan keys (one per line) from ETHERSCAN_KEYS_FILE, default /root/.etherscan_keys
    RPC_URL=... python3 learner.py      # with no keys file: uses your node instead (costs node requests)
BACKFILL=300 blocks (~1 hour) first. Etherscan keys are rotated and paced to 4 calls/s each (free plan: 5/s).
"""
import json, os, sys, time, urllib.parse, urllib.request
from eth_abi import decode, encode
from eth_utils import keccak

KEYS_FILE = os.environ.get("ETHERSCAN_KEYS_FILE", "/root/.etherscan_keys")
ES_KEYS = [k.strip() for k in open(KEYS_FILE).read().split() if k.strip()] if os.path.exists(KEYS_FILE) else []
RPC = os.environ.get("RPC_URL")
if not ES_KEYS and not RPC:
    sys.exit("Put Etherscan keys in /root/.etherscan_keys (one per line) or set RPC_URL.")
RANGE = int(os.environ.get("LOG_RANGE", "50"))  # blocks per log query
OUT = os.environ.get("ROUTES_FILE", "learned_routes.json")
CACHE = os.environ.get("LEARNER_CACHE", "learner_cache.json")
BACKFILL = int(os.environ.get("BACKFILL", "300"))
MIN_USD = float(os.environ.get("LEARN_MIN_USD", "0.05"))

def T(sig): return "0x" + keccak(text=sig).hex()
ZERO = "0x" + "0" * 40
WETH = "0xc02aaa39b223fe8d0a0e5c4f27ead9083c756cc2"
USDC = "0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48"
USDT = "0xdac17f958d2ee523a2206206994597c13d831ec7"
DAI = "0x6b175474e89094c44da98b954eedeac495271d0f"
WBTC = "0x2260fac5e5542a773aa44fbcfedf7c193bc2c599"
CBBTC = "0xcbb7c0000ab88b473b1f5afd9ef808440eed33bf"
MORPHO = "0xbbbbbbbbbb9cc5e90e3b3af64bdaf62c37eeffcb"
AAVE = "0x87870bca3f3fd6335c3f4ce8392d69350b4fa4e2"
BAL = "0xba12222222228d8ba445958a75a0704d566bf2c8"
V4PM = "0x000000000004444c5dc75cb358380d2e3de08a90"
V4_POSM = "0xbd216513d74c8cf14cf4747e6aaa6420ff64ee9e"  # Uniswap V4 PositionManager
PANCAKE_V2 = "0x1097053fd2ea711dad45caccc45eff7548fcb362"
ETH_ALIAS = "0xeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
FLASH = {MORPHO: T("FlashLoan(address,address,uint256)"),
         AAVE: T("FlashLoan(address,address,address,uint256,uint8,uint256,uint16)"),
         BAL: T("FlashLoan(address,address,uint256,uint256)")}
SW_V2 = T("Swap(address,uint256,uint256,uint256,uint256,address)")
SW_V3 = T("Swap(address,address,int256,int256,uint160,uint128,int24)")
SW_PCS = T("Swap(address,address,int256,int256,uint160,uint128,int24,uint128,uint128)")
SW_V4 = T("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)")
V4_INIT = T("Initialize(bytes32,address,address,uint24,int24,address,uint160,int24)")
CRV_A = T("TokenExchange(address,int128,uint256,int128,uint256)")
CRV_B = T("TokenExchange(address,uint256,uint256,uint256,uint256)")
BAL_SW = T("Swap(bytes32,address,address,uint256,uint256)")
TRANSFER = T("Transfer(address,address,uint256)")
DEPOSIT = T("Deposit(address,uint256)")
WITHDRAW = T("Withdrawal(address,uint256)")
SYM = {WETH: "WETH", USDC: "USDC", USDT: "USDT", DAI: "DAI", WBTC: "WBTC", CBBTC: "cbBTC",
       "0x7f39c581f595b53c5cb19bd0b3f8da6c935e2ca0": "wstETH", "0xcd5fe23c85820f7b72d0926fc9b05b43e359b7ee": "weETH"}


ES_URL = "https://api.etherscan.io/v2/api"
_es_next = {}  # key -> earliest next call time
_es_i = [0]
es_calls = [0]


def es(q, tries=6):
    """One Etherscan API call, rotating keys; each key paced to ES_RPS (default 4/s)."""
    gap = 1 / float(os.environ.get("ES_RPS", "4"))
    for i in range(tries):
        k = ES_KEYS[_es_i[0] % len(ES_KEYS)]
        _es_i[0] += 1
        wait = _es_next.get(k, 0) - time.time()
        if wait > 0:
            time.sleep(wait)
        _es_next[k] = time.time() + gap
        url = ES_URL + "?" + urllib.parse.urlencode({"chainid": 1, **q, "apikey": k})
        try:
            es_calls[0] += 1
            r = json.load(urllib.request.urlopen(urllib.request.Request(url, headers={"user-agent": "learner"}), timeout=30))
        except Exception as e:
            err = str(e)[:120]
            time.sleep(1 + i)
            continue
        res = r.get("result")
        if r.get("status") == "0" and isinstance(res, str) and "rate limit" in res.lower():
            err = res
            time.sleep(1 + i)
            continue
        if "error" in r:
            raise RuntimeError(str(r["error"])[:200])
        return r
    raise RuntimeError(f"etherscan: {err}")


def es_logs(frm, to, address, topic0):
    out, page = [], 1
    while True:
        r = es({"module": "logs", "action": "getLogs", "fromBlock": frm, "toBlock": to, "address": address,
                "topic0": topic0, "page": page, "offset": 1000})
        res = r.get("result")
        if not isinstance(res, list):  # "No records found"
            return out
        out += res
        if len(res) < 1000:
            return out
        page += 1


def rpc(method, params, tries=4):
    if ES_KEYS:
        if method == "eth_getLogs":
            f = params[0]
            frm, to = int(f["fromBlock"], 16), int(f["toBlock"], 16)
            logs = []
            for a, t0 in zip(f["address"], f["topics"][0]):
                logs += es_logs(frm, to, a, t0)
            return logs
        q = {"module": "proxy", "action": method}
        if method == "eth_getBlockByNumber":
            q.update(tag=params[0], boolean="true" if params[1] else "false")
        elif method in ("eth_getTransactionReceipt", "eth_getTransactionByHash"):
            q.update(txhash=params[0])
        elif method == "eth_call":
            q.update(to=params[0]["to"], data=params[0]["data"], tag=params[1])
        elif method != "eth_blockNumber":
            raise RuntimeError(f"{method} not available on Etherscan")
        return es(q, tries + 2)["result"]
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    for i in range(tries):
        try:
            r = json.load(urllib.request.urlopen(urllib.request.Request(RPC, body, {"content-type": "application/json"}), timeout=60))
            if "error" in r:
                raise RuntimeError(str(r["error"])[:200])
            return r["result"]
        except Exception as e:
            if i == tries - 1:
                raise RuntimeError(str(e).split("chainstack.com/")[0][:200])
            time.sleep(1 + i)


def call(to, data, tag="latest"):
    try:
        return rpc("eth_call", [{"to": to, "data": data}, tag], tries=2)
    except Exception:
        return None


def addr(x): return "0x" + x[-40:].lower()
def sym(t): return SYM.get(t, t[:8])
def w32(x): return x[2:].rjust(64, "0") if x.startswith("0x") else x.rjust(64, "0")


cache = {"pool": {}, "v4": {}, "curve": {}}
if os.path.exists(CACHE):
    cache.update(json.load(open(CACHE)))
routes = {r["key"]: r for r in (json.load(open(OUT)) if os.path.exists(OUT) else [])}


def pool_info(p):
    """token0, token1, kind ('v2'/'v3'), v2 fee for a V2/V3-style pool"""
    if p not in cache["pool"]:
        t0, t1 = call(p, "0x0dfe1681"), call(p, "0xd21220a7")
        if not t0 or not t1 or len(t0) < 66:
            cache["pool"][p] = None
        else:
            f = call(p, "0xc45a0155")  # factory()
            cache["pool"][p] = [addr(t0), addr(t1), 2500 if f and addr(f) == PANCAKE_V2 else 3000]
    return cache["pool"][p]


def v4_key(pid):
    # Uniswap's PositionManager keeps poolKeys(bytes25 id) for every pool that has a position:
    # one eth_call, instead of a log search over all history (nodes refuse that range).
    if pid not in cache["v4"]:
        x = call(V4_POSM, "0x86b6be7d" + pid[2:52].ljust(64, "0"))
        k = None
        if x and len(x) >= 2 + 64 * 5:
            c0, c1, fee, ts, hooks = decode(["address", "address", "uint24", "int24", "address"], bytes.fromhex(x[2:]))
            if int(c1, 16):
                k = [c0.lower(), c1.lower(), fee, ts, hooks.lower()]
                pid_check = "0x" + keccak(encode(["address", "address", "uint24", "int24", "address"], [c0, c1, fee, ts, hooks])).hex()
                if pid_check != pid:
                    k = None
        cache["v4"][pid] = k
    return cache["v4"][pid]


def curve_coin(p, i):
    k = f"{p}:{i}"
    if k not in cache["curve"]:
        x = call(p, "0xc6610657" + w32(hex(i))) or call(p, "0x23746eb8" + w32(hex(i)))
        cache["curve"][k] = addr(x) if x and len(x) >= 66 else None
    return cache["curve"][k]


def cfg(n): return "0x" + hex(n)[2:].rjust(64, "0")


def legs_of(receipt):
    """MultiTokenArb steps for each swap, in log order; None if any swap is on an unsupported exchange"""
    legs = []
    for l in receipt["logs"]:
        t0, a = l["topics"][0] if l["topics"] else None, l["address"].lower()
        d = bytes.fromhex(l["data"][2:])
        if t0 == SW_V2:
            pi = pool_info(a)
            if not pi:
                return None
            a0i, a1i, a0o, a1o = decode(["uint256"] * 4, d[:128])
            tin, tout = (pi[0], pi[1]) if a0i > 0 else (pi[1], pi[0])
            legs.append(dict(name=f"V2 {a[:8]}", dex=3, pool=a, config=cfg(pi[2]), native=False, tin=tin, tout=tout, amt=a0i or a1i))
        elif t0 in (SW_V3, SW_PCS):
            pi = pool_info(a)
            if not pi:
                return None
            a0, a1 = decode(["int256", "int256"], d[:64])
            tin, tout = (pi[0], pi[1]) if a0 > 0 else (pi[1], pi[0])
            legs.append(dict(name=f"V3 {a[:8]}", dex=0, pool=a, config=cfg(0), native=False, tin=tin, tout=tout, amt=max(a0, a1)))
        elif t0 == SW_V4 and a == V4PM:
            k = v4_key(l["topics"][1])
            if not k:
                return None
            c0, c1, fee, ts, hooks = k
            a0, a1 = decode(["int128", "int128"], d[:64])
            # V4 Swap amounts are the swapper's deltas: negative = paid in
            native = ZERO in (c0, c1)
            n0, n1 = (WETH if c0 == ZERO else c0), (WETH if c1 == ZERO else c1)
            tin, tout = (n0, n1) if a0 < 0 else (n1, n0)
            legs.append(dict(name=f"V4 {fee/10000:g}% ts{ts}" + (" hooks" if hooks != ZERO else ""), dex=1, pool=hooks,
                             config=cfg(fee | ((ts & 0xffffff) << 24)), native=native, tin=tin, tout=tout, amt=-min(a0, a1)))
        elif t0 in (CRV_A, CRV_B):
            sold, amt, bought = decode(["int256" if t0 == CRV_A else "uint256", "uint256", "int256" if t0 == CRV_A else "uint256"], d[:96])
            ci, cj = curve_coin(a, sold), curve_coin(a, bought)
            if not ci or not cj:
                return None
            native = ETH_ALIAS in (ci, cj)
            ci, cj = (WETH if ci == ETH_ALIAS else ci), (WETH if cj == ETH_ALIAS else cj)
            kind = 0 if t0 == CRV_A else 1
            legs.append(dict(name=f"Curve {a[:8]}", dex=5, pool=a, config=cfg(sold | (bought << 8) | (kind << 16)), native=native, tin=ci, tout=cj, amt=amt))
        elif t0 == BAL_SW and a == BAL:
            tin, tout = addr(l["topics"][2]), addr(l["topics"][3])
            amt = decode(["uint256"], d[:32])[0]
            legs.append(dict(name=f"Balancer {l['topics'][1][:10]}", dex=6, pool=ZERO, config=l["topics"][1], native=False, tin=tin, tout=tout, amt=amt))
        elif t0 in (T("Swap(address,uint256,uint256,address)"),) or (t0 and t0.startswith("0x") and False):
            return None
    return legs


def chain(legs):
    """Order the swaps as one closed loop loan -> ... -> loan, or None.
    Arb bots often split a hop across several pools and log swaps out of order, so instead of
    requiring log order, every token must be sold as many times as it is bought (a closed loop),
    and the loop is walked from the token sold first (Hierholzer's algorithm). One-way swaps
    (liquidations, leverage, plain trades) fail the balance check and are skipped."""
    if len(legs) < 2:
        return None
    bal = {}
    for x in legs:
        bal[x["tin"]] = bal.get(x["tin"], 0) + 1
        bal[x["tout"]] = bal.get(x["tout"], 0) - 1
    if any(bal.values()):
        return None
    out = {}
    for x in legs:
        out.setdefault(x["tin"], []).append(x)
    for v in out.values():
        v.reverse()  # pop() keeps the original log order
    start = legs[0]["tin"]
    stack, path = [(start, None)], []
    while stack:
        tok, leg = stack[-1]
        if out.get(tok):
            nxt = out[tok].pop()
            stack.append((nxt["tout"], nxt))
        else:
            stack.pop()
            if leg:
                path.append(leg)
    path.reverse()
    return path if len(path) == len(legs) else None  # swaps that never connect to the loan token


def profit_usd(tx, receipt, prices):
    """What the bot (sender wallet + called contract) got minus what it paid in this tx, in USD:
    token Transfer logs in/out, WETH Deposit/Withdrawal (they emit no Transfer), internal ETH moves
    (unwrap proceeds, builder tips paid from the contract), tx value sent out, and gas paid."""
    who = {tx["from"].lower(), (tx.get("to") or "").lower()}
    unit = {WETH: prices["eth"] / 1e18, USDC: 1e-6, USDT: 1e-6, DAI: 1e-18,
            WBTC: prices["btc"] / 1e8, CBBTC: prices["btc"] / 1e8}
    usd = 0.0
    for l in receipt["logs"]:
        tp, tok = l["topics"], l["address"].lower()
        if not tp or tok not in unit:
            continue
        v = int(l["data"], 16) * unit[tok] if l["data"] not in ("0x", "") else 0.0
        if tp[0] == TRANSFER and len(tp) >= 3:
            usd += v * ((addr(tp[2]) in who) - (addr(tp[1]) in who))
        elif tok == WETH and tp[0] == DEPOSIT and len(tp) >= 2:
            usd += v * (addr(tp[1]) in who)
        elif tok == WETH and tp[0] == WITHDRAW and len(tp) >= 2:
            usd -= v * (addr(tp[1]) in who)
    eth = 0
    if ES_KEYS:
        r = es({"module": "account", "action": "txlistinternal", "txhash": tx["hash"]})
        for it in r.get("result") or []:
            if not isinstance(it, dict) or it.get("isError") == "1":
                continue
            fr, to, val = it["from"].lower(), (it.get("to") or "").lower(), int(it["value"])
            eth += val * ((to in who) - (fr in who))
    else:  # node: internal ETH moves from a call trace
        def walk(c):
            nonlocal eth
            val = int(c.get("value", "0x0"), 16)
            fr, to = c.get("from", "").lower(), c.get("to", "").lower()
            if val and c is not top:
                eth += val * ((to in who) - (fr in who))
            for k in c.get("calls", []):
                walk(k)
        top = rpc("debug_traceTransaction", [tx["hash"], {"tracer": "callTracer"}])
        walk(top)
    val = int(tx.get("value", "0x0"), 16)
    if (tx.get("to") or "").lower() not in who:
        eth -= val
    gas = int(receipt["gasUsed"], 16) * int(receipt.get("effectiveGasPrice") or tx["gasPrice"], 16)
    eth -= gas
    return usd + eth / 1e18 * prices["eth"]


def prices_now():
    sp = call("0x88e6a0c2ddd26feeb64f039a2c41296fcb3f5640", "0x3850c7bd")
    eth = 1 / ((int(sp[2:66], 16) / 2 ** 96) ** 2 * 1e6 / 1e18)
    sb = call("0x4585fe77225b41b697c938b018e2ac67ac5a20c0", "0x3850c7bd")
    btc_eth = (int(sb[2:66], 16) / 2 ** 96) ** 2 * 1e8 / 1e18
    return {"eth": eth, "btc": btc_eth * eth}


_last_saved = [None]


def save():
    txt = json.dumps(sorted(routes.values(), key=lambda r: -r["best_usd"]), indent=1)
    if txt != _last_saved[0]:  # write only on change: the Rust bot re-reads the file whenever it changes
        tmp = OUT + ".tmp"
        with open(tmp, "w") as f:
            f.write(txt)
        os.replace(tmp, OUT)  # atomic: the Rust bot never reads a half-written file
        _last_saved[0] = txt
    with open(CACHE, "w") as f:
        json.dump(cache, f)


stats = {"loans": 0, "learned": 0, "unsupported": 0, "not_chain": 0, "loss": 0, "sandwich": 0}


def do_range(a, b, prices):
    """Every flash loan in blocks a..b: one log query per lender for the whole range."""
    logs = rpc("eth_getLogs", [{"fromBlock": hex(a), "toBlock": hex(b), "address": list(FLASH), "topics": [list(FLASH.values())]}])
    by_block = {}
    for l in logs:
        by_block.setdefault(int(l["blockNumber"], 16), []).append(l["transactionHash"])
    for bn in sorted(by_block):
        try:
            do_block(bn, list(dict.fromkeys(by_block[bn])), prices)
        except Exception as e:  # one bad block must not stall the scan
            print(f"{time.strftime('%H:%M:%S')} block {bn} skipped: {str(e)[:150]}", flush=True)


def do_block(bn, hashes, prices):
    tag = hex(bn)
    blk = rpc("eth_getBlockByNumber", [tag, True])
    seen_from, seen_to = {}, {}
    for t in blk["transactions"]:
        seen_from[t["from"].lower()] = seen_from.get(t["from"].lower(), 0) + 1
        to = (t.get("to") or "").lower()
        seen_to[to] = seen_to.get(to, 0) + 1
    by_hash = {t["hash"]: t for t in blk["transactions"]}
    for h in hashes:
        stats["loans"] += 1
        tx = by_hash.get(h)
        if not tx:
            continue
        r = rpc("eth_getTransactionReceipt", [h])
        if r["status"] != "0x1":
            continue
        legs = legs_of(r)
        if legs is None:
            stats["unsupported"] += 1
            continue
        legs = chain(legs)
        if not legs:
            stats["not_chain"] += 1
            continue
        if seen_from[tx["from"].lower()] > 1 or seen_to.get((tx.get("to") or "").lower(), 0) > 1:
            stats["sandwich"] += 1
            continue
        usd = profit_usd(tx, r, prices)
        if usd < MIN_USD:
            stats["loss"] += 1
            continue
        key = "|".join(f"{x['dex']}:{x['pool']}:{x['config'][-12:]}:{x['tin'][-6:]}>{x['tout'][-6:]}" for x in legs)
        name = " -> ".join([sym(legs[0]["tin"])] + [f"{sym(x['tout'])} ({x['name']})" for x in legs])
        old = routes.get(key)
        rt = old or dict(key=key, name=name, loan=legs[0]["tin"], legs=[{k: v for k, v in x.items() if k != "amt"} for x in legs],
                         bots=[], seen=0, best_usd=0.0, first_block=bn)
        rt["seen"] += 1
        rt["last_block"], rt["last_tx"], rt["last_usd"] = bn, h, round(usd, 2)
        rt["best_usd"] = round(max(rt["best_usd"], usd), 2)
        rt["seen_amount"] = str(legs[0]["amt"])
        bot = (tx.get("to") or "").lower()
        if bot not in rt["bots"]:
            rt["bots"] = (rt["bots"] + [bot])[-5:]
        routes[key] = rt
        stats["learned"] += 1
        print(f"{time.strftime('%H:%M:%S')} block {bn} {'NEW ' if not old else ''}+${usd:.2f} {name}  tx {h}", flush=True)


def main():
    head = int(rpc("eth_blockNumber", []), 16)
    nxt = head - BACKFILL
    print(f"learner: {len(routes)} routes known; backfilling {BACKFILL} blocks from {nxt}", flush=True)
    prices, pt, last_stat = prices_now(), time.time(), time.time()
    while True:
        try:
            head = int(rpc("eth_blockNumber", []), 16) - 1  # one block back: logs of the newest block can lag
            if nxt > head:
                time.sleep(float(os.environ.get("IDLE_SECS", "60")))  # live: one log query a minute is plenty
                continue
            if time.time() - pt > 300:
                prices, pt = prices_now(), time.time()
            end = min(head, nxt + RANGE - 1)
            do_range(nxt, end, prices)
            nxt = end + 1
            save()
            if time.time() - last_stat > float(os.environ.get("STAT_EVERY", "600")):
                print(f"{time.strftime('%H:%M:%S')} at block {nxt - 1}: {stats}, {len(routes)} routes, "
                      f"{es_calls[0]} Etherscan calls, node calls 0" if ES_KEYS else f"{time.strftime('%H:%M:%S')} stats {stats}", flush=True)
                last_stat = time.time()
        except Exception as e:
            print(f"{time.strftime('%H:%M:%S')} blocks {nxt}..: {e}", flush=True)
            time.sleep(10)


if __name__ == "__main__":
    main()
