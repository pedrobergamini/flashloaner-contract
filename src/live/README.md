# Live test: WBTC flash-loan arbitrage, Uniswap V3 -> SushiSwap V3 (Ethereum mainnet)

`WbtcV3ArbExecutor.sol` is the real version of `src/sim/SushiUniFlashSim.sol`. You deploy it from your own
wallet and you are its owner. Only you can call `run`. It borrows WBTC from Morpho Blue (no loan fee),
sells it on Uniswap V3, buys WBTC back on SushiSwap V3, repays Morpho and sends any extra WBTC to you.
If it gets back less than it borrowed (+ `minProfit`), the whole transaction reverts. You can only lose gas.
It never holds your funds and you never need WBTC or WETH in your wallet; only ETH for gas.

## What it costs and what to expect (checked 2026-12-16, Ethereum block 26,645,517)

| Step | Gas (eth_estimateGas) | Cost at 0.131 gwei, ETH = 1,346.62 USDC |
|---|---|---|
| Deploy the contract (once) | 608,719 | about $0.11 |
| Call `run` with 0.01 WBTC | up to 263,958 | up to about $0.05 |

Gas price: `eth_gasPrice` at that block. ETH price: Uniswap V3 QuoterV2 quote for 1 WETH -> USDC on the 0.05% pool.
Your wallet shows the real fee at the moment you sign; it changes with network gas price.

Expected result: the call REVERTS with `Shortfall`. Read-only call of this exact contract at block 26,645,517:
borrow 0.01 WBTC -> 0.324957 WETH on Uniswap V3 0.05% -> 0.00998891 WBTC back on SushiSwap V3.
Short by 0.00001109 WBTC, so it can't repay the loan. A reverted transaction still pays its gas.

## Steps (Remix + your wallet)

1. Open https://remix.ethereum.org. Create a file `WbtcV3ArbExecutor.sol` and paste this contract into it.
2. Solidity compiler tab: version 0.8.26, Advanced: optimization on, 200 runs, EVM version cancun. Compile.
3. Deploy tab: Environment "Injected Provider" (your wallet), network Ethereum mainnet. Contract
   `WbtcV3ArbExecutor`. Click Deploy, check the fee in your wallet, confirm. Copy the deployed address.
4. In Remix, under the deployed contract, open `run` and enter:
   - sellPool: `0x4585FE77225b41b697C938B018E2Ac67Ac5a20c0` (Uniswap V3 WBTC/WETH 0.05%)
   - buyPool: `0x7486FF76F69872D27b22dadA4078Bd55b36A5324` (SushiSwap V3 WBTC/WETH 0.3%)
   - wbtcAmount: `1000000` (0.01 WBTC)
   - minProfit: `0`
   Click transact. Remix/your wallet will likely warn the transaction is expected to fail. That warning is the
   same result as the simulation. Sending anyway records the revert on-chain and costs the gas shown.

Same call as raw transaction data (send to your deployed contract address, value 0):
`0xaacd63e40000000000000000000000004585fe77225b41b697c938b018e2ac67ac5a20c00000000000000000000000007486ff76f69872d27b22dada4078bd55b36a532400000000000000000000000000000000000000000000000000000000000f42400000000000000000000000000000000000000000000000000000000000000000`

Files: `WbtcV3ArbExecutor.initcode.hex` (deploy bytecode, solc 0.8.26, optimizer 200, cancun),
`.runtime.hex`, `.abi.json`.

## BtcLoopFlashArb: WBTC / USDT / cbBTC / LBTC loop (Dec 16 2026)

`src/live/BtcLoopFlashArb.sol` flash-borrows WBTC from Morpho Blue (0 fee), runs the hops you pass in order,
repays Morpho and sends anything above `minProfit` to the owner. **If the loop returns less than
borrowed + minProfit, the whole transaction reverts** and you only pay gas.

Each hop is `(kind, pool, tokenIn, tokenOut, fee, tickSpacing, hooks)`:
- `kind 0`: any Uniswap-V3-style pool by address (Uniswap V3, Sushi V3, Pancake V3, Aerodrome Slipstream).
  Put the Aerodrome WBTC/USDT pool address here once you have the full address. `fee/tickSpacing/hooks` are ignored.
- `kind 1`: a Uniswap V4 pool, named by its key (`fee`, `tickSpacing`, `hooks`). `pool` is ignored.

The route must start and end with WBTC. Example (forward):
1. WBTC → USDT: V3 0.05% `0x56534741CD8B152df6d48AdF7ac51f75169A83b2` (or your Aerodrome pool)
2. USDT → USDC: V3 0.01% `0x3416cF6C708Da44DB2624D63ea0AAef7113527C6`
3. USDC → cbBTC: V4 key (fee 3000, tickSpacing 60)
4. cbBTC → LBTC: V4 key (fee 200, tickSpacing 2) = your pool `0x9051…e06e`
5. LBTC → WBTC: V3 0.01% `0x0b599ebf4E05af48b56D38E2DDe520570C366460`

The reverse is the same hops backwards. Direct cbBTC/USDT pools are almost empty, so USDT goes through USDC.
The LBTC → WBTC pools can only pay out about 0.26 WBTC, so the forward loop can't repay above roughly $11K.

### Fork check (read-only, nothing deployed)
`src/sim/BtcLoopFlashArbForkSim.sol` deploys the contract inside one `eth_call` at the latest block and runs both
directions with `minProfit = 0`. Result at block 26,646,021 (Dec 16, about 6 PM ET): **all 8 runs reverted with
`Shortfall`**.

| Direction | Borrowed WBTC | Returned WBTC |
|---|---|---|
| Forward | 0.02262 / 0.2262 / 1.131 / 2.262 | 0.02212543 at every size: the route hits empty liquidity |
| Reverse | 0.02262 | 0.02249932 |
| Reverse | 0.2262 | 0.22430571 |
| Reverse | 1.131 | 1.10717145 |
| Reverse | 2.262 | 2.18076802 |

These runs use the V4 USDC/cbBTC 0.3% pool on purpose; picking the best pool for each hop loses less but still loses
(best-pool quotes: forward −$7.61 on ~$1K, reverse −$1.79 on ~$1K at block 26,645,977).

Foundry version: `forge test --match-contract BtcLoopFlashArbForkTest --fork-url $RPC_URL -vv`
(`test/BtcLoopFlashArb.fork.t.sol`; it expects `Shortfall` at every size and checks only the owner can call `run`).

### Deploying (you do this yourself, only if a fork test shows profit)
1. Put your key in a local `.env` only (never commit it). `PRIVATE_KEY=...`, `RPC_URL=...`
2. Run the fork test first and make sure `run` would actually profit at the size you want.
3. Deploy: `forge create src/live/BtcLoopFlashArb.sol:BtcLoopFlashArb --rpc-url $RPC_URL --private-key $PRIVATE_KEY`
   (`BtcLoopFlashArb.initcode.hex` / `.abi.json` are here too, for deploying from a wallet).
4. Call `run(hops, wbtcAmount, minProfit)` from the deploying wallet. Set `minProfit` to at least 0.3% of the size
   plus your gas, so an unprofitable block reverts instead of losing money.

This contract is unaudited. Public MEV bots watch these same pools, so a gap that shows up may be taken before your
transaction lands.
