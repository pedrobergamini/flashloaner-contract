#!/usr/bin/env python3
"""Back-run bot: trades right AFTER someone else's swap, in the same block, via a bundle.

Why: the block watcher (morpho_watcher.py) only sees prices after a block is mined, and by then
other bots have already closed the gap in that same block. This bot watches the mempool instead:

  1. A pending tx shows up whose calldata names one of our tokens or pools.
  2. Your own node simulates [that tx, then our quote()] on top of the latest block (eth_simulateV1).
     Every pair, both directions, every size in the size lists.
  3. If our best trade clears the profit rule after gas and the builder tip, it signs go() and sends
     the bundle [their tx, our tx] to the builders. Their tx always goes first and unchanged;
     we never put anything in front of it.
  4. If the bundle doesn't land, nothing is mined and nothing is paid.

ALL EXCHANGES (recommended): set MTA_CONTRACT to your deployed MultiTokenArb. Then every pair in
scripts/alldex.py (the live bots' pairs) is checked on every exchange (Uniswap V2/V3/V4, Sushi V2/V3,
Pancake V2/V3, Curve, Fluid, Ekubo, listed Balancer pools), both directions, right after the pending swap.

Older single-pair contracts (used only when MTA_CONTRACT is not set):
  wstETH   WSTETH_CONTRACT   Ekubo ETH/wstETH pool id
                             0xb89fdd4fd0d3c76a4fd33d668df345c590e66a33a38d33d1a5fce19b441f31a1
                             vs Uniswap V3 wstETH/WETH 0.05% 0xd340b57aacdd10f96fc1cf10e15921936f41e29c
  weETH    WEETH_CONTRACT    Fluid 0x86f874212335af27c41cdb855c2255543d1499ce vs Ekubo weETH/ETH
  WBTC/cbBTC CBBTC_CONTRACT  Fluid vs Uniswap V4
  V3pairs  V3PAIR_CONTRACT   WBTC/USDT, WETH/USDC, WETH/USDT, WBTC/WETH, USDC/USDT, USDC/USDG,
                             all Uniswap V3 fee tiers found at startup

Needs your own node with a websocket and eth_simulateV1 + eth_getRawTransactionByHash
(geth 1.14.9+, reth, nethermind, erigon 3). Public RPCs don't stream the mempool.

Run (dry run is the default: it prints what it would send and sends nothing):
  pip install eth-account websocket-client
  export RPC_URL=http://127.0.0.1:8545
  export WS_URL=ws://127.0.0.1:8546
  export WSTETH_CONTRACT=0xcb06e79e236f51a090dcbcdb15af77d2e808930e
  python3 scripts/backrun_bot.py

Live (sends bundles):
  export AUTO_EXECUTE=true
  export PRIVATE_KEY=0x...      # env only, never in the repo; must be the contracts' owner

Profit rule env vars:
  MIN_PROFIT_PCT   default 0.3   net after gas AND tip, as % of the loan
  MIN_PROFIT_USD   default 0     and at least this many dollars net after gas and tip
  TIP_SHARE        default 0.5   share of net profit paid to the builder as priority fee
  DAILY_LOSS_CAP_USD default 500 (bundles only land if they pay, so this should never trip)
Other env vars:
  BUILDER_URLS     comma list (default Flashbots, beaverbuild, Titan, rsync)
  FLASHBOTS_AUTH_KEY  any private key used only to sign bundle headers (random if unset; NOT a wallet)
  SIZES / pair lists: same as morpho_watcher.py (WSTETH_SIZES_ETH, V3_SIZES_USD, ...)
  VERBOSE=1        print every simulated trade, not just the profitable ones
"""
import json, os, sys, time, threading
from datetime import datetime, timezone

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import morpho_watcher as mw  # noqa: E402  (reuses contracts, pools, quote calldata and decoders)

from eth_account import Account  # noqa: E402
from eth_account.messages import encode_defunct  # noqa: E402
from eth_utils import keccak  # noqa: E402

try:
    from websocket import create_connection
except ImportError:
    sys.exit("pip install websocket-client")

WS_URL = os.environ.get("WS_URL")
if not WS_URL:
    sys.exit("Set WS_URL to your node's websocket (e.g. ws://127.0.0.1:8546).")
