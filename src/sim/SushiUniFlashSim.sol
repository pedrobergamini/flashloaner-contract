// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// Read-only simulation of a WBTC flash-loan arbitrage between two Ethereum V3 pools for WBTC/WETH
/// (SushiSwap V3 0.3% and Uniswap V3 0.05% / 0.3%).
///
/// Route: flash-borrow WBTC from Morpho Blue (0 fee), sell it for WETH on `sellPool`, spend all of
/// that WETH buying WBTC back on `buyPool`, repay Morpho. Real pool swaps run, so the amounts are the
/// pools' own executable prices including their fees and price impact.
///
/// Run with eth_call and a state override that puts this runtime code at an empty address. Nothing
/// is deployed or sent, and the contract holds no funds. If the route can't repay the loan, the call
/// reverts with Shortfall(borrowed, wethFromSell, wbtcFromBuy).
interface IV3Pool {
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1);
}

interface IMorpho {
    function flashLoan(address token, uint256 assets, bytes calldata data) external;
}

interface IERC20 {
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
}

contract SushiUniFlashSim {
    address constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599; // token0 in every pool here
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2; // token1
    address constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;

    address constant SUSHI_V3_30 = 0x7486FF76F69872D27b22dadA4078Bd55b36A5324;
    address constant UNI_V3_05 = 0x4585FE77225b41b697C938B018E2Ac67Ac5a20c0;
    address constant UNI_V3_30 = 0xCBCdF9626bC03E24f779434178A73a0B4bad62eD;

    uint160 constant MIN_SQRT = 4295128740; // TickMath.MIN_SQRT_RATIO + 1
    uint160 constant MAX_SQRT = 1461446703485210103287273052203988822378723970341; // MAX_SQRT_RATIO - 1

    error Shortfall(uint256 borrowed, uint256 wethFromSell, uint256 wbtcFromBuy);
    error UnknownPool();

    uint256 wethMid;
    uint256 wbtcBack;

    function _known(address p) internal pure returns (bool) {
        return p == SUSHI_V3_30 || p == UNI_V3_05 || p == UNI_V3_30;
    }

    /// Returns (borrowed WBTC, WETH from the sell, WBTC from the buy, WBTC profit).
    function run(address sellPool, address buyPool, uint256 wbtcAmount)
        external
        returns (uint256, uint256, uint256, uint256)
    {
        if (!_known(sellPool) || !_known(buyPool)) revert UnknownPool();
        IMorpho(MORPHO).flashLoan(WBTC, wbtcAmount, abi.encode(sellPool, buyPool));
        return (wbtcAmount, wethMid, wbtcBack, wbtcBack - wbtcAmount);
    }

    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external {
        require(msg.sender == MORPHO, "only morpho");
        (address sellPool, address buyPool) = abi.decode(data, (address, address));

        // Sell WBTC (token0) for WETH: exact input, zeroForOne.
        (, int256 a1) = IV3Pool(sellPool).swap(address(this), true, int256(assets), MIN_SQRT, "");
        uint256 weth = uint256(-a1);

        // Buy WBTC back with all the WETH: exact input, oneForZero.
        (int256 b0,) = IV3Pool(buyPool).swap(address(this), false, int256(weth), MAX_SQRT, "");
        uint256 back = uint256(-b0);

        if (back < assets) revert Shortfall(assets, weth, back);
        wethMid = weth;
        wbtcBack = back;
        IERC20(WBTC).approve(MORPHO, assets); // Morpho pulls the loan back after this returns
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        require(_known(msg.sender), "unknown pool");
        if (amount0Delta > 0) IERC20(WBTC).transfer(msg.sender, uint256(amount0Delta));
        if (amount1Delta > 0) IERC20(WETH).transfer(msg.sender, uint256(amount1Delta));
    }
}
