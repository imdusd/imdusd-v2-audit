// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {HouseRig} from "../utils/HouseRig.sol";

/// Found by an internal review
/// PROPERTY: the edge sleeve bears a type's first loss in full, up to its whole value above the floor (imdUSD, then its
/// collateral at the oracle's low), not only up to the imdUSD it holds at that instant. What it cannot pay in imdUSD it pays
/// in kind to the house Treasury, so the sleeve's depositors never exit with collateral that should have paid the loss.
/// The loss itself still leaves the house's books in order (sleeve, Treasury, hub); the hub's booked share is then matched
/// by collateral the Treasury holds, which a timelocked Safe sale turns into imdUSD to cover at the hub.
contract AuditD1EdgeFirstLossTest is HouseRig {
    function setUp() public {
        _setUpHouse();
    }

    function test_edgePaysFirstLossInFull() public {
        _fund(carol, 6_000e18);
        vm.prank(carol);
        edge.deposit(6_000e18, carol);
        _skip(3 days);
        edge.realize(carol);
        uint256 ia = _open(alice, SIMD, 2_000e18, 5_000e18, 0.05e18);
        uint256 ib = _open(bob, SIMD, 3_000e18, 6_000e18, 0.05e18);
        simdFeed.set(4e18);
        vm.prank(dave);
        liquidator.liquidate(ia); // the standing bid: the sleeve's imdUSD becomes sIMD
        uint256 held = simd.balanceOf(address(edge));
        assertGt(held, 0);

        simdFeed.set(1.5e18);
        _fund(eve, 10_000e18);
        address tr = ledger.treasury();
        uint256 t0 = simd.balanceOf(tr);
        uint256 cash0 = usd.balanceOf(tr);
        vm.prank(eve);
        liquidator.liquidate(ib);
        uint256 toHub = _houseBad();
        uint256 treasuryCash = cash0 - usd.balanceOf(tr); // the Treasury's own imdUSD, after the sleeve (B7 order)
        uint256 inKind = simd.balanceOf(tr) - t0;
        assertGt(toHub, 0, "the loss past the sleeve's cash still leaves the books (Treasury, then the hub)");
        assertGe(inKind * 1.5e18 / 1e18, toHub, "matched by the sleeve's collateral, now the Treasury's, at the low");
        assertLe(inKind * 1.5e18 / 1e18, toHub + treasuryCash + 2e18, "and no more than the rest of the loss (rounded up)");
        assertEq(simd.balanceOf(address(edge)), held - inKind, "it left the sleeve");

        // carol leaves with only what is left after the first loss.
        uint256 shares = edge.balanceOf(carol);
        vm.prank(carol);
        edge.requestWithdraw(shares);
        _skip(7 days);
        uint256 s0 = simd.balanceOf(carol);
        vm.prank(carol);
        edge.withdraw(carol);
        assertLe(simd.balanceOf(carol) - s0, held - inKind, "the depositor cannot take the collateral that paid the loss");
    }

    /// A loss the sleeve's cash covers takes no collateral.
    function test_cashFirst() public {
        _fund(carol, 6_000e18);
        vm.prank(carol);
        edge.deposit(6_000e18, carol);
        _skip(3 days);
        edge.realize(carol);
        uint256 ib = _open(bob, SIMD, 3_000e18, 6_000e18, 0.05e18);
        simdFeed.set(1.9e18);
        _fund(eve, 10_000e18);
        address tr = ledger.treasury();
        uint256 t0 = simd.balanceOf(tr);
        vm.prank(eve);
        liquidator.liquidate(ib);
        assertEq(_houseBad(), 0, "the sleeve's cash paid it all");
        assertEq(simd.balanceOf(tr), t0, "nothing paid in kind");
    }
}
