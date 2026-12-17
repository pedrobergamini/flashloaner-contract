// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// Borrow -> buy -> sell -> repay, in ONE transaction, between exactly two WBTC/WETH pools:
///   POOL_A = 0x6ab3bba2f41e7eaa262fa5a1a9b3932fa161526f  (Uniswap V3 WBTC/WETH 1%)
///   POOL_B = 0x4650ff4fe74407859219c8eb9ce5cffc91c7988d  (V3-style CL WBTC/WETH, fee 0.0296%)
/// Morpho Blue lends WETH at 0 fee. run(buyOnA, wethAmount, minProfit):
///   buyOnA = true : buy WBTC on POOL_A with the WETH, sell that WBTC on POOL_B for WETH
///   buyOnA = false: buy WBTC on POOL_B, sell it on POOL_A
/// If the WETH that comes back is less than borrowed + minProfit, the whole transaction
/// reverts with Shortfall(...) and nothing changes (you pay only gas). Profit goes to the owner.
/// Only the owner can call run(). Not audited. Deploying it is the user's own decision.

interface IMorphoFL {
    function flashLoan(address token, uint256 assets, bytes calldata data) external;
}

interface IV3PoolS {
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1);
}

interface IERC20S {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
}

contract WbtcWethTwoPoolArb {
    address public constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599; // token0 in both pools
    address public constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2; // token1 in both pools
    address public constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address public constant POOL_A = 0x6Ab3bba2F41e7eAA262fa5A1A9b3932fA161526F;
    address public constant POOL_B = 0x4650FF4fE74407859219C8eB9Ce5cffC91C7988D;

    uint160 constant MIN_SQRT = 4295128740;
    uint160 constant MAX_SQRT = 1461446703485210103287273052203988822378723970341;

    address public immutable owner;
    address private activePool;

    error NotOwner();
    error BadCaller();
    /// borrowed WETH, WBTC bought on the buy pool, WETH back from the sell pool, minProfit
    error Shortfall(uint256 borrowed, uint256 wbtcBought, uint256 wethBack, uint256 minProfit);

    event Profit(bool buyOnA, uint256 borrowed, uint256 wbtcBought, uint256 wethBack, uint256 profit);

    constructor() {
        owner = msg.sender;
    }

    function run(bool buyOnA, uint256 wethAmount, uint256 minProfit) external {
        if (msg.sender != owner) revert NotOwner();
        IMorphoFL(MORPHO).flashLoan(WETH, wethAmount, abi.encode(buyOnA, minProfit));
        uint256 bal = IERC20S(WETH).balanceOf(address(this));
        if (bal > 0) IERC20S(WETH).transfer(owner, bal);
    }

    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external {
        if (msg.sender != MORPHO) revert BadCaller();
        (bool buyOnA, uint256 minProfit) = abi.decode(data, (bool, uint256));
        (address buyPool, address sellPool) = buyOnA ? (POOL_A, POOL_B) : (POOL_B, POOL_A);

        // Buy: WETH (token1) in, WBTC (token0) out -> zeroForOne = false.
        activePool = buyPool;
        (int256 a0,) = IV3PoolS(buyPool).swap(address(this), false, int256(assets), MAX_SQRT - 1, "");
        uint256 wbtc = uint256(-a0);

        // Sell: WBTC (token0) in, WETH (token1) out -> zeroForOne = true.
        activePool = sellPool;
        (, int256 a1) = IV3PoolS(sellPool).swap(address(this), true, int256(wbtc), MIN_SQRT + 1, "");
        uint256 back = uint256(-a1);
        activePool = address(0);

        // Any WETH the buy pool did not take (partial fill) is still here and counts toward repayment.
        uint256 have = IERC20S(WETH).balanceOf(address(this));
        if (have < assets + minProfit) revert Shortfall(assets, wbtc, back, minProfit);
        IERC20S(WETH).approve(MORPHO, assets);
        emit Profit(buyOnA, assets, wbtc, back, have - assets);
    }

    function uniswapV3SwapCallback(int256 a0, int256 a1, bytes calldata) external {
        if (msg.sender != activePool || msg.sender == address(0)) revert BadCaller();
        if (a0 > 0) IERC20S(WBTC).transfer(msg.sender, uint256(a0));
        if (a1 > 0) IERC20S(WETH).transfer(msg.sender, uint256(a1));
    }
}
