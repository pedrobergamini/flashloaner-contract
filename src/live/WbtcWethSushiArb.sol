// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// One transaction, borrowing BOTH tokens from Morpho (no fee):
///   1. Borrow WBTC from Morpho.
///   2. Inside that, borrow WETH from Morpho.
///   3. BUY WBTC with the borrowed WETH in one pool, SELL the borrowed WBTC in the other (flip picks which):
///      POOL_A = Uniswap V3 WBTC/WETH 1% (0x6Ab3bba2F41e7eAA262fa5A1A9b3932fA161526F)
///      SUSHI  = SushiSwap V2 WBTC/WETH  (0xCEfF51756c56CeFFCA006cD410B03FFC46dd3a58)
///   4. Turn any WETH beyond the WETH loan into WBTC, pay Morpho back, send the WBTC profit to the owner.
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

    /// wbtcAmount: WBTC to borrow (8 decimals, 1 WBTC = 100000000).
    /// wethAmount: WETH to borrow (18 decimals, 1 WETH = 1000000000000000000).
    /// flip = false: BUY WBTC on POOL_A (526F) with the WETH, SELL the borrowed WBTC on SushiSwap.
    /// flip = true:  BUY WBTC on SushiSwap with the WETH, SELL the borrowed WBTC on POOL_A (526F).
    /// After the swaps, any WETH beyond the WETH loan is turned into WBTC on SushiSwap,
    /// so the whole profit is paid out in WBTC. minWbtcProfit: least WBTC profit you accept, else revert.
    function go(uint256 wbtcAmount, uint256 wethAmount, bool flip, uint256 minWbtcProfit) public {
        if (msg.sender != owner) revert NotOwner();
        // Step 1: borrow WBTC. Morpho calls onMorphoFlashLoan with stage 1.
        IMorpho(MORPHO).flashLoan(WBTC, wbtcAmount, abi.encode(uint8(1), wethAmount, flip, minWbtcProfit));
        // Both loans are repaid by now. Send the profit (WBTC) to the owner.
        IERC20(WBTC).transfer(owner, IERC20(WBTC).balanceOf(address(this)));
        uint256 dust = IERC20(WETH).balanceOf(address(this));
        if (dust > 0) IERC20(WETH).transfer(owner, dust);
    }

    function onMorphoFlashLoan(uint256 borrowed, bytes calldata data) external {
        if (msg.sender != MORPHO) revert BadCaller();
        (uint8 stage, uint256 amt, bool flip, uint256 minWbtcProfit) = abi.decode(data, (uint8, uint256, bool, uint256));

        if (stage == 1) {
            // We hold the borrowed WBTC. Step 2: borrow WETH (Morpho calls back with stage 2).
            IMorpho(MORPHO).flashLoan(WETH, amt, abi.encode(uint8(2), borrowed, flip, minWbtcProfit));
            IERC20(WBTC).approve(MORPHO, borrowed); // Morpho pulls the WBTC after this returns
            return;
        }

        // Stage 2: we hold both loans. `borrowed` = WETH loan, `amt` = WBTC loan.
        uint256 wbtcBorrowed = amt;
        uint256 wethBorrowed = borrowed;

        if (!flip) {
            _poolABuyWbtc(wethBorrowed); // WETH -> WBTC on 526F
            _sushiSellWbtc(wbtcBorrowed); // WBTC -> WETH on Sushi
        } else {
            _sushiBuyWbtc(wethBorrowed); // WETH -> WBTC on Sushi
            _poolASellWbtc(wbtcBorrowed); // WBTC -> WETH on 526F
        }

        // Step 3: WETH loan must be covered; any extra WETH becomes WBTC.
        uint256 wethHave = IERC20(WETH).balanceOf(address(this));
        if (wethHave < wethBorrowed) {
            revert NotEnough(wbtcBorrowed, IERC20(WBTC).balanceOf(address(this)), wethBorrowed, wethHave);
        }
        if (wethHave > wethBorrowed) _sushiBuyWbtc(wethHave - wethBorrowed);

        // Step 4: WBTC loan plus minimum profit must be covered, or everything reverts.
        uint256 wbtcHave = IERC20(WBTC).balanceOf(address(this));
        if (wbtcHave < wbtcBorrowed + minWbtcProfit) {
            revert NotEnough(wbtcBorrowed, wbtcHave, wethBorrowed, IERC20(WETH).balanceOf(address(this)));
        }
        IERC20(WETH).approve(MORPHO, wethBorrowed); // Morpho pulls the WETH after this returns
    }

    function _poolABuyWbtc(uint256 wethIn) private {
        activePool = POOL_A;
        IPool(POOL_A).swap(address(this), false, int256(wethIn), MAX_SQRT - 1, "");
        activePool = address(0);
    }

    function _poolASellWbtc(uint256 wbtcIn) private {
        activePool = POOL_A;
        IPool(POOL_A).swap(address(this), true, int256(wbtcIn), MIN_SQRT + 1, "");
        activePool = address(0);
    }

    // SushiSwap V2 pair: token0 = WBTC, token1 = WETH, fee 0.3%.
    function _sushiSellWbtc(uint256 wbtcIn) private {
        (uint112 r0, uint112 r1,) = IV2Pair(SUSHI).getReserves();
        uint256 inFee = wbtcIn * 997;
        uint256 out = (inFee * r1) / (uint256(r0) * 1000 + inFee);
        IERC20(WBTC).transfer(SUSHI, wbtcIn);
        IV2Pair(SUSHI).swap(0, out, address(this), "");
    }

    function _sushiBuyWbtc(uint256 wethIn) private {
        (uint112 r0, uint112 r1,) = IV2Pair(SUSHI).getReserves();
        uint256 inFee = wethIn * 997;
        uint256 out = (inFee * r0) / (uint256(r1) * 1000 + inFee);
        if (out == 0) return;
        IERC20(WETH).transfer(SUSHI, wethIn);
        IV2Pair(SUSHI).swap(out, 0, address(this), "");
    }

    /// POOL_A calls this during its swap to collect what the contract owes them.
    function uniswapV3SwapCallback(int256 amount0, int256 amount1, bytes calldata) external {
        if (msg.sender != activePool || msg.sender == address(0)) revert BadCaller();
        if (amount0 > 0) IERC20(WBTC).transfer(msg.sender, uint256(amount0));
        if (amount1 > 0) IERC20(WETH).transfer(msg.sender, uint256(amount1));
    }
}
