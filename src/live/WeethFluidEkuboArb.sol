// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// ===================== EVERY ADDRESS THIS CONTRACT USES (Ethereum mainnet) =====================
/// TOKENS
///   WETH   0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2  Borrowed from Morpho, profit paid in it.
///   weETH  0xCd5fE23C85820F7B72D0926FC9b05b43E359b7ee  ether.fi weETH, 18 decimals. Bought in one pool, sold in the other.
///   ETH    native (address 0 on Ekubo). Both pools trade weETH against native ETH, not WETH.
/// LOAN
///   Morpho 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb  Flash loan of WETH, 0 fee. Repaid in the same transaction.
/// POOLS
///   Fluid weETH/ETH    0x86f874212335af27c41cdb855c2255543d1499ce
///                      token0 = weETH, token1 = native ETH, fee 0.008%. Swap = swapIn(swap0to1, amountIn, minOut, to).
///   Ekubo V3 weETH/ETH pool id 0xf6c29ea1f4a750ff0ec1d33a2775a0168013215695f20f66666ba0b3237dbead
///                      inside Ekubo core 0x00000000000014aA86C5d3c41765bb24e11bd701
///                      token0 = native ETH (0x0000000000000000000000000000000000000000), token1 = weETH,
///                      config 0x000000000000000000000000000000000000000000053e2d6238da3c80000050
///                      (no extension, fee 0.008%, concentrated, tick spacing 80).
/// =================================================================================================

/// One transaction:
///   1. Borrow WETH from Morpho (no fee) and unwrap it to ETH.
///   fluidFirst = true:
///     2. BUY weETH with the ETH on Fluid  0x86f874212335af27c41cdb855c2255543d1499ce
///     3. SELL the weETH for ETH on Ekubo  0xf6c29ea1f4a750ff0ec1d33a2775a0168013215695f20f66666ba0b3237dbead
///   fluidFirst = false:
///     2. BUY weETH with the ETH on Ekubo  0xf6c29ea1f4a750ff0ec1d33a2775a0168013215695f20f66666ba0b3237dbead
///     3. SELL the weETH for ETH on Fluid  0x86f874212335af27c41cdb855c2255543d1499ce
///   4. Wrap the ETH back to WETH, repay Morpho, send what is left to the owner.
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
    function approve(address, uint256) external returns (bool);
}

interface IFluidDex {
    function swapIn(bool swap0to1, uint256 amountIn, uint256 amountOutMin, address to)
        external
        payable
        returns (uint256 amountOut);
}

