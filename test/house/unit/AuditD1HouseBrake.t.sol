// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LedgerCommon} from "../../../src/common/LedgerCommon.sol";
import {HouseRig} from "../utils/HouseRig.sol";
import {IMinterHub} from "../../../src/hub/IMinterHub.sol";
import {LedgerBase} from "../../../src/house/LedgerBase.sol";

/// Found by an internal review.
/// PROPERTY: the house lends no new debt while ANY of its losses is uncovered: reported at the hub, marked by the Safe, or
/// booked here and not yet reported (a liquidation's report failed silently). Reporting it moves the brake to the hub's
/// reading; covering it there releases it.
contract AuditD1HouseBrakeTest is HouseRig {
    function setUp() public {
        _setUpHouse();
    }

    function test_unreportedBookedLossBrakes() public {
        uint256 ib = _open(bob, SIMD, 3_000e18, 6_000e18, 0.05e18);
        simdFeed.set(1.5e18);
        _fund(eve, 10_000e18);
        // The hub refuses the liquidation's report (any reason): the liquidation still goes through (try/catch).
        vm.mockCallRevert(address(hub), abi.encodeWithSelector(IMinterHub.reportLoss.selector), "down");
        vm.prank(eve);
        (,, uint256 bad) = liquidator.liquidate(ib);
        assertGt(bad, 0);
        assertEq(_houseBad(), 0, "the hub was told nothing");
        assertGt(ledger.totalBadDebt(), 0, "booked here");
        // No new house debt on a booked, unreported loss.
        simdFeed.set(5e18);
        _fund(alice, 0);
        vm.expectRevert(abi.encodeWithSelector(LedgerCommon.Braked.selector, ledger.totalBadDebt(), 0));
        _open(alice, SIMD, 2_000e18, 1_000e18, 0.05e18);
        // The report lands later (the keeper's pass): the brake now reads the hub's loss, as before.
        vm.clearMockedCalls();
        ledger.reportLoss(SIMD);
        assertEq(ledger.totalBadDebt(), 0);
        assertGt(_houseBad(), 0);
        vm.expectPartialRevert(bytes4(keccak256("Braked(uint256,uint256)"))); // the house brake (B8)
        _open(alice, SIMD, 2_000e18, 1_000e18, 0.05e18);
    }
}
