#!/usr/bin/env python3
"""Live Base gap watcher. Read-only: it never signs, sends or deploys anything.

Every new Base block it runs the same single `eth_call` as base_scan.py (pinned to that block)
and checks every pair for a route between non-thin pools that is still profitable after both
swap fees, the flash loan fee, price impact and gas. Then it:

  * appends one compact line per scan to  <LOG_DIR>/scans-YYYY-MM-DD.jsonl
  * appends every profitable route to     <LOG_DIR>/opportunities.jsonl
  * keeps running hit-rate counters in    <LOG_DIR>/stats.json
  * sends a Telegram and/or Discord alert when a route opens (once per route per cooldown)
    and posts a daily hit-rate summary at 00:00 UTC.

Configuration is by environment variable (see scanner/base/watch.env.example):
  RPC_URL                 Base RPC (required). Keep it out of the repo.
  TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID    optional Telegram alerts
  DISCORD_WEBHOOK_URL                     optional Discord alerts
  POLL_SECONDS=1          how often to look for a new block (Base makes one every 2 s)
  BLOCK_STRIDE=1          scan every Nth block (raise it to save RPC credits)
  SIZES=250,500,1000,2500,5000,10000,25000   trade sizes tried, USD
  MAX_POSITION_USD=       drop sizes above this (CLAUDE.md: max 5% of capital)
  MIN_NET_PCT=0.3         net profit floor after every cost, % of size
  MIN_NET_USD=1           and in dollars
  THIN_USD=100000  OFF_MARKET_PCT=2  GAS_UNITS=350000  FLASH_FEE_BPS=5
  ALERT_COOLDOWN_SECONDS=300   LOG_DIR=./watch-logs   DAILY_SUMMARY=1

Usage:
  python3 scanner/base/watch.py                 # run forever
  python3 scanner/base/watch.py --once          # one scan, print, exit
  python3 scanner/base/watch.py --test-alert    # send a test message to the configured channels
  python3 scanner/base/watch.py --stats         # print the hit rate so far
"""

from __future__ import annotations

import argparse
import json
import os
import signal
import sys
import time
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import base_scan as bs  # noqa: E402


def env(name, default=None, cast=str):
    v = os.environ.get(name)
    return default if v in (None, "") else cast(v)


def now_utc():
    return datetime.now(timezone.utc)


def log(msg):
    print(f"{now_utc():%Y-%m-%d %H:%M:%S}Z {msg}", flush=True)


# ---------------------------------------------------------------- alerts
class Alerter:
    def __init__(self, dry=False):
        self.tg_token = env("TELEGRAM_BOT_TOKEN")
        self.tg_chat = env("TELEGRAM_CHAT_ID")
        self.discord = env("DISCORD_WEBHOOK_URL")
        self.dry = dry

    @property
    def channels(self):
        out = []
        if self.tg_token and self.tg_chat:
            out.append("telegram")
        if self.discord:
            out.append("discord")
        return out

    def send(self, text: str):
        if self.dry or not self.channels:
            log("ALERT (no channel configured):\n" + text)
            return
        if self.tg_token and self.tg_chat:
            self._post(f"https://api.telegram.org/bot{self.tg_token}/sendMessage",
                       {"chat_id": self.tg_chat, "text": text, "disable_web_page_preview": True})
        if self.discord:
            self._post(self.discord, {"content": text[:1990]})

    @staticmethod
    def _post(url, payload):
        req = urllib.request.Request(url, json.dumps(payload).encode(),
                                     {"content-type": "application/json", "user-agent": "base-watch"})
        try:
            with urllib.request.urlopen(req, timeout=15) as r:
                r.read()
        except Exception as e:  # an alert failure must never stop the watcher
            host = urllib.parse.urlparse(url).hostname
            log(f"alert to {host} failed: {e}")


