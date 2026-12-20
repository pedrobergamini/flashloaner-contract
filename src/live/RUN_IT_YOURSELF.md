# Run the flash-loan contracts yourself (Kali / WSL, step by step)

Everything here runs on your own server with your own RPC and your own wallet. Nothing depends on Claude.
Lines starting with `#` are notes, not commands.

## 1. Install Foundry (one time)
```bash
curl -L https://foundry.paradigm.xyz | bash
source ~/.bashrc
foundryup
forge --version
```

## 2. Get the code (one time)
```bash
cd ~/flashloaner-contract/flashloaner-contract
git fetch origin claude/project-thread-gbsy3t
git checkout claude/project-thread-gbsy3t
forge install foundry-rs/forge-std --no-git
forge build
```

## 3. Set your RPC and key for this terminal only
Never paste the key into a file in the repo, into chat or into a screenshot.
`read -s` hides what you type and keeps it only in this terminal.
```bash
# RPC is built in: "mainnet" = https://ethereum-rpc.publicnode.com (set in foundry.toml). No export needed.
read -s PRIVATE_KEY && export PRIVATE_KEY               # paste key, press Enter (nothing shows)
export ME=$(cast wallet address --private-key $PRIVATE_KEY)
echo $ME                                                # your wallet address
```

## 4. CHECK FIRST: fork test (free, sends nothing)
```bash
forge test --match-contract CarbonFlashArbForkTest -vv
forge test --match-contract BtcLoopFlashArbForkTest -vv
```
The log starts with `fork block` and its time: it always forks the LATEST block unless you set
`FORK_BLOCK=<number>` to pin one. Each size prints `borrowed` and `returned`. If `returned` is below `borrowed`, that size loses: do not run it.
A line starting `PROFIT` means that size made money at the current block.

## 5. Deploy (costs gas, only once, only if step 4 shows PROFIT)
```bash
forge create src/live/CarbonFlashArb.sol:CarbonFlashArb --rpc-url mainnet --private-key $PRIVATE_KEY --broadcast
# copy the "Deployed to: 0x..." address, then:
export ARB=0xPASTE_DEPLOYED_ADDRESS
```

## 6. Check this exact trade right now (free, sends nothing)
Same arguments as step 7, but `cast call` only simulates it. A `Shortfall` error means it would lose: stop.
```bash
P='(0xdAC17F958D2ee523a2206206994597C13D831ec7,1000000000,0x56534741CD8B152df6d48AdF7ac51f75169A83b2,[4083388403051261561560495289181218537952,4083388403051261561560495289181218538890],[100],0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48,0x3416cF6C708Da44DB2624D63ea0AAef7113527C6,3000000)'
cast call $ARB "run((address,uint256,address,uint256[],uint128[],address,address,uint256))" "$P" --from $ME --rpc-url mainnet
```
What the values in `P` are, in order:
1. token to borrow: USDT
2. size: `1000000000` = $1,000 (USDT has 6 decimals, so $1 = 1000000)
3. pool to buy WBTC on: Uniswap V3 WBTC/USDT 0.05%
4. Carbon strategy ids to sell WBTC to
5. WBTC (in sats) for each strategy except the last; the last gets the rest
6. token Carbon pays: USDC
7. pool to swap USDC back to USDT: Uniswap V3 USDC/USDT 0.01%
8. minProfit: `3000000` = $3 (0.3% of $1,000). The whole trade cancels if profit is below this.

## 7. Send it for real (costs gas; only after step 6 passes)
```bash
cast send $ARB "run((address,uint256,address,uint256[],uint128[],address,address,uint256))" "$P" --rpc-url mainnet --private-key $PRIVATE_KEY
```
If the profit is below `minProfit` the transaction reverts: you lose only gas, never the loan.

## Result at block 26,646,092 (Dec 16 2026)
Carbon fork check (`src/sim/CarbonFlashArbForkSim.sol`): every size reverts with `Shortfall`.
$1,000 → $0.00 back; $10,000 → $0.00002; $50,000 → $0.00011; $100,000 → $0.00022; $150,000 → $0.00033.
Carbon's WBTC/USDC strategies held only about $7.50 of USDC on the buy side, at prices far below market.
Rerun step 4 any time: if someone posts a real Carbon buy order, the test will show it.
