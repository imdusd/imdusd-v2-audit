// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Timelock} from "../../src/gov/Timelock.sol";
import {TlBox} from "../unit/Timelock.t.sol";

/// @dev Every actor against one Timelock and two governed boxes, with a ghost model of each operation's life.
contract TimelockHandler is Test {
    Timelock public tl;
    TlBox[2] public boxes;
    address public gov;

    struct Ghost {
        address target;
        uint256 eta;
        uint256 value;
        uint8 kind;
        bool executed;
        bool withdrawn; // cancel(id), or a cancelAll(target) after its queue
    }

    mapping(uint256 => Ghost) public ghost;
    uint256 public violations;
    string public last;
    uint256 public queues;
    uint256 public executes;
    uint256 public refusedExecutes;
    uint256 public cancels;
    uint256 public cancelAlls;
    uint256 public strangerCalls;
    uint256 public liveAfterCancelAll;

    constructor(Timelock tl_, TlBox a, TlBox b, address gov_) {
        (tl, gov) = (tl_, gov_);
        boxes = [a, b];
    }

    function _bad(string memory why) internal {
        ++violations;
        last = why;
    }

    function queue(uint256 b, uint8 kind, uint256 v) external {
        TlBox box = boxes[b % 2];
        kind = uint8(bound(kind, 0, 3));
        v = bound(v, 1, 1e18);
        vm.prank(gov);
        uint256 id = tl.queue(address(box), abi.encode(kind, v));
        if (id != tl.count() || ghost[id].target != address(0)) _bad("ids are not fresh and sequential");
        ghost[id] = Ghost(address(box), vm.getBlockTimestamp() + 48 hours, v, kind, false, false);
        ++queues;
    }

    function execute(uint256 pick) external {
        uint256 n = tl.count();
        if (n == 0) return;
        uint256 id = 1 + pick % n;
        if ((pick >> 128) % 2 == 0) {
            // half the time the Safe goes for an operation that can land (a random id rarely can)
            uint256 nowT = vm.getBlockTimestamp();
            for (uint256 j = 1; j <= n; ++j) {
                Ghost storage c = ghost[j];
                if (!c.executed && !c.withdrawn && nowT >= c.eta && nowT <= c.eta + 7 days) {
                    id = j;
                    break;
                }
            }
        }
        Ghost storage g = ghost[id];
        uint256 before = TlBox(g.target).applied();
        vm.prank(gov);
        (bool ok,) = address(tl).call(abi.encodeCall(Timelock.execute, (id)));
        uint256 t = vm.getBlockTimestamp();
        bool may = !g.executed && !g.withdrawn && t >= g.eta && t <= g.eta + 7 days;
        if (ok && !may) _bad("T1: executed early, late, withdrawn or twice");
        if (!ok && may) _bad("a live matured operation was refused");
        if (ok) {
            if (TlBox(g.target).applied() != before + 1 || TlBox(g.target).value(g.kind) != g.value) _bad("the payload did not land as queued");
            g.executed = true;
            ++executes;
        } else {
            if (TlBox(g.target).applied() != before) _bad("a refused execute changed the target");
            ++refusedExecutes;
        }
    }

    function cancel(uint256 pick) external {
        uint256 id = pick % (tl.count() + 3); // also ids never queued and 0
        vm.prank(gov);
        (bool ok,) = address(tl).call(abi.encodeCall(Timelock.cancel, (id)));
        if (!ok) _bad("T3: cancel reverted");
        if (ghost[id].target != address(0)) ghost[id].withdrawn = true;
        ++cancels;
    }

    function cancelAll(uint256 b) external {
        address target = b % 3 == 2 ? address(uint160(b)) : address(boxes[b % 2]);
        vm.prank(gov);
        (bool ok,) = address(tl).call(abi.encodeCall(Timelock.cancelAll, (target)));
        if (!ok) _bad("T3: cancelAll reverted");
        uint256 n = tl.count();
        for (uint256 id = 1; id <= n; ++id) if (ghost[id].target == target) ghost[id].withdrawn = true;
        ++cancelAlls;
    }

    /// @dev T3's second half in one action: an operation queued after a cancelAll is live and lands.
    function cancelAllThenQueue(uint256 b, uint256 v) external {
        this.cancelAll(b % 2);
        this.queue(b, 0, v);
        uint256 id = tl.count();
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vm.prank(gov);
        (bool ok,) = address(tl).call(abi.encodeCall(Timelock.execute, (id)));
        if (!ok) _bad("T3: an operation queued after cancelAll did not land");
        else {
            ghost[id].executed = true;
            ++liveAfterCancelAll;
        }
    }

    function stranger(address who, uint256 pick, uint256 v) external {
        if (who == gov || who == address(tl)) return;
        TlBox box = boxes[pick % 2];
        uint256 applied = boxes[0].applied() + boxes[1].applied();
        uint256 count = tl.count();
        bytes memory p = abi.encode(uint8(0), bound(v, 1, 1e18));
        bytes[6] memory calls = [
            abi.encodeCall(Timelock.queue, (address(box), p)),
            abi.encodeCall(Timelock.execute, (1 + pick % (count + 1))),
            abi.encodeCall(Timelock.cancel, (1 + pick % (count + 1))),
            abi.encodeCall(Timelock.cancelAll, (address(box))),
            abi.encodeCall(box.onQueue, (1, p)),
            abi.encodeCall(box.execute, (1, p))
        ];
        for (uint256 i; i < 6; ++i) {
            vm.prank(who);
            (bool ok,) = (i < 4 ? address(tl) : address(box)).call(calls[i]);
            if (ok) _bad("T2/T5: a stranger's call landed");
        }
        if (tl.count() != count || boxes[0].applied() + boxes[1].applied() != applied) _bad("a stranger changed something");
        ++strangerCalls;
    }

    function warp(uint256 dt) external {
        dt = dt % 5 == 0 ? bound(dt, 1, 10 days) : bound(dt, 1, 30 hours);
        vm.warp(vm.getBlockTimestamp() + dt);
    }

    /// @dev The whole model against the Timelock's own views.
    function check() external {
        uint256 n = tl.count();
        uint256 t = vm.getBlockTimestamp();
        for (uint256 id = 1; id <= n; ++id) {
            Ghost storage g = ghost[id];
            (,,, bool live) = tl.operation(id);
            bool want = !g.executed && !g.withdrawn && t <= g.eta + 7 days;
            if (live != want) _bad("operation(id).live disagrees with the model");
        }
    }
}

