// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import {ImdBridge, UlnConfig, Origin, SetConfigParam, ILayerZeroEndpointV2, IMintableBurnable} from "../../src/bridge/ImdBridge.sol";

/// @dev EndpointV2 as the bridge uses it: the DVNs (anyone here) write and overwrite a stored payload hash per nonce until it
/// executes (`verifyHash` stores any hash, NIL included, as a receive library may commit); lzReceive clears and calls.
contract W7BEp {
    uint32 public eid = 30101;
    mapping(address => mapping(uint32 => mapping(bytes32 => mapping(uint64 => bytes32)))) public inboundPayloadHash;
    mapping(address => mapping(uint32 => mapping(bytes32 => uint64))) public lazyInboundNonce;
    mapping(address => mapping(uint32 => mapping(bytes32 => mapping(uint64 => bool)))) public executed;

    function inboundNonce(address, uint32, bytes32) external pure returns (uint64) { return 0; }
    function setConfig(address, address, SetConfigParam[] calldata) external {}
    function setSendLibrary(address, uint32, address) external {}
    function setReceiveLibrary(address, uint32, address, uint256) external {}

    function verify(address r, uint32 src, bytes32 sender, uint64 n, bytes32 guid, bytes calldata m) external {
        verifyHash(r, src, sender, n, keccak256(abi.encodePacked(guid, m)));
    }

    function verifyHash(address r, uint32 src, bytes32 sender, uint64 n, bytes32 h) public {
        require(!executed[r][src][sender][n], "executed");
        inboundPayloadHash[r][src][sender][n] = h;
    }

    function run(address r, uint32 src, bytes32 sender, uint64 n, bytes32 guid, bytes calldata m) external {
        require(inboundPayloadHash[r][src][sender][n] == keccak256(abi.encodePacked(guid, m)), "not verified");
        delete inboundPayloadHash[r][src][sender][n];
        executed[r][src][sender][n] = true;
        ImdBridge(r).lzReceive(Origin(src, sender, n), guid, m, address(0), "");
    }
}

contract W7BTok {
    address public bridge;
    mapping(address => uint256) public balanceOf;
    function setBridge(address b) external { bridge = b; }
    function mint(address to, uint256 a) external returns (bool) { require(msg.sender == bridge, "minter"); balanceOf[to] += a; return true; }
    function burn(address from, uint256 a) external returns (bool) { require(msg.sender == bridge, "minter"); balanceOf[from] -= a; return true; }
}

contract W7BLib {}

/// @dev The Safe: one transaction of several calls, all or nothing (MultiSend).
contract W7BSafe {
    function batch(address target, bytes[] calldata calls) external {
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory ret) = target.call(calls[i]);
            if (!ok) assembly { revert(add(ret, 32), mload(ret)) }
        }
    }
}

