#!/usr/bin/env python3
"""Watcher bot for the deployed WbtcWethTwoPoolArb contract.

Every new block it asks the two pools themselves what the trade pays:
  POOL_A 0x6Ab3bba2F41e7eAA262fa5A1A9b3932fA161526F  (Uniswap V3 WBTC/WETH 1%)   buy WBTC with WETH
  POOL_B 0x4650FF4fE74407859219C8eB9Ce5cffC91C7988D  (V3-style WBTC/WETH 0.0296%) sell WBTC for WETH
If, at the same block, the WBTC bought on A covers the WBTC loan, the WETH from B covers the WETH loan,
and what is left over is worth more than gas, it calls go(wbtc, weth, 0, 0) on your contract.

Run:   pip install eth-account
       export RPC_URL=https://...           (your node)
       python3 scripts/arb_bot.py           (watch only, sends nothing)
       python3 scripts/arb_bot.py --live    (asks for the private key, then fires when profitable)
Key: PRIVATE_KEY env var or typed at the prompt. It is never written to disk.
Pair 2 (WBTC/cbBTC, Fluid vs Uniswap V4 0.005%, both directions): set CB_CONTRACT to your deployed
WbtcCbbtcArb to let it fire; CB_SIZES_USD default 10000,100000,1000000,5000000.
Optional env: CONTRACT, SIZES_USD (default 1000,5000,10000,20000,50000), MIN_PROFIT_USD (default 0),
              PRIORITY_GWEI (default 2), SEND_URL (default Flashbots Protect fast; reverted trades there
              are not mined, so a miss costs no gas).
"""
import getpass, json, os, sys, time, urllib.request

RPC = os.environ.get("RPC_URL") or "https://ethereum-rpc.publicnode.com"
SEND_URL = os.environ.get("SEND_URL") or "https://rpc.flashbots.net/fast"
CONTRACT = os.environ.get("CONTRACT") or "0x0a8f0C85D54816349f17E5e65A5D4E7C3afe3F58"
POOL_A = "0x6ab3bba2f41e7eaa262fa5a1a9b3932fa161526f"
POOL_B = "0x4650ff4fe74407859219c8eb9ce5cffc91c7988d"
WETH = "0xc02aaa39b223fe8d0a0e5c4f27ead9083c756cc2"
USDC = "0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48"
QUOTER = "0x61fFE014bA17989E743c5F6cB21bF9697530B21e"
GO = "0xca46b9ef"      # go(uint256,uint256,uint256,uint256)
OWNER = "0x8da5cb5b"   # owner()
LENS_ADDR = "0x00000000000000000000000000000000000f00d1"
LENS_CODE = "0x608060405234801561000f575f80fd5b5060043610610034575f3560e01c80638fc440c114610038578063fa461e3314610061575b5f80fd5b61004b61004636600461033e565b610076565b60405161005891906103dd565b60405180910390f35b61007461006f36600461041f565b6102ea565b005b60606100838660026104af565b67ffffffffffffffff81111561009b5761009b6104cc565b6040519080825280602002602001820160405280156100c4578160200160208202803683370190505b5090505f5b868110156102df578787828181106100e3576100e36104e0565b90506020020160208101906100f891906104f4565b6001600160a01b031663128acb0830888885818110610119576101196104e0565b905060200201602081019061012e9190610521565b878786818110610140576101406104e0565b905060200201358a8a87818110610159576101596104e0565b905060200201602081019061016e9190610521565b61018c5773fffd8963efd1fc6a506488495d951d5263988d25610193565b6401000276a45b60405160e086901b6001600160e01b03191681526001600160a01b03948516600482015292151560248401526044830191909152909116606482015260a060848201525f60a482015260c40160408051808303815f875af1925050508015610218575060408051601f3d908101601f1916820190925261021591810190610540565b60015b6102d4573d808015610245576040519150601f19603f3d011682016040523d82523d5f602084013e61024a565b606091505b5080516040036102ce575f808280602001905181019061026a9190610540565b9092509050818561027c8660026104af565b8151811061028c5761028c6104e0565b602090810291909101015280856102a48660026104af565b6102af906001610562565b815181106102bf576102bf6104e0565b60200260200101818152505050505b506102d7565b50505b6001016100c9565b509695505050505050565b835f528260205260405ffd5b5f8083601f840112610306575f80fd5b50813567ffffffffffffffff81111561031d575f80fd5b6020830191508360208260051b8501011115610337575f80fd5b9250929050565b5f805f805f8060608789031215610353575f80fd5b863567ffffffffffffffff811115610369575f80fd5b61037589828a016102f6565b909750955050602087013567ffffffffffffffff811115610394575f80fd5b6103a089828a016102f6565b909550935050604087013567ffffffffffffffff8111156103bf575f80fd5b6103cb89828a016102f6565b979a9699509497509295939492505050565b602080825282518282018190525f918401906040840190835b818110156104145783518352602093840193909201916001016103f6565b509095945050505050565b5f805f8060608587031215610432575f80fd5b8435935060208501359250604085013567ffffffffffffffff811115610456575f80fd5b8501601f81018713610466575f80fd5b803567ffffffffffffffff81111561047c575f80fd5b87602082840101111561048d575f80fd5b949793965060200194505050565b634e487b7160e01b5f52601160045260245ffd5b80820281158282048414176104c6576104c661049b565b92915050565b634e487b7160e01b5f52604160045260245ffd5b634e487b7160e01b5f52603260045260245ffd5b5f60208284031215610504575f80fd5b81356001600160a01b038116811461051a575f80fd5b9392505050565b5f60208284031215610531575f80fd5b8135801515811461051a575f80fd5b5f8060408385031215610551575f80fd5b505080516020909101519092909150565b808201808211156104c6576104c661049b56fea2646970667358221220fe538daf2d50c136e15f48f3e3c1549c860db28b321edd9195f6720874ed786a64736f6c634300081a0033"
SIZES_USD = [float(x) for x in (os.environ.get("SIZES_USD") or "1000,5000,10000,20000,50000").split(",")]
MIN_PROFIT_USD = float(os.environ.get("MIN_PROFIT_USD") or 0)
PRIORITY_WEI = int(float(os.environ.get("PRIORITY_GWEI") or 2) * 1e9)
GAS_FALLBACK = 450_000

