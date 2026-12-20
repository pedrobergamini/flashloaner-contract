// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// ===================== EVERY ADDRESS THIS CONTRACT USES (Ethereum mainnet) =====================
/// TOKENS
///   WETH    0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2  Borrowed from Morpho, profit paid in it.
///   wstETH  0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0  Lido wstETH, 18 decimals. Bought in one pool, sold in the other.
///   ETH     native (address 0 on Ekubo). The Ekubo pool trades wstETH against native ETH.
/// LOAN
///   Morpho  0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb  Flash loan of WETH, 0 fee. Repaid in the same transaction.
/// POOLS
///   Ekubo V3 ETH/wstETH pool id 0xb89fdd4fd0d3c76a4fd33d668df345c590e66a33a38d33d1a5fce19b441f31a1
///            inside Ekubo core 0x00000000000014aA86C5d3c41765bb24e11bd701
///            token0 = native ETH (0x0000000000000000000000000000000000000000), token1 = wstETH,
///            config 0x0000000000000000000000000000000000000000000346dc5d63886680000064
///            (no extension, fee 0.005%, concentrated, tick spacing 100).
///   Uniswap V3 wstETH/WETH 0.05%  0xD340B57AAcDD10F96FC1CF10e15921936F41E29c
///            token0 = wstETH, token1 = WETH.
/// =================================================================================================

/// This is a plain two-pool flash-loan arb. It does NOT front-run anyone: it only trades
/// against prices that are already on-chain when it runs (a back-run after a big swap moved one pool).
///
/// One transaction:
///   1. Borrow WETH from Morpho (no fee).
///   ekuboFirst = true:
///     2. Unwrap to ETH, BUY wstETH on Ekubo  0xb89fdd4fd0d3c76a4fd33d668df345c590e66a33a38d33d1a5fce19b441f31a1
///     3. SELL the wstETH for WETH on Uni V3  0xD340B57AAcDD10F96FC1CF10e15921936F41E29c
///   ekuboFirst = false:
///     2. BUY wstETH with WETH on Uni V3      0xD340B57AAcDD10F96FC1CF10e15921936F41E29c
///     3. SELL the wstETH for ETH on Ekubo    0xb89fdd4fd0d3c76a4fd33d668df345c590e66a33a38d33d1a5fce19b441f31a1
///   4. Wrap any ETH back to WETH, repay Morpho, send what is left to the owner.
/// If the WETH back is less than the loan plus minProfit, the whole transaction reverts
/// with Shortfall(borrowed, back) and only gas is spent. Owner only. Not audited.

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

