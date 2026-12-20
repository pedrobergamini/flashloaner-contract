// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// Read-only simulation of a multi-pool WBTC loop on Ethereum, funded by a Morpho Blue WBTC flash loan
/// (0 fee). Each hop is a real swap against the live pool, so every pool fee and price impact is included.
///
/// Hop kinds:
///   0 = Uniswap V3 style pool (swap + uniswapV3SwapCallback)
///   1 = Fluid DEX T1 pool (swapIn, pulls tokenIn by transferFrom)
///   2 = Curve stableswap-ng pool (exchange(int128,int128,uint256,uint256))
///
/// Run with eth_call + a state override that puts this runtime code at an empty address. Nothing is
/// deployed or sent. If the loop returns less WBTC than was borrowed, the call reverts with
/// Shortfall(borrowed, outs) where outs[k] is the amount received from hop k.
interface IV3Pool {
    function swap(address, bool, int256, uint160, bytes calldata) external returns (int256, int256);
}

interface IFluidDex {
    function swapIn(bool swap0to1, uint256 amountIn, uint256 amountOutMin, address to) external payable returns (uint256);
}

interface ICurveNg {
    function exchange(int128 i, int128 j, uint256 dx, uint256 minDy) external returns (uint256);
}

interface IMorpho {
    function flashLoan(address token, uint256 assets, bytes calldata data) external;
}

interface IERC20 {
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
}

contract BtcLoopFlashSim {
    address constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    uint160 constant MIN_SQRT = 4295128740;
    uint160 constant MAX_SQRT = 1461446703485210103287273052203988822378723970341;

    struct Hop {
        uint8 kind;
        address pool;
        address tokenIn;
        address tokenOut;
        bool zeroForOne; // V3 and Fluid: true when tokenIn is token0
        int128 i; // Curve coin index of tokenIn
        int128 j; // Curve coin index of tokenOut
    }

    error Shortfall(uint256 borrowed, uint256[] outs);

    address payToken;
    uint256[] lastOuts;

    function run(Hop[] calldata hops, uint256 amount) external returns (uint256 borrowed, uint256[] memory outs) {
        require(hops[0].tokenIn == WBTC && hops[hops.length - 1].tokenOut == WBTC, "loop must start and end in WBTC");
        IMorpho(MORPHO).flashLoan(WBTC, amount, abi.encode(hops));
        return (amount, lastOuts);
    }

    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external {
        require(msg.sender == MORPHO, "only morpho");
        Hop[] memory hops = abi.decode(data, (Hop[]));
        uint256[] memory outs = new uint256[](hops.length);
        uint256 amt = assets;
        for (uint256 k = 0; k < hops.length; k++) {
            amt = _swap(hops[k], amt);
            outs[k] = amt;
        }
        if (amt < assets) revert Shortfall(assets, outs);
        lastOuts = outs;
        IERC20(WBTC).approve(MORPHO, assets);
    }

    function _swap(Hop memory h, uint256 amountIn) internal returns (uint256 out) {
        uint256 before = IERC20(h.tokenOut).balanceOf(address(this));
        if (h.kind == 0) {
            payToken = h.tokenIn;
            IV3Pool(h.pool).swap(address(this), h.zeroForOne, int256(amountIn), h.zeroForOne ? MIN_SQRT : MAX_SQRT, "");
        } else if (h.kind == 1) {
            IERC20(h.tokenIn).approve(h.pool, amountIn);
            IFluidDex(h.pool).swapIn(h.zeroForOne, amountIn, 0, address(this));
        } else {
            IERC20(h.tokenIn).approve(h.pool, amountIn);
            ICurveNg(h.pool).exchange(h.i, h.j, amountIn, 0);
        }
        out = IERC20(h.tokenOut).balanceOf(address(this)) - before;
    }

    function uniswapV3SwapCallback(int256 d0, int256 d1, bytes calldata) external {
        uint256 owed = uint256(d0 > 0 ? d0 : d1);
        IERC20(payToken).transfer(msg.sender, owed);
    }
}
