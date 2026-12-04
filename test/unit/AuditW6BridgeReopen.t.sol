// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ThreeChains} from "./ThreePaths.t.sol";
import {ImdBridge} from "../../src/bridge/ImdBridge.sol";

/// A review before wave 6.
/// D2 property: no reset proposed before a Safe instant act that stops claims (tripBreaker, on a path tripped or not) can
/// reopen the claims after it: tripBreaker always bumps the trip number, so a pending RESET_BREAKER (alone or with UNPAUSE in
/// a BATCH) names a stale trip and is refused at apply.
/// D3 property: pause(eid) drops every pending reopen of that path however the BATCH is laid out; one whose offsets are not
/// whole words (which abi.decode accepts) is dropped too (the conservative side).
contract AuditW6BridgeReopenTest is ThreeChains {
    address stranger = makeAddr("stranger");

    function setUp() public {
        _setUpThree();
        _openAll();
    }

    function _trips() internal view returns (bool t, uint32 trips) {
        (, trips, t,,,,) = br[0].breakers(BS);
    }

    function test_D2_aSecondTripBreakerOutdatesAPendingReset() public {
        vm.startPrank(safe);
        br[0].tripBreaker(BS); // incident 1
        (, uint32 trips) = _trips();
        br[0].pause(BS);
        bytes[] memory items = new bytes[](2);
        items[0] = abi.encode(uint8(14), BS, uint256(trips)); // RESET_BREAKER
        items[1] = abi.encode(uint8(5), BS); // UNPAUSE
        br[0].propose(abi.encode(uint8(6), items));
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 47 hours);
        vm.prank(safe);
        br[0].tripBreaker(BS); // incident 2, on a path already tripped
        (bool t, uint32 trips2) = _trips();
        assertTrue(t);
        assertEq(trips2, trips + 1, "a new trip");
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        vm.prank(stranger);
        vm.expectRevert(bytes4(keccak256("BadPayload()")));
        br[0].applyPending();
        assertTrue(br[0].paused(BS), "the path stays shut");
    }

    /// Any whole-word or odd offset of the BATCH's array: pause drops it.
    function testFuzz_D3_pauseDropsAnUnpauseHoweverItIsLaidOut(uint8 pad) public {
        pad = uint8(bound(pad, 0, 31));
        vm.startPrank(safe);
        br[0].pause(BS);
        bytes memory item = abi.encode(uint8(5), BS);
        bytes memory padding = new bytes(pad);
        bytes memory p = abi.encodePacked(uint256(6), uint256(0x40 + pad), padding, uint256(1), uint256(0x20), uint256(item.length), item);
        try br[0].propose(p) {} catch {
            vm.stopPrank();
            return; // refused at propose: nothing pending to hide
        }
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vm.prank(safe);
        br[0].pause(BS); // incident 2
        assertEq(br[0].pendingEta(), 0, "dropped");
        assertTrue(br[0].paused(BS));
    }
}
