// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {GovernedByKind} from "../../src/GovernedByKind.sol";

contract KindBox is GovernedByKind {
    mapping(uint8 => uint256) public value;

    constructor(address g) GovernedByKind(g) {}

    function _validate(bytes memory payload) internal pure override {
        (uint8 k,) = abi.decode(payload, (uint8, uint256));
        require(k < 8, "kind");
    }

    function _apply(bytes memory payload) internal override {
        (uint8 k, uint256 v) = abi.decode(payload, (uint8, uint256));
        value[k] = v;
    }

    /// The shape of every instant act: clear the matching raise, then tighten.
    function lower(uint8 k, uint256 v) external onlyGovernor {
        _clear(k);
        if (v < value[k]) value[k] = v;
    }
}

/// PROPERTY (hub P5, P15; wave-5 bridge M1 carried to GovernedByKind): the governor's `cancel(kind)`, `cancel()` with at
/// most one proposal pending, and any instant act built on `_clear`, never revert for a state a stranger can create, and a
/// cancel drops exactly the named slot. The stranger's only power is `applyPending` of matured slots, in any order.
contract GovernedByKindCancelTest is Test {
    address gov = makeAddr("gov");
    address stranger = makeAddr("stranger");
    KindBox box;

    function setUp() public {
        box = new KindBox(gov);
    }

    /// Fuzzed: which kinds are pending, how long they waited (immature, matured, expired), which ones a stranger applies
    /// first; then the governor cancels and lowers EVERY kind. Nothing may revert, and no cancelled raise lands afterwards.
    function testFuzz_cancelAndInstantActsNeverRevert(uint8 pendingMask, uint8 applyMask, uint32 wait, uint8 cancelFirst) public {
        wait = uint32(bound(wait, 0, 20 days));
        for (uint8 k; k < 8; ++k) {
            if (pendingMask & (1 << k) != 0) {
                vm.prank(gov);
                box.propose(abi.encode(k, uint256(100 + k)));
            }
        }
        vm.warp(vm.getBlockTimestamp() + wait);
        for (uint8 k; k < 8; ++k) {
            if (applyMask & (1 << k) != 0) {
                vm.prank(stranger);
                try box.applyPending(k) {} catch {}
            }
        }
        uint256 before = box.pendingKinds();
        uint8 c = cancelFirst % 8;
        vm.prank(gov);
        box.cancel(c); // must not revert, pending or not
        assertEq(box.pendingKinds(), before & ~(uint256(1) << c), "exactly the named slot is dropped");
        for (uint8 k; k < 8; ++k) {
            vm.prank(gov);
            box.lower(k, 1); // must not revert
            assertLe(box.value(k), 1);
        }
        assertEq(box.pendingKinds(), 0);
        assertEq(box.locked(), 0);
        vm.warp(vm.getBlockTimestamp() + 3 days);
        for (uint8 k; k < 8; ++k) {
            vm.prank(stranger);
            vm.expectRevert(GovernedByKind.NothingPending.selector);
            box.applyPending(k);
            assertLe(box.value(k), 1, "no raise outlives the lower");
        }
    }

    /// The incident batch [cancel(kind), lower] sent while a stranger front-runs it by applying the matured raise.
    function test_strangerApplyThenGovernorCancel() public {
        vm.prank(gov);
        box.propose(abi.encode(uint8(2), uint256(500)));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vm.prank(stranger);
        box.applyPending(2);
        vm.startPrank(gov);
        box.cancel(2);
        box.cancel(); // nothing pending at all: also quiet
        box.lower(2, 10);
        vm.stopPrank();
        assertEq(box.value(2), 10);
    }

    function test_noArgCancelStillRefusesAmbiguity() public {
        vm.startPrank(gov);
        box.propose(abi.encode(uint8(1), uint256(1)));
        box.propose(abi.encode(uint8(2), uint256(1)));
        vm.expectRevert(GovernedByKind.SeveralPending.selector);
        box.cancel();
        box.cancel(1);
        box.cancel(); // one left
        vm.stopPrank();
        assertEq(box.pendingKinds(), 0);
    }

    function test_cancelIsGovernorOnly() public {
        vm.prank(stranger);
        vm.expectRevert(GovernedByKind.NotGovernor.selector);
        box.cancel(3);
        vm.prank(stranger);
        vm.expectRevert(GovernedByKind.NotGovernor.selector);
        box.cancel();
    }
}
