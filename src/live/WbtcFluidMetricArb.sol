// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// ===================== EVERY ADDRESS THIS CONTRACT USES (Ethereum mainnet) =====================
/// TOKENS
///   WBTC   0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599  Wrapped BTC, 8 decimals. Borrowed, sold, bought back, profit paid in it.
///   cbBTC  0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf  Coinbase BTC, 8 decimals. The middle token: bought on one pool, sold on the other.
///   USDC   0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48  USD Coin, 6 decimals. The middle token between the two Metric pools.
/// LOAN
///   Morpho 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb  Flash loan of WBTC, 0 fee. Repaid in the same transaction.
/// POOLS (buyOnFluid = true, the default route)
///   Metric WBTC/USDC   0x167d631C7a1Cb86518a146a29B57528E53319145  SELL WBTC, get USDC   (token0 WBTC, token1 USDC)
///   Metric cbBTC/USDC  0x4569F53B00f3250BDA1328240e8e713AFbd1f787  BUY cbBTC with USDC   (token0 cbBTC, token1 USDC)
///   Fluid WBTC/cbBTC   0x3C0441B42195F4aD6aa9a0978E06096ea616CDa7  BUY WBTC with cbBTC   (token0 WBTC, token1 cbBTC)
/// POOLS (buyOnFluid = false, the flip)
///   Fluid WBTC/cbBTC   SELL WBTC, get cbBTC -> Metric cbBTC/USDC SELL cbBTC, get USDC -> Metric WBTC/USDC BUY WBTC with USDC
/// =================================================================================================

/// Borrow WBTC from Morpho (no fee) and run a three-pool loop, one transaction:
///   buyOnFluid = true  (buy Fluid's WBTC):
///     1. SELL WBTC for USDC on Metric WBTC/USDC   0x167d631c7a1cb86518a146a29b57528e53319145
///     2. BUY cbBTC with that USDC on Metric cbBTC/USDC 0x4569f53b00f3250bda1328240e8e713afbd1f787
///     3. BUY WBTC with that cbBTC on Fluid WBTC/cbBTC  0x3c0441b42195f4ad6aa9a0978e06096ea616cda7
///   buyOnFluid = false (the other way round):
///     1. WBTC -> cbBTC on Fluid, 2. cbBTC -> USDC on Metric cbBTC/USDC, 3. USDC -> WBTC on Metric WBTC/USDC
/// Then repay Morpho and send the WBTC left to the owner. If the WBTC back is less than the loan plus
/// minProfit, everything reverts. Owner only. Not audited.
/// Note: Metric pools price from an off-chain oracle feed; when that feed is stalled, Metric swaps revert.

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

interface IMetricPool {
    function swap(
        address recipient,
        bool zeroForOne,
        int128 amountSpecified,
        uint128 priceLimitX64,
        bytes calldata callbackData,
        bytes calldata extensionData
    ) external returns (int128 amount0Delta, int128 amount1Delta);
}

contract WbtcFluidMetricArb {
    address public constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address public constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
    address public constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address public constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address public constant FLUID = 0x3C0441B42195F4aD6aa9a0978E06096ea616CDa7; // token0 WBTC, token1 cbBTC
    address public constant METRIC_WBTC = 0x167d631C7a1Cb86518a146a29B57528E53319145; // token0 WBTC, token1 USDC
    address public constant METRIC_CBBTC = 0x4569F53B00f3250BDA1328240e8e713AFbd1f787; // token0 cbBTC, token1 USDC

    address public immutable owner;
    address private activePool;
    address private activeToken0;

    error NotOwner();
    error BadCaller();
    error NotEnough(uint256 borrowed, uint256 wbtcBack);

    constructor() {
        owner = msg.sender;
    }

    /// @param wbtcAmount WBTC to borrow, 8 decimals (1 WBTC = 100000000).
    /// @param buyOnFluid true = Metric WBTC->USDC, Metric USDC->cbBTC, Fluid cbBTC->WBTC. false = reverse.
    /// @param minProfit  Least WBTC profit you accept (8 decimals); 0 = just must not lose.
    function go(uint256 wbtcAmount, bool buyOnFluid, uint256 minProfit) external {
        if (msg.sender != owner) revert NotOwner();
        IMorpho(MORPHO).flashLoan(WBTC, wbtcAmount, abi.encode(buyOnFluid, minProfit));
        IERC20(WBTC).transfer(owner, IERC20(WBTC).balanceOf(address(this)));
    }

    function onMorphoFlashLoan(uint256 borrowed, bytes calldata data) external {
        if (msg.sender != MORPHO) revert BadCaller();
        (bool buyOnFluid, uint256 minProfit) = abi.decode(data, (bool, uint256));

        if (buyOnFluid) {
            uint256 usdc = _metric(METRIC_WBTC, WBTC, true, borrowed); // WBTC -> USDC
            uint256 cb = _metric(METRIC_CBBTC, CBBTC, false, usdc); // USDC -> cbBTC
            IERC20(CBBTC).approve(FLUID, cb);
            IFluidDex(FLUID).swapIn(false, cb, 0, address(this)); // cbBTC -> WBTC
        } else {
            IERC20(WBTC).approve(FLUID, borrowed);
            uint256 cb = IFluidDex(FLUID).swapIn(true, borrowed, 0, address(this)); // WBTC -> cbBTC
            uint256 usdc = _metric(METRIC_CBBTC, CBBTC, true, cb); // cbBTC -> USDC
            _metric(METRIC_WBTC, WBTC, false, usdc); // USDC -> WBTC
        }

        uint256 back = IERC20(WBTC).balanceOf(address(this));
        if (back < borrowed + minProfit) revert NotEnough(borrowed, back);
        IERC20(WBTC).approve(MORPHO, borrowed);
    }

    /// Exact-input swap on a Metric pool. zeroForOne = sell token0 (the BTC token) for USDC.
    function _metric(address pool, address token0, bool zeroForOne, uint256 amountIn) private returns (uint256 out) {
        activePool = pool;
        activeToken0 = token0;
        (int128 d0, int128 d1) = IMetricPool(pool).swap(
            address(this), zeroForOne, int128(int256(amountIn)), zeroForOne ? 0 : type(uint128).max, "", ""
        );
        activePool = address(0);
        out = uint256(uint128(zeroForOne ? -d1 : -d0));
    }

    function metricOmmSwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        if (msg.sender != activePool || msg.sender == address(0)) revert BadCaller();
        if (amount0Delta > 0) IERC20(activeToken0).transfer(msg.sender, uint256(amount0Delta));
        if (amount1Delta > 0) IERC20(USDC).transfer(msg.sender, uint256(amount1Delta));
    }

    /// Send any stuck token to the owner.
    function sweep(address token) external {
        if (msg.sender != owner) revert NotOwner();
        IERC20(token).transfer(owner, IERC20(token).balanceOf(address(this)));
    }
}
