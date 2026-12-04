// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import {W5Bridge} from "../utils/W5Bridge.sol";
import {MockLzEndpoint} from "../utils/MockLzEndpoint.sol";
import {MarketCalendar2} from "../../src/stocks/MarketCalendar2.sol";
import {Governed} from "../../src/Governed.sol";
import {W6B1EpMock, W6B1TokMock, W6B1Lib, W6B1SafeMock, W6B1CfgParam, W6B1Org} from "./AuditW6JudgeBridgeDrop.t.sol";
import {ImdBridge, IMintableBurnable, UlnConfig} from "../../src/bridge/ImdBridge.sol";
import {ILayerZeroEndpointV2} from "layerzero-v2/protocol/interfaces/ILayerZeroEndpointV2.sol";

/// @notice Goal audit, the bridge fixes. The goal proofs as regressions (failed before the fix)
/// and a stateful fuzz of the property they share.
/// P1 (BIA): no stranger's transaction (lzReceive of a verified packet, the DVNs verifying over a nonce, applying a matured
///    proposal, a claim) makes the Safe's incident or re-proposal batch revert: the Safe's safety act lands in every order.
/// C4 (hold-drop): a DROP over a hold bound to ANY hash (the replay, junk, hash 1, NIL) never lets the dropped replay run.
/// C1 (GTP-1): a BATCH that passed propose does not revert at apply on its endpoint items (an earlier item already did it).
/// GTP-2 (stated, by design): pause(eid) / closeDay(d) drop the whole one-slot proposal.

/// Safe MultiSend stand-in (etched at the governor address): all calls or none.
contract GoalBatcher {
    function exec(address t, bytes[] calldata calls) external {
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory r) = t.call(calls[i]);
            if (!ok) assembly { revert(add(r, 32), mload(r)) }
        }
    }
}

