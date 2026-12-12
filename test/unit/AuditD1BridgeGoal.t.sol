// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import {W5Bridge} from "../utils/W5Bridge.sol";
import {MockLzEndpoint, MockMessageLib} from "../utils/MockLzEndpoint.sol";
import {MarketCalendar2} from "../../src/stocks/MarketCalendar2.sol";
import {Governed} from "../../src/Governed.sol";
import {ImdBridge} from "../../src/bridge/ImdBridge.sol";
import {Gov} from "../utils/Gov.sol";
import {Timelock} from "../../src/gov/Timelock.sol";

/// @notice Goal audit, the bridge fixes. The goal proofs as regressions (failed before the fix)
/// and a stateful fuzz of the property they share.
/// P1 (BIA): no stranger's transaction (lzReceive of a verified packet, the DVNs verifying over a nonce, applying a matured
///    proposal (the Safe's own library move included: W8-D1), a claim) makes the Safe's incident or re-proposal
///    batch revert: the Safe's safety act lands in every order.
/// GTP-2 (stated, by design): pause(eid) / closeDay(d) drop the whole one-slot proposal.

/// Safe MultiSend stand-in (etched at the governor address): all calls or none.
contract GoalBatcher {
    function exec(address t, bytes[] calldata calls) external {
        for (uint256 i; i < calls.length; ++i) {
            (address to_, bytes memory data_) = Gov.route(t, calls[i]);
            (bool ok, bytes memory r) = to_.call(data_);
            if (!ok) assembly { revert(add(r, 32), mload(r)) }
        }
    }
}

