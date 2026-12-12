// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LedgerCommon} from "../../../src/common/LedgerCommon.sol";
import {HouseRig} from "../utils/HouseRig.sol";
import {LedgerBase} from "../../../src/house/LedgerBase.sol";
import {MinterHub} from "../../../src/hub/MinterHub.sol";
import {Gov} from "../../utils/Gov.sol";

/// A review before wave 6.
/// Property: a house loss the pooled hub reserve pays stays counted against the house row as `covered`: inside used (no
/// cap room comes back), in `lossOf` (the house brake stays on), out of `hub.unbacked()` (the reserve really burned
/// imdUSD for it). It falls only when imdUSD comes back into the reserve for the row (`repayReserve`, anyone: the Safe
/// after selling the in-kind collateral) or by the Safe's RELEASE_COVERED (48 h). Was: proof-r1-3 test_A (the house lent
/// again in the same block, the reserve gone, the collateral unsold).
contract AuditW6HouseCoveredTest is HouseRig {
    uint8 constant RELEASE_COVERED = 0x60;

    function setUp() public {
        _setUpHouse();
    }

    function _seedSleeveWithCollateral() internal returns (uint256 ib) {
        _fund(carol, 6_000e18);
        vm.prank(carol);
        edge.deposit(6_000e18, carol);
        _skip(3 days);
        edge.realize(carol);
        uint256 ia = _open(alice, SIMD, 2_000e18, 5_000e18, 0.05e18);
        ib = _open(bob, SIMD, 3_000e18, 6_000e18, 0.05e18);
        simdFeed.set(4e18);
        vm.prank(dave);
        liquidator.liquidate(ia); // standing bid: the sleeve's imdUSD becomes sIMD
        assertGt(simd.balanceOf(address(edge)), 0);
    }

    function _covered() internal view returns (uint256 c) {
        (,,,,,,,, c) = hub.rows(houseRow);
    }

    /// The loss with a standing reserve: paid by the reserve, still counted against the house until repaid.
    function _lossWithReserve() internal returns (uint256 burned, uint256 used0) {
        uint256 ib = _seedSleeveWithCollateral();
        _fund(stranger, 20_000e18);
        vm.prank(stranger);
        usd.transfer(address(hub), 20_000e18); // a reserve other spokes paid in
        uint256 r0 = usd.balanceOf(address(hub));
        used0 = _houseUsed();
        simdFeed.set(1.5e18);
        _fund(eve, 10_000e18);
        vm.prank(eve);
        liquidator.liquidate(ib);
        burned = r0 - usd.balanceOf(address(hub));
    }

    function test_reservePaidLossKeepsTheHouseBrakedAndItsRoomUsed() public {
        (uint256 burned, uint256 used0) = _lossWithReserve();
        assertGt(burned, 0, "the pooled reserve still pays the first loss past the sleeve and the Treasury");
        assertEq(_covered(), burned, "what it paid stays counted against the house row");
        (,,,,, uint128 out,,,) = hub.rows(houseRow);
        assertEq(_houseUsed(), uint256(out) + burned, "no cap room comes back for the part the reserve paid");
        assertLt(_houseUsed(), used0, "(only the debt the sleeve and the Treasury burned left the row)");
        assertEq(hub.unbacked(), 0, "not unbacked supply: the reserve burned imdUSD for it");
        assertEq(_houseBad(), burned, "lossOf reads what the house still owes");
        simdFeed.set(5e18);
        vm.expectPartialRevert(LedgerCommon.Braked.selector);
        this.openAs(dave, 2_000e18, 1_000e18); // the house brake stays on: no lending until it is paid back or released
    }

    /// the operator runbook (not public): the Safe pays the in-kind collateral out of the house Treasury (48 h), sells it, and repays the reserve for
    /// the house row (anyone may). Then the house lends again.
    function test_repayingTheReserveReleasesTheHouse() public {
        (uint256 burned,) = _lossWithReserve();
        _fund(governor, burned); // stands for the sale's proceeds
        vm.startPrank(governor);
        usd.approve(address(hub), burned);
        uint256 r0 = hub.reserve();
        assertEq(hub.repayReserve(houseRow, burned + 1e18), burned, "never more than covered");
        vm.stopPrank();
        assertEq(hub.reserve(), r0 + burned, "the reserve is whole again");
        assertEq(_covered(), 0);
        assertEq(_houseBad(), 0);
        simdFeed.set(5e18);
        _open(dave, SIMD, 2_000e18, 1_000e18, 0.05e18);
    }

    /// Or the Safe releases it (48 h, public); a stranger's repayment in the 48 h only shortens the release (clamped).
    function test_releaseCoveredIs48hAndClamped() public {
        (uint256 burned,) = _lossWithReserve();
        bytes memory p = abi.encode(uint8(RELEASE_COVERED | uint8(houseRow)), uint128(burned));
        vm.prank(governor);
        Gov.tlOf(address(hub)).queue(address(hub), p);
        _fund(stranger, burned / 2);
        vm.startPrank(stranger);
        usd.approve(address(hub), burned / 2);
        hub.repayReserve(houseRow, burned / 2);
        vm.stopPrank();
        vm.expectPartialRevert(bytes4(keccak256("TooEarly(uint256)"))); // RELEASE_COVERED waits 48 h
        Gov.exec(address(hub), uint8(RELEASE_COVERED | uint8(houseRow)));
        _skip(48 hours);
        uint256 used = _houseUsed();
        Gov.exec(address(hub), uint8(RELEASE_COVERED | uint8(houseRow)));
        assertEq(_covered(), 0);
        assertEq(_houseUsed(), used - (burned - burned / 2), "only what was still covered is released");
        simdFeed.set(5e18);
        _open(dave, SIMD, 2_000e18, 1_000e18, 0.05e18);
    }

    /// Release is refused with nothing covered (propose and apply alike).
    function test_releaseNeedsCoveredLoss() public {
        vm.prank(governor);
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(RELEASE_COVERED | uint8(houseRow)), uint128(1e18)));
    }

    function openAs(address u, uint256 coll, uint256 debt) external {
        _open(u, SIMD, coll, debt, 0.05e18);
    }
}
