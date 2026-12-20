// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// Flash loop: borrow a stablecoin from Morpho Blue (0 fee) -> buy WBTC on a Uniswap-V3-style pool ->
/// sell that WBTC to Carbon DeFi strategies (CarbonController.tradeBySourceAmount) -> optionally swap
/// Carbon's proceeds back to the borrowed token on a second V3-style pool -> repay Morpho.
/// Profit above `minProfit` (in the borrowed token) goes to the owner; anything less reverts the whole tx.
///
/// Everything is a parameter: borrowed token and size, buy pool, Carbon strategy ids, the token Carbon pays,
/// and the swap-back pool. Unaudited. Only the owner can call run(). Nothing is held between calls.
///
/// Dec 16 2026 (block 26,646,053): Carbon's WBTC/USDC strategies held about $7.50 of USDC in total on the
/// buy-WBTC side, so every size reverts. See src/live/README.md.

interface IMorpho {
    function flashLoan(address token, uint256 assets, bytes calldata data) external;
}

interface IV3Pool {
    function token0() external view returns (address);
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1);
}

struct TradeAction {
    uint256 strategyId;
    uint128 amount;
}

interface ICarbonController {
    function tradeBySourceAmount(
        address sourceToken,
        address targetToken,
        TradeAction[] calldata tradeActions,
        uint256 deadline,
        uint128 minReturn
    ) external payable returns (uint128);
}

contract CarbonFlashArb {
    address public constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address public constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address public constant CARBON = 0xC537e898CD774e2dCBa3B14Ea6f34C93d5eA45e1;

    uint160 constant MIN_SQRT = 4295128740;
    uint160 constant MAX_SQRT = 1461446703485210103287273052203988822378723970341;

    struct Params {
        address loanToken; // e.g. USDT or USDC
        uint256 loanAmount; // in loanToken units (6 decimals for USDT/USDC)
        address buyPool; // V3-style pool loanToken/WBTC, e.g. Uni V3 WBTC/USDT 0.05% 0x5653...a83b2
        uint256[] strategyIds; // Carbon strategies to sell WBTC into
        uint128[] wbtcAmounts; // WBTC to sell to each strategy except the last; the last gets the remainder
        address carbonTarget; // token Carbon pays out (USDC for the WBTC/USDC strategies)
        address backPool; // V3-style pool carbonTarget/loanToken; ignored if carbonTarget == loanToken
        uint256 minProfit; // in loanToken units
    }

    address public immutable owner;
    bool private inFlash;
    address private activePool;
    address private activeTokenIn;

    error NotOwner();
    error BadParams();
    /// Every step of the loop, so a failed run shows exactly what each venue paid.
    error Shortfall(uint256 borrowed, uint256 wbtcBought, uint256 carbonPaid, uint256 returned, uint256 minProfit);

    constructor() {
        owner = msg.sender;
    }

    function run(Params calldata p) external {
        if (msg.sender != owner) revert NotOwner();
        uint256 n = p.strategyIds.length;
        if (n == 0 || p.wbtcAmounts.length + 1 != n) revert BadParams();
        inFlash = true;
        IMorpho(MORPHO).flashLoan(p.loanToken, p.loanAmount, abi.encode(p));
        inFlash = false;
    }

    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external {
        require(msg.sender == MORPHO && inFlash, "only morpho");
        Params memory p = abi.decode(data, (Params));

        // 1. Buy WBTC with the borrowed stablecoin.
        uint256 wbtc = _swapV3(p.buyPool, p.loanToken, WBTC, assets);

        // 2. Sell all of it to the chosen Carbon strategies.
        uint256 n = p.strategyIds.length;
        TradeAction[] memory acts = new TradeAction[](n);
        uint256 used;
        for (uint256 i = 0; i + 1 < n; i++) {
            acts[i] = TradeAction(p.strategyIds[i], p.wbtcAmounts[i]);
            used += p.wbtcAmounts[i];
        }
        if (used >= wbtc) revert BadParams();
        acts[n - 1] = TradeAction(p.strategyIds[n - 1], uint128(wbtc - used));
        _approve(WBTC, CARBON, wbtc);
        uint256 got = ICarbonController(CARBON).tradeBySourceAmount(WBTC, p.carbonTarget, acts, block.timestamp, 1);

        // 3. Back to the borrowed token if Carbon paid in something else.
        uint256 back = p.carbonTarget == p.loanToken ? got : _swapV3(p.backPool, p.carbonTarget, p.loanToken, got);

        if (back < assets + p.minProfit) revert Shortfall(assets, wbtc, got, back, p.minProfit);
        _transfer(p.loanToken, owner, back - assets);
        _approve(p.loanToken, MORPHO, assets);
    }

    function _swapV3(address pool, address tin, address tout, uint256 amountIn) internal returns (uint256 out) {
        bool zeroForOne = IV3Pool(pool).token0() == tin;
        activePool = pool;
        activeTokenIn = tin;
        (int256 a0, int256 a1) =
            IV3Pool(pool).swap(address(this), zeroForOne, int256(amountIn), zeroForOne ? MIN_SQRT : MAX_SQRT, "");
        activePool = address(0);
        out = uint256(-(zeroForOne ? a1 : a0));
        tout; // documented for readability; the pool decides the output token
    }

    function uniswapV3SwapCallback(int256 a0, int256 a1, bytes calldata) external {
        require(inFlash && msg.sender == activePool && activePool != address(0), "unknown pool");
        _transfer(activeTokenIn, msg.sender, uint256(a0 > 0 ? a0 : a1));
    }

    // USDT returns no bool and needs approve(0) before a new non-zero approve.
    function _transfer(address t, address to, uint256 v) internal {
        (bool ok, bytes memory r) = t.call(abi.encodeWithSelector(0xa9059cbb, to, v));
        require(ok && (r.length == 0 || abi.decode(r, (bool))), "transfer failed");
    }

    function _approve(address t, address to, uint256 v) internal {
        (bool ok,) = t.call(abi.encodeWithSelector(0x095ea7b3, to, 0));
        (bool ok2, bytes memory r) = t.call(abi.encodeWithSelector(0x095ea7b3, to, v));
        require(ok && ok2 && (r.length == 0 || abi.decode(r, (bool))), "approve failed");
    }
}
