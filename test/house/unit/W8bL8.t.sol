// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {BackstopBase} from "./Backstop.t.sol";
import {BackstopCommon} from "../../../src/common/BackstopCommon.sol";

/// Wave 8b L8 (documented, no code change): a request a chain of first-loss waits held stays payable until CLAIM_WINDOW after
/// the chain's last wait ends, however long the chain (BackstopCommon NatSpec; the operator runbook, not public). Five 12-second waits keep it payable
/// 11 days past maturity; with no wait it lapses at maturity + CLAIM_WINDOW.
contract W8bL8Test is BackstopBase {
    function _go(uint256 dt) internal {
        vm.warp(vm.getBlockTimestamp() + dt);
    }

    function test_chainOfShortWaitsKeepsARequestPayable_documented() public {
        _deposit(edgeS, alice, 10_000e18);
        _deposit(edgeS, bob, 10_000e18);
        _go(3 days);
        edgeS.realize(alice);
        edgeS.realize(bob);
        uint256 sh = edgeS.balanceOf(alice);
        vm.prank(alice);
        edgeS.requestWithdraw(sh);
        uint256 m = vm.getBlockTimestamp() + 7 days;
        _go(8 days);
        for (uint256 i; i < 5; ++i) {
            ledger.setBad(SIMD, 1e18);
            _go(12);
            edgeS.coverBadDebt(SIMD);
            _go(2 days - 13);
        }
        assertGt(vm.getBlockTimestamp(), m + 10 days);
        vm.prank(alice);
        edgeS.withdraw(alice); // the stated bound: the chain carries the claim window
    }

    function test_control_noWaitLapses() public {
        _deposit(edgeS, alice, 10_000e18);
        _go(3 days);
        edgeS.realize(alice);
        uint256 sh = edgeS.balanceOf(alice);
        vm.prank(alice);
        edgeS.requestWithdraw(sh);
        _go(7 days + 2 days);
        vm.prank(alice);
        vm.expectRevert(BackstopCommon.Expired.selector);
        edgeS.withdraw(alice);
    }
}
