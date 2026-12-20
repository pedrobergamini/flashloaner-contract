"""Offline checks for watch.py using the committed snapshot. Run:
python3 -m unittest scanner/base/test_watch.py
"""

import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import base_scan as bs  # noqa: E402
import watch  # noqa: E402

SNAP = json.loads((HERE / "snapshots" / "base-71305916.json").read_text())


def evaluation(cfg):
    header, pools = bs.decode(bytes.fromhex(SNAP["eth_call_result"][2:]))
    return bs.evaluate(header, pools, int(SNAP["eth_gasPrice"], 16), cfg)


class WatchRecord(unittest.TestCase):
    def make(self, **envs):
        self.tmp = tempfile.TemporaryDirectory()
        env = {"RPC_URL": "http://unused", "LOG_DIR": self.tmp.name, "TELEGRAM_BOT_TOKEN": "",
               "DISCORD_WEBHOOK_URL": "", **envs}
        self._old = {k: os.environ.get(k) for k in env}
        os.environ.update(env)
        w = watch.Watcher(SimpleNamespace(dry_alerts=True))
        self.sent = []
        w.alerter.send = self.sent.append
        return w

    def tearDown(self):
        for k, v in self._old.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        self.tmp.cleanup()

    def test_no_alert_at_real_thresholds(self):
        w = self.make()
        hits = w.record(evaluation(w.cfg), int(SNAP["eth_gasPrice"], 16))
        self.assertEqual(hits, [])
        self.assertEqual(self.sent, [])
        st = json.loads((Path(self.tmp.name) / "stats.json").read_text())
        self.assertEqual((st["scans"], st["scans_with_opportunity"]), (1, 0))
        self.assertEqual(st["pairs"]["cbBTC/USDC"]["fee_positive_scans"], 1)

    def test_alert_once_per_episode_and_close(self):
        w = self.make(MIN_NET_PCT="-5", MIN_NET_USD="-100")
        ev = evaluation(w.cfg)
        gp = int(SNAP["eth_gasPrice"], 16)
        first = w.record(ev, gp)
        self.assertEqual(len(first), 5)
        self.assertEqual(len(self.sent), 5)
        ev.header["block"] += 1
        w.record(ev, gp)  # same routes still open: no new alerts
        self.assertEqual(len(self.sent), 5)
        w.cfg.min_net_pct = 0.3  # routes close
        w.min_net_usd = 1
        ev.header["block"] += 1
        w.record(ev, gp)
        st = json.loads((Path(self.tmp.name) / "stats.json").read_text())
        self.assertEqual(st["episodes"], 5)
        self.assertEqual(st["pairs"]["WETH/USDC"]["longest_episode_blocks"], 2)
        self.assertEqual(st["scans_with_opportunity"], 2)
        opps = (Path(self.tmp.name) / "opportunities.jsonl").read_text().splitlines()
        self.assertEqual(len(opps), 10)
        self.assertIn("0x72ab388e2e2f6facef59e3c3fa2c4e29011c2d38", self.sent[0])


if __name__ == "__main__":
    unittest.main()
