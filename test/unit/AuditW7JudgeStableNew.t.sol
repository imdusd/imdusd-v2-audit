// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StableModule} from "../../src/peg/StableModule.sol";
import {StableBase, StableViews} from "../utils/StableKit.sol";

/// Wave-7 panel 2 fixes: the new surface (does not compile before the fix by design).
contract AuditW7JudgeStableNewTest is StableBase {
    using StableViews for StableModule;

    function setUp() public {
        _setUpStable();
        _mint(alice, address(usds), 40_000e18);
        mod.rebalance(address(usds));
    }

    /// M2: the act drops the vault it names (and the pending SET_YIELD), reporting the shortfall it opens.
    function test_M2_abandonVaultDropsTheNamedVault() public {
        _propose(abi.encode(SET_YIELD | 1, address(adapter), uint16(5_000), uint16(2_500), uint128(10_000e18), uint16(2_000)));
        vm.prank(governor);
        mod.abandonVault(1, address(adapter));
        assertEq(mod.strandedOf(address(adapter)), 2);
        assertEq(mod.leg(1).adapter, address(0));
        assertTrue(mod.leg(1).halted);
        (, uint256 eta) = mod.pendingOf(SET_YIELD | 1);
        assertEq(eta, 0, "the pending SET_YIELD is dropped");
    }

    /// M2: naming another vault (or none) changes nothing and never reverts (an incident act).
    function test_M2_abandonVaultNamingAnotherVaultIsANoOp() public {
        uint256 minted = mod.mintedOf(address(usds));
        vm.prank(governor);
        mod.abandonVault(1, address(0xdead));
        assertEq(mod.leg(1).adapter, address(adapter));
        assertFalse(mod.leg(1).halted);
        assertEq(mod.mintedOf(address(usds)), minted);
        vm.prank(governor);
        mod.abandonVault(0, address(0)); // a leg with no vault
        assertFalse(mod.leg(0).halted);
    }
}
