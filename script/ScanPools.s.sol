// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {PoolScanner} from "../src/scanner/PoolScanner.sol";

/// @notice Prints the live price of one pair in every Uniswap V3 fee tier and every V2-style
/// pool, then the widest gap between them. Read-only: run it without --broadcast.
///
///   BASE_TOKEN=0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2 \
///   QUOTE_TOKEN=0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48 \
///   forge script script/ScanPools.s.sol --rpc-url $RPC_URL
///
/// Optional: V3_FACTORY, V2_FACTORIES (comma separated), V3_FEE_TIERS (comma separated, pips).
/// Defaults are Ethereum mainnet Uniswap V3, Uniswap V2 and SushiSwap.
contract ScanPools is Script {
    address internal constant MAINNET_UNI_V3_FACTORY = 0x1F98431c8aD98523631AE4a59f267346ea31F984;
    address internal constant MAINNET_UNI_V2_FACTORY = 0x5C69bEe701ef814a2B6a3EDD4B1652CB9cc5aA6f;
    address internal constant MAINNET_SUSHI_FACTORY = 0xC0AEe478e3658e2610c5F7A4A2E1777cE9e4f2Ac;

    function run() external view {
        address base = vm.envAddress("BASE_TOKEN");
        address quote = vm.envAddress("QUOTE_TOKEN");
        address v3Factory = vm.envOr("V3_FACTORY", MAINNET_UNI_V3_FACTORY);

        address[] memory defaultV2 = new address[](2);
        defaultV2[0] = MAINNET_UNI_V2_FACTORY;
        defaultV2[1] = MAINNET_SUSHI_FACTORY;
        address[] memory v2Factories = vm.envOr("V2_FACTORIES", ",", defaultV2);

        uint256[] memory defaultTiers = new uint256[](7);
        // 100/500/3000/10000 are the standard tiers; 200/300/400 exist on some deployments.
        (defaultTiers[0], defaultTiers[1], defaultTiers[2], defaultTiers[3]) = (100, 200, 300, 400);
        (defaultTiers[4], defaultTiers[5], defaultTiers[6]) = (500, 3000, 10000);
        uint256[] memory tiersRaw = vm.envOr("V3_FEE_TIERS", ",", defaultTiers);
        uint24[] memory tiers = new uint24[](tiersRaw.length);
        for (uint256 i; i < tiersRaw.length; ++i) {
            tiers[i] = uint24(tiersRaw[i]);
        }

        PoolScanner.PoolQuote[] memory quotes =
            PoolScanner.scan(base, quote, v3Factory, tiers, v2Factories);

        console2.log("Block", block.number);
        console2.log("Base ", base);
        console2.log("Quote", quote);
        console2.log("Pools found", quotes.length);
        console2.log("price = quote tokens per 1 base token, 18 decimals");
        for (uint256 i; i < quotes.length; ++i) {
            PoolScanner.PoolQuote memory q = quotes[i];
            console2.log("--", q.kind == PoolScanner.Kind.V3 ? "V3" : "V2", q.pool);
            console2.log("   factory", q.source);
            console2.log("   fee (pips)", q.feePips);
            if (q.priceWad == 0) {
                console2.log("   NO LIQUIDITY, ignored");
                continue;
            }
            console2.log("   price", q.priceWad);
            if (q.kind == PoolScanner.Kind.V3) {
                console2.log("   in-range liquidity", q.liquidity);
            } else {
                console2.log("   reserves base/quote", q.liquidity, q.quoteDepth);
            }
        }

        PoolScanner.Spread memory s = PoolScanner.widestSpread(quotes);
        if (!s.found) {
            console2.log("Fewer than two pools with liquidity; no spread to compare.");
            return;
        }
        console2.log("== Widest gap (units of 0.0001%, 10000 = 1%)");
        console2.log("buy base in ", quotes[s.cheapest].pool);
        console2.log("sell base in", quotes[s.richest].pool);
        console2.log("gross spread", s.grossPips);
        console2.log("both fees   ", s.feePipsTotal);
        console2.log("net of fees ", s.netPips);
        console2.log("Net is before gas and price impact. Positive net is NOT a profit guarantee.");
    }
}
