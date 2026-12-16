"""Offline checks for base_scan.py against the committed snapshot. Run:
python3 -m unittest scanner/base/test_base_scan.py
"""

import json
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import base_scan as bs  # noqa: E402

SNAP = HERE / "snapshots" / "base-71305916.json"


class SnapshotDecode(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        snap = json.loads(SNAP.read_text())
        cls.header, cls.pools = bs.decode(bytes.fromhex(snap["eth_call_result"][2:]))
        cls.dec = cls.header["decimals"]
        bs.price_pools(cls.pools, cls.dec)
        cls.usd = bs.usd_prices(cls.pools, cls.dec)
        bs.set_tvl(cls.pools, cls.dec, cls.usd, 100_000, 2.0)

    def pool(self, addr):
        return next(p for p in self.pools if p.address == addr.lower())

    def test_header(self):
        self.assertEqual(self.header["block"], 71305916)
        self.assertEqual(self.dec, {"WETH": 18, "USDC": 6, "cbBTC": 8, "AERO": 18,
                                    "cbETH": 18, "wstETH": 18, "DAI": 18})
        self.assertEqual(len(self.pools), 142)

    def test_known_pools(self):
        # Aerodrome Slipstream WETH/USDC CL100 and Uniswap V3 WETH/USDC 0.05%
        cl = self.pool("0xb2cc224c1c9fee385f8ad6a55b4d94e92359dc59")
        self.assertEqual((cl.dex, cl.param, cl.tick_spacing), ("AeroSlipstream", 100, 100))
        uni = self.pool("0xd0b53d9277642d899df5c87a3966a349a798f224")
        self.assertEqual((uni.dex, uni.fee_pips), ("UniswapV3", 500))
        self.assertAlmostEqual(cl.price / uni.price, 1, delta=0.002)

    def test_thin_flag(self):
        # SushiSwap V3 WETH/USDC 0.05%: the ~$35k pool from the screenshot
        sushi = self.pool("0x57713f7716e0b0f65ec116912f834e49805480d2")
        self.assertIn("THIN", sushi.flags)
        self.assertTrue(30_000 < sushi.tvl_usd < 40_000)

    def test_v2_math_matches_v3_virtual_reserves(self):
        # A tiny swap on V3 virtual reserves returns ~price * amount minus the fee.
        uni = self.pool("0xd0b53d9277642d899df5c87a3966a349a798f224")
        out, ok = bs.swap(uni, 10**15, base_in=True)  # 0.001 WETH
        expect = 10**15 / 1e18 * uni.price * 1e6 * (1 - 0.0005)
        self.assertAlmostEqual(out / expect, 1, delta=1e-4)
        self.assertTrue(ok)


if __name__ == "__main__":
    unittest.main()
