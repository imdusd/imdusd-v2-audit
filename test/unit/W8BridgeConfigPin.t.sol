// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import {W5Bridge} from "../utils/W5Bridge.sol";
import {MockMessageLib} from "../utils/MockLzEndpoint.sol";
import {ImdBridge} from "../../src/bridge/ImdBridge.sol";
import {GoalBatcher} from "./AuditD1BridgeGoal.t.sol";
import {Gov} from "../utils/Gov.sol";

/// @notice SET_CONFIG's library pin (UnpinnedLibrary). History: W8-D1 moved the check to apply only, because
/// anyone could apply the Safe's matured library move in front of the Safe's incident batch [pause, cancel,
/// propose(SET_CONFIG on the pins it signed against)] and so revert it, `pause(eid)` included. The structure pass:
/// only the Safe executes a queued change, so no stranger moves the pins. The structure pass: the check
/// is a plain one again, at queue AND at execute, and the either-role floor check for an unpinned library is gone with it.
/// PROPERTIES.
///  C1 the Safe's batch [pause, cancelAll, queue(SET_CONFIG on the pins it read)] lands whatever a stranger did in front:
///     a stranger cannot land the matured library move (the pins the Safe read still stand).
///  C2 a config for a library that is not pinned for its eid (nor the old receive library inside its grace) is never
///     queued and never applied: refused at queue; one queued while pinned is refused at execute once the Safe's own
///     library move has landed in between.
///  C3 the Safe's own order is the Safe's: executing its library move and THEN queueing a config on the old pins is refused
///     (all or nothing, pause included). The operator runbook orders it [pause] / [cancelAll, queue on the pins standing].
/// CONVERTED from the wave-8 file: the two `test_strangerApply...` tests asserted the batch lands after a stranger's apply
/// (now: after a stranger's refused attempt, C1; and C3 for the Safe's own execute); `test_unpinnedConfigStillRefusedAtApply`
/// is C2. DELETED: `test_unpinnedWeakConfigRefusedAtPropose` and `test_unpinnedLibraryCheckedAtTheLowerFloor` (the
/// either-role floor check at propose existed only because an unpinned library was accepted at propose; it is refused now).
contract W8BridgeConfigPinTest is W5Bridge {
    function setUp() public {
        _setUpW5();
        vm.etch(safe, address(new GoalBatcher()).code); // Safe MultiSend: all or nothing
    }

    /// [pause(HOME), cancel(), propose(fix)] as one all-or-nothing Safe transaction.
    function _safeBatch(bytes memory fix) external {
        bytes[] memory c = new bytes[](3);
        c[0] = abi.encodeCall(rh.pause, (HOME));
        c[1] = abi.encodeWithSignature("cancel()");
        c[2] = abi.encodeWithSignature("propose(bytes)", fix);
        GoalBatcher(safe).exec(address(rh), c);
    }

    function _c1(bytes memory move, bytes memory fix) internal {
        vm.prank(safe);
        Gov.tlOf(address(rh)).queue(address(rh), move); // the Safe's library move
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        (address s0, address r0) = (rh.sendLibrary(HOME), rh.receiveLibrary(HOME));
        Gov.strangerCannotExec(address(rh), 6); // BATCH: a stranger, one transaction in front: refused
        assertTrue(rh.sendLibrary(HOME) == s0 && rh.receiveLibrary(HOME) == r0, "C1: a stranger moved the pins");
        this._safeBatch(fix); // PROPERTY: lands
        assertTrue(rh.paused(HOME), "the Safe's pause landed");
        assertGt(Gov.eta(address(rh)), 0, "the re-proposal is queued");
        assertEq(Gov.countOf(address(rh)), 1, "the batch's cancelAll withdrew the library move");
    }

    function test_C1_strangerCannotMoveTheSendPinInFrontOfTheSafesBatch() public {
        address lib2 = address(new MockMessageLib());
        _c1(_b(_sendCfg(lib2, HOME, 0x1000), _pinSend(HOME, lib2)), _b(_sendCfg(rhSendLib, HOME, 0x2000), _recvCfg(rhRecvLib, HOME, 0x2000)));
    }

    function test_C1_strangerCannotMoveTheRecvPinInFrontOfTheSafesBatch() public {
        address lib2 = address(new MockMessageLib());
        _c1(_b(_recvCfg(lib2, HOME, 0x1000), _pinRecv(HOME, lib2, 0)), _recvCfg(rhRecvLib, HOME, 0x2000)); // grace 0, as LzPaths writes
    }

    /// C2 + C3, both roles (`recv`), the stale config queued before or after the Safe's own move landed (`queuedFirst`).
    function testFuzz_C2_unpinnedConfigNeverQueuedNorApplied(bool recv, bool queuedFirst, uint16 base) public {
        address lib2 = address(new MockMessageLib());
        address old = recv ? rhRecvLib : rhSendLib;
        uint160 b0 = uint160(0x2000) + uint160(base) * 0x10;
        bytes memory move =
            recv ? _b(_recvCfg(lib2, HOME, 0x1000), _pinRecv(HOME, lib2, 0)) : _b(_sendCfg(lib2, HOME, 0x1000), _pinSend(HOME, lib2));
        bytes memory stale = recv ? _recvCfg(old, HOME, b0) : _sendCfg(old, HOME, b0);
        vm.startPrank(safe);
        uint256 moveId = Gov.tlOf(address(rh)).queue(address(rh), move);
        uint256 staleId;
        if (queuedFirst) staleId = Gov.tlOf(address(rh)).queue(address(rh), stale); // pinned now: queued
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.execId(address(rh), moveId); // the Safe's own execute moves the pin
        assertEq(recv ? rh.receiveLibrary(HOME) : rh.sendLibrary(HOME), lib2);
        if (queuedFirst) {
            vm.expectRevert(abi.encodeWithSelector(ImdBridge.UnpinnedLibrary.selector, HOME, old));
            Gov.execId(address(rh), staleId); // C2: refused at execute
        } else {
            // C3: the Safe's own order; the batch is all or nothing
            vm.expectRevert(abi.encodeWithSelector(ImdBridge.UnpinnedLibrary.selector, HOME, old));
            this._safeBatch(stale);
            assertFalse(rh.paused(HOME));
        }
        // a library never pinned: refused at queue, weak or strong config alike
        address stray = address(new MockMessageLib());
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.UnpinnedLibrary.selector, HOME, stray));
        Gov.tlOf(address(rh)).queue(address(rh), recv ? _recvCfg(stray, HOME, 0x3000) : _sendCfg(stray, HOME, 0x3000));
        // and the config on the pin standing lands
        this._safeBatch(recv ? _recvCfg(lib2, HOME, b0) : _sendCfg(lib2, HOME, b0));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(rh));
    }
}
