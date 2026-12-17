// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// Borrow -> buy -> sell -> repay, in ONE transaction, between exactly two WBTC/WETH pools:
///   POOL_A = 0x6ab3bba2f41e7eaa262fa5a1a9b3932fa161526f  (Uniswap V3 WBTC/WETH 1%)
///   POOL_B = 0x4650ff4fe74407859219c8eb9ce5cffc91c7988d  (V3-style CL WBTC/WETH, fee 0.0296%)
/// Morpho Blue lends at 0 fee. run(borrowWbtc, firstOnA, amount, minProfit):
///   borrowWbtc = true : borrow WBTC, swap it to WETH on the first pool, BUY WBTC back with all that
///                       WETH on the other pool, repay the same amount of WBTC (Morpho charges no fee).
///   Fees: each pool takes its swap fee out of the tokens going into that swap, inside the swap itself.
///   Gas is paid in ETH by the wallet that calls go()/run(), not from the loan. Nothing extra is owed to Morpho.
///   borrowWbtc = false: borrow WETH, BUY WBTC on the first pool (cheaper one), SELL it on the other, repay WETH.
///   firstOnA = true means the first swap is on POOL_A, false means on POOL_B.
/// If the borrowed token that comes back is less than borrowed + minProfit, the whole transaction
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
    /// borrowed amount, amount of the other token after swap 1, borrowed token back after swap 2, minProfit
    error Shortfall(uint256 borrowed, uint256 midAmount, uint256 back, uint256 minProfit);

    event Profit(bool borrowWbtc, bool firstOnA, uint256 borrowed, uint256 back, uint256 profit);

    constructor() {
        owner = msg.sender;
    }

    /// Default route: borrow WBTC from Morpho, swap it to WETH on POOL_B (0x4650...988d),
    /// BUY WBTC back with all that WETH on POOL_A (0x6ab3...526f), repay WBTC, keep the extra WBTC.
    function go(uint256 wbtcAmount, uint256 minProfit) external {
        run(true, false, wbtcAmount, minProfit);
    }

    function run(bool borrowWbtc, bool firstOnA, uint256 amount, uint256 minProfit) public {
        if (msg.sender != owner) revert NotOwner();
        address token = borrowWbtc ? WBTC : WETH;
        IMorphoFL(MORPHO).flashLoan(token, amount, abi.encode(borrowWbtc, firstOnA, minProfit));
        uint256 bal = IERC20S(token).balanceOf(address(this));
        if (bal > 0) IERC20S(token).transfer(owner, bal);
    }

    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external {
        if (msg.sender != MORPHO) revert BadCaller();
        (bool borrowWbtc, bool firstOnA, uint256 minProfit) = abi.decode(data, (bool, bool, uint256));
        (address first, address second) = firstOnA ? (POOL_A, POOL_B) : (POOL_B, POOL_A);
        (address token, address other) = borrowWbtc ? (WBTC, WETH) : (WETH, WBTC);
        // WBTC is token0 and WETH is token1 in both pools, so selling WBTC is zeroForOne = true.
        bool zf1 = borrowWbtc;

        // Swap 1: the borrowed token in, the other token out (pools may fill only part at their price limit;
        // whatever is not used stays here and still counts toward repayment).
        activePool = first;
        IV3PoolS(first).swap(address(this), zf1, int256(assets), zf1 ? MIN_SQRT + 1 : MAX_SQRT - 1, "");
        uint256 mid = IERC20S(other).balanceOf(address(this));

        // Swap 2: all of the other token back into the borrowed token, on the other pool.
        activePool = second;
        IV3PoolS(second).swap(address(this), !zf1, int256(mid), !zf1 ? MIN_SQRT + 1 : MAX_SQRT - 1, "");
        activePool = address(0);

        uint256 have = IERC20S(token).balanceOf(address(this));
        if (have < assets + minProfit) revert Shortfall(assets, mid, have, minProfit);
        IERC20S(token).approve(MORPHO, assets);
        emit Profit(borrowWbtc, firstOnA, assets, have, have - assets);
    }

    function uniswapV3SwapCallback(int256 a0, int256 a1, bytes calldata) external {
        if (msg.sender != activePool || msg.sender == address(0)) revert BadCaller();
        if (a0 > 0) IERC20S(WBTC).transfer(msg.sender, uint256(a0));
        if (a1 > 0) IERC20S(WETH).transfer(msg.sender, uint256(a1));
    }
}
