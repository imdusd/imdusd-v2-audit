// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {HouseRig} from "../utils/HouseRig.sol";

/// @notice Goal audit 2 LRH-4 (C8). PROPERTY: a mark's debt stops counting against the edge capacity once its type has been
/// unpriced past EDGE_MARK_MAX_UNPRICED, whatever makes it unpriced: a feed that reads stale, or one whose read reverts
/// outright. `releaseEdgeMark` read the quote with no try (the type's own revert bubbled up), unlike `tick`; it now records the
/// clock through `tick`. The reverting-feed test FAILS before the fix; the stale one is the control.
contract Goal2FixEdgeMarkTest is HouseRig {
    function _marked() internal returns (uint256 id) {
        _setUpHouse();
        id = _open(alice, SIMD, 10_000e18, 28_000e18, 0.05e18);
        simdFeed.set(4e18); // 40,000 < 28,000 x 1.7
        vm.prank(bob);
        liquidator.bark(id);
        assertEq(liquidator.edgeInAuction(), ledger.debtOf(id), "the mark's debt counts against the edge capacity");
    }

    function test_LRH4_control_staleFeedReleases() public {
        uint256 id = _marked();
        simdFeed.setStale(true);
        liquidator.tick(SIMD);
        vm.warp(vm.getBlockTimestamp() + 7 days + 1);
        vm.prank(stranger);
        liquidator.releaseEdgeMark(id);
        assertEq(liquidator.edgeInAuction(), 0, "released");
    }

    function test_LRH4_revertingFeedReleases() public {
        uint256 id = _marked();
        vm.mockCallRevert(address(simdFeed), abi.encodeWithSignature("latestValue()"), "dead");
        liquidator.tick(SIMD);
        vm.warp(vm.getBlockTimestamp() + 7 days + 1);
        vm.prank(stranger);
        liquidator.releaseEdgeMark(id);
        assertEq(liquidator.edgeInAuction(), 0, "an edge mark on a type unpriced past EDGE_MARK_MAX_UNPRICED is released");
    }

    /// Still refused while the type has not been unpriced long enough, either way.
    function test_LRH4_revertingFeedTooSoonRefused() public {
        uint256 id = _marked();
        vm.mockCallRevert(address(simdFeed), abi.encodeWithSignature("latestValue()"), "dead");
        liquidator.tick(SIMD);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        vm.prank(stranger);
        vm.expectRevert(bytes4(keccak256("EdgeMarkLive()")));
        liquidator.releaseEdgeMark(id);
    }
}
