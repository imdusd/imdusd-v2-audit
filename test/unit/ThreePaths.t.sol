// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {ImdBridge, IMintableBurnable} from "../../src/bridge/ImdBridge.sol";
import {ILayerZeroEndpointV2, MessagingFee, Origin} from "layerzero-v2/protocol/interfaces/ILayerZeroEndpointV2.sol";
import {SendParam} from "layerzero-v2/oft/interfaces/IOFT.sol";
import {LzChains, LzPaths} from "../../script/LzPaths.sol";
import {MockLzEndpoint, MockMessageLib} from "../utils/MockLzEndpoint.sol";
import {GatedTok} from "../utils/W5Bridge.sol";
import {Gov} from "../utils/Gov.sol";

/// @notice The star with two spokes: Ethereum's ONE ImdBridge with two live paths (4663 and Base), opened with the real launch
/// payloads (LzPaths) on the mock endpoint (EndpointV2's channel semantics).
abstract contract ThreeChains is Test {
    uint32 constant RH = LzChains.ROBINHOOD_EID;
    uint32 constant BS = LzChains.BASE_EID;
    uint32 constant ET = LzChains.ETHEREUM_EID;

    address safe = makeAddr("safe");
    address alice = makeAddr("alice");
    address sender = makeAddr("sender");
    MockLzEndpoint[3] ep; // 0 Ethereum, 1 4663, 2 Base
    ImdBridge[3] br;
    GatedTok[3] tok;

    function _setUpThree() internal {
        vm.warp(1_800_000_000);
        LzChains.Chain[] memory c = LzChains.all();
        for (uint256 i; i < 3; ++i) {
            ep[i] = new MockLzEndpoint(c[i].eid);
            tok[i] = new GatedTok();
            br[i] = new ImdBridge(ILayerZeroEndpointV2(address(ep[i])), IMintableBurnable(address(tok[i])), Gov.tl(safe), makeAddr("treasury"));
            tok[i].setBridge(address(br[i]));
            vm.etch(c[i].sendUln, address(new MockMessageLib()).code);
            vm.etch(c[i].receiveUln, address(new MockMessageLib()).code);
        }
        for (uint256 i = 1; i < 3; ++i) {
            ep[0].link(ep[i]);
            ep[i].link(ep[0]);
        }
    }

    function _b32(address a) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(a)));
    }

    function _apply(ImdBridge b, bytes memory p) internal {
        vm.prank(safe);
        Gov.tlOf(address(b)).queue(address(b), p);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(b));
    }

    function _openSpoke(uint256 i) internal {
        uint256 id = LzChains.all()[i].chainId;
        _apply(br[0], LzPaths.launchBatch(1, id, _b32(address(br[i]))));
        _apply(br[i], LzPaths.launchBatch(id, 1, _b32(address(br[0]))));
    }

    function _openAll() internal {
        _openSpoke(1);
        _openSpoke(2);
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        // the meters start empty at the first message or act after acceptance; a day later they are full
    }

    function _msg(address to, uint256 amount) internal pure returns (bytes memory) {
        return abi.encodePacked(_b32(to), uint64(amount / 1e12));
    }

    /// @dev A packet on spoke i's path into Ethereum (honest or forged: the bridge cannot tell), verified and executed.
    function _inbound(uint256 i, address to, uint256 amount) internal returns (uint256 p, bool ok) {
        p = ep[i].forge(ET, _b32(address(br[0])), _b32(address(br[i])), _msg(to, amount));
        ok = ep[i].deliver(p);
    }

    function _key(uint256 i, uint256 p) internal view returns (bytes32) {
        (uint32 dst, bytes32 receiver, bytes32 sender, uint64 n,,,,) = ep[i].packets(p);
        return keccak256(abi.encodePacked(n, ep[i].eid(), sender, dst, receiver));
    }

    function _send(uint32 dst, uint256 amount) internal returns (bool ok) {
        vm.deal(sender, 1 ether);
        vm.startPrank(address(br[0]));
        tok[0].mint(sender, amount);
        vm.stopPrank();
        SendParam memory p = SendParam(dst, _b32(sender), amount, 0, "", "", "");
        vm.prank(sender);
        try br[0].send{value: 0.0001 ether}(p, MessagingFee(0.0001 ether, 0), sender) {
            ok = true;
        } catch {}
    }
}