# Pair 2: WBTC/cbBTC, Fluid pool vs Uniswap V4 0.005%. Both directions. Contract = WbtcCbbtcArb.sol.
CBBTC = "0xcbb7c0000ab88b473b1f5afd9ef808440eed33bf"
WBTC = "0x2260fac5e5542a773aa44fbcfedf7c193bc2c599"
FLUID_POOL = "0x3c0441b42195f4ad6aa9a0978e06096ea616cda7"   # token0 WBTC, token1 cbBTC
V4_QUOTER = "0x52f0e24d1c21c8a0cb1e5a5dd6198556bd9e1203"
V4_POOL_ID = "0xbf8fc52a30d6500e86c681f082d3524e35fb4ceb21ded8c13c6ce3968690adc6"  # fee 0.005%, spacing 1, no hooks
CB_CONTRACT = os.environ.get("CB_CONTRACT")  # your deployed WbtcCbbtcArb; unset = watch this pair only
CB_SIZES_USD = [float(x) for x in (os.environ.get("CB_SIZES_USD") or "10000,100000,1000000,5000000").split(",")]
CB_GO = "0xd81039c9"  # go(uint256,bool,uint256)
DEAD = "0x000000000000000000000000000000000000dEaD"

def post(url, method, params):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    req = urllib.request.Request(url, body, {"Content-Type": "application/json", "User-Agent": "arb-bot"})
    out = json.load(urllib.request.urlopen(req, timeout=20))
    if "error" in out:
        raise RuntimeError(out["error"])
    return out["result"]

def rpc(method, params): return post(RPC, method, params)
def w(n): return hex(n % (1 << 256))[2:].rjust(64, "0")
def ad(a): return a.lower().replace("0x", "").rjust(64, "0")
def words(h): h = h[2:]; return [int(h[i:i + 64], 16) for i in range(0, len(h), 64)]
def signed(x): return x - (1 << 256) if x >> 255 else x

def call(to, data, block, override=None, frm=None):
    tx = {"to": to, "data": data}
    if frm:
        tx["from"] = frm
    p = [tx, block] + ([override] if override else [])
    return rpc("eth_call", p)

