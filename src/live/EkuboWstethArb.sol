// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// One transaction:
///   1. Borrow WETH from Morpho (no fee) and unwrap it to ETH.
///   2. BUY wstETH with that ETH in the Ekubo V3 ETH/wstETH pool
///      (pool id 0xb89fdd4fd0d3c76a4fd33d668df345c590e66a33a38d33d1a5fce19b441f31a1, fee 0.005%).
///   3. SELL the wstETH for WETH in the Uniswap V3 wstETH/WETH 0.01% pool
///      0x109830a1AAaD605BbF02a9dFA7B0B92EC2FB7dAa.
///   4. Repay Morpho. Whatever WETH is left goes to the owner's wallet.
/// If the WETH back is less than the loan plus minProfit, the whole transaction reverts (only gas is spent).
/// Owner only. Not audited.

interface IMorpho {
    function flashLoan(address token, uint256 assets, bytes calldata data) external;
}

interface IWETH {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
    function deposit() external payable;
    function withdraw(uint256) external;
}

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

interface IUniV3Pool {
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1);
}

contract EkuboWstethArb {
    address public constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address public constant WSTETH = 0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0;
    address public constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;

    /// Ekubo V3 core (all Ekubo V3 pools live inside this one contract).
    address public constant EKUBO_CORE = 0x00000000000014aA86C5d3c41765bb24e11bd701;
    /// Ekubo pool key: token0 = native ETH (address 0), token1 = wstETH,
    /// config = no extension, fee 0.005%, concentrated, tick spacing 100.
    bytes32 public constant EKUBO_CONFIG = 0x0000000000000000000000000000000000000000000346dc5d63886680000064;
    uint96 constant EKUBO_MIN_SQRT_RATIO = 4611797791050542631;

    /// Uniswap V3 wstETH/WETH 0.01%: token0 = wstETH, token1 = WETH.
    address public constant UNI_POOL = 0x109830a1AAaD605BbF02a9dFA7B0B92EC2FB7dAa;
    uint160 constant UNI_MIN_SQRT = 4295128740;

    address public immutable owner;

    error NotOwner();
    error BadCaller();
    error NotEnough(uint256 borrowed, uint256 wethBack);

    constructor() {
        owner = msg.sender;
    }

    receive() external payable {}

    /// @param wethAmount WETH to borrow, in wei (1 WETH = 1e18).
    /// @param minProfit  Smallest WETH profit (wei) you accept; 0 = just must not lose.
    function go(uint256 wethAmount, uint256 minProfit) external {
        if (msg.sender != owner) revert NotOwner();
        IMorpho(MORPHO).flashLoan(WETH, wethAmount, abi.encode(minProfit));
        uint256 bal = IWETH(WETH).balanceOf(address(this));
        if (bal > 0) IWETH(WETH).transfer(owner, bal);
    }

    function onMorphoFlashLoan(uint256 borrowed, bytes calldata data) external {
        if (msg.sender != MORPHO) revert BadCaller();
        uint256 minProfit = abi.decode(data, (uint256));

        // 1. WETH -> ETH
        IWETH(WETH).withdraw(borrowed);

        // 2. Buy wstETH with ETH on Ekubo. Core calls back locked_6416899205 below.
        (bool ok, bytes memory ret) = EKUBO_CORE.call(abi.encodePacked(bytes4(0xf83d08ba), borrowed)); // lock()
        if (!ok) _bubble(ret);

        // 3. Sell all wstETH for WETH on Uniswap V3 (wstETH is token0).
        uint256 wst = IERC20(WSTETH).balanceOf(address(this));
        IUniV3Pool(UNI_POOL).swap(address(this), true, int256(wst), UNI_MIN_SQRT + 1, "");

        // Any ETH Ekubo did not use goes back to WETH.
        if (address(this).balance > 0) IWETH(WETH).deposit{value: address(this).balance}();

        // 4. Check profit, let Morpho pull the loan back.
        uint256 back = IWETH(WETH).balanceOf(address(this));
        if (back < borrowed + minProfit) revert NotEnough(borrowed, back);
        IWETH(WETH).approve(MORPHO, borrowed);
    }

    /// Ekubo lock callback (its selector is 0x00000000). Extra calldata after the id = ETH amount to swap.
    function locked_6416899205(uint256) external {
        if (msg.sender != EKUBO_CORE) revert BadCaller();
        uint256 ethIn;
        assembly {
            ethIn := calldataload(36)
        }

        // swap params: (sqrtRatioLimit << 160) | (amount << 32) | (isToken1 << 31) | skipAhead
        // Selling token0 (ETH) exact-in pushes the price down, so the limit is the minimum ratio.
        bytes32 params = bytes32((uint256(EKUBO_MIN_SQRT_RATIO) << 160) | (uint256(uint128(ethIn)) << 32));
        (bool ok, bytes memory ret) = EKUBO_CORE.call{value: ethIn}(
            abi.encodePacked(bytes4(0x00000000), uint256(0), uint256(uint160(WSTETH)), EKUBO_CONFIG, params)
        );
        if (!ok) _bubble(ret);

        bytes32 update = abi.decode(ret, (bytes32));
        int128 delta0 = int128(int256(uint256(update) >> 128)); // ETH into the pool (positive)
        int128 delta1 = int128(int256(uint256(update)));        // wstETH out of the pool (negative)

        // Withdraw the wstETH we bought, plus any ETH the pool did not take (partial fill).
        uint128 wstOut = uint128(-delta1);
        uint128 ethBack = uint128(ethIn) - uint128(delta0);
        bytes memory w = abi.encodePacked(bytes4(0x3ccfd60b), WSTETH, address(this), wstOut); // withdraw()
        if (ethBack > 0) w = abi.encodePacked(w, address(0), address(this), ethBack);
        (ok, ret) = EKUBO_CORE.call(w);
        if (!ok) _bubble(ret);
    }

    function uniswapV3SwapCallback(int256 amount0, int256, bytes calldata) external {
        if (msg.sender != UNI_POOL) revert BadCaller();
        if (amount0 > 0) IERC20(WSTETH).transfer(UNI_POOL, uint256(amount0));
    }

    /// Send any stuck token or ETH to the owner.
    function sweep(address token) external {
        if (msg.sender != owner) revert NotOwner();
        if (token == address(0)) {
            (bool ok,) = owner.call{value: address(this).balance}("");
            require(ok);
        } else {
            IERC20(token).transfer(owner, IERC20(token).balanceOf(address(this)));
        }
    }

    function _bubble(bytes memory ret) private pure {
        assembly {
            revert(add(ret, 32), mload(ret))
        }
    }
}
