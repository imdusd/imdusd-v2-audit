// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {console2} from "forge-std/Test.sol";
import {W5Bridge} from "../utils/W5Bridge.sol";
import {ImdBridge} from "../../src/bridge/ImdBridge.sol";

contract Goal2Batcher {
    function exec(address t, bytes[] calldata calls) external {
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory r) = t.call(calls[i]);
            if (!ok) assembly { revert(add(r, 32), mload(r)) }
        }
    }
}

/// @notice Goal audit 2 fixes, bridge.
///
/// M08-F1 PROPERTY (P3 of bridge-acts): at EVERY gas limit, the apply of a matured ENDPOINT_* act (SKIP, NILIFY, BURN, alone
/// or in a BATCH, accepted or refused by the endpoint) either leaves exactly the state an apply with ample gas leaves, or
/// reverts and keeps the proposal; it never lands as a no-op the endpoint did not decide. Sibling routes of the class
/// (an outbound call whose failure is swallowed at apply): ImdBridge ENDPOINT_SKIP / NILIFY / BURN (one call site, :1200),
/// each alone and inside BATCH; the other bridge endpoint calls at apply (setConfig, setSendLibrary, setReceiveLibrary)
/// bubble their revert (no swallowed failure). Fails on 619ffff at a SKIP over a backlog (the walk outgrows the fixed floor).
///
/// M08-F2 PROPERTY (P1): no stranger can make the Safe's incident batch [hold, pause, propose(RELEASE(n, x))] revert, for any
/// x (a payload or DROP) and either order of a stranger's execute; at apply the nonce runs only x (a DROP on a nonce still
/// never held refuses nothing). Sibling routes (propose checks a stranger can change in front of the Safe): RELEASE(x != 0),
/// RELEASE(0) (wave-6 J1), UNCANCEL / UNPAUSE / RESET_BREAKER / UNVOID / ENDPOINT_* (goal-1 BIA, unchanged), hold() (no-op).
contract Goal2BridgeTest is W5Bridge {
    function setUp() public {
        _setUpW5();
    }

    // ================================================================ M08-F2

    /// The delivered proof (bridge-acts-econ BAE-F2): the stranger executes the stored packet first.
    function test_M08F2_releaseBatchLandsAfterAStrangersExecute() public {
        vm.etch(safe, address(new Goal2Batcher()).code);
        uint256 f = _forge(3_000e18);
        (uint64 n, bytes32 snd) = _origin(f);
        bytes32 honest = keccak256("honest payload the Safe wants to run at n");
        assertTrue(homeEp.deliver(f));
        bytes[] memory c = new bytes[](3);
        c[0] = abi.encodeCall(rh.hold, (HOME, n));
        c[1] = abi.encodeCall(rh.pause, (HOME));
        c[2] = abi.encodeWithSignature("propose(bytes)", abi.encode(uint8(12), HOME, snd, n, honest));
        (bool ok,) = safe.call(abi.encodeCall(Goal2Batcher.exec, (address(rh), c)));
        assertTrue(ok, "P1: a stranger's execute reverted the Safe's [hold, pause, propose(RELEASE h)]");
        assertTrue(rh.paused(HOME));
        uint256 before = rhTok.balanceOf(attacker);
        homeEp.deliver(_forge(3_000e18));
        assertEq(rhTok.balanceOf(attacker), before, "nothing mints on the paused path");
    }

    /// The property over the stranger's order and every RELEASE form: the batch lands; at apply (by anyone) the record binds
    /// only the named payload, and a DROP on a nonce never held refuses nothing.
    function testFuzz_M08F2_releaseBatchLandsInEveryOrder(bool strangerFirst, uint8 form) public {
        vm.etch(safe, address(new Goal2Batcher()).code);
        uint256 f = _forge(3_000e18);
        (uint64 n, bytes32 snd) = _origin(f);
        bytes32 stored = homeEp.payloadHashOf(f);
        bytes32 x = [keccak256("honest"), stored, bytes32(0)][form % 3];
        if (strangerFirst) assertTrue(homeEp.deliver(f));
        bytes[] memory c = new bytes[](3);
        c[0] = abi.encodeCall(rh.hold, (HOME, n));
        c[1] = abi.encodeCall(rh.pause, (HOME));
        c[2] = abi.encodeWithSignature("propose(bytes)", abi.encode(uint8(12), HOME, snd, n, x));
        (bool ok,) = safe.call(abi.encodeCall(Goal2Batcher.exec, (address(rh), c)));
        assertTrue(ok, "the Safe's batch lands");
        (, uint64 heldUntil) = rh.holds(HOME, snd, n);
        assertEq(heldUntil != 0, !strangerFirst, "a hold lands only on a stored, unexecuted nonce");
        _warp(48 hours);
        vm.prank(attacker);
        rh.applyPending();
        (bytes32 bound, uint64 until) = rh.holds(HOME, snd, n);
        if (x != 0) {
            assertEq(bound, x, "bound to the named payload");
            assertEq(until, 1);
        } else if (strangerFirst) {
            assertEq(until, 2, "a DROP on a never-held nonce refuses nothing");
        } else {
            assertEq(bound, bytes32(uint256(1)), "a DROP closes a held nonce");
        }
    }

    // ================================================================ M08-F1

    struct Snap {
        uint64 lazy;
        bytes32 atHead;
        bytes32 atNext;
        bool voided;
        uint256 eta;
    }

    function _snap(bytes32 sender, uint64 head, bytes32 h) internal view returns (Snap memory s) {
        s.lazy = rhEp.lazyInboundNonce(address(rh), HOME, sender);
        s.atHead = rhEp.inboundPayloadHash(address(rh), HOME, sender, head);
        s.atNext = rhEp.inboundPayloadHash(address(rh), HOME, sender, head + 1);
        s.voided = rh.voided(h);
        s.eta = rh.pendingEta();
    }

    function _eq(Snap memory a, Snap memory b) internal pure returns (bool) {
        return a.lazy == b.lazy && a.atHead == b.atHead && a.atNext == b.atNext && a.voided == b.voided && a.eta == b.eta;
    }

    /// The property, every act form, over a verified backlog of `k` packets on the paused path (the SKIP walk grows with it):
    /// at every gas limit the apply equals the ample-gas apply or reverts with nothing changed.
    function testFuzz_M08F1_endpointActLandsOrRevertsAtEveryGasLimit(uint8 form, uint8 k) public {
        k = uint8(bound(k, 1, 240)); // past ~180 the SKIP walk outgrows the old 400k floor
        vm.prank(safe);
        rh.pause(HOME);
        uint256 first;
        for (uint256 i; i < k; ++i) {
            uint256 f = _forge(1_000e18);
            if (i == 0) first = f;
        }
        (uint64 head, bytes32 sender) = _origin(first);
        uint64 tip = head + k - 1;
        bytes32 h = homeEp.payloadHashOf(first);
        bytes memory skipNext = abi.encode(uint8(8), HOME, sender, tip + 1); // accepted: the first never-verified nonce
        bytes memory skipHead = abi.encode(uint8(8), HOME, sender, head); // refused: verified
        bytes memory nil = abi.encode(uint8(9), HOME, sender, head, h); // accepted
        bytes memory burnHead = abi.encode(uint8(10), HOME, sender, head, h); // refused: at the head
        bytes[] memory two = new bytes[](2);
        (two[0], two[1]) = (nil, skipNext);
        bytes memory p = [skipNext, skipHead, nil, burnHead, _batch(two)][form % 5];
        vm.prank(safe);
        rh.propose(p);
        _warp(48 hours);
        uint256 s0 = vm.snapshotState();
        rh.applyPending{gas: 30_000_000}();
        Snap memory full = _snap(sender, head, h);
        assertEq(full.eta, 0);
        vm.revertToState(s0);
        Snap memory before = _snap(sender, head, h);
        uint256 reverted;
        for (uint256 g = 40_000; g <= 2_000_000; g += 20_000) {
            uint256 s = vm.snapshotState();
            vm.prank(attacker);
            (bool ok,) = address(rh).call{gas: g}(abi.encodeWithSignature("applyPending()"));
            Snap memory now_ = _snap(sender, head, h);
            if (ok) assertTrue(_eq(now_, full), "an apply that lands leaves exactly the ample-gas state");
            else assertTrue(_eq(now_, before), "a starved apply reverts with nothing changed, proposal kept");
            if (!ok) ++reverted;
            vm.revertToState(s);
        }
        assertGt(reverted, 0);
        console2.log("form", form % 5, "reverted limits", reverted);
    }
}