contract WeethFluidEkuboArb {
    address public constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address public constant WEETH = 0xCd5fE23C85820F7B72D0926FC9b05b43E359b7ee;
    address public constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;

    /// Fluid weETH/ETH: token0 = weETH, token1 = native ETH.
    address public constant FLUID = 0x86f874212335Af27C41cDb855C2255543d1499cE;

    /// Ekubo V3 core and the weETH/ETH pool key (token0 = ETH, token1 = weETH).
    address public constant EKUBO_CORE = 0x00000000000014aA86C5d3c41765bb24e11bd701;
    bytes32 public constant EKUBO_CONFIG = 0x000000000000000000000000000000000000000000053e2d6238da3c80000050;
    bytes32 public constant EKUBO_POOL_ID = 0xf6c29ea1f4a750ff0ec1d33a2775a0168013215695f20f66666ba0b3237dbead;
    uint96 constant EKUBO_MIN_SQRT_RATIO = 4611797791050542631;
    uint96 constant EKUBO_MAX_SQRT_RATIO = 79227682466138141934206691491;

    address public immutable owner;

    error NotOwner();
    error BadCaller();
    error Shortfall(uint256 borrowed, uint256 back);
    /// Thrown on purpose by quote(): `back` is the WETH the loop would return for `borrowed`.
    error Quote(uint256 borrowed, uint256 back);

    constructor() {
        owner = msg.sender;
        IERC20(WEETH).approve(FLUID, type(uint256).max);
    }

    receive() external payable {}

    /// @param ethAmount  WETH to borrow, in wei (1 ETH = 1e18). This is the ETH spent buying weETH.
    /// @param fluidFirst true = buy weETH on Fluid, sell on Ekubo. false = buy on Ekubo, sell on Fluid.
    /// @param minProfit  Smallest WETH profit (wei) you accept; 0 = just must not lose.
    function go(uint256 ethAmount, bool fluidFirst, uint256 minProfit) external {
        if (msg.sender != owner) revert NotOwner();
        IMorpho(MORPHO).flashLoan(WETH, ethAmount, abi.encode(fluidFirst, minProfit, false));
        uint256 bal = IWETH(WETH).balanceOf(address(this));
        if (bal > 0) IWETH(WETH).transfer(owner, bal);
    }

    /// Dry run: does the whole loop and always reverts with Quote(borrowed, back). Never moves funds.
    /// Use it with eth_call (or from a script) to see the result before calling go().
    function quote(uint256 ethAmount, bool fluidFirst) external {
        IMorpho(MORPHO).flashLoan(WETH, ethAmount, abi.encode(fluidFirst, uint256(0), true));
    }

    function onMorphoFlashLoan(uint256 borrowed, bytes calldata data) external {
        if (msg.sender != MORPHO) revert BadCaller();
        (bool fluidFirst, uint256 minProfit, bool quoteOnly) = abi.decode(data, (bool, uint256, bool));
        // Funds already sitting in the contract do not count toward this trade's result.
        uint256 pre = IWETH(WETH).balanceOf(address(this)) + address(this).balance - borrowed;

        // 1. WETH -> ETH
        IWETH(WETH).withdraw(borrowed);

        if (fluidFirst) {
            // 2. ETH -> weETH on Fluid (swap token1 -> token0, ETH sent as value).
            uint256 weeth = IFluidDex(FLUID).swapIn{value: borrowed}(false, borrowed, 0, address(this));
            // 3. weETH -> ETH on Ekubo.
            _ekubo(false, weeth);
        } else {
            // 2. ETH -> weETH on Ekubo.
            _ekubo(true, borrowed);
            // 3. weETH -> ETH on Fluid (swap token0 -> token1).
            uint256 weeth = IERC20(WEETH).balanceOf(address(this));
            IFluidDex(FLUID).swapIn(true, weeth, 0, address(this));
        }

        // 4. All ETH back to WETH, check profit, let Morpho pull the loan back.
        if (address(this).balance > 0) IWETH(WETH).deposit{value: address(this).balance}();
        uint256 back = IWETH(WETH).balanceOf(address(this)) - pre;
        if (quoteOnly) revert Quote(borrowed, back);
        if (back < borrowed + minProfit) revert Shortfall(borrowed, back);
        IWETH(WETH).approve(MORPHO, borrowed);
    }

    /// Runs one Ekubo swap inside a lock. ethIn = true: ETH -> weETH. false: weETH -> ETH.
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
            // Selling token1 (weETH) exact-in pushes the price up: limit = max ratio.
            params = bytes32(
                (uint256(EKUBO_MAX_SQRT_RATIO) << 160) | (uint256(uint128(amount)) << 32) | (uint256(1) << 31)
            );
        }

        // swap_6269342730 (selector 0x00000000): poolKey (token0, token1, config) + params.
        (bool ok, bytes memory ret) = EKUBO_CORE.call{value: ethIn ? amount : 0}(
            abi.encodePacked(bytes4(0x00000000), uint256(0), uint256(uint160(WEETH)), EKUBO_CONFIG, params)
        );
        if (!ok) _bubble(ret);

        bytes32 update = abi.decode(ret, (bytes32));
        int128 delta0 = int128(int256(uint256(update) >> 128)); // ETH:   + into pool, - out of pool
        int128 delta1 = int128(int256(uint256(update))); // weETH: + into pool, - out of pool

        bytes memory w;
        if (ethIn) {
            // We sent `amount` ETH as value; the pool took delta0. Withdraw the weETH bought
            // plus any ETH the pool did not take (partial fill).
            w = abi.encodePacked(bytes4(0x3ccfd60b), WEETH, address(this), uint128(-delta1)); // withdraw()
            uint128 ethBack = uint128(amount) - uint128(delta0);
            if (ethBack > 0) w = abi.encodePacked(w, address(0), address(this), ethBack);
        } else {
            // Pay the weETH the pool took: startPayments -> transfer -> completePayments.
            (ok, ret) = EKUBO_CORE.call(abi.encodePacked(bytes4(0xf9b6a796), uint256(uint160(WEETH))));
            if (!ok) _bubble(ret);
            IERC20(WEETH).transfer(EKUBO_CORE, uint128(delta1));
            (ok, ret) = EKUBO_CORE.call(abi.encodePacked(bytes4(0x12e103f1), uint256(uint160(WEETH))));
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
