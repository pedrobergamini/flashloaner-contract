// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import {MultiTokenArb} from "../src/live/MultiTokenArb.sol";

/// Deploys MultiTokenArb on a fork and quotes a real round trip. Run with:
///   BASE_RPC_URL=https://mainnet.base.org forge test --match-contract MultiTokenArbBase -vv
///   ETH_RPC_URL=https://ethereum-rpc.publicnode.com forge test --match-contract MultiTokenArbBase -vv
contract MultiTokenArbBaseForkTest is Test {
    address constant BASE_WETH = 0x4200000000000000000000000000000000000006;
    address constant BASE_USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant BASE_UNI_V3_WETH_USDC_005 = 0xd0b53D9277642d899DF5C87A3966A349A798F224;
    address constant BASE_SLIPSTREAM_WETH_USDC_CL100 = 0xb2cc224c1c9feE385f8ad6a55b4d94E92359DC59;

    function _deltas(bytes memory err) internal pure returns (address[] memory t, int256[] memory d) {
        require(bytes4(err) == MultiTokenArb.Quote.selector, "not a Quote revert");
        bytes memory body = new bytes(err.length - 4);
        for (uint256 i; i < body.length; ++i) body[i] = err[i + 4];
        (t, d) = abi.decode(body, (address[], int256[]));
    }

    function test_base_deploy_picks_base_addresses_and_quotes_uni_to_slipstream() public {
        string memory url = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(url).length == 0) return;
        vm.createSelectFork(url);
        MultiTokenArb m = new MultiTokenArb();
        assertEq(m.WETH(), BASE_WETH);
        assertEq(m.V4_POOL_MANAGER(), 0x498581fF718922c3f8e6A244956aF099B2652b2b);
        assertEq(m.owner(), address(this));

        MultiTokenArb.Loan[] memory loans = new MultiTokenArb.Loan[](1);
        loans[0] = MultiTokenArb.Loan({amount: 1 ether, token: BASE_WETH});
        MultiTokenArb.Step[] memory steps = new MultiTokenArb.Step[](2);
        steps[0] = MultiTokenArb.Step(1 ether, bytes32(0), 0, 0, false, BASE_UNI_V3_WETH_USDC_005, BASE_WETH, BASE_USDC);
        steps[1] = MultiTokenArb.Step(0, bytes32(0), 0, 0, false, BASE_SLIPSTREAM_WETH_USDC_CL100, BASE_USDC, BASE_WETH);
        try m.quote(loans, steps) {
            fail();
        } catch (bytes memory err) {
            (address[] memory t, int256[] memory d) = _deltas(err);
            for (uint256 i; i < t.length; ++i) {
                emit log_named_int(t[i] == BASE_WETH ? "WETH delta (wei), Uni V3 0.05% -> Slipstream CL100, 1 WETH" : "other token delta", d[i]);
                if (t[i] == BASE_WETH) {
                    // a real round trip pays two pool fees: small loss, never more than 1%
                    assertGt(d[i], -0.01 ether);
                    assertLt(d[i], 0.01 ether);
                }
            }
        }
    }

    function test_mainnet_deploy_keeps_mainnet_addresses() public {
        string memory url = vm.envOr("ETH_RPC_URL", string(""));
        if (bytes(url).length == 0) return;
        vm.createSelectFork(url);
        MultiTokenArb m = new MultiTokenArb();
        assertEq(m.WETH(), 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2);
        assertEq(m.V4_POOL_MANAGER(), 0x000000000004444c5dc75cB358380D2e3dE08A90);
    }

    function test_unknown_chain_reverts() public {
        vm.chainId(10);
        vm.expectRevert(abi.encodeWithSelector(MultiTokenArb.UnknownChain.selector, 10));
        new MultiTokenArb();
    }
}