# ---------------------------------------------------------------- stats
class Stats:
    def __init__(self, path: Path):
        self.path = path
        self.d = json.loads(path.read_text()) if path.exists() else {
            "since": now_utc().isoformat(timespec="seconds"),
            "scans": 0, "blocks_skipped": 0, "rpc_errors": 0,
            "scans_with_opportunity": 0, "episodes": 0,
            "pairs": {},  # pair -> counters
            "days": {},  # YYYY-MM-DD -> {scans, scans_with_opportunity, episodes, best_net_usd}
        }

    def pair(self, name):
        return self.d["pairs"].setdefault(name, {
            "scans": 0, "profitable_scans": 0, "fee_positive_scans": 0,
            "episodes": 0, "longest_episode_blocks": 0, "best_net_usd": None, "best_block": None})

    def day(self, key):
        return self.d["days"].setdefault(key, {"scans": 0, "scans_with_opportunity": 0,
                                               "episodes": 0, "best_net_usd": None})

    def save(self):
        tmp = self.path.with_suffix(".tmp")
        tmp.write_text(json.dumps(self.d, indent=1))
        tmp.replace(self.path)

    def summary(self, day_key=None) -> str:
        d = self.d
        lines = []
        if day_key and day_key in d["days"]:
            x = d["days"][day_key]
            rate = x["scans_with_opportunity"] / x["scans"] * 100 if x["scans"] else 0
            best = "none" if x["best_net_usd"] is None else f"${x['best_net_usd']:,.2f}"
            lines.append(f"Base watcher, {day_key} UTC: {x['scans']:,} blocks scanned, "
                         f"{x['scans_with_opportunity']:,} with a profitable route ({rate:.3f}%), "
                         f"{x['episodes']} separate openings, best {best}.")
        rate = d["scans_with_opportunity"] / d["scans"] * 100 if d["scans"] else 0
        lines.append(f"Since {d['since']}: {d['scans']:,} blocks scanned, {d['blocks_skipped']:,} skipped, "
                     f"hit rate {rate:.3f}%, {d['episodes']} openings, {d['rpc_errors']} RPC errors.")
        for name, p in sorted(d["pairs"].items()):
            pr = p["profitable_scans"] / p["scans"] * 100 if p["scans"] else 0
            fp = p["fee_positive_scans"] / p["scans"] * 100 if p["scans"] else 0
            best = "-" if p["best_net_usd"] is None else f"${p['best_net_usd']:,.2f} @ {p['best_block']}"
            lines.append(f"  {name}: profitable {pr:.3f}% of blocks, gap beats fees {fp:.2f}%, "
                         f"{p['episodes']} openings (longest {p['longest_episode_blocks']} blocks), "
                         f"best {best}")
        return "\n".join(lines)


# ---------------------------------------------------------------- watcher
def pool_ref(p):
    return {"pool": p.label, "address": p.address, "fee_pct": p.fee_pips / 1e4,
            "price": p.price, "tvl_usd": round(p.tvl_usd)}


