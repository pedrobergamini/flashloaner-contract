// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {PoolScanner} from "../src/scanner/PoolScanner.sol";
import {IERC20Metadata} from "../src/scanner/IPoolSources.sol";
import {MockUniswapV2Pair} from "./mocks/MockUniswapV2Pair.sol";
import {
    MockUniswapV3Pool,
    MockUniswapV3Factory,
    MockUniswapV2Factory
} from "./mocks/MockPoolSources.sol";

contract PoolScannerHarness {
    function scan(
        address base,
        address quote,
        address v3Factory,
        uint24[] memory tiers,
        address[] memory v2Factories
    ) external view returns (PoolScanner.PoolQuote[] memory) {
        return PoolScanner.scan(base, quote, v3Factory, tiers, v2Factories);
    }

    function spread(PoolScanner.PoolQuote[] memory q)
        external
        pure
        returns (PoolScanner.Spread memory)
    {
        return PoolScanner.widestSpread(q);
    }
}

contract PoolScannerTest is Test {
    // token0 < token1 by address. USDC-like 6 decimals is token0, WETH-like 18 decimals is token1,
    // matching the real mainnet ordering of USDC (0xA0b8..) and WETH (0xC02a..).
    address internal constant USDC = address(0x1000);
    address internal constant WETH = address(0x2000);
    uint256 internal constant Q96 = 1 << 96;

    PoolScannerHarness internal h;
    MockUniswapV3Factory internal v3;
    MockUniswapV2Factory internal uniV2;
    MockUniswapV2Factory internal sushi;

    function setUp() public {
        h = new PoolScannerHarness();
        v3 = new MockUniswapV3Factory();
        uniV2 = new MockUniswapV2Factory();
        sushi = new MockUniswapV2Factory();
        vm.etch(USDC, hex"00");
        vm.etch(WETH, hex"00");
        vm.mockCall(
            USDC, abi.encodeWithSelector(IERC20Metadata.decimals.selector), abi.encode(uint8(6))
        );
        vm.mockCall(
            WETH, abi.encodeWithSelector(IERC20Metadata.decimals.selector), abi.encode(uint8(18))
        );
    }

    function _v3Pool(uint24 fee, uint160 sqrtP, uint128 liq)
        internal
        returns (MockUniswapV3Pool p)
    {
        p = new MockUniswapV3Pool();
        p.set(sqrtP, liq);
        v3.setPool(USDC, WETH, fee, address(p));
    }

    function _v2Pair(MockUniswapV2Factory f, uint112 rUsdc, uint112 rWeth) internal {
        MockUniswapV2Pair p = new MockUniswapV2Pair();
        p.initialize(address(f), USDC, WETH);
        p.updateReserves(rUsdc, rWeth);
        f.setPair(USDC, WETH, address(p));
    }

    function _tiers() internal pure returns (uint24[] memory t) {
        t = new uint24[](4);
        (t[0], t[1], t[2], t[3]) = (100, 500, 3000, 10000);
    }

    function _v2s() internal view returns (address[] memory f) {
        f = new address[](2);
        (f[0], f[1]) = (address(uniV2), address(sushi));
    }

    // 2500 USDC per WETH: raw WETH-wei per USDC-unit = 1e18 / 2500e6 = 4e8, sqrt = 2e4.
    uint160 internal constant SQRT_2500 = uint160(2e4 * Q96);
    // 1600 USDC per WETH: raw = 1e18 / 1600e6 = 6.25e8, sqrt = 2.5e4.
    uint160 internal constant SQRT_1600 = uint160(25e3 * Q96);

    function testV3PriceWethInUsdc() public pure {
        assertEq(PoolScanner.v3PriceWad(SQRT_2500, false, 18, 6), 2500e18);
    }

    function testV3PriceUsdcInWeth() public pure {
        // 1 USDC = 1/2500 WETH = 0.0004 WETH
        assertEq(PoolScanner.v3PriceWad(SQRT_2500, true, 6, 18), 4e14);
    }

    function testV2PriceDecimals() public pure {
        // 1,000 WETH and 2,500,000 USDC -> 2500 USDC per WETH
        assertEq(PoolScanner.v2PriceWad(1000e18, 2_500_000e6, 18, 6), 2500e18);
    }

    function testScanFindsEveryTierAndBothV2s() public {
        _v3Pool(500, SQRT_2500, 1e18);
        _v3Pool(3000, SQRT_1600, 1e18);
        _v3Pool(10000, SQRT_2500, 0); // exists but empty
        _v2Pair(uniV2, 2_500_000e6, 1000e18);
        _v2Pair(sushi, 2_600_000e6, 1000e18);

        PoolScanner.PoolQuote[] memory q = h.scan(WETH, USDC, address(v3), _tiers(), _v2s());
        assertEq(q.length, 5, "100 tier missing, others present");
        assertEq(q[0].feePips, 500);
        assertEq(q[0].priceWad, 2500e18);
        assertEq(q[1].priceWad, 1600e18);
        assertEq(q[2].priceWad, 0, "empty pool reports 0");
        assertEq(uint8(q[3].kind), uint8(PoolScanner.Kind.V2));
        assertEq(q[3].priceWad, 2500e18);
        assertEq(q[4].priceWad, 2600e18);
        assertEq(q[3].liquidity, 1000e18, "V2 base reserve");
        assertEq(q[3].quoteDepth, 2_500_000e6, "V2 quote reserve");

        PoolScanner.Spread memory s = h.spread(q);
        assertTrue(s.found);
        assertEq(s.cheapest, 1); // 1600 in the 0.3% tier
        assertEq(s.richest, 4); // 2600 on sushi
        assertEq(s.grossPips, 625_000); // (2600-1600)/1600 = 62.5%
        assertEq(s.feePipsTotal, 6000);
        assertEq(s.netPips, 619_000);
    }

    function testSpreadNegativeWhenFeesExceedGap() public {
        _v3Pool(500, SQRT_2500, 1e18);
        _v2Pair(uniV2, 2_501_000e6, 1000e18); // 2501, 0.04% above
        PoolScanner.PoolQuote[] memory q = h.scan(WETH, USDC, address(v3), _tiers(), _v2s());
        PoolScanner.Spread memory s = h.spread(q);
        assertTrue(s.found);
        assertEq(s.grossPips, 400);
        assertEq(s.netPips, 400 - 3500);
    }

    function testNoSpreadWithOneLivePool() public {
        _v3Pool(500, SQRT_2500, 1e18);
        _v3Pool(3000, SQRT_1600, 0);
        PoolScanner.Spread memory s = h.spread(h.scan(WETH, USDC, address(v3), _tiers(), _v2s()));
        assertFalse(s.found);
    }

    function testFuzzMulDivMatchesNative(uint128 a, uint128 b, uint128 d) public pure {
        vm.assume(d != 0);
        assertEq(PoolScanner.mulDiv(a, b, d), uint256(a) * b / d);
    }

    function testMulDivWide() public pure {
        // 2^200 * 2^100 needs a 512-bit intermediate.
        assertEq(PoolScanner.mulDiv(1 << 200, 1 << 100, 1 << 64), 1 << 236);
        assertEq(
            PoolScanner.mulDiv(type(uint256).max, type(uint256).max, type(uint256).max),
            type(uint256).max
        );
    }

    /// Values read from Ethereum mainnet on 2026-12-16 (via a block explorer eth_call):
    /// USDC/WETH 0.05% V3 pool 0x88e6...5640 slot0.sqrtPriceX96 ~= 2.1594250281749414e33,
    /// USDC/WETH Uniswap V2 pair 0xB4e1...C9Dc reserves 7,523,549,545,514 / 5.5911972257068e21.
    /// Both should price WETH near 1,346 USDC; this checks the math on real numbers.
    function testMainnetSnapshotPrices() public pure {
        uint160 sqrtP = 2159425028174941400000000000000000;
        uint256 v3 = PoolScanner.v3PriceWad(sqrtP, false, 18, 6);
        assertApproxEqRel(v3, 1346.1173e18, 1e14, "V3 0.05% WETH price");
        uint256 v2 = PoolScanner.v2PriceWad(5591197225706800000000, 7523549545514, 18, 6);
        assertApproxEqRel(v2, 1345.6062e18, 1e14, "V2 WETH price");
    }
}
