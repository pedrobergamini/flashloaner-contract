// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {CarbonFlashArb} from "../src/live/CarbonFlashArb.sol";

interface IPoolFee {
    function fee() external view returns (uint24);
}

/// Mainnet-fork test. Run: forge test --match-contract CarbonFlashArbForkTest -vv
/// Prints, for each size, how many USDT came back. "PROFIT" lines only appear if the loop makes money.
contract CarbonFlashArbForkTest is Test {
    address constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant WBTC_USDT_V3_05 = 0x56534741CD8B152df6d48AdF7ac51f75169A83b2;
    address constant USDC_USDT_V3_01 = 0x3416cF6C708Da44DB2624D63ea0AAef7113527C6;

    CarbonFlashArb arb;

    function setUp() public {
        if (block.chainid != 1) {
            // No --fork-url given: fork mainnet from RPC_URL, or the public node if RPC_URL is unset.
            string memory url = vm.envOr("RPC_URL", string("https://ethereum-rpc.publicnode.com"));
            uint256 pin = vm.envOr("FORK_BLOCK", uint256(0)); // 0 = latest block (default)
            if (pin == 0) vm.createSelectFork(url);
            else vm.createSelectFork(url, pin);
        }
        emit log_named_uint("fork block", block.number);
        emit log_named_uint("block time (unix; run: date -d @<this>)", block.timestamp);
        arb = new CarbonFlashArb();
        // Fee is read live from each pool (Uniswap units: 500 = 0.05%, 100 = 0.01%, 3000 = 0.3%).
        emit log_named_address("buy pool (WBTC/USDT)", WBTC_USDT_V3_05);
        emit log_named_uint("buy pool fee (500 = 0.05%)", IPoolFee(WBTC_USDT_V3_05).fee());
        emit log_named_address("swap-back pool (USDC/USDT)", USDC_USDT_V3_01);
        emit log_named_uint("swap-back pool fee (100 = 0.01%)", IPoolFee(USDC_USDT_V3_01).fee());
    }

    function _params(uint256 size) internal pure returns (CarbonFlashArb.Params memory p) {
        uint256[] memory ids = new uint256[](2);
        ids[0] = (uint256(0xc) << 128) | 0x1e0; // Carbon WBTC/USDC strategy
        ids[1] = (uint256(0xc) << 128) | 0x58a; // Carbon WBTC/USDC strategy
        uint128[] memory amts = new uint128[](1);
        amts[0] = 100; // sats to the first strategy; the rest goes to the last
        p = CarbonFlashArb.Params(USDT, size, WBTC_USDT_V3_05, ids, amts, USDC, USDC_USDT_V3_01, 0);
    }

    function test_sizes() public {
        uint256[5] memory sizes = [uint256(1_000e6), 10_000e6, 50_000e6, 100_000e6, 150_000e6];
        for (uint256 i; i < 5; i++) {
            try arb.run(_params(sizes[i])) {
                emit log_named_uint("PROFIT at size (USDT, 6 decimals)", sizes[i]);
            } catch (bytes memory err) {
                assertEq(bytes4(err), CarbonFlashArb.Shortfall.selector, "unexpected revert");
                bytes memory a = new bytes(err.length - 4);
                for (uint256 j; j < a.length; j++) a[j] = err[j + 4];
                (uint256 borrowed, uint256 wbtc, uint256 carbonUsdc, uint256 back,) =
                    abi.decode(a, (uint256, uint256, uint256, uint256, uint256));
                // USDT/USDC: 6 decimals ($1 = 1,000,000). WBTC: 8 decimals (1 WBTC = 100,000,000 sats).
                emit log_named_decimal_uint("1. USDT borrowed from Morpho ($)", borrowed, 6);
                emit log_named_decimal_uint("2. WBTC bought on Uniswap", wbtc, 8);
                emit log_named_decimal_uint("   Uniswap price paid ($ per WBTC)", borrowed * 1e8 / (wbtc == 0 ? 1 : wbtc), 6);
                emit log_named_decimal_uint("3. WBTC sent to Carbon", wbtc, 8);
                emit log_named_decimal_uint("   USDC Carbon paid ($)", carbonUsdc, 6);
                emit log_named_decimal_uint("4. USDT after USDC->USDT ($)", back, 6);
                emit log_named_decimal_uint("   LOSS ($)", borrowed > back ? borrowed - back : 0, 6);            }
        }
    }

    function test_onlyOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(CarbonFlashArb.NotOwner.selector);
        arb.run(_params(1_000e6));
    }
}
