// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {FixedBase} from "../utils/FixedBase.sol";
import {FixedLoans} from "../../src/spokes/FixedLoans.sol";

/// @notice P8: A LOT BRINGS AT MOST ITS DEBT; every share not needed to pay it returns to the borrower when
/// the debt is paid, in the same transaction. Written against the old behaviour first (a lot sold on past its debt into
/// `surplus`): every test here failed there.
contract FixedLoansP8Test is FixedBase {
    uint256 constant MAX = type(uint256).max;

    /// At 8x a whole-lot buyer pays the debt, not 8x it; he gets the shares the debt buys at the price (down); the rest is
    /// the borrower's in the same call; the loan is done; the spoke keeps no imdUSD.
    function test_P8_wholeLotAtEightTimesPaysTheDebtAndTheRestGoesBack() public {
        uint256 id = _forfeited(alice, 400e18);
        FixedLoans.Loan memory l = fl.loan(id);
        uint256 whole = fl.price(id); // nothing taken yet: the whole lot's price
        assertApproxEqAbs(whole, uint256(l.lotDebt) * 8, 100, "8x at the first block");
        uint256 a0 = simd.balanceOf(alice);
        uint256 b0 = usd.balanceOf(bob);
        vm.prank(bob);
        (uint256 taken, uint256 paid) = fl.take(id, MAX, MAX);
        assertEq(paid, l.lotDebt, "a lot brings at most its debt");
        assertEq(b0 - usd.balanceOf(bob), l.lotDebt);
        assertEq(taken, Math.mulDiv(l.lotDebt, l.lotShares, whole), "the shares the debt buys at the price, rounded down");
        assertEq(simd.balanceOf(alice) - a0, l.lotShares - taken, "every other share back to the borrower, same transaction");
        FixedLoans.Loan memory e = fl.loan(id);
        assertEq(e.state, 3, "done");
        assertEq(e.shares, 0);
        assertEq(e.debt, 0);
        assertEq(usd.balanceOf(address(fl)), 0, "nothing held for anyone");
        assertEq(_row().bad, 0);
        _assertBooks();
    }

    /// A partial take that would pay more than the debt is clamped to it: same rule as the whole lot.
    function test_P8_partialAboveTheDebtIsClamped() public {
        uint256 id = _forfeited(alice, 400e18);
        _pass(6 hours); // 4x
        FixedLoans.Loan memory l = fl.loan(id);
        uint256 whole = fl.price(id); // nothing taken yet: the whole lot's price
        uint256 a0 = simd.balanceOf(alice);
        vm.prank(bob);
        (uint256 taken, uint256 paid) = fl.take(id, l.lotShares / 2, MAX); // would cost 2x the debt
        assertEq(paid, l.lotDebt);
        assertEq(taken, Math.mulDiv(l.lotDebt, l.lotShares, whole));
        assertEq(simd.balanceOf(alice) - a0, l.lotShares - taken);
        assertEq(fl.loan(id).state, 3);
        _assertBooks();
    }

    /// Fuzzed over the time, two buyers and their sizes: what buyers pay never exceeds the debt; each pays at least the
    /// per-share price for what he gets; once the debt is 0 the loan is done and the borrower has every unsold share.
    /// forge-config: default.fuzz.runs = 512
    function testFuzz_P8_neverMoreThanTheDebt_restBackAtOnce(uint256 dt, uint256 f1, uint256 f2, uint256 debt) public {
        debt = bound(debt, 60e18, 900e18);
        uint256 id = _forfeited(alice, debt);
        vm.warp(vm.getBlockTimestamp() + bound(dt, 0, 72 hours - 1));
        FixedLoans.Loan memory l = fl.loan(id);
        uint256 whole = fl.price(id); // nothing taken yet: the whole lot's price at this block
        uint256 a0 = simd.balanceOf(alice);
        uint256 paidAll;
        uint256 takenAll;
        uint256[2] memory f = [f1, f2];
        address[2] memory who = [bob, carol];
        for (uint256 i; i < 2 && fl.loan(id).state == 2; ++i) {
            uint256 left = fl.loan(id).shares;
            uint256 want = bound(f[i], 1, left);
            vm.prank(who[i]);
            try fl.take(id, want, MAX) returns (uint256 t, uint256 p) {
                assertGe(t, 1, "never charged for zero shares");
                assertLe(t, want);
                // the buyer's price: at least the per-share price (rounding for the protocol), unless a dust debt below one
                // raw share's price was ended by that one raw share
                if (!(t == 1 && p * l.lotShares < whole)) assertGe(p * l.lotShares, t * whole, "paid under the price per share");
                paidAll += p;
                takenAll += t;
            } catch (bytes memory err) {
                assertEq(bytes4(err), FixedLoans.TooSmall.selector, "only the minimum-rest rule may refuse a take");
            }
        }
        assertLe(paidAll, l.lotDebt, "a lot brought more than its debt");
        FixedLoans.Loan memory e = fl.loan(id);
        if (e.state == 2) {
            assertEq(paidAll + e.debt, l.lotDebt);
            assertGt(e.debt, 0, "a paid lot left in sale");
        } else {
            assertEq(e.state, 3);
            if (paidAll == l.lotDebt) assertEq(simd.balanceOf(alice) - a0, l.lotShares - takenAll, "rest to the borrower");
            else assertEq(takenAll, l.lotShares, "sold out below the debt");
        }
        assertEq(usd.balanceOf(address(fl)), 0);
        _assertBooks();
    }

    /// Dust debt: a buyer leaves a few wei of debt; the next one-share take ends it (pays the dust, gets one raw share) and
    /// the rest goes back: 1 wei of debt never blocks the end, and nobody pays for zero shares.
    function test_P8_dustDebtIsEndedByTheNextTake() public {
        uint256 id = _forfeited(alice, 400e18);
        _pass(12 hours); // 2x: the whole lot costs twice the debt
        FixedLoans.Loan memory l = fl.loan(id);
        uint256 whole = fl.price(id); // nothing taken yet: the whole lot's price
        // the most shares whose price stays under the debt
        uint256 k = Math.mulDiv(uint256(l.lotDebt) - 1, l.lotShares, whole);
        while (Math.mulDiv(whole, k, l.lotShares, Math.Rounding.Ceil) >= l.lotDebt) --k;
        vm.prank(bob);
        (, uint256 p) = fl.take(id, k, MAX);
        uint256 dust = l.lotDebt - p;
        assertGt(dust, 0);
        assertLt(dust, 1e9, "a dust debt");
        assertEq(fl.loan(id).state, 2);
        uint256 a0 = simd.balanceOf(alice);
        vm.prank(carol);
        (uint256 t2, uint256 p2) = fl.take(id, 1, MAX);
        assertEq(t2, 1, "one raw share");
        assertEq(p2, dust, "pays the dust, not a share's price above it");
        assertEq(fl.loan(id).state, 3);
        assertEq(simd.balanceOf(alice) - a0, l.lotShares - k - 1);
        _assertBooks();
    }

    /// The borrower buying her own lot: she pays the debt and has every share back (she repays late; accepted).
    function test_P8_borrowerBuysHerOwnLot() public {
        uint256 id = _forfeited(alice, 400e18);
        FixedLoans.Loan memory l = fl.loan(id);
        uint256 s0 = simd.balanceOf(alice);
        uint256 u0 = usd.balanceOf(alice);
        vm.prank(alice);
        fl.take(id, MAX, MAX);
        assertEq(simd.balanceOf(alice) - s0, l.lotShares);
        assertEq(u0 - usd.balanceOf(alice), l.lotDebt);
        _assertBooks();
    }

    /// A lot whose debt is paid is over: nothing is left to close and nothing reaches the Treasury.
    function test_P8_aPaidLotIsNotLeftForClose() public {
        uint256 id = _forfeited(alice, 400e18);
        uint256 half = fl.loan(id).lotShares / 2;
        vm.prank(bob);
        fl.take(id, half, MAX); // at 8x
        assertEq(fl.loan(id).state, 3);
        _pass(72 hours);
        vm.expectRevert(FixedLoans.NotInSale.selector);
        fl.close(id);
        assertEq(simd.balanceOf(treasury), 0);
    }

    /// The quote view says exactly what a take does (shares, payment, whether it pays off), and with MAX the most a buyer can
    /// buy now and its cost.
    /// forge-config: default.fuzz.runs = 512
    function testFuzz_quoteTakeIsWhatTakeDoes(uint256 dt, uint256 want, uint256 debt) public {
        debt = bound(debt, 60e18, 900e18);
        uint256 id = _forfeited(alice, debt);
        vm.warp(vm.getBlockTimestamp() + bound(dt, 0, 72 hours - 1));
        uint256 lot = fl.loan(id).lotShares;
        want = bound(want, 1, lot);
        (uint256 mt, uint256 mp, bool moff) = fl.quoteTake(id, type(uint256).max);
        assertLe(mp, fl.loan(id).debt, "the most a buyer pays is at most the debt");
        assertEq(moff, mp == fl.loan(id).debt);
        if (!moff) assertEq(mt, lot, "under the debt: the whole lot");
        (uint256 qt, uint256 qp, bool off) = fl.quoteTake(id, want);
        uint256 a0 = simd.balanceOf(alice);
        vm.prank(bob);
        try fl.take(id, want, MAX) returns (uint256 t, uint256 p) {
            assertEq(t, qt);
            assertEq(p, qp);
            assertEq(fl.loan(id).state == 3 && p == fl.loan(id).lotDebt, off);
            if (off) assertEq(simd.balanceOf(alice) - a0, lot - t);
        } catch (bytes memory err) {
            assertFalse(off, "a take that pays off is never refused");
            assertEq(bytes4(err), FixedLoans.TooSmall.selector);
        }
    }

    function test_quoteTake_refusedOutsideASale() public {
        uint256 id = _open(alice, 400e18);
        vm.expectRevert(FixedLoans.NotInSale.selector);
        fl.quoteTake(id, 1);
        _toForfeit(id);
        fl.forfeit(id);
        _pass(72 hours);
        vm.expectRevert(FixedLoans.NotInSale.selector);
        fl.quoteTake(id, 1);
    }
}
