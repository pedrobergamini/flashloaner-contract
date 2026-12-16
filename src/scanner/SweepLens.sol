// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title SweepLens
/// @notice Read-only. Finds every pool for each token pair across the configured DEX factories,
/// quotes real trades in every pool (each pool priced only by its own quote), and ranks two-pool
/// round trips (buy on one pool, sell on another) by net result in the starting token.
/// @dev Meant to be run with eth_call and a state override that places this runtime code at an
/// empty address (so V3 swap callbacks can reach it). It holds no tokens and changes nothing.
///      Uniswap V3-style pools are quoted by calling pool.swap() and reverting inside the swap
///      callback with the exact amounts, so fees, ticks and price impact are the pool's own.
contract SweepLens {
    // DEX kinds
    uint8 constant V2 = 0;        // UniswapV2-style factory.getPair(a,b); param = fee in bps
    uint8 constant V3 = 1;        // factory.getPool(a,b,uint24 fee)
    uint8 constant SLIPSTREAM = 2;// factory.getPool(a,b,int24 tickSpacing)
    uint8 constant SOLIDLY = 3;   // factory.getPool(a,b,bool stable); quote via pool.getAmountOut
    uint8 constant CURVE = 4;     // Curve MetaRegistry.find_pools_for_coins + get_dy

    uint160 constant MIN_SQRT = 4295128740;
    uint160 constant MAX_SQRT = 1461446703485210103287273052203988822378723970341;
    uint256 constant MAX_POOLS = 24;
    uint256 constant QUOTE_GAS = 600_000;

    struct Dex {
        uint8 kind;
        address factory;
        int24[] params; // V2: [feeBps]; V3: fee tiers; SLIPSTREAM: tick spacings; SOLIDLY: [0,1]; CURVE: [maxPools]
    }

    struct Pool {
        address addr;
        uint8 dex;
        int24 param;
        uint8 kind;
        int128 ci; // Curve coin index of token a
        int128 cj; // Curve coin index of token b
    }

    struct Route {
        int256 ppm; // net result per million of amountIn, after the flash fee
        uint16 pair;
        bool startB;
        uint8 buyDex; int24 buyParam; address buyPool;
        uint8 sellDex; int24 sellParam; address sellPool;
        uint256 amountIn; uint256 mid; uint256 amountOut;
    }

    uint256 private quotes;

    // ---------------------------------------------------------------- entry point

    /// @param cfg packed config: uint8 nTokens, nTokens x (address token, uint128 size),
    ///        uint8 nDexes, nDexes x (uint8 kind, address factory, uint8 nParams, nParams x int24).
    /// @param pairFrom first pair (in i<j order over the tokens) to sweep, inclusive.
    /// @param pairTo last pair to sweep, exclusive.
    function sweep(bytes calldata cfg, uint256 pairFrom, uint256 pairTo, uint16 flashBps, uint256 topN)
        external returns (bytes memory out)
    {
        (address[] memory tokens, uint256[] memory sizes, Dex[] memory dexes) = _parse(cfg);
        Route[] memory top = new Route[](topN);
        uint256 filled;
        uint256 poolsFound;
        uint256 p;
        for (uint256 ia; ia < tokens.length; ++ia) {
            for (uint256 ib = ia + 1; ib < tokens.length; ++ib) {
                if (p >= pairFrom && p < pairTo) {
                    Pool[] memory pools = _discover(tokens[ia], tokens[ib], dexes);
                    poolsFound += pools.length;
                    if (pools.length >= 2) {
                        filled = _pairRoutes(top, filled, pools, tokens[ia], tokens[ib], sizes[ia], sizes[ib], p, flashBps);
                    }
                }
                ++p;
            }
        }
        out = abi.encodePacked(block.number, uint32(poolsFound), uint32(quotes), uint32(filled));
        for (uint256 i; i < filled; ++i) out = bytes.concat(out, _pack(top[i]));
    }

    function _pairRoutes(
        Route[] memory top, uint256 filled, Pool[] memory pools,
        address a, address b, uint256 sizeA, uint256 sizeB, uint256 p, uint16 flashBps
    ) internal returns (uint256) {
        for (uint256 s; s < 2; ++s) {
            Route memory r = s == 0 ? _bestRoute(pools, a, b, sizeA, false) : _bestRoute(pools, b, a, sizeB, true);
            if (r.amountIn == 0) continue;
            r.pair = uint16(p);
            int256 cost = int256(r.amountIn + r.amountIn * flashBps / 10000);
            r.ppm = (int256(r.amountOut) - cost) * 1e6 / int256(r.amountIn);
            filled = _insert(top, filled, r);
        }
        return filled;
    }

    function _parse(bytes calldata c)
        internal pure returns (address[] memory tokens, uint256[] memory sizes, Dex[] memory dexes)
    {
        uint256 o;
        uint256 n = uint8(c[o++]);
        tokens = new address[](n);
        sizes = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            tokens[i] = address(bytes20(c[o:o + 20])); o += 20;
            sizes[i] = uint128(bytes16(c[o:o + 16])); o += 16;
        }
        n = uint8(c[o++]);
        dexes = new Dex[](n);
        for (uint256 d; d < n; ++d) {
            dexes[d].kind = uint8(c[o++]);
            dexes[d].factory = address(bytes20(c[o:o + 20])); o += 20;
            uint256 np = uint8(c[o++]);
            dexes[d].params = new int24[](np);
            for (uint256 k; k < np; ++k) { dexes[d].params[k] = int24(uint24(bytes3(c[o:o + 3]))); o += 3; }
        }
    }

    // ---------------------------------------------------------------- discovery

    function _discover(address a, address b, Dex[] memory dexes) internal view returns (Pool[] memory pools) {
        pools = new Pool[](MAX_POOLS);
        uint256 n;
        for (uint256 d; d < dexes.length && n < MAX_POOLS; ++d) {
            Dex memory dx = dexes[d];
            if (dx.kind == CURVE) {
                n = _discoverCurve(a, b, dx, uint8(d), pools, n);
                continue;
            }
            for (uint256 k; k < dx.params.length && n < MAX_POOLS; ++k) {
                int24 prm = dx.params[k];
                bytes memory cd;
                if (dx.kind == V2) cd = abi.encodeWithSelector(0xe6a43905, a, b);
                else if (dx.kind == V3) cd = abi.encodeWithSelector(0x1698ee82, a, b, uint24(prm));
                else if (dx.kind == SLIPSTREAM) cd = abi.encodeWithSelector(0x28af8d0b, a, b, prm);
                else cd = abi.encodeWithSelector(0x79bc57d5, a, b, prm != 0);
                address pool = address(uint160(_word(dx.factory, cd)));
                if (pool == address(0) || pool.code.length == 0) continue;
                pools[n++] = Pool(pool, uint8(d), prm, dx.kind, 0, 0);
            }
        }
        assembly ("memory-safe") { mstore(pools, n) }
    }

    function _discoverCurve(address a, address b, Dex memory dx, uint8 d, Pool[] memory pools, uint256 n)
        internal view returns (uint256)
    {
        (bool ok, bytes memory ret) = dx.factory.staticcall(abi.encodeWithSelector(0xa064072b, a, b));
        if (!ok || ret.length < 64) return n;
        address[] memory found = abi.decode(ret, (address[]));
        uint256 maxPools = dx.params.length > 0 ? uint256(uint24(dx.params[0])) : 4;
        for (uint256 k; k < found.length && k < maxPools && n < MAX_POOLS; ++k) {
            (ok, ret) = dx.factory.staticcall(abi.encodeWithSelector(0xeb85226d, found[k], a, b));
            if (!ok || ret.length < 96) continue;
            (int128 i, int128 j, bool underlying) = abi.decode(ret, (int128, int128, bool));
            if (underlying) continue;
            pools[n++] = Pool(found[k], d, 0, CURVE, i, j);
        }
        return n;
    }

    // ---------------------------------------------------------------- route search

    /// Best two-pool round trip starting with `amt` of tokenIn: tokenIn -> tokenOut on pool i,
    /// tokenOut -> tokenIn on pool j != i. Because every leg-2 quote rises with its input,
    /// taking the leg-1 pool with the largest output is optimal; the runner-up covers i == j.
    function _bestRoute(Pool[] memory pools, address tIn, address tOut, uint256 amt, bool startB)
        internal returns (Route memory r)
    {
        uint256 n = pools.length;
        uint256 best; uint256 bestI = type(uint256).max;
        uint256 second; uint256 secondI = type(uint256).max;
        for (uint256 i; i < n; ++i) {
            uint256 o = _quote(pools[i], tIn, tOut, amt, startB);
            if (o > best) { second = best; secondI = bestI; best = o; bestI = i; }
            else if (o > second) { second = o; secondI = i; }
        }
        if (best == 0) return r;
        uint256 backBest; uint256 backJ = type(uint256).max;
        for (uint256 j; j < n; ++j) {
            if (j == bestI) continue;
            uint256 o = _quote(pools[j], tOut, tIn, best, !startB);
            if (o > backBest) { backBest = o; backJ = j; }
        }
        uint256 useI = bestI; uint256 mid = best;
        if (secondI != type(uint256).max && second > 0) {
            uint256 alt = _quote(pools[bestI], tOut, tIn, second, !startB);
            if (alt > backBest) { backBest = alt; backJ = bestI; useI = secondI; mid = second; }
        }
        if (backJ == type(uint256).max) return r;
        r.startB = startB;
        r.buyDex = pools[useI].dex; r.buyParam = pools[useI].param; r.buyPool = pools[useI].addr;
        r.sellDex = pools[backJ].dex; r.sellParam = pools[backJ].param; r.sellPool = pools[backJ].addr;
        r.amountIn = amt; r.mid = mid; r.amountOut = backBest;
    }

    function _insert(Route[] memory top, uint256 filled, Route memory r) internal pure returns (uint256) {
        uint256 cap = top.length;
        if (cap == 0) return 0;
        if (filled == cap && r.ppm <= top[cap - 1].ppm) return filled;
        uint256 pos = filled < cap ? filled : cap - 1;
        while (pos > 0 && top[pos - 1].ppm < r.ppm) {
            top[pos] = top[pos - 1];
            --pos;
        }
        top[pos] = r;
        return filled < cap ? filled + 1 : cap;
    }

    // ---------------------------------------------------------------- quotes (each pool's own)

    /// @param aToB true when tIn is the pair's "b" token (used for Curve coin indices).
    function _quote(Pool memory p, address tIn, address tOut, uint256 amt, bool aToB) internal returns (uint256) {
        ++quotes;
        if (p.kind == V2) return _quoteV2(p, tIn, amt);
        if (p.kind == V3 || p.kind == SLIPSTREAM) return _quoteV3(p.addr, tIn < tOut, amt);
        if (p.kind == SOLIDLY) {
            (bool ok, bytes memory ret) = p.addr.staticcall{gas: QUOTE_GAS}(abi.encodeWithSelector(0xf140a35a, amt, tIn));
            return ok && ret.length >= 32 ? abi.decode(ret, (uint256)) : 0;
        }
        // Curve: i = index of tIn. aToB == false means tIn is token a.
        (int128 i, int128 j) = aToB ? (p.cj, p.ci) : (p.ci, p.cj);
        (bool ok2, bytes memory r2) = p.addr.staticcall{gas: QUOTE_GAS}(
            abi.encodeWithSelector(0x556d6e9f, uint256(int256(i)), uint256(int256(j)), amt));
        if (!ok2 || r2.length < 32) {
            (ok2, r2) = p.addr.staticcall{gas: QUOTE_GAS}(abi.encodeWithSelector(0x5e0d443f, i, j, amt));
        }
        return ok2 && r2.length >= 32 ? abi.decode(r2, (uint256)) : 0;
    }

    function _quoteV2(Pool memory p, address tIn, uint256 amt) internal view returns (uint256) {
        (bool ok, bytes memory ret) = p.addr.staticcall(abi.encodeWithSelector(0x0902f1ac));
        if (!ok || ret.length < 64) return 0;
        (uint256 r0, uint256 r1) = abi.decode(ret, (uint256, uint256));
        address t0 = address(uint160(_word(p.addr, abi.encodeWithSelector(0x0dfe1681))));
        (uint256 rIn, uint256 rOut) = tIn == t0 ? (r0, r1) : (r1, r0);
        if (rIn == 0 || rOut == 0) return 0;
        uint256 feeBps = uint256(uint24(p.param));
        uint256 inFee = amt * (10000 - feeBps);
        return inFee * rOut / (rIn * 10000 + inFee);
    }

    function _quoteV3(address pool, bool zeroForOne, uint256 amt) internal returns (uint256) {
        if (amt > uint256(type(int256).max)) return 0;
        if (_word(pool, abi.encodeWithSelector(0x1a686502)) == 0) return 0; // liquidity() == 0: empty, and
        // walking an empty tick bitmap to the price limit would burn the whole gas budget
        (bool ok, bytes memory ret) = pool.call{gas: QUOTE_GAS}(
            abi.encodeWithSelector(0x128acb08, address(this), zeroForOne, int256(amt), zeroForOne ? MIN_SQRT : MAX_SQRT, bytes(""))
        );
        if (ok || ret.length != 64) return 0;
        (int256 a0, int256 a1) = abi.decode(ret, (int256, int256));
        (int256 paid, int256 got) = zeroForOne ? (a0, a1) : (a1, a0);
        if (paid < int256(amt) || got >= 0) return 0; // partial fill or nothing out
        return uint256(-got);
    }

    /// Any swap callback (uniswapV3SwapCallback, pancakeV3SwapCallback, ...): report the
    /// amounts the pool computed and undo the swap.
    fallback() external {
        assembly ("memory-safe") {
            mstore(0, calldataload(4))
            mstore(32, calldataload(36))
            revert(0, 64)
        }
    }

    // ---------------------------------------------------------------- helpers

    function _word(address to, bytes memory cd) internal view returns (uint256 w) {
        (bool ok, bytes memory ret) = to.staticcall(cd);
        if (ok && ret.length >= 32) w = abi.decode(ret, (uint256));
    }

    function _pack(Route memory r) internal pure returns (bytes memory) {
        return abi.encodePacked(
            int32(int256(r.ppm < -2e9 ? -2e9 : r.ppm)), r.pair, r.startB,
            r.buyDex, r.buyParam, r.buyPool,
            r.sellDex, r.sellParam, r.sellPool,
            uint128(r.amountIn), uint128(r.mid), uint128(r.amountOut)
        );
    }
}