AUTO_EXECUTE = mw.AUTO_EXECUTE
MIN_PROFIT_PCT = mw.MIN_PROFIT_PCT
MIN_PROFIT_USD = float(os.environ.get("MIN_PROFIT_USD") or 0)
TIP_SHARE = mw.TIP_SHARE
BUILDER_URLS = [u.strip() for u in (os.environ.get("BUILDER_URLS") or
                "https://relay.flashbots.net,https://rpc.beaverbuild.org,https://rpc.titanbuilder.xyz,"
                "https://rsync-builder.xyz").split(",") if u.strip()]
AUTH = Account.from_key(os.environ["FLASHBOTS_AUTH_KEY"]) if os.environ.get("FLASHBOTS_AUTH_KEY") \
    else Account.create()

log = mw.log

# Tokens and pools per pair. A pending tx is simulated only if its calldata mentions one of these.
WSTETH = "0x7f39c581f595b53c5cb19bd0b3f8da6c935e2ca0"
WEETH = "0xcd5fe23c85820f7b72d0926fc9b05b43e359b7ee"
CBBTC = "0xcbb7c0000ab88b473b1f5afd9ef808440eed33bf"
WATCH = {
    "wstETH": [WSTETH, "0xd340b57aacdd10f96fc1cf10e15921936f41e29c"],
    "weETH": [WEETH, "0x86f874212335af27c41cdb855c2255543d1499ce"],
    "WBTC/cbBTC": [CBBTC, "0x3c0441b42195f4ad6aa9a0978e06096ea616cda7"],
}


def touched(tx_input):
    """Which pairs (and which V3 pair indexes) this calldata names."""
    data = (tx_input or "").lower()
    pairs, v3 = set(), set()
    for pair, addrs in WATCH.items():
        if mw.CONTRACTS.get(pair) and any(a[2:] in data for a in addrs):
            pairs.add(pair)
    if mw.CONTRACTS.get("V3pairs"):
        for i, (tok, other, _) in enumerate(mw.V3_PAIRS):
            pools = mw.V3_POOLS.get(i, [])
            if any(p[2:] in data for p in pools) or (tok[2:] in data and other[2:] in data):
                v3.add(i)
    return pairs, v3


def jobs_for(pairs, v3, btc_eth, usd):
    out = []
    for j in mw.make_jobs(btc_eth, usd):
        if j.pair == "WBTC/WETH":
            continue  # old two-loan contract, no back-run support
        if j.pair == "V3pairs":
            name = j.label.split(" ")[0]
            if not any(f"{mw.NAME[mw.V3_PAIRS[i][0]]}/{mw.NAME[mw.V3_PAIRS[i][1]]}" == name for i in v3):
                continue
        elif j.pair not in pairs:
            continue
        out.append(j)
    return out


def as_call(tx):
    c = {"from": tx["from"], "to": tx.get("to"), "input": tx.get("input") or tx.get("data") or "0x",
         "value": tx.get("value", "0x0"), "gas": tx.get("gas"), "nonce": tx.get("nonce")}
    return {k: v for k, v in c.items() if v is not None}


def simulate(victim, jobs, owners, tag):
    """[victim, quote_1], [victim, quote_2], ... each on its own copy of state. Returns revert data per job."""
    blocks = []
    for j in jobs:
        blocks.append({"calls": [as_call(victim),
                                 {"from": owners[j.pair], "to": j.contract, "input": j.quote_data}]})
    # One eth_simulateV1 per job keeps each quote independent (state does not carry between them).
    resps = mw.batch([("eth_simulateV1", [{"blockStateCalls": [b], "validation": False}, tag]) for b in blocks])
    out = []
    for r in resps:
        try:
            calls = r["result"][0]["calls"]
        except (KeyError, IndexError, TypeError):
            out.append((None, False))
            continue
        victim_ok = calls[0].get("status") == "0x1"
        q = calls[1]
        d = q.get("returnData")
        if (not d or d == "0x") and isinstance(q.get("error"), dict):
            d = q["error"].get("data")
        out.append((d, victim_ok))
    return out


