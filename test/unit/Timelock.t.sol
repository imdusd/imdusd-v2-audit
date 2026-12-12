// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Timelock, IGoverned} from "../../src/gov/Timelock.sol";
import {Governed} from "../../src/Governed.sol";

/// @dev The smallest governed contract: payload = (uint8 kind, uint256 value); value 0 is refused (at queue and at execute:
/// `floor` can be raised at once, so a queued value can become invalid); `queued` counts the queue-time hook.
contract TlBox is Governed {
    mapping(uint8 => uint256) public value;
    uint256 public floor;
    uint256 public queued;
    uint256 public applied;
    uint256 public lastQueuedId;
    uint256 public lastExecutedId;

    error Bad();

    constructor(address timelock_) Governed(timelock_) {}

    function raiseFloor(uint256 f) external onlyGovernor {
        if (f > floor) floor = f;
    }

    function _validate(bytes memory payload) internal view override {
        (, uint256 v) = abi.decode(payload, (uint8, uint256));
        if (v == 0 || v < floor) revert Bad();
    }

    function _queued(uint256 id, bytes memory) internal override {
        ++queued;
        lastQueuedId = id;
    }

    function _validateAtApply(uint256 id, bytes memory payload) internal override {
        lastExecutedId = id;
        _validate(payload);
    }

    function _apply(bytes memory payload) internal override {
        (uint8 k, uint256 v) = abi.decode(payload, (uint8, uint256));
        value[k] = v;
        ++applied;
    }
}

