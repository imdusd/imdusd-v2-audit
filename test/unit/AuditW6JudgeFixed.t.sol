// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {FixedBase} from "../utils/FixedBase.sol";
import {FixedLoans} from "../../src/spokes/FixedLoans.sol";
import {Gov} from "../utils/Gov.sol";

/// Wave-6 swarm audit, panel 4 (fixed loans), judge findings (job 157d860f). Every test here FAILS before the wave-6 fixes.
contract AuditW6JudgeFixedTest is FixedBase {
    uint256 constant MAX = type(uint256).max;

    function _t(uint32 term, uint32 grace, uint8 maxExt) internal pure returns (FixedLoans.Terms memory) {
        return FixedLoans.Terms(term, grace, 100, maxExt, 80_000, 6 hours, 72 hours, 5_000);
    }

    function _setTerms(FixedLoans.Terms memory t) internal {
        _govApply(abi.encode(uint8(2), t));
        _affirm();
    }

    // ------------------------------------------------------------------ J0 (medium)

    /// PROPERTY (C5, P2): no extension brings the date a loan can be forfeited (expiry + grace) EARLIER. The judge's proof.
    function test_J0_extendNeverBringsTheForfeitDateEarlier() public {
        _setTerms(_t(14 days, 14 days, 3));
        uint256 id = _open(alice, 112e18);
        _setTerms(_t(1 days, 12 hours, 3));
        FixedLoans.Loan memory l = fl.loan(id);
        uint256 before = uint256(l.expiry) + l.grace;
        vm.warp(l.expiry - fl.extendWindow());
        _affirm();
        vm.prank(alice);
        fl.extend(id, MAX);
        l = fl.loan(id);
        assertGe(uint256(l.expiry) + l.grace, before, "an extension brought the forfeit date earlier");
        assertLe(l.grace, 14 days, "the kept grace is at most the old one");
        // forfeit is refused until that date
        vm.warp(before);
        vm.expectRevert(FixedLoans.NotExpired.selector);
        fl.forfeit(id);
    }

    // ------------------------------------------------------------------ J1

    /// PROPERTY: a stranger's payment never decides a borrower's loan: only the borrower repays in part (anyone repays in full).
    function test_J1_strangerCannotRepayInPart_soCannotTakeTheExtensionAway() public {
        uint256 id = _open(alice, 60e18);
        vm.prank(governor);
        fl.lowerLendPrice(0.6e18);
        vm.prank(stranger);
        vm.expectRevert(FixedLoans.NotBorrower.selector);
        fl.repay(id, 2e18);
        _extend(alice, id); // she still extends
        assertEq(fl.loan(id).extensions, 1);
    }

    function test_J1_dustInFrontCannotRevertHerPartialRepayment() public {
        uint256 id = _open(alice, 200e18);
        uint256 d = fl.loan(id).debt;
        vm.prank(stranger);
        try fl.repay(id, 1) {} catch {}
        vm.prank(alice);
        fl.repay(id, d - 50e18); // lands
        assertEq(fl.loan(id).debt, 50e18);
    }

    function test_J1_anyoneStillRepaysInFull() public {
        uint256 id = _open(alice, 100e18);
        vm.prank(stranger);
        fl.repay(id, MAX);
        assertEq(fl.loan(id).state, 3, "DONE");
    }

    // ------------------------------------------------------------------ J2

    /// PROPERTY: an affirm binds the price it affirmed: a matured raise applied afterwards (by anyone) lends nothing until the
    /// Safe affirms again. The judge's numbers: 0.875 proposed and left, affirm at 0.70, a stranger applies.
    function test_J2_aRaiseAppliedAfterTheAffirmLendsNothingUntilReaffirmed() public {
        _gov(abi.encode(uint8(1), uint128(0.875e18)));
        _pass(8 days);
        _affirm();
        Gov.execNotBy(stranger, address(fl), 1);
        uint256 s = _sharesFor(500e18) * 70 / 87; // 800 IMD-ish worth
        vm.prank(alice);
        vm.expectRevert(FixedLoans.PriceStale.selector);
        fl.open(s, 0);
        assertEq(fl.openRoom(), 0);
        _affirm(); // the Safe has looked at 0.875
        vm.prank(alice);
        fl.open(s, 0);
    }

    // ------------------------------------------------------------------ J3

    /// PROPERTY: open/extend never bind the caller to terms she was not quoted: a SET_TERMS a stranger applies in front makes
    /// her open revert (PriceStale), never a loan with another term.
    function test_J3_aTermsApplyInFrontRevertsTheOpen() public {
        _gov(abi.encode(uint8(2), _t(1 days, 12 hours, 0)));
        _pass(48 hours);
        _affirm();
        uint256 s = _sharesFor(500e18);
        (,, uint256 out) = fl.quote(s);
        uint256 quotedTerm = fl.terms().term;
        Gov.execNotBy(stranger, address(fl), 2); // in front
        vm.prank(alice);
        try fl.open(s, out) returns (uint256 id) {
            assertEq(fl.loan(id).expiry, vm.getBlockTimestamp() + quotedTerm, "the loan's term is not the one quoted");
        } catch (bytes memory e) {
            assertEq(bytes4(e), FixedLoans.PriceStale.selector);
        }
    }

    // ------------------------------------------------------------------ J4

    /// PROPERTY (P12): two extensions are never bought in one transaction, also across a SET_TERMS apply that widens the window.
    function test_J4_noSecondExtensionAcrossASetTermsApply() public {
        _setTerms(_t(2 days, 24 hours, 3));
        _gov(abi.encode(uint8(2), _t(90 days, 24 hours, 3)));
        _pass(12 hours);
        uint256 id = _open(alice, 500e18);
        _pass(36 hours); // the proposal is mature, the loan in its 12 h window
        _affirm();
        vm.startPrank(alice);
        fl.extend(id, MAX);
        vm.stopPrank();
        Gov.execNotBy(alice, address(fl), 2);
        vm.startPrank(alice);
        try fl.extend(id, MAX) {} catch {}
        vm.stopPrank();
        assertEq(fl.loan(id).extensions, 1, "two extensions bought in one block at one lend price");
    }

    // ------------------------------------------------------------------ J6 (info)

    /// PROPERTY (P4): using up the bucket or the surge always costs a fee: feeBps 0 is refused.
    function test_J6_zeroFeeTermsAreRefused() public {
        FixedLoans.Terms memory t = _t(14 days, 24 hours, 3);
        t.feeBps = 0;
        vm.prank(governor);
        vm.expectRevert(FixedLoans.BadConfig.selector);
        Gov.tlOf(address(fl)).queue(address(fl), abi.encode(uint8(2), t));
    }
}