contract AuditD1BridgeGoalTest is W5Bridge {
    uint8 constant SKIP = 8;
    uint8 constant NILIFY = 9;
    uint8 constant BURN = 10;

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

    // ---------------------------------------------------------------- BIA-F1 (proof 0034 BIAProp / BIALoss)

    /// [pause, propose(ENDPOINT_*)] lands whatever a stranger did in front: who 0 executes the forged packet, 1 the DVNs verify
    /// another payload over its nonce, 2 nobody; kind NILIFY / BURN / SKIP (SKIP of the next nonce, the DVNs verifying it).
    function testFuzz_F1_endpointActBatchLands(uint8 who, uint8 kind) public {
        who = uint8(bound(who, 0, 2));
        kind = uint8(bound(kind, SKIP, BURN));
        bytes32 snd = _b32(address(home));
        uint64 next = rhEp.inboundNonce(address(rh), HOME, snd) + 1;
        uint256 a = _forge(3_000e18);
        bytes memory act = kind == SKIP
            ? abi.encode(SKIP, HOME, snd, next + 1)
            : abi.encode(kind, HOME, snd, next, homeEp.payloadHashOf(a));
        if (kind == SKIP && who != 2) homeEp.forgeAt(RH, _b32(address(rh)), snd, _msg(attacker, 50e18), next + 1);
        else if (who == 0) assertTrue(homeEp.deliver(a));
        else if (who == 1) homeEp.forgeAt(RH, _b32(address(rh)), snd, _msg(attacker, 50e18), next);
        assertTrue(_run(_c2(abi.encodeCall(rh.pause, (HOME)), _p(act))), "P1: incident batch reverted by a stranger");
        assertTrue(rh.paused(HOME));
        // and the proposal applies (the endpoint decides; a refusal is a no-op), freeing the slot
        _warp(48 hours);
        rh.applyPending();
        assertEq(rh.pendingEta(), 0);
        if (kind != SKIP) assertTrue(rh.voided(homeEp.payloadHashOf(a)), "the named hash is voided here");
    }

    /// The loss the old revert allowed: forged B minted at once after the reverted batch. Now the pause lands: B never runs.
    function testFuzz_F1_noForgedMintAfterTheBatch(uint8 mode) public {
        mode = uint8(bound(mode, 0, 2));
        uint256 a = _forge(3_000e18);
        uint256 b = _forge(3_000e18);
        (uint64 na, bytes32 snd) = _origin(a);
        bytes memory nil = abi.encode(NILIFY, HOME, snd, na, homeEp.payloadHashOf(a));
        if (mode == 1) assertTrue(homeEp.deliver(a));
        if (mode == 2) homeEp.forgeAt(RH, _b32(address(rh)), snd, _msg(attacker, 50e18), na);
        uint256 before = rhTok.balanceOf(attacker);
        assertTrue(_run(_c2(abi.encodeCall(rh.pause, (HOME)), _p(nil))), "batch reverted");
        assertTrue(rh.paused(HOME));
        assertFalse(homeEp.deliver(b), "B refused on the paused path");
        assertEq(rhTok.balanceOf(attacker), before, "nothing minted after the batch");
    }

    // ---------------------------------------------------------------- BIA-F2 (proof 0034)

    /// [pause, cancel, propose(BATCH[RESET_BREAKER, UNPAUSE])] after a stranger applies the matured original in front, at any
    /// second of its window; `retrip`: the forged stream then trips the reopened path again before the Safe's batch.
    function testFuzz_F2_resetReproposalLands(uint256 late, bool front, bool retrip) public {
        (uint256 i,) = _forgeRun(B + 1e18); // queues past B: trips (trip 1)
        assertTrue(_tripped());
        vm.startPrank(safe);
        rh.pause(HOME);
        rh.cancelClaim(HOME, _claimKey(homeEp, i));
        bytes memory reset = _b(abi.encode(uint8(14), HOME, uint256(1)), abi.encode(uint8(5), HOME));
        rh.propose(reset);
        vm.stopPrank();
        _warp(48 hours + bound(late, 0, 14 days));
        uint256 stock = _forge(9_000e18); // forged stockpile verified while closed
        if (front) {
            rh.applyPending(); // stranger
            if (retrip) {
                _warp(1 days);
                _forgeRun(B + 1e18); // trip 2 on the reopened path
                assertTrue(_tripped());
            }
        }
        uint256 before = rhTok.balanceOf(attacker);
        assertTrue(_run(_c3(abi.encodeCall(rh.pause, (HOME)), abi.encodeWithSignature("cancel()"), _p(reset))), "P1: reverted");
        assertTrue(rh.paused(HOME), "the Safe's pause landed");
        _warp(1 days);
        assertFalse(homeEp.deliver(stock), "stockpile refused on the paused path");
        assertEq(rhTok.balanceOf(attacker), before);
        // a stale reset (trip 2 stands) never applies; a moot one is a no-op
        _warp(48 hours);
        if (front && retrip) {
            vm.expectRevert(ImdBridge.BadPayload.selector);
            rh.applyPending();
            assertTrue(_tripped() && rh.paused(HOME), "stale reset released nothing");
        } else {
            rh.applyPending();
        }
    }

    /// A reset names its trip at APPLICATION too: inside one BATCH an earlier SET_DELAY that lowers the breaker below the
    /// window trips the path again (trip 1); the RESET_BREAKER(0) after it, validated before the BATCH, resets nothing.
    function test_F2_resetInABatchNeverReleasesATripTheBatchMade() public {
        (, bool ok) = _forgeRun(60_000e18); // queued: window 60,000 < B
        assertTrue(ok);
        assertFalse(_tripped());
        vm.prank(safe);
        rh.pause(HOME);
        _governRh(_b(_setDelayP(C, D, 50_000e18, 0), abi.encode(uint8(14), HOME, uint256(0))));
        (,,,, bool tripped, uint32 trips) = _brk();
        assertTrue(tripped, "the trip the SET_DELAY made stands");
        assertEq(trips, 1);
    }

    /// [voidPayload(h2), cancel, propose(UNVOID(h1))]; a stranger applied the matured UNVOID(h1) in front.
    function test_F2_unvoidReproposalLands() public {
        uint256 p1 = _forge(5_000e18);
        bytes32 h1 = homeEp.payloadHashOf(p1);
        vm.prank(safe);
        rh.voidPayload(h1);
        vm.prank(safe);
        rh.propose(abi.encode(uint8(11), h1));
        _warp(48 hours);
        uint256 p2 = _forge(5_000e18);
        bytes32 h2 = homeEp.payloadHashOf(p2);
        rh.applyPending(); // stranger
        assertTrue(
            _run(_c3(abi.encodeCall(rh.voidPayload, (h2)), abi.encodeWithSignature("cancel()"), _p(abi.encode(uint8(11), h1)))),
            "P1: reverted"
        );
        assertTrue(rh.voided(h2), "the Safe's void landed");
        assertFalse(homeEp.deliver(p2), "voided payload refused");
        _warp(48 hours);
        rh.applyPending(); // the repeated UNVOID(h1) applies as a no-op
        assertFalse(rh.voided(h1));
    }

    // ---------------------------------------------------------------- GTP-1 (proof 0045 GovBridge)

    /// A BATCH naming the same endpoint act twice passed propose and reverted at apply (LZ_InvalidNonce): now the second is a
    /// no-op and the BATCH applies; the same for two NILIFYs of one nonce.
    function test_GTP1_duplicateEndpointItemsApply() public {
        vm.prank(safe);
        rh.pause(HOME);
        bytes memory skip = abi.encode(SKIP, HOME, bytes32(uint256(0xbeef)), uint64(1));
        _governRh(_b(skip, skip));
        assertEq(rhEp.lazyInboundNonce(address(rh), HOME, bytes32(uint256(0xbeef))), 1);
        uint256 a = _forge(3_000e18);
        (uint64 n, bytes32 snd) = _origin(a);
        bytes memory nil = abi.encode(NILIFY, HOME, snd, n, homeEp.payloadHashOf(a));
        _governRh(_b(nil, nil));
        assertEq(rhEp.inboundPayloadHash(address(rh), HOME, snd, n), rhEp.NIL_PAYLOAD_HASH());
    }

    function test_GTP1_control_singleSkipApplies() public {
        vm.prank(safe);
        rh.pause(HOME);
        _governRh(abi.encode(SKIP, HOME, bytes32(uint256(0xbeef)), uint64(1)));
    }

    // ---------------------------------------------------------------- GTP-2 (proof 0045 GovC3): STATED, by design

    /// pause(HOME) drops a BATCH holding UNPAUSE(HOME) WHOLE, other paths' items included (the Safe re-proposes them).
    function test_GTP2_pauseDropsTheWholeBatch() public {
        vm.prank(safe);
        rh.pause(HOME);
        bytes[] memory items = new bytes[](2);
        items[0] = abi.encode(uint8(7), uint32(30184), uint256(5)); // SET_FEE on another path
        items[1] = abi.encode(uint8(5), HOME);
        _proposeRh(abi.encode(uint8(6), items));
        _warp(48 hours);
        vm.prank(safe);
        rh.pause(HOME);
        assertEq(rh.pendingEta(), 0, "the whole proposal dropped");
        vm.expectRevert(Governed.NothingPending.selector);
        rh.applyPending();
        assertEq(rh.feeBps(30184), 0);
    }

    /// closeDay(d) drops a SET_DAYS listing d whole, the other days' changes included (the operator runbook: re-propose them).
    function test_GTP2_closeDayDropsTheWholeSetDays() public {
        MarketCalendar2 cal = new MarketCalendar2(safe, new uint32[](0), new uint32[](0));
        uint256 d = block.timestamp / 1 days + 3;
        while ((d + 4) % 7 == 0 || (d + 4) % 7 == 6) ++d;
        uint32[] memory l = new uint32[](2);
        (l[0], l[1]) = (uint32(d), uint32(d + 14));
        vm.prank(safe);
        cal.propose(abi.encode(uint8(1), uint8(2), l));
        _warp(48 hours);
        vm.prank(safe);
        cal.closeDay(uint32(d));
        assertEq(cal.pendingEta(), 0, "the whole SET_DAYS dropped");
        assertTrue(cal.dayStatus(d + 14) != 2, "day d + 14's early close re-proposed separately");
    }

    // ---------------------------------------------------------------- the class: re-proposals after a stranger's apply

    /// Every bridge re-proposal shape after a stranger applied its matured original in front, inside the Safe's
    /// [pause, cancel, propose(X)]: UNPAUSE, UNCANCEL, UNVOID, SET_FEE, DROP (RESET_BREAKER: testFuzz_F2_resetReproposalLands;
    /// a library pin: AuditW4BridgeRepinSame; ENDPOINT_*: testFuzz_F1_endpointActBatchLands).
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
            vm.prank(safe);
            rh.hold(HOME, n);
            x = abi.encode(uint8(12), HOME, snd, n, bytes32(0));
        }
        _proposeRh(x);
        _warp(48 hours);
        rh.applyPending(); // stranger
        assertTrue(_run(_c3(abi.encodeCall(rh.pause, (HOME)), abi.encodeWithSignature("cancel()"), _p(x))), "P1: reverted");
        assertTrue(rh.paused(HOME));
    }
}

