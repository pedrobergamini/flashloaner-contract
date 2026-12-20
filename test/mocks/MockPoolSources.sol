// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

contract MockUniswapV3Pool {
    uint160 public sqrtPriceX96;
    uint128 public liquidity;

    function set(uint160 sqrtPriceX96_, uint128 liquidity_) external {
        sqrtPriceX96 = sqrtPriceX96_;
        liquidity = liquidity_;
    }

    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool) {
        return (sqrtPriceX96, 0, 0, 0, 0, 0, true);
    }
}

contract MockUniswapV3Factory {
    mapping(bytes32 => address) internal pools;

    function setPool(address a, address b, uint24 fee, address pool) external {
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        pools[keccak256(abi.encode(t0, t1, fee))] = pool;
    }

    function getPool(address a, address b, uint24 fee) external view returns (address) {
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        return pools[keccak256(abi.encode(t0, t1, fee))];
    }
}

contract MockUniswapV2Factory {
    mapping(bytes32 => address) internal pairs;

    function setPair(address a, address b, address pair) external {
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        pairs[keccak256(abi.encode(t0, t1))] = pair;
    }

    function getPair(address a, address b) external view returns (address) {
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        return pairs[keccak256(abi.encode(t0, t1))];
    }
}
