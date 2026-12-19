#!/bin/bash
# Switch arbrun to LIVE: stops the running arbrun (dry run), then starts it live.
# You type the owner key once, hidden. It is never saved to a file.
cd "$(dirname "$0")" || exit 1
P=$(pgrep -x arbrun)
[ -n "$P" ] && kill $P && sleep 2
LIVE=1 ./run_arb.sh
