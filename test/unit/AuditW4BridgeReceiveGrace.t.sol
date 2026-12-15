// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {W4Bridge} from "../utils/W4Bridge.sol";
import {ImdBridge} from "../../src/bridge/ImdBridge.sol";
import {MockMessageLib} from "../utils/MockLzEndpoint.sol";
import {Gov} from "../utils/Gov.sol";

/// @notice Wave 4 LOW (audit 34e546c2): SET_RECEIVE_LIBRARY forwards an unbounded grace; during it the old, now unpinned
/// library still verifies but SET_CONFIG refuses it.
/// PROPERTY (C7): every library that can verify for a path is pinned or inside a bounded grace, holds this OApp's checked
/// config, and stays configurable; a path is not reopened while an old library can still verify.
contract AuditW4BridgeReceiveGraceTest is W4Bridge {
    address next;

    function setUp() public {
        _setUpW4();
        _openBoth(10_000e18);
        next = address(new MockMessageLib());
    }

    function test_unboundedGraceRefused() public {
        vm.prank(safe);
        vm.expectRevert();
        Gov.tlOf(address(rh)).queue(address(rh), _b(_pinRecv(HOME, next, 1 << 200), _recvCfg(next, HOME, 0x1000)));
    }

    function test_libraryInGraceStaysConfigurable() public {
        _govern(rh, _b(_pinRecv(HOME, next, 1_000), _recvCfg(next, HOME, 0x1000)));
        _govern(rh, _recvCfg(rhRecvLib, HOME, 0x5000)); // the old library, still verifying for 1,000 blocks
    }

    /// The structure pass (the msg.sig branch is gone): GraceRunning is a plain check at QUEUE and at EXECUTE. The grace starts
    /// only when the Safe executes its own receive-library move, so no stranger can start one in front of the Safe's batch
    /// that queues the UNPAUSE. An UNPAUSE queued before the move still never lands inside the grace.
    function test_unpauseRefusedWhileTheOldLibraryVerifies() public {
        vm.startPrank(safe);
        rh.pause(HOME);
        uint256 early = Gov.tlOf(address(rh)).queue(address(rh), abi.encode(uint8(5), HOME)); // no grace yet: queued
        vm.stopPrank();
        vm.prank(safe);
        uint256 move = Gov.tlOf(address(rh)).queue(address(rh), _b(_pinRecv(HOME, next, 1_000), _recvCfg(next, HOME, 0x1000)));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.execId(address(rh), move); // the Safe's own execute: the grace starts
        uint256 until = block.number + 1_000;
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.GraceRunning.selector, HOME, until));
        Gov.tlOf(address(rh)).queue(address(rh), abi.encode(uint8(5), HOME)); // refused at queue
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.GraceRunning.selector, HOME, until));
        Gov.execId(address(rh), early); // and the one queued before the move, at execute
        assertTrue(rh.paused(HOME));
        vm.roll(block.number + 1_001);
        // wave 8b L16: an UNPAUSE queued before the grace stays refused after it ends (it used to land in the first block
        // after the old library's last, given REOPEN_GAP: that was the defect); the Safe re-queues once the grace is over
        uint256 moved = vm.getBlockTimestamp();
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.GraceRunning.selector, HOME, until));
        Gov.execId(address(rh), early);
        assertTrue(rh.paused(HOME));
        vm.prank(safe);
        uint256 late = Gov.tlOf(address(rh)).queue(address(rh), abi.encode(uint8(5), HOME));
        vm.warp(moved + 48 hours);
        Gov.execId(address(rh), late);
        assertFalse(rh.paused(HOME));
    }
}
