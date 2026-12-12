// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {W5Bridge} from "../utils/W5Bridge.sol";
import {Gov} from "../utils/Gov.sol";

/// @notice A review of the wave-5 fixes (of the clamped-tighten fix): that fix made `tighten` and `cancel()` impossible
/// to revert by a stranger, but `cancelClaim` reverted once anyone claimed the claim, and `hold` once anyone executed the
/// held nonce (both permissionless). In a Safe MultiSend [cancelClaim(..)/hold(..), pause()], the stranger's transaction
/// reverted the pause with them.
/// PROPERTY (P3): none of the Safe's instant acts (pause, tighten, cancel, cancelClaim, voidPayload, refuse, tripBreaker) can
/// be reverted by another account's transaction: an act whose target already moved on does nothing, so a batch of them
/// always lands.
contract AuditW5BridgeIncidentBatchTest is W5Bridge {
    function setUp() public {
        _setUpW5();
    }

    /// The reviewer's case: the forger claims at maturity just before the Safe's [cancelClaim, pause].
    function test_strangerClaimDoesNotRevertTheBatch() public {
        (uint256 i, bool ok) = _forgeRun(24_000e18); // above C: queued
        assertTrue(ok);
        bytes32 k = _claimKey(homeEp, i);
        _warp(D);
        assertTrue(_tryClaim(i));
        vm.startPrank(safe);
        rh.cancelClaim(HOME, k); // already claimed: nothing to do
        rh.pause(HOME);
        vm.stopPrank();
        assertTrue(rh.paused(HOME));
        (,,, uint8 st) = rh.claims(HOME, k);
        assertEq(st, 2, "still claimed: the no-op changed nothing");
    }

    /// The same for a refusal: a stranger executes the packet just before the Safe's [voidPayload, refuse, cancelClaim, pause];
    /// the batch lands, and the claim the packet became is dead.
    function test_strangerExecuteDoesNotRevertTheBatch() public {
        uint256 i = _forge(24_000e18);
        (uint64 n, bytes32 snd) = _origin(i);
        bytes32 h = homeEp.payloadHashOf(i);
        assertTrue(homeEp.deliver(i)); // executed by anyone first: queued
        vm.startPrank(safe);
        rh.voidPayload(h);
        rh.refuse(HOME, snd, n, h);
        rh.refuse(HOME, snd, n + 7, h); // nothing ever stored
        rh.cancelClaim(HOME, _claimKey(homeEp, i));
        rh.pause(HOME);
        vm.stopPrank();
        assertTrue(rh.paused(HOME));
        _warp(D);
        assertFalse(_tryClaim(i));
        assertEq(rhTok.balanceOf(attacker), 0);
    }

    /// Property, fuzzed: whatever a stranger did to the claim first (nothing, claim, or the Safe's own earlier cancel), the
    /// Safe's [cancelClaim, refuse, tighten, pause] lands and the path ends paused.
    function testFuzz_batchAlwaysLands(uint8 before) public {
        (uint256 i, bool ok) = _forgeRun(24_000e18);
        assertTrue(ok);
        bytes32 k = _claimKey(homeEp, i);
        (uint64 n,) = _origin(i);
        _warp(D);
        before = uint8(bound(before, 0, 2));
        if (before == 1) _tryClaim(i);
        if (before == 2) {
            vm.prank(safe);
            rh.cancelClaim(HOME, k);
        }
        vm.startPrank(safe);
        rh.cancelClaim(HOME, k);
        rh.refuse(HOME, _b32(address(home)), n, homeEp.payloadHashOf(i));
        rh.tighten(HOME, 0, D, B, uint40(vm.getBlockTimestamp()));
        Gov.cancel(address(rh));
        rh.pause(HOME);
        vm.stopPrank();
        assertTrue(rh.paused(HOME));
    }
}