def value_eth(j, q, btc_eth):
    if q["token"] == "ETH":
        return (q["back"] - q["loan"]) / 1e18, q["loan"] / 1e18
    if q["token"] == "V3":
        return (q["back"] - q["loan"]) * q["unit"], q["loan"] * q["unit"]
    if q["token"] == "WBTC":
        return (q["back"] - q["loan"]) / 1e8 * btc_eth, q["loan"] / 1e8 * btc_eth
    return None, None


def to_loan_units(q, eth, btc_eth):
    if q["token"] == "ETH":
        return int(eth * 1e18)
    if q["token"] == "WBTC":
        return int(eth / btc_eth * 1e8)
    return int(eth / q["unit"])


def send_bundle(txs, block):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "eth_sendBundle",
                       "params": [{"txs": txs, "blockNumber": hex(block)}]})
    sig = AUTH.sign_message(encode_defunct(text="0x" + keccak(text=body).hex())).signature.hex()
    if not sig.startswith("0x"):
        sig = "0x" + sig
    results = {}

    def one(url):
        import urllib.request
        req = urllib.request.Request(url, body.encode(), {"Content-Type": "application/json",
                                                         "X-Flashbots-Signature": f"{AUTH.address}:{sig}",
                                                         "User-Agent": "backrun-bot"})
        try:
            results[url] = urllib.request.urlopen(req, timeout=3).read().decode()[:200]
        except Exception as e:
            results[url] = f"error {e}"
    th = [threading.Thread(target=one, args=(u,)) for u in BUILDER_URLS]
    for t in th:
        t.start()
    for t in th:
        t.join()
    return results


MTA = (os.environ.get("MTA_CONTRACT") or "").lower()
if MTA:
    import all_dex_watcher as W  # noqa: E402
    import alldex as ad  # noqa: E402


def simulate_many(victim, objs, tag, chunk=400):
    """[victim, call_1 .. call_n] in one simulated block per chunk. Quote calls always revert, so they
    change nothing and every one of them sees the state right after the victim's swap."""
    out = []
    for i in range(0, len(objs), chunk):
        part = objs[i:i + chunk]
        calls = [as_call(victim)] + [{"from": o["from"], "to": o["to"], "input": o["data"]} for o in part]
        r = mw.batch([("eth_simulateV1", [{"blockStateCalls": [{"calls": calls}], "validation": False}, tag])])[0]
        try:
            res = r["result"][0]["calls"]
        except (KeyError, IndexError, TypeError):
            out.extend([None] * len(part))
            continue
        if res[0].get("status") != "0x1":
            return None  # their tx fails on its own; nothing to back-run
        for c in res[1:]:
            d = c.get("returnData")
            if (not d or d == "0x") and isinstance(c.get("error"), dict):
                d = c["error"].get("data")
            out.append(d)
    return out


def mta_touched(venues, data):
    data = (data or "").lower()
    hit = {}
    for (a, b), vs in venues.items():
        if (a[2:] in data and b[2:] in data) or any(v.pool != ad.ZERO and v.pool[2:] in data for v in vs):
            hit[(a, b)] = vs
    return hit


