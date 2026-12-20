// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "forge-std/Test.sol";
import {MorphoShooter, MarketParams} from "../src/live/MorphoShooter.sol";

interface IMorphoView {
    function idToMarketParams(bytes32 id) external view returns (address, address, address, address, uint256);
}

interface IFactoryV3 {
    function getPool(address, address, uint24) external view returns (address);
}

interface ISlipFactory {
    function getPool(address, address, int24) external view returns (address);
}

interface IOracle {
    function price() external view returns (uint256);
}

interface IBal {
    function balanceOf(address) external view returns (uint256);
}

/// Replays a real Morpho liquidation on Base (tx 0xbd22b243..., cbBTC/USDC 86% market, 10 borrowers,
/// $267,316 repaid, 3.6468 cbBTC seized) through MorphoShooter, on a fork of the block before it.
/// Run: forge test --match-contract MorphoShooterFork --fork-url <base archive rpc> -vv
contract MorphoShooterForkTest is Test {
    bytes32 constant MARKET = 0x9103c3b4e834476c9a62ea009ba2c884ee42e94e6e314a26f04d312434191836;
    address constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
    address constant TREASURY = 0x65Bc3EF59813178adC96C1662FA74f2feB6066bF;
    uint256 constant BLOCK_LIQ = 0x32cce54; // block of real tx 0xbd22b243...

    function borrowers() internal view returns (address[] memory b) {
        b = new address[](10);
        b[0] = vm.parseAddress("0x80e5e23e3b870e8f724ed666e401edb3753fb939");
        b[1] = vm.parseAddress("0xf28b56bebd31c225b665b37eb77926bb58baf5ad");
        b[2] = vm.parseAddress("0x2df66416d6113bfb5e8f14a9df3eb9e0867a1552");
        b[3] = vm.parseAddress("0x90d55e510e73f81332f435a5902e072544a30704");
        b[4] = vm.parseAddress("0x197bdfe3d95321efcd5d04c98c6849c1d3593dda");
        b[5] = vm.parseAddress("0x61543a36bf48417461be581e4bba97b374c532ee");
        b[6] = vm.parseAddress("0x02c73cadd9bb76e72a94d048a45e4756f0b7831e");
        b[7] = vm.parseAddress("0xe0cd87bb5512b271a3982a1703ac4f44b13fe11f");
        b[8] = vm.parseAddress("0xb8c6d42d9cdc9bd16fb54bbbe746c9748e5a9bf1");
        b[9] = vm.parseAddress("0x254ae4d8b9aa03ca1674ea726b876b83abb78079");
    }

    function setUp() public {
        // Block before the real liquidation, with the oracle set to the price it had once the
        // oracle update earlier in that block landed (read at the liquidation block itself).
        string memory rpc = vm.envOr("BASE_ARCHIVE_RPC", string("https://base.drpc.org"));
        vm.createSelectFork(rpc, BLOCK_LIQ);
        (,, address oracle,,) = IMorphoView(MORPHO).idToMarketParams(MARKET);
        uint256 px = IOracle(oracle).price();
        vm.createSelectFork(rpc, BLOCK_LIQ - 1);
        console2.log("oracle price before:", IOracle(oracle).price());
        console2.log("oracle price after update:", px);
        vm.mockCall(oracle, abi.encodeWithSelector(IOracle.price.selector), abi.encode(px));
    }

    function params() internal view returns (MarketParams memory p) {
        (p.loanToken, p.collateralToken, p.oracle, p.irm, p.lltv) = IMorphoView(MORPHO).idToMarketParams(MARKET);
    }

    function tryPool(address pool, string memory name) internal returns (uint256 profit) {
        if (pool == address(0)) return 0;
        MorphoShooter s = new MorphoShooter(TREASURY);
        MorphoShooter.Job memory job = MorphoShooter.Job({params: params(), borrowers: borrowers(), pool: pool, minProfit: 0});
        uint256 t0 = IBal(USDC).balanceOf(TREASURY);
        uint256 g = gasleft();
        try s.run(job, 300_000e6) returns (uint256 p) {
            uint256 used = g - gasleft();
            profit = IBal(USDC).balanceOf(TREASURY) - t0;
            assertEq(profit, p, "profit went to treasury");
            console2.log(name, pool);
            console2.log("   profit to treasury (USDC, 6 dp):", profit);
            console2.log("   gas used:", used);
        } catch (bytes memory err) {
            console2.log(name, "reverted");
            console2.logBytes(err);
        }
    }

    function test_replay_real_liquidation() public {
        MarketParams memory p = params();
        assertEq(p.loanToken, USDC);
        assertEq(p.collateralToken, CBBTC);
        uint256 snap = vm.snapshotState();
        uint256 best;
        uint24[3] memory fees = [uint24(100), 500, 3000];
        for (uint256 i; i < 3; i++) {
            uint256 r = tryPool(IFactoryV3(0x33128a8fC17869897dcE68Ed026d694621f6FDfD).getPool(CBBTC, USDC, fees[i]), "Uniswap V3 fee");
            if (r > best) best = r;
            vm.revertToState(snap);
        }
        int24[3] memory ts = [int24(1), 100, 200];
        for (uint256 i; i < 3; i++) {
            uint256 r = tryPool(ISlipFactory(0x5e7BB104d84c7CB9B682AaC2F3d509f5F406809A).getPool(CBBTC, USDC, ts[i]), "Aerodrome Slipstream ts");
            if (r > best) best = r;
            vm.revertToState(snap);
        }
        console2.log("BEST profit (USDC, 6 dp):", best);
        assertGt(best, 0, "no pool made money");
    }

    function test_healthy_borrower_is_skipped_and_reverts_no_profit() public {
        MorphoShooter s = new MorphoShooter(TREASURY);
        address[] memory b = new address[](1);
        b[0] = address(0xdead);
        MorphoShooter.Job memory job = MorphoShooter.Job({
            params: params(), borrowers: b, pool: IFactoryV3(0x33128a8fC17869897dcE68Ed026d694621f6FDfD).getPool(CBBTC, USDC, 500), minProfit: 1
        });
        vm.expectRevert(abi.encodeWithSelector(MorphoShooter.NoProfit.selector, 0, 1));
        s.run(job, 1000e6);
    }

    function test_only_operator() public {
        MorphoShooter s = new MorphoShooter(TREASURY);
        MorphoShooter.Job memory job;
        vm.prank(address(0xbeef));
        vm.expectRevert(MorphoShooter.NotOperator.selector);
        s.run(job, 1);
    }
}