/// @notice The structure pass: the Timelock's properties T1-T5 (test/unit/Timelock.t.sol) under every order of every actor.
contract TimelockInvariantsTest is Test {
    TimelockHandler h;

    function setUp() public {
        vm.warp(1_800_000_000);
        address gov = makeAddr("safe");
        Timelock tl = new Timelock(gov);
        h = new TimelockHandler(tl, new TlBox(address(tl)), new TlBox(address(tl)), gov);
        targetContract(address(h));
        bytes4[] memory sel = new bytes4[](7);
        sel[0] = h.queue.selector;
        sel[1] = h.execute.selector;
        sel[2] = h.cancel.selector;
        sel[3] = h.cancelAll.selector;
        sel[4] = h.cancelAllThenQueue.selector;
        sel[5] = h.stranger.selector;
        sel[6] = h.warp.selector;
        targetSelector(FuzzSelector(address(h), sel));
    }

    function invariant_T1toT5() public {
        h.check();
        assertEq(h.violations(), 0, h.last());
    }

    /// The campaign is not hollow: a fixed walk reaches every action, executes and refuses.
    function test_theWalkReachesEveryAction() public {
        vm.pauseGasMetering(); // 900 actions, each against the ghost model
        for (uint256 k; k < 900; ++k) {
            uint256 r = uint256(keccak256(abi.encode("tl", k)));
            uint256 a = r % 9;
            if (a <= 1) h.queue(r >> 8, uint8(r >> 16), r >> 24);
            else if (a <= 3) h.execute(r >> 8);
            else if (a == 4 && (r >> 8) % 3 == 0) h.cancel(r >> 16);
            else if (a == 5 && (r >> 8) % 4 == 0) h.cancelAll(r >> 16);
            else if (a == 6 && (r >> 8) % 4 == 0) h.cancelAllThenQueue(r >> 16, r >> 24);
            else if (a == 7) h.stranger(address(uint160(r >> 8)), r >> 16, r >> 24);
            else h.warp(r >> 8);
            if (k % 30 == 0) h.check();
        }
        h.check();
        assertEq(h.violations(), 0, h.last());
        assertGt(h.queues(), 50, "queues");
        assertGt(h.executes(), 10, "executes");
        assertGt(h.refusedExecutes(), 10, "refused executes");
        assertGt(h.cancels(), 20, "cancels");
        assertGt(h.cancelAlls(), 5, "cancelAlls");
        assertGt(h.liveAfterCancelAll(), 3, "queued after a cancelAll and landed");
        assertGt(h.strangerCalls(), 20, "strangers");
    }
}
