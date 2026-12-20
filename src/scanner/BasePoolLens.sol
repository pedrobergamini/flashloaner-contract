// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

interface ILensTargets {
    function getL1FeeUpperBound(uint256) external view returns (uint256);
    function decimals() external view returns (uint8);
    function getPool(address, address, uint24) external view returns (address);
    function getPool(address, address, int24) external view returns (address);
    function getPool(address, address, bool) external view returns (address);
    function getPair(address, address) external view returns (address);
    function slot0() external view returns (uint160);
    function liquidity() external view returns (uint128);
    function tickSpacing() external view returns (int24);
    function fee() external view returns (uint24);
    function getReserves() external view returns (uint112, uint112, uint32);
    function getFee(address, bool) external view returns (uint256);
    function balanceOf(address) external view returns (uint256);
}

/// @notice Deploy-less, read-only lens for Base (chain 8453). It is never deployed: its creation
/// code is sent as the `data` of an `eth_call` with no `to`, the constructor reads every pool of
/// every pair below across the Base DEXes, and returns the raw state as ABI-encoded bytes.
/// One eth_call = one consistent block. `scanner/base/base_scan.py` builds the call and decodes it.
///
/// The return data is tightly packed (an eth_call that creates a contract may return at most
/// 24,576 bytes), big-endian:
///   header: blockNumber u64 | timestamp u64 | baseFee u128 | l1FeeUpperBound u128 | decimals u8 x7
///   then per pool (POOL_BYTES = 130):
///     pair u8 | dex u8 | param i24 | pool address | feePips u24 | sqrtPriceX96 u160 | tick i24 |
///     liquidity u128 | tickSpacing u24 | reserve0 u112 | reserve1 u112 | balBase u128 | balQuote u128
/// token0 is not returned: every DEX here orders a pool's tokens by address.
///
/// Every external read is a low-level staticcall, so a missing pool, a factory that does not
/// exist or a pool with a different ABI only drops that pool instead of reverting the scan.
contract BasePoolLens {
    struct PoolState {
        uint8 pair; // index into pairs()
        uint8 dex; // index into the DEX table (see dexes())
        int24 param; // V3 fee tier (pips), Slipstream tick spacing, or 0/1 for Aerodrome volatile/stable
        address pool;
        uint256 feePips; // 1_000_000 = 100%
        uint256 sqrtPriceX96; // 0 for reserve-based pools
        int256 tick;
        uint256 liquidity; // in-range liquidity for V3 / Slipstream
        uint256 tickSpacing;
        uint256 reserve0; // reserve-based pools only
        uint256 reserve1;
        uint256 balBase; // ERC20 balanceOf(pool) of the pair's base token
        uint256 balQuote; // ...and of its quote token
    }

    address internal constant GAS_PRICE_ORACLE = 0x420000000000000000000000000000000000000F;
    uint256 internal constant L1_TX_BYTES = 600;

    // DEX kinds
    uint8 internal constant V3 = 0; // getPool(a,b,uint24 fee)
    uint8 internal constant CL = 1; // getPool(a,b,int24 tickSpacing)  Aerodrome Slipstream
    uint8 internal constant SOLID = 2; // getPool(a,b,bool stable)     Aerodrome classic
    uint8 internal constant V2 = 3; // getPair(a,b)

    constructor() {
        address[7] memory t = tokens();
        bytes memory out = abi.encodePacked(
            uint64(block.number),
            uint64(block.timestamp),
            uint128(block.basefee),
            uint128(
                _word(
                    GAS_PRICE_ORACLE,
                    abi.encodeWithSelector(ILensTargets.getL1FeeUpperBound.selector, L1_TX_BYTES),
                    0
                )
            )
        );
        for (uint256 i; i < 7; ++i) {
            out = abi.encodePacked(
                out, uint8(_word(t[i], abi.encodeWithSelector(ILensTargets.decimals.selector), 0))
            );
        }
        uint8[2][] memory p = pairs();
        for (uint256 i; i < p.length; ++i) {
            out = _scanPair(out, uint8(i), t[p[i][0]], t[p[i][1]]);
        }
        assembly ("memory-safe") {
            return(add(out, 32), mload(out))
        }
    }

    function tokens() internal pure returns (address[7] memory) {
        return [
            0x4200000000000000000000000000000000000006, // 0 WETH
            0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913, // 1 USDC
            0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf, // 2 cbBTC
            0x940181a94A35A4569E4529A3CDfB74e38FD98631, // 3 AERO
            0x2Ae3F1Ec7F1F5012CFEab0185bfc7aa3cf0DEc22, // 4 cbETH
            0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452, // 5 wstETH
            0x50c5725949A6F0c72E6C4a641F24049A917DB0Cb // 6 DAI
        ];
    }

    /// @dev (base, quote) token indexes. Prices are reported as quote per 1 base.
    function pairs() internal pure returns (uint8[2][] memory p) {
        p = new uint8[2][](7);
        p[0] = [0, 1]; // WETH/USDC
        p[1] = [2, 1]; // cbBTC/USDC
        p[2] = [2, 0]; // cbBTC/WETH
        p[3] = [3, 1]; // AERO/USDC
        p[4] = [3, 0]; // AERO/WETH
        p[5] = [5, 0]; // wstETH/WETH
        p[6] = [4, 0]; // cbETH/WETH
    }

    function dexes()
        internal
        pure
        returns (address[] memory f, uint8[] memory k, int24[][] memory ps)
    {
        f = new address[](9);
        k = new uint8[](9);
        ps = new int24[][](9);
        // 0 Uniswap V3
        (f[0], k[0], ps[0]) = (0x33128a8fC17869897dcE68Ed026d694621f6FDfD, V3, _l(100, 500, 3000, 10000));
        // 1 SushiSwap V3
        (f[1], k[1], ps[1]) = (0xc35DADB65012eC5796536bD9864eD8773aBc74C4, V3, _l(100, 500, 3000, 10000));
        // 2 PancakeSwap V3
        (f[2], k[2], ps[2]) = (0x0BFbCF9fa4f9C56B0F40a671Ad40E0805A091865, V3, _l(100, 500, 2500, 10000));
        // 3 BaseSwap V3 (BaseX)
        (f[3], k[3], ps[3]) = (0x38015D05f4fEC8AFe15D7cc0386a126574e8077B, V3, _l(80, 450, 2500, 10000));
        // 4 Aerodrome Slipstream
        int24[] memory ts = new int24[](6);
        (ts[0], ts[1], ts[2], ts[3], ts[4], ts[5]) = (1, 10, 50, 100, 200, 2000);
        (f[4], k[4], ps[4]) = (0x5e7BB104d84c7CB9B682AaC2F3d509f5F406809A, CL, ts);
        // 5 Aerodrome classic: volatile (0) and stable (1)
        int24[] memory vs = new int24[](2);
        vs[1] = 1;
        (f[5], k[5], ps[5]) = (0x420DD381b31aEf6683db6B902084cB0FFECe40Da, SOLID, vs);
        // 6 Uniswap V2, 7 SushiSwap V2, 8 BaseSwap V2 (param = fee in pips)
        (f[6], k[6], ps[6]) = (0x8909Dc15e40173Ff4699343b6eB8132c65e18eC6, V2, _one(3000));
        (f[7], k[7], ps[7]) = (0x71524B4f93c58fcbF659783284E38825f0622859, V2, _one(3000));
        (f[8], k[8], ps[8]) = (0xFDa619b6d20975be80A10332cD39b9a4b0FAa8BB, V2, _one(2500));
    }

    function _scanPair(bytes memory out, uint8 pairIdx, address a, address b)
        private
        view
        returns (bytes memory)
    {
        (address[] memory fac, uint8[] memory kind, int24[][] memory params) = dexes();
        for (uint256 d; d < fac.length; ++d) {
            for (uint256 k; k < params[d].length; ++k) {
                int24 param = params[d][k];
                address pool = _find(fac[d], kind[d], a, b, param);
                if (pool == address(0) || pool.code.length == 0) continue;
                PoolState memory s;
                (s.pair, s.dex, s.param, s.pool) = (pairIdx, uint8(d), param, pool);
                _read(s, fac[d], kind[d], a, b);
                out = bytes.concat(out, _pack(s));
            }
        }
        return out;
    }

    function _pack(PoolState memory s) private pure returns (bytes memory) {
        return bytes.concat(
            abi.encodePacked(
                s.pair, s.dex, s.param, s.pool, uint24(s.feePips), uint160(s.sqrtPriceX96)
            ),
            abi.encodePacked(
                int24(s.tick),
                uint128(s.liquidity),
                uint24(s.tickSpacing),
                uint112(s.reserve0),
                uint112(s.reserve1),
                uint128(s.balBase),
                uint128(s.balQuote)
            )
        );
    }

    function _find(address factory, uint8 kind, address a, address b, int24 param)
        private
        view
        returns (address)
    {
        bytes memory c;
        if (kind == V3) {
            c = abi.encodeWithSelector(bytes4(keccak256("getPool(address,address,uint24)")), a, b, uint24(param));
        } else if (kind == CL) {
            c = abi.encodeWithSelector(bytes4(keccak256("getPool(address,address,int24)")), a, b, param);
        } else if (kind == SOLID) {
            c = abi.encodeWithSelector(bytes4(keccak256("getPool(address,address,bool)")), a, b, param == 1);
        } else {
            c = abi.encodeWithSelector(ILensTargets.getPair.selector, a, b);
        }
        return address(uint160(_word(factory, c, 0)));
    }

    function _read(PoolState memory s, address factory, uint8 kind, address base, address quote)
        private
        view
    {
        address pool = s.pool;
        if (kind == V3 || kind == CL) {
            bytes memory slot0 = abi.encodeWithSelector(ILensTargets.slot0.selector);
            s.sqrtPriceX96 = _word(pool, slot0, 0);
            s.tick = int256(int24(int256(_word(pool, slot0, 1))));
            s.liquidity = _word(pool, abi.encodeWithSelector(ILensTargets.liquidity.selector), 0);
            s.tickSpacing = _word(pool, abi.encodeWithSelector(ILensTargets.tickSpacing.selector), 0);
            s.feePips = kind == CL
                ? _word(pool, abi.encodeWithSelector(ILensTargets.fee.selector), 0)
                : uint256(uint24(s.param));
        } else {
            bytes memory r = abi.encodeWithSelector(ILensTargets.getReserves.selector);
            (s.reserve0, s.reserve1) = (_word(pool, r, 0), _word(pool, r, 1));
            s.feePips = kind == SOLID
                // Aerodrome reports the fee in basis points (30 = 0.30%)
                ? _word(factory, abi.encodeWithSelector(ILensTargets.getFee.selector, pool, s.param == 1), 0)
                    * 100
                : uint256(uint24(s.param));
        }
        bytes memory bal = abi.encodeWithSelector(ILensTargets.balanceOf.selector, pool);
        s.balBase = _word(base, bal, 0);
        s.balQuote = _word(quote, bal, 0);
    }

    /// @dev Word `i` of the return data of a staticcall, or 0 if the call failed or returned less.
    function _word(address target, bytes memory data, uint256 i) private view returns (uint256 w) {
        (bool ok, bytes memory ret) = target.staticcall(data);
        if (!ok || ret.length < 32 * (i + 1)) return 0;
        assembly ("memory-safe") {
            w := mload(add(ret, add(32, mul(32, i))))
        }
    }

    function _l(int24 a, int24 b, int24 c, int24 d) private pure returns (int24[] memory l) {
        l = new int24[](4);
        (l[0], l[1], l[2], l[3]) = (a, b, c, d);
    }

    function _one(int24 a) private pure returns (int24[] memory l) {
        l = new int24[](1);
        l[0] = a;
    }
}
