// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LiquidatorCommon} from "../../../src/common/LiquidatorCommon.sol";
import {HouseRig} from "../utils/HouseRig.sol";
import {Liquidator} from "../../../src/house/Liquidator.sol";

/// An internal review: tests written for the survivors of the re-anchored house mutation list
/// (script/house/mutate-house.py).
contract AuditS12HouseMutantsTest is HouseRig {
    function setUp() public {
        _setUpHouse();
    }

    /// PROPERTY (B6, Ledger.collectable): a cover burns at most the hub outstanding of the house, which is its use LESS the loss
    /// already reported to the hub. A cover of booked bad debt that includes interest never minted (B1) collects the
    /// outstanding and cancels the rest; it never asks the hub to burn past the outstanding (that would revert every cover).
    function test_coverCollectsOnlyTheOutstandingAfterAReportedLoss() public {
        uint256 a = _open(alice, SIMD, 2_000e18, 4_000e18, 0.05e18);
        uint256 b = _open(bob, SIMD, 2_000e18, 4_000e18, 0.2e18);
        // A's loss is reported: the hub holds it as the house's bad.
        _bookBad(a, 1, alice);
        ledger.reportLoss(SIMD);
        assertGt(_houseBad(), 0, "a reported loss at the hub");
        // B accrues interest the house booked but never minted (B1), then its whole debt is booked as bad, unreported.
        _skip(200 days);
        _bookBad(b, 1, bob);
        (,,,, uint128 booked) = ledger.ilkState(SIMD);
        (,,,,, uint128 out,,,) = hub.rows(houseRow); // the hub's own figure, not the Ledger's view
        assertGt(booked, out, "booked bad debt above the outstanding: the interest part was never supply");
        _fund(eve, booked);
        uint256 e0 = usd.balanceOf(eve);
        vm.startPrank(eve);
        usd.approve(address(ledger), type(uint256).max);
        ledger.cover(SIMD, booked);
        vm.stopPrank();
        assertEq(e0 - usd.balanceOf(eve), out, "collected exactly the outstanding (used less the reported loss)");
        (,,,, uint128 left) = ledger.ilkState(SIMD);
        assertEq(left, 0, "the rest cancelled, not left booked");
    }

    /// PROPERTY (B7, standing bid as a self-call): only the Liquidator itself runs a standing bid. A stranger calling it could
    /// settle any position into a sleeve at a price of their choosing.
    function test_standingBidIsTheLiquidatorsOwnCallOnly() public {
        uint256 a = _open(alice, SIMD, 2_000e18, 4_000e18, 0.05e18);
        vm.prank(stranger);
        vm.expectRevert(LiquidatorCommon.NotSelf.selector);
        liquidator.standingBid(a, SIMD, 1, 1, address(edge), stranger);
    }
}
