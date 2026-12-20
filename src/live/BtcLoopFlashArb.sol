// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// Flash-loan loop for the WBTC / USDT / cbBTC / LBTC route quoted in this thread.
/// Morpho Blue lends WBTC (0 fee), the hops you pass run in order, Morpho is repaid,
/// and anything above `minProfit` goes to the owner. If the loop returns less than
/// borrowed + minProfit, the WHOLE transaction reverts (you only pay gas).
///
/// Each hop names its own pool, so you can swap in another pool (for example an
/// Aerodrome Slipstream / any Uniswap-V3-style pool) without redeploying.
///   kind 0 = Uniswap V3-style pool (Uniswap V3, Sushi V3, Pancake V3, Aerodrome Slipstream)
///   kind 1 = Uniswap V4 pool (goes through the V4 PoolManager; pool key = tokens+fee+tickSpacing+hooks)
///
/// Safety:
/// - Only the owner (deployer) can call run(). Nothing is held between calls.
/// - Swap callbacks are only accepted from the pool the contract is swapping with right now.
/// - Morpho callback only accepted from Morpho during run().
/// - This contract has not been audited. Deploying and running it is the user's own decision.

interface IMorpho {
    function flashLoan(address token, uint256 assets, bytes calldata data) external;
}

interface IV3Pool {
    function token0() external view returns (address);
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1);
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
    int256 amountSpecified;
    uint160 sqrtPriceLimitX96;
}

interface IPoolManager {
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData) external returns (int256 delta);
    function sync(address currency) external;
    function settle() external payable returns (uint256);
    function take(address currency, address to, uint256 amount) external;
}

contract BtcLoopFlashArb {
    address public constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address public constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address public constant POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;

    uint160 constant MIN_SQRT = 4295128740;
    uint160 constant MAX_SQRT = 1461446703485210103287273052203988822378723970341;

    struct Hop {
        uint8 kind; // 0 = V3-style pool, 1 = Uniswap V4
        address pool; // V3-style pool address (ignored for V4)
        address tokenIn;
        address tokenOut;
        uint24 fee; // V4 only
        int24 tickSpacing; // V4 only
        address hooks; // V4 only
    }

    address public immutable owner;
    bool private inFlash;
    address private activePool; // V3-style pool allowed to call back right now
    address private activeTokenIn;

    error NotOwner();
    error BadRoute();
    error Shortfall(uint256 borrowed, uint256 returned, uint256 minProfit);

    constructor() {
        owner = msg.sender;
    }

    /// wbtcAmount and minProfit are in WBTC units (8 decimals): 0.01 WBTC = 1000000.
    /// The route must start with tokenIn = WBTC and end with tokenOut = WBTC.
    function run(Hop[] calldata hops, uint256 wbtcAmount, uint256 minProfit) external {
        if (msg.sender != owner) revert NotOwner();
        uint256 n = hops.length;
        if (n == 0 || hops[0].tokenIn != WBTC || hops[n - 1].tokenOut != WBTC) revert BadRoute();
        for (uint256 i = 1; i < n; i++) {
            if (hops[i].tokenIn != hops[i - 1].tokenOut) revert BadRoute();
        }
        inFlash = true;
        IMorpho(MORPHO).flashLoan(WBTC, wbtcAmount, abi.encode(hops, minProfit));
        inFlash = false;
    }

    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external {
        require(msg.sender == MORPHO && inFlash, "only morpho");
        (Hop[] memory hops, uint256 minProfit) = abi.decode(data, (Hop[], uint256));

        uint256 amt = assets;
        for (uint256 i = 0; i < hops.length; i++) {
            amt = hops[i].kind == 0 ? _swapV3(hops[i], amt) : _swapV4(hops[i], amt);
        }

        if (amt < assets + minProfit) revert Shortfall(assets, amt, minProfit);
        _transfer(WBTC, owner, amt - assets); // profit to the owner
        _approve(WBTC, MORPHO, assets); // Morpho pulls the loan back after this returns
    }

    // ---------- V3-style pools ----------

    function _swapV3(Hop memory h, uint256 amountIn) internal returns (uint256 out) {
        bool zeroForOne = IV3Pool(h.pool).token0() == h.tokenIn;
        activePool = h.pool;
        activeTokenIn = h.tokenIn;
        (int256 a0, int256 a1) = IV3Pool(h.pool).swap(
            address(this), zeroForOne, int256(amountIn), zeroForOne ? MIN_SQRT : MAX_SQRT, ""
        );
        activePool = address(0);
        out = uint256(-(zeroForOne ? a1 : a0));
    }

    function _pay(int256 amount0Delta, int256 amount1Delta) internal {
        require(inFlash && msg.sender == activePool && activePool != address(0), "unknown pool");
        uint256 owed = uint256(amount0Delta > 0 ? amount0Delta : amount1Delta);
        _transfer(activeTokenIn, msg.sender, owed);
    }

    function uniswapV3SwapCallback(int256 a0, int256 a1, bytes calldata) external {
        _pay(a0, a1);
    }

    function pancakeV3SwapCallback(int256 a0, int256 a1, bytes calldata) external {
        _pay(a0, a1);
    }

    // ---------- Uniswap V4 ----------

    function _swapV4(Hop memory h, uint256 amountIn) internal returns (uint256 out) {
        bytes memory r = IPoolManager(POOL_MANAGER).unlock(abi.encode(h, amountIn));
        out = abi.decode(r, (uint256));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == POOL_MANAGER && inFlash, "only pool manager");
        (Hop memory h, uint256 amountIn) = abi.decode(data, (Hop, uint256));
        bool zeroForOne = h.tokenIn < h.tokenOut;
        PoolKey memory key = PoolKey(
            zeroForOne ? h.tokenIn : h.tokenOut, zeroForOne ? h.tokenOut : h.tokenIn, h.fee, h.tickSpacing, h.hooks
        );
        int256 delta = IPoolManager(POOL_MANAGER).swap(
            key, SwapParams(zeroForOne, -int256(amountIn), zeroForOne ? MIN_SQRT : MAX_SQRT), ""
        );
        int128 d0 = int128(delta >> 128);
        int128 d1 = int128(delta);
        uint256 paid = uint256(int256(-(zeroForOne ? d0 : d1)));
        uint256 out = uint256(int256(zeroForOne ? d1 : d0));

        IPoolManager(POOL_MANAGER).sync(h.tokenIn);
        _transfer(h.tokenIn, POOL_MANAGER, paid);
        IPoolManager(POOL_MANAGER).settle();
        IPoolManager(POOL_MANAGER).take(h.tokenOut, address(this), out);
        return abi.encode(out);
    }

    // ---------- token helpers (USDT returns no bool) ----------

    function _transfer(address t, address to, uint256 v) internal {
        (bool ok, bytes memory r) = t.call(abi.encodeWithSelector(0xa9059cbb, to, v));
        require(ok && (r.length == 0 || abi.decode(r, (bool))), "transfer failed");
    }

    function _approve(address t, address to, uint256 v) internal {
        (bool ok, bytes memory r) = t.call(abi.encodeWithSelector(0x095ea7b3, to, v));
        require(ok && (r.length == 0 || abi.decode(r, (bool))), "approve failed");
    }
}
