// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LzPaths} from "../../script/LzPaths.sol";

import {W4Bridge} from "../utils/W4Bridge.sol";
import {ImdBridge} from "../../src/bridge/ImdBridge.sol";

/// @notice The sequence the BridgeAttackInvariants counterexample replayed (invariant_unblockedPacketWithinTheRate), against
/// ImdBridge alone (no handler): honest send, refuse it (by mistake), forge a packet that fits the instant cap, pause + SET_PATH closing the
/// inbound limit, UNPAUSE, SET_PATH reopening the inbound limit on a 1 h window, UNREFUSE the honest one, execute the forgery.
/// The forgery was blocked (PathPaused, then RateLimited at a CLOSED limit) until the reopening SET_PATH applied; that act
/// restarts the instant allowance EMPTY, so at that moment nothing mints at once (and the limiter, restarted full, refuses
/// it too); 48 h later (the UNREFUSE's timelock) it mints at once at most C x 48 h / 1 day: the documented rate, counted
/// from the act that unblocked it. The invariant's failure was its ghost dating the unblock to the limiter's refill.
contract BridgeUnblockMeterTest is W4Bridge {
    uint256 constant LIM = 50_000e18;

    function setUp() public {
        _setUpW4();
        _openBoth(LIM);
    }

    function _inPath(uint256 inLimit, uint256 inWindow) internal view returns (bytes memory) {
        return abi.encode(uint8(1), HOME, _b32(address(home)), LIM, uint256(1 days), inLimit, inWindow, bytes(""));
    }

    function _run(uint256 forged) internal returns (uint256 tUnblock, uint256 mintedAtOnce) {
        uint256 honest = _send(alice, 100e18);
        (uint64 n,) = _origin(honest);
        bytes32 hh = homeEp.payloadHashOf(honest);
        vm.prank(safe);
        rh.refuse(HOME, _b32(address(home)), n, hh);
        uint256 f = _forge(forged);

        // pause, then SET_PATH closing the inbound side (limit 0, on the paused path)
        vm.prank(safe);
        rh.pause(HOME);
        _govern(rh, _inPath(0, 1 days));
        assertFalse(homeEp.deliver(f), "ran on a paused path");

        // UNPAUSE: still closed by the zero limit
        _govern(rh, abi.encode(uint8(5), HOME));
        assertFalse(homeEp.deliver(f), "ran at a closed limit");

        // SET_PATH reopening the inbound limit on a 1 h window: THE act that unblocks the forgery
        _govern(rh, _inPath(LIM, 1 hours));
        tUnblock = vm.getBlockTimestamp();
        assertEq(rh.availableInstant(HOME), 0, "a reopening SET_PATH must restart the instant allowance empty");
        uint256 s = vm.snapshotState();
        uint256 b0 = rhTok.balanceOf(attacker);
        uint256 q0 = rh.queued();
        if (homeEp.deliver(f)) {
            assertEq(rhTok.balanceOf(attacker), b0, "minted at once in the block it was unblocked");
            assertEq(rh.queued(), q0 + forged, "not queued");
        }
        vm.revertToState(s);

        // UNREFUSE the honest packet (48 h later), then execute the forgery
        _govern(rh, abi.encode(uint8(12), HOME, _b32(address(home)), n, hh));
        b0 = rhTok.balanceOf(attacker);
        assertTrue(homeEp.deliver(f), "forgery not executable");
        mintedAtOnce = rhTok.balanceOf(attacker) - b0;
    }

    function test_unblockedForgeryMintsWithinTheRateSinceTheUnblockingAct() public {
        (uint256 tUnblock, uint256 minted) = _run(5_000e18);
        assertEq(minted, 5_000e18, "fits the refilled allowance: mints at once");
        assertLe(minted, LzPaths.INSTANT_CAP * (vm.getBlockTimestamp() - tUnblock) / 1 days, "over C x t / 1 day");
    }

    /// The limiter restarts FULL at the reopening SET_PATH, so in its block nothing runs at all; once the 1 h window has
    /// refilled the limiter, the instant allowance (restarted EMPTY by the same act) has refilled only C x 1 h / 1 day: the
    /// forgery runs but QUEUES. Without the meter's restart it would mint at once (the limiter alone does not bound it).
    function test_reopeningSetPathRestartsTheMeter() public {
        uint256 f = _forge(5_000e18);
        vm.prank(safe);
        rh.pause(HOME);
        _govern(rh, _inPath(0, 1 days));
        _govern(rh, abi.encode(uint8(5), HOME));
        assertFalse(homeEp.deliver(f), "ran at a closed limit");
        vm.warp(vm.getBlockTimestamp() + 3 days); // the old allowance has long refilled
        _govern(rh, _inPath(LIM, 1 hours));
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        uint256 b0 = rhTok.balanceOf(attacker);
        assertTrue(homeEp.deliver(f), "limiter refilled: runs");
        assertEq(rhTok.balanceOf(attacker), b0, "minted at once 1 h after the reopening");
        assertEq(rh.queued(), 5_000e18, "queued");
    }

    function testFuzz_unblockedForgeryWithinTheRate(uint256 amount) public {
        amount = bound(amount, 10e18, 5_000e18) / 1e12 * 1e12;
        (uint256 tUnblock, uint256 minted) = _run(amount);
        assertLe(minted, LzPaths.INSTANT_CAP * (vm.getBlockTimestamp() - tUnblock) / 1 days, "over C x t / 1 day");
    }
}
