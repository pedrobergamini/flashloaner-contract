// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";

interface IERC20L {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
}

interface IMorphoL {
    function flashLoan(address token, uint256 assets, bytes calldata data) external;
}

interface IUniV3PoolL {
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1);
    function fee() external view returns (uint24);
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool);
}

interface IBalVaultL {
    struct SingleSwap {
        bytes32 poolId;
        uint8 kind; // 0 = GIVEN_IN
        address assetIn;
        address assetOut;
        uint256 amount;
        bytes userData;
    }

    struct FundManagement {
        address sender;
        bool fromInternalBalance;
        address recipient;
        bool toInternalBalance;
    }

    function swap(SingleSwap calldata s, FundManagement calldata f, uint256 limit, uint256 deadline) external returns (uint256);
    function getPoolTokens(bytes32 poolId) external view returns (address[] memory, uint256[] memory, uint256);
}

interface IBalPoolL {
    function getPoolId() external view returns (bytes32);
    function getSwapFeePercentage() external view returns (uint256);
    function getNormalizedWeights() external view returns (uint256[] memory);
}

interface IQuoterV2L {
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

/// Mainnet-fork test, quotes only. Run:
///   forge test --match-contract BalancerUniWbtcLoopForkTest -vv
/// Loop: borrow WBTC from Morpho (0% fee) -> sell it for WETH on Uniswap V3 WBTC/WETH 0.05%
///       -> buy WBTC back with that WETH on Balancer V2 pool 0x0297e37f1873d2dab4487aa67cd56b58e2f27875 -> repay.
/// Prints every step in dollars for each size. "PROFIT" only prints if the loop pays back the loan with WBTC left over.
contract BalancerUniWbtcLoopForkTest is Test {
    address constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address constant UNI_WBTC_WETH_05 = 0x4585FE77225b41b697C938B018E2Ac67Ac5a20c0;
    address constant BAL_POOL = 0x0297e37f1873D2DAb4487Aa67cD56B58E2F27875; // the pool from the screenshot
    address constant BAL_VAULT = 0xBA12222222228d8Ba445958a75a0704d566BF2C8;
    address constant QUOTER_V2 = 0x61fFE014bA17989E743c5F6cB21bF9697530B21e;
    uint160 constant MIN_SQRT_PLUS_1 = 4295128740;

    error Shortfall(uint256 borrowed, uint256 wethFromUni, uint256 wethIntoBalancer, uint256 wbtcBack, uint256 uniAfter, uint256 balAfter);

    bytes32 poolId;
    uint256 usdPerWeth6; // $ per 1 WETH, 6 decimals, from Uniswap V3 USDC/WETH 0.05%

    function setUp() public {
        if (block.chainid != 1) {
            string memory url = vm.envOr("RPC_URL", string("https://ethereum-rpc.publicnode.com"));
            uint256 pin = vm.envOr("FORK_BLOCK", uint256(0)); // 0 = latest block
            if (pin == 0) vm.createSelectFork(url);
            else vm.createSelectFork(url, pin);
        }
        emit log_named_uint("fork block", block.number);
        emit log_named_uint("block time (unix)", block.timestamp);

        poolId = IBalPoolL(BAL_POOL).getPoolId();
        (, uint256[] memory bals,) = IBalVaultL(BAL_VAULT).getPoolTokens(poolId);
        (usdPerWeth6,,,) = IQuoterV2L(QUOTER_V2).quoteExactInputSingle(IQuoterV2L.Params(WETH, USDC, 1e18, 500, 0));

        emit log_named_address("sell pool: Uniswap V3 WBTC/WETH", UNI_WBTC_WETH_05);
        emit log_named_uint("   fee (500 = 0.05%)", IUniV3PoolL(UNI_WBTC_WETH_05).fee());
        emit log_named_address("buy-back pool: Balancer V2 WBTC/WETH", BAL_POOL);
        emit log_named_bytes32("   Balancer pool id", poolId);
        emit log_named_decimal_uint("   fee (%)", IBalPoolL(BAL_POOL).getSwapFeePercentage() * 100, 18);
        emit log_named_decimal_uint("   WBTC in pool", bals[0], 8);
        emit log_named_decimal_uint("   WETH in pool", bals[1], 18);
        emit log_named_decimal_uint("$ per WETH (Uniswap V3 USDC/WETH 0.05%, 1 WETH)", usdPerWeth6, 6);
        emit log_named_decimal_uint("Uniswap price BEFORE (WETH per WBTC, from slot0)", _uniPrice(), 18);
        emit log_named_decimal_uint("Balancer price BEFORE (WETH per WBTC, balances x weights)", _balPrice(), 18);
        emit log_named_decimal_uint("WBTC Morpho can lend (max borrow)", IERC20L(WBTC).balanceOf(MORPHO), 8);
    }

    /// Uniswap pool's own price from slot0: WETH per 1 WBTC, 18 decimals.
    function _uniPrice() public view returns (uint256) {
        (uint160 sq,,,,,,) = IUniV3PoolL(UNI_WBTC_WETH_05).slot0();
        uint256 p = uint256(sq) * uint256(sq) >> 96; // token1/token0 raw, times 2^96
        return p * 1e8 / (1 << 96); // WETH wei per 1 WBTC
    }

    /// Balancer pool's own spot price from balances and weights: WETH per 1 WBTC, 18 decimals.
    function _balPrice() public view returns (uint256) {
        (, uint256[] memory b,) = IBalVaultL(BAL_VAULT).getPoolTokens(poolId);
        uint256[] memory w = IBalPoolL(BAL_POOL).getNormalizedWeights();
        if (b[0] == 0) return 0;
        return (b[1] * w[0] / w[1]) * 1e8 / b[0];
    }

    function _usd(uint256 weth) internal view returns (uint256) {
        return weth * usdPerWeth6 / 1e18;
    }

    function test_sizes() public {
        uint256[8] memory sizes = [
            uint256(960), // 0.0000096 WBTC, about $0.42: the best size by the pool math
            3_000, // 0.00003 WBTC, about $1.30
            30_000, // 0.0003 WBTC, about $13
            300_000, // 0.003 WBTC, about all the WBTC Balancer holds
            2_264_000, // 0.02264 WBTC, about $1,000
            22_640_000, // 0.2264 WBTC, about $10,000
            2_264_000_000, // 22.64 WBTC, about $1,000,000
            IERC20L(WBTC).balanceOf(MORPHO) // max borrow
        ];
        for (uint256 i; i < sizes.length; i++) {
            emit log("------------------------------------------------");
            try this.runLoop(sizes[i]) returns (uint256 back, uint256 wethUni, uint256 wethBal) {
                _print(sizes[i], wethUni, wethBal, back, _uniAfter, _balAfter);
                emit log_named_decimal_uint("   PROFIT (WBTC)", back - sizes[i], 8);
            } catch (bytes memory err) {
                if (bytes4(err) != Shortfall.selector) {
                    emit log_named_decimal_uint("1. WBTC borrowed from Morpho", sizes[i], 8);
                    emit log("   reverted inside a swap (pool cannot take this size)");
                    continue;
                }
                bytes memory a = new bytes(err.length - 4);
                for (uint256 j; j < a.length; j++) a[j] = err[j + 4];
                (uint256 borrowed, uint256 wethUni, uint256 wethBal, uint256 back, uint256 ua, uint256 ba) =
                    abi.decode(a, (uint256, uint256, uint256, uint256, uint256, uint256));
                _print(borrowed, wethUni, wethBal, back, ua, ba);
            }
        }
    }

    function _print(uint256 borrowed, uint256 wethUni, uint256 wethBal, uint256 back, uint256 uniAfter, uint256 balAfter)
        internal
    {
        uint256 usdPerWbtc6 = borrowed == 0 ? 0 : _usd(wethUni) * 1e8 / borrowed; // Uniswap's own sale price
        emit log_named_decimal_uint("1. WBTC borrowed from Morpho", borrowed, 8);
        emit log_named_decimal_uint("   worth ($, at Uniswap's sale price)", borrowed * usdPerWbtc6 / 1e8, 6);
        emit log_named_decimal_uint("2. WETH from selling it on Uniswap V3 0.05%", wethUni, 18);
        emit log_named_decimal_uint("   ($)", _usd(wethUni), 6);
        emit log_named_decimal_uint("   Uniswap price (WETH per WBTC)", borrowed == 0 ? 0 : wethUni * 1e8 / borrowed, 18);
        emit log_named_decimal_uint("3. WETH sent to Balancer (it caps each swap at 30% of its WETH)", wethBal, 18);
        emit log_named_decimal_uint("4. WBTC bought back on Balancer", back, 8);
        emit log_named_decimal_uint("   Balancer price (WETH per WBTC)", back == 0 ? 0 : wethBal * 1e8 / back, 18);
        emit log_named_decimal_uint("   Uniswap price AFTER (WETH per WBTC)", uniAfter, 18);
        emit log_named_decimal_uint("   Balancer price AFTER (WETH per WBTC)", balAfter, 18);
        if (back >= borrowed) {
            emit log_named_decimal_uint("   PROFIT ($)", (back - borrowed) * usdPerWbtc6 / 1e8, 6);
        } else {
            emit log_named_decimal_uint("   SHORT, cannot repay (WBTC)", borrowed - back, 8);
            emit log_named_decimal_uint("   LOSS ($)", (borrowed - back) * usdPerWbtc6 / 1e8, 6);
        }
    }

    /// One transaction, many swaps: run it with
    ///   forge test --match-test test_repeatedSwaps -vv
    function test_repeatedSwaps() public {
        uint256[4] memory chunks = [uint256(240), 480, 960, 3_000]; // sats per round (about $0.11, $0.21, $0.42, $1.32)
        for (uint256 c; c < chunks.length; c++) {
            for (uint256 n = 1; n <= 5; n++) {
                emit log("------------------------------------------------");
                emit log_named_uint("sats per round", chunks[c]);
                emit log_named_uint("rounds in this one transaction", n);
                uint256 g = gasleft();
                try this.runRepeated(chunks[c], n) returns (uint256 back, uint256 wethUni, uint256 wethBal) {
                    uint256 used = g - gasleft();
                    _print(chunks[c] * n, wethUni, wethBal, back, _uniAfter, _balAfter);
                    _gas(used);
                } catch (bytes memory err) {
                    uint256 used = g - gasleft();
                    if (bytes4(err) != Shortfall.selector) {
                        emit log("   reverted inside a swap");
                        continue;
                    }
                    bytes memory a = new bytes(err.length - 4);
                    for (uint256 j; j < a.length; j++) a[j] = err[j + 4];
                    (uint256 borrowed, uint256 wu, uint256 wb, uint256 back, uint256 ua, uint256 ba) =
                        abi.decode(a, (uint256, uint256, uint256, uint256, uint256, uint256));
                    _print(borrowed, wu, wb, back, ua, ba);
                    _gas(used);
                }
            }
        }
    }

    function _gas(uint256 used) internal {
        uint256 gasPrice = vm.envOr("GAS_PRICE_WEI", uint256(block.basefee + 1e7));
        emit log_named_uint("   gas used (approx)", used);
        emit log_named_decimal_uint("   gas cost ($)", _usd(used * gasPrice), 6);
    }

    // ---- the loop itself ----

    uint256 private _wethUni;
    uint256 private _wethBal;
    uint256 private _uniAfter;
    uint256 private _balAfter;

    function runLoop(uint256 amount) external returns (uint256 back, uint256 wethUni, uint256 wethBal) {
        require(msg.sender == address(this), "self only");
        uint256 before = IERC20L(WBTC).balanceOf(address(this));
        IMorphoL(MORPHO).flashLoan(WBTC, amount, abi.encode(amount, uint256(1)));
        back = IERC20L(WBTC).balanceOf(address(this)) - before + amount; // what came back before repaying
        return (back, _wethUni, _wethBal);
    }

    /// Same loop, but split into `rounds` back-to-back pairs of swaps inside ONE flash-loan transaction.
    function runRepeated(uint256 chunk, uint256 rounds) external returns (uint256 back, uint256 wethUni, uint256 wethBal) {
        require(msg.sender == address(this), "self only");
        uint256 amount = chunk * rounds;
        uint256 before = IERC20L(WBTC).balanceOf(address(this));
        IMorphoL(MORPHO).flashLoan(WBTC, amount, abi.encode(chunk, rounds));
        back = IERC20L(WBTC).balanceOf(address(this)) - before + amount;
        return (back, _wethUni, _wethBal);
    }

    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external {
        require(msg.sender == MORPHO, "not morpho");
        (uint256 chunk, uint256 rounds) = abi.decode(data, (uint256, uint256));
        uint256 wethUni;
        uint256 wethBal;
        uint256 back;
        for (uint256 r; r < rounds; r++) {
            // 2. Sell one chunk of WBTC on Uniswap V3 0.05% (WBTC is token0, so zeroForOne = true).
            (, int256 a1) = IUniV3PoolL(UNI_WBTC_WETH_05).swap(address(this), true, int256(chunk), MIN_SQRT_PLUS_1, "");
            uint256 got = uint256(-a1);
            wethUni += got;
            // 3. Buy WBTC back on the Balancer pool. Balancer refuses a swap above 30% of the pool's WETH.
            (, uint256[] memory bals,) = IBalVaultL(BAL_VAULT).getPoolTokens(poolId);
            uint256 maxIn = bals[1] * 3 / 10;
            uint256 inAmt = got < maxIn ? got : maxIn;
            wethBal += inAmt;
            uint256 wbtcStart = IERC20L(WBTC).balanceOf(address(this));
            IERC20L(WETH).approve(BAL_VAULT, inAmt);
            IBalVaultL(BAL_VAULT).swap(
                IBalVaultL.SingleSwap(poolId, 0, WETH, WBTC, inAmt, ""),
                IBalVaultL.FundManagement(address(this), false, address(this), false),
                0,
                block.timestamp
            );
            back += IERC20L(WBTC).balanceOf(address(this)) - wbtcStart;
        }

        // 4. Repay, or revert with every step so the test can print it.
        if (back < assets) revert Shortfall(assets, wethUni, wethBal, back, _uniPrice(), _balPrice());
        _wethUni = wethUni;
        _wethBal = wethBal;
        _uniAfter = _uniPrice();
        _balAfter = _balPrice();
        IERC20L(WBTC).approve(MORPHO, assets);
    }

    function uniswapV3SwapCallback(int256 a0, int256, bytes calldata) external {
        require(msg.sender == UNI_WBTC_WETH_05, "not pool");
        if (a0 > 0) IERC20L(WBTC).transfer(msg.sender, uint256(a0));
    }
}
