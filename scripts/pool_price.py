#!/usr/bin/env python3
"""Live price of Uniswap-V3-style WETH pools (Uniswap V3, Sushi V3, Slipstream-style CL pools).

Run:  python3 scripts/pool_price.py            (the two default pools, refreshes every block until Ctrl+C)
      python3 scripts/pool_price.py 0xPOOL ...  (any V3-style pool paired with WETH)
Uses RPC_URL if set, else https://ethereum-rpc.publicnode.com. Read-only: eth_call only, sends nothing.
"""
import json, os, sys, time, urllib.request

RPC = os.environ.get("RPC_URL") or "https://ethereum-rpc.publicnode.com"
WETH = "0xc02aaa39b223fe8d0a0e5c4f27ead9083c756cc2"
USDC = "0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48"
QUOTER = "0x61fFE014bA17989E743c5F6cB21bF9697530B21e"  # Uniswap QuoterV2
DEFAULT = ["0x6ab3bba2f41e7eaa262fa5a1a9b3932fa161526f", "0x4650ff4fe74407859219c8eb9ce5cffc91c7988d"]
LENS_ADDR = "0x00000000000000000000000000000000000f00d1"
# Runtime code of a tiny read-only quoter: it calls pool.swap() inside eth_call and reverts in the callback,
# so the pool itself reports what the swap would pay. It is never deployed; it only exists inside eth_call.
LENS_CODE = "0x608060405234801561000f575f80fd5b5060043610610034575f3560e01c80638fc440c114610038578063fa461e3314610061575b5f80fd5b61004b61004636600461033e565b610076565b60405161005891906103dd565b60405180910390f35b61007461006f36600461041f565b6102ea565b005b60606100838660026104af565b67ffffffffffffffff81111561009b5761009b6104cc565b6040519080825280602002602001820160405280156100c4578160200160208202803683370190505b5090505f5b868110156102df578787828181106100e3576100e36104e0565b90506020020160208101906100f891906104f4565b6001600160a01b031663128acb0830888885818110610119576101196104e0565b905060200201602081019061012e9190610521565b878786818110610140576101406104e0565b905060200201358a8a87818110610159576101596104e0565b905060200201602081019061016e9190610521565b61018c5773fffd8963efd1fc6a506488495d951d5263988d25610193565b6401000276a45b60405160e086901b6001600160e01b03191681526001600160a01b03948516600482015292151560248401526044830191909152909116606482015260a060848201525f60a482015260c40160408051808303815f875af1925050508015610218575060408051601f3d908101601f1916820190925261021591810190610540565b60015b6102d4573d808015610245576040519150601f19603f3d011682016040523d82523d5f602084013e61024a565b606091505b5080516040036102ce575f808280602001905181019061026a9190610540565b9092509050818561027c8660026104af565b8151811061028c5761028c6104e0565b602090810291909101015280856102a48660026104af565b6102af906001610562565b815181106102bf576102bf6104e0565b60200260200101818152505050505b506102d7565b50505b6001016100c9565b509695505050505050565b835f528260205260405ffd5b5f8083601f840112610306575f80fd5b50813567ffffffffffffffff81111561031d575f80fd5b6020830191508360208260051b8501011115610337575f80fd5b9250929050565b5f805f805f8060608789031215610353575f80fd5b863567ffffffffffffffff811115610369575f80fd5b61037589828a016102f6565b909750955050602087013567ffffffffffffffff811115610394575f80fd5b6103a089828a016102f6565b909550935050604087013567ffffffffffffffff8111156103bf575f80fd5b6103cb89828a016102f6565b979a9699509497509295939492505050565b602080825282518282018190525f918401906040840190835b818110156104145783518352602093840193909201916001016103f6565b509095945050505050565b5f805f8060608587031215610432575f80fd5b8435935060208501359250604085013567ffffffffffffffff811115610456575f80fd5b8501601f81018713610466575f80fd5b803567ffffffffffffffff81111561047c575f80fd5b87602082840101111561048d575f80fd5b949793965060200194505050565b634e487b7160e01b5f52601160045260245ffd5b80820281158282048414176104c6576104c661049b565b92915050565b634e487b7160e01b5f52604160045260245ffd5b634e487b7160e01b5f52603260045260245ffd5b5f60208284031215610504575f80fd5b81356001600160a01b038116811461051a575f80fd5b9392505050565b5f60208284031215610531575f80fd5b8135801515811461051a575f80fd5b5f8060408385031215610551575f80fd5b505080516020909101519092909150565b808201808211156104c6576104c661049b56fea2646970667358221220fe538daf2d50c136e15f48f3e3c1549c860db28b321edd9195f6720874ed786a64736f6c634300081a0033"
SIZE_USD = 1000