def main():
    if MTA:
        return main_mta()
    owners = {}
    for pair, c in mw.CONTRACTS.items():
        if c and pair != "WBTC/WETH":
            owners[pair] = "0x" + mw.rpc("eth_call", [{"to": c, "data": "0x" + mw.S_OWNER}, "latest"])[-40:]
            log(f"{pair}: contract {c} owner {owners[pair]}")
    if not owners:
        sys.exit("Set at least one of WSTETH_CONTRACT, WEETH_CONTRACT, CBBTC_CONTRACT, V3PAIR_CONTRACT.")
    if "V3pairs" in owners:
        mw.find_v3_pools()

    acct = None
    if AUTO_EXECUTE:
        pk = os.environ.get("PRIVATE_KEY")
        if not pk:
            sys.exit("AUTO_EXECUTE=true needs PRIVATE_KEY in the environment.")
        acct = Account.from_key(pk)
        for pair, o in owners.items():
            if o.lower() != acct.address.lower():
                sys.exit(f"{pair}: key {acct.address} is not the owner {o}")
        log(f"LIVE: bundles [their tx, our go()] from {acct.address} to {len(BUILDER_URLS)} builders")
    else:
        log("DRY RUN: prints the bundles it would send, sends nothing (AUTO_EXECUTE=true to send)")
    log(f"rule: net after gas and tip >= {MIN_PROFIT_PCT}% of loan and >= ${MIN_PROFIT_USD:g}")

    chain_id = int(mw.rpc("eth_chainId", []), 16)
    state = {"bn": 0, "base": 0, "btc_eth": 0.0, "usd": 0.0, "t": 0.0}
    seen, stats = set(), {"pending": 0, "matched": 0, "sims": 0, "sent": 0}
    day, spent_usd = None, 0.0

    def refresh():
        if time.time() - state["t"] < 1:
            return
        head = mw.batch([
            ("eth_getBlockByNumber", ["latest", False]),
            ("eth_call", [{"to": mw.UNI_V3_WBTC_WETH_005, "data": "0x" + mw.S_SLOT0}, "latest"]),
            ("eth_call", [{"to": mw.UNI_V3_USDC_WETH_005, "data": "0x" + mw.S_SLOT0}, "latest"]),
        ])
        b = head[0]["result"]
        bn = int(b["number"], 16)
        if bn != state["bn"] and state["bn"] and bn % 25 == 0:
            log(f"#{bn} mempool txs {stats['pending']}, on our pools {stats['matched']}, "
                f"simulated {stats['sims']}, bundles {stats['sent']}")
        state.update(bn=bn, base=int(b["baseFeePerGas"], 16), t=time.time(),
                     btc_eth=mw.wbtc_in_eth(mw.sqrt_price(head[1])), usd=mw.eth_usd(mw.sqrt_price(head[2])))
        if len(seen) > 200_000:
            seen.clear()

    ws = None
    while True:
        try:
            if ws is None:
                ws = create_connection(WS_URL, timeout=30)
                ws.send(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "eth_subscribe",
                                    "params": ["newPendingTransactions", True]}))
                log(f"subscribed to mempool on {WS_URL}: {ws.recv()[:120]}")
            msg = json.loads(ws.recv())
            tx = msg.get("params", {}).get("result")
            if tx is None:
                continue
            if isinstance(tx, str):  # node sent only the hash
                tx = mw.rpc("eth_getTransactionByHash", [tx])
                if not tx:
                    continue
            h = tx["hash"]
            if h in seen:
                continue
            seen.add(h)
            stats["pending"] += 1
            if acct and tx["from"].lower() == acct.address.lower():
                continue
            pairs, v3 = touched(tx.get("input") or tx.get("data"))
            if not pairs and not v3:
                continue
            stats["matched"] += 1
            refresh()
            jobs = jobs_for(pairs, v3, state["btc_eth"], state["usd"])
            if not jobs:
                continue
            tag = hex(state["bn"])
            sims = simulate(tx, jobs, owners, tag)
            stats["sims"] += len(jobs)
            next_base = state["base"] * 1125 // 1000  # worst case for the next block
            best = None
            for j, (d, victim_ok) in zip(jobs, sims):
                if not victim_ok:
                    break  # their tx would fail; nothing to back-run
                q = j.decode(d)
                if q is None:
                    continue
                gross, loan_eth = value_eth(j, q, state["btc_eth"])
                if gross is None:
                    continue
                gas_eth = mw.GAS_GUESS.get(j.pair, 300_000) * 1.2 * (next_base + mw.PRIORITY_WEI) / 1e18
                pre_tip = gross - gas_eth
                tip = max(0.0, TIP_SHARE * pre_tip)
                net = pre_tip - tip
                pct = 100 * net / loan_eth if loan_eth else 0
                if os.environ.get("VERBOSE") or pre_tip > 0:
                    log(f"after {h[:12]} {j.pair} {j.label}: gross {gross:+.6f} ETH gas {gas_eth:.6f} "
                        f"tip {tip:.6f} net {net:+.6f} (${net * state['usd']:+.2f}, {pct:+.3f}%)")
                if pct >= MIN_PROFIT_PCT and net * state["usd"] >= MIN_PROFIT_USD and \
                        (best is None or net > best[2]):
                    best = (j, q, net, loan_eth, gas_eth, tip)
            if best is None:
                continue
            j, q, net, loan_eth, gas_eth, tip = best
            log(f"BACK-RUN {h} -> {j.pair} {j.label}: we keep {net:+.6f} ETH (${net * state['usd']:+.2f}), "
                f"builder tip {tip:.6f} ETH")
            if not AUTO_EXECUTE:
                continue
            today = datetime.now(timezone.utc).date()
            if today != day:
                day, spent_usd = today, 0.0
            if spent_usd >= mw.DAILY_LOSS_CAP_USD:
                log("daily loss cap hit, not sending")
                continue
            raw_victim = mw.rpc("eth_getRawTransactionByHash", [h])
            if not raw_victim:
                log("their tx already left the mempool, skipping")
                continue
            # minProfit enforced on-chain covers gas + tip + the % rule; otherwise the contract reverts
            # and builders drop the bundle, so a bad trade is never mined.
            need = loan_eth * MIN_PROFIT_PCT / 100 + gas_eth + tip
            minp = to_loan_units(q, need, state["btc_eth"])
            gas_limit = int(mw.GAS_GUESS.get(j.pair, 300_000) * 1.2)
            prio = mw.PRIORITY_WEI + int(tip * 1e18 / gas_limit)
            nonce = int(mw.rpc("eth_getTransactionCount", [acct.address, "latest"]), 16)
            ours = acct.sign_transaction({"chainId": chain_id, "nonce": nonce, "to": j.contract,
                                          "data": j.build_go(minp), "value": 0, "gas": gas_limit,
                                          "maxFeePerGas": next_base + prio, "maxPriorityFeePerGas": prio,
                                          "type": 2})
            raw_ours = "0x" + bytes(ours.raw_transaction).hex()
            for blk in (state["bn"] + 1, state["bn"] + 2):
                res = send_bundle([raw_victim, raw_ours], blk)
                log(f"bundle for block {blk}: " + "; ".join(f"{u.split('//')[1]}: {r[:60]}" for u, r in res.items()))
            stats["sent"] += 1
        except KeyboardInterrupt:
            raise
        except Exception as e:
            log(f"error: {e}")
            try:
                ws.close()
            except Exception:
                pass
            ws = None
            time.sleep(1)