/// @notice WHAT TWO PATHS SHARE, AND WHAT THEY DO NOT. Complete list of ImdBridge state keyed by something other than the path:
/// `received`, `sent`, `fees`, `queued` (sums, read by the supply equation only), `voided` / `unvoided` (by payload hash),
/// `configured` (by library AND eid), `pendingPayload` / `pendingEta` (one governance slot). Everything else is per eid.
/// PROPERTY I: what happens on one path (any traffic, any forgery, any instant act of the Safe) changes nothing another path's
/// user, forger or claimer can observe, except through the payload-hash void (a chosen act on a chosen hash).
contract ThreePathsTest is ThreeChains {
    function setUp() public {
        _setUpThree();
        _openAll();
    }

    // ---------------------------------------------------------------- the launch payloads are accepted and land

    function test_launchBatchesLand() public view {
        LzChains.Chain[] memory c = LzChains.all();
        for (uint256 i = 1; i < 3; ++i) {
            uint32 eid = c[i].eid;
            assertEq(br[0].peers(eid), _b32(address(br[i])));
            assertEq(br[i].peers(ET), _b32(address(br[0])));
            assertEq(br[0].sendLibrary(eid), c[0].sendUln);
            assertEq(br[0].receiveLibrary(eid), c[0].receiveUln);
            assertTrue(br[0].configured(c[0].sendUln, eid) && br[0].configured(c[0].receiveUln, eid));
            assertEq(br[0].availableOut(eid), LzPaths.LIMIT);
            assertEq(br[0].availableIn(eid), LzPaths.LIMIT);
            assertEq(br[0].enforcedOptions(eid), LzPaths.enforcedOptions(c[i].chainId));
        }
        assertEq(br[1].peers(BS), bytes32(0), "no 4663-Base path");
        assertEq(br[2].peers(RH), bytes32(0));
    }

    /// Opening Base later touches nothing of a live 4663 path: every slot the bridge wrote is the new path's own.
    function test_addingARemoteTouchesNoLivePath() public {
        // a fresh star with only 4663 open and in use
        _setUpThree();
        _openSpoke(1);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _inbound(1, alice, 3_000e18);
        _inbound(1, alice, 9_000e18); // queued
        _send(RH, 1_000e18);
        bytes32 before = _pathDigest(RH);
        vm.prank(safe);
        Gov.tlOf(address(br[0])).queue(address(br[0]), LzPaths.launchBatch(1, LzChains.BASE, _b32(address(br[2]))));
        uint256 t = vm.getBlockTimestamp();
        vm.warp(t + 48 hours);
        bytes32 alone = _pathDigest(RH); // what 48 h alone do to the path (its meters decay)
        Gov.exec(address(br[0]));
        assertEq(_pathDigest(RH), alone, "applying the new path changed the live one");
        assertTrue(before != alone, "the digest reads the meters");
        assertTrue(_send(RH, 1_000e18), "and it carries on");
        (, bool ok) = _inbound(1, alice, 1_000e18);
        assertTrue(ok);
    }

    function _pathDigest(uint32 eid) internal view returns (bytes32 h) {
        h = keccak256(abi.encode(br[0].peers(eid), br[0].enforcedOptions(eid), br[0].paused(eid), br[0].feeBps(eid), br[0].sendLibrary(eid), br[0].receiveLibrary(eid)));
        h = keccak256(abi.encode(h, br[0].availableOut(eid), br[0].availableIn(eid), br[0].availableInstant(eid), br[0].breakerBuckets(eid)));
        (uint40 day, bool tripped, uint64 b, uint32 d, uint40 cut) = br[0].breakers(eid);
        h = keccak256(abi.encode(h, day, tripped, b, d, cut));
        // the receive grace (internal): mappings at slots 14 and 15 (forge inspect ImdBridge storageLayout)
        h = keccak256(abi.encode(h, vm.load(address(br[0]), keccak256(abi.encode(uint256(eid), uint256(14)))), vm.load(address(br[0]), keccak256(abi.encode(uint256(eid), uint256(15))))));
    }

    // ---------------------------------------------------------------- isolation, differential

    bytes32 internal _obs; // what path B's users saw
    uint256[] internal _pk; // path B's inbound packets, in order

    /// PROPERTY I as a differential: the same path-B history alone, and interleaved with arbitrary path-A traffic and every
    /// instant act of the Safe on A, gives path B the same state, the same claims, the same results.
    function testFuzz_oneWorldsIncidentIsNotTheOthers(uint256 seed, bool aIsBase) public {
        uint256 a = aIsBase ? 2 : 1;
        uint256 snap = vm.snapshotState();
        bytes32 alone = _run(seed, a, 3 - a, false);
        vm.revertToState(snap);
        bytes32 together = _run(seed, a, 3 - a, true);
        assertEq(together, alone, "path A's traffic or incident reached path B");
    }

    function _see(bytes memory x) internal {
        _obs = keccak256(abi.encode(_obs, x));
    }

    function _run(uint256 seed, uint256 a, uint256 b, bool withA) internal returns (bytes32) {
        _obs = 0;
        delete _pk;
        for (uint256 s; s < 24; ++s) {
            if (withA) _actA(a, uint256(keccak256(abi.encode(seed, s, "A"))));
            _actB(b, uint256(keccak256(abi.encode(seed, s))));
        }
        _see(abi.encode(_pathDigest(ep[b].eid())));
        for (uint256 i; i < _pk.length; ++i) _seeClaim(b, _pk[i]);
        return _obs;
    }

    function _seeClaim(uint256 b, uint256 p) internal {
        (address to, uint48 amtSD, uint40 at, uint8 st) = br[0].claims(ep[b].eid(), _key(b, p));
        _see(abi.encode(to, amtSD, at, st));
    }

    function _actB(uint256 b, uint256 r) internal {
        uint32 eid = ep[b].eid();
        uint256 op = r % 5;
        uint256 amt = 10e18 + (r >> 8) % 12_000e18 / 1e12 * 1e12;
        address bob = makeAddr("bob");
        if (op == 0) {
            (uint256 p, bool ok) = _inbound(b, bob, amt);
            _pk.push(p);
            _see(abi.encode(ok));
        } else if (op == 1) {
            _see(abi.encode(_send(eid, amt)));
        } else if (op == 2 && _pk.length != 0) {
            bytes32 k = _key(b, _pk[(r >> 16) % _pk.length]);
            (bool ok,) = address(br[0]).call(abi.encodeCall(ImdBridge.claim, (eid, k)));
            _see(abi.encode(ok));
        } else if (op == 3) {
            vm.warp(vm.getBlockTimestamp() + (r >> 8) % 30 hours);
        } else if (op == 4 && _pk.length != 0 && r >> 8 & 7 == 0) {
            bytes32 k = _key(b, _pk[(r >> 16) % _pk.length]);
            vm.prank(safe);
            br[0].cancelClaim(eid, k);
        }
        _see(abi.encode(tok[0].balanceOf(bob)));
    }

    function _actA(uint256 a, uint256 r) internal {
        uint32 eid = ep[a].eid();
        uint256 op = r % 9;
        uint256 amt = 10e18 + (r >> 8) % 60_000e18 / 1e12 * 1e12;
        if (op == 0 || op == 8) {
            (uint256 p,) = _inbound(a, makeAddr("attacker"), amt);
            bytes32 k = _key(a, p);
            bytes32 ph = ep[a].payloadHashOf(p);
            if (r >> 9 & 3 == 0) {
                vm.prank(safe);
                br[0].cancelClaim(eid, k);
            }
            if (r >> 11 & 3 == 0) {
                vm.startPrank(safe);
                br[0].voidPayload(ph);
                br[0].refuse(eid, _b32(address(br[a])), uint64(1 + (r >> 13) % 20), ph);
                vm.stopPrank();
            }
            (bool c,) = address(br[0]).call(abi.encodeCall(ImdBridge.claim, (eid, k)));
            c;
        } else if (op == 1) {
            _send(eid, amt);
        } else if (op == 2) {
            vm.prank(safe);
            br[0].pause(eid);
        } else if (op == 3) {
            vm.prank(safe);
            br[0].tripBreaker(eid);
        } else if (op == 4) {
            vm.prank(safe);
            br[0].tighten(eid, (r >> 8) % 5_000e18 / 1e12 * 1e12, 1 hours + (r >> 40) % 7 days, 0, uint40(vm.getBlockTimestamp() - 1 hours));
        } else if (op == 5) {
            vm.prank(safe); // a governance proposal on A pending (its slot is shared: see the liveness test)
            try Gov.tlOf(address(br[0])).queue(address(br[0]), abi.encode(uint8(7), eid, uint256(10))) {} catch {}
        } else if (op == 6) {
            Gov.asGov(address(br[0])); try Gov.tlOf(address(br[0])).execute(Gov.idOf(address(br[0]))) {} catch {}
        }
    }

    // ---------------------------------------------------------------- an incident on one path, stepwise

    /// A forged stream on Base: the Safe's whole instant response there; 4663 goes on minting, queueing, claiming, sending.
    function test_incidentOnBase4663CarriesOn() public {
        uint256 honestAmount = LzPaths.INSTANT_CAP + 1_000e18; // over 4663's instant cap: queued whole
        (uint256 honest,) = _inbound(1, alice, honestAmount); // 4663: queued before the incident
        _inbound(2, makeAddr("thief"), LzPaths.INSTANT_CAP); // Base: forged, C at once
        (uint256 f2,) = _inbound(2, makeAddr("thief"), 10_000e18); // queued (under the breaker and the 50,000 limit)
        (bytes32 k2, bytes32 h2) = (_key(2, f2), ep[2].payloadHashOf(f2));
        vm.startPrank(safe);
        br[0].pause(BS);
        br[0].tighten(BS, 0, 0, 0, uint40(block.timestamp));
        br[0].tripBreaker(BS);
        br[0].cancelClaim(BS, k2);
        br[0].voidPayload(h2);
        vm.stopPrank();
        (, bool ok) = _inbound(2, makeAddr("thief"), 100e18);
        assertFalse(ok, "Base is closed");
        assertFalse(_send(BS, 100e18), "and sends to it");
        (, bool ok1) = _inbound(1, alice, LzPaths.INSTANT_CAP);
        assertTrue(ok1);
        assertEq(tok[0].balanceOf(alice), LzPaths.INSTANT_CAP, "4663's own instant cap, whole: Base's use of its own does not count");
        assertTrue(_send(RH, 10_000e18));
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        br[0].claim(RH, _key(1, honest));
        assertEq(tok[0].balanceOf(alice), honestAmount + LzPaths.INSTANT_CAP);
        vm.expectRevert();
        br[0].claim(BS, k2);
    }

    // ---------------------------------------------------------------- what IS shared

    /// (1) The void is by payload hash on every path. A compromised DVN set on ONE path can replay an honest packet of the OTHER
    /// (same guid and message, its own nonce): voiding that hash refuses the honest one too. The answer is the same as for a
    /// replay on one path: refuse it at the forged nonce, never a void. The watcher compares a suspect hash with
    /// EVERY peer's Sent before it advises a void.
    function test_crossPathReplayIsRefusedNotVoided() public {
        // an honest Base packet waits (the path is paused for a moment), its bytes are replayed on 4663's path
        vm.prank(safe);
        br[0].pause(BS);
        (uint256 h,) = _inbound(2, alice, 1_000e18);
        bytes32 hash = ep[2].payloadHashOf(h);
        (,,,, bytes32 guid, bytes memory message,,) = ep[2].packets(h);
        // the same payload hash verified on the 4663 path at nonce 1
        vm.prank(address(ep[1]));
        ep[0].verify(_origin(1, 1), address(br[0]), hash);
        // VOID: the honest one is refused too once Base reopens
        uint256 snap = vm.snapshotState();
        vm.prank(safe);
        br[0].voidPayload(hash);
        _apply(br[0], abi.encode(uint8(5), BS));
        assertFalse(ep[2].deliver(h), "the honest Base packet is refused by a void aimed at its 4663 replay");
        vm.revertToState(snap);
        // refused at 4663's nonce (instant): the honest Base packet runs, the replay never does
        vm.prank(safe);
        br[0].refuse(RH, _b32(address(br[1])), 1, hash);
        try ep[0].lzReceive(_origin(1, 1), address(br[0]), guid, message, "") {
            assertTrue(false, "the replay ran on 4663's path");
        } catch {}
        _apply(br[0], abi.encode(uint8(5), BS));
        assertTrue(ep[2].deliver(h), "the honest packet runs on its own path");
    }

    function _origin(uint256 i, uint64 n) internal view returns (Origin memory) {
        return Origin(ep[i].eid(), _b32(address(br[i])), n);
    }

    /// (2) One governance slot per bridge: a pending act on one path makes the next wait (or share its BATCH). The Safe's instant
    /// acts need no slot, and a cancel frees it at once.
    function test_oneSlotBothPathsButBatchCarriesBoth() public {
        vm.startPrank(safe);
        Gov.clear(address(br[0]));
        br[0].pause(RH);
        Gov.clear(address(br[0]));
        br[0].pause(BS);
        // the structure pass: the bridge holds no slot (two lone UNPAUSEs could be queued side by side); a BATCH still
        // carries both paths in one operation.
        bytes[] memory items = new bytes[](2);
        items[0] = abi.encode(uint8(5), RH);
        items[1] = abi.encode(uint8(5), BS);
        Gov.tlOf(address(br[0])).queue(address(br[0]), abi.encode(uint8(6), items));
        br[0].voidPayload(keccak256("x")); // instant acts run meanwhile and touch nothing queued
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(br[0]));
        assertFalse(br[0].paused(RH) || br[0].paused(BS));
    }

    /// (3) Two whole path files in one proposal (12 items, one 48 h window) land as each alone would.
    function test_twoPathsInOneBatch() public {
        _setUpThree();
        bytes[] memory items = new bytes[](12);
        for (uint256 k; k < 2; ++k) {
            uint256 id = k == 0 ? LzChains.ROBINHOOD : LzChains.BASE;
            bytes[] memory six = LzPaths.batchItems(1, id, LzPaths.setPath(1, id, _b32(address(br[k + 1]))));
            for (uint256 j; j < 6; ++j) items[6 * k + j] = six[j];
        }
        _apply(br[0], abi.encode(uint8(6), items));
        assertEq(br[0].peers(RH), _b32(address(br[1])));
        assertEq(br[0].peers(BS), _b32(address(br[2])));
        assertEq(br[0].availableIn(RH), LzPaths.LIMIT);
        assertEq(br[0].availableIn(BS), LzPaths.LIMIT);
    }

    /// (4) The sums: received / sent / queued count both paths once each (the supply equation's terms).
    function test_sumsCountBothPaths() public {
        _inbound(1, alice, 2_000e18);
        _inbound(2, alice, 2_500e18); // at once (each path's own instant cap: 10,000 since 2026-11-30)
        _inbound(1, alice, 10_000e18); // queued (over 4663's 8,000 of instant room left)
        _inbound(2, alice, 9_000e18); // queued (over Base's 7,500 left; inside its 50,000 limit)
        assertEq(br[0].received(), 4_500e18);
        assertEq(br[0].queued(), 19_000e18);
        uint256 minted = tok[0].totalSupply();
        assertEq(minted, 4_500e18);
        _send(RH, 100e18);
        _send(BS, 200e18);
        assertEq(br[0].sent(), 300e18);
    }
}
