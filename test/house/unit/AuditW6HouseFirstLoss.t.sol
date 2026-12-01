// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {HouseRig} from "../utils/HouseRig.sol";
import {IMinterHub} from "../../../src/hub/IMinterHub.sol";
import {Backstop} from "../../../src/house/backstop/Backstop.sol";

/// A review before wave 6.
/// D1 property: the sleeve pays in kind at most the type's bad debt still standing AFTER its imdUSD cover (re-read), never
/// for bad debt `Ledger.cover` already cleared (it cancels booked interest above the hub outstanding instead of collecting).
/// D2 property: no depositor withdraws collateral that owes a booked first loss: a withdrawal waits while edge bad debt is
/// booked and uncovered (anyone's reportLoss covers it first), so the in-kind part is always taken before anyone leaves.
contract AuditW6HouseFirstLossTest is HouseRig {
    function setUp() public {
        _setUpHouse();
    }

    function _seed(uint256 sleeve) internal returns (uint256 held) {
        _fund(carol, sleeve);
        vm.prank(carol);
        edge.deposit(sleeve, carol);
        _skip(3 days);
        edge.realize(carol);
        uint256 ia = _open(alice, SIMD, 2_000e18, 5_000e18, 0.05e18);
        simdFeed.set(4e18);
        vm.prank(dave);
        liquidator.liquidate(ia); // the sleeve now holds sIMD
        held = simd.balanceOf(address(edge));
        assertGt(held, 0);
    }

    /// Was test_C_inKindPaidForBadDebtAlreadyCleared. Fuzzed over the interest booked and the collateral's fall.
    function testFuzz_D1_inKindOnlyForBadDebtLeftAfterTheCover(uint256 days_, uint256 px) public {
        _seed(40_000e18);
        simdFeed.set(5e18);
        uint256 ib = _open(bob, SIMD, 3_000e18, 6_000e18, 1e18); // 100% a year
        _skip(bound(days_, 30, 300) * 1 days);
        simdFeed.set(bound(px, 0.05e18, 1.5e18));
        address tr = ledger.treasury();
        uint256 t0 = simd.balanceOf(tr);
        vm.prank(eve);
        (,, uint256 bad) = liquidator.liquidate(ib);
        if (bad == 0) return;
        uint256 inKind = simd.balanceOf(tr) - t0;
        if (ledger.totalBadDebt() == 0 && _houseBad() == 0) {
            assertEq(inKind, 0, "the sleeve's imdUSD cleared the whole bad debt: nothing in kind");
        }
    }

    function test_D1_theReviewersCase() public {
        _seed(40_000e18);
        simdFeed.set(5e18);
        uint256 ib = _open(bob, SIMD, 3_000e18, 6_000e18, 1e18);
        _skip(300 days);
        simdFeed.set(0.1e18);
        address tr = ledger.treasury();
        uint256 t0 = simd.balanceOf(tr);
        vm.prank(eve);
        (,, uint256 bad) = liquidator.liquidate(ib);
        assertGt(bad, 0);
        assertEq(ledger.totalBadDebt(), 0, "the sleeve's imdUSD cleared the whole bad debt");
        assertEq(simd.balanceOf(tr), t0, "and no collateral was paid in kind for it");
    }

    /// Was test_B_deferredCover_collateralLeavesBeforeTheLoss.
    function test_D2_aMaturedWithdrawalWaitsForTheBookedFirstLoss() public {
        uint256 held = _seed(6_000e18);
        uint256 ib = _open(bob, SIMD, 3_000e18, 6_000e18, 0.05e18);
        uint256 shares = edge.balanceOf(carol);
        vm.prank(carol);
        edge.requestWithdraw(shares);
        _skip(7 days);
        simdFeed.set(1.5e18);
        _fund(eve, 10_000e18);
        vm.mockCallRevert(address(hub), abi.encodeWithSelector(IMinterHub.reportLoss.selector), "down");
        vm.prank(eve);
        liquidator.liquidate(ib);
        vm.clearMockedCalls();
        assertGt(ledger.totalBadDebt(), 0, "booked, not reported");
        vm.prank(carol);
        vm.expectRevert(Backstop.FirstLossOwed.selector);
        edge.withdraw(carol);
        address tr = ledger.treasury();
        uint256 t0 = simd.balanceOf(tr);
        ledger.reportLoss(SIMD); // anyone
        assertGt(simd.balanceOf(tr) - t0, 0, "the first loss took the sleeve's collateral in kind");
        uint256 s0 = simd.balanceOf(carol);
        vm.prank(carol);
        edge.withdraw(carol);
        assertLt(simd.balanceOf(carol) - s0, held * 99 / 100, "the depositor left with what the loss left, not all of it");
    }
}
