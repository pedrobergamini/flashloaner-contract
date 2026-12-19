# Deploy MultiTokenArb with Remix (one deploy)

Owner = the wallet that deploys it. Only the owner can call go() or sweep().

1. Open https://remix.ethereum.org, make a new file `MultiTokenArb.sol` and paste in all of
   `src/live/MultiTokenArb.sol` from this branch.
2. Solidity compiler tab:
   - Compiler: **0.8.26**
   - Advanced configurations: EVM version **cancun**, Optimization **on**, runs **200**. Leave via-IR off.
   - Click Compile. It should compile with only a warning about transient storage, which is expected.
3. Deploy tab:
   - Environment: **Injected Provider - MetaMask**, network Ethereum mainnet, account = your owner wallet.
   - Contract: **MultiTokenArb**. The constructor takes no inputs.
   - Click Deploy and check the MetaMask gas before you confirm. At 0.06 gwei (Dec 19, 21:00 UTC), about
     3.2M gas is roughly $0.30. If MetaMask shows much more, reject it and tell me.
4. Copy the deployed address and set it as `MTA_CONTRACT` for the watcher and the back-run bot.

Exchanges it can trade: Uniswap V2/V3/V4, SushiSwap V2/V3, PancakeSwap V2/V3, Curve, Fluid, Ekubo, Balancer V2.
Loans come from Morpho (0 fee). Every trade reverts unless the loan is repaid AND the profit is at least minProfit.