def main_mta():
    owner, dec, venues = W.setup()
    acct = None
    if AUTO_EXECUTE:
        import getpass
        pk = os.environ.get("PRIVATE_KEY") or getpass.getpass("Owner wallet private key (hidden): ")
        acct = Account.from_key(pk.strip())
        if acct.address.lower() != owner.lower():
            sys.exit(f"key {acct.address} is not the MultiTokenArb owner {owner}")
        log(f"LIVE: bundles [their tx, our go()] from {acct.address} to {len(BUILDER_URLS)} builders")
    else:
        log("DRY RUN: prints the bundles it would send, sends nothing (AUTO_EXECUTE=true to send)")
    log(f"rule: net after gas and tip >= {W.MIN_PROFIT_PCT}% of loan and >= ${W.MIN_PROFIT_USD:g}; both directions")
    chain_id = int(mw.rpc("eth_chainId", []), 16)
    seen, stats, ws = set(), {"pending": 0, "matched": 0, "sent": 0}, None
    st = {"bn": 0, "t": 0.0}

    def refresh():
        if time.time() - st["t"] < 1:
            return
        head = mw.batch([("eth_getBlockByNumber", ["latest", False]),
                         ("eth_call", [{"to": mw.UNI_V3_WBTC_WETH_005, "data": "0x" + mw.S_SLOT0}, "latest"]),
                         ("eth_call", [{"to": mw.UNI_V3_USDC_WETH_005, "data": "0x" + mw.S_SLOT0}, "latest"])])
        b = head[0]["result"]
        bn = int(b["number"], 16)
        if bn != st["bn"] and bn % 25 == 0:
            log(f"#{bn} mempool txs {stats['pending']}, on our pairs/pools {stats['matched']}, bundles {stats['sent']}")
        st.update(bn=bn, base=int(b["baseFeePerGas"], 16), t=time.time(),
                  btc=mw.wbtc_in_eth(mw.sqrt_price(head[1])), usd=mw.eth_usd(mw.sqrt_price(head[2])))
        st["eth_per"] = {ad.WETH: 1.0, **{t: 1 / st["usd"] for t in W.STABLES}, **{t: st["btc"] for t in W.BTCS}}
        # ETH price of the other tokens (wstETH, weETH ...) from this block's quotes
        W.scan(hex(bn), owner, dec, {k: v for k, v in venues.items() if ad.WETH in k}, st["usd"], st["btc"],
               st["eth_per"]) if len(st["eth_per"]) < len(dec) else None
        if len(seen) > 200_000:
            seen.clear()

    while True:
        try:
            if ws is None:
                ws = create_connection(WS_URL, timeout=30)
                ws.send(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "eth_subscribe",
                                    "params": ["newPendingTransactions", True]}))
                log(f"subscribed to mempool on {WS_URL}: {ws.recv()[:120]}")
            msg = json.loads(ws.recv())
            tx = msg.get("params", {}).get("result")
            if tx is None:
                continue
            if isinstance(tx, str):
                tx = mw.rpc("eth_getTransactionByHash", [tx])
                if not tx:
                    continue
            h = tx["hash"]
            if h in seen:
                continue
            seen.add(h)
            stats["pending"] += 1
            if acct and tx["from"].lower() == acct.address.lower():
                continue
            hit = mta_touched(venues, tx.get("input") or tx.get("data"))
            if not hit:
                continue
            stats["matched"] += 1
            refresh()
            t0 = time.time()
            tag = hex(st["bn"])
            res = W.scan(tag, owner, dec, hit, st["usd"], st["btc"], dict(st["eth_per"]),
                         calls_fn=lambda objs: simulate_many(tx, objs, tag) or [None] * len(objs))
            next_base = st["base"] * 1125 // 1000
            gas_eth = W.GAS_GUESS * (next_base + mw.PRIORITY_WEI) / 1e18
            best, _ = W.pick(res, gas_eth, st["usd"], st["eth_per"], dec, f"after {h[:12]}")
            if best is None:
                continue
            net, pct, loan, amt, x, y, steps, gas_eth, tip, loan_eth = best
            log(f"BACK-RUN {h}: loan {amt / 10 ** dec[loan]:g} {loan} buy {x.where()} sell {y.where()} "
                f"keep {net:+.6f} ETH (${net * st['usd']:+.2f}) tip {tip:.6f} ETH, found in {int((time.time() - t0) * 1000)} ms")
            if not acct:
                continue
            raw_victim = mw.rpc("eth_getRawTransactionByHash", [h])
            if not raw_victim:
                log("their tx already left the mempool, skipping")
                continue
            unit = st["eth_per"][loan] / 10 ** dec[loan]
            min_profit = int((loan_eth * W.MIN_PROFIT_PCT / 100 + gas_eth + tip) / unit)
            gas_limit = int(W.GAS_GUESS * 1.2)
            prio = mw.PRIORITY_WEI + int(tip * 1e18 / gas_limit)
            nonce = int(mw.rpc("eth_getTransactionCount", [acct.address, "latest"]), 16)
            ours = acct.sign_transaction({"chainId": chain_id, "nonce": nonce, "to": MTA,
                                          "data": ad.go_data(loan, amt, steps, min_profit), "value": 0,
                                          "gas": gas_limit, "maxFeePerGas": next_base + prio,
                                          "maxPriorityFeePerGas": prio, "type": 2})
            raw_ours = "0x" + bytes(ours.raw_transaction).hex()
            for blk in (st["bn"] + 1, st["bn"] + 2):
                r = send_bundle([raw_victim, raw_ours], blk)
                log(f"bundle for block {blk}: " + "; ".join(f"{u.split('//')[1]}: {v[:60]}" for u, v in r.items()))
            stats["sent"] += 1
        except KeyboardInterrupt:
            raise
        except Exception as e:
            log(f"error: {e}")
            try:
                ws.close()
            except Exception:
                pass
            ws = None
            time.sleep(1)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\nstopped")
