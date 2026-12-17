// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {WbtcWethTwoPoolArb} from "../src/live/WbtcWethTwoPoolArb.sol";

interface IQuoterV2T {
    function quoteExactInputSingle(address tokenIn, address tokenOut, uint256 amountIn, uint24 fee, uint160 limit)
        external
        returns (uint256 amountOut, uint160, uint32, uint256);
}

interface IPoolT {
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool);
    function fee() external view returns (uint24);
}

/// Mainnet-fork test at the LATEST block. Run:
///   forge test --match-contract WbtcWethTwoPoolArbForkTest -vv
/// Borrow WBTC or WETH, both directions, $1K/$10K/$50K/$100K; prints each step and the P/L in dollars.
contract WbtcWethTwoPoolArbForkTest is Test {
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant QUOTER_V2 = 0x61fFE014bA17989E743c5F6cB21bF9697530B21e;

    WbtcWethTwoPoolArb arb;
    uint256 usdPerWeth6;

    function setUp() public {
        if (block.chainid != 1) {
            string memory url = vm.envOr("RPC_URL", string("https://ethereum-rpc.publicnode.com"));
            uint256 pin = vm.envOr("FORK_BLOCK", uint256(0));
            if (pin == 0) vm.createSelectFork(url);
            else vm.createSelectFork(url, pin);
        }
        arb = new WbtcWethTwoPoolArb();
        (usdPerWeth6,,,) = IQuoterV2T(QUOTER_V2).quoteExactInputSingle(WETH, USDC, 1e18, 500, 0);
        emit log_named_uint("fork block", block.number);
        emit log_named_uint("block time (unix)", block.timestamp);
        emit log_named_decimal_uint("$ per WETH (Uniswap V3 USDC/WETH 0.05%)", usdPerWeth6, 6);
        _pool("POOL_A", arb.POOL_A());
        _pool("POOL_B", arb.POOL_B());
    }

    function _pool(string memory name, address p) internal {
        (uint160 sq,,,,,,) = IPoolT(p).slot0();
        uint256 wethPerWbtc = (uint256(sq) * uint256(sq) >> 96) * 1e8 / (1 << 96); // 18 decimals
        emit log_named_address(name, p);
        emit log_named_uint("   fee (Uniswap units, 10000 = 1%)", IPoolT(p).fee());
        emit log_named_decimal_uint("   pool price ($ per WBTC, before fees)", wethPerWbtc * usdPerWeth6 / 1e18, 6);
    }

    function _usd(uint256 weth) internal view returns (uint256) {
        return weth * usdPerWeth6 / 1e18;
    }

    function test_allRoutes() public {
        (uint160 sq,,,,,,) = IPoolT(arb.POOL_B()).slot0();
        uint256 wethPerWbtc = (uint256(sq) * uint256(sq) >> 96) * 1e8 / (1 << 96);
        uint256 usdPerWbtc6 = wethPerWbtc * usdPerWeth6 / 1e18;
        uint256[4] memory usd = [uint256(1_000), 10_000, 50_000, 100_000];
        for (uint256 r; r < 4; r++) {
            bool borrowWbtc = r < 2;
            bool firstOnA = r % 2 == 0;
            for (uint256 i; i < 4; i++) {
                uint256 amt = borrowWbtc ? usd[i] * 1e6 * 1e8 / usdPerWbtc6 : usd[i] * 1e6 * 1e18 / usdPerWeth6;
                emit log("------------------------------------------------");
                if (borrowWbtc) {
                    emit log(firstOnA ? "BORROW WBTC, sell on POOL_A (Uni 1%), buy back on POOL_B" : "BORROW WBTC, sell on POOL_B, buy back on POOL_A (Uni 1%)");
                } else {
                    emit log(firstOnA ? "BORROW WETH, buy WBTC on POOL_A (Uni 1%), sell on POOL_B" : "BORROW WETH, buy WBTC on POOL_B, sell on POOL_A (Uni 1%)");
                }
                emit log_named_uint("size ($)", usd[i]);
                try arb.run(borrowWbtc, firstOnA, amt, 0) {
                    emit log("   PROFIT: see the Profit event in the -vvvv trace");
                } catch (bytes memory err) {
                    if (bytes4(err) != WbtcWethTwoPoolArb.Shortfall.selector) {
                        emit log("   reverted inside a swap");
                        continue;
                    }
                    bytes memory a = new bytes(err.length - 4);
                    for (uint256 j; j < a.length; j++) a[j] = err[j + 4];
                    (uint256 borrowed, uint256 mid, uint256 back,) = abi.decode(a, (uint256, uint256, uint256, uint256));
                    if (borrowWbtc) {
                        emit log_named_decimal_uint("1. WBTC borrowed", borrowed, 8);
                        emit log_named_decimal_uint("2. WETH after swap 1", mid, 18);
                        emit log_named_decimal_uint("3. WBTC after swap 2", back, 8);
                        emit log_named_decimal_uint("   LOSS ($)", borrowed > back ? (borrowed - back) * usdPerWbtc6 / 1e8 : 0, 6);
                    } else {
                        emit log_named_decimal_uint("1. WETH borrowed", borrowed, 18);
                        emit log_named_decimal_uint("2. WBTC after swap 1", mid, 8);
                        emit log_named_decimal_uint("3. WETH after swap 2", back, 18);
                        emit log_named_decimal_uint("   LOSS ($)", borrowed > back ? _usd(borrowed - back) : 0, 6);
                    }
                }
            }
        }
    }

    function test_onlyOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(WbtcWethTwoPoolArb.NotOwner.selector);
        arb.run(true, true, 1e6, 0);
    }
}
