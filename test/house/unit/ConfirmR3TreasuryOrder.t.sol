// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {HouseRig} from "../utils/HouseRig.sol";
import {IMinterHub} from "../../../src/hub/IMinterHub.sol";

/// a review before wave 6. PROPERTY (P5): an sIMD loss takes the sleeve's vested imdUSD, then sleeve
/// collateral in kind, THEN the Treasury's imdUSD; nobody can make the Treasury pay ahead of the sleeve. The r2 fix (in kind
/// only inside Ledger.reportLoss) let anyone call the permissionless Treasury.coverBadDebt while a loss was booked but
/// unreported, so the Treasury paid what the sleeve's collateral owed. Fixed: for an edge type the Treasury pays only inside
/// the report too. Regression: the stranger-first run ends exactly as the report-lands run.
contract ConfirmR3TreasuryAheadTest is HouseRig {
    function setUp() public {
        _setUpHouse();
    }

    function _scenario(bool strangerFirst) internal returns (uint256 inKind, uint256 treasuryUsdSpent, uint256 sleeveSimd) {
        _fund(carol, 6_000e18);
        vm.prank(carol);
        edge.deposit(6_000e18, carol);
        _skip(3 days);
        edge.realize(carol);
        uint256 ia = _open(alice, SIMD, 2_000e18, 5_000e18, 0.05e18);
        simdFeed.set(4e18);
        vm.prank(dave);
        liquidator.liquidate(ia);
        assertGt(simd.balanceOf(address(edge)), 0, "sleeve holds sIMD");

        address tr = ledger.treasury();
        _fund(tr, 200e18); // the house Treasury holds some imdUSD (less than the first loss: else the report never reaches the hub)
        uint256 ib = _open(bob, SIMD, 3_000e18, 6_000e18, 0.05e18);
        _skip(7 days);
        simdFeed.set(1.5e18);
        _fund(eve, 10_000e18);
        uint256 t0 = simd.balanceOf(tr);
        uint256 u0 = usd.balanceOf(tr);
        if (strangerFirst) {
            vm.mockCallRevert(address(hub), abi.encodeWithSelector(IMinterHub.reportLoss.selector), "down");
            vm.prank(eve);
            liquidator.liquidate(ib);
            vm.clearMockedCalls();
            assertGt(ledger.totalBadDebt(), 0, "booked, not reported");
            uint256 u1 = usd.balanceOf(tr);
            vm.prank(carol); // a sleeve depositor
            (bool ok,) = tr.call(abi.encodeWithSignature("coverBadDebt(bytes32)", SIMD));
            assertTrue(ok);
            assertEq(simd.balanceOf(tr), t0, "no in kind outside the report (the r2 fix)");
            assertEq(usd.balanceOf(tr), u1, "nor does the Treasury's imdUSD pay ahead of the sleeve (a review before wave 6)");
            vm.prank(eve);
            ledger.reportLoss(SIMD); // the report, later: nothing left to pay in kind
        } else {
            vm.prank(eve);
            liquidator.liquidate(ib); // the report lands in the liquidation
        }
        inKind = simd.balanceOf(tr) - t0;
        treasuryUsdSpent = u0 - usd.balanceOf(tr);
        sleeveSimd = simd.balanceOf(address(edge));
    }

    function test_reportLands_sleevePaysInKind() public {
        (uint256 inKind, uint256 spent, uint256 sleeve) = _scenario(false);
        emit log_named_uint("report lands: in kind to Treasury (sIMD)", inKind);
        emit log_named_uint("report lands: Treasury imdUSD spent", spent);
        emit log_named_uint("report lands: sleeve sIMD left", sleeve);
        assertGt(inKind, 0);
    }

    function test_strangerCannotMakeTheTreasuryPayAheadOfTheSleeve() public {
        uint256 snap = vm.snapshotState();
        (uint256 ctlKind, uint256 ctlSpent,) = _scenario(false);
        vm.revertToState(snap);
        (uint256 inKind, uint256 spent, uint256 sleeve) = _scenario(true);
        emit log_named_uint("report lands: in kind (sIMD)", ctlKind);
        emit log_named_uint("report lands: Treasury imdUSD spent", ctlSpent);
        emit log_named_uint("stranger first: in kind to Treasury (sIMD)", inKind);
        emit log_named_uint("stranger first: Treasury imdUSD spent", spent);
        emit log_named_uint("stranger first: sleeve sIMD left", sleeve);
        assertEq(spent, ctlSpent, "the Treasury's imdUSD pays the same either way");
        assertEq(inKind, ctlKind, "the sleeve pays the same in kind whoever moves first");
        assertEq(sleeve + inKind, sleeve + ctlKind);
    }
}
