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
}
