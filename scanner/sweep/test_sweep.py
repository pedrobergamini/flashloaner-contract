"""Offline tests for the wide sweep: decoding real snapshots and the watch loop against a fake RPC."""
import json
import subprocess
import sys
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import sweep  # noqa: E402

ETH = (HERE / "snapshots/ethereum-26645410.hex").read_text().strip()


class DecodeTests(unittest.TestCase):
    def test_ethereum_snapshot(self):
        cfg = sweep.load_chain("ethereum")
        head, routes = sweep.decode(cfg, ETH, sweep.all_pairs(cfg))
        self.assertEqual(head, {"block": 26645410, "pools": 394, "quotes": 1475, "routes": 10})
        best = routes[0]
        self.assertEqual((best.start, best.other), ("WETH", "weETH"))
        self.assertEqual(best.buy, "Uniswap V3 0.01%")
        self.assertEqual(best.sell, "Curve")
        self.assertLess(best.ppm, 0)  # nothing cleared costs in this snapshot
        self.assertEqual([r.ppm for r in routes], sorted((r.ppm for r in routes), reverse=True))

    def test_config_packing(self):
        for name in ("ethereum", "base"):
            cfg = sweep.load_chain(name)
            c = sweep.pack_config(cfg)
            self.assertEqual(c[0], len(cfg["tokens"]))
            dex_bytes = sum(1 + 20 + 1 + 3 * len(d[3]) for d in cfg["dexes"])
            self.assertEqual(len(c), 1 + 36 * len(cfg["tokens"]) + 1 + dex_bytes)
            data = sweep.encode_call(cfg, 0, 5, 5, 10)
            self.assertTrue(data.startswith("0x" + sweep.SELECTOR))
            self.assertEqual((len(data) - 10) % 64, 0)


class FakeRpc(BaseHTTPRequestHandler):
    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers["content-length"])))
        m = req["method"]
        if m == "eth_blockNumber":
            res = hex(26645410)
        elif m == "eth_gasPrice":
            res = hex(140_000_000)
        else:
            assert req["params"][2]  # the lens is sent as a state override
            body = bytes.fromhex(ETH)
            res = "0x" + (32).to_bytes(32, "big").hex() + len(body).to_bytes(32, "big").hex() + body.hex()
        out = json.dumps({"jsonrpc": "2.0", "id": req["id"], "result": res}).encode()
        self.send_response(200)
        self.send_header("content-length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def log_message(self, *a):
        pass


class LiveModeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.srv = HTTPServer(("127.0.0.1", 0), FakeRpc)
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()
        cls.url = f"http://127.0.0.1:{cls.srv.server_port}"

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()

    def test_one_sweep_prints_top_routes(self):
        out = subprocess.run([sys.executable, str(HERE / "sweep.py"), "--chain", "ethereum", "--rpc-url",
                              self.url, "--batch", "120"], capture_output=True, text=True, timeout=60)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("394 pools found", out.stdout)
        self.assertIn("1.5 WETH -> Uniswap V3 0.01%", out.stdout)

    def test_watch_alerts_only_above_threshold(self):
        def run(min_pct):
            p = subprocess.Popen([sys.executable, str(HERE / "sweep.py"), "--chain", "ethereum", "--rpc-url",
                                  self.url, "--batch", "120", "--watch", "--interval", "0.2", "--dry-alerts",
                                  "--min-net-pct", str(min_pct)], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                 text=True, cwd="/tmp")
            try:
                out, _ = p.communicate(timeout=3)
            except subprocess.TimeoutExpired:
                p.kill()
                out, _ = p.communicate()
            return out
        quiet = run(0.3)
        self.assertNotIn("ALERT", quiet)
        self.assertIn("hit rate 0/", quiet)
        loud = run(-1)  # every route clears -1%, so each sweep alerts
        self.assertIn("ALERT", loud)
        self.assertIn("Nothing was executed", loud)


if __name__ == "__main__":
    unittest.main()
