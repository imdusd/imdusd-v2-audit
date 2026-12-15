// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {RefuseBridge, RefuseBatcher} from "../utils/RefuseBridge.sol";
import {ImdBridge} from "../../src/bridge/ImdBridge.sol";
import {Governed} from "../../src/Governed.sol";
import {Timelock} from "../../src/gov/Timelock.sol";
import {Gov} from "../utils/Gov.sol";

/// @notice The bridge's refusal of a forged payload before it executes: two plain
/// booleans, voidPayload(hash) and refuse(path, sender, nonce, hash), each lifted by its own 48 h change. Properties:
///  A a payload refused either way before it executes never mints (nor queues), whatever the DVNs verify again, the path
///    closing and reopening included, until its own un-refusal;
///  B the honest packet at a nonce a refused forgery occupies still arrives;
///  C a nonce nobody verifies holds its path only until it is verified, and no account can skip, nilify, burn or clear it;
///  D a payload refused and later let through always queues: nobody gets it through the instant cap;
///  E the Safe's incident batch [cancelAll(bridge), acts] lands and takes effect whatever a stranger did in front, in any order;
///  F lifting one refusal frees nothing else.
/// The stateful form of A, D, F is test/invariant/BridgeRefuseInvariants.t.sol; the endpoint facts are proven on the real
/// EndpointV2 in test/fork/AuditW4BridgeEndpoint.t.sol.
contract BridgeRefuseTest is RefuseBridge {
    function setUp() public {
        _setUpW5();
        assertTrue(_run(_honest(100e18))); // nonce 1 executed: lazy above 0, meter started
        _warp(1 days);
    }

    uint256 internal nextForged;

    function _forged(uint64 n, uint256 amount) internal returns (P memory p) {
        p = _pay(n, bytes32(++nextForged), attacker, amount);
        assertTrue(_verify(p));
    }

    function _refuseBy(uint8 how, P memory p) internal {
        if (how % 2 == 0) _void(p);
        else _refuse(p);
    }

    function _liftP(uint8 how, P memory p) internal view returns (bytes memory) {
        return how % 2 == 0 ? _unvoidP(p) : _unrefuseP(p);
    }

    // ================================================================ A

    /// Verified before or after the refusal, over a pause, a reopening, a year, re-verified any number of times: refused.
    function testFuzz_A_refusedNeverRuns(uint8 how, bool verifiedFirst, bool paused, uint256 amount, uint256 wait) public {
        amount = bound(amount, 10e18, 40_000e18) / 1e12 * 1e12;
        uint64 n = _next();
        P memory p = _pay(n, "f", attacker, amount);
        if (paused) {
            vm.prank(safe);
            rh.pause(HOME);
        }
        if (verifiedFirst) assertTrue(_verify(p));
        _refuseBy(how, p);
        if (!verifiedFirst) assertTrue(_verify(p));
        assertFalse(_run(p), "ran refused");
        if (paused) _governRh(abi.encode(uint8(5), HOME));
        _warp(bound(wait, 0, 400 days));
        assertFalse(_run(p), "ran after the reopening");
        assertTrue(_verify(p));
        assertFalse(_run(p), "ran after a re-verification");
        assertEq(rhTok.balanceOf(attacker), 0);
        assertEq(rh.queued(), 0);
        // control: with no refusal this packet runs
        uint256 s = vm.snapshotState();
        _governRh(_liftP(how, p));
        assertTrue(_run(p), "control: runs once lifted");
        vm.revertToState(s);
    }

    /// A stockpile verified while the path is paused, each piece refused in the sweep, never mints after the reopening; the
    /// one left out of the sweep does (the control: the sweep is what stops it).
    function test_A_sweptStockpileIsDeadAfterTheReopening() public {
        vm.prank(safe);
        rh.pause(HOME);
        P[] memory stock = new P[](6);
        uint64 n0 = _next();
        for (uint64 i; i < 6; ++i) stock[i] = _forged(n0 + i, 500e18);
        _governRh(_recvCfg(rhRecvLib, HOME, 0x2000)); // the DVN fix
        for (uint256 i; i < 5; ++i) _refuseBy(uint8(i), stock[i]); // the sweep, one missed
        _governRh(abi.encode(uint8(5), HOME));
        _warp(2 days);
        for (uint256 i; i < 5; ++i) assertFalse(_run(stock[i]), "swept piece ran");
        assertEq(rhTok.balanceOf(attacker), 0);
        assertTrue(_run(stock[5]), "control: a missed piece runs");
        assertEq(rhTok.balanceOf(attacker), 500e18);
    }

    /// voidPayload is by hash everywhere: the same payload at any other nonce, and on any other path, is refused too.
    function testFuzz_A_voidHoldsAtEveryNonceAndPath(uint8 ahead, uint32 eid2, address peer2) public {
        vm.assume(eid2 != 0 && eid2 != RH && eid2 != HOME && peer2 != address(0));
        P memory p = _forged(_next(), 500e18);
        _void(p);
        uint64 n = _next();
        for (uint64 k; k < uint64(ahead % 8); ++k) _forged(n + k, 50e18); // the nonces below
        P memory q = _at(p, _next());
        assertTrue(_verify(q));
        assertFalse(_run(q), "the voided payload ran at another nonce");
        // another path of the bridge, its own peer
        _governRh(_launchBatch(rh, eid2, _b32(peer2), LIM, LIM));
        vm.prank(address(rhEp));
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.PayloadVoided.selector, _h(p)));
        rh.lzReceive(Origin(eid2, _b32(peer2), 1), p.guid, p.m, address(0), "");
    }

    /// refuse is by path, sender, nonce and hash: those four exactly (a wrong sender or path refuses nothing real).
    function test_A_refuseNamesExactlyOnePayload() public {
        P memory p = _forged(_next(), 500e18);
        vm.startPrank(safe);
        rh.refuse(HOME + 1, _sender(), p.n, _h(p));
        // wave 8b L15: the sender is no longer part of the key (a refuse under another sender refused nothing, silently,
        // while lzReceive runs only the peer): it is not in this list; test/unit/W8bL15.t.sol pins that it now refuses
        rh.refuse(HOME, _sender(), p.n + 1, _h(p));
        rh.refuse(HOME, _sender(), p.n, keccak256("another"));
        vm.stopPrank();
        uint256 s = vm.snapshotState();
        assertTrue(_run(p), "not the payload named");
        vm.revertToState(s);
        _refuse(p);
        vm.prank(address(rhEp));
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.PayloadRefused.selector, HOME, p.n, _h(p)));
        rh.lzReceive(Origin(HOME, _sender(), p.n), p.guid, p.m, address(0), "");
    }

    /// Cross-path replay (the BAD case a void cannot answer): the honest packet of another nonce runs at once, its replay never.
    function testFuzz_A_replayRefusedHonestTwinRuns(bool twinFirst, uint256 wait) public {
        P memory twin = _honest(100e18);
        P memory replay = _at(twin, twin.n + 1);
        assertTrue(_verify(replay));
        _refuse(replay);
        uint256 before = rhTok.balanceOf(alice);
        if (twinFirst) assertTrue(_run(twin));
        _warp(bound(wait, 0, 400 days));
        assertFalse(_run(replay), "the replay ran");
        if (!twinFirst) assertTrue(_run(twin));
        assertEq(rhTok.balanceOf(alice) - before, 100e18, "the twin minted at once, once");
        assertFalse(_run(replay), "the replay ran after its twin");
        // once the twin has executed, one void of the hash refuses every further replay
        _void(twin);
        P memory r2 = _at(twin, twin.n + 2);
        assertTrue(_verify(r2));
        assertFalse(_run(r2));
        assertEq(rhTok.balanceOf(alice) - before, 100e18);
    }

    // ================================================================ B

    /// The forgery took the honest packet's nonce (over it, or before it). Refused, it keeps the nonce; later nonces run; the
    /// honest packet verified over it runs, at once. Control: an executed forgery destroys it.
    function testFuzz_B_honestArrivesAtAnOccupiedNonce(uint8 how, bool laterFirst) public {
        P memory h = _honest(200e18);
        uint256 before = rhTok.balanceOf(alice);
        P memory f = _forged(h.n, 900e18); // verified over the waiting honest packet
        assertFalse(_run(h), "control: overwritten");
        uint256 s = vm.snapshotState();
        assertTrue(_run(f));
        assertFalse(_verify(h), "control: an executed forgery destroys the honest packet");
        vm.revertToState(s);

        _refuseBy(how, f);
        assertFalse(_run(f));
        if (laterFirst) {
            P memory later = _honest(50e18);
            assertTrue(_run(later), "a refused nonce blocked a later one");
            assertGt(rhEp.lazyInboundNonce(address(rh), HOME, _sender()), h.n);
            before += 50e18;
        }
        assertTrue(_verify(h), "the nonce is kept: the honest DVNs verify over the forgery");
        assertTrue(_run(h), "the honest packet runs");
        assertEq(rhTok.balanceOf(alice), before + 200e18, "at once: it was never refused");
        assertFalse(_verify(f), "the nonce is spent: the forgery can never come back");
    }

    /// A refusal does not close the nonce: any other payload there runs; one more forgery needs its own refusal.
    function test_B_refusalDoesNotCloseTheNonce() public {
        uint64 n = _next();
        P memory f = _forged(n, 900e18);
        _refuse(f);
        P memory h = _pay(n, "honest", alice, 70e18);
        assertTrue(_verify(h));
        assertTrue(_run(h));
    }

    // ================================================================ C

    /// A nonce nobody verified blocks the ones after it, and only until somebody's verification lands.
    function test_C_unverifiedNonceHoldsThePathUntilItIsVerified() public {
        uint64 n = _next();
        P memory missing = _pay(n, "dead dvn", alice, 100e18);
        P memory after_ = _pay(n + 1, "after", alice, 60e18);
        assertTrue(_verify(after_));
        assertFalse(_run(after_), "EndpointV2 runs nothing past an unverified nonce");
        assertTrue(_verify(missing)); // late, or by the DVN set a 48 h SET_CONFIG named
        assertTrue(_run(after_));
        assertTrue(_run(missing));
    }

    /// The bridge has no route to the endpoint's channel acts nor to a delegate: none of their selectors is in its code, so
    /// EndpointV2 (which allows the OApp and its delegate alone) lets nobody call them.
    function test_C_bridgeCannotReachTheChannelActs() public view {
        bytes4[5] memory sel = [
            bytes4(keccak256("skip(address,uint32,bytes32,uint64)")),
            bytes4(keccak256("nilify(address,uint32,bytes32,uint64,bytes32)")),
            bytes4(keccak256("burn(address,uint32,bytes32,uint64,bytes32)")),
            bytes4(keccak256("clear(address,(uint32,bytes32,uint64),bytes32,bytes)")),
            bytes4(keccak256("setDelegate(address)"))
        ];
        assertEq(sel[0], bytes4(0xd70b8902));
        for (uint256 i; i < 5; ++i) assertFalse(_codeHas(sel[i]), "a channel act's selector in the bridge's code");
        assertTrue(_codeHas(bytes4(keccak256("setReceiveLibrary(address,uint32,address,uint256)"))), "control: the scan finds one");
    }

    function _codeHas(bytes4 s) internal view returns (bool) {
        bytes memory c = address(rh).code;
        for (uint256 i; i + 4 <= c.length; ++i) {
            bytes32 w;
            assembly ("memory-safe") {
                w := mload(add(add(c, 32), i))
            }
            if (bytes4(w) == s) return true;
        }
        return false;
    }

    // ================================================================ D

    /// Refused either way (or both, or twice), lifted, with the whole instant cap free: it queues, for D, and is cancellable.
    function testFuzz_D_liftedAlwaysQueues(uint8 how, bool both, bool twice, uint256 amount, uint256 wait, address who) public {
        amount = bound(amount, 10e18, C) / 1e12 * 1e12;
        how %= 2;
        P memory p = _forged(_next(), amount);
        for (uint256 k; k < (twice ? 2 : 1); ++k) {
            _refuseBy(how, p);
            if (both) _refuseBy(how + 1, p);
            assertFalse(_run(p));
            _governRh(_liftP(how, p));
            if (both) {
                assertFalse(_run(p), "one of two refusals still stands");
                _governRh(_liftP(how + 1, p));
            }
        }
        _warp(bound(wait, 0, 30 days));
        assertGe(rh.availableInstant(HOME), amount, "the instant cap has room");
        assertTrue(_verify(p));
        vm.prank(who);
        assertTrue(_run(p));
        assertEq(rhTok.balanceOf(attacker), 0, "a payload once refused minted at once");
        assertEq(rh.queued(), amount);
        bytes32 k2 = _key(p.n);
        vm.expectRevert();
        rh.claim(HOME, k2);
        _warp(D);
        rh.claim(HOME, k2);
        assertEq(rhTok.balanceOf(attacker), amount);
    }

    /// The flag is by what was refused: after UNVOID every replay of that payload queues too; after UNREFUSE only that nonce's.
    function test_D_lateReplaysOfAnUnvoidedPayloadQueue() public {
        P memory p = _forged(_next(), 100e18);
        _void(p);
        _governRh(_unvoidP(p));
        P memory q = _at(p, p.n + 1);
        assertTrue(_verify(q));
        assertTrue(_run(q));
        assertEq(rhTok.balanceOf(attacker), 0, "a replay of an unvoided payload minted at once");
        assertEq(rh.queued(), 100e18);
    }

    /// An un-refusal of a payload never refused frees nothing and only makes it queue (never looser).
    function test_D_unneededUnrefusalOnlyTightens() public {
        P memory p = _forged(_next(), 100e18);
        _governRh(_unrefuseP(p));
        _warp(1 days);
        assertTrue(_run(p));
        assertEq(rhTok.balanceOf(attacker), 0);
        assertEq(rh.queued(), 100e18);
    }

    // ================================================================ E

    /// The incident batch about a packet: cancelAll first, the acts in any order. In front of it a stranger runs the packet,
    /// claims, re-verifies it, or tries to land the queued loosening. Always lands; always the same end: path shut, breaker
    /// tripped, the payload refused both ways, its claim (if it queued) dead, every queued loosening dead.
    function testFuzz_E_incidentBatchLands(uint256 order, uint8 front, bool big) public {
        P memory p = _forged(_next(), big ? C + 5_000e18 : 500e18);
        // two loosenings wait, matured: the un-refusal of this very payload, and an UNPAUSE
        _proposeRh(_unvoidP(p));
        _proposeRh(_unrefuseP(p));
        _proposeRh(abi.encode(uint8(5), HOME));
        _warp(48 hours);
        front = front % 5;
        if (front >= 1) _run(p);
        if (front >= 2) {
            _warp(D);
            _tryClaimN(p.n);
        }
        if (front >= 3) _verify(p);
        if (front == 4) Gov.strangerCannotExec(address(rh), 11);

        vm.etch(safe, address(new RefuseBatcher()).code);
        address[] memory to = new address[](7);
        bytes[] memory c = new bytes[](7);
        for (uint256 i; i < 7; ++i) to[i] = address(rh);
        to[0] = _tl();
        c[0] = abi.encodeCall(Timelock.cancelAll, (address(rh)));
        c[1] = abi.encodeCall(rh.pause, (HOME));
        c[2] = abi.encodeCall(rh.voidPayload, (_h(p)));
        c[3] = abi.encodeCall(rh.refuse, (HOME, _sender(), p.n, _h(p)));
        c[4] = abi.encodeCall(rh.cancelClaim, (HOME, _key(p.n)));
        c[5] = abi.encodeCall(rh.tripBreaker, (HOME));
        c[6] = abi.encodeCall(rh.tighten, (HOME, 0, 0, 0, uint40(vm.getBlockTimestamp())));
        for (uint256 i = 6; i > 0; --i) { // any order, the cancelAll included
            uint256 j = order % (i + 1);
            order = uint256(keccak256(abi.encode(order)));
            (c[i], c[j], to[i], to[j]) = (c[j], c[i], to[j], to[i]);
        }
        (bool ok,) = safe.call(abi.encodeCall(RefuseBatcher.exec, (to, c)));
        assertTrue(ok, "the Safe's incident batch reverted");
        assertTrue(rh.paused(HOME));
        assertTrue(_tripped());
        assertTrue(rh.voided(_h(p)));
        (bool r,) = _refused(p);
        assertTrue(r);
        assertEq(Gov.countOf(address(rh)), 0, "a queued loosening survived");
        uint256 b = rhTok.balanceOf(attacker);
        _warp(30 days);
        assertFalse(_run(p));
        assertFalse(_tryClaimN(p.n), "the claim ran");
        assertEq(rhTok.balanceOf(attacker), b, "nothing after the batch");
        for (uint256 id = 1; id <= Timelock(_tl()).count(); ++id) {
            vm.prank(safe);
            (bool x,) = _tl().call(abi.encodeCall(Timelock.execute, (id)));
            assertFalse(x, "a loosening queued before the batch landed after it");
        }
    }

    function _tryClaimN(uint64 n) internal returns (bool ok) {
        (ok,) = address(rh).call(abi.encodeCall(rh.claim, (HOME, _key(n))));
    }

    /// Only the Safe refuses, and only through 48 h does it let go; each act is idempotent and reads nothing.
    function test_E_authority() public {
        P memory p = _forged(_next(), 500e18);
        vm.startPrank(attacker);
        vm.expectRevert(Governed.NotGovernor.selector);
        rh.refuse(HOME, bytes32(0), 1, bytes32(0));
        vm.expectRevert(Governed.NotGovernor.selector);
        rh.voidPayload(bytes32(0));
        vm.stopPrank();
        vm.expectEmit(address(rh));
        emit ImdBridge.Refused(HOME, _sender(), p.n, _h(p));
        _refuse(p);
        vm.expectEmit(address(rh));
        emit ImdBridge.Voided(_h(p));
        _void(p);
        _refuse(p);
        _void(p);
        address tl = _tl();
        bytes memory un = _unrefuseP(p);
        vm.prank(attacker);
        vm.expectRevert(Timelock.NotGovernor.selector);
        Timelock(tl).queue(address(rh), un);
        vm.prank(safe);
        uint256 id = Timelock(tl).queue(address(rh), un);
        _warp(48 hours - 1);
        vm.prank(safe);
        vm.expectRevert();
        Timelock(tl).execute(id);
        _warp(1);
        vm.prank(safe);
        Timelock(tl).execute(id);
        (bool r, bool lifted) = _refused(p);
        assertTrue(!r && lifted);
    }

    /// A malformed un-refusal (a short payload) is refused when queued, not 48 h later with the rest of its BATCH; the kinds
    /// of the removed acts (8 SKIP, 9 NILIFY, 10 BURN) are refused.
    function test_E_malformedAndRemovedKindsRefusedAtQueue() public {
        address tl = _tl();
        bytes[5] memory bad = [
            abi.encode(uint8(11)),
            abi.encode(uint8(12), HOME, bytes32(uint256(1)), uint64(1)),
            abi.encode(uint8(8), HOME, _sender(), uint64(1)),
            abi.encode(uint8(9), HOME, _sender(), uint64(1), bytes32(0)),
            abi.encode(uint8(10), HOME, _sender(), uint64(1), bytes32(0))
        ];
        vm.startPrank(safe);
        rh.pause(HOME);
        for (uint256 i; i < 5; ++i) {
            (bool ok,) = tl.call(abi.encodeCall(Timelock.queue, (address(rh), bad[i])));
            assertFalse(ok, "accepted at queue");
        }
        vm.stopPrank();
    }

    // ================================================================ F

    /// Four refusals over two nonces of one payload and one other payload: lift any subset, in one BATCH; exactly what has no
    /// refusal left runs.
    function testFuzz_F_liftFreesOnlyItsOwn(uint8 which) public {
        which = uint8(bound(which, 1, 15));
        uint64 n = _next();
        P memory a = _forged(n, 100e18);
        P memory a2 = _at(a, n + 1); // the same payload at another nonce
        assertTrue(_verify(a2));
        P memory b = _forged(n + 2, 100e18);
        _void(a);
        _refuse(a);
        _refuse(a2);
        _refuse(b);
        uint256 k;
        bytes[] memory items = new bytes[](4);
        if (which & 1 != 0) items[k++] = _unvoidP(a);
        if (which & 2 != 0) items[k++] = _unrefuseP(a);
        if (which & 4 != 0) items[k++] = _unrefuseP(a2);
        if (which & 8 != 0) items[k++] = _unrefuseP(b);
        assembly ("memory-safe") {
            mstore(items, k)
        }
        _governRh(_batch(items));
        assertEq(_run(a), which & 3 == 3, "a: its void and its own refusal");
        assertEq(_run(a2), which & 5 == 5, "a2: the void and its own refusal");
        assertEq(_run(b), which & 8 != 0, "b: its own refusal");
        assertEq(rhTok.balanceOf(attacker), 0, "and what runs queues");
    }
}

import {Origin} from "layerzero-v2/protocol/interfaces/ILayerZeroEndpointV2.sol";
