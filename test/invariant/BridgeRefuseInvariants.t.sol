// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {RefuseBridge} from "../utils/RefuseBridge.sol";
import {ImdBridge} from "../../src/bridge/ImdBridge.sol";
import {Timelock} from "../../src/gov/Timelock.sol";
import {Gov} from "../utils/Gov.sol";
import {Origin} from "layerzero-v2/protocol/interfaces/ILayerZeroEndpointV2.sol";

/// @notice Stateful form of the bridge's refusals, properties A, D, F of
/// test/unit/BridgeRefuse.t.sol across forging, replays of honest packets at other nonces, re-verification, voids,
/// refusals, their timelocked lifts (alone and in BATCHes, with matured operations the Safe kills in an incident batch),
/// pause / reopen, claims and cancels, in any order. A ghost keeps the exact set of refusals in force.
contract RefuseHandler is Test {
    BridgeRefuseInvariantsTest internal t;
    ImdBridge internal rh;
    address internal safe;

    struct Pk {
        uint64 n;
        bytes32 guid;
        bytes m;
    }

    Pk[] internal pks;
    bytes32[] internal hashes;
    mapping(bytes32 => bool) public gVoided;
    mapping(bytes32 => bool) public gUnvoided;
    mapping(uint64 => mapping(bytes32 => bool)) public gRefused;
    mapping(uint64 => mapping(bytes32 => bool)) public gLifted;

    uint256 public refusedRan; // A
    uint256 public liftedMintedAtOnce; // D
    uint256 public stateDrift; // F: the bridge's refusals differ from the ghost
    uint256 public ok_run;
    uint256 public ok_refusedTried;
    uint256 public ok_liftedRan;
    uint256 public ok_lift;
    uint256 public ok_killed;
    uint256 public ok_claim;

    constructor(BridgeRefuseInvariantsTest t_, ImdBridge rh_, address safe_) {
        (t, rh, safe) = (t_, rh_, safe_);
    }

    function _h(Pk memory p) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(p.guid, p.m));
    }

    function _pk(uint256 i) internal view returns (Pk memory) {
        return pks[i % pks.length];
    }

    function _add(Pk memory p) internal {
        pks.push(p);
        hashes.push(_h(p));
    }

    // ---------------------------------------------------------------- the world

    /// An honest send (verified by the honest DVNs at once).
    function send(uint256 amount) external {
        (uint64 n, bytes32 g, bytes memory m) = t.honest(bound(amount, 10, 12_000) * 1e18);
        _add(Pk(n, g, m));
    }

    /// A compromised DVN set verifies a forgery at a near nonce (over whatever waits there).
    function forge(uint256 amount, uint8 ahead) external {
        uint64 n = t.nextNonce() + uint64(ahead % 4);
        Pk memory p = Pk(n, keccak256(abi.encode("forged", pks.length)), t.msgTo(t.attackerAddr(), bound(amount, 10, 12_000) * 1e18));
        t.verifyAt(p.n, p.guid, p.m);
        _add(p);
    }

    /// ... or replays a known payload (honest or not) at another near nonce.
    function replay(uint256 i, uint8 ahead) external {
        if (pks.length == 0) return;
        Pk memory p = _pk(i);
        p.n = t.nextNonce() + uint64(ahead % 4);
        if (!t.verifyAt(p.n, p.guid, p.m)) return;
        _add(p);
    }

    function reverify(uint256 i) external {
        if (pks.length == 0) return;
        Pk memory p = _pk(i);
        t.verifyAt(p.n, p.guid, p.m);
    }

    /// Anyone executes a payload: never one refused; one lifted always queues.
    function run(uint256 i) external {
        if (pks.length == 0) return;
        Pk memory p = _pk(i);
        bytes32 h = _h(p);
        bool refused = gVoided[h] || gRefused[p.n][h];
        bool lifted = gUnvoided[h] || gLifted[p.n][h];
        uint256 s0 = t.supply();
        uint256 q0 = rh.queued();
        if (refused) ++ok_refusedTried;
        if (!t.exec(p.n, p.guid, p.m)) return;
        ++ok_run;
        if (refused) ++refusedRan;
        if (lifted) {
            ++ok_liftedRan;
            if (t.supply() != s0 || rh.queued() == q0) ++liftedMintedAtOnce;
        }
    }

    function claim(uint256 i, uint256 dt) external {
        if (pks.length == 0) return;
        vm.warp(vm.getBlockTimestamp() + bound(dt, 0, 1 days));
        (bool ok,) = address(rh).call(abi.encodeCall(rh.claim, (t.homeEid(), t.keyOf(_pk(i).n))));
        if (ok) ++ok_claim;
    }

    function passTime(uint256 dt) external {
        vm.warp(vm.getBlockTimestamp() + bound(dt, 1 minutes, 3 days));
    }

    // ---------------------------------------------------------------- the Safe

    function voidP(uint256 i) external {
        if (pks.length == 0) return;
        bytes32 h = _h(_pk(i));
        vm.prank(safe);
        rh.voidPayload(h);
        gVoided[h] = true;
    }

    function refuseP(uint256 i) external {
        if (pks.length == 0) return;
        Pk memory p = _pk(i);
        (uint32 eid, bytes32 snd, bytes32 h) = (t.homeEid(), t.sender(), _h(p));
        vm.prank(safe);
        rh.refuse(eid, snd, p.n, h);
        gRefused[p.n][_h(p)] = true;
    }

    function cancelClaim(uint256 i) external {
        if (pks.length == 0) return;
        (uint32 eid, bytes32 key) = (t.homeEid(), t.keyOf(_pk(i).n));
        vm.prank(safe);
        rh.cancelClaim(eid, key);
    }

    function pause() external {
        uint32 eid = t.homeEid();
        vm.prank(safe);
        rh.pause(eid);
    }

    /// The timelocked lifts: up to three UNVOID / UNREFUSE items (any payload, refused or not) in one operation, 48 h; with
    /// `kill` the Safe's incident batch [cancelAll(bridge), refuse(one of them)] lands on the matured operation instead.
    function lift(uint256 a, uint256 b, uint256 c, uint8 kinds, bool kill) external {
        if (pks.length == 0) return;
        uint256[3] memory ix = [a, b, c];
        uint256 k = 1 + kinds % 3;
        bytes[] memory items = new bytes[](k);
        for (uint256 j; j < k; ++j) {
            Pk memory p = _pk(ix[j]);
            items[j] = (kinds >> (2 + j)) & 1 == 0
                ? abi.encode(uint8(11), _h(p))
                : abi.encode(uint8(12), t.homeEid(), t.sender(), p.n, _h(p));
        }
        bytes memory op = k == 1 ? items[0] : abi.encode(uint8(6), items);
        Timelock tl = Gov.tlOf(address(rh));
        vm.prank(safe);
        uint256 id = tl.queue(address(rh), op);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        if (kill) {
            Pk memory p0 = _pk(ix[0]);
            (uint32 eid, bytes32 snd) = (t.homeEid(), t.sender());
            vm.prank(safe);
            tl.cancelAll(address(rh));
            vm.prank(safe);
            rh.refuse(eid, snd, p0.n, _h(p0));
            gRefused[p0.n][_h(p0)] = true;
            vm.prank(safe);
            try tl.execute(id) {
                ++stateDrift; // a killed operation landed
            } catch {}
            ++ok_killed;
            return;
        }
        vm.prank(safe);
        tl.execute(id);
        ++ok_lift;
        for (uint256 j; j < k; ++j) {
            Pk memory p = _pk(ix[j]);
            bytes32 h = _h(p);
            if ((kinds >> (2 + j)) & 1 == 0) (gVoided[h], gUnvoided[h]) = (false, true);
            else (gRefused[p.n][h], gLifted[p.n][h]) = (false, true);
        }
    }

    function unpause() external {
        uint32 eid = t.homeEid();
        if (!rh.paused(eid)) return;
        Timelock tl = Gov.tlOf(address(rh));
        vm.prank(safe);
        uint256 id = tl.queue(address(rh), abi.encode(uint8(5), eid));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vm.prank(safe);
        tl.execute(id);
    }

    // ---------------------------------------------------------------- F: the bridge's refusals equal the ghost's, exactly

    function drift() external view returns (uint256 d) {
        d = stateDrift;
        for (uint256 i; i < pks.length; ++i) {
            Pk memory p = pks[i];
            bytes32 h = _h(p);
            if (rh.voided(h) != gVoided[h]) ++d;
            (bool r, bool l) = rh.refusals(t.homeEid(), t.sender(), p.n, h);
            if (r != gRefused[p.n][h] || l != gLifted[p.n][h]) ++d;
        }
    }
}

