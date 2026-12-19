#!/usr/bin/env python3
"""All-exchange flash-loan watcher (every block, both directions) that trades through MultiTokenArb.

For each pair the live bots trade (scripts/alldex.py PAIRS, plus EXTRA_PAIRS), it finds every pool on
Uniswap V2/V3/V4, SushiSwap V2/V3, PancakeSwap V2/V3, Curve, Fluid, Ekubo (and Balancer V2 pools you list).
Then every block, for EACH loan token of the pair (start with token A, and start with token B) and each size:
  1. sells the loan token on every pool (one-leg quotes) and ranks the pools,
  2. runs the exact round trip (Morpho flash loan -> buy on pool X -> sell on pool Y -> repay) through
     YOUR deployed MultiTokenArb.quote() for the TOP_BUY best X and every other Y.
Profit = what the contract's own quote says is left of the loan token, minus gas, minus builder tip.

Run (dry run is the default; it sends nothing):
  pip install eth-account eth-abi
  export RPC_URL=http://127.0.0.1:8545           # your own node
  export MTA_CONTRACT=0x...                       # your deployed MultiTokenArb
  python3 scripts/all_dex_watcher.py

Live:
  export AUTO_EXECUTE=true                        # the key is then asked for (hidden), never stored

Env (defaults): SIZES_USD 2000,20000   TOP_BUY 3   MIN_PROFIT_PCT 0.3   MIN_PROFIT_USD 0   TIP_SHARE 0.5
  GAS_GUESS 380000 (per round trip, replaced by eth_estimateGas before sending)   PRIORITY_GWEI 1
  SEND_RPC_URL https://rpc.flashbots.net/fast   DAILY_LOSS_CAP_USD 500   POLL_SECONDS 0.2
  EXTRA_PAIRS 0xA:0xB,...   EKUBO_POOLS token0:token1:config,...   BALANCER_POOLS 0xpoolId,...   VERBOSE=1
"""
import getpass, json, os, sys, time
from datetime import datetime, timezone

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import morpho_watcher as mw  # noqa: E402  (RPC helpers, prices, logging)
import alldex as ad  # noqa: E402
from eth_account import Account  # noqa: E402

MTA = (os.environ.get("MTA_CONTRACT") or "").lower()
if not MTA:
    sys.exit("Set MTA_CONTRACT to your deployed MultiTokenArb address.")
SIZES_USD = [float(x) for x in (os.environ.get("SIZES_USD") or "2000,20000").split(",") if x.strip()]
TOP_BUY = int(os.environ.get("TOP_BUY") or 3)
MIN_PROFIT_PCT = float(os.environ.get("MIN_PROFIT_PCT") or 0.3)
MIN_PROFIT_USD = float(os.environ.get("MIN_PROFIT_USD") or 0)
TIP_SHARE = float(os.environ.get("TIP_SHARE") or 0.5)
GAS_GUESS = int(os.environ.get("GAS_GUESS") or 380_000)
POLL = float(os.environ.get("POLL_SECONDS") or 0.2)
STABLES = {ad.USDC, ad.USDT, ad.USDG}
BTCS = {ad.WBTC, ad.CBBTC}
log = mw.log


def pairs():
    ps = list(ad.PAIRS)
    for item in (os.environ.get("EXTRA_PAIRS") or "").split(","):
        if ":" in item:
            x, y = item.strip().lower().split(":")
            ps.append((x, y))
    # pairs with WETH first, so other tokens get an ETH price from them in the same block
    return sorted(ps, key=lambda p: ad.WETH not in p)


def setup():
    owner = "0x" + mw.rpc("eth_call", [{"to": MTA, "data": "0x" + mw.S_OWNER}, "latest"])[-40:]
    toks = sorted({t for p in pairs() for t in p})
    dec = {}
    for t, r in zip(toks, mw.batch([("eth_call", [{"to": t, "data": "0x" + ad.SEL["decimals()"]}, "latest"]) for t in toks])):
        dec[t] = int(r["result"], 16) if r.get("result") not in (None, "0x") else None
    venues = {}
    found = []
    for a, b in pairs():
        vs = ad.discover(mw.batch, a, b)
        venues[(a, b)] = vs
        log(f"{a}/{b}: {len(vs)} pools")
        for v in vs:
            log(f"   {v.where()}")
            found.append({"pair": [a, b], "exchange": v.name, "dex": v.dex, "pool": v.pool,
                          "config": "0x" + v.config.hex(), "native": v.native})
    with open("pools_found.json", "w") as f:
        json.dump(found, f, indent=1)
    log(f"saved every pool to pools_found.json ({len(found)} pools)")
    return owner, dec, venues


