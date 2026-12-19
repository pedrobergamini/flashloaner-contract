#!/bin/bash
# Build + start Rust Morpho Watcher on the server, detached. WATCH ONLY.
export PATH=$PATH:/root/.cargo/bin
cd /root/rustmorphowatcher_2026-11-10 || exit 1
cargo build --release 2>&1 | tail -n 25
[ -x target/release/rustmorphowatcher ] || { echo "BUILD FAILED - not running"; exit 1; }
pkill -f target/release/rustmorphowatcher; sleep 1
[ -f near.log ] && mv -f near.log near.log.old
setsid nohup /root/rustmorphowatcher_2026-11-10/target/release/rustmorphowatcher config.txt > near.log 2>&1 < /dev/null &
sleep 14
if pgrep -f target/release/rustmorphowatcher > /dev/null; then
  echo "Rust Morpho Watcher is running in the background (pid $(pgrep -f target/release/rustmorphowatcher | head -1))."
  head -n 22 near.log
else
  echo "Rust Morpho Watcher did NOT start. Log:"; cat near.log
  exit 1
fi