contract WstethEkuboUniArb {
    address public constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address public constant WSTETH = 0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0;
    address public constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;

    address public constant EKUBO_CORE = 0x00000000000014aA86C5d3c41765bb24e11bd701;
    bytes32 public constant EKUBO_CONFIG = 0x0000000000000000000000000000000000000000000346dc5d63886680000064;
    bytes32 public constant EKUBO_POOL_ID = 0xb89fdd4fd0d3c76a4fd33d668df345c590e66a33a38d33d1a5fce19b441f31a1;
    uint96 constant EKUBO_MIN_SQRT_RATIO = 4611797791050542631;
    uint96 constant EKUBO_MAX_SQRT_RATIO = 79227682466138141934206691491;

    /// Uniswap V3 wstETH/WETH 0.05%: token0 = wstETH, token1 = WETH.
    address public constant UNI_POOL = 0xD340B57AAcDD10F96FC1CF10e15921936F41E29c;
    uint160 constant UNI_MIN_SQRT = 4295128739;
    uint160 constant UNI_MAX_SQRT = 1461446703485210103287273052203988822378723970342;

    address public immutable owner;

    error NotOwner();
    error BadCaller();
    error Shortfall(uint256 borrowed, uint256 back);
    /// Thrown on purpose by quote(): `back` is the WETH the loop would return for `borrowed`.
    error Quote(uint256 borrowed, uint256 back);

    constructor() {
        owner = msg.sender;
    }

    receive() external payable {}

    /// @param wethAmount WETH to borrow, in wei (1 WETH = 1e18).
    /// @param ekuboFirst true = buy wstETH on Ekubo, sell on Uni V3. false = buy on Uni V3, sell on Ekubo.
    /// @param minProfit  Smallest WETH profit (wei) you accept; 0 = just must not lose.
    function go(uint256 wethAmount, bool ekuboFirst, uint256 minProfit) external {
        if (msg.sender != owner) revert NotOwner();
        IMorpho(MORPHO).flashLoan(WETH, wethAmount, abi.encode(ekuboFirst, minProfit, false));
        uint256 bal = IWETH(WETH).balanceOf(address(this));
        if (bal > 0) IWETH(WETH).transfer(owner, bal);
    }

    /// Dry run: does the whole loop and always reverts with Quote(borrowed, back). Never moves funds.
    /// Call it with eth_call to see the result before calling go().
    function quote(uint256 wethAmount, bool ekuboFirst) external {
        IMorpho(MORPHO).flashLoan(WETH, wethAmount, abi.encode(ekuboFirst, uint256(0), true));
    }

    function onMorphoFlashLoan(uint256 borrowed, bytes calldata data) external {
        if (msg.sender != MORPHO) revert BadCaller();
        (bool ekuboFirst, uint256 minProfit, bool quoteOnly) = abi.decode(data, (bool, uint256, bool));
        // Funds already sitting in the contract do not count toward this trade's result.
        uint256 pre = IWETH(WETH).balanceOf(address(this)) + address(this).balance - borrowed;
        // Same for wstETH: only the wstETH this trade buys gets sold.
        uint256 wstPre = IERC20(WSTETH).balanceOf(address(this));

        if (ekuboFirst) {
            // 2. WETH -> ETH -> wstETH on Ekubo.
            IWETH(WETH).withdraw(borrowed);
            _ekubo(true, borrowed);
            // 3. wstETH -> WETH on Uni V3 (token0 -> token1).
            uint256 wst = IERC20(WSTETH).balanceOf(address(this)) - wstPre;
            IUniV3Pool(UNI_POOL).swap(address(this), true, int256(wst), UNI_MIN_SQRT + 1, "");
        } else {
            // 2. WETH -> wstETH on Uni V3 (token1 -> token0).
            IUniV3Pool(UNI_POOL).swap(address(this), false, int256(borrowed), UNI_MAX_SQRT - 1, "");
            // 3. wstETH -> ETH on Ekubo.
            _ekubo(false, IERC20(WSTETH).balanceOf(address(this)) - wstPre);
        }

        // 4. All ETH back to WETH, check profit, let Morpho pull the loan back.
        if (address(this).balance > 0) IWETH(WETH).deposit{value: address(this).balance}();
        uint256 back = IWETH(WETH).balanceOf(address(this)) - pre;
        if (quoteOnly) revert Quote(borrowed, back);
        if (back < borrowed + minProfit) revert Shortfall(borrowed, back);
        IWETH(WETH).approve(MORPHO, borrowed);
    }

    function uniswapV3SwapCallback(int256 amount0, int256 amount1, bytes calldata) external {
        if (msg.sender != UNI_POOL) revert BadCaller();
        if (amount0 > 0) IERC20(WSTETH).transfer(UNI_POOL, uint256(amount0));
        if (amount1 > 0) IWETH(WETH).transfer(UNI_POOL, uint256(amount1));
    }

    /// Runs one Ekubo swap inside a lock. ethIn = true: ETH -> wstETH. false: wstETH -> ETH.
    function _ekubo(bool ethIn, uint256 amount) private {
        (bool ok, bytes memory ret) =
            EKUBO_CORE.call(abi.encodePacked(bytes4(0xf83d08ba), uint256(ethIn ? 1 : 0), amount)); // lock()
        if (!ok) _bubble(ret);
    }

    /// Ekubo lock callback (its selector is 0x00000000). Extra calldata after the id = (ethIn, amount).
    function locked_6416899205(uint256) external {
        if (msg.sender != EKUBO_CORE) revert BadCaller();
        bool ethIn;
        uint256 amount;
        assembly {
            ethIn := calldataload(36)
            amount := calldataload(68)
        }

        // swap params: (sqrtRatioLimit << 160) | (amount << 32) | (isToken1 << 31) | skipAhead
        bytes32 params;
        if (ethIn) {
            // Selling token0 (ETH) exact-in pushes the price down: limit = min ratio.
            params = bytes32((uint256(EKUBO_MIN_SQRT_RATIO) << 160) | (uint256(uint128(amount)) << 32));
        } else {
            // Selling token1 (wstETH) exact-in pushes the price up: limit = max ratio.
            params = bytes32(
                (uint256(EKUBO_MAX_SQRT_RATIO) << 160) | (uint256(uint128(amount)) << 32) | (uint256(1) << 31)
            );
        }

        // swap_6269342730 (selector 0x00000000): poolKey (token0, token1, config) + params.
        (bool ok, bytes memory ret) = EKUBO_CORE.call{value: ethIn ? amount : 0}(
            abi.encodePacked(bytes4(0x00000000), uint256(0), uint256(uint160(WSTETH)), EKUBO_CONFIG, params)
        );
        if (!ok) _bubble(ret);

        bytes32 update = abi.decode(ret, (bytes32));
        int128 delta0 = int128(int256(uint256(update) >> 128)); // ETH:    + into pool, - out of pool
        int128 delta1 = int128(int256(uint256(update))); // wstETH: + into pool, - out of pool

        bytes memory w;
        if (ethIn) {
            // We sent `amount` ETH as value; the pool took delta0. Withdraw the wstETH bought
            // plus any ETH the pool did not take (partial fill).
            w = abi.encodePacked(bytes4(0x3ccfd60b), WSTETH, address(this), uint128(-delta1)); // withdraw()
            uint128 ethBack = uint128(amount) - uint128(delta0);
            if (ethBack > 0) w = abi.encodePacked(w, address(0), address(this), ethBack);
        } else {
            // Pay the wstETH the pool took: startPayments -> transfer -> completePayments.
            (ok, ret) = EKUBO_CORE.call(abi.encodePacked(bytes4(0xf9b6a796), uint256(uint160(WSTETH))));
            if (!ok) _bubble(ret);
            IERC20(WSTETH).transfer(EKUBO_CORE, uint128(delta1));
            (ok, ret) = EKUBO_CORE.call(abi.encodePacked(bytes4(0x12e103f1), uint256(uint160(WSTETH))));
            if (!ok) _bubble(ret);
            // Withdraw the ETH bought.
            w = abi.encodePacked(bytes4(0x3ccfd60b), address(0), address(this), uint128(-delta0));
        }
        (ok, ret) = EKUBO_CORE.call(w);
        if (!ok) _bubble(ret);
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
