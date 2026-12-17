// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// One transaction:
///   1. Borrow WBTC from Morpho (no fee).
///   2. Swap the WBTC for WETH on the pool where WBTC sells higher.
///   3. Buy WBTC with all of that WETH on the pool where WBTC is cheaper.
///   4. Pay Morpho back the same WBTC. Extra WBTC goes to the owner's wallet.
/// If there is not enough WBTC to repay plus minProfit, the transaction reverts and nothing happens
/// (the caller pays only gas). Pool swap fees come out of each swap. Not audited.

interface IMorpho {
    function flashLoan(address token, uint256 assets, bytes calldata data) external;
}

interface IPool {
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1);
}

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
}

contract WbtcWethTwoPoolArb {
    address public constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599; // token0 in both pools
    address public constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2; // token1 in both pools
    address public constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address public constant POOL_A = 0x6Ab3bba2F41e7eAA262fa5A1A9b3932fA161526F; // Uniswap V3 WBTC/WETH 1%
    address public constant POOL_B = 0x4650FF4fE74407859219C8eB9Ce5cffC91C7988D; // WBTC/WETH pool

    uint160 constant MIN_SQRT = 4295128740;
    uint160 constant MAX_SQRT = 1461446703485210103287273052203988822378723970341;

    address public immutable owner;
    address private activePool;

    error NotOwner();
    error BadCaller();
    error NotEnough(uint256 borrowed, uint256 wbtcBack, uint256 minProfit);

    constructor() {
        owner = msg.sender;
    }

    /// buyOnA = true : swap WBTC->WETH on POOL_B, buy WBTC on POOL_A.
    /// buyOnA = false: swap WBTC->WETH on POOL_A, buy WBTC on POOL_B.
    /// wbtcAmount has 8 decimals (1 WBTC = 100000000). minProfit is in WBTC too.
    function go(bool buyOnA, uint256 wbtcAmount, uint256 minProfit) external {
        if (msg.sender != owner) revert NotOwner();
        IMorpho(MORPHO).flashLoan(WBTC, wbtcAmount, abi.encode(buyOnA, minProfit));
        IERC20(WBTC).transfer(owner, IERC20(WBTC).balanceOf(address(this)));
    }

    function onMorphoFlashLoan(uint256 borrowed, bytes calldata data) external {
        if (msg.sender != MORPHO) revert BadCaller();
        (bool buyOnA, uint256 minProfit) = abi.decode(data, (bool, uint256));
        (address buyPool, address sellPool) = buyOnA ? (POOL_A, POOL_B) : (POOL_B, POOL_A);

        // Sell: WBTC in, WETH out.
        activePool = sellPool;
        IPool(sellPool).swap(address(this), true, int256(borrowed), MIN_SQRT + 1, "");

        // Buy: all the WETH in, WBTC out.
        activePool = buyPool;
        IPool(buyPool).swap(address(this), false, int256(IERC20(WETH).balanceOf(address(this))), MAX_SQRT - 1, "");
        activePool = address(0);

        // Repay Morpho (it pulls the WBTC after this function returns).
        uint256 wbtcBack = IERC20(WBTC).balanceOf(address(this));
        if (wbtcBack < borrowed + minProfit) revert NotEnough(borrowed, wbtcBack, minProfit);
        IERC20(WBTC).approve(MORPHO, borrowed);
    }

    /// Both pools call this during a swap to collect what the contract owes them.
    function uniswapV3SwapCallback(int256 amount0, int256 amount1, bytes calldata) external {
        if (msg.sender != activePool || msg.sender == address(0)) revert BadCaller();
        if (amount0 > 0) IERC20(WBTC).transfer(msg.sender, uint256(amount0));
        if (amount1 > 0) IERC20(WETH).transfer(msg.sender, uint256(amount1));
    }
}
