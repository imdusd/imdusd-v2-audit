// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {W4Bridge} from "../utils/W4Bridge.sol";

/// @notice Wave 4 LOW (audit 34e546c2): ENDPOINT_BURN / ENDPOINT_SKIP of a verified payload at the head nonce of a paused
/// path are accepted at proposal but revert on EndpointV2 (LZ_InvalidNonce) after 48h, holding the one pending slot.
/// PROPERTY (goal audit BIA-F1 replaced the wave-4 form "refused at proposal", which let a stranger's lzReceive or the DVNs'
/// re-verify revert the Safe's [pause, propose(ENDPOINT_*)]): an endpoint act EndpointV2 refuses at application is a no-op
/// that frees the slot (never a revert, never a stuck proposal); NILIFY / BURN still void the named hash here; and a nilified
/// payload below lazyInboundNonce can be burned without a second pause round.
contract AuditW4BridgeBurnSkipHeadTest is W4Bridge {
    function setUp() public {
        _setUpW4();
        _openBoth(10_000e18);
    }

    function test_infeasibleBurnAppliesAsANoOp() public {
        uint256 f = _forge(20_000e18); // over the limit: waits verified at the head
        (uint64 n, bytes32 sender) = _origin(f);
        vm.prank(safe);
        rh.pause(HOME);
        bytes32 h = homeEp.payloadHashOf(f);
        _govern(rh, abi.encode(uint8(10), HOME, sender, n, h)); // accepted, applies: the endpoint refuses the head burn
        assertEq(rh.pendingEta(), 0, "slot free");
        assertEq(rhEp.inboundPayloadHash(address(rh), HOME, sender, n), h, "endpoint unchanged");
        assertTrue(rh.voided(h), "the named hash is voided here all the same");
    }

    function test_infeasibleSkipAppliesAsANoOp() public {
        uint256 f = _forge(20_000e18);
        (uint64 n, bytes32 sender) = _origin(f);
        vm.prank(safe);
        rh.pause(HOME);
        bytes32 h = homeEp.payloadHashOf(f);
        _govern(rh, abi.encode(uint8(8), HOME, sender, n)); // verified: not skippable, a no-op at apply
        assertEq(rh.pendingEta(), 0, "slot free");
        assertEq(rhEp.inboundPayloadHash(address(rh), HOME, sender, n), h, "endpoint unchanged");
    }

    /// A stranger's apply with too little gas for the endpoint to decide reverts (the act is never dropped by starving it).
    /// Goal audit 2 M08-F1: no fixed floor; at EVERY gas limit the apply either lands the act or reverts and keeps it.
    function test_starvedEndpointActReverts() public {
        uint256 f = _forge(20_000e18);
        (uint64 n, bytes32 sender) = _origin(f);
        vm.prank(safe);
        rh.pause(HOME);
        bytes memory nil = abi.encode(uint8(9), HOME, sender, n, homeEp.payloadHashOf(f));
        vm.prank(safe);
        rh.propose(nil);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        bytes32 h = homeEp.payloadHashOf(f);
        uint256 starved;
        for (uint256 g = 30_000; g <= 300_000; g += 1_000) {
            uint256 s = vm.snapshotState();
            (bool ok,) = address(rh).call{gas: g}(abi.encodeWithSignature("applyPending()"));
            bytes32 at = rhEp.inboundPayloadHash(address(rh), HOME, sender, n);
            if (ok) assertEq(at, rhEp.NIL_PAYLOAD_HASH(), "an apply that landed nilified (never a starved no-op)");
            else {
                assertGt(rh.pendingEta(), 0, "a reverted apply keeps the proposal");
                assertEq(at, h);
            }
            if (!ok && starved == 0) starved = g;
            vm.revertToState(s);
        }
        assertGt(starved, 0, "some gas limits starve the call (and revert)");
        rh.applyPending();
        assertEq(rhEp.inboundPayloadHash(address(rh), HOME, sender, n), rhEp.NIL_PAYLOAD_HASH(), "nilified with gas");
    }

    /// The feasible durable void: a nilified nonce that a later nonce passed is burned with the path open.
    function test_burnNilBelowLazyOnAnOpenPath() public {
        uint256 f1 = _forge(20_000e18);
        (uint64 n1, bytes32 sender) = _origin(f1);
        bytes32 h1 = homeEp.payloadHashOf(f1);
        // the timelocked endpoint nilify (paused path), then reopen (no instant nilify since 2026-11-15)
        vm.prank(safe);
        rh.pause(HOME);
        _govern(rh, abi.encode(uint8(9), HOME, sender, n1, h1));
        _govern(rh, abi.encode(uint8(5), HOME));
        uint256 f2 = _forge(100e18);
        assertTrue(homeEp.deliver(f2)); // a forgery under the limit: passes n1 (NIL is a hash), lazy = n1 + 1
        bytes32 nil = rhEp.NIL_PAYLOAD_HASH();
        _govern(rh, abi.encode(uint8(10), HOME, sender, n1, nil));
        assertEq(rhEp.inboundPayloadHash(address(rh), HOME, sender, n1), bytes32(0));
        assertFalse(homeEp.reverify(f1), "burned nonce re-verifiable");
    }

    /// A review of the goal-audit fixes: a malformed ENDPOINT_SKIP payload (no sender / nonce) is refused at propose, as NILIFY /
    /// BURN are, instead of passing and reverting the whole BATCH at apply 48 h later.
    function test_malformedSkipRefusedAtPropose() public {
        vm.startPrank(safe);
        rh.pause(HOME);
        vm.expectRevert();
        rh.propose(abi.encode(uint8(8), HOME));
        rh.propose(abi.encode(uint8(8), HOME, bytes32(uint256(1)), uint64(1))); // well formed: accepted
        vm.stopPrank();
        assertGt(rh.pendingEta(), 0);
    }
}