def rpc(method, params):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    req = urllib.request.Request(RPC, body, {"Content-Type": "application/json", "User-Agent": "pool-price"})
    out = json.load(urllib.request.urlopen(req, timeout=30))
    if "error" in out:
        raise RuntimeError(out["error"])
    return out["result"]

def call(to, data, block, override=None):
    p = [{"to": to, "data": data}, block]
    if override:
        p.append(override)
    return rpc("eth_call", p)

def w(n): return hex(n % (1 << 256))[2:].rjust(64, "0")
def ad(a): return a.lower().replace("0x", "").rjust(64, "0")
def words(h): h = h[2:]; return [int(h[i:i + 64], 16) for i in range(0, len(h), 64)]
def signed(x): return x - (1 << 256) if x >> 255 else x

def quoter(tin, tout, amt, fee, block):
    r = call(QUOTER, "0xc6a5026a" + ad(tin) + ad(tout) + w(amt) + w(fee) + w(0), block)
    return words(r)[0]

def lens(pool, zero_for_one, amt, block):
    n = 1
    data = ("0x8fc440c1" + w(0x60) + w(0x60 + 32 * (n + 1)) + w(0x60 + 64 * (n + 1))
            + w(n) + ad(pool) + w(n) + w(1 if zero_for_one else 0) + w(n) + w(amt))
    r = words(call(LENS_ADDR, data, block, {LENS_ADDR: {"code": LENS_CODE}}))
    return signed(r[2]), signed(r[3])  # amount0, amount1 (positive = paid into pool)

def pool_info(pool):
    t0 = "0x" + call(pool, "0x0dfe1681", "latest")[-40:]
    t1 = "0x" + call(pool, "0xd21220a7", "latest")[-40:]
    fee = words(call(pool, "0xddca3f43", "latest"))[0]
    d0 = words(call(t0, "0x313ce567", "latest"))[0]
    d1 = words(call(t1, "0x313ce567", "latest"))[0]
    if WETH not in (t0, t1):
        raise RuntimeError("not paired with WETH")
    return {"t0": t0, "t1": t1, "fee": fee, "d0": d0, "d1": d1}

def quote(pool, i, block, usd_weth):
    t0, t1, d0, d1 = i["t0"], i["t1"], i["d0"], i["d1"]
    other_is_0 = t1 == WETH
    od = d0 if other_is_0 else d1
    sq = words(call(pool, "0x3850c7bd", block))[0]
    p1per0 = (sq / 2**96) ** 2 * 10 ** (d0 - d1)
    mid = p1per0 if other_is_0 else 1 / p1per0  # WETH per 1 token
    sell_amt = int(SIZE_USD / (mid * usd_weth) * 10**od)
    a0, a1 = lens(pool, other_is_0, sell_amt, block)
    used = (a0 if other_is_0 else a1) / 10**od
    sp = (-(a1 if other_is_0 else a0) / 1e18) / used if used else 0
    buy_amt = int(SIZE_USD / usd_weth * 1e18)
    a0, a1 = lens(pool, not other_is_0, buy_amt, block)
    got = -(a0 if other_is_0 else a1) / 10**od
    bp = ((a1 if other_is_0 else a0) / 1e18) / got if got else 0
    return mid, bp, sp, used * 10**od < sell_amt

def main():
    pools = [p.lower() for p in sys.argv[1:]] or DEFAULT
    infos = {}
    for n, pool in enumerate(pools, 1):
        try:
            infos[pool] = pool_info(pool)
            i = infos[pool]
            other = i["t0"] if i["t1"] == WETH else i["t1"]
            print(f"P{n} = {pool}")
            print(f"     token {other}, fee {i['fee'] / 10000:g}%")
        except Exception as e:
            print(f"P{n} = {pool}: skipped ({e})")
    print("prices in $ per 1 token (buy/sell = real $1K swap quote). Ctrl+C to stop.")
    last = None
    while True:
        try:
            block = rpc("eth_blockNumber", [])
            if block != last:
                last = block
                usd_weth = quoter(WETH, USDC, 10**18, 500, block) / 1e6
                stamp = time.strftime("%H:%M:%S")
                print(f"{stamp} block {int(block, 16):,}  WETH ${usd_weth:,.2f}")
                for n, pool in enumerate(pools, 1):
                    if pool not in infos:
                        continue
                    try:
                        mid, bp, sp, part = quote(pool, infos[pool], block, usd_weth)
                        print(f"  P{n} pool ${mid * usd_weth:,.0f}  buy ${bp * usd_weth:,.0f}  "
                              f"sell ${sp * usd_weth:,.0f}" + ("  (sell partial)" if part else ""))
                    except Exception as e:
                        print(f"  P{n} quote failed: {e}")
            time.sleep(3)
        except KeyboardInterrupt:
            return
        except Exception as e:
            print("rpc error:", e)
            time.sleep(5)

if __name__ == "__main__":
    main()
