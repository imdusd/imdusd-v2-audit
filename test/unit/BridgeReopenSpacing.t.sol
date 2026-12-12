// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {W5Bridge} from "../utils/W5Bridge.sol";
import {ImdBridge} from "../../src/bridge/ImdBridge.sol";
import {Timelock} from "../../src/gov/Timelock.sol";
import {Gov} from "../utils/Gov.sol";

/// A review of the structure pass: the old single pending slot kept any two applied bridge changes
/// >= 48 h apart, and two rules leaned on it: a path reopens only after its path / library / config change has stood 48 h
/// (the void sweep runs in between), and an inbound lower keeps the path closed >= 96 h (`_setLimit`). Under the Timelock the
/// Safe can queue both as separate operations at once, so the bridge now enforces it at UNPAUSE's execute:
///   S1 UNPAUSE lands only once REOPEN_GAP (48 h) has passed since the last change of that path, its libraries or its config;
///   S2 UNPAUSE does not land while a live operation still queued for the bridge would change that path;
///   S3 neither blocks an UNPAUSE queued the ordinary way (after the change applied), nor does a queued non-path change.
contract BridgeReopenSpacingTest is W5Bridge {
    Timelock tl;

    function setUp() public {
        _setUpW5();
        tl = Gov.tlOf(address(rh));
        vm.prank(safe);
        rh.pause(HOME);
    }

    function _lower() internal view returns (bytes memory) {
        (uint128 limit,,,) = rh.inbound(HOME);
        return abi.encode(uint8(1), HOME, rh.peers(HOME), uint256(limit) / 2, uint256(1 days), uint256(limit) / 2,
            uint256(1 hours), bytes(""));
    }

    /// S1: the DVN fix and the UNPAUSE queued together, executed in one block: the reopening waits 48 h after the fix.
    function test_S1_unpauseWaitsForTheDvnFixToStand() public {
        vm.startPrank(safe);
        uint256 a = tl.queue(address(rh), _recvCfg(rhRecvLib, HOME, 0x2000));
        uint256 b = tl.queue(address(rh), abi.encode(uint8(5), HOME));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        tl.execute(a);
        uint256 changed = vm.getBlockTimestamp();
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.ReopenTooSoon.selector, HOME, changed + 48 hours));
        tl.execute(b);
        vm.warp(changed + 48 hours - 1);
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.ReopenTooSoon.selector, HOME, changed + 48 hours));
        tl.execute(b);
        vm.warp(changed + 48 hours);
        tl.execute(b);
        vm.stopPrank();
        assertFalse(rh.paused(HOME));
    }

    /// S1 on the inbound lower: the path stays closed >= 96 h across it (the bound `_setLimit` states).
    function test_S1_inboundLowerKeepsThePathClosed96h() public {
        uint256 t0 = vm.getBlockTimestamp();
        vm.startPrank(safe);
        uint256 a = tl.queue(address(rh), _lower());
        uint256 b = tl.queue(address(rh), abi.encode(uint8(5), HOME));
        vm.warp(t0 + 48 hours);
        tl.execute(a);
        vm.expectRevert();
        tl.execute(b);
        vm.warp(t0 + 96 hours);
        tl.execute(b);
        vm.stopPrank();
        assertFalse(rh.paused(HOME));
        assertGe(vm.getBlockTimestamp() - t0, 96 hours);
    }

    /// S2: the other order. The UNPAUSE executes first while the DVN fix is still queued: refused, so the path can never be
    /// open under the old DVNs with their fix pending.
    function test_S2_unpauseRefusedWhileAChangeOfThePathIsQueued() public {
        vm.startPrank(safe);
        uint256 a = tl.queue(address(rh), _recvCfg(rhRecvLib, HOME, 0x2000));
        uint256 b = tl.queue(address(rh), abi.encode(uint8(5), HOME));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.ReopenWithQueuedChange.selector, HOME, a));
        tl.execute(b);
        // a cancelled change no longer blocks it
        tl.cancel(a);
        tl.execute(b);
        vm.stopPrank();
        assertFalse(rh.paused(HOME));
    }

    /// S2 through a BATCH: a queued BATCH that carries a change of the path blocks the reopening too.
    function test_S2_aQueuedBatchWithAPathChangeBlocks() public {
        vm.startPrank(safe);
        uint256 a = tl.queue(address(rh), _b(_lower(), _recvCfg(rhRecvLib, HOME, 0x2000)));
        uint256 b = tl.queue(address(rh), abi.encode(uint8(5), HOME));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.ReopenWithQueuedChange.selector, HOME, a));
        tl.execute(b);
        vm.stopPrank();
    }

    /// S4 (a review of the structure pass): the reopening's cost does not grow with the Timelock's history. 600 other operations queued
    /// and executed (SET_FEE: not path changes) before it: the UNPAUSE's execute stays far under one block, and a path
    /// change queued and then cancelled among them does not block it.
    function test_S4_reopenCostIndependentOfHistory() public {
        vm.startPrank(safe);
        uint256 c = tl.queue(address(rh), _recvCfg(rhRecvLib, HOME, 0x2000));
        tl.cancel(c);
        for (uint256 i; i < 600; ++i) tl.queue(address(rh), abi.encode(uint8(7), HOME, uint256(10)));
        uint256 b = tl.queue(address(rh), abi.encode(uint8(5), HOME));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        uint256 g = gasleft();
        tl.execute(b);
        uint256 used = g - gasleft();
        vm.stopPrank();
        assertFalse(rh.paused(HOME));
        assertLt(used, 300_000, "UNPAUSE's execute reads only this path's own queued changes");
    }

    /// S5 (a review before wave 8): a queued act that needs the path PAUSED (a SET_DELAY, RESET_BREAKER) blocks a separate
    /// UNPAUSE, so the path cannot reopen between its queue and its execute (an open interval would let a forged claim
    /// queue and then be freed by the shortening in under 48 h of the Safe's view). The same act with UNPAUSE in ONE batch
    /// still reopens (the operation being executed never counts itself).
    function test_S5_pausedOnlyActsQueuedBlockASeparateUnpause() public {
        // setUp paused the path: reopen it the ordinary way first (its path change long applied)
        vm.warp(vm.getBlockTimestamp() + 3 days);
        vm.startPrank(safe);
        uint256 r = tl.queue(address(rh), abi.encode(uint8(5), HOME));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        tl.execute(r);
        assertFalse(rh.paused(HOME));
        uint256 u = tl.queue(address(rh), abi.encode(uint8(5), HOME)); // queued while open
        rh.pause(HOME); // paused WITHOUT cancelAll
        uint256 sd = tl.queue(address(rh), _b(_setDelayP(C, 1 hours, B, 0), abi.encode(uint8(5), HOME)));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.ReopenWithQueuedChange.selector, HOME, sd));
        tl.execute(u);
        tl.execute(sd); // the batch itself reopens
        vm.stopPrank();
        assertFalse(rh.paused(HOME));
    }

    function test_S5_queuedResetBreakerBlocksASeparateUnpause() public {
        vm.startPrank(safe);
        uint256 u = tl.queue(address(rh), abi.encode(uint8(5), HOME));
        uint256 rb = tl.queue(address(rh), abi.encode(uint8(14), HOME));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.ReopenWithQueuedChange.selector, HOME, rb));
        tl.execute(u);
        vm.stopPrank();
    }

    /// S6 (a review before wave 8): operations killed by cancelAll keep their payload in the Timelock; the reopening must not
    /// read it. 150 dead path changes on the eid (each a two-item BATCH), then UNPAUSE: far under a block.
    function test_S6_deadPathChangesCostNothingToRead() public {
        bytes memory p = _b(_recvCfg(rhRecvLib, HOME, 0x2000), _recvCfg(rhRecvLib, HOME, 0x3000));
        vm.startPrank(safe);
        for (uint256 i; i < 150; ++i) {
            tl.queue(address(rh), p);
            tl.cancelAll(address(rh));
        }
        uint256 b = tl.queue(address(rh), abi.encode(uint8(5), HOME));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        uint256 g = gasleft();
        tl.execute(b);
        uint256 used = g - gasleft();
        vm.stopPrank();
        assertFalse(rh.paused(HOME));
        assertLt(used, 2_000_000, "a dead operation's payload is never read");
    }

    /// S3: an UNPAUSE queued after the change applied (the launch and operator order) lands at its own ETA, and a change of
    /// that is not a path / library / config change (a fee), still queued, blocks nothing.
    function test_S3_ordinaryOrderAndOtherPathsAreUntouched() public {
        vm.startPrank(safe);
        uint256 a = tl.queue(address(rh), _recvCfg(rhRecvLib, HOME, 0x2000));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        tl.execute(a);
        uint256 b = tl.queue(address(rh), abi.encode(uint8(5), HOME));
        tl.queue(address(rh), abi.encode(uint8(7), HOME, uint256(10))); // a queued SET_FEE: not a path / library / config change
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        tl.execute(b);
        vm.stopPrank();
        assertFalse(rh.paused(HOME));
    }
}