def scan(bn_tag, owner, dec, venues, usd, btc_eth, eth_per, calls_fn=None):
    """Returns list of results (net_eth, pct, loan, amount, x, y, steps, profit_units) for this state.
    calls_fn(list_of_eth_call_objects) -> list of revert hex; default = eth_call batch at bn_tag."""
    if calls_fn is None:
        def calls_fn(objs):
            return [mw.revert_data(r) for r in mw.batch([("eth_call", [o, bn_tag]) for o in objs])]
    jobs = []  # (pair, loan, other, amount, venues)
    for (a, b), vs in venues.items():
        if len(vs) < 2:
            continue
        for loan, other in ((a, b), (b, a)):  # both directions: start with A, and start with B
            if dec.get(loan) is None or loan not in eth_per:
                continue
            for s in SIZES_USD:
                amt = int(s / usd / eth_per[loan] * 10 ** dec[loan])
                if amt > 0:
                    jobs.append(((a, b), loan, other, amt, vs))
    # stage 1: one-leg quotes everywhere, one batch
    objs, idx = [], []
    for k, (_, loan, other, amt, vs) in enumerate(jobs):
        for o in ad.leg_calls(vs, loan, other, amt, MTA, owner):
            objs.append(o)
            idx.append(k)
    revs = calls_fn(objs) if objs else []
    per_job = [[] for _ in jobs]
    for k, r in zip(idx, revs):
        per_job[k].append(r)
    # ETH price of tokens paired with WETH (from the WETH-loan legs: amount WETH in, best out)
    for k, (_, loan, other, amt, vs) in enumerate(jobs):
        if loan == ad.WETH and other not in eth_per:
            ranked = ad.rank_legs(vs, other, per_job[k])
            if ranked and dec.get(other) is not None:
                eth_per[other] = (amt / 1e18) / (ranked[0][0] / 10 ** dec[other])
    # stage 2: exact round trips through the contract
    routes, ridx = [], []
    for k, (_, loan, other, amt, vs) in enumerate(jobs):
        ranked = ad.rank_legs(vs, other, per_job[k])
        for x, y, steps in ad.loop_routes(ranked, vs, loan, other, amt, TOP_BUY):
            routes.append({"from": owner, "to": MTA, "data": ad.quote_data(loan, amt, steps)})
            ridx.append((k, x, y, steps))
    out = []
    for (k, x, y, steps), r in zip(ridx, calls_fn(routes) if routes else []):
        q = ad.decode_quote(r)
        if not q:
            continue
        _, loan, other, amt, _ = jobs[k]
        gain = q.get(loan, 0)
        if q.get(other, 0) < 0:
            continue  # left owing the other token: not a real round trip
        unit = eth_per[loan] / 10 ** dec[loan]
        out.append((gain * unit, 100 * gain / amt, loan, amt, x, y, steps, gain))
    return out


def pick(res, gas_eth, usd, eth_per, dec, tag):
    """Applies gas, builder tip and the profit rule. Returns (best that passes the rule, closest overall)."""
    best, closest = None, None
    for gross, _, loan, amt, x, y, steps, _ in res:
        pre_tip = gross - gas_eth
        tip = max(0.0, TIP_SHARE * pre_tip)
        net = pre_tip - tip
        loan_eth = amt * eth_per[loan] / 10 ** dec[loan]
        pct = 100 * net / loan_eth
        row = (net, pct, loan, amt, x, y, steps, gas_eth, tip, loan_eth)
        if closest is None or pct > closest[1]:
            closest = row
        if os.environ.get("VERBOSE") or pre_tip > 0:
            log(f"{tag} loan {amt / 10 ** dec[loan]:g} {loan}: buy {x.where()} -> sell {y.where()}: "
                f"gross {gross:+.6f} ETH gas {gas_eth:.6f} tip {tip:.6f} net {net:+.6f} (${net * usd:+.2f}, {pct:+.3f}%)")
        if pct >= MIN_PROFIT_PCT and net * usd >= MIN_PROFIT_USD and (best is None or net > best[0]):
            best = row
    return best, closest