contract AuditD1BridgeGoalTest is W5Bridge {
    function setUp() public {
        _setUpW5();
        vm.etch(safe, address(new GoalBatcher()).code); // Safe MultiSend: all or nothing
    }

    function _run(bytes[] memory c) internal returns (bool ok) {
        (ok,) = safe.call(abi.encodeCall(GoalBatcher.exec, (address(rh), c)));
    }

    function _p(bytes memory payload) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("propose(bytes)", payload);
    }

    function _c2(bytes memory a, bytes memory b) internal pure returns (bytes[] memory c) {
        c = new bytes[](2);
        (c[0], c[1]) = (a, b);
    }

    function _c3(bytes memory a, bytes memory b, bytes memory d) internal pure returns (bytes[] memory c) {
        c = new bytes[](3);
        (c[0], c[1], c[2]) = (a, b, d);
    }

    // ---------------------------------------------------------------- BIA-F2 (proof 0034)

    /// [pause, cancelAll, queue(BATCH[RESET_BREAKER, UNPAUSE])] after the matured original landed (`front`: the Safe executed
    /// it; a stranger cannot, asserted), at any second of its window; `retrip`: the forged stream then trips the reopened path
    /// again before the Safe's batch. Nothing runs on the paused path; the batch's own reset lands 48 h later.
    function testFuzz_F2_resetReproposalLands(uint256 late, bool front, bool retrip) public {
        (uint256 i,) = _forgeRun(B + 1e18); // queues past B: trips
        assertTrue(_tripped());
        vm.startPrank(safe);
        rh.pause(HOME);
        rh.cancelClaim(HOME, _claimKey(homeEp, i));
        bytes memory reset = _b(abi.encode(uint8(14), HOME), abi.encode(uint8(5), HOME));
        Gov.tlOf(address(rh)).queue(address(rh), reset);
        vm.stopPrank();
        _warp(48 hours + bound(late, 0, 7 days));
        uint256 stock = _forge(9_000e18); // forged stockpile verified while closed
        Gov.strangerCannotExec(address(rh), 6); // BATCH
        bool again = front && retrip;
        if (front) {
            Gov.exec(address(rh)); // the Safe
            if (retrip) {
                _warp(1 days);
                _forgeRun(B + 1e18);
                assertTrue(_tripped());
            }
        }
        uint256 before = rhTok.balanceOf(attacker);
        assertTrue(_run(_c3(abi.encodeCall(rh.pause, (HOME)), abi.encodeWithSignature("cancel()"), _p(reset))), "P1: reverted");
        assertTrue(rh.paused(HOME), "the Safe's pause landed");
        assertEq(_tripped(), !front || again);
        _warp(1 days);
        assertFalse(homeEp.deliver(stock), "stockpile refused on the paused path");
        assertEq(rhTok.balanceOf(attacker), before);
        _warp(48 hours);
        Gov.exec(address(rh));
        assertFalse(_tripped());
    }

    /// [voidPayload(h2), cancel, propose(UNVOID(h1))]; a stranger applied the matured UNVOID(h1) in front.
    function test_F2_unvoidReproposalLands() public {
        uint256 p1 = _forge(5_000e18);
        bytes32 h1 = homeEp.payloadHashOf(p1);
        vm.prank(safe);
        rh.voidPayload(h1);
        vm.prank(safe);
        Gov.tlOf(address(rh)).queue(address(rh), abi.encode(uint8(11), h1));
        _warp(48 hours);
        uint256 p2 = _forge(5_000e18);
        bytes32 h2 = homeEp.payloadHashOf(p2);
        Gov.exec(address(rh)); // stranger
        assertTrue(
            _run(_c3(abi.encodeCall(rh.voidPayload, (h2)), abi.encodeWithSignature("cancel()"), _p(abi.encode(uint8(11), h1)))),
            "P1: reverted"
        );
        assertTrue(rh.voided(h2), "the Safe's void landed");
        assertFalse(homeEp.deliver(p2), "voided payload refused");
        _warp(48 hours);
        Gov.exec(address(rh)); // the repeated UNVOID(h1) applies as a no-op
        assertFalse(rh.voided(h1));
    }

    // ---------------------------------------------------------------- GTP-2 (proof 0045 GovC3): STATED, by design

    /// pause(HOME) drops a BATCH holding UNPAUSE(HOME) WHOLE, other paths' items included (the Safe re-proposes them).
    function test_GTP2_pauseDropsTheWholeBatch() public {
        Gov.clear(address(rh));
        vm.prank(safe);
        rh.pause(HOME);
        bytes[] memory items = new bytes[](2);
        items[0] = abi.encode(uint8(7), uint32(30184), uint256(5)); // SET_FEE on another path
        items[1] = abi.encode(uint8(5), HOME);
        _proposeRh(abi.encode(uint8(6), items));
        _warp(48 hours);
        Gov.clear(address(rh));
        vm.prank(safe);
        rh.pause(HOME);
        assertEq(Gov.eta(address(rh)), 0, "the whole proposal dropped");
        vm.expectRevert(Timelock.NothingPending.selector);
        Gov.exec(address(rh));
        assertEq(rh.feeBps(30184), 0);
    }

    /// closeDay(d) drops a SET_DAYS listing d whole, the other days' changes included (the operator runbook: re-propose them).
    function test_GTP2_closeDayDropsTheWholeSetDays() public {
        MarketCalendar2 cal = new MarketCalendar2(Gov.tl(safe), new uint32[](0), new uint32[](0));
        uint256 d = block.timestamp / 1 days + 3;
        while ((d + 4) % 7 == 0 || (d + 4) % 7 == 6) ++d;
        uint32[] memory l = new uint32[](2);
        (l[0], l[1]) = (uint32(d), uint32(d + 14));
        vm.prank(safe);
        Gov.tlOf(address(cal)).queue(address(cal), abi.encode(uint8(1), uint8(2), l));
        _warp(48 hours);
        Gov.clear(address(cal));
        vm.prank(safe);
        cal.closeDay(uint32(d));
        assertEq(Gov.eta(address(cal)), 0, "the whole SET_DAYS dropped");
        assertTrue(cal.dayStatus(d + 14) != 2, "day d + 14's early close re-proposed separately");
    }

    // ---------------------------------------------------------------- the class: re-proposals after a stranger's apply

    /// Every bridge re-proposal shape after a stranger applied its matured original in front, inside the Safe's
    /// [pause, cancel, propose(X)]: UNPAUSE, UNCANCEL, UNVOID, SET_FEE, UNREFUSE (RESET_BREAKER: testFuzz_F2_resetReproposalLands;
    /// a library pin: AuditW4BridgeRepinSame).
    function testFuzz_reproposalAfterAStrangerApplyLands(uint8 shape) public {
        shape = uint8(bound(shape, 0, 4));
        bytes memory x;
        if (shape == 0) {
            vm.prank(safe);
            rh.pause(HOME);
            x = abi.encode(uint8(5), HOME);
        } else if (shape == 1) {
            (uint256 i,) = _forgeRun(C + 1e18); // queued
            bytes32 key = _claimKey(homeEp, i);
            vm.prank(safe);
            rh.cancelClaim(HOME, key);
            x = abi.encode(uint8(13), HOME, key);
        } else if (shape == 2) {
            bytes32 h = homeEp.payloadHashOf(_forge(C + 1e18));
            vm.prank(safe);
            rh.voidPayload(h);
            x = abi.encode(uint8(11), h);
        } else if (shape == 3) {
            x = abi.encode(uint8(7), HOME, uint256(5));
        } else {
            uint256 f = _forge(C + 1e18);
            (uint64 n, bytes32 snd) = _origin(f);
            bytes32 hf = homeEp.payloadHashOf(f);
            vm.prank(safe);
            rh.refuse(HOME, snd, n, hf);
            x = abi.encode(uint8(12), HOME, snd, n, hf);
        }
        _proposeRh(x);
        _warp(48 hours);
        Gov.exec(address(rh)); // stranger
        assertTrue(_run(_c3(abi.encodeCall(rh.pause, (HOME)), abi.encodeWithSignature("cancel()"), _p(x))), "P1: reverted");
        assertTrue(rh.paused(HOME));
    }
}

