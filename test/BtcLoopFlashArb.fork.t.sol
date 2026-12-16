// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {BtcLoopFlashArb} from "../src/live/BtcLoopFlashArb.sol";

/// Mainnet-fork test. Run: forge test --match-contract BtcLoopFlashArbForkTest -vv
/// Expects every size to revert with Shortfall at current prices (no profit after fees and impact).
contract BtcLoopFlashArbForkTest is Test {
    address constant W = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address constant T = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    address constant U = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant C = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
    address constant L = 0x8236a87084f8B84306f72007F36F2618A5634494;
    address constant WBTC_USDT_V3_05 = 0x56534741CD8B152df6d48AdF7ac51f75169A83b2;
    address constant USDC_USDT_V3_01 = 0x3416cF6C708Da44DB2624D63ea0AAef7113527C6;
    address constant LBTC_WBTC_V3_01 = 0x0b599ebf4E05af48b56D38E2DDe520570C366460;

    BtcLoopFlashArb arb;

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
        arb = new BtcLoopFlashArb();
    }

    function _hop(uint8 k, address pool, address a, address b, uint24 fee, int24 ts)
        internal
        pure
        returns (BtcLoopFlashArb.Hop memory)
    {
        return BtcLoopFlashArb.Hop(k, pool, a, b, fee, ts, address(0));
    }

    function forward() internal pure returns (BtcLoopFlashArb.Hop[] memory h) {
        h = new BtcLoopFlashArb.Hop[](5);
        h[0] = _hop(0, WBTC_USDT_V3_05, W, T, 0, 0);
        h[1] = _hop(0, USDC_USDT_V3_01, T, U, 0, 0);
        h[2] = _hop(1, address(0), U, C, 3000, 60);
        h[3] = _hop(1, address(0), C, L, 200, 2); // V4 LBTC/cbBTC 0.02% (pool id 0x9051..e06e)
        h[4] = _hop(0, LBTC_WBTC_V3_01, L, W, 0, 0);
    }

    function reverse() internal pure returns (BtcLoopFlashArb.Hop[] memory h) {
        h = new BtcLoopFlashArb.Hop[](5);
        h[0] = _hop(0, LBTC_WBTC_V3_01, W, L, 0, 0);
        h[1] = _hop(1, address(0), L, C, 200, 2);
        h[2] = _hop(1, address(0), C, U, 3000, 60);
        h[3] = _hop(0, USDC_USDT_V3_01, U, T, 0, 0);
        h[4] = _hop(0, WBTC_USDT_V3_05, T, W, 0, 0);
    }

    function _expectShortfall(BtcLoopFlashArb.Hop[] memory hops, uint256 amt) internal {
        try arb.run(hops, amt, 0) {
            emit log_named_uint("PROFITABLE at size (WBTC sats)", amt);
        } catch (bytes memory err) {
            assertEq(bytes4(err), BtcLoopFlashArb.Shortfall.selector, "unexpected revert");
            bytes memory args = new bytes(err.length - 4);
            for (uint256 i = 0; i < args.length; i++) args[i] = err[i + 4];
            (uint256 borrowed, uint256 returned,) = abi.decode(args, (uint256, uint256, uint256));
            emit log_named_uint("borrowed (sats)", borrowed);
            emit log_named_uint("returned (sats)", returned);
        }
    }

    function test_forwardRevertsAtCurrentPrices() public {
        uint256[4] memory s = [uint256(2262000), 22620000, 113100000, 226200000];
        for (uint256 i; i < 4; i++) _expectShortfall(forward(), s[i]);
    }

    function test_reverseRevertsAtCurrentPrices() public {
        uint256[4] memory s = [uint256(2262000), 22620000, 113100000, 226200000];
        for (uint256 i; i < 4; i++) _expectShortfall(reverse(), s[i]);
    }

    function test_onlyOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(BtcLoopFlashArb.NotOwner.selector);
        arb.run(forward(), 1e6, 0);
    }
}
