// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {FramingR1HubBrakeTest} from "./FramingR1HubBrake.t.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {Timelock} from "../../src/gov/Timelock.sol";
import {Gov} from "../utils/Gov.sol";

/// @notice The structure pass: the Timelock hands every operation its id (`onQueue(id, payload)` /
/// `execute(id, payload)`), and the hub's reserve low-water mark (wave-6 J0, wave-7 L1) is keyed by that id.
/// PROPERTY (unchanged): a SET_EXOTIC_CAP / RELEASE_RESERVE is judged at execute against at most the reserve that stood at
/// ITS queue less every outflow since; an inflow after its queue never counts. Per operation:
///  M1 two operations with the same payload each carry their own mark: the earlier is not lifted by the later queue, the
///     later reads the reserve at its own queue (and has its own 48 h);
///  M2 after a Timelock cancel the Safe simply queues again: a fresh mark, no act on the hub (the keep-first rule,
///     MARK_WINDOW and clearReserveMark are gone);
///  M3 an executed operation's record is cleared; an operation of another target or kind has no mark (reads 0);
///  M4 fuzz, RELEASE_RESERVE and SET_EXOTIC_CAP alike: over any sequence of inflows and covered losses between queue and
///     execute, the execute lands iff the kind's rule holds at min(reserve at its queue - outflow since, reserve now).
/// On the rig of FramingR1HubBrake (its own tests run again here: the same hub).
contract GovHubMarksTest is FramingR1HubBrakeTest {
    function _queue(bytes memory p) internal returns (uint256 id) {
        vm.prank(gov);
        id = Gov.tlOf(address(hub)).queue(address(hub), p);
    }

    function _execute(uint256 id) internal returns (bool ok, bytes memory ret) {
        vm.prank(gov);
        (ok, ret) = address(Gov.tlOf(address(hub))).call(abi.encodeCall(Timelock.execute, (id)));
    }

    function test_G2_samePayloadTwice_eachOperationItsOwnMark() public {
        stable.mint(address(stable), 200_000e18);
        stable.pay(50_000e18);
        bytes memory raise = abi.encode(uint8(0x01), uint128(250_000e18)); // needs the 50k reserve
        uint256 a = _queue(raise);
        stable.report(30_000e18); // the reserve covers it: 20k left
        stable.pay(30_000e18); // refilled to 50k AFTER a's queue: counts for nothing for a
        uint256 b = _queue(raise); // the same payload, queued at a reserve of 50k
        assertEq(hub.reserveLowOf(a), 20_000e18, "M1: the later queue lifted the earlier operation's mark");
        assertEq(hub.reserveLowOf(b), 50_000e18, "M1: the later operation reads the reserve at its own queue");
        vm.warp(vm.getBlockTimestamp() + 48 hours - 1);
        (bool ok, bytes memory ret) = _execute(b);
        assertFalse(ok, "M1: the later operation landed before its own 48 h");
        assertEq(bytes4(ret), Timelock.TooEarly.selector);
        vm.warp(vm.getBlockTimestamp() + 1);
        (ok, ret) = _execute(a);
        assertFalse(ok, "M1: the raise landed on reserve that arrived after its queue");
        assertEq(bytes4(ret), MinterHub.BadConfig.selector);
        assertEq(hub.exoticCap(), FLOOR);
        (ok,) = _execute(b);
        assertTrue(ok, "M1: an operation queued on a real 50k reserve, never touched since, was refused");
        assertEq(hub.exoticCap(), 250_000e18);
        assertEq(hub.reserveLowOf(a), 20_000e18, "a's execute reverted: its record stands");
        assertEq(hub.reserveLowOf(b), 0, "M3: the executed operation's record is cleared");
    }

    function test_G2_cancelThenQueueAgain_needsNoActOnTheHub() public {
        stable.mint(address(stable), 200_000e18);
        stable.pay(50_000e18);
        bytes memory release = abi.encode(uint8(0x03), uint256(40_000e18));
        uint256 a = _queue(release);
        stable.report(30_000e18); // 20k left: a can no longer land
        vm.prank(gov);
        Gov.tlOf(address(hub)).cancel(a);
        stable.pay(30_000e18); // refilled to 50k
        uint256 b = _queue(release); // the SAME payload, minutes later: the flow the payload-keyed mark refused for 9 days
        assertEq(hub.reserveLowOf(b), 50_000e18, "M2: the new operation did not start a fresh mark");
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        (bool ok,) = _execute(a);
        assertFalse(ok, "a cancelled operation landed");
        (ok,) = _execute(b);
        assertTrue(ok, "M2: the re-queued release was refused");
        assertEq(hub.reserve(), 10_000e18);
    }

    function test_G2_onlyReserveKindsOfThisHubCarryAMark() public {
        stable.mint(address(stable), 200_000e18);
        stable.pay(10_000e18);
        uint256 a = _queue(abi.encode(uint8(0x00), uint128(2_000_000e18))); // SET_TOTAL_CAP: no reserve leg
        assertEq(hub.reserveLowOf(a), 0);
        assertEq(hub.reserveLowOf(a + 1), 0, "an id never queued");
        uint256 b = _queue(abi.encode(uint8(0x03), uint256(4_000e18)));
        assertEq(hub.reserveLowOf(b), 10_000e18);
        assertEq(hub.reserveLowOf(a), 0, "M3: another operation's queue wrote this one's record");
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        (bool ok,) = _execute(b);
        assertTrue(ok);
        assertEq(hub.reserve(), 6_000e18);
        assertEq(hub.reserveLowOf(b), 0, "M3: the executed operation's record stands");
        // the same payload again: judged on the reserve at ITS queue (6k), and the mark follows the outflow since
        uint256 c = _queue(abi.encode(uint8(0x03), uint256(4_000e18)));
        assertEq(hub.reserveLowOf(c), 6_000e18);
        stable.report(3_000e18); // 3k of the reserve leaves: 3k < the 4k asked
        assertEq(hub.reserveLowOf(c), 3_000e18);
        stable.pay(3_000e18); // an inflow after the queue never counts
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        (ok,) = _execute(c);
        assertFalse(ok, "M3: released more than the reserve its own queue saw less the outflow since");
    }

    /// M4. The property on both reserve kinds, against a model kept in the test: `low` = reserve at the queue less every
    /// outflow since, floored at 0. Steps: an inflow (payReserve) or a covered loss (reportLoss, paid then repaid so no bad
    /// stands: a standing loss refuses a release for its own reason, P11).
    function testFuzz_G2_reserveKindJudgedAtItsQueueLessOutflow(uint256 seed, bool isRelease, uint8 steps) public {
        stable.mint(address(stable), 250_000e18);
        uint256 r0 = 1e18 + uint256(keccak256(abi.encode(seed, "r0"))) % 60_000e18;
        stable.pay(r0);
        uint256 ask = 1e18 + uint256(keccak256(abi.encode(seed, "ask"))) % r0; // a release of `ask` / a raise needing `ask` of reserve
        bytes memory p = isRelease ? abi.encode(uint8(0x03), ask) : abi.encode(uint8(0x01), uint128(FLOOR + ask * MULT));
        uint256 id = _queue(p);
        uint256 low = r0;
        assertEq(hub.reserveLowOf(id), low);
        steps = uint8(bound(steps, 0, 8));
        for (uint256 i; i < steps; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            if (r & 1 == 0) {
                stable.pay(1 + (r >> 8) % 20_000e18);
            } else {
                uint256 have = hub.reserve();
                if (have == 0) continue;
                uint256 out = 1 + (r >> 8) % have; // covered in full by the reserve: no bad stands
                stable.report(out);
                low = low > out ? low - out : 0;
            }
            assertEq(hub.reserveLowOf(id), low, "the mark is not the reserve at the queue less the outflow since");
        }
        uint256 nowR = hub.reserve();
        uint256 judged = low < nowR ? low : nowR;
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        (bool ok, bytes memory ret) = _execute(id);
        // release: amount <= judged and the exotic cap in force (FLOOR) keeps its ceiling (always: cap == floor).
        // raise: cap <= floor + judged x multiple.
        bool want = ask <= judged;
        assertEq(ok, want, "the execute did not follow the reserve at its queue less every outflow since");
        if (!ok) assertEq(bytes4(ret), MinterHub.BadConfig.selector);
    }
}