/// The shared property as a stateful fuzz: strangers' lzReceive / DVN verifies / applies / claims interleaved with the Safe's
/// incident and re-proposal batches. Every Safe batch lands, and no packet the Safe refused (by hash, or at its nonce) runs.
contract AuditD1BridgeGoalFuzzTest is W5Bridge {
    uint256 internal rnd;
    uint256[] internal pkts;
    uint256 public safeBatches;
    uint256 public strangerRuns;
    uint256 public pinRaces;

    function setUp() public {
        _setUpW5();
        vm.etch(safe, address(new GoalBatcher()).code);
    }

    function _r(uint256 m) internal returns (uint256) {
        rnd = uint256(keccak256(abi.encode(rnd)));
        return rnd % m;
    }

    function _safe(bytes[] memory c) internal {
        (bool ok, bytes memory err) = safe.call(abi.encodeCall(GoalBatcher.exec, (address(rh), c)));
        if (!ok) {
            emit log_named_bytes("reverted with", err);
            fail();
        }
        ++safeBatches;
    }

    function _pk() internal returns (uint256) {
        return pkts[_r(pkts.length)];
    }

    /// A stranger executes packet i: if it runs, the bridge must not have been refusing it.
    function _deliver(uint256 i) internal {
        if (homeEp.isDelivered(i)) return;
        (uint64 n, bytes32 snd) = _origin(i);
        bytes32 p = homeEp.payloadHashOf(i);
        (bool refused, bool lifted) = rh.refusals(HOME, snd, n, p);
        bool voided = rh.voided(p);
        uint256 q = rh.queued();
        if (!homeEp.deliver(i)) return;
        ++strangerRuns;
        assertFalse(voided, "a voided payload ran");
        assertFalse(refused, "a refused payload ran");
        if (lifted) assertGt(rh.queued(), q, "a lifted payload minted at once");
    }

    function testFuzz_strangersNeverRevertTheSafe(uint256 seed) public {
        rnd = seed;
        bytes32 snd = _b32(address(home));
        for (uint256 k; k < 4; ++k) pkts.push(_forge((_r(4) + 1) * 4_000e18));
        for (uint256 step; step < 24; ++step) {
            uint256 op = _r(18);
            if (op >= 14) op = op == 17 ? 9 : 0; // weights: more stranger executions and reopenings
            if (op == 0) {
                _deliver(_pk());
            } else if (op == 1) {
                // the DVNs verify a fresh forgery (or junk-like payload) over a random near nonce
                uint64 n = rhEp.lazyInboundNonce(address(rh), HOME, snd) + 1 + uint64(_r(4));
                pkts.push(homeEp.forgeAt(RH, _b32(address(rh)), snd, _msg(attacker, (_r(3) + 1) * 5_000e18), n));
            } else if (op == 2) {
                _warp(_r(4 days));
                // the structure pass: a stranger can no longer land a matured operation (asserted); the Safe lands it at this
                // moment instead (the Safe may execute in any order relative to its own incident batches)
                (address to_, bytes memory data_) = Gov.route(address(rh), abi.encodeWithSignature("applyPending()"));
                (bool ok,) = to_.call(data_); // stranger
                assertFalse(ok, "a stranger executed a queued change");
                Gov.asGov(address(rh));
                (ok,) = to_.call(data_);
                if (ok) ++strangerRuns;
            } else if (op == 3) {
                _warp(_r(1 days));
                _tryClaim(_pk());
            } else if (op == 4) {
                pkts.push(_send(alice, (_r(3) + 1) * 2_000e18)); // honest traffic
            } else if (op == 5) {
                // incident: [pause, cancel, refuse(a packet at its nonce)]
                uint256 i = _pk();
                (uint64 n,) = _origin(i);
                _safe(_c3(abi.encodeCall(rh.pause, (HOME)), abi.encodeWithSignature("cancel()"), abi.encodeCall(rh.refuse, (HOME, snd, n, homeEp.payloadHashOf(i)))));
            } else if (op == 6) {
                // [voidPayload(h), cancel, propose(UNVOID(h'))]
                bytes32 h = homeEp.payloadHashOf(_pk());
                _safe(_c3(abi.encodeCall(rh.voidPayload, (h)), abi.encodeWithSignature("cancel()"), _pp(abi.encode(uint8(11), homeEp.payloadHashOf(_pk())))));
            } else if (op == 7) {
                // [pause, cancel, propose(BATCH[RESET_BREAKER, UNPAUSE])]
                _safe(_c3(abi.encodeCall(rh.pause, (HOME)), abi.encodeWithSignature("cancel()"), _pp(_b(abi.encode(uint8(14), HOME), abi.encode(uint8(5), HOME)))));
            } else if (op == 8) {
                // [refuse, pause, cancel, propose(UNREFUSE(another))]
                (uint256 i, uint256 j) = (_pk(), _pk());
                (uint64 n,) = _origin(i);
                (uint64 nj,) = _origin(j);
                bytes[] memory c = new bytes[](4);
                c[0] = abi.encodeCall(rh.refuse, (HOME, snd, n, homeEp.payloadHashOf(i)));
                c[1] = abi.encodeCall(rh.pause, (HOME));
                c[2] = abi.encodeWithSignature("cancel()");
                c[3] = _pp(abi.encode(uint8(12), HOME, snd, nj, homeEp.payloadHashOf(j)));
                _safe(c);
            } else if (op == 9) {
                // [cancel, propose(UNPAUSE)]: lets the path reopen (a stranger applies it 48 h later)
                _safe(_c2(abi.encodeWithSignature("cancel()"), _pp(abi.encode(uint8(5), HOME))));
                _warp(48 hours);
                (address to_, bytes memory data_) = Gov.route(address(rh), abi.encodeWithSignature("applyPending()"));
                Gov.asGov(address(rh)); // only the Safe executes (the structure pass)
                (bool ok,) = to_.call(data_);
                ok;
            } else if (op == 10) {
                // [cancelClaim, pause, cancel, propose(UNCANCEL)] on a queued packet's claim, if it has one
                bytes32 key = _claimKey(homeEp, _pk());
                (,,, uint8 st) = rh.claims(HOME, key);
                if (st == 0) continue;
                bytes[] memory c = new bytes[](4);
                c[0] = abi.encodeCall(rh.cancelClaim, (HOME, key));
                c[1] = abi.encodeCall(rh.pause, (HOME));
                c[2] = abi.encodeWithSignature("cancel()");
                c[3] = _pp(abi.encode(uint8(13), HOME, key));
                _safe(c);
            } else if (op == 12) {
                // [cancel, propose(BATCH[SET_CONFIG(new lib), pin it])]: the Safe's library move (a stranger applies it later)
                address lib = address(new MockMessageLib());
                bytes memory move = _r(2) == 0
                    ? _b(_sendCfg(lib, HOME, 0x1000), _pinSend(HOME, lib))
                    : _b(_recvCfg(lib, HOME, 0x1000), _pinRecv(HOME, lib, 0));
                _safe(_c2(abi.encodeWithSignature("cancel()"), _pp(move)));
            } else if (op == 13) {
                // W8-D1, converted (the structure pass): [pause, cancel, propose(SET_CONFIG on the pins the Safe
                // read)]. The pin is a plain check at queue again: the pins move only by the Safe's own execute, so half the
                // time a stranger TRIES to land a matured operation in front (refused: the pins the Safe read still stand).
                uint160 base = uint160(0x2000 + _r(8) * 0x10);
                bytes memory fix = _b(_sendCfg(rh.sendLibrary(HOME), HOME, base), _recvCfg(rh.receiveLibrary(HOME), HOME, base));
                if (_r(2) == 0) {
                    (address s0, address r0) = (rh.sendLibrary(HOME), rh.receiveLibrary(HOME));
                    _warp(48 hours);
                    bool matured = Gov.idOf(address(rh)) != 0;
                    (address to_, bytes memory data_) = Gov.route(address(rh), abi.encodeWithSignature("applyPending()"));
                    vm.prank(attacker);
                    (bool ok,) = to_.call(data_);
                    assertFalse(ok, "a stranger executed a queued change");
                    assertTrue(rh.sendLibrary(HOME) == s0 && rh.receiveLibrary(HOME) == r0, "a stranger moved the pins");
                    if (matured) ++pinRaces;
                }
                _safe(_c3(abi.encodeCall(rh.pause, (HOME)), abi.encodeWithSignature("cancel()"), _pp(fix)));
            } else {
                // the Safe trips the breaker / tightens (instant), the DVNs re-verify a packet
                if (_r(2) == 0) _safe(_c2(abi.encodeCall(rh.tripBreaker, (HOME)), abi.encodeWithSignature("cancel()")));
                else homeEp.reverify(_pk());
            }
        }
    }

    function _pp(bytes memory payload) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("propose(bytes)", payload);
    }

    function _c2(bytes memory a, bytes memory b) internal pure returns (bytes[] memory c) {
        c = new bytes[](2);
        (c[0], c[1]) = (a, b);
    }

    function _c3(bytes memory a, bytes memory b, bytes memory d) internal pure returns (bytes[] memory c) {
        c = new bytes[](3);
        (c[0], c[1], c[2]) = (a, b, d);
    }

    /// Non-hollow: one seed's run exercises Safe batches and stranger runs.
    function test_fuzzIsNotHollow() public {
        for (uint256 s = 1; s <= 8; ++s) testFuzz_strangersNeverRevertTheSafe(s);
        assertGt(safeBatches, 20, "Safe batches ran");
        assertGt(strangerRuns, 3, "stranger executions ran");
        assertGt(pinRaces, 0, "a stranger tried a matured operation in front of the Safe's config re-proposal");
    }
}
