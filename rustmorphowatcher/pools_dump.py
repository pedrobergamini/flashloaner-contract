"""Write every pool for every pair to pools.json for the Rust bot (MULTI_POOLS_FILE=pools.json).

Uses the tested finder in scripts/alldex.py: Uni V2/V3/V4, Sushi V2/V3, Pancake V2/V3, Curve, Fluid,
Ekubo, and the Balancer pools you list. Read-only: it only makes eth_call requests.

    RPC_URL=https://... python3 pools_dump.py            # pairs from alldex.PAIRS
    ALLDEX_DIR=../scripts  OUT=pools.json                 # optional
"""
import json, os, sys, urllib.request

here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.environ.get("ALLDEX_DIR") or os.path.join(here, "..", "scripts"))
import alldex  # noqa: E402

RPC = os.environ.get("RPC_URL") or sys.exit("Set RPC_URL first.")
CHUNK = int(os.environ.get("RPC_BATCH", "40"))


def batch(calls):
    out = []
    for i in range(0, len(calls), CHUNK):
        part = calls[i:i + CHUNK]
        body = json.dumps([{"jsonrpc": "2.0", "id": n, "method": m, "params": p} for n, (m, p) in enumerate(part)]).encode()
        req = urllib.request.Request(RPC, body, {"content-type": "application/json", "user-agent": "arbrun-pools"})
        res = json.load(urllib.request.urlopen(req, timeout=60))
        if isinstance(res, dict):
            raise RuntimeError(f"RPC error: {res}")
        res.sort(key=lambda r: r.get("id", 0))
        out.extend(res)
    return out


def main():
    pools = []
    for a, b in alldex.PAIRS:
        vs = alldex.discover(batch, a, b, log=lambda *x: print(*x, file=sys.stderr))
        print(f"{a[:8]}../{b[:8]}..: {len(vs)} pools: {', '.join(v.name for v in vs)}", file=sys.stderr)
        for v in vs:
            pools.append({"a": v.a, "b": v.b, "name": v.name, "dex": v.dex, "pool": v.pool,
                          "config": "0x" + v.config.hex(), "native": v.native})
    out = os.environ.get("OUT") or os.path.join(here, "pools.json")
    with open(out, "w") as f:
        json.dump(pools, f, indent=1)
    print(f"wrote {len(pools)} pools to {out}", file=sys.stderr)


if __name__ == "__main__":
    main()
