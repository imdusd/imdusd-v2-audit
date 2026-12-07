// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {SeatsTest} from "test/house/unit/Seats.t.sol";
import {MockDistributor} from "test/house/utils/SeatMocks.sol";
import {SeatAccount} from "src/house/seats/SeatAccount.sol";
import {_pid} from "test/house/utils/Pid.sol";

/// @notice Goal audit (job 92cb2435) HS-3 (C4/P3): a reward the seat's account earned under the borrower but nobody claimed
/// before a forced sale must not reach the buyer (or the Treasury). The goal proof (take, re-deposit the same tokenId, claim,
/// in one bundle: credited to the buyer) fails before the fix.
contract GoalESeatClaimTest is SeatsTest {
    uint256 constant WINDOW = 2 days; // SeatJoin.SALE_CLAIM_WINDOW (a literal so this file also builds on the code before the fix)

    function _claimFor(address acct, uint256 amount) internal {
        address[] memory toks = new address[](1);
        toks[0] = address(reward);
        SeatAccount(acct).claim(
            address(dist), abi.encodeCall(MockDistributor.claim, (acct, address(reward), amount)), toks, address(0), 0
        );
    }

    function test_HS3_pendingClaimStaysTheBorrowersAfterTake() public {
        _allow(address(dist), MockDistributor.claim.selector, 1);
        _pledge(alice, 1, 1_500e18);
        address acct = seatJoin.accountOf(1);
        _crash();
        liquidator.liquidate(_pid(SEAT, alice));
        _cash(bob, 5_000e18);
        vm.startPrank(bob);
        usd.approve(address(seatJoin), type(uint256).max);
        seatJoin.take(_pid(SEAT, alice), type(uint256).max); // one bundle: take, deposit, claim
        seatJoin.deposit(1);
        _claimFor(acct, 100e18);
        vm.stopPrank();
        assertEq(seatJoin.owed(1, address(reward), alice), 100e18, "the pending claim reached the buyer");
        assertEq(seatJoin.owed(1, address(reward), bob), 0);
    }

    /// The same through the Treasury's floor option: the Treasury becomes the holder, the borrower keeps the arrival.
    function test_HS3_pendingClaimStaysTheBorrowersAfterTakeFloor() public {
        _allow(address(dist), MockDistributor.claim.selector, 1);
        _pledge(alice, 1, 1_500e18);
        address acct = seatJoin.accountOf(1);
        _cash(bob, 5_000e18);
        vm.prank(bob);
        usd.transfer(address(treasury), 3_000e18);
        _governTreasury(address(usd), address(seatJoin), 3_000e18);
        _crash();
        _refresh();
        liquidator.liquidate(_pid(SEAT, alice));
        _skip(6 hours);
        _refresh();
        spot.set(1.6e18);
        seatJoin.takeFloor(_pid(SEAT, alice));
        assertEq(seatJoin.holderOf(1), address(treasury));
        _claimFor(acct, 40e18);
        assertEq(seatJoin.owed(1, address(reward), alice), 40e18);
        assertEq(seatJoin.owed(1, address(reward), address(treasury)), 0);
    }

    /// After the window, credit follows the holder again (the buyer's own earnings are his).
    function test_HS3_afterTheWindowCreditFollowsTheHolder() public {
        _allow(address(dist), MockDistributor.claim.selector, 1);
        _pledge(alice, 1, 1_500e18);
        address acct = seatJoin.accountOf(1);
        _crash();
        liquidator.liquidate(_pid(SEAT, alice));
        _cash(bob, 5_000e18);
        vm.startPrank(bob);
        usd.approve(address(seatJoin), type(uint256).max);
        seatJoin.take(_pid(SEAT, alice), type(uint256).max);
        seatJoin.deposit(1);
        vm.stopPrank();
        _skip(WINDOW - 1);
        _claimFor(acct, 10e18);
        assertEq(seatJoin.owed(1, address(reward), alice), 10e18, "inside the window: the borrower's");
        _skip(1);
        _claimFor(acct, 30e18);
        assertEq(seatJoin.owed(1, address(reward), bob), 30e18, "after it: the holder's");
        assertEq(seatJoin.owed(1, address(reward), alice), 10e18);
    }

    /// A voluntary change of holder (withdraw, re-deposit by someone else) opens no window: credit follows the reporter's
    /// moment, as before.
    function test_HS3_voluntaryWithdrawOpensNoWindow() public {
        _allow(address(dist), MockDistributor.claim.selector, 1);
        vm.startPrank(alice);
        address acct = seatJoin.deposit(1);
        seatJoin.withdraw(1, bob);
        vm.stopPrank();
        vm.startPrank(bob);
        nft.approve(address(seatJoin), 1);
        seatJoin.deposit(1);
        vm.stopPrank();
        _claimFor(acct, 5e18);
        assertEq(seatJoin.owed(1, address(reward), bob), 5e18);
    }

    // ---------------------------------------------------------------- goal 2 SFJ-1 (P3)
    /// PROPERTY (P3 / README HS-3): an arrival reported inside a forced-sold borrower's SALE_CLAIM_WINDOW is that borrower's,
    /// whatever happens to the seat in the window. Every writer of `soldFrom` is `_sold`, reached from `take` and `takeFloor`:
    /// a SECOND forced sale of the same seat inside the first borrower's window (by either route) keeps the earliest unexpired
    /// record. Both tests FAIL before the fix (the second sale overwrote alice's record: her pending reward went to bob).

    /// Alice is forced-sold to bob; bob re-pledges at once; an in-cap fall; bob is forced-sold (by `take`) inside her window.
    function _secondSaleInsideWindow(bool second_byTakeFloor) internal returns (address acct, uint64 until1) {
        _allow(address(dist), MockDistributor.claim.selector, 1);
        _pledge(alice, 1, 1_500e18);
        acct = seatJoin.accountOf(1);
        if (second_byTakeFloor) {
            _cash(keeper, 5_000e18);
            vm.prank(keeper);
            usd.transfer(address(treasury), 3_000e18);
            _governTreasury(address(usd), address(seatJoin), 3_000e18);
            _refresh();
        }
        _crash();
        liquidator.liquidate(_pid(SEAT, alice));
        _cash(bob, 5_000e18);
        vm.startPrank(bob);
        usd.approve(address(seatJoin), type(uint256).max);
        seatJoin.take(_pid(SEAT, alice), type(uint256).max); // first forced sale: alice's window opens
        vm.stopPrank();
        (, until1) = seatJoin.soldFrom(1);
        _pledge(bob, 1, 1_100e18);
        _skip(1 hours);
        median.set(1.28e18);
        spot.set(1.28e18);
        liquidator.liquidate(_pid(SEAT, bob));
        if (second_byTakeFloor) {
            _skip(6 hours);
            median.set(1.28e18);
            spot.set(1.28e18); // raw spot above the floor
            ethFeed.set(ethFeed.value());
            seatJoin.takeFloor(_pid(SEAT, bob));
        } else {
            _cash(keeper, 5_000e18);
            vm.startPrank(keeper);
            usd.approve(address(seatJoin), type(uint256).max);
            seatJoin.take(_pid(SEAT, bob), type(uint256).max);
            vm.stopPrank();
        }
        assertLt(vm.getBlockTimestamp(), until1, "still inside alice's window");
    }

    function test_SFJ1_secondTakeInsideWindowKeepsTheFirstBorrowersCredit() public {
        (address acct, uint64 until1) = _secondSaleInsideWindow(false);
        (address h, uint64 u) = seatJoin.soldFrom(1);
        assertEq(h, alice, "the earliest unexpired record stands");
        assertEq(u, until1, "with its own end");
        _claimFor(acct, 100e18);
        assertEq(seatJoin.owed(1, address(reward), alice), 100e18, "P3: alice's reward reported inside her window is hers");
        assertEq(seatJoin.owed(1, address(reward), bob), 0, "not the first buyer's");
        // After alice's window the usual rule (S4): the seat is out of the join, so its last holder (bob) is credited; bob's own
        // sale opened no window of its own (stated).
        vm.warp(until1);
        _claimFor(acct, 7e18);
        assertEq(seatJoin.owed(1, address(reward), bob), 7e18, "after the earliest window: the last holder's");
    }

    function test_SFJ1_secondSaleByTakeFloorInsideWindowKeepsTheFirstBorrowersCredit() public {
        (address acct,) = _secondSaleInsideWindow(true);
        (address h,) = seatJoin.soldFrom(1);
        assertEq(h, alice, "the earliest unexpired record stands (takeFloor route)");
        _claimFor(acct, 100e18);
        assertEq(seatJoin.owed(1, address(reward), alice), 100e18, "P3: alice's reward reported inside her window is hers");
        assertEq(seatJoin.owed(1, address(reward), address(treasury)), 0);
    }

    /// Control: a second forced sale AFTER the first window ended opens a new window for the second borrower.
    function test_SFJ1_secondSaleAfterWindowOpensANewOne() public {
        _pledge(alice, 1, 1_500e18);
        _crash();
        liquidator.liquidate(_pid(SEAT, alice));
        _cash(bob, 5_000e18);
        vm.startPrank(bob);
        usd.approve(address(seatJoin), type(uint256).max);
        seatJoin.take(_pid(SEAT, alice), type(uint256).max);
        vm.stopPrank();
        _skip(WINDOW);
        _refresh();
        _pledge(bob, 1, 1_100e18);
        median.set(1.28e18);
        spot.set(1.28e18);
        liquidator.liquidate(_pid(SEAT, bob));
        _cash(keeper, 5_000e18);
        vm.startPrank(keeper);
        usd.approve(address(seatJoin), type(uint256).max);
        seatJoin.take(_pid(SEAT, bob), type(uint256).max);
        vm.stopPrank();
        (address h, uint64 u) = seatJoin.soldFrom(1);
        assertEq(h, bob, "a new window for the second borrower");
        assertEq(u, vm.getBlockTimestamp() + WINDOW);
    }
}
