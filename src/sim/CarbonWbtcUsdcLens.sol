// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;
struct Order { uint128 y; uint128 z; uint64 A; uint64 B; }
struct Strategy { uint256 id; address owner; address[2] tokens; Order[2] orders; }
struct TradeAction { uint256 strategyId; uint128 amount; }
interface ICarbon {
    function strategiesByPair(address t0, address t1, uint256 s, uint256 e) external view returns (Strategy[] memory);
    function calculateTradeTargetAmount(address src, address tgt, TradeAction[] calldata a) external view returns (uint128);
    function calculateTradeSourceAmount(address src, address tgt, TradeAction[] calldata a) external view returns (uint128);
    function pairTradingFeePPM(address, address) external view returns (uint32);
}
contract CarbonLens {
    constructor() {
        ICarbon c = ICarbon(0xC537e898CD774e2dCBa3B14Ea6f34C93d5eA45e1);
        address W = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
        address U = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
        Strategy[] memory s = c.strategiesByPair(W, U, 0, 0);
        uint256[] memory out = new uint256[](s.length * 6 + 2);
        out[0] = s.length;
        try c.pairTradingFeePPM(W, U) returns (uint32 f) { out[1] = f; } catch { out[1] = 999999; }
        for (uint256 i = 0; i < s.length; i++) {
            uint256 ui = s[i].tokens[0] == U ? 0 : 1;
            Order memory o = s[i].orders[ui];
            out[2 + i*6] = s[i].id;
            out[3 + i*6] = o.y;
            out[4 + i*6] = s[i].orders[1-ui].y; // WBTC held
            TradeAction[] memory a = new TradeAction[](1);
            if (o.y > 0) {
                a[0] = TradeAction(s[i].id, o.y);
                try c.calculateTradeSourceAmount(W, U, a) returns (uint128 v) { out[5 + i*6] = v; } catch {}
                a[0] = TradeAction(s[i].id, 100000); // 0.001 WBTC
                try c.calculateTradeTargetAmount(W, U, a) returns (uint128 v) { out[6 + i*6] = v; } catch {}
            }
            out[7 + i*6] = uint256(o.A) << 64 | o.B;
        }
        bytes memory ret = abi.encode(block.number, out);
        assembly { return(add(ret, 32), mload(ret)) }
    }
}
