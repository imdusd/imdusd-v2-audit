// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {W5Bridge} from "../utils/W5Bridge.sol";
import {Governed} from "../../src/Governed.sol";
import {Gov} from "../utils/Gov.sol";
import {Timelock} from "../../src/gov/Timelock.sol";

/// Found by an internal review
/// PROPERTY: every bridge instant act that closes something drops the pending proposal that would reopen the same thing,
/// so no stranger's `applyPending` of an older proposal undoes it: pause(eid) drops UNPAUSE(eid), alone or inside a BATCH;
/// voidPayload(h) drops UNVOID(h); cancelClaim(eid, ..) drops an UNCANCEL on that path. The rest of the list, and why each
/// needs no drop (the structure pass): nothing queued can land but by the Safe's own execute, and every incident batch starts with
/// timelock.cancelAll(bridge) (test/unit/BridgeRefuse.t.sol E). An instant act never reverts.
contract AuditD1BridgeInstantDropTest is W5Bridge {
    address stranger = makeAddr("stranger");

    function setUp() public {
        _setUpW5();
    }

    function _assertNothingPending() internal {
        assertEq(Gov.eta(address(rh)), 0, "dropped");
        vm.expectRevert(Timelock.NothingPending.selector);
        Gov.exec(address(rh));
    }

    function test_pauseDropsAPendingUnpause() public {
        vm.startPrank(safe);
        Gov.clear(address(rh));
        rh.pause(HOME);
        Gov.tlOf(address(rh)).queue(address(rh), abi.encode(uint8(5), HOME));
        vm.stopPrank();
        _warp(48 hours);
        Gov.clear(address(rh));
        vm.prank(safe);
        rh.pause(HOME); // incident 2
        _assertNothingPending();
        assertTrue(rh.paused(HOME), "the second pause holds");
    }

    function test_pauseDropsAnUnpauseInsideABatch() public {
        Gov.clear(address(rh));
        vm.prank(safe);
        rh.pause(HOME);
        bytes[] memory items = new bytes[](2);
        items[0] = abi.encode(uint8(7), HOME, uint16(1)); // SET_FEE first: the UNPAUSE is the batch's second item
        items[1] = abi.encode(uint8(5), HOME);
        _proposeRh(abi.encode(uint8(6), items));
        _warp(48 hours);
        Gov.clear(address(rh));
        vm.prank(safe);
        rh.pause(HOME);
        _assertNothingPending();
        assertTrue(rh.paused(HOME));
    }

    function test_unrelatedProposalsAreKept() public {
        _proposeRh(abi.encode(uint8(7), HOME, uint16(1))); // SET_FEE
        uint256 eta = Gov.eta(address(rh));
        vm.startPrank(safe);
        rh.pause(HOME);
        rh.voidPayload(keccak256("x"));
        rh.cancelClaim(HOME, bytes32(uint256(1)));
        vm.stopPrank();
        assertEq(Gov.eta(address(rh)), eta, "an instant act drops only what would undo it");
        // an UNPAUSE of ANOTHER path survives a pause of this one
        vm.prank(safe);
        Gov.cancel(address(rh));
        vm.prank(safe);
        rh.pause(31_337);
        _proposeRh(abi.encode(uint8(5), uint32(31_337)));
        vm.prank(safe);
        rh.pause(HOME);
        assertGt(Gov.eta(address(rh)), 0, "UNPAUSE(other) kept");
    }

    function test_voidDropsAPendingUnvoid() public {
        bytes32 h = keccak256("payload");
        vm.startPrank(safe);
        rh.voidPayload(h);
        Gov.tlOf(address(rh)).queue(address(rh), abi.encode(uint8(11), h));
        vm.stopPrank();
        _warp(48 hours);
        vm.prank(safe);
        rh.voidPayload(keccak256("another payload")); // an instant act touches nothing queued (the structure pass)
        assertGt(Gov.eta(address(rh)), 0, "another hash: kept");
        Gov.clear(address(rh));
        vm.prank(safe);
        rh.voidPayload(h);
        _assertNothingPending();
        assertTrue(rh.voided(h), "the second void holds");
    }

    function test_cancelClaimDropsAPendingUncancel() public {
        (uint256 i, bool ok) = _forgeRun(C + 1_000e18); // over the instant cap: a claim
        assertTrue(ok);
        bytes32 key = _claimKey(homeEp, i);
        Gov.clear(address(rh));
        vm.prank(safe);
        rh.cancelClaim(HOME, key);
        _proposeRh(abi.encode(uint8(13), HOME, key)); // UNCANCEL: it looked honest
        _warp(48 hours);
        Gov.clear(address(rh));
        vm.prank(safe);
        rh.cancelClaim(HOME, key); // new evidence: a no-op on the claim, but it drops the UNCANCEL
        _assertNothingPending();
        _warp(D);
        assertFalse(_tryClaim(i), "the claim stays cancelled");
    }

    function test_instantActsNeverRevertWithNothingPending() public {
        vm.startPrank(safe);
        rh.pause(HOME);
        rh.voidPayload(bytes32(0));
        rh.cancelClaim(HOME, bytes32(0));
        vm.stopPrank();
    }
}