/// hold-drop F1 (proof 0033 JunkDrop): DVNs store a hash with no payload (not only NIL) over their waiting replay in front
/// of the Safe's [hold, pause, propose(DROP)], and the replay back behind it. The DROP must close the nonce.
contract AuditD1BridgeGoalDropTest is Test {
    uint32 constant BASE = 30184;
    uint64 constant N = 7;
    bytes32 peer = bytes32(uint256(0xBEEF));
    W6B1EpMock ep;
    W6B1TokMock tok;
    ImdBridge br;
    W6B1SafeMock safe;
    bytes32 guid = keccak256("honest twin guid at nonce 5");
    bytes message = abi.encodePacked(bytes32(uint256(uint160(address(0xA11CE)))), uint64(100e6));

    function setUp() public {
        vm.warp(20_000 days);
        ep = new W6B1EpMock();
        tok = new W6B1TokMock();
        safe = new W6B1SafeMock();
        br = new ImdBridge(ILayerZeroEndpointV2(address(ep)), IMintableBurnable(address(tok)), address(safe), address(0x7EA));
        tok.setBridge(address(br));
        (address sl, address rl) = (address(new W6B1Lib()), address(new W6B1Lib()));
        address[] memory d = new address[](3);
        (d[0], d[1], d[2]) = (address(1), address(2), address(3));
        W6B1CfgParam[] memory sp = new W6B1CfgParam[](1);
        sp[0] = W6B1CfgParam(BASE, 2, abi.encode(UlnConfig(15, 3, 255, 0, d, new address[](0))));
        W6B1CfgParam[] memory rp = new W6B1CfgParam[](1);
        rp[0] = W6B1CfgParam(BASE, 2, abi.encode(UlnConfig(9000, 3, 255, 0, d, new address[](0))));
        bytes[] memory it = new bytes[](5);
        it[0] = abi.encode(uint8(1), BASE, peer, uint256(50_000e18), uint256(4 days), uint256(50_000e18), uint256(4 days), bytes(""));
        it[1] = abi.encode(uint8(3), BASE, sl);
        it[2] = abi.encode(uint8(4), BASE, rl, uint256(0));
        it[3] = abi.encode(uint8(2), sl, sp);
        it[4] = abi.encode(uint8(2), rl, rp);
        vm.prank(address(safe));
        br.propose(abi.encode(uint8(6), it));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        br.applyPending();
    }

    /// `front` stored by the DVNs over the replay before the batch (0: none, the hold binds the replay itself); the DROP is
    /// applied `lateApply` after its eta (the hold may have ended by then).
    function _run(bytes32 front, uint256 lateApply) internal returns (bool ran) {
        bytes32 replay = keccak256(abi.encodePacked(guid, message));
        ep.verify(N, replay); // a replay of the honest twin's payload at nonce N
        if (front != 0) ep.verify(N, front); // compromised DVNs, same block, in front of the Safe's batch
        bytes[] memory c = new bytes[](3);
        c[0] = abi.encodeWithSignature("hold(uint32,uint64)", BASE, N);
        c[1] = abi.encodeWithSignature("pause(uint32)", BASE);
        c[2] = abi.encodeWithSignature("propose(bytes)", abi.encode(uint8(12), BASE, peer, N, bytes32(0)));
        safe.multiSend(address(br), c); // the documented [hold, pause, propose(DROP)]
        ep.verify(N, replay); // the replay back behind the hold
        vm.warp(vm.getBlockTimestamp() + 48 hours + lateApply);
        vm.prank(address(0x5157));
        br.applyPending(); // anyone applies the DROP
        (bytes32 h, uint64 u) = br.holds(BASE, peer, N);
        assertEq(h, bytes32(uint256(1)), "closed");
        assertEq(u, 1, "closed");
        vm.prank(address(safe));
        br.propose(abi.encode(uint8(5), BASE)); // UNPAUSE
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        br.applyPending();
        vm.prank(address(0xF00D));
        try ep.lzReceive(address(br), W6B1Org(BASE, peer, N), guid, message) {
            ran = true;
        } catch {}
    }

    function test_nilFront_dropCloses() public {
        assertFalse(_run(bytes32(type(uint256).max), 0), "NIL");
    }

    function test_junkFront_dropCloses() public {
        assertFalse(_run(keccak256("no preimage"), 0), "junk-bound hold + DROP: the dropped replay ran at the nonce");
    }

    function test_oneFront_dropCloses() public {
        assertFalse(_run(bytes32(uint256(1)), 0), "hash-1-bound hold + DROP: the dropped replay ran at the nonce");
    }

    /// Any hash in front (or none), the DROP applied any time in its window: the replay never runs at the dropped nonce.
    function testFuzz_dropOverAnyHeldHashCloses(bytes32 front, uint256 lateApply) public {
        assertFalse(_run(front, bound(lateApply, 0, 14 days)), "the dropped replay ran");
    }
}

