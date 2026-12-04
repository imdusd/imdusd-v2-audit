// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
// Verifier: the item's house half (InstantActs2), on the repo's house CapAndSlotsTest rig.
import {CapAndSlotsTest} from "test/house/unit/CapAndSlots.t.sol";
contract ScratchHouseSpike is CapAndSlotsTest {
    function testFuzz_P1_houseLowerCapLandsInAnyState(uint256 mult) public {
        mult = bound(mult, 1, 1_000_000);
        ethMedian.set(2000e18 * mult);
        ethSpot.set(2000e18 * mult);
        vm.prank(governor);
        params.lowerCap(ETH, 2000e18);
        assertLe(params.cap(ETH), 2000e18);
    }
}