def swap_quote(pool, zero_for_one, amt, block):
    """What the pool itself pays for an exact-in swap. Returns (amount0, amount1), positive = paid in."""
    data = ("0x8fc440c1" + w(0x60) + w(0x60 + 64) + w(0x60 + 128)
            + w(1) + ad(pool) + w(1) + w(1 if zero_for_one else 0) + w(1) + w(amt))
    r = words(call(LENS_ADDR, data, block, {LENS_ADDR: {"code": LENS_CODE}}))
    return signed(r[2]), signed(r[3])

def go_data(wbtc, weth): return GO + w(wbtc) + w(weth) + w(0) + w(0)

def check(size_usd, usd_weth, weth_per_btc, block):
    wbtc = int(size_usd / (weth_per_btc * usd_weth) * 1e8)
    # leg 2: sell the borrowed WBTC on POOL_B (WBTC in, WETH out)
    a0, a1 = swap_quote(POOL_B, True, wbtc, block)
    if a0 < wbtc:
        return None  # POOL_B can't take it all
    weth = -a1  # borrow exactly the WETH that leg 2 pays back
    # leg 1: buy WBTC on POOL_A with the borrowed WETH (WETH in, WBTC out)
    a0, a1 = swap_quote(POOL_A, False, weth, block)
    if a1 < weth:
        return None  # POOL_A can't take it all
    got_wbtc = -a0
    left_wbtc = got_wbtc - wbtc
    return wbtc, weth, left_wbtc, left_wbtc / 1e8 * weth_per_btc * usd_weth

def fluid_quote(wbtc_to_cbbtc, amt, block):
    """Fluid's own quote: called from 0x...dEaD it reverts with FluidDexSwapResult(amountOut)."""
    data = "0x2668dfaa" + w(1 if wbtc_to_cbbtc else 0) + w(amt) + w(0) + ad(DEAD)
    try:
        rpc("eth_call", [{"from": DEAD, "to": FLUID_POOL, "data": data}, block])
    except RuntimeError as e:
        err = e.args[0] if e.args else {}
        d = err.get("data") if isinstance(err, dict) else None
        if isinstance(d, dict):
            d = d.get("data")
        if isinstance(d, str) and d.startswith("0xb3bfda99"):
            return int(d[10:74], 16)
    return None

def v4_quote(wbtc_to_cbbtc, amt, block):
    data = ("0xaa9d21cb" + w(32) + ad(WBTC) + ad(CBBTC) + w(50) + w(1) + w(0)
            + w(1 if wbtc_to_cbbtc else 0) + w(amt) + w(0x100) + w(0))
    try:
        return words(call(V4_QUOTER, data, block))[0]
    except Exception:
        return None

def check_cb(size_usd, usd_btc, v4_first, block):
    wbtc = int(size_usd / usd_btc * 1e8)
    if v4_first:   # buy cbBTC on Uniswap V4, sell it on Fluid
        cb = v4_quote(True, wbtc, block)
        back = fluid_quote(False, cb, block) if cb else None
    else:          # buy cbBTC on Fluid, sell it on Uniswap V4
        cb = fluid_quote(True, wbtc, block)
        back = v4_quote(False, cb, block) if cb else None
    if not back:
        return None
    left = back - wbtc
    return wbtc, left, left / 1e8 * usd_btc

