"""Trigger settings for arbrun (the Rust bot). Edit the numbers below and save.

The bot re-reads this file within a few seconds of a save; no restart needed. If an edit is broken
(typo, bad value) the bot logs it and keeps the last good settings. At start-up a broken file stops it.

Every profit figure the bot checks is AFTER gas, pool fees, slippage (exact on-chain quote) and the tip.
"""
import json

# Fire only when net profit is at least this % of the loan. Project default 0.3.
# Lower means more trades but thinner ones; your call.
MIN_PCT = 0.3

# ...and at least this many dollars net.
MIN_USD = 0

# Share of the net profit offered to the block builder as priority fee (0.5 = half).
# The bot always keeps at least MIN_PCT for you, whatever this says.
TIP_SHARE = 0.5

# Stop sending for the rest of the day once failed-tx gas reaches this many dollars.
LOSS_CAP_USD = 500

# Base priority fee in gwei, before the tip is added.
PRIORITY_GWEI = 1

# Flash-loan sizes to test, in ETH value of the borrowed token (each pair, both directions).
SIZES_ETH = [1]          # one size keeps node use low; add 10 back for bigger trades

# How many of the best "buy" pools per pair get the full round-trip check every block.
TOP_BUY = 3


if __name__ == "__main__":
    print(json.dumps({
        "min_pct": MIN_PCT,
        "min_usd": MIN_USD,
        "tip_share": TIP_SHARE,
        "loss_cap_usd": LOSS_CAP_USD,
        "priority_gwei": PRIORITY_GWEI,
        "sizes_eth": SIZES_ETH,
        "top_buy": TOP_BUY,
    }))
