// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LenderBase} from "test/utils/LenderBase.sol";

/// Goal audit BFB-1 (STATED, not changed; ImdUSD.feeBase + MorphoLender NatSpec, the operator runbook, not public): the allocator's withdraw
/// (hub.burn) then supply (hub.mint) in two txs is a third fee-free round trip. Pins the stated bound: it lowers feeBase by
/// at most the amount, only for the rest of that bucket and the next (1-2 h), never raises it, and costs the allocator nothing.
contract LenderRoundTripTest is LenderBase {
    function testFuzz_BFB1_known_allocatorRoundTripBound(uint256 x) public {
        _supply(0, 100_000e18);
        _pass(3 hours);
        uint256 fb = usd.feeBase();
        x = bound(x, 1e18, 99_000e18);
        uint256 balA = usd.balanceOf(allocator);
        uint256 prin = _principal(0);
        vm.prank(allocator);
        lender.withdraw(0, x); // tx1: burns x
        vm.roll(block.number + 1);
        vm.prank(allocator);
        lender.supply(0, x); // tx2 (next block or same block): mints x back
        assertEq(_principal(0), prin, "position restored");
        assertEq(usd.balanceOf(allocator), balA, "no fee paid by the allocator");
        uint256 low = usd.feeBase();
        assertLe(low, fb, "never raises it");
        assertGe(low + x + 2, fb, "lowers it by at most the round trip's amount (Morpho rounds a wei against the supplier)");
        _pass(2 hours); // two bucket boundaries: the restored supply has stood
        assertEq(usd.feeBase(), usd.totalSupply(), "1-2 h only: the standing supply again");
        assertGe(usd.feeBase() + 2, fb);
    }
}