/// @notice The structure pass: the Timelock's properties, written from the property.
///  T1 nothing executes before its ETA, after ETA + EXPIRY, after cancel or cancelAll, or twice.
///  T2 nobody but the governor queues, executes or cancels.
///  T3 cancel and cancelAll never revert, whatever the state; cancelAll kills what was queued before it and nothing after.
///  T4 the target validates at queue and again at execute; a refused execute leaves the operation queued.
///  T5 a governed contract takes `onQueue` / `execute` from its Timelock only (not from its governor, not from a stranger).
///  T6 (G2) the target is handed the operation's own id at queue and at execute: the id `queue` returned, never reused.
contract TimelockTest is Test {
    address gov = makeAddr("safe");
    address stranger = makeAddr("stranger");
    Timelock tl;
    TlBox box;
    TlBox other;

    function setUp() public {
        vm.warp(1_800_000_000);
        tl = new Timelock(gov);
        box = new TlBox(address(tl));
        other = new TlBox(address(tl));
    }

    function _q(TlBox b, uint8 k, uint256 v) internal returns (uint256 id) {
        vm.prank(gov);
        id = tl.queue(address(b), abi.encode(k, v));
    }

    function _x(uint256 id) internal returns (bool ok, bytes memory ret) {
        vm.prank(gov);
        (ok, ret) = address(tl).call(abi.encodeCall(Timelock.execute, (id)));
    }

    // ---------------------------------------------------------------- construction and wiring

    function test_constants_and_wiring() public {
        assertEq(tl.DELAY(), 48 hours);
        assertEq(tl.EXPIRY(), 7 days);
        assertEq(tl.governor(), gov);
        assertEq(box.governor(), gov, "a governed contract's governor is its Timelock's");
        assertEq(box.timelock(), address(tl));
        vm.expectRevert(Timelock.ZeroAddress.selector);
        new Timelock(address(0));
        vm.expectRevert(Governed.ZeroAddress.selector);
        new TlBox(address(0));
        vm.expectRevert(Governed.ZeroAddress.selector);
        new TlBox(makeAddr("no code"));
    }

    // ---------------------------------------------------------------- T1

    function test_T1_window() public {
        uint256 id = _q(box, 1, 7);
        (address target, bytes memory payload, uint256 eta, bool live) = tl.operation(id);
        assertEq(target, address(box));
        assertEq(payload, abi.encode(uint8(1), uint256(7)));
        assertEq(eta, vm.getBlockTimestamp() + 48 hours);
        assertTrue(live);
        assertEq(box.queued(), 1, "the queue-time hook ran once");
        vm.warp(eta - 1);
        (bool ok, bytes memory ret) = _x(id);
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSelector(Timelock.TooEarly.selector, eta));
        uint256 snap = vm.snapshotState();
        vm.warp(eta);
        (ok,) = _x(id);
        assertTrue(ok, "at the ETA");
        assertEq(box.value(1), 7);
        (ok, ret) = _x(id);
        assertFalse(ok, "twice");
        assertEq(bytes4(ret), Timelock.NothingPending.selector);
        vm.revertToState(snap);
        vm.warp(eta + 7 days);
        (ok,) = _x(id);
        assertTrue(ok, "through the last second of the window");
        vm.revertToState(snap);
        vm.warp(eta + 7 days + 1);
        (ok, ret) = _x(id);
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSelector(Timelock.Expired.selector, eta));
        (,,, live) = tl.operation(id);
        assertFalse(live, "an expired operation is not live");
        assertEq(box.applied(), 0);
    }

    function testFuzz_T1_executesOnlyInsideItsWindow(uint256 dt, uint8 kill) public {
        dt = bound(dt, 0, 30 days);
        kill = uint8(bound(kill, 0, 3));
        uint256 id = _q(box, 2, 9);
        uint256 eta = vm.getBlockTimestamp() + 48 hours;
        if (kill == 1) {
            vm.prank(gov);
            tl.cancel(id);
        } else if (kill == 2) {
            vm.prank(gov);
            tl.cancelAll(address(box));
        } else if (kill == 3) {
            vm.prank(gov);
            tl.cancelAll(address(other)); // another target's epoch: this one stays live
        }
        vm.warp(vm.getBlockTimestamp() + dt);
        (bool ok,) = _x(id);
        bool inWindow = vm.getBlockTimestamp() >= eta && vm.getBlockTimestamp() <= eta + 7 days;
        assertEq(ok, inWindow && (kill == 0 || kill == 3), "executed iff inside [eta, eta + 7 days] and not withdrawn");
        assertEq(box.value(2), ok ? 9 : 0);
        (ok,) = _x(id);
        assertFalse(ok, "never twice");
    }

    /// T7: `isLive(id)` equals `operation(id).live` in every state (queued, matured, expired, cancelled, killed by cancelAll,
    /// executed, never queued): the bridge's reopen check reads only `isLive`.
    function testFuzz_T7_isLiveEqualsOperationLive(uint256 dt, uint8 kill, uint256 junkId) public {
        dt = bound(dt, 0, 30 days);
        kill = uint8(bound(kill, 0, 4));
        uint256 id = _q(box, 2, 9);
        if (kill == 1) {
            vm.prank(gov);
            tl.cancel(id);
        } else if (kill == 2) {
            vm.prank(gov);
            tl.cancelAll(address(box));
        } else if (kill == 3) {
            vm.prank(gov);
            tl.cancelAll(address(other));
        }
        vm.warp(vm.getBlockTimestamp() + dt);
        if (kill == 4) _x(id);
        (,,, bool live) = tl.operation(id);
        assertEq(tl.isLive(id), live, "isLive == operation().live");
        (,,, live) = tl.operation(junkId);
        assertEq(tl.isLive(junkId), live, "on any id");
    }

    // ---------------------------------------------------------------- T2

    function testFuzz_T2_onlyTheGovernor(address who, uint8 kind, uint256 v) public {
        vm.assume(who != gov);
        v = bound(v, 1, type(uint128).max);
        uint256 id = _q(box, kind, v);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vm.startPrank(who);
        vm.expectRevert(Timelock.NotGovernor.selector);
        tl.queue(address(box), abi.encode(kind, v));
        vm.expectRevert(Timelock.NotGovernor.selector);
        tl.execute(id);
        vm.expectRevert(Timelock.NotGovernor.selector);
        tl.cancel(id);
        vm.expectRevert(Timelock.NotGovernor.selector);
        tl.cancelAll(address(box));
        vm.stopPrank();
        (,,, bool live) = tl.operation(id);
        assertTrue(live, "untouched by the stranger");
        (bool ok,) = _x(id);
        assertTrue(ok);
    }

    // ---------------------------------------------------------------- T3

    /// cancel(id) and cancelAll(target) in EVERY state of an operation: never queued, queued, matured, expired, executed,
    /// cancelled, killed by cancelAll; and for a target that is not a contract at all.
    function testFuzz_T3_cancelNeverReverts(uint8 state, uint256 junkId, address junkTarget) public {
        state = uint8(bound(state, 0, 6));
        uint256 id = _q(box, 1, 5);
        if (state == 1) vm.warp(vm.getBlockTimestamp() + 48 hours);
        if (state == 2) vm.warp(vm.getBlockTimestamp() + 48 hours + 7 days + 1);
        if (state == 3) {
            vm.warp(vm.getBlockTimestamp() + 48 hours);
            _x(id);
        }
        if (state == 4) {
            vm.prank(gov);
            tl.cancel(id);
        }
        if (state == 5) {
            vm.prank(gov);
            tl.cancelAll(address(box));
        }
        if (state == 6) id = junkId; // maybe never queued
        vm.startPrank(gov);
        tl.cancel(id);
        tl.cancel(id);
        tl.cancel(junkId);
        tl.cancelAll(address(box));
        tl.cancelAll(address(box));
        tl.cancelAll(junkTarget);
        vm.stopPrank();
        (,,, bool live) = tl.operation(id);
        assertFalse(live);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        uint256 before = box.applied();
        _x(id);
        assertEq(box.applied() - before, 0, "nothing withdrawn lands later");
    }

    function test_T3_cancelAllKillsBeforeNotAfter_andOnlyItsTarget() public {
        uint256 a = _q(box, 1, 5);
        uint256 b = _q(box, 2, 6);
        uint256 o = _q(other, 1, 8);
        vm.prank(gov);
        tl.cancelAll(address(box));
        uint256 c = _q(box, 3, 7); // queued after: live
        assertEq(tl.liveOf(address(box)).length, 1);
        assertEq(tl.liveOf(address(box))[0], c);
        assertEq(tl.liveOf(address(other)).length, 1);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        (bool ok, bytes memory ret) = _x(a);
        assertFalse(ok);
        assertEq(bytes4(ret), Timelock.NothingPending.selector);
        (ok,) = _x(b);
        assertFalse(ok);
        (ok,) = _x(c);
        assertTrue(ok, "queued after the cancelAll");
        (ok,) = _x(o);
        assertTrue(ok, "another target's operation");
        assertEq(box.value(1) + box.value(2), 0);
        assertEq(box.value(3), 7);
        assertEq(other.value(1), 8);
    }

    /// The incident batch [cancelAll(target), instant act] in one transaction, in every order against the Safe's own
    /// executes: it never reverts and nothing queued before it lands afterwards.
    function testFuzz_T3_incidentBatch(bool executedFirst, uint256 late) public {
        uint256 id = _q(box, 1, 5);
        vm.warp(vm.getBlockTimestamp() + 48 hours + bound(late, 0, 9 days));
        if (executedFirst) _x(id);
        uint256 v = box.value(1);
        vm.startPrank(gov);
        tl.cancelAll(address(box));
        box.raiseFloor(10);
        vm.stopPrank();
        _x(id);
        assertEq(box.value(1), v, "nothing landed after the batch");
        assertEq(box.floor(), 10);
    }

    // ---------------------------------------------------------------- T4

    function test_T4_validatedAtQueueAndAtExecute() public {
        vm.prank(gov);
        vm.expectRevert(TlBox.Bad.selector);
        tl.queue(address(box), abi.encode(uint8(1), uint256(0)));
        assertEq(tl.count(), 0, "a refused queue stores nothing");
        vm.prank(gov);
        vm.expectRevert(); // not a governed contract
        tl.queue(makeAddr("eoa"), abi.encode(uint8(1), uint256(1)));
        uint256 id = _q(box, 1, 5);
        vm.prank(gov);
        box.raiseFloor(6); // the state moved: the queued value is no longer valid
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        (bool ok, bytes memory ret) = _x(id);
        assertFalse(ok);
        assertEq(bytes4(ret), TlBox.Bad.selector);
        (,,, bool live) = tl.operation(id);
        assertTrue(live, "a refused execute leaves the operation queued");
        assertEq(box.applied(), 0);
    }

    function test_T4_sameKindQueuedTwice_theSafePicksTheOrder() public {
        uint256 a = _q(box, 1, 5);
        uint256 b = _q(box, 1, 6);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        _x(b);
        _x(a);
        assertEq(box.value(1), 5, "the last executed stands");
    }

    // ---------------------------------------------------------------- T5

    function testFuzz_T5_onQueueAndExecuteAreTheTimelocksOnly(address who) public {
        vm.assume(who != address(tl));
        bytes memory p = abi.encode(uint8(1), uint256(5));
        vm.startPrank(who);
        vm.expectRevert(Governed.NotTimelock.selector);
        box.onQueue(1, p);
        vm.expectRevert(Governed.NotTimelock.selector);
        box.execute(1, p);
        vm.stopPrank();
        vm.startPrank(gov); // not even the governor, directly: the delay cannot be skipped
        vm.expectRevert(Governed.NotTimelock.selector);
        box.onQueue(1, p);
        vm.expectRevert(Governed.NotTimelock.selector);
        box.execute(1, p);
        vm.stopPrank();
        assertEq(box.applied() + box.queued(), 0);
    }

    function testFuzz_T6_theTargetIsHandedTheOperationsId(uint8 n, uint256 pick, uint256 seed) public {
        n = uint8(bound(n, 1, 12));
        uint256[] memory ids = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            TlBox b = (seed >> i) & 1 == 0 ? box : other; // two targets share the one id sequence
            ids[i] = _q(b, uint8(i), 1 + i);
            assertEq(ids[i], i + 1, "ids are 1, 2, 3, ... in queue order");
            assertEq(b.lastQueuedId(), ids[i], "T6: onQueue was not handed the id queue returned");
        }
        pick = bound(pick, 0, n - 1);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        (address target,,,) = tl.operation(ids[pick]);
        (bool ok,) = _x(ids[pick]);
        assertTrue(ok);
        assertEq(TlBox(target).lastExecutedId(), ids[pick], "T6: execute was not handed the operation's id");
        // an id is never handed out again, executed or cancelled
        vm.prank(gov);
        tl.cancelAll(address(box));
        assertEq(_q(box, 0, 9), uint256(n) + 1);
        assertEq(box.lastQueuedId(), uint256(n) + 1);
    }

    function test_noOtherEntryPoint() public {
        string[9] memory absent = [
            "propose(bytes)", "applyPending()", "applyPending(uint8)", "cancel()", "cancel(uint8)", "owner()",
            "transferOwnership(address)", "setGovernor(address)", "setDelay(uint256)"
        ];
        for (uint256 i; i < absent.length; ++i) {
            (bool ok,) = address(box).call(abi.encodeWithSignature(absent[i], uint256(0)));
            assertFalse(ok, absent[i]);
            vm.prank(gov);
            (ok,) = address(tl).call(abi.encodeWithSignature(absent[i], uint256(0)));
            assertFalse(ok, absent[i]);
        }
    }
}
