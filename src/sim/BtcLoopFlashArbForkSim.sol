// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BtcLoopFlashArb} from "../live/BtcLoopFlashArb.sol";

interface IV3Factory {
    function getPool(address, address, uint24) external view returns (address);
}

/// Read-only fork check, run as one eth_call with no `to` (nothing is deployed or sent).
/// The constructor deploys BtcLoopFlashArb inside the call, runs the forward and reverse loop at
/// four sizes with minProfit = 0, and returns each run's result:
/// empty bytes = the loop made money, otherwise the revert data (Shortfall(borrowed, returned, 0)).
contract BtcLoopFlashArbForkSim {
    address constant W = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address constant T = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    address constant U = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant C = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
    address constant L = 0x8236a87084f8B84306f72007F36F2618A5634494;
    address constant UNI_V3_FACTORY = 0x1F98431c8aD98523631AE4a59f267346ea31F984;
    address constant WBTC_USDT_V3_05 = 0x56534741CD8B152df6d48AdF7ac51f75169A83b2;
    address constant LBTC_WBTC_V3_01 = 0x0b599ebf4E05af48b56D38E2DDe520570C366460;

    function forward(address usdcUsdt) public pure returns (BtcLoopFlashArb.Hop[] memory h) {
        h = new BtcLoopFlashArb.Hop[](5);
        h[0] = BtcLoopFlashArb.Hop(0, WBTC_USDT_V3_05, W, T, 0, 0, address(0));
        h[1] = BtcLoopFlashArb.Hop(0, usdcUsdt, T, U, 0, 0, address(0));
        h[2] = BtcLoopFlashArb.Hop(1, address(0), U, C, 3000, 60, address(0));
        h[3] = BtcLoopFlashArb.Hop(1, address(0), C, L, 200, 2, address(0)); // user's pool 0x9051..e06e
        h[4] = BtcLoopFlashArb.Hop(0, LBTC_WBTC_V3_01, L, W, 0, 0, address(0));
    }

    function reverse(address usdcUsdt) public pure returns (BtcLoopFlashArb.Hop[] memory h) {
        h = new BtcLoopFlashArb.Hop[](5);
        h[0] = BtcLoopFlashArb.Hop(0, LBTC_WBTC_V3_01, W, L, 0, 0, address(0));
        h[1] = BtcLoopFlashArb.Hop(1, address(0), L, C, 200, 2, address(0));
        h[2] = BtcLoopFlashArb.Hop(1, address(0), C, U, 3000, 60, address(0));
        h[3] = BtcLoopFlashArb.Hop(0, usdcUsdt, U, T, 0, 0, address(0));
        h[4] = BtcLoopFlashArb.Hop(0, WBTC_USDT_V3_05, T, W, 0, 0, address(0));
    }

    constructor() {
        address usdcUsdt = IV3Factory(UNI_V3_FACTORY).getPool(U, T, 100);
        BtcLoopFlashArb arb = new BtcLoopFlashArb();
        uint256[4] memory sizes = [uint256(2262000), 22620000, 113100000, 226200000];
        bytes[] memory res = new bytes[](8);
        for (uint256 d = 0; d < 2; d++) {
            BtcLoopFlashArb.Hop[] memory hops = d == 0 ? forward(usdcUsdt) : reverse(usdcUsdt);
            for (uint256 i = 0; i < 4; i++) {
                try arb.run(hops, sizes[i], 0) {
                    res[d * 4 + i] = "";
                } catch (bytes memory err) {
                    res[d * 4 + i] = err;
                }
            }
        }
        bytes memory ret = abi.encode(block.number, res);
        assembly {
            return(add(ret, 32), mload(ret))
        }
    }
}
