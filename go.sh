#!/usr/bin/env bash
# One-word runner: type  bash go.sh
cd "$(dirname "$0")"
AUTO=true forge script script/WbtcFluidMetricGo.s.sol \
  --rpc-url "${RPC_URL:-https://ethereum-rpc.publicnode.com}" \
  --interactives 1 --broadcast