def main():
    owner, dec, venues = setup()
    acct = None
    if (os.environ.get("AUTO_EXECUTE") or "").lower() == "true":
        pk = os.environ.get("PRIVATE_KEY") or getpass.getpass("Owner wallet private key (hidden): ")
        acct = Account.from_key(pk.strip())
        if acct.address.lower() != owner.lower():
            sys.exit(f"key {acct.address} is not the MultiTokenArb owner {owner}")
        log(f"LIVE from {acct.address} via {mw.SEND_RPC_URL}")
    else:
        log("DRY RUN: prints trades, sends nothing (AUTO_EXECUTE=true to send)")
    log(f"rule: net after gas and tip >= {MIN_PROFIT_PCT}% of loan and >= ${MIN_PROFIT_USD:g}; both directions; "
        f"sizes ${SIZES_USD}")
    chain_id = int(mw.rpc("eth_chainId", []), 16)
    last, day, lost, pending = 0, None, 0.0, None
    while True:
        try:
            bn = int(mw.rpc("eth_blockNumber", []), 16)
            if bn == last:
                time.sleep(POLL)
                continue
            last, tag, t0 = bn, hex(bn), time.time()
            head = mw.batch([("eth_getBlockByNumber", [tag, False]),
                             ("eth_call", [{"to": mw.UNI_V3_WBTC_WETH_005, "data": "0x" + mw.S_SLOT0}, tag]),
                             ("eth_call", [{"to": mw.UNI_V3_USDC_WETH_005, "data": "0x" + mw.S_SLOT0}, tag])])
            base = int(head[0]["result"]["baseFeePerGas"], 16)
            btc_eth, usd = mw.wbtc_in_eth(mw.sqrt_price(head[1])), mw.eth_usd(mw.sqrt_price(head[2]))
            if pending:
                rc = mw.rpc("eth_getTransactionReceipt", [pending[0]])
                if rc:
                    cost = int(rc["gasUsed"], 16) * int(rc["effectiveGasPrice"], 16) / 1e18
                    if rc["status"] != "0x1":
                        lost += cost * usd
                    log(f"tx {pending[0]} {'MINED OK' if rc['status'] == '0x1' else 'REVERTED'} gas ${cost * usd:.2f}; lost today ${lost:.2f}")
                    pending = None
                elif bn - pending[1] > mw.PENDING_BLOCKS:
                    log(f"tx {pending[0]} not mined after {mw.PENDING_BLOCKS} blocks; dropped")
                    pending = None
            eth_per = {ad.WETH: 1.0, **{t: 1 / usd for t in STABLES}, **{t: btc_eth for t in BTCS}}
            res = scan(tag, owner, dec, venues, usd, btc_eth, eth_per)
            gas_eth = GAS_GUESS * (base + mw.PRIORITY_WEI) / 1e18
            best, closest = pick(res, gas_eth, usd, eth_per, dec, f"#{bn}")
            ms = int((time.time() - t0) * 1000)
            if best is None:
                if bn % 25 == 0 and closest:
                    n, p, loan, amt, x, y = closest[:6]
                    log(f"#{bn} {len(res)} round trips in {ms} ms, none >= rule. closest: loan "
                        f"{amt / 10 ** dec[loan]:g} {loan} buy {x.where()} sell {y.where()} net {n:+.6f} ETH "
                        f"(${n * usd:+.2f}, {p:+.3f}%)")
                continue
            net, pct, loan, amt, x, y, steps, gas_eth, tip, loan_eth = best
            log(f"#{bn} TRADE loan {amt / 10 ** dec[loan]:g} {loan}: buy {x.where()} sell {y.where()} "
                f"net {net:+.6f} ETH (${net * usd:+.2f}) found in {ms} ms")
            if not acct:
                continue
            today = datetime.now(timezone.utc).date()
            if today != day:
                day, lost = today, 0.0
            if lost >= mw.DAILY_LOSS_CAP_USD or pending:
                continue
            unit = eth_per[loan] / 10 ** dec[loan]
            min_profit = int((loan_eth * MIN_PROFIT_PCT / 100 + gas_eth + tip) / unit)
            data = ad.go_data(loan, amt, steps, min_profit)
            try:
                gas = int(int(mw.rpc("eth_estimateGas", [{"from": acct.address, "to": MTA, "data": data}, tag]), 16) * 1.2)
            except Exception as e:
                log(f"estimateGas reverted, skipped: {e}")
                continue
            prio = mw.PRIORITY_WEI + int(tip * 1e18 / gas)
            nonce = int(mw.rpc("eth_getTransactionCount", [acct.address, "pending"]), 16)
            signed = acct.sign_transaction({"chainId": chain_id, "nonce": nonce, "to": MTA, "data": data, "value": 0,
                                            "gas": gas, "maxFeePerGas": base * 2 + prio,
                                            "maxPriorityFeePerGas": prio, "type": 2})
            h = mw.rpc("eth_sendRawTransaction", ["0x" + bytes(signed.raw_transaction).hex()], url=mw.SEND_RPC_URL)
            pending = (h, bn)
            log(f"SENT {h} minProfit {min_profit}")
        except KeyboardInterrupt:
            raise
        except Exception as e:
            log(f"error: {e}")
            time.sleep(1)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\nstopped")
