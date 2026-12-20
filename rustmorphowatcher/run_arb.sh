#!/bin/bash
# Build + start arbrun in the background. DRY RUN unless arb.env says AUTO_EXECUTE=true.
# Live: the owner key is typed here (hidden, read -s), piped to the bot once, and never stored
# in a file, an env var, the shell history or the process list.
# It does NOT stop or restart anything already running.
cd "$(dirname "$0")" || exit 1
export PATH=$PATH:/root/.cargo/bin:$HOME/.cargo/bin
[ -f arb.env ] || { echo "Make arb.env first: cp arb.env.example arb.env; chmod 600 arb.env; then fill it in."; exit 1; }
if pgrep -x arbrun > /dev/null; then
  echo "arbrun is already running (pid $(pgrep -x arbrun | head -1)). Not starting a second one."
  exit 1
fi
set -a; . ./arb.env; set +a
# LIVE=1 (go_live.sh) turns sending on for this start only
[ "$LIVE" = 1 ] && AUTO_EXECUTE=true
if [ -n "$MULTI_POOLS_FILE" ] && [ ! -f "$MULTI_POOLS_FILE" ]; then
  echo "Finding every pool for every pair (read-only, takes a minute)..."
  OUT="$MULTI_POOLS_FILE" ${TRIGGER_PYTHON:-python3} pools_dump.py || { echo "pools_dump.py failed - not running"; exit 1; }
fi
${TRIGGER_PYTHON:-python3} "${TRIGGER_FILE:-trigger.py}" > /dev/null || { echo "trigger.py has an error - fix it first"; exit 1; }
cargo build --release --bin arbrun 2>&1 | tail -n 5
[ -x target/release/arbrun ] || { echo "BUILD FAILED - not running"; exit 1; }
[ -f arb.log ] && mv -f arb.log arb.log.old
if [ "${AUTO_EXECUTE,,}" = "true" ]; then
  read -r -s -p "LIVE MODE. Owner key (hidden, Enter to cancel): " KEY; echo
  [ -n "$KEY" ] || { echo "No key, not starting."; exit 1; }
  printf '%s\n' "$KEY" | setsid nohup target/release/arbrun > arb.log 2>&1 &
  unset KEY
else
  setsid nohup target/release/arbrun > arb.log 2>&1 < /dev/null &
fi
sleep 10
if pgrep -x arbrun > /dev/null; then
  echo "arbrun is running (pid $(pgrep -x arbrun | head -1)). Log: $(pwd)/arb.log"
else
  echo "arbrun did NOT start."
fi
tail -n 30 arb.log
