// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// WBTC/cbBTC between Uniswap V4 0.005% and Fluid, one transaction:
///   1. Borrow WBTC from Morpho (no fee).
///   2. Route 1 (v4First = true):  BUY cbBTC with the WBTC on Uniswap V4, then SELL the cbBTC for WBTC on Fluid.
///      Route 2 (v4First = false): BUY cbBTC with the WBTC on Fluid, then SELL the cbBTC for WBTC on Uniswap V4.
///   3. Repay Morpho. Any WBTC left goes to the owner's wallet.
/// If the WBTC back is less than the loan plus minProfit, everything reverts (only gas is spent).
/// Owner only. Not audited.
///
/// Uniswap V4 pool id 0xbf8fc52a30d6500e86c681f082d3524e35fb4ceb21ded8c13c6ce3968690adc6
///   (WBTC / cbBTC, fee 0.005%, tick spacing 1, no hooks).
/// Fluid pool 0x3c0441b42195f4ad6aa9a0978e06096ea616cda7 (token0 WBTC, token1 cbBTC).

interface IMorpho {
    function flashLoan(address token, uint256 assets, bytes calldata data) external;
}

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
}

interface IFluidDex {
    function swapIn(bool swap0to1, uint256 amountIn, uint256 amountOutMin, address to)
        external
        payable
        returns (uint256 amountOut);
}

struct PoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

struct SwapParams {
    bool zeroForOne;
    int256 amountSpecified; // negative = exact input
    uint160 sqrtPriceLimitX96;
}

interface IPoolManager {
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData) external returns (int256 delta);
    function sync(address currency) external;
    function settle() external payable returns (uint256);
    function take(address currency, address to, uint256 amount) external;
}

contract WbtcCbbtcArb {
    address public constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599; // token0 in both pools
    address public constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf; // token1 in both pools
    address public constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address public constant POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90; // Uniswap V4
    address public constant FLUID_POOL = 0x3C0441B42195F4aD6aa9a0978E06096ea616CDa7;

    uint24 constant V4_FEE = 50; // 0.005%
    int24 constant V4_TICK_SPACING = 1;
    uint160 constant MIN_SQRT = 4295128740;
    uint160 constant MAX_SQRT = 1461446703485210103287273052203988822378723970341;

    address public immutable owner;

    error NotOwner();
    error BadCaller();
    error NotEnough(uint256 borrowed, uint256 wbtcBack);

    constructor() {
        owner = msg.sender;
    }

    /// @param wbtcAmount WBTC to borrow, 8 decimals (1 WBTC = 100000000).
    /// @param v4First    true = buy cbBTC on Uniswap V4, sell it on Fluid. false = the other way round.
    /// @param minProfit  Smallest WBTC profit you accept (8 decimals); 0 = just must not lose.
    function go(uint256 wbtcAmount, bool v4First, uint256 minProfit) external {
        if (msg.sender != owner) revert NotOwner();
        IMorpho(MORPHO).flashLoan(WBTC, wbtcAmount, abi.encode(v4First, minProfit));
        uint256 bal = IERC20(WBTC).balanceOf(address(this));
        if (bal > 0) IERC20(WBTC).transfer(owner, bal);
    }

    function onMorphoFlashLoan(uint256 borrowed, bytes calldata data) external {
        if (msg.sender != MORPHO) revert BadCaller();
        (bool v4First, uint256 minProfit) = abi.decode(data, (bool, uint256));

        if (v4First) {
            uint256 cb = _v4Swap(true, borrowed); // WBTC -> cbBTC on V4
            IERC20(CBBTC).approve(FLUID_POOL, cb);
            IFluidDex(FLUID_POOL).swapIn(false, cb, 0, address(this)); // cbBTC -> WBTC on Fluid
        } else {
            IERC20(WBTC).approve(FLUID_POOL, borrowed);
            uint256 cb = IFluidDex(FLUID_POOL).swapIn(true, borrowed, 0, address(this)); // WBTC -> cbBTC on Fluid
            _v4Swap(false, cb); // cbBTC -> WBTC on V4
        }

        uint256 back = IERC20(WBTC).balanceOf(address(this));
        if (back < borrowed + minProfit) revert NotEnough(borrowed, back);
        IERC20(WBTC).approve(MORPHO, borrowed);
    }

    function _v4Swap(bool zeroForOne, uint256 amountIn) private returns (uint256 amountOut) {
        bytes memory ret = IPoolManager(POOL_MANAGER).unlock(abi.encode(zeroForOne, amountIn));
        amountOut = abi.decode(ret, (uint256));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != POOL_MANAGER) revert BadCaller();
        (bool zeroForOne, uint256 amountIn) = abi.decode(data, (bool, uint256));

        PoolKey memory key = PoolKey(WBTC, CBBTC, V4_FEE, V4_TICK_SPACING, address(0));
        int256 delta = IPoolManager(POOL_MANAGER).swap(
            key, SwapParams(zeroForOne, -int256(amountIn), zeroForOne ? MIN_SQRT + 1 : MAX_SQRT - 1), ""
        );
        int128 d0 = int128(delta >> 128);
        int128 d1 = int128(delta);

        (address tokenIn, address tokenOut, int128 dIn, int128 dOut) =
            zeroForOne ? (WBTC, CBBTC, d0, d1) : (CBBTC, WBTC, d1, d0);

        // pay what we owe (dIn is negative), take what we are owed (dOut is positive)
        IPoolManager(POOL_MANAGER).sync(tokenIn);
        IERC20(tokenIn).transfer(POOL_MANAGER, uint256(uint128(-dIn)));
        IPoolManager(POOL_MANAGER).settle();
        uint256 out = uint256(uint128(dOut));
        IPoolManager(POOL_MANAGER).take(tokenOut, address(this), out);
        return abi.encode(out);
    }

    /// Send any stuck token to the owner.
    function sweep(address token) external {
        if (msg.sender != owner) revert NotOwner();
        IERC20(token).transfer(owner, IERC20(token).balanceOf(address(this)));
    }
}
