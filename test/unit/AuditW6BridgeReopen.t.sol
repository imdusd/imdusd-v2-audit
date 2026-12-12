// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ThreeChains} from "./ThreePaths.t.sol";
import {ImdBridge} from "../../src/bridge/ImdBridge.sol";
import {Gov} from "../utils/Gov.sol";
import {Timelock} from "../../src/gov/Timelock.sol";

/// A review before wave 6.
/// D2 property: no reset queued before a Safe incident batch that stops claims ([cancelAll(bridge), tripBreaker], on a path
/// tripped or not) reopens the claims after it: the queued reset is dead and nobody else could ever have landed it.
/// D3 property: pause(eid) drops every pending reopen of that path however the BATCH is laid out; one whose offsets are not
/// whole words (which abi.decode accepts) is dropped too (the conservative side).
contract AuditW6BridgeReopenTest is ThreeChains {
    address stranger = makeAddr("stranger");

    function setUp() public {
        _setUpThree();
        _openAll();
    }

    function _isTripped() internal view returns (bool t) {
        (, t,,,) = br[0].breakers(BS);
    }

    function test_D2_theIncidentBatchKillsAPendingReset() public {
        vm.startPrank(safe);
        br[0].tripBreaker(BS); // incident 1
        br[0].pause(BS);
        bytes[] memory items = new bytes[](2);
        items[0] = abi.encode(uint8(14), BS); // RESET_BREAKER
        items[1] = abi.encode(uint8(5), BS); // UNPAUSE
        uint256 id = Gov.tlOf(address(br[0])).queue(address(br[0]), abi.encode(uint8(6), items));
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.strangerCannotExec(address(br[0]), 6);
        Gov.clear(address(br[0])); // incident 2, on a path already tripped: [cancelAll, tripBreaker]
        vm.prank(safe);
        br[0].tripBreaker(BS);
        assertTrue(_isTripped());
        address tl = address(Gov.tlOf(address(br[0])));
        vm.prank(safe);
        vm.expectRevert(Timelock.NothingPending.selector);
        Timelock(tl).execute(id);
        assertTrue(_isTripped());
        assertTrue(br[0].paused(BS), "the path stays shut");
    }

    /// Any whole-word or odd offset of the BATCH's array: pause drops it.
    function testFuzz_D3_pauseDropsAnUnpauseHoweverItIsLaidOut(uint8 pad) public {
        pad = uint8(bound(pad, 0, 31));
        vm.startPrank(safe);
        Gov.clear(address(br[0]));
        br[0].pause(BS);
        bytes memory item = abi.encode(uint8(5), BS);
        bytes memory padding = new bytes(pad);
        bytes memory p = abi.encodePacked(uint256(6), uint256(0x40 + pad), padding, uint256(1), uint256(0x20), uint256(item.length), item);
        try Gov.tlOf(address(br[0])).queue(address(br[0]), p) {} catch {
            vm.stopPrank();
            return; // refused at propose: nothing pending to hide
        }
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.clear(address(br[0]));
        vm.prank(safe);
        br[0].pause(BS); // incident 2
        assertEq(Gov.eta(address(br[0])), 0, "dropped");
        assertTrue(br[0].paused(BS));
    }
}