/// Wave-7 swarm audit, panel 5 (bridge), judge job 439d66ba-4639-4188-a436-0b72d04a1499. Every regression FAILS
/// before the fix and passes after the fix.
contract AuditW7JudgeBridgeTest is Test {
    uint32 constant A = 30184; // Base
    uint32 constant B = 30416; // Robinhood
    bytes32 constant PEER_A = bytes32(uint256(0xA11CE));
    bytes32 constant PEER_B = bytes32(uint256(0xB0B));
    uint8 constant UNPAUSE = 5;
    uint8 constant BATCH = 6;
    uint8 constant RELEASE = 12;
    uint8 constant UNCANCEL = 13;
    uint8 constant SET_DELAY = 15;
    W7BEp ep;
    W7BTok tok;
    W7BSafe safe;
    ImdBridge bridge;
    address sendLib;
    address recvLib;
    address forger = makeAddr("forger");
    address stranger = makeAddr("stranger");

    function setUp() public {
        vm.warp(1_800_000_000);
        ep = new W7BEp();
        tok = new W7BTok();
        safe = new W7BSafe();
        sendLib = address(new W7BLib());
        recvLib = address(new W7BLib());
        bridge = new ImdBridge(ILayerZeroEndpointV2(address(ep)), IMintableBurnable(address(tok)), address(safe), address(0x7EA));
        tok.setBridge(address(bridge)); // SET_BRIDGE applied
    }

    // ------------------------------------------------------------------ harness

    function _calls(bytes memory a) internal pure returns (bytes[] memory c) {
        c = new bytes[](1);
        c[0] = a;
    }

    function _safe(bytes memory call_) internal {
        safe.batch(address(bridge), _calls(call_));
    }

    function _propose(bytes memory payload) internal {
        _safe(abi.encodeWithSignature("propose(bytes)", payload));
    }

    function _pass(uint256 dt) internal {
        vm.warp(vm.getBlockTimestamp() + dt);
    }

    function _govern(bytes memory payload) internal {
        _propose(payload);
        _pass(48 hours);
        bridge.applyPending(); // anyone
    }

    function _uln(uint64 conf) internal pure returns (bytes memory) {
        address[] memory d = new address[](3);
        (d[0], d[1], d[2]) = (address(1), address(2), address(3));
        return abi.encode(UlnConfig(conf, 3, 255, 0, d, new address[](0)));
    }

    /// @dev A path's launch BATCH (50,000 per 4 days each way; first SET_PATH writes C 10,000/day, D 12 h, B 100,000).
    function _launch(uint32 eid_, bytes32 peer) internal view returns (bytes memory) {
        bytes[] memory items = new bytes[](5);
        items[0] = abi.encode(uint8(1), eid_, peer, 50_000e18, 4 days, 50_000e18, 4 days, bytes(""));
        items[1] = abi.encode(uint8(3), eid_, sendLib);
        items[2] = abi.encode(uint8(4), eid_, recvLib, uint256(0));
        SetConfigParam[] memory sp = new SetConfigParam[](1);
        sp[0] = SetConfigParam(eid_, 2, _uln(15));
        items[3] = abi.encode(uint8(2), sendLib, sp);
        SetConfigParam[] memory rp = new SetConfigParam[](1);
        rp[0] = SetConfigParam(eid_, 2, _uln(9_000));
        items[4] = abi.encode(uint8(2), recvLib, rp);
        return abi.encode(BATCH, items);
    }

    function _msg(address to, uint256 amount) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes32(uint256(uint160(to))), uint64(amount / 1e12));
    }

    function _try(uint32 src, bytes32 peer, uint64 n, bytes32 guid, bytes memory m) internal returns (bool ok) {
        (ok,) = address(ep).call(abi.encodeCall(ep.run, (address(bridge), src, peer, n, guid, m)));
    }

    function _key(uint32 src, bytes32 peer, uint64 n) internal view returns (bytes32) {
        return keccak256(abi.encodePacked(n, src, peer, ep.eid(), bytes32(uint256(uint160(address(bridge))))));
    }

    function _hold(uint32 src, uint64 n) internal {
        _safe(abi.encodeWithSignature("hold(uint32,uint64)", src, n));
    }

    function _drop(uint32 src, bytes32 peer, uint64 n) internal {
        _govern(abi.encode(RELEASE, src, peer, n, bytes32(0)));
    }

    // ------------------------------------------------------------------ M1: a DROP is a close, never a toggle

    /// C4 (judge M1 a): hold + DROP, again for each replay the DVNs verify over the nonce: the nonce stays closed.
    function test_M1_thirdDropKeepsTheNonceClosed() public {
        _govern(_launch(A, PEER_A));
        (bytes32 g1, bytes memory m1) = (keccak256("replay 1"), _msg(forger, 20_000e18));
        (bytes32 g2, bytes memory m2) = (keccak256("replay 2"), _msg(forger, 21_000e18));
        (bytes32 g3, bytes memory m3) = (keccak256("replay 3"), _msg(forger, 22_000e18));
        ep.verify(address(bridge), A, PEER_A, 7, g1, m1);
        _hold(A, 7);
        _drop(A, PEER_A, 7); // (hash #1, 2)
        ep.verify(address(bridge), A, PEER_A, 7, g2, m2);
        _hold(A, 7);
        _drop(A, PEER_A, 7); // a DROP over a DROP: closed
        assertFalse(_try(A, PEER_A, 7, g2, m2), "control: the second replay is refused");
        ep.verify(address(bridge), A, PEER_A, 7, g3, m3);
        _hold(A, 7);
        _drop(A, PEER_A, 7); // the same documented answer once more
        assertFalse(_try(A, PEER_A, 7, g3, m3), "the third DROP reopened the closed nonce: the replay ran");
        assertEq(bridge.queued(), 0);
    }

    /// P4 (judge M1 b): a DROP on a nonce RELEASED to the honest payload keeps the replay refused (and the honest payload
    /// runnable: the DROP closes the nonce, a RELEASE naming the honest payload reopens it).
    function test_M1_dropAfterReleaseStillRefusesTheReplay() public {
        _govern(_launch(A, PEER_A));
        (bytes32 gf, bytes memory mf) = (keccak256("forged"), _msg(forger, 30_000e18));
        (bytes32 gh, bytes memory mh) = (keccak256("honest 7"), _msg(address(0xCAFE), 15_000e18));
        ep.verify(address(bridge), A, PEER_A, 7, gf, mf);
        _hold(A, 7);
        _govern(abi.encode(RELEASE, A, PEER_A, uint64(7), keccak256(abi.encodePacked(gh, mh)))); // (H7, 1)
        (bytes32 gr, bytes memory mr) = (keccak256("replay"), _msg(forger, 30_000e18));
        ep.verify(address(bridge), A, PEER_A, 7, gr, mr);
        assertFalse(_try(A, PEER_A, 7, gr, mr), "control: refused at the released nonce");
        _hold(A, 7);
        _drop(A, PEER_A, 7);
        assertFalse(_try(A, PEER_A, 7, gr, mr), "the replay ran after hold + RELEASE 0 on the released nonce");
        assertEq(bridge.queued(), 0);
        // the Safe reopens it for the honest payload by naming it
        _govern(abi.encode(RELEASE, A, PEER_A, uint64(7), keccak256(abi.encodePacked(gh, mh))));
        ep.verify(address(bridge), A, PEER_A, 7, gh, mh);
        assertTrue(_try(A, PEER_A, 7, gh, mh), "the honest payload runs once named");
    }

    /// P3 (judge M1 c): a stranger's apply of a matured DROP in front of the Safe's [cancel, hold, propose(BATCH[DROP 7,
    /// DROP 9])] must not make the Safe's batch land looser than when nobody is in front.
    function test_M1_strangerApplyInFrontDoesNotReopenTheDroppedNonce() public {
        _govern(_launch(A, PEER_A));
        (bytes32 g1, bytes memory m1) = (keccak256("replay 1"), _msg(forger, 20_000e18));
        (bytes32 g2, bytes memory m2) = (keccak256("replay 2"), _msg(forger, 21_000e18));
        (bytes32 g3, bytes memory m3) = (keccak256("replay 3"), _msg(forger, 22_000e18));
        ep.verify(address(bridge), A, PEER_A, 7, g1, m1);
        _hold(A, 7);
        _drop(A, PEER_A, 7);
        ep.verify(address(bridge), A, PEER_A, 7, g2, m2);
        _propose(abi.encode(RELEASE, A, PEER_A, uint64(7), bytes32(0)));
        _pass(48 hours + 1); // matured, unapplied
        ep.verify(address(bridge), A, PEER_A, 9, g3, m3);
        bytes[] memory items = new bytes[](2);
        items[0] = abi.encode(RELEASE, A, PEER_A, uint64(7), bytes32(0));
        items[1] = abi.encode(RELEASE, A, PEER_A, uint64(9), bytes32(0));
        bytes[] memory c = new bytes[](3);
        c[0] = abi.encodeWithSignature("cancel()");
        c[1] = abi.encodeWithSignature("hold(uint32,uint64)", A, uint64(9));
        c[2] = abi.encodeWithSignature("propose(bytes)", abi.encode(BATCH, items));
        vm.prank(stranger);
        bridge.applyPending(); // one transaction before the Safe's
        safe.batch(address(bridge), c);
        _pass(48 hours);
        bridge.applyPending();
        assertFalse(_try(A, PEER_A, 7, g2, m2), "a stranger's apply made the Safe's DROP reopen nonce 7 to the replay");
        assertFalse(_try(A, PEER_A, 9, g3, m3), "nonce 9's replay is dropped");
    }

    /// Control (wave-6 J1 kept): a DROP on a nonce never held refuses nothing: the honest peer's message there runs, as a claim.
    function test_M1_dropOnANeverHeldNonceLetsTheHonestMessageRun() public {
        _govern(_launch(A, PEER_A));
        _drop(A, PEER_A, 9);
        (bytes32 g, bytes memory m) = (keccak256("honest 9"), _msg(address(0xCAFE), 12_000e18));
        ep.verify(address(bridge), A, PEER_A, 9, g, m);
        assertTrue(_try(A, PEER_A, 9, g, m), "the honest message at a dropped never-held nonce runs");
        assertEq(bridge.queued(), 12_000e18, "as a claim");
    }

    // ------------------------------------------------------------------ C14: no shortening of D on an open path

    /// C14 / rule A (judge M2): a matured SET_DELAY shortening D 12 h -> 1 h, applied by anyone at the forger's moment, must
    /// not mint more than C x (1 + D / 1 day) = 15,000 before queuedAt + D. With the fix the shortening is refused on an
    /// open path (PathOpen); before the fix it is accepted and the forged queue is claimed an hour in.
    function test_C14_shorterDelayAtTheForgersMoment() public {
        _govern(_launch(A, PEER_A));
        bytes memory shorten = abi.encode(SET_DELAY, A, 10_000e18, uint256(1 hours), 100_000e18, uint40(0), uint256(0));
        try safe.batch(address(bridge), _calls(abi.encodeWithSignature("propose(bytes)", shorten))) {}
        catch (bytes memory e) {
            assertEq(bytes4(e), ImdBridge.PathOpen.selector, "refused on an open path");
            return;
        }
        _pass(48 hours + 1 days); // matured; waits in the slot for any applier
        uint256 t0 = vm.getBlockTimestamp();
        (bytes32 g1, bytes memory m1) = (keccak256("forged 1"), _msg(forger, 50_000e18));
        ep.verify(address(bridge), A, PEER_A, 1, g1, m1);
        assertTrue(_try(A, PEER_A, 1, g1, m1), "setup: the forged packet queues");
        _pass(1 hours);
        vm.startPrank(forger);
        bridge.applyPending();
        try bridge.claim(A, _key(A, PEER_A, 1)) {} catch {}
        vm.stopPrank();
        assertLt(vm.getBlockTimestamp(), t0 + 12 hours);
        assertLe(tok.balanceOf(forger), 15_000e18, "more than C x (1 + D / 1 day) minted before queuedAt + D");
    }

    /// Liveness: a shortening on a PAUSED path is accepted and can reopen it in the same BATCH; claims queued before the
    /// pause were in front of the Safe for the whole timelock.
    function test_C14_shorteningOnAPausedPathReopensInOneBatch() public {
        _govern(_launch(A, PEER_A));
        _safe(abi.encodeWithSignature("pause(uint32)", A));
        bytes[] memory items = new bytes[](2);
        items[0] = abi.encode(SET_DELAY, A, 10_000e18, uint256(1 hours), 100_000e18, uint40(0), uint256(0));
        items[1] = abi.encode(UNPAUSE, A);
        _govern(abi.encode(BATCH, items));
        assertFalse(bridge.paused(A));
        (,,,, uint32 d,,) = bridge.breakers(A);
        assertEq(d, 1 hours);
        // a lengthening needs no pause
        _govern(abi.encode(SET_DELAY, A, 10_000e18, uint256(6 hours), 100_000e18, uint40(0), uint256(0)));
    }

    /// Liveness: an unchanged or longer delay (a cap or breaker change, a first set) needs no pause.
    function test_C14_unchangedOrLongerDelayNeedsNoPause() public {
        _govern(_launch(A, PEER_A));
        _govern(abi.encode(SET_DELAY, A, 20_000e18, uint256(12 hours), 100_000e18, uint40(0), uint256(0)));
        _govern(abi.encode(SET_DELAY, A, 20_000e18, uint256(1 days), 100_000e18, uint40(0), uint256(0)));
        assertFalse(bridge.paused(A));
    }

    /// The 64-bit bound on cap and breaker (rewritten without a division for size: refused alike).
    function test_capAndBreakerAbove64BitsRefused() public {
        _govern(_launch(A, PEER_A));
        uint256 over = (uint256(type(uint64).max) + 1) * 1e12;
        vm.expectRevert(ImdBridge.OutOfBounds.selector);
        _propose(abi.encode(SET_DELAY, A, over, uint256(12 hours), 100_000e18, uint40(0), uint256(0)));
        vm.expectRevert(ImdBridge.OutOfBounds.selector);
        _propose(abi.encode(SET_DELAY, A, 10_000e18, uint256(12 hours), over, uint40(0), uint256(0)));
        _propose(abi.encode(SET_DELAY, A, uint256(type(uint64).max) * 1e12, uint256(12 hours), uint256(type(uint64).max) * 1e12, uint40(0), uint256(0)));
    }

    /// A shortening alone on a paused path applies (the path stays paused: its own UNPAUSE reopens it later). The gate is
    /// re-checked at apply, but the one pending slot leaves no way to reopen the path in between.
    function test_C14_shorteningAloneOnAPausedPathApplies() public {
        _govern(_launch(A, PEER_A));
        _safe(abi.encodeWithSignature("pause(uint32)", A));
        _govern(abi.encode(SET_DELAY, A, 10_000e18, uint256(1 hours), 100_000e18, uint40(0), uint256(0)));
        (,,,, uint32 d,,) = bridge.breakers(A);
        assertEq(d, 1 hours);
        assertTrue(bridge.paused(A));
    }

    // ------------------------------------------------------------------ L3: UNCANCEL re-proposed in an incident batch

    /// P3 / C3 (judge L3): a stranger applying a matured UNCANCEL in front of [cancelClaim(forged), pause, propose(UNCANCEL)]
    /// must not revert the Safe's batch.
    function test_L3_strangerApplyDoesNotRevertTheBatchWithAReproposedUncancel() public {
        _govern(_launch(A, PEER_A));
        (bytes32 g1, bytes memory m1) = (keccak256("honest 1"), _msg(address(0xCAFE), 20_000e18));
        ep.verify(address(bridge), A, PEER_A, 1, g1, m1);
        assertTrue(_try(A, PEER_A, 1, g1, m1));
        bytes32 k1 = _key(A, PEER_A, 1);
        _safe(abi.encodeWithSignature("cancelClaim(uint32,bytes32)", A, k1)); // by mistake
        _propose(abi.encode(UNCANCEL, A, k1));
        _pass(48 hours + 1);
        (bytes32 g2, bytes memory m2) = (keccak256("forged 2"), _msg(forger, 25_000e18));
        ep.verify(address(bridge), A, PEER_A, 2, g2, m2);
        assertTrue(_try(A, PEER_A, 2, g2, m2));
        bytes[] memory c = new bytes[](3);
        c[0] = abi.encodeWithSignature("cancelClaim(uint32,bytes32)", A, _key(A, PEER_A, 2));
        c[1] = abi.encodeWithSignature("pause(uint32)", A);
        c[2] = abi.encodeWithSignature("propose(bytes)", abi.encode(UNCANCEL, A, k1));
        vm.prank(stranger);
        bridge.applyPending();
        try safe.batch(address(bridge), c) {} catch {}
        assertTrue(bridge.paused(A), "a stranger's applyPending reverted the Safe's incident batch");
        _pass(12 hours);
        try bridge.claim(A, _key(A, PEER_A, 2)) {} catch {}
        assertEq(tok.balanceOf(forger), 0, "the forged claim minted");
    }

    // ------------------------------------------------------------------ L4: UNPAUSE re-proposed in an incident batch

    /// P3 / P7 (judge L4): a stranger applying a matured BATCH[UNPAUSE(A), UNPAUSE(B)] in front of [hold(A, n), pause(A),
    /// propose(UNPAUSE(B))] must not revert the Safe's batch.
    function test_L4_strangerApplyDoesNotRevertTheBatchWithAReproposedUnpause() public {
        _govern(_launch(A, PEER_A));
        _govern(_launch(B, PEER_B));
        _safe(abi.encodeWithSignature("pause(uint32)", A));
        _safe(abi.encodeWithSignature("pause(uint32)", B));
        bytes[] memory items = new bytes[](2);
        items[0] = abi.encode(UNPAUSE, A);
        items[1] = abi.encode(UNPAUSE, B);
        _propose(abi.encode(BATCH, items));
        _pass(48 hours + 1);
        (bytes32 g5, bytes memory m5) = (keccak256("forged 5"), _msg(forger, 30_000e18));
        ep.verify(address(bridge), A, PEER_A, 5, g5, m5);
        bytes[] memory c = new bytes[](3);
        c[0] = abi.encodeWithSignature("hold(uint32,uint64)", A, uint64(5));
        c[1] = abi.encodeWithSignature("pause(uint32)", A);
        c[2] = abi.encodeWithSignature("propose(bytes)", abi.encode(UNPAUSE, B));
        vm.prank(stranger);
        bridge.applyPending();
        try safe.batch(address(bridge), c) {} catch {}
        assertTrue(bridge.paused(A), "a stranger's applyPending reverted the Safe's incident batch");
        assertFalse(_try(A, PEER_A, 5, g5, m5), "the forged packet ran");
        // the re-proposed UNPAUSE(B) of an open path applies as a no-op (the allowance is not emptied)
        _pass(48 hours);
        bridge.applyPending();
        assertFalse(bridge.paused(B));
        assertTrue(bridge.paused(A));
    }

    // ------------------------------------------------------------------ L5: a NIL flip around the Safe's hold

    /// P3 / P4 (judge L5): compromised DVNs store NIL over their own waiting replay in front of the Safe's [hold, propose(
    /// DROP)] and the replay back behind it: the hold must still land on the nonce it names.
    function test_L5_holdOverANilFlip() public {
        _govern(_launch(A, PEER_A));
        (bytes32 g0, bytes memory m0) = (keccak256("honest first"), _msg(address(0xCAFE), 10e18));
        ep.verify(address(bridge), A, PEER_A, 1, g0, m0);
        assertTrue(_try(A, PEER_A, 1, g0, m0)); // starts the instant meter (empty)
        _pass(1 days); // the instant allowance refilled: 10,000
        (bytes32 g7, bytes memory m7) = (keccak256("replay of an honest packet"), _msg(forger, 9_000e18));
        ep.verify(address(bridge), A, PEER_A, 7, g7, m7);
        ep.verifyHash(address(bridge), A, PEER_A, 7, bytes32(type(uint256).max)); // NIL, in front of the Safe
        bytes[] memory c = new bytes[](2);
        c[0] = abi.encodeWithSignature("hold(uint32,uint64)", A, uint64(7));
        c[1] = abi.encodeWithSignature("propose(bytes)", abi.encode(RELEASE, A, PEER_A, uint64(7), bytes32(0)));
        safe.batch(address(bridge), c);
        ep.verify(address(bridge), A, PEER_A, 7, g7, m7); // the replay back, behind it
        _try(A, PEER_A, 7, g7, m7);
        assertEq(tok.balanceOf(forger), 0, "the replay minted at once at the nonce the Safe's hold named");
        (, uint64 until) = bridge.holds(A, PEER_A, 7);
        assertGt(until, 2, "the hold landed");
    }

    // ------------------------------------------------------------------ a review (FR2): a DROP over a NIL-bound hold

    /// A REVIEW (L5 x M1): the judge's L5 incident, followed to the end. The hold binds NIL; the documented DROP used to
    /// refuse NIL only, so the replay the Safe meant to drop ran at that nonce (as a claim), whereas with no DROP the NIL-bound
    /// hold would have kept it out for good. Fixed: a DROP over a NIL-bound hold closes the nonce.
    function test_FR_nilHoldThenDropLetsTheReplayIn() public {
        test_L5_holdOverANilFlip();
        _pass(48 hours);
        bridge.applyPending(); // the batch's DROP, applied by anyone
        (bytes32 g7, bytes memory m7) = (keccak256("replay of an honest packet"), _msg(forger, 9_000e18));
        bool ran = _try(A, PEER_A, 7, g7, m7);
        assertFalse(ran, "the DROP over a NIL-bound hold let the replay execute (queued as a claim)");
        (bytes32 h, uint64 until) = bridge.holds(A, PEER_A, 7);
        assertEq(h, bytes32(uint256(1)), "closed");
        assertEq(until, 1);
    }

    /// Fuzz (lessons 13/14): whatever came before it at that nonce (stored real / NIL hashes, holds, RELEASEs, earlier DROPs,
    /// in any order, applied by anyone), a DROP (1) never lets the replay run at a nonce that carries a hold record (the replay
    /// is never released by name here), and (2) never lets any payload run that the nonce refused without the DROP, except
    /// over a LIVE hold bound to a real hash: there the round-4 DROP lets the honest peer's next message in, as a claim, by
    /// design. A NIL-bound hold is not such a hold (FR2).
    function testFuzz_FR_dropNeverLoosensANonce(uint256 ops, uint8 nOps, uint8 probeSel) public {
        _govern(_launch(A, PEER_A));
        (bytes32 g0, bytes memory m0) = (keccak256("honest first"), _msg(address(0xCAFE), 10e18));
        ep.verify(address(bridge), A, PEER_A, 1, g0, m0);
        assertTrue(_try(A, PEER_A, 1, g0, m0));
        (bytes32 gR, bytes memory mR) = (keccak256("replay"), _msg(forger, 900e18));
        (bytes32 gH, bytes memory mH) = (keccak256("honest at 7"), _msg(address(0xBEEF), 50e18));
        bytes32 hH = keccak256(abi.encodePacked(gH, mH));
        nOps = uint8(bound(nOps, 0, 6));
        for (uint256 i; i < nOps; ++i) {
            uint256 op = uint256(keccak256(abi.encode(ops, i))) % 6;
            if (op == 0) ep.verify(address(bridge), A, PEER_A, 7, gR, mR);
            else if (op == 1) ep.verifyHash(address(bridge), A, PEER_A, 7, bytes32(type(uint256).max));
            else if (op == 2) _hold(A, 7);
            else if (op == 3) _drop(A, PEER_A, 7);
            else if (op == 4) {
                (, uint64 u) = bridge.holds(A, PEER_A, 7);
                if (u != 0) _govern(abi.encode(RELEASE, A, PEER_A, uint64(7), hH)); // a RELEASE names a held nonce only
            } else _pass(1 days);
        }
        _propose(abi.encode(RELEASE, A, PEER_A, uint64(7), bytes32(0)));
        _pass(48 hours);
        (bytes32 g, bytes memory m) = probeSel % 2 == 0 ? (gR, mR) : (gH, mH);
        (bytes32 hb, uint64 ub) = bridge.holds(A, PEER_A, 7);
        uint256 snap = vm.snapshotState();
        _pass(4 days);
        ep.verify(address(bridge), A, PEER_A, 7, g, m);
        bool ranWithout = _try(A, PEER_A, 7, g, m);
        vm.revertToState(snap);
        bridge.applyPending();
        _pass(4 days);
        ep.verify(address(bridge), A, PEER_A, 7, g, m);
        bool ranWith = _try(A, PEER_A, 7, g, m);
        if (probeSel % 2 == 0 && ub != 0) assertFalse(ranWith, "a DROP let the replay run at a held nonce");
        bool liveRealHold = ub >= 3 && hb != bytes32(type(uint256).max);
        if (!liveRealHold) assertTrue(!ranWith || ranWithout, "a DROP let a payload run that the nonce refused without it");
    }
}
