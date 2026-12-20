// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Script.sol";
import "../src/live/MultiTokenArb.sol";

/// Deploys MultiTokenArb (or reuses MTA_CONTRACT) and runs one route with go().
///
/// It ALWAYS dry-runs the route first with the contract's own quote() against the live chain
/// (Morpho loans, every swap, repayment) and prints what each token ends with. It only deploys/sends
/// if every loan is repaid and PROFIT_TOKEN gains more than MIN_PROFIT. Otherwise nothing is sent.
///
/// Route file (ROUTE_FILE, default route.json), every amount in the token's own units:
/// {
///   "loans": [ { "token": "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48", "amount": "5000000000" } ],
///   "steps": [
///     { "dex": 0, "pool": "0x...", "tokenIn": "0x...", "tokenOut": "0x...", "amountIn": "0",
///       "minOut": "0", "native": false,
///       "config": "0x0000000000000000000000000000000000000000000000000000000000000000" }
///   ]
/// }
/// dex: 0 Uni V3 (+Sushi/Pancake V3), 1 Uni V4, 2 Ekubo, 3 Uni V2/Sushi/Pancake V2, 4 Fluid, 5 Curve, 6 Balancer V2.
///      amountIn "0" = sell the whole balance.
/// config: Uni V4 = fee | (tickSpacing << 24) with hooks address in "pool"; Ekubo = pool config;
///         Uni V2 = fee in millionths (0 = 0.3%); Uni V3 and Fluid = 0;
///         Curve = i | (j << 8) | (kind << 16), kind 0 = int128 pools, 1 = uint256 (crypto) pools; Balancer V2 = poolId.
/// native: true when the pool trades native ETH (Uni V4 / Ekubo / Fluid ETH pools); use WETH as the token.
///
/// Pools the copied bot (0xb4Ef300b1139d1dC313B29D2F19970b10A63BFC8) used in tx
/// 0x4c0d240b851222632220af77461f620b843e0610522c59e9e9f166ae8a947016 (block 26,662,735):
///   Fluid    cbBTC/USDC  0x7a8edc21bb5222e7a72905e86d48baa8baaf949f   (cbBTC -> USDC)
///   Ekubo    USDC/USDT   in core 0x00000000000014aA86C5d3c41765bb24e11bd701 (USDC -> USDT)
///   Fluid    LINK/USDC   0xda1264b94dc91b38b02fa4b15c3c2dd254113a92   (USDC -> LINK)
///   Uni V4   LINK/AAVE   pool id 0x6bca93e051249f6a15e9887c6b3641fc5822dac21c42c7967b10a2fee57b529b
///   Uni V3   LINK/WETH   0x5d4f3c6fa16908609bac31ff148bd002aa6b8c83
///   Uni V3   AAVE/WETH   0x4674abc5796e1334b5075326b39b748bee9eaa34
///   Uni V3   WBTC/WETH   0x4585fe77225b41b697c938b018e2ac67ac5a20c0 (0.05%)
///   Uni V4   WBTC/cbBTC  pool id 0xbf8fc52a30d6500e86c681f082d3524e35fb4ceb21ded8c13c6ce3968690adc6
///   Uni V4   ETH/WBTC    pool id 0x599326d9cd5e1ea0893305c87d5ec3199e7f05e94d72159f35dea381479a615e
///
/// Env: ROUTE_FILE, PROFIT_TOKEN (required), MIN_PROFIT (required: must cover gas, in profit-token units),
///      MTA_CONTRACT (reuse deployed copy).
/// Dry run (sends nothing):  forge script script/MultiTokenArbGo.s.sol --rpc-url $RPC_URL
/// Live (only after you approve): add --broadcast --private-key <key from your .env>
contract MultiTokenArbGo is Script {
    function run() external {
        string memory json = vm.readFile(vm.envOr("ROUTE_FILE", string("route.json")));
        MultiTokenArb.Loan[] memory loans = _loans(json);
        MultiTokenArb.Step[] memory steps = _steps(json);
        address profitToken = vm.envAddress("PROFIT_TOKEN");
        // Required: profit (in PROFIT_TOKEN units) that must be left after repaying, set high enough
        // to cover gas for deploy + go(). The quote does not include gas.
        uint256 minProfit = vm.envUint("MIN_PROFIT");
        address existing = vm.envOr("MTA_CONTRACT", address(0));

        // 1. Dry run on a local copy (never broadcast).
        MultiTokenArb q = existing == address(0) ? new MultiTokenArb() : MultiTokenArb(payable(existing));
        (address[] memory tokens, int256[] memory deltas) = _quote(q, loans, steps);
        bool ok = true;
        bool profitSeen;
        for (uint256 i; i < tokens.length; ++i) {
            console.log("token", tokens[i]);
            console.log("   left over after repaying (token units):", deltas[i]);
            if (deltas[i] < 0) ok = false;
            if (tokens[i] == profitToken) {
                profitSeen = true;
                if (deltas[i] <= 0 || uint256(deltas[i]) < minProfit) ok = false;
            }
        }
        if (!ok || !profitSeen) {
            console.log("Route is NOT profitable right now. Nothing sent, no gas spent.");
            return;
        }
        console.log("Route is profitable on the live chain. Sending go().");

        // 2. Live (only does anything with --broadcast).
        vm.startBroadcast();
        MultiTokenArb arb = existing == address(0) ? new MultiTokenArb() : MultiTokenArb(payable(existing));
        arb.go(loans, steps, profitToken, minProfit);
        vm.stopBroadcast();
        console.log("contract", address(arb));
    }

    function _quote(MultiTokenArb q, MultiTokenArb.Loan[] memory loans, MultiTokenArb.Step[] memory steps)
        internal
        returns (address[] memory tokens, int256[] memory deltas)
    {
        try q.quote(loans, steps) {}
        catch (bytes memory ret) {
            if (ret.length >= 4 && bytes4(ret) == MultiTokenArb.Quote.selector) {
                bytes memory body = new bytes(ret.length - 4);
                for (uint256 i; i < body.length; ++i) body[i] = ret[i + 4];
                return abi.decode(body, (address[], int256[]));
            }
            console.log("quote() failed (a swap or loan reverted). Revert data:");
            console.logBytes(ret);
            revert("quote failed");
        }
    }

    function _loans(string memory json) internal view returns (MultiTokenArb.Loan[] memory l) {
        uint256 n;
        while (vm.keyExistsJson(json, string.concat(".loans[", vm.toString(n), "]"))) n++;
        l = new MultiTokenArb.Loan[](n);
        for (uint256 i; i < n; ++i) {
            string memory p = string.concat(".loans[", vm.toString(i), "]");
            l[i] = MultiTokenArb.Loan(
                vm.parseJsonUint(json, string.concat(p, ".amount")), vm.parseJsonAddress(json, string.concat(p, ".token"))
            );
        }
    }

    function _steps(string memory json) internal view returns (MultiTokenArb.Step[] memory s) {
        uint256 n;
        while (vm.keyExistsJson(json, string.concat(".steps[", vm.toString(n), "]"))) n++;
        s = new MultiTokenArb.Step[](n);
        for (uint256 i; i < n; ++i) {
            string memory p = string.concat(".steps[", vm.toString(i), "]");
            s[i] = MultiTokenArb.Step({
                amountIn: vm.parseJsonUint(json, string.concat(p, ".amountIn")),
                config: vm.parseJsonBytes32(json, string.concat(p, ".config")),
                dex: uint8(vm.parseJsonUint(json, string.concat(p, ".dex"))),
                minOut: vm.parseJsonUint(json, string.concat(p, ".minOut")),
                native: vm.parseJsonBool(json, string.concat(p, ".native")),
                pool: vm.parseJsonAddress(json, string.concat(p, ".pool")),
                tokenIn: vm.parseJsonAddress(json, string.concat(p, ".tokenIn")),
                tokenOut: vm.parseJsonAddress(json, string.concat(p, ".tokenOut"))
            });
        }
    }
}
