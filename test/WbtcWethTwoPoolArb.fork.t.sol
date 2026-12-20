// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {WbtcWethTwoPoolArb} from "../src/live/WbtcWethTwoPoolArb.sol";

interface IQuoterV2T {
    struct Params {
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint24 fee;
        uint160 sqrtPriceLimitX96;
    }

    function quoteExactInputSingle(Params memory p)
        external
        returns (uint256 amountOut, uint160, uint32, uint256);
}

interface IERC20T {
    function balanceOf(address) external view returns (uint256);
}

interface IPoolT {
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool);
    function fee() external view returns (uint24);
}

/// Mainnet-fork test at the LATEST block. Run:
///   forge test --match-contract WbtcWethTwoPoolArbForkTest -vv
/// Borrows both WBTC and WETH at $1K/$10K/$20K/$50K each; prints the P/L in dollars.
contract WbtcWethTwoPoolArbForkTest is Test {
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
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
        (usdPerWeth6,,,) = IQuoterV2T(QUOTER_V2).quoteExactInputSingle(IQuoterV2T.Params(WETH, USDC, 1e18, 500, 0));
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

    /// Borrow $X of WBTC AND $X of WETH; buy WBTC on POOL_A, sell WBTC on POOL_B; repay both.
    function test_borrowBoth() public {
        (uint160 sq,,,,,,) = IPoolT(arb.POOL_B()).slot0();
        uint256 wethPerWbtc = (uint256(sq) * uint256(sq) >> 96) * 1e8 / (1 << 96);
        uint256 usdPerWbtc6 = wethPerWbtc * usdPerWeth6 / 1e18;
        uint256[4] memory usd = [uint256(1_000), 10_000, 20_000, 50_000];
        for (uint256 i; i < 4; i++) {
            uint256 wbtcAmt = usd[i] * 1e6 * 1e8 / usdPerWbtc6;
            uint256 wethAmt = usd[i] * 1e6 * 1e18 / usdPerWeth6;
            emit log("------------------------------------------------");
            emit log_named_uint("borrow this many $ of EACH token", usd[i]);
            uint256 b0 = IERC20T(WBTC).balanceOf(address(this));
            uint256 e0 = IERC20T(WETH).balanceOf(address(this));
            try arb.go(wbtcAmt, wethAmt, 0, 0) {
                uint256 gb = IERC20T(WBTC).balanceOf(address(this)) - b0;
                uint256 ge = IERC20T(WETH).balanceOf(address(this)) - e0;
                emit log_named_decimal_uint("   extra WBTC", gb, 8);
                emit log_named_decimal_uint("   extra WETH", ge, 18);
                emit log_named_decimal_uint("   PROFIT ($)", gb * usdPerWbtc6 / 1e8 + _usd(ge), 6);
            } catch (bytes memory err) {
                if (bytes4(err) != WbtcWethTwoPoolArb.NotEnough.selector) {
                    emit log("   reverted inside a swap");
                    continue;
                }
                bytes memory a = new bytes(err.length - 4);
                for (uint256 j; j < a.length; j++) a[j] = err[j + 4];
                (uint256 wbB, uint256 wbH, uint256 weB, uint256 weH) = abi.decode(a, (uint256, uint256, uint256, uint256));
                emit log_named_decimal_uint("1. WBTC borrowed", wbB, 8);
                emit log_named_decimal_uint("   WBTC on hand at the end", wbH, 8);
                emit log_named_decimal_uint("2. WETH borrowed", weB, 18);
                emit log_named_decimal_uint("   WETH on hand at the end", weH, 18);
                int256 net = (int256(wbH) - int256(wbB)) * int256(usdPerWbtc6) / 1e8
                    + (int256(weH) - int256(weB)) * int256(usdPerWeth6) / 1e18;
                emit log_named_decimal_int("   NET P/L ($, both tokens)", net, 6);
            }
        }
    }

    /// The default trade: go20k() = borrow ~$20,000 WBTC + ~$20,000 WETH, buy on POOL_A, sell on POOL_B.
    /// Run just this one:  forge test --match-test test_go20k -vv
    function test_go20k() public {
        (uint160 sq,,,,,,) = IPoolT(arb.POOL_B()).slot0();
        uint256 usdPerWbtc6 = ((uint256(sq) * uint256(sq) >> 96) * 1e8 / (1 << 96)) * usdPerWeth6 / 1e18;
        emit log("go20k(): borrow 0.45 WBTC + 14.7 WETH, BUY WBTC on POOL_A, SELL WBTC on POOL_B, repay both");
        uint256 b0 = IERC20T(WBTC).balanceOf(address(this));
        uint256 e0 = IERC20T(WETH).balanceOf(address(this));
        try arb.go20k() {
            uint256 gb = IERC20T(WBTC).balanceOf(address(this)) - b0;
            uint256 ge = IERC20T(WETH).balanceOf(address(this)) - e0;
            emit log_named_decimal_uint("RESULT: PROFIT ($)", gb * usdPerWbtc6 / 1e8 + _usd(ge), 6);
        } catch (bytes memory err) {
            if (bytes4(err) != WbtcWethTwoPoolArb.NotEnough.selector) {
                emit log("RESULT: reverted inside a swap");
                return;
            }
            bytes memory a = new bytes(err.length - 4);
            for (uint256 j; j < a.length; j++) a[j] = err[j + 4];
            (uint256 wbB, uint256 wbH, uint256 weB, uint256 weH) = abi.decode(a, (uint256, uint256, uint256, uint256));
            emit log_named_decimal_uint("WBTC borrowed ($)", wbB * usdPerWbtc6 / 1e8, 6);
            emit log_named_decimal_uint("WBTC at the end ($)", wbH * usdPerWbtc6 / 1e8, 6);
            emit log_named_decimal_uint("WETH borrowed ($)", _usd(weB), 6);
            emit log_named_decimal_uint("WETH at the end ($)", _usd(weH), 6);
            int256 net = (int256(wbH) - int256(wbB)) * int256(usdPerWbtc6) / 1e8
                + (int256(weH) - int256(weB)) * int256(usdPerWeth6) / 1e18;
            emit log_named_decimal_int("RESULT: NET P/L ($) - trade cancelled, only gas lost", net, 6);
        }
    }

    function test_onlyOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(WbtcWethTwoPoolArb.NotOwner.selector);
        arb.go(1e6, 1e15, 0, 0);
    }
}
