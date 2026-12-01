// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {AuditD1ExoticMarginTest} from "./AuditD1ExoticMargin.t.sol";

/// a review before wave 6: the hub reserve has an order (non-exotic rows first), so the core brake under the exotic
/// margin reads the same whichever row anyone asks the reserve to cover, and a stable-module loss brakes whenever it
/// alone would.
contract AuditD1ReserveOrderTest is AuditD1ExoticMarginTest {
    function _rowOf(address spoke) internal view returns (uint256) {
        return hub.indexOf(spoke) - 1;
    }

    /// The reviewer's state: stable loss S, exotic loss S, reserve S paid in after both, margin >= S.
    function test_strangerCannotFlipTheBrakeByChoosingTheRow() public {
        uint256 S = _allowed() + 3_000e18;
        mod.report(S);
        assertFalse(_canBorrow(), "the stable-module loss alone brakes");
        house.report(S);
        house.pay(S);
        bool before = _canBorrow();
        uint256 snap = vm.snapshotState();
        uint256 hr = _rowOf(address(house));
        uint256 mr = _rowOf(address(mod));
        vm.prank(stranger);
        hub.coverFromReserve(hr); // asks for the exotic row: the reserve goes to the stable row first
        (,,,,,, uint128 badMod,,) = hub.rows(mr); // bad only: lossOf also counts what the reserve paid
        (,,,,,, uint128 badHouse,,) = hub.rows(hr);
        assertEq(badMod, 0, "the non-exotic loss was covered first");
        assertEq(badHouse, S, "nothing was left for the exotic row");
        assertEq(_canBorrow(), before, "covering by the exotic row changed nothing");
        vm.revertToState(snap);
        vm.prank(stranger);
        hub.coverFromReserve(mr);
        assertEq(_canBorrow(), before, "covering by the stable row changed nothing");
    }

    /// The hub's part of the brake, as LedgerBase._checkBrake reads it.
    function _hubTerm() internal view returns (uint256 h) {
        h = hub.unbacked();
        uint256 m = params.exoticMargin();
        uint256 e = hub.exoticUnbacked();
        if (e < m) m = e;
        h = h > m ? h - m : 0;
    }

    /// Any sizes: with no Safe mark the braked amount is the same before a reserve cover and after it, by either row in
    /// either order (the allowance itself moves by 1% of what a cover burns: supply fell); and a stable-module loss is
    /// never braked less than it alone would be. With a Safe MARK standing above a row's bad, covering that row's bad
    /// spends reserve without lowering what the mark claims (a mark falls only by its 48 h proposal), so the braked amount
    /// can only RISE, by at most the reserve burned: known, stated in the hub's NatSpec; never a loosening.
    function testFuzz_reserveCoverNeverMovesTheBrakedAmount(uint256 s_, uint256 e_, uint256 r_, uint256 mark, uint8 how) public {
        uint256 a = _allowed();
        s_ = bound(s_, 0, a * 3);
        e_ = bound(e_, 0, a * 3);
        r_ = bound(r_, 0, a * 6);
        if (s_ != 0) mod.report(s_);
        if (e_ != 0) house.report(e_);
        if (how & 2 != 0) {
            uint256 row = _rowOf(how & 4 != 0 ? address(house) : address(mod));
            uint128 mk = uint128(bound(mark, 1, a * 3));
            vm.prank(governor);
            hub.markLoss(row, mk);
        }
        if (r_ != 0) house.pay(r_);
        (uint256 S,) = hub.lossOf(address(mod)); // what was really booked
        uint256 R = usd.balanceOf(address(hub));
        uint256 before = _hubTerm();
        bool marked = how & 2 != 0;
        assertGe(before, S > R ? S - R : 0, "a stable-module loss is braked at least as it alone would be");
        bool exoticFirst = how & 1 != 0;
        (uint256 r1, uint256 r2) = exoticFirst ? (_rowOf(address(house)), _rowOf(address(mod))) : (_rowOf(address(mod)), _rowOf(address(house)));
        vm.prank(stranger);
        hub.coverFromReserve(r1);
        if (marked) {
            assertGe(_hubTerm(), before, "a cover loosened the brake under a mark");
            assertLe(_hubTerm(), before + R, "a cover tightened by more than the reserve it burned");
            return;
        }
        assertEq(_hubTerm(), before, "first cover moved the braked amount");
        vm.prank(stranger);
        hub.coverFromReserve(r2);
        assertEq(_hubTerm(), before, "second cover moved the braked amount");
    }
}
