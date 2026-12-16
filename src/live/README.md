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
