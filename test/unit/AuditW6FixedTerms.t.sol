// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {FixedBase} from "../utils/FixedBase.sol";
import {FixedLoans} from "../../src/spokes/FixedLoans.sol";

/// A review before wave 6.
/// W4 property: for ANY term SET_TERMS allows (1 to 90 days), an extension leaves at most term + window, and the window
/// (min(EXTEND_WINDOW, term / 4)) is shorter than the term it adds, so no two extensions under one set of terms can be
/// bought in one window (a 1-day term used to buy 4 days at one lend price in the block of open).
/// W5 property: the minimum debt in force is checked on every extension, paid down or not: a loan under a raised minimum
/// cannot extend, and its own minimum (and so its partial repayments) stays what it was.
contract AuditW6FixedTermsTest is FixedBase {
    uint256 constant MAX = type(uint256).max;

    function testFuzz_W4_extensionsCannotBeBoughtTogether(uint256 term, uint256 when) public {
        FixedLoans.Terms memory t = _terms();
        t.term = uint32(bound(term, 1 days, 90 days));
        _govApply(abi.encode(uint8(2), t));
        _affirm();
        uint256 id = _open(alice, 500e18);
        uint256 w = fl.extendWindow();
        assertLt(w, t.term, "the window is shorter than the term");
        vm.prank(alice);
        vm.expectRevert(FixedLoans.ExtendTooEarly.selector);
        fl.extend(id, MAX); // at open
        uint256 at = fl.loan(id).expiry - bound(when, 1, w);
        vm.warp(at);
        _affirm();
        vm.startPrank(alice);
        fl.extend(id, MAX);
        assertLe(fl.loan(id).expiry - vm.getBlockTimestamp(), t.term + w, "at most term + window left");
        vm.expectRevert(FixedLoans.ExtendTooEarly.selector);
        fl.extend(id, MAX); // the same block
        vm.stopPrank();
    }

    /// The window is a quarter of the term, never more than EXTEND_WINDOW (3 days): a 14-day term gets 3 days, a 90-day term 3.
    function test_W4_windowIsAQuarterOfTheTermAtMostThreeDays() public {
        FixedLoans.Terms memory t = _terms();
        t.term = 8 days;
        _govApply(abi.encode(uint8(2), t));
        assertEq(fl.extendWindow(), 2 days);
        t.term = 90 days;
        _govApply(abi.encode(uint8(2), t));
        assertEq(fl.extendWindow(), 3 days);
    }

    /// Was test_C_shortTermExtensionsAreBoughtAtOpen.
    function test_W4_aOneDayTermBuysNothingAtOpen() public {
        FixedLoans.Terms memory t = _terms();
        t.term = 1 days;
        _govApply(abi.encode(uint8(2), t));
        _affirm();
        uint256 id = _open(alice, 500e18);
        assertEq(fl.extendWindow(), 6 hours);
        vm.prank(alice);
        vm.expectRevert(FixedLoans.ExtendTooEarly.selector);
        fl.extend(id, MAX);
    }

    /// Was test_B_extendKeepsALoanUnderTheMinimumInForce.
    function test_W5_aLoanUnderARaisedMinimumCannotExtend() public {
        uint256 id = _open(alice, 60e18);
        uint256 min0 = fl.loan(id).minDebt;
        FixedLoans.Limits memory x = _limits();
        x.minDebt = 500e18;
        _govApply(abi.encode(uint8(3), x));
        _toExtend(id);
        vm.prank(alice);
        vm.expectRevert(FixedLoans.TooSmall.selector);
        fl.extend(id, MAX);
        FixedLoans.Loan memory l = fl.loan(id);
        assertEq(l.minDebt, min0, "its own minimum is unchanged");
        vm.prank(alice);
        fl.repay(id, 1e18); // partial repayments still work under its own minimum
    }
}