def main():
    live = "--live" in sys.argv
    acct = None
    if live:
        from eth_account import Account
        key = os.environ.get("PRIVATE_KEY") or getpass.getpass("Private key (hidden): ")
        acct = Account.from_key(key.strip())
        del key
        owner = "0x" + call(CONTRACT, OWNER, "latest")[-40:]
        if owner.lower() != acct.address.lower():
            sys.exit(f"Key is {acct.address} but the contract owner is {owner}. Stopping.")
        print(f"LIVE. Wallet {acct.address}, contract {CONTRACT}")
    else:
        print("WATCH ONLY (nothing is sent). Add --live to fire.")
    print("POOL_A", POOL_A, "Uniswap V3 1% (buy WBTC)")
    print("POOL_B", POOL_B, "0.0296% (sell WBTC)")
    print("FLUID ", FLUID_POOL, "WBTC/cbBTC")
    print("UNI V4", V4_POOL_ID, "WBTC/cbBTC 0.005%")
    if not CB_CONTRACT:
        print("CB_CONTRACT not set: WBTC/cbBTC is watched but never fired.")
    last, pending = None, None
    while True:
        try:
            head = rpc("eth_blockNumber", [])
            if head == last:
                time.sleep(0.5)
                continue
            last = head
            n = int(head, 16)
            if pending and pending[0] >= n:
                continue
            blk = rpc("eth_getBlockByNumber", [head, False])
            base = int(blk["baseFeePerGas"], 16)
            usd_weth = words(call(QUOTER, "0xc6a5026a" + ad(WETH) + ad(USDC) + w(10**18) + w(500) + w(0), head))[0] / 1e6
            sq = words(call(POOL_B, "0x3850c7bd", head))[0]
            weth_per_btc = (sq / 2**96) ** 2 * 1e-10
            usd_btc = weth_per_btc * usd_weth
            stamp = time.strftime("%H:%M:%S")
            print(f"{stamp} block {n:,}  BTC ${usd_btc:,.0f}  WETH ${usd_weth:,.0f}")
            cands = []  # (label, contract, calldata, left_usd)

            best = None
            for s in SIZES_USD:
                r = check(s, usd_weth, weth_per_btc, head)
                if r and (best is None or r[3] > best[3]):
                    best = r
            if best:
                wbtc, weth, left, left_usd = best
                print(f"  WBTC/WETH buy 526F sell 988D  ${wbtc / 1e8 * usd_btc:,.0f}: left ${left_usd:,.2f}")
                cands.append((f"WBTC/WETH go({wbtc}, {weth}, 0, 0)", CONTRACT, go_data(wbtc, weth), left_usd))
            else:
                print("  WBTC/WETH: pools can't fill any size")

            for v4_first, name in ((False, "buy Fluid, sell Uni V4"), (True, "buy Uni V4, sell Fluid")):
                best = None
                for s in CB_SIZES_USD:
                    r = check_cb(s, usd_btc, v4_first, head)
                    if r and (best is None or r[2] > best[2]):
                        best = r
                if not best:
                    print(f"  WBTC/cbBTC {name}: no quote")
                    continue
                wbtc, left, left_usd = best
                print(f"  WBTC/cbBTC {name}  ${wbtc / 1e8 * usd_btc:,.0f}: left ${left_usd:,.2f}")
                if CB_CONTRACT:
                    cands.append((f"WBTC/cbBTC {name} go({wbtc}, {str(v4_first).lower()}, 0)", CB_CONTRACT,
                                  CB_GO + w(wbtc) + w(1 if v4_first else 0) + w(0), left_usd))

            gas_guess = GAS_FALLBACK * (base + PRIORITY_WEI) / 1e18 * usd_weth
            cands = [c for c in cands if c[3] - gas_guess > MIN_PROFIT_USD]
            cands.sort(key=lambda c: -c[3])
            for label, to, data, left_usd in cands:
                frm = acct.address if acct else "0x6c24ca800ACB9A761887d2e6a17f261231793a2F"
                try:
                    gas = int(rpc("eth_estimateGas", [{"from": frm, "to": to, "data": data}, head]), 16)
                except Exception as e:
                    print(f"   {label}: contract says no: {e}")
                    continue
                gas_usd = gas * (base + PRIORITY_WEI) / 1e18 * usd_weth
                if left_usd - gas_usd <= MIN_PROFIT_USD:
                    continue
                print(f"   PROFIT ${left_usd - gas_usd:,.2f} after gas: {label}")
                if not live:
                    print("   (watch only, not sent)")
                    break
                tx = {"chainId": 1, "type": 2, "to": to, "data": data, "value": 0,
                      "gas": int(gas * 1.25), "maxPriorityFeePerGas": PRIORITY_WEI,
                      "maxFeePerGas": base * 2 + PRIORITY_WEI,
                      "nonce": int(rpc("eth_getTransactionCount", [acct.address, "pending"]), 16)}
                st = acct.sign_transaction(tx)
                raw = getattr(st, "raw_transaction", None) or st.rawTransaction
                raw = raw.hex()
                raw = raw if raw.startswith("0x") else "0x" + raw
                h = post(SEND_URL, "eth_sendRawTransaction", [raw])
                print(f"   SENT {h}")
                pending = (n + 2, h)
                break
        except KeyboardInterrupt:
            return
        except Exception as e:
            print("error:", e)
            time.sleep(2)

if __name__ == "__main__":
    main()
