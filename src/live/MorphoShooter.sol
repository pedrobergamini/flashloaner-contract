// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// MorphoShooter: flash-loan liquidator for Morpho Blue (Base and Ethereum, same Morpho address).
///
/// One transaction:
///   1. borrow the loan token from Morpho (0% flash loan)
///   2. liquidate each borrower: repay all their borrow shares, or, when the seize would be more
///      than their collateral (Morpho reverts), seize all their collateral instead
///   3. sell all seized collateral for the loan token on a Uniswap-V3-style pool (direct pool swap,
///      so Uniswap V3, PancakeSwap V3, SushiSwap V3 and Aerodrome Slipstream all work)
///   4. Morpho pulls the flash loan back
///   5. REVERT unless the profit is at least minProfit, so a miss costs gas only
///   6. send the profit straight to the treasury
///
/// Grown from Jason's MorphoLiq (Oct 29). No keys here. Owner = deployer; operators may fire.

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
}

struct MarketParams {
    address loanToken;
    address collateralToken;
    address oracle;
    address irm;
    uint256 lltv;
}

interface IMorpho {
    function flashLoan(address token, uint256 assets, bytes calldata data) external;
    function liquidate(MarketParams memory marketParams, address borrower, uint256 seizedAssets, uint256 repaidShares, bytes memory data)
        external
        returns (uint256, uint256);
    function position(bytes32 id, address user) external view returns (uint256 supplyShares, uint128 borrowShares, uint128 collateral);
    function accrueInterest(MarketParams memory marketParams) external;
}

interface IV3Pool {
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256, int256);
    function token0() external view returns (address);
}

contract MorphoShooter {
    IMorpho public constant MORPHO = IMorpho(0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb);
    uint160 private constant MIN_SQRT = 4295128740;
    uint160 private constant MAX_SQRT = 1461446703485210103287273052203988822378723970341;

    address public owner;
    address public treasury;
    mapping(address => bool) public operators;

    error NotOwner();
    error NotOperator();
    error NotMorpho();
    error NoProfit(uint256 have, uint256 want);
    error Reentry();
    error BadPool();

    uint256 private _lock = 1;
    bytes32 private _pendingHash; // set while a flash loan is in flight
    address private _pool; // the pool allowed to call back during the sale

    struct Job {
        MarketParams params;
        address[] borrowers;
        address pool; // V3-style pool for collateral -> loan token
        uint256 minProfit; // loan-token units after repaying the flash loan
    }

    event Liquidated(address indexed borrower, uint256 repaidAssets, uint256 seizedAssets);
    event Skipped(address indexed borrower);
    event Done(uint256 profit);

    constructor(address treasury_) {
        owner = msg.sender;
        treasury = treasury_;
        operators[msg.sender] = true;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    function setOperator(address who, bool ok) external onlyOwner {
        operators[who] = ok;
    }

    function setTreasury(address t) external onlyOwner {
        treasury = t;
    }

    /// `flashAmount`: loan tokens to borrow, enough to cover all the debt being repaid.
    function run(Job calldata job, uint256 flashAmount) external returns (uint256 profit) {
        if (!operators[msg.sender]) revert NotOperator();
        if (_lock != 1) revert Reentry();
        _lock = 2;
        bytes memory data = abi.encode(job);
        _pendingHash = keccak256(data);
        IERC20 loan = IERC20(job.params.loanToken);
        uint256 before = loan.balanceOf(address(this));
        MORPHO.flashLoan(job.params.loanToken, flashAmount, data);
        uint256 after_ = loan.balanceOf(address(this));
        profit = after_ > before ? after_ - before : 0;
        if (profit < job.minProfit) revert NoProfit(profit, job.minProfit);
        _pendingHash = bytes32(0);
        _lock = 1;
        if (profit > 0 && treasury != address(0)) loan.transfer(treasury, profit);
        emit Done(profit);
    }

    function onMorphoFlashLoan(uint256, bytes calldata data) external {
        if (msg.sender != address(MORPHO) || keccak256(data) != _pendingHash) revert NotMorpho();
        Job memory job = abi.decode(data, (Job));
        IERC20(job.params.loanToken).approve(address(MORPHO), type(uint256).max);
        bytes32 id = keccak256(abi.encode(job.params));
        MORPHO.accrueInterest(job.params);

        for (uint256 i = 0; i < job.borrowers.length; i++) {
            (, uint128 shares, uint128 coll) = MORPHO.position(id, job.borrowers[i]);
            if (shares == 0 || coll == 0) {
                emit Skipped(job.borrowers[i]);
                continue;
            }
            // repay everything; if that would seize more than they hold, seize all they hold instead
            try MORPHO.liquidate(job.params, job.borrowers[i], 0, shares, "") returns (uint256 seized, uint256 repaid) {
                emit Liquidated(job.borrowers[i], repaid, seized);
            } catch {
                try MORPHO.liquidate(job.params, job.borrowers[i], coll, 0, "") returns (uint256 seized, uint256 repaid) {
                    emit Liquidated(job.borrowers[i], repaid, seized);
                } catch {
                    emit Skipped(job.borrowers[i]); // healthy now, or already taken
                }
            }
        }

        uint256 got = IERC20(job.params.collateralToken).balanceOf(address(this));
        if (got > 0) {
            IV3Pool pool = IV3Pool(job.pool);
            bool zeroForOne = pool.token0() == job.params.collateralToken;
            _pool = job.pool;
            pool.swap(address(this), zeroForOne, int256(got), zeroForOne ? MIN_SQRT : MAX_SQRT, abi.encode(job.params.collateralToken));
            _pool = address(0);
        }
    }

    function _pay(int256 a0, int256 a1, bytes calldata data) private {
        if (msg.sender != _pool || _pool == address(0)) revert BadPool();
        address tokenIn = abi.decode(data, (address));
        uint256 owe = uint256(a0 > 0 ? a0 : a1);
        IERC20(tokenIn).transfer(msg.sender, owe);
    }

    function uniswapV3SwapCallback(int256 a0, int256 a1, bytes calldata data) external {
        _pay(a0, a1, data);
    }

    function pancakeV3SwapCallback(int256 a0, int256 a1, bytes calldata data) external {
        _pay(a0, a1, data);
    }

    function sweep(address token, uint256 amount) external onlyOwner {
        if (token == address(0)) {
            (bool ok,) = owner.call{value: amount}("");
            require(ok, "eth");
        } else {
            IERC20(token).transfer(owner, amount);
        }
    }

    receive() external payable {}
}
