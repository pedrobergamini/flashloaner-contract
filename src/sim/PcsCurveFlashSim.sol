// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// Read-only simulation of a flash-swap arbitrage between a PancakeSwap V2 WBTC/WETH pair
/// and Curve tricrypto2 (USDT/WBTC/WETH). Meant to be run with eth_call + a state override
/// that places this runtime code at an empty address. It holds no funds: if the route does not
/// pay back the flash swap, the whole call reverts and the shortfall is reported.
interface IPair {
    function getReserves() external view returns (uint112, uint112, uint32);
    function token0() external view returns (address);
    function swap(uint256 a0, uint256 a1, address to, bytes calldata data) external;
}
interface ICurveTri {
    function exchange(uint256 i, uint256 j, uint256 dx, uint256 minDy, bool useEth) external payable;
}
interface IERC20 {
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
}

contract PcsCurveFlashSim {
    address constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant PAIR = 0x4AB6702B3Ed3877e9b1f203f90cbEF13d663B0e8;
    address constant CURVE = 0xD51a44d3FaE010294C616388b506AcdA1bfAAE46;
    uint256 constant FEE = 25; // PancakeSwap V2 fee, basis points

    error Shortfall(uint256 borrowed, uint256 curveOut, uint256 owed);

    uint256 borrowed; uint256 curveOut; uint256 owed;

    function _amountIn(uint256 out, uint256 rIn, uint256 rOut) internal pure returns (uint256) {
        return rIn * out * 10000 / ((rOut - out) * (10000 - FEE)) + 1;
    }

    /// mode 0: borrow WBTC from Pancake, sell it on Curve for WETH, repay Pancake in WETH.
    /// mode 1: borrow WETH from Pancake, buy WBTC on Curve, repay Pancake in WBTC.
    /// Returns (borrowed, curveOut, owed, profit). Reverts with Shortfall(...) if unprofitable.
    function run(uint8 mode, uint256 amount) external returns (uint256, uint256, uint256, uint256) {
        bool wbtcIs0 = IPair(PAIR).token0() == WBTC; // WBTC < WETH, so true
        bool outIs0 = (mode == 0) == wbtcIs0;
        IPair(PAIR).swap(outIs0 ? amount : 0, outIs0 ? 0 : amount, address(this), abi.encode(mode));
        uint256 profitToken = curveOut - owed;
        return (borrowed, curveOut, owed, profitToken);
    }

    fallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == PAIR, "only pair");
        (, uint256 a0, uint256 a1, bytes memory inner) = abi.decode(data[4:], (address, uint256, uint256, bytes));
        uint8 mode = abi.decode(inner, (uint8));
        uint256 amt = a0 + a1;
        (uint112 r0, uint112 r1,) = IPair(PAIR).getReserves();
        (uint256 rBtc, uint256 rEth) = (uint256(r0), uint256(r1)); // token0 = WBTC
        uint256 out;
        uint256 need;
        if (mode == 0) {
            IERC20(WBTC).approve(CURVE, amt);
            uint256 b = IERC20(WETH).balanceOf(address(this));
            ICurveTri(CURVE).exchange(1, 2, amt, 0, false);
            out = IERC20(WETH).balanceOf(address(this)) - b;
            need = _amountIn(amt, rEth, rBtc);
            if (out < need) revert Shortfall(amt, out, need);
            IERC20(WETH).transfer(PAIR, need);
        } else {
            IERC20(WETH).approve(CURVE, amt);
            uint256 b = IERC20(WBTC).balanceOf(address(this));
            ICurveTri(CURVE).exchange(2, 1, amt, 0, false);
            out = IERC20(WBTC).balanceOf(address(this)) - b;
            need = _amountIn(amt, rBtc, rEth);
            if (out < need) revert Shortfall(amt, out, need);
            IERC20(WBTC).transfer(PAIR, need);
        }
        borrowed = amt; curveOut = out; owed = need;
        return "";
    }
}
