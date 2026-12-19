#!/usr/bin/env bash
# Deploys MultiTokenArb on Base from YOUR wallet. You type the key; it is never saved or shown.
# Needs ~0.0001 ETH on Base in that wallet (deploy is about 0.00002 ETH at today's gas).
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="/root/.foundry/bin:$PATH"
RPC="${BASE_RPC:-https://mainnet.base.org}"
forge build -q
# run from the repo root: contract at src/live/MultiTokenArb.sol
read -r -s -p "Owner private key (hidden): " KEY; echo
FROM=$(cast wallet address --private-key "$KEY")
BAL=$(cast balance "$FROM" --rpc-url "$RPC" --ether)
echo "Deploying from $FROM (Base balance $BAL ETH)"
OUT=$(forge create src/live/MultiTokenArb.sol:MultiTokenArb --rpc-url "$RPC" --private-key "$KEY" --broadcast 2>&1) || { echo "$OUT" | grep -v -i "private"; exit 1; }
unset KEY
echo "$OUT" | grep -E "Deployer|Deployed to|Transaction hash"
ADDR=$(echo "$OUT" | awk '/Deployed to/{print $3}')
echo "$ADDR" > base_contract.txt
echo "owner() = $(cast call "$ADDR" 'owner()(address)' --rpc-url "$RPC")   WETH() = $(cast call "$ADDR" 'WETH()(address)' --rpc-url "$RPC")"