/// The shared property as a stateful fuzz: strangers' lzReceive / DVN verifies / applies / claims interleaved with the Safe's
/// incident and re-proposal batches. Every Safe batch lands, and no packet runs at a nonce the bridge refuses it at (held
/// early, held to another hash, dropped / closed, voided).
contract AuditD1BridgeGoalFuzzTest is W5Bridge {
    uint256 internal rnd;
    uint256[] internal pkts;
    uint256 public safeBatches;
    uint256 public strangerRuns;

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
        (bytes32 h, uint64 u) = rh.holds(HOME, snd, n);
        bool voided = rh.voided(p);
        if (!homeEp.deliver(i)) return;
        ++strangerRuns;
        assertFalse(voided, "a voided payload ran");
        if (u == 1) assertEq(h, p, "a closed or released-to-another nonce ran another payload");
        if (u == 2) assertTrue(h != p, "the dropped payload ran");
        if (u > 2) assertTrue(block.timestamp >= u && h == p, "a held payload ran early or another payload ran under a hold");
    }

    function testFuzz_strangersNeverRevertTheSafe(uint256 seed) public {
        rnd = seed;
        bytes32 snd = _b32(address(home));
        for (uint256 k; k < 4; ++k) pkts.push(_forge((_r(4) + 1) * 4_000e18));
        for (uint256 step; step < 24; ++step) {
            uint256 op = _r(16);
            if (op >= 12) op = op == 15 ? 9 : 0; // weights: more stranger executions and reopenings
            if (op == 0) {
                _deliver(_pk());
            } else if (op == 1) {
                // the DVNs verify a fresh forgery (or junk-like payload) over a random near nonce
                uint64 n = rhEp.lazyInboundNonce(address(rh), HOME, snd) + 1 + uint64(_r(4));
                pkts.push(homeEp.forgeAt(RH, _b32(address(rh)), snd, _msg(attacker, (_r(3) + 1) * 5_000e18), n));
            } else if (op == 2) {
                _warp(_r(4 days));
                (bool ok,) = address(rh).call(abi.encodeWithSignature("applyPending()")); // stranger
                ok;
            } else if (op == 3) {
                _warp(_r(1 days));
                _tryClaim(_pk());
            } else if (op == 4) {
                pkts.push(_send(alice, (_r(3) + 1) * 2_000e18)); // honest traffic
            } else if (op == 5) {
                // incident: [pause, cancel, propose(ENDPOINT_*)] on a random packet's nonce
                uint256 i = _pk();
                (uint64 n,) = _origin(i);
                uint8 kind = uint8(8 + _r(3));
                bytes memory act = kind == 8
                    ? abi.encode(kind, HOME, snd, n + uint64(_r(3)))
                    : abi.encode(kind, HOME, snd, n, homeEp.payloadHashOf(i));
                _safe(_c3(abi.encodeCall(rh.pause, (HOME)), abi.encodeWithSignature("cancel()"), _pp(act)));
            } else if (op == 6) {
                // [voidPayload(h), cancel, propose(UNVOID(h'))]
                bytes32 h = homeEp.payloadHashOf(_pk());
                _safe(_c3(abi.encodeCall(rh.voidPayload, (h)), abi.encodeWithSignature("cancel()"), _pp(abi.encode(uint8(11), homeEp.payloadHashOf(_pk())))));
            } else if (op == 7) {
                // [pause, cancel, propose(BATCH[RESET_BREAKER(trips), UNPAUSE])]
                (,,,,, uint32 trips) = _brk();
                _safe(_c3(abi.encodeCall(rh.pause, (HOME)), abi.encodeWithSignature("cancel()"), _pp(_b(abi.encode(uint8(14), HOME, uint256(trips)), abi.encode(uint8(5), HOME)))));
            } else if (op == 8) {
                // [hold, pause, cancel, propose(DROP)]
                (uint64 n,) = _origin(_pk());
                bytes[] memory c = new bytes[](4);
                c[0] = abi.encodeCall(rh.hold, (HOME, n));
                c[1] = abi.encodeCall(rh.pause, (HOME));
                c[2] = abi.encodeWithSignature("cancel()");
                c[3] = _pp(abi.encode(uint8(12), HOME, snd, n, bytes32(0)));
                _safe(c);
            } else if (op == 9) {
                // [cancel, propose(UNPAUSE)]: lets the path reopen (a stranger applies it 48 h later)
                _safe(_c2(abi.encodeWithSignature("cancel()"), _pp(abi.encode(uint8(5), HOME))));
                _warp(48 hours);
                (bool ok,) = address(rh).call(abi.encodeWithSignature("applyPending()"));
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
    }
}