contract BridgeRefuseInvariantsTest is RefuseBridge {
    RefuseHandler handler;

    function setUp() public {
        _setUpW5();
        assertTrue(_run(_honest(100e18)));
        _warp(1 days);
        handler = new RefuseHandler(this, rh, safe);
        targetContract(address(handler));
    }

    // views and acts for the handler (the harness's internals)
    function honest(uint256 amount) external returns (uint64, bytes32, bytes memory) {
        P memory p = _honest(amount);
        return (p.n, p.guid, p.m);
    }

    function nextNonce() external view returns (uint64) {
        return _next();
    }

    function msgTo(address to, uint256 amount) external pure returns (bytes memory) {
        return _msg(to, amount);
    }

    function verifyAt(uint64 n, bytes32 g, bytes calldata m) external returns (bool) {
        return _verify(P(n, g, m));
    }

    function exec(uint64 n, bytes32 g, bytes calldata m) external returns (bool) {
        return _run(P(n, g, m));
    }

    function keyOf(uint64 n) external view returns (bytes32) {
        return _key(n);
    }

    function homeEid() external pure returns (uint32) {
        return HOME;
    }

    function sender() external view returns (bytes32) {
        return _sender();
    }

    function attackerAddr() external view returns (address) {
        return attacker;
    }

    function supply() external view returns (uint256) {
        return rhTok.totalSupply();
    }

    /// A: a payload refused (by hash, or at its nonce) never executes.
    function invariant_A_refusedNeverRuns() public view {
        assertEq(handler.refusedRan(), 0, "a refused payload executed");
    }

    /// D: a payload once refused and let through never mints at once: it queues.
    function invariant_D_liftedAlwaysQueues() public view {
        assertEq(handler.liftedMintedAtOnce(), 0, "a lifted payload minted at once");
    }

    /// F: the refusals in force are exactly the ghost's (each lift freed its own key, nothing else; a killed operation
    /// never landed).
    function invariant_F_liftFreesOnlyItsOwn() public view {
        assertEq(handler.drift(), 0, "the bridge's refusals differ from what was refused and lifted");
    }

    /// Supply accounting holds throughout.
    function invariant_supply() public view {
        assertEq(rhTok.totalSupply(), rh.received() - rh.sent());
    }

    /// Not hollow: one fixed walk reaches refused tries, lifted runs, kills, plain runs and claims.
    function test_walkIsNotHollow() public {
        handler.send(500);
        handler.forge(400, 0);
        handler.replay(0, 0);
        handler.refuseP(2); // the replay, at its nonce
        handler.voidP(1); // the forgery
        handler.run(2);
        handler.run(1);
        handler.run(0); // the honest one runs
        handler.lift(1, 2, 0, 10, false); // two items: UNVOID(1), UNREFUSE(2)
        handler.run(1);
        handler.run(2);
        handler.refuseP(1);
        handler.lift(1, 1, 1, 0, true); // killed by the Safe's incident batch
        handler.pause();
        handler.forge(300, 0);
        handler.run(3);
        handler.unpause();
        handler.run(3);
        handler.claim(3, 1 days);
        emit log_named_uint("refusedTried", handler.ok_refusedTried());
        emit log_named_uint("liftedRan", handler.ok_liftedRan());
        emit log_named_uint("lift", handler.ok_lift());
        emit log_named_uint("killed", handler.ok_killed());
        emit log_named_uint("run", handler.ok_run());
        emit log_named_uint("claim", handler.ok_claim());
        assertGt(handler.ok_refusedTried(), 1);
        assertGt(handler.ok_liftedRan(), 0);
        assertGt(handler.ok_lift(), 0);
        assertGt(handler.ok_killed(), 0);
        assertGt(handler.ok_run(), 1);
        invariant_A_refusedNeverRuns();
        invariant_D_liftedAlwaysQueues();
        invariant_F_liftFreesOnlyItsOwn();
        invariant_supply();
    }
}
