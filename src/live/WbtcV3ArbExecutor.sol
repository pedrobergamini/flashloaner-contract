// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// Live executor for the WBTC/WETH route tested in src/sim/SushiUniFlashSim.sol.
/// Flash-borrows WBTC from Morpho Blue (0 fee), sells it on `sellPool`, buys WBTC back on `buyPool`,
/// repays Morpho and sends any WBTC left over to the owner.
///
/// Safety:
/// - Only the owner (the deployer) can call run().
/// - Only the three listed pools are accepted.
/// - The whole transaction reverts unless the WBTC bought back >= borrowed + minProfit, so the
///   worst case is paying gas for a reverted transaction. No funds are ever held between calls.
interface IV3Pool {
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1);
}

interface IMorpho {
    function flashLoan(address token, uint256 assets, bytes calldata data) external;
}

interface IERC20 {
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
}

contract WbtcV3ArbExecutor {
    address constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599; // token0 in every pool here
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2; // token1
    address constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;

    address constant SUSHI_V3_30 = 0x7486FF76F69872D27b22dadA4078Bd55b36A5324;
    address constant UNI_V3_05 = 0x4585FE77225b41b697C938B018E2Ac67Ac5a20c0;
    address constant UNI_V3_30 = 0xCBCdF9626bC03E24f779434178A73a0B4bad62eD;

    uint160 constant MIN_SQRT = 4295128740;
    uint160 constant MAX_SQRT = 1461446703485210103287273052203988822378723970341;

    address public immutable owner;
    bool private inFlash;

    error Shortfall(uint256 borrowed, uint256 wethFromSell, uint256 wbtcFromBuy, uint256 minProfit);
    error NotOwner();
    error UnknownPool();

    constructor() {
        owner = msg.sender;
    }

    function _known(address p) internal pure returns (bool) {
        return p == SUSHI_V3_30 || p == UNI_V3_05 || p == UNI_V3_30;
    }

    /// wbtcAmount and minProfit are in WBTC units (8 decimals). 0.01 WBTC = 1000000.
    function run(address sellPool, address buyPool, uint256 wbtcAmount, uint256 minProfit) external {
        if (msg.sender != owner) revert NotOwner();
        if (!_known(sellPool) || !_known(buyPool) || sellPool == buyPool) revert UnknownPool();
        inFlash = true;
        IMorpho(MORPHO).flashLoan(WBTC, wbtcAmount, abi.encode(sellPool, buyPool, minProfit));
        inFlash = false;
    }

    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external {
        require(msg.sender == MORPHO && inFlash, "only morpho");
        (address sellPool, address buyPool, uint256 minProfit) = abi.decode(data, (address, address, uint256));

        (, int256 a1) = IV3Pool(sellPool).swap(address(this), true, int256(assets), MIN_SQRT, "");
        uint256 weth = uint256(-a1);
        (int256 b0,) = IV3Pool(buyPool).swap(address(this), false, int256(weth), MAX_SQRT, "");
        uint256 back = uint256(-b0);

        if (back < assets + minProfit) revert Shortfall(assets, weth, back, minProfit);
        IERC20(WBTC).transfer(owner, back - assets); // profit to the owner
        IERC20(WBTC).approve(MORPHO, assets); // Morpho pulls the loan back after this returns
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        require(inFlash && _known(msg.sender), "unknown pool");
        if (amount0Delta > 0) IERC20(WBTC).transfer(msg.sender, uint256(amount0Delta));
        if (amount1Delta > 0) IERC20(WETH).transfer(msg.sender, uint256(amount1Delta));
    }
}
