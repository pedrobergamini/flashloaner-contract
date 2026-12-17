// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// One transaction, borrowing BOTH tokens from Morpho (no fee):
///   1. Borrow WBTC from Morpho.
///   2. Inside that, borrow WETH from Morpho.
///   3. BUY WBTC with the borrowed WETH on POOL_A, Uniswap V3 1% (0x6Ab3bba2F41e7eAA262fa5A1A9b3932fA161526F).
///   4. SELL the borrowed WBTC for WETH on SushiSwap V2 WBTC/WETH (0xCEfF51756c56CeFFCA006cD410B03FFC46dd3a58).
///   5. Pay Morpho back the WETH, then the WBTC. Anything left of either token goes to the owner's wallet.
/// If either loan cannot be repaid (plus its minProfit), the whole transaction reverts and nothing happens
/// (the caller pays only gas). Pool swap fees come out of each swap. Not audited.

interface IMorpho {
    function flashLoan(address token, uint256 assets, bytes calldata data) external;
}

interface IPool {
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1);
}

interface IV2Pair {
    function getReserves() external view returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
}

contract WbtcWethSushiArb {
    address public constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599; // token0 in both pools
    address public constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2; // token1 in both pools
    address public constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address public constant POOL_A = 0x6Ab3bba2F41e7eAA262fa5A1A9b3932fA161526F; // buy WBTC here
    address public constant SUSHI = 0xCEfF51756c56CeFFCA006cD410B03FFC46dd3a58; // sell WBTC here (Sushi V2, 0.3%)

    uint160 constant MIN_SQRT = 4295128740;
    uint160 constant MAX_SQRT = 1461446703485210103287273052203988822378723970341;

    address public immutable owner;
    address private activePool;

    error NotOwner();
    error BadCaller();
    error NotEnough(uint256 wbtcBorrowed, uint256 wbtcHave, uint256 wethBorrowed, uint256 wethHave);

    constructor() {
        owner = msg.sender;
    }

    /// wbtcAmount: WBTC to borrow and sell on SushiSwap (8 decimals, 1 WBTC = 100000000).
    /// wethAmount: WETH to borrow and spend on POOL_A (18 decimals, 1 WETH = 1000000000000000000).
    /// minWbtcProfit / minWethProfit: least extra of each token you accept; otherwise everything reverts.
    /// Default size, about $20,000 of each token (set Dec 16 2026, WBTC ~ $44,200, WETH ~ $1,360):
    uint256 public constant DEFAULT_WBTC = 45_000_000; // 0.45 WBTC
    uint256 public constant DEFAULT_WETH = 14.7 ether; // 14.7 WETH

    /// Borrow the default ~$20,000 of WBTC and ~$20,000 of WETH and run the trade.
    function go20k() external {
        go(DEFAULT_WBTC, DEFAULT_WETH, 0, 0);
    }

    function go(uint256 wbtcAmount, uint256 wethAmount, uint256 minWbtcProfit, uint256 minWethProfit) public {
        if (msg.sender != owner) revert NotOwner();
        // Step 1: borrow WBTC. Morpho calls onMorphoFlashLoan with stage 1.
        IMorpho(MORPHO).flashLoan(WBTC, wbtcAmount, abi.encode(uint8(1), wethAmount, minWbtcProfit, minWethProfit));
        // Both loans are repaid by now. Send what is left to the owner.
        IERC20(WBTC).transfer(owner, IERC20(WBTC).balanceOf(address(this)));
        IERC20(WETH).transfer(owner, IERC20(WETH).balanceOf(address(this)));
    }

    function onMorphoFlashLoan(uint256 borrowed, bytes calldata data) external {
        if (msg.sender != MORPHO) revert BadCaller();
        (uint8 stage, uint256 wethAmount, uint256 minWbtcProfit, uint256 minWethProfit) =
            abi.decode(data, (uint8, uint256, uint256, uint256));

        if (stage == 1) {
            // We now hold the borrowed WBTC. Step 2: borrow WETH (Morpho calls back with stage 2).
            IMorpho(MORPHO).flashLoan(WETH, wethAmount, abi.encode(uint8(2), borrowed, minWbtcProfit, minWethProfit));
            // WETH loan is repaid by now. Repay the WBTC loan (Morpho pulls it after this returns).
            IERC20(WBTC).approve(MORPHO, borrowed);
            return;
        }

        // Stage 2: we hold both borrowed tokens. `borrowed` is the WETH amount, `wethAmount` here is the WBTC amount.
        uint256 wbtcBorrowed = wethAmount;
        uint256 wethBorrowed = borrowed;

        // Step 3: BUY WBTC on POOL_A with the borrowed WETH (WETH in, WBTC out).
        activePool = POOL_A;
        IPool(POOL_A).swap(address(this), false, int256(wethBorrowed), MAX_SQRT - 1, "");

        activePool = address(0);

        // Step 4: SELL the borrowed WBTC on SushiSwap V2 (WBTC is token0, WETH token1).
        (uint112 r0, uint112 r1,) = IV2Pair(SUSHI).getReserves();
        uint256 inFee = wbtcBorrowed * 997;
        uint256 wethOut = (inFee * r1) / (uint256(r0) * 1000 + inFee);
        IERC20(WBTC).transfer(SUSHI, wbtcBorrowed);
        IV2Pair(SUSHI).swap(0, wethOut, address(this), "");

        // Step 5: both loans must be covered, or everything reverts.
        uint256 wbtcHave = IERC20(WBTC).balanceOf(address(this));
        uint256 wethHave = IERC20(WETH).balanceOf(address(this));
        if (wbtcHave < wbtcBorrowed + minWbtcProfit || wethHave < wethBorrowed + minWethProfit) {
            revert NotEnough(wbtcBorrowed, wbtcHave, wethBorrowed, wethHave);
        }
        IERC20(WETH).approve(MORPHO, wethBorrowed); // Morpho pulls the WETH after this returns
    }

    /// POOL_A calls this during its swap to collect what the contract owes them.
    function uniswapV3SwapCallback(int256 amount0, int256 amount1, bytes calldata) external {
        if (msg.sender != activePool || msg.sender == address(0)) revert BadCaller();
        if (amount0 > 0) IERC20(WBTC).transfer(msg.sender, uint256(amount0));
        if (amount1 > 0) IERC20(WETH).transfer(msg.sender, uint256(amount1));
    }
}
