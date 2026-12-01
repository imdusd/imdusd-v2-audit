// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {HouseRig} from "../utils/HouseRig.sol";
import {IMinterHub} from "../../../src/hub/IMinterHub.sol";

/// a review before wave 6. PROPERTY (P5): the edge sleeve pays a type's first loss in kind ONCE: collateral
/// worth at most the bad debt standing after its imdUSD cover, and only inside Ledger.reportLoss, which clears that bad debt
/// in the same transaction. Before the fix Backstop.coverBadDebt (permissionless, also via Treasury.coverBadDebt) paid the
/// in-kind leg on every call while a loss was booked but unreported (Liquidator `try ledger.reportLoss {} catch {}`), so a
/// stranger could move depositors' collateral to the Treasury k times over for one loss.
contract ConfirmR2InKindRepeatTest is HouseRig {
    function setUp() public {
        _setUpHouse();
    }

    function test_inKindOnlyOnceAndOnlyInsideTheReport() public {
        // The sleeve holds sIMD from a first liquidation (as AuditW6HouseFirstLoss._seed).
        _fund(carol, 6_000e18);
        vm.prank(carol);
        edge.deposit(6_000e18, carol);
        _skip(3 days);
        edge.realize(carol);
        uint256 ia = _open(alice, SIMD, 2_000e18, 5_000e18, 0.05e18);
        simdFeed.set(4e18);
        vm.prank(dave);
        liquidator.liquidate(ia);
        assertGt(simd.balanceOf(address(edge)), 0);

        // A second loss whose report does not land (the hub call fails here; a starved try does the same).
        uint256 ib = _open(bob, SIMD, 3_000e18, 6_000e18, 0.05e18);
        _skip(7 days);
        simdFeed.set(1.5e18);
        _fund(eve, 10_000e18);
        address tr = ledger.treasury();
        uint256 t0 = simd.balanceOf(tr);
        vm.mockCallRevert(address(hub), abi.encodeWithSelector(IMinterHub.reportLoss.selector), "down");
        vm.prank(eve);
        liquidator.liquidate(ib);
        assertEq(simd.balanceOf(tr), t0, "the swallowed report took its in-kind leg back with it");
        assertGt(ledger.totalBadDebt(), 0, "booked, not reported");

        // Strangers, any number of times, directly or through the Treasury: no collateral moves.
        for (uint256 k; k < 3; ++k) {
            vm.prank(eve);
            edge.coverBadDebt(SIMD);
            vm.prank(eve);
            (bool ok,) = tr.call(abi.encodeWithSignature("coverBadDebt(bytes32)", SIMD));
            ok;
        }
        assertEq(simd.balanceOf(tr), t0, "no in-kind payment outside the report");

        // The report, once the hub answers: in kind once, and the bad debt leaves these books.
        vm.clearMockedCalls();
        vm.prank(eve);
        ledger.reportLoss(SIMD);
        uint256 paid = simd.balanceOf(tr) - t0;
        assertGt(paid, 0, "the report pays the first loss in kind");
        assertEq(ledger.totalBadDebt(), 0, "and clears the bad debt it paid for");

        vm.prank(eve);
        ledger.reportLoss(SIMD);
        vm.prank(eve);
        edge.coverBadDebt(SIMD);
        assertEq(simd.balanceOf(tr) - t0, paid, "never again for the same loss");
    }
}
