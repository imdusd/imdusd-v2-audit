// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {W4Bridge} from "../utils/W4Bridge.sol";
import {ImdBridge} from "../../src/bridge/ImdBridge.sol";
import {MockMessageLib} from "../utils/MockLzEndpoint.sol";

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
        rh.propose(_b(_pinRecv(HOME, next, 1 << 200), _recvCfg(next, HOME, 0x1000)));
    }

    function test_libraryInGraceStaysConfigurable() public {
        _govern(rh, _b(_pinRecv(HOME, next, 1_000), _recvCfg(next, HOME, 0x1000)));
        _govern(rh, _recvCfg(rhRecvLib, HOME, 0x5000)); // the old library, still verifying for 1,000 blocks
    }

    /// Goal audit BIA (the class): GraceRunning is checked at APPLICATION only, so a stranger's apply of a matured receive-library
    /// move in front cannot revert the Safe's batch proposing the UNPAUSE; the UNPAUSE still never applies inside the grace.
    function test_unpauseRefusedWhileTheOldLibraryVerifies() public {
        vm.prank(safe);
        rh.pause(HOME);
        _govern(rh, _b(_pinRecv(HOME, next, 1_000), _recvCfg(next, HOME, 0x1000)));
        vm.prank(safe);
        rh.propose(abi.encode(uint8(5), HOME)); // accepted at proposal
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.GraceRunning.selector, HOME, block.number + 1_000));
        rh.applyPending();
        vm.roll(block.number + 1_001);
        rh.applyPending();
        assertFalse(rh.paused(HOME));
    }
}