class Watcher:
    def __init__(self, args):
        self.rpc_url = env("RPC_URL")
        if not self.rpc_url:
            sys.exit("Set RPC_URL to a Base RPC endpoint (in the environment or the env file).")
        sizes = [float(x) for x in env("SIZES", "250,500,1000,2500,5000,10000,25000").split(",")]
        cap = env("MAX_POSITION_USD", None, float)
        if cap:
            sizes = [s for s in sizes if s <= cap] or [cap]
        self.cfg = bs.Config(tuple(sizes), env("THIN_USD", 100_000, float),
                             env("OFF_MARKET_PCT", 2.0, float), env("GAS_UNITS", 350_000, int),
                             env("FLASH_FEE_BPS", 5.0, float), env("MIN_NET_PCT", 0.3, float))
        self.min_net_usd = env("MIN_NET_USD", 1.0, float)
        self.poll = env("POLL_SECONDS", 1.0, float)
        self.stride = max(1, env("BLOCK_STRIDE", 1, int))
        self.cooldown = env("ALERT_COOLDOWN_SECONDS", 300, float)
        self.daily = env("DAILY_SUMMARY", "1") not in ("0", "false", "no")
        self.logdir = Path(env("LOG_DIR", "./watch-logs"))
        self.logdir.mkdir(parents=True, exist_ok=True)
        self.stats = Stats(self.logdir / "stats.json")
        self.alerter = Alerter(dry=args.dry_alerts)
        self.initcode = "0x" + bs.INITCODE_FILE.read_text().strip().removeprefix("0x")
        self.last_block = None
        self.open_routes = {}  # route key -> {"start": block, "last": block}
        self.last_alert = {}  # route key -> unix time
        self.day_key = now_utc().strftime("%Y-%m-%d")
        self.fail_streak = 0
        self.stop = False

    # one block --------------------------------------------------------------
    def scan_block(self, block: int):
        raw = bs.rpc(self.rpc_url, "eth_call", [{"data": self.initcode}, hex(block)])
        gas_price = int(bs.rpc(self.rpc_url, "eth_gasPrice", []), 16)
        header, pools = bs.decode(bytes.fromhex(raw[2:]))
        return bs.evaluate(header, pools, gas_price, self.cfg), gas_price

    def passes(self, r):
        return (r.best_net_usd is not None and r.best_net_usd >= self.min_net_usd
                and r.best_net_pct >= self.cfg.min_net_pct)

    def record(self, ev: bs.Evaluation, gas_price: int):
        block, ts = ev.header["block"], ev.header["timestamp"]
        st, day = self.stats.d, self.stats.day(self.day_key)
        st["scans"] += 1
        day["scans"] += 1
        line = {"block": block, "ts": ts, "eth_usd": round(ev.usd.get("WETH", 0), 2),
                "gas_usd": round(ev.gas_usd, 5), "gas_price_wei": gas_price, "pairs": {}}
        hits, still_open = [], set()
        for r in ev.pairs:
            name = "/".join(r.pair)
            pc = self.stats.pair(name)
            pc["scans"] += 1
            if r.net_fees_deep is not None and r.net_fees_deep > 0:
                pc["fee_positive_scans"] += 1
            entry = {}
            if r.gross_deep is not None:
                entry.update(gap=round(r.gross_deep, 4), gap_net_fees=round(r.net_fees_deep, 4))
            if r.best_net_usd is not None:
                entry.update(net_usd=round(r.best_net_usd, 2), net_pct=round(r.best_net_pct, 4),
                             size=r.best_size, buy=r.best_buy.label, sell=r.best_sell.label)
                if pc["best_net_usd"] is None or r.best_net_usd > pc["best_net_usd"]:
                    pc["best_net_usd"], pc["best_block"] = round(r.best_net_usd, 2), block
            line["pairs"][name] = entry
            if self.passes(r):
                pc["profitable_scans"] += 1
                key = f"{name}|{r.best_buy.address}|{r.best_sell.address}"
                still_open.add(key)
                hits.append((key, r))
                if day["best_net_usd"] is None or r.best_net_usd > day["best_net_usd"]:
                    day["best_net_usd"] = round(r.best_net_usd, 2)

        if hits:
            st["scans_with_opportunity"] += 1
            day["scans_with_opportunity"] += 1
        with open(self.logdir / f"scans-{self.day_key}.jsonl", "a") as f:
            f.write(json.dumps(line, separators=(",", ":")) + "\n")

        for key, r in hits:
            name = "/".join(r.pair)
            new = key not in self.open_routes
            if new:
                self.open_routes[key] = {"start": block, "last": block}
                st["episodes"] += 1
                day["episodes"] += 1
                self.stats.pair(name)["episodes"] += 1
            else:
                self.open_routes[key]["last"] = block
            opp = {"block": block, "ts": ts, "pair": name, "new_episode": new,
                   "size_usd": r.best_size, "net_usd": round(r.best_net_usd, 4),
                   "net_pct": round(r.best_net_pct, 4),
                   "route_gap_pct": round((r.best_sell.price / r.best_buy.price - 1) * 100, 4),
                   "impact_exact": r.best_in_tick, "gas_usd": round(ev.gas_usd, 5),
                   "flash_fee_bps": self.cfg.flash_fee_bps,
                   "buy": pool_ref(r.best_buy), "sell": pool_ref(r.best_sell)}
            with open(self.logdir / "opportunities.jsonl", "a") as f:
                f.write(json.dumps(opp) + "\n")
            if new and time.time() - self.last_alert.get(key, 0) >= self.cooldown:
                self.last_alert[key] = time.time()
                self.alerter.send(self.alert_text(r, ev))

        for key in list(self.open_routes):
            if key not in still_open:
                ep = self.open_routes.pop(key)
                length = ep["last"] - ep["start"] + 1
                pc = self.stats.pair(key.split("|")[0])
                pc["longest_episode_blocks"] = max(pc["longest_episode_blocks"], length)
                log(f"closed {key.split('|')[0]} after {length} block(s) ({ep['start']}..{ep['last']})")
        self.stats.save()
        return hits

    def alert_text(self, r, ev):
        b, s = r.best_buy, r.best_sell
        base, quote = r.pair
        return (
            f"Base gap open: {base}/{quote} at block {ev.header['block']:,}\n"
            f"Buy {base} on {b.label} at {b.price:,.6g} ({b.address}, TVL ${b.tvl_usd:,.0f})\n"
            f"Sell on {s.label} at {s.price:,.6g} ({s.address}, TVL ${s.tvl_usd:,.0f})\n"
            f"Gap {(s.price / b.price - 1) * 100:.3f}%. At ${r.best_size:,.0f}: net ${r.best_net_usd:,.2f} "
            f"({r.best_net_pct:+.3f}%) after both swap fees, {self.cfg.flash_fee_bps:g} bps flash fee, "
            f"price impact and ${ev.gas_usd:.4f} gas"
            + ("" if r.best_in_tick else " (impact approximate: crosses a tick)") + ".\n"
            "Read-only alert. Nothing was traded. Re-quote on a fork before acting; "
            "MEV bots usually close gaps within a block or two."
        )

    # loop -------------------------------------------------------------------
    def run(self, once=False):
        signal.signal(signal.SIGTERM, lambda *_: setattr(self, "stop", True))
        signal.signal(signal.SIGINT, lambda *_: setattr(self, "stop", True))
        chans = ", ".join(self.alerter.channels) or "none (alerts go to the log)"
        log(f"watching Base: sizes {list(self.cfg.sizes)}, min net {self.cfg.min_net_pct}% and "
            f"${self.min_net_usd}, alerts: {chans}, logs: {self.logdir}")
        if not once:
            self.alerter.send(f"Base gap watcher started. Alerts when a route clears every cost by "
                              f"{self.cfg.min_net_pct}% and ${self.min_net_usd:g}.")
        backoff = self.poll
        while not self.stop:
            try:
                head = int(bs.rpc(self.rpc_url, "eth_blockNumber", []), 16)
                if self.last_block is None or head >= self.last_block + self.stride:
                    if self.last_block is not None and head > self.last_block + self.stride:
                        self.stats.d["blocks_skipped"] += head - self.last_block - self.stride
                    self.roll_day()
                    ev, gas_price = self.scan_block(head)
                    hits = self.record(ev, gas_price)
                    self.last_block = head
                    if once:
                        bs.print_report(ev, gas_price)
                        return
                    if hits:
                        log(f"block {head}: {len(hits)} profitable route(s): "
                            + "; ".join(f"{'/'.join(r.pair)} ${r.best_net_usd:,.2f}" for _, r in hits))
                    elif self.stats.d["scans"] % 900 == 0:  # ~every 30 min
                        log(f"block {head}: no profitable route. {self.stats.d['scans']:,} scans so far.")
                if self.fail_streak >= 10:
                    self.alerter.send("Base gap watcher: RPC is working again.")
                self.fail_streak = 0
                backoff = self.poll
                time.sleep(self.poll)
            except Exception as e:
                self.fail_streak += 1
                self.stats.d["rpc_errors"] += 1
                log(f"error ({self.fail_streak} in a row): {e}")
                if self.fail_streak == 10:
                    self.alerter.send(f"Base gap watcher: 10 failed scans in a row. Last error: {e}")
                backoff = min(backoff * 2, 60)
                time.sleep(backoff)
        self.stats.save()
        log("stopped.\n" + self.stats.summary(self.day_key))

    def roll_day(self):
        key = now_utc().strftime("%Y-%m-%d")
        if key != self.day_key:
            if self.daily:
                self.alerter.send(self.stats.summary(self.day_key))
            self.day_key = key


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--once", action="store_true", help="scan the latest block once, print the report")
    ap.add_argument("--test-alert", action="store_true", help="send a test alert and exit")
    ap.add_argument("--stats", action="store_true", help="print the hit rate from LOG_DIR and exit")
    ap.add_argument("--dry-alerts", action="store_true", help="print alerts instead of sending them")
    args = ap.parse_args()

    if args.stats:
        path = Path(env("LOG_DIR", "./watch-logs")) / "stats.json"
        if not path.exists():
            sys.exit(f"No stats yet at {path}.")
        print(Stats(path).summary(now_utc().strftime("%Y-%m-%d")))
        return
    if args.test_alert:
        a = Alerter()
        if not a.channels:
            sys.exit("No alert channel set. Set TELEGRAM_BOT_TOKEN + TELEGRAM_CHAT_ID or DISCORD_WEBHOOK_URL.")
        a.send("Base gap watcher: test alert. If you can read this, alerts work.")
        print("sent to", ", ".join(a.channels))
        return
    Watcher(args).run(once=args.once)


if __name__ == "__main__":
    main()
