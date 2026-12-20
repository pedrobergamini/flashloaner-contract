// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// One contract for every "same pair, two pools" gap between Uniswap V3 style pools
/// (Uniswap V3 and the V3 forks that use the same swap() and uniswapV3SwapCallback, such as the
/// WBTC/USDT pool 0x941ddc62f8699f448e86c798e62520550616503d and USDC/USDT pool
/// 0xdcf7612fca2093a607e797238f47f804eca25728).
///
/// One transaction:
///   1. Flash-borrow `amount` of `tokenIn` from Morpho 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb (0 fee).
///   2. Swap all of it to the other token in `poolBuy`.
///   3. Swap everything bought back to `tokenIn` in `poolSell`.
///   4. Repay Morpho; what is left goes to the owner.
/// Plain back-run arb: it only trades against prices already on-chain, it never front-runs anyone.
/// If less than amount + minProfit comes back the whole transaction reverts Shortfall(borrowed, back).
/// quote() runs the same loop and always reverts Quote(borrowed, back), so nothing ever moves.
/// Owner only for go(). Not audited.

interface IMorpho {
    function flashLoan(address token, uint256 assets, bytes calldata data) external;
}

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
}

interface IV3Pool {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1);
}

contract V3PairArb {
    address public constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    uint160 constant MIN_SQRT = 4295128739;
    uint160 constant MAX_SQRT = 1461446703485210103287273052203988822378723970342;

    address public immutable owner;
    /// The pool allowed to call uniswapV3SwapCallback right now (set just before each swap).
    address private activePool;

    error NotOwner();
    error BadCaller();
    error PairMismatch();
    error Shortfall(uint256 borrowed, uint256 back);
    error Quote(uint256 borrowed, uint256 back);

    constructor() {
        owner = msg.sender;
    }

    /// @param poolBuy   pool where tokenIn is swapped to the other token
    /// @param poolSell  pool where it is swapped back (same two tokens)
    /// @param tokenIn   token borrowed from Morpho and kept as profit
    /// @param amount    amount borrowed, in tokenIn's smallest unit
    /// @param minProfit smallest profit accepted, in tokenIn's smallest unit
    function go(address poolBuy, address poolSell, address tokenIn, uint256 amount, uint256 minProfit) external {
        if (msg.sender != owner) revert NotOwner();
        IMorpho(MORPHO).flashLoan(tokenIn, amount, abi.encode(poolBuy, poolSell, tokenIn, minProfit, false));
        uint256 bal = IERC20(tokenIn).balanceOf(address(this));
        if (bal > 0) _transfer(tokenIn, owner, bal);
    }

    /// Dry run of go(): always reverts Quote(borrowed, back). Call it with eth_call.
    function quote(address poolBuy, address poolSell, address tokenIn, uint256 amount) external {
        IMorpho(MORPHO).flashLoan(tokenIn, amount, abi.encode(poolBuy, poolSell, tokenIn, uint256(0), true));
    }

    function onMorphoFlashLoan(uint256 borrowed, bytes calldata data) external {
        if (msg.sender != MORPHO) revert BadCaller();
        (address poolBuy, address poolSell, address tokenIn, uint256 minProfit, bool quoteOnly) =
            abi.decode(data, (address, address, address, uint256, bool));

        uint256 back = _loop(poolBuy, poolSell, tokenIn, borrowed);
        if (quoteOnly) revert Quote(borrowed, back);
        if (back < borrowed + minProfit) revert Shortfall(borrowed, back);
        _approve(tokenIn, MORPHO, borrowed);
    }

    /// Runs both swaps and returns how much tokenIn this trade ended with.
    function _loop(address poolBuy, address poolSell, address tokenIn, uint256 borrowed)
        private
        returns (uint256 back)
    {
        address t0 = IV3Pool(poolBuy).token0();
        address t1 = IV3Pool(poolBuy).token1();
        if (IV3Pool(poolSell).token0() != t0 || IV3Pool(poolSell).token1() != t1) revert PairMismatch();
        if (tokenIn != t0 && tokenIn != t1) revert PairMismatch();
        bool inIs0 = tokenIn == t0;
        address tokenOut = inIs0 ? t1 : t0;

        // Funds already in the contract do not count toward this trade's result.
        uint256 preIn = IERC20(tokenIn).balanceOf(address(this)) - borrowed;
        uint256 preOut = IERC20(tokenOut).balanceOf(address(this));

        // 2. tokenIn -> tokenOut in poolBuy.
        _swap(poolBuy, inIs0, borrowed);
        // 3. tokenOut -> tokenIn in poolSell, only what this trade bought.
        _swap(poolSell, !inIs0, IERC20(tokenOut).balanceOf(address(this)) - preOut);

        back = IERC20(tokenIn).balanceOf(address(this)) - preIn;
    }

    function _swap(address pool, bool zeroForOne, uint256 amountIn) private {
        activePool = pool;
        IV3Pool(pool).swap(address(this), zeroForOne, int256(amountIn), zeroForOne ? MIN_SQRT + 1 : MAX_SQRT - 1, "");
        activePool = address(0);
    }

    function uniswapV3SwapCallback(int256 amount0, int256 amount1, bytes calldata) external {
        address pool = activePool;
        if (msg.sender != pool || pool == address(0)) revert BadCaller();
        if (amount0 > 0) _transfer(IV3Pool(pool).token0(), pool, uint256(amount0));
        if (amount1 > 0) _transfer(IV3Pool(pool).token1(), pool, uint256(amount1));
    }

    /// Send any stuck token to the owner.
    function sweep(address token) external {
        if (msg.sender != owner) revert NotOwner();
        _transfer(token, owner, IERC20(token).balanceOf(address(this)));
    }

    // USDT returns nothing from transfer/approve, so use low-level calls that accept both.
    function _transfer(address token, address to, uint256 amount) private {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(IERC20.transfer.selector, to, amount));
        require(ok && (ret.length == 0 || abi.decode(ret, (bool))), "transfer");
    }

    function _approve(address token, address to, uint256 amount) private {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(IERC20.approve.selector, to, 0));
        require(ok && (ret.length == 0 || abi.decode(ret, (bool))), "approve0");
        (ok, ret) = token.call(abi.encodeWithSelector(IERC20.approve.selector, to, amount));
        require(ok && (ret.length == 0 || abi.decode(ret, (bool))), "approve");
    }
}
