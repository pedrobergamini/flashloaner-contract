// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IUniswapV2Pair} from "../interfaces/IUniswapV2Pair.sol";
import {
    IUniswapV3Factory,
    IUniswapV3Pool,
    IUniswapV2FactoryLike,
    IERC20Metadata
} from "./IPoolSources.sol";

/// @notice Read-only scanner that quotes the spot price of one token pair across every
/// Uniswap V3 fee tier and any number of Uniswap V2-style factories, using live chain state.
/// @dev Prices are mid prices (no fee, no price impact). They are expressed as
/// "how many units of quote token one whole base token buys", scaled by 1e18.
library PoolScanner {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant Q64 = 1 << 64;
    uint256 internal constant Q128 = 1 << 128;
    /// @dev Every V2 fork this scanner targets by default charges 0.30%.
    uint24 internal constant V2_FEE_PIPS = 3000;

    enum Kind {
        V2,
        V3
    }

    struct PoolQuote {
        Kind kind;
        address source; // factory the pool came from
        address pool;
        uint24 feePips; // 1_000_000 = 100%
        uint256 priceWad; // quote per base, 1e18 scaled; 0 when the pool has no liquidity
        uint256 liquidity; // V3: in-range liquidity. V2: reserve of the base token
        uint256 quoteDepth; // V2 only: reserve of the quote token
    }

    struct Spread {
        bool found; // at least two pools with liquidity
        uint256 cheapest; // index of the pool with the lowest price (buy base here)
        uint256 richest; // index of the pool with the highest price (sell base here)
        uint256 grossPips; // (high - low) / low, in units of 1e-6 (pips), 10_000 = 1%
        uint256 feePipsTotal; // both pools' fees, pips
        int256 netPips; // gross - fees, same unit; before gas and price impact
    }

    /// @notice Quotes every existing pool for base/quote.
    /// @param v3FeeTiers fee tiers to try on the V3 factory (missing pools are skipped).
    function scan(
        address base,
        address quote,
        address v3Factory,
        uint24[] memory v3FeeTiers,
        address[] memory v2Factories
    ) internal view returns (PoolQuote[] memory quotes) {
        require(base != quote && base != address(0) && quote != address(0), "PoolScanner: tokens");

        uint8 baseDecimals = IERC20Metadata(base).decimals();
        uint8 quoteDecimals = IERC20Metadata(quote).decimals();
        bool baseIsToken0 = base < quote;

        PoolQuote[] memory buf = new PoolQuote[](v3FeeTiers.length + v2Factories.length);
        uint256 n;

        if (v3Factory != address(0)) {
            for (uint256 i; i < v3FeeTiers.length; ++i) {
                address pool = IUniswapV3Factory(v3Factory).getPool(base, quote, v3FeeTiers[i]);
                if (pool == address(0) || pool.code.length == 0) continue;
                (uint160 sqrtPriceX96,,,,,,) = IUniswapV3Pool(pool).slot0();
                uint128 liq = IUniswapV3Pool(pool).liquidity();
                uint256 price;
                if (liq != 0 && sqrtPriceX96 != 0) {
                    price = v3PriceWad(sqrtPriceX96, baseIsToken0, baseDecimals, quoteDecimals);
                }
                buf[n++] = PoolQuote(Kind.V3, v3Factory, pool, v3FeeTiers[i], price, liq, 0);
            }
        }

        for (uint256 i; i < v2Factories.length; ++i) {
            if (v2Factories[i] == address(0)) continue;
            address pair = IUniswapV2FactoryLike(v2Factories[i]).getPair(base, quote);
            if (pair == address(0) || pair.code.length == 0) continue;
            (uint112 r0, uint112 r1,) = IUniswapV2Pair(pair).getReserves();
            (uint256 rBase, uint256 rQuote) =
                baseIsToken0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
            uint256 price;
            if (rBase != 0 && rQuote != 0) {
                price = v2PriceWad(rBase, rQuote, baseDecimals, quoteDecimals);
            }
            buf[n++] = PoolQuote(Kind.V2, v2Factories[i], pair, V2_FEE_PIPS, price, rBase, rQuote);
        }

        quotes = new PoolQuote[](n);
        for (uint256 i; i < n; ++i) {
            quotes[i] = buf[i];
        }
    }

    /// @notice Finds the widest price gap between two live pools and what is left after both fees.
    function widestSpread(PoolQuote[] memory quotes) internal pure returns (Spread memory s) {
        uint256 lo = type(uint256).max;
        uint256 hi;
        uint256 live;
        for (uint256 i; i < quotes.length; ++i) {
            uint256 p = quotes[i].priceWad;
            if (p == 0) continue;
            ++live;
            if (p < lo) (lo, s.cheapest) = (p, i);
            if (p > hi) (hi, s.richest) = (p, i);
        }
        if (live < 2 || s.cheapest == s.richest) return s;
        s.found = true;
        s.grossPips = mulDiv(hi - lo, 1e6, lo);
        s.feePipsTotal = uint256(quotes[s.cheapest].feePips) + quotes[s.richest].feePips;
        s.netPips = int256(s.grossPips) - int256(s.feePipsTotal);
    }

    /// @notice Converts a V3 sqrtPriceX96 (token1 per token0, raw units) to quote-per-base * 1e18.
    function v3PriceWad(
        uint160 sqrtPriceX96,
        bool baseIsToken0,
        uint8 baseDecimals,
        uint8 quoteDecimals
    ) internal pure returns (uint256) {
        uint256 sp = sqrtPriceX96;
        // token1/token0 in raw units, Q128 fixed point. sp < 2^160 so sp*sp/2^64 < 2^256.
        uint256 priceQ128 = mulDiv(sp, sp, Q64);
        if (baseIsToken0) {
            // quote per base (raw) = priceQ128 / 2^128; scale by 10^baseDec / 10^quoteDec.
            return mulDiv(mulDiv(priceQ128, WAD, Q128), 10 ** baseDecimals, 10 ** quoteDecimals);
        }
        // base is token1: quote per base (raw) = 2^128 / priceQ128.
        return mulDiv(mulDiv(Q128, WAD, priceQ128), 10 ** baseDecimals, 10 ** quoteDecimals);
    }

    /// @notice quote-per-base * 1e18 from V2 reserves, adjusted for decimals.
    function v2PriceWad(uint256 rBase, uint256 rQuote, uint8 baseDecimals, uint8 quoteDecimals)
        internal
        pure
        returns (uint256)
    {
        return mulDiv(mulDiv(rQuote, WAD, rBase), 10 ** baseDecimals, 10 ** quoteDecimals);
    }

    /// @notice Full-precision floor(a * b / d) that does not overflow on the intermediate product.
    function mulDiv(uint256 a, uint256 b, uint256 d) internal pure returns (uint256 result) {
        unchecked {
            uint256 prod0;
            uint256 prod1;
            assembly {
                let mm := mulmod(a, b, not(0))
                prod0 := mul(a, b)
                prod1 := sub(sub(mm, prod0), lt(mm, prod0))
            }
            if (prod1 == 0) {
                require(d != 0, "PoolScanner: div0");
                return prod0 / d;
            }
            require(d > prod1, "PoolScanner: overflow");
            uint256 rem;
            assembly {
                rem := mulmod(a, b, d)
                prod1 := sub(prod1, gt(rem, prod0))
                prod0 := sub(prod0, rem)
            }
            uint256 twos = d & (~d + 1);
            assembly {
                d := div(d, twos)
                prod0 := div(prod0, twos)
                twos := add(div(sub(0, twos), twos), 1)
            }
            prod0 |= prod1 * twos;
            uint256 inv = (3 * d) ^ 2;
            inv *= 2 - d * inv;
            inv *= 2 - d * inv;
            inv *= 2 - d * inv;
            inv *= 2 - d * inv;
            inv *= 2 - d * inv;
            inv *= 2 - d * inv;
            result = prod0 * inv;
        }
    }
}
