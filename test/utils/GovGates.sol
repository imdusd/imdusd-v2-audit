// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Timelock} from "../../src/gov/Timelock.sol";
import {Governed} from "../../src/Governed.sol";

/// @notice The structure pass, the two properties EVERY governed contract must hold, as one harness a suite
/// inherits beside its rig:
///  G1 a stranger can neither queue, execute nor cancel a change of the contract; `onQueue` and `execute` refuse every caller
///     but the Timelock (the governor included); the old entry points (propose / applyPending / cancel) are gone.
///  G2 every instant tightening act lands (never reverts) in EVERY state of the Timelock for this contract (nothing queued;
///     queued and fresh, matured, expired, cancelled, killed by cancelAll, executed), and while nothing has executed it
///     leaves exactly the state it leaves with an empty Timelock: an instant act reads nothing that is queued.
abstract contract GovGates is Test {
    /// @dev The governed contract under test.
    function _target() internal view virtual returns (address);

    /// @dev A payload the target accepts at queue and at execute in the rig's state (a loosening).
    function _payload() internal view virtual returns (bytes memory);

    /// @dev The instant acts (calldata, sent by the governor), built at the time they are sent.
    function _acts() internal view virtual returns (bytes[] memory);

    /// @dev Views whose answers are the state the acts leave (calldata, static-called on the target).
    function _probes() internal view virtual returns (bytes[] memory);

    /// @dev After a warp: whatever the rig needs to stay alive (fresh feeds).
    function _tick() internal virtual {}

    function _stateHash() private view returns (bytes32 h) {
        bytes[] memory p = _probes();
        for (uint256 i; i < p.length; ++i) {
            (bool ok, bytes memory r) = _target().staticcall(p[i]);
            require(ok, "GovGates: a probe reverted");
            h = keccak256(abi.encode(h, r));
        }
    }

    function _ggPass(uint256 dt) private {
        if (dt == 0) return;
        vm.warp(vm.getBlockTimestamp() + dt);
        vm.roll(vm.getBlockNumber() + dt / 12);
        _tick();
    }

    function _runActs(string memory when) private {
        address g = Governed(_target()).governor();
        bytes[] memory a = _acts();
        for (uint256 i; i < a.length; ++i) {
            vm.prank(g);
            (bool ok,) = _target().call(a[i]);
            assertTrue(ok, string.concat("G2: instant act ", vm.toString(i), " reverted: ", when));
        }
    }

    function test_G1_onlyTheSafeThroughTheTimelock() public {
        address target = _target();
        Timelock tl = Timelock(Governed(target).timelock());
        address g = Governed(target).governor();
        assertEq(tl.governor(), g, "one Safe: the Timelock's governor is the contract's");
        bytes memory p = _payload();
        vm.prank(g);
        uint256 id = tl.queue(target, p);
        _ggPass(48 hours);
        address[3] memory who = [makeAddr("gates stranger"), address(this), target];
        for (uint256 i; i < who.length; ++i) {
            vm.startPrank(who[i]);
            vm.expectRevert(Timelock.NotGovernor.selector);
            tl.queue(target, p);
            vm.expectRevert(Timelock.NotGovernor.selector);
            tl.execute(id);
            vm.expectRevert(Timelock.NotGovernor.selector);
            tl.cancel(id);
            vm.expectRevert(Timelock.NotGovernor.selector);
            tl.cancelAll(target);
            vm.expectRevert(Governed.NotTimelock.selector);
            Governed(target).onQueue(1, p);
            vm.expectRevert(Governed.NotTimelock.selector);
            Governed(target).execute(1, p);
            vm.stopPrank();
        }
        vm.startPrank(g); // the governor cannot skip the Timelock either
        vm.expectRevert(Governed.NotTimelock.selector);
        Governed(target).onQueue(1, p);
        vm.expectRevert(Governed.NotTimelock.selector);
        Governed(target).execute(1, p);
        vm.stopPrank();
        string[5] memory gone = ["propose(bytes)", "applyPending()", "applyPending(uint8)", "cancel()", "cancel(uint8)"];
        for (uint256 i; i < gone.length; ++i) {
            vm.prank(g);
            (bool ok,) = target.call(abi.encodeWithSignature(gone[i], p));
            assertFalse(ok, gone[i]);
        }
        (,,, bool live) = tl.operation(id);
        assertTrue(live, "still queued: nobody but the Safe touched it");
        vm.prank(g);
        tl.execute(id); // and the Safe lands it
    }

    function testFuzz_G2_instantActsLandInEveryTimelockState(uint256 seed) public {
        address target = _target();
        Timelock tl = Timelock(Governed(target).timelock());
        address g = Governed(target).governor();
        uint256 mode = seed % 7;
        uint256 n = 1 + (seed >> 8) % 3;
        // 0 nothing queued, 1 fresh, 2 matured, 3 expired, 4 cancelled one by one, 5 killed by cancelAll, 6 executed
        uint256 dt = mode == 2 || mode == 6 ? 48 hours + (seed >> 16) % 7 days : mode == 3 ? 9 days + 1 + (seed >> 16) % 2 days : (seed >> 16) % 47 hours;
        // the control: the same time, an empty Timelock
        uint256 snap = vm.snapshotState();
        _ggPass(dt);
        _runActs("with nothing queued (control)");
        bytes32 control = _stateHash();
        vm.revertToState(snap);
        if (mode != 0) {
            bytes memory p = _payload();
            uint256 first = tl.count() + 1;
            for (uint256 i; i < n; ++i) {
                vm.prank(g);
                tl.queue(target, p);
            }
            _ggPass(dt);
            for (uint256 id = first; id < first + n; ++id) {
                if (mode < 4 || (mode == 6 && id != first)) continue;
                vm.prank(g);
                if (mode == 4) tl.cancel(id);
                else if (mode == 5) tl.cancelAll(target);
                else tl.execute(id);
            }
        } else {
            _ggPass(dt);
        }
        _runActs(
            ["with nothing queued", "queued", "matured", "expired", "cancelled", "after cancelAll", "after an execute"][mode]
        );
        if (mode != 6) assertEq(_stateHash(), control, "G2: an instant act left another state because of what is queued");
        // the acts are idempotent: sent again they land again and change nothing
        bytes32 once = _stateHash();
        _runActs("a second time");
        assertEq(_stateHash(), once, "G2: an instant act is not idempotent");
    }
}
