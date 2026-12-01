// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {HouseRig} from "../utils/HouseRig.sol";

/// Found by an internal review. House Parameters: the same property as test/unit/AuditD1InstantLowers.t.sol
/// for every house instant lower (line, edge premium; the unread brake knob was removed in wave 6; depth k / posted depth / depth line are pinned in DepthRule
/// and AuditW1PostLowerDepth): never a revert on a value already at or below the target; it lands at the min.
contract AuditD1HouseInstantLowersTest is HouseRig {
    function setUp() public {
        _setUpHouse();
    }

    function testFuzz_houseLowersNeverRevert(uint128 a, uint128 b, uint64 p, uint64 q) public {
        vm.startPrank(governor);
        uint256 line0 = params.storedRisk(SIMD).line;
        params.lowerLine(SIMD, a);
        params.lowerLine(SIMD, b);
        uint256 m = a < b ? a : b;
        assertEq(params.storedRisk(SIMD).line, m < line0 ? m : line0);
        uint256 e0 = params.edgePremium();
        params.lowerEdgePremium(p);
        params.lowerEdgePremium(q);
        uint256 e = p < q ? p : q;
        assertEq(params.edgePremium(), e < e0 ? e : e0);
        vm.stopPrank();
    }
}
