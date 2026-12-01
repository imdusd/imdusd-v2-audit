// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {console2} from "forge-std/console2.sol";
import {ImdBridge} from "../../src/bridge/ImdBridge.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {Parameters} from "../../src/Parameters.sol";
import {LzChains, LzPaths} from "../LzPaths.sol";
import {EthEntry, RobinhoodEntry, BaseChainEntry} from "./LaunchBase.sol";
import {SafeBatch} from "./SafeBatch.s.sol";

/// @notice The Safe's bridge acts on ONE chain, as Safe Transaction Builder files, each SIMULATED FROM THAT CHAIN'S SAFE first and
/// applied in the simulation after its timelock (nothing is broadcast). SET_BRIDGE is once per chain; the path and open files
/// are PER REMOTE (LAUNCH_REMOTES = one config name; several comma-separated in one proposal only with LAUNCH_MULTI_REMOTE=yes,
/// as the bridge has one pending slot, one file per remote means the next path's file waits for the last to apply).
/// Topology: a star (LzPaths): on Ethereum the remotes are robinhood, base, ...; everywhere else the one remote is eth, and any
/// other pair is refused (NotAPath).
///
///   LAUNCH_REMOTES=base LAUNCH_PEERS=<Base's ImdBridge> forge script script/launch/BridgeBatch.s.sol:BridgeBatch<Eth|...> --sig "path()"
///       (launch.sh bridgepath base)  file B2-<remotes>: ImdBridge.pause(eid) per remote, then ONE propose(BATCH) holding each
///       remote's six items (LzPaths.batchItems): SET_PATH (peer = the far ImdBridge, limits, enforced lzReceive options), the delay
///       settings, both library pins (grace 0), executor + ULN config (3 REQUIRED DVNs, NIL optional, the source chain's
///       confirmations). Reversible: until SET_BRIDGE the bridge mints nothing. A REVIEW BEFORE WAVE 5b: the path is created
///       PAUSED (instant, the same Safe transaction) and stays closed until its file B3.
///       ADDING A REMOTE LATER touches no live path: the simulation compares every other path's raw state before and after.
///
///   ... --sig "setBridge()"   (launch.sh setbridge)  file B1, ONCE PER CHAIN: Parameters.propose(SET_BRIDGE, ImdBridge).
///       ImdUSD.setBridge works ONCE (AlreadySet): the bridge becomes imdUSD's minter for good, only pausable. Refused unless
///       LAUNCH_BRIDGE_RECHECK=clean: write it only after the bridge re-check came back clean.
///
///   LAUNCH_REMOTES=base LAUNCH_SWEEP_DONE=base ... --sig "open()"   (launch.sh bridgeopen base)  file B3-<remotes>:
///       ImdBridge.propose(UNPAUSE), one BATCH for several. Refused unless SET_BRIDGE has APPLIED on this chain, each path is set
///       and paused, and LAUNCH_SWEEP_DONE names exactly the same remotes: the Safe has done the VOID SWEEP of each of those
///       paths (voidPayload of every payload the endpoint stores for it that no peer Sent matches at that nonce; for a replay of
///       an honest packet of ANY peer: hold + RELEASE 0, ImdBridge header) after SET_BRIDGE applied. UNPAUSE restarts the instant
///       allowance empty. UNPAUSE may not share a BATCH with a path change for the same eid; other remotes are fine.
///
/// ORDER: B2 (path, paused) and B1 (SET_BRIDGE) in either order, then the sweep, then B3 (48 h). All proposals wait 48 h;
/// anyone applies after. Value crosses a path only once SET_BRIDGE x2, path x2 and UNPAUSE x2 have applied at its two ends.
/// Files go to LAUNCH_SAFE_DIR/.
abstract contract BridgeBatch is SafeBatch {
    function _start() internal returns (ImdUSD usd, Parameters p, ImdBridge b, string memory dir) {
        dir = _dir(); // checks the plan landed
        (usd, p, b) = (_usd(), _params(), _bridge());
        require(address(b) != address(0), "no bridge in the plan");
    }

    function _local() internal pure returns (uint256) {
        return config().chain.chainId;
    }

    /// @dev The remotes named by LAUNCH_REMOTES; each must have a path with this chain (the star).
    function _remotes() internal view returns (LzChains.Chain[] memory r, string memory label) {
        string[] memory names = vm.envString("LAUNCH_REMOTES", ",");
        require(names.length != 0, "LAUNCH_REMOTES: the remote's config name (eth, robinhood, base), or several");
        // ONE remote per proposal by default. Two remotes' B2 is ~5.5 KB = ~174 new storage slots in Governed's
        // pending payload (one remote ~89): under Glamsterdam's state-gas pricing it may not fit one transaction, and one
        // file per path keeps each path's 48 h and its review separate. Several only on purpose: LAUNCH_MULTI_REMOTE=yes.
        require(
            names.length == 1 || keccak256(bytes(vm.envOr("LAUNCH_MULTI_REMOTE", string("")))) == keccak256("yes"),
            "LAUNCH_REMOTES: one remote per bridge proposal (several in one only with LAUNCH_MULTI_REMOTE=yes)"
        );
        r = new LzChains.Chain[](names.length);
        for (uint256 i; i < names.length; ++i) {
            r[i] = LzChains.byName(bytes32(bytes(names[i])));
            LzPaths.link(_local(), r[i].chainId); // reverts NotAPath
            for (uint256 j; j < i; ++j) require(r[j].eid != r[i].eid, "LAUNCH_REMOTES names a remote twice");
            label = string.concat(label, i == 0 ? "" : "+", names[i]);
        }
    }

    /// @notice File B2 (see the contract note).
    function path() external {
        (,, ImdBridge b, string memory dir) = _start();
        (LzChains.Chain[] memory r, string memory label) = _remotes();
        address[] memory peers = vm.envAddress("LAUNCH_PEERS", ",");
        require(peers.length == r.length, "LAUNCH_PEERS: one ImdBridge address per remote, in the same order");
        if (b.pendingEta() != 0) return console2.log("file B2 not written: a proposal is pending on the bridge (apply or cancel it first)");
        bytes[] memory items = new bytes[](6 * r.length);
        Tx[] memory t = new Tx[](r.length + 1);
        string memory what;
        for (uint256 i; i < r.length; ++i) {
            require(peers[i] != address(0) && peers[i] != address(b), "LAUNCH_PEERS: the FAR chain's ImdBridge");
            if (b.peers(r[i].eid) != bytes32(0)) {
                return console2.log("file B2 not written: the path is already set", vm.toString(b.peers(r[i].eid)));
            }
            bytes32 peer32 = bytes32(uint256(uint160(peers[i])));
            bytes[] memory six =
                LzPaths.batchItems(_local(), r[i].chainId, LzPaths.setPath(_local(), r[i].chainId, peer32));
            for (uint256 j; j < 6; ++j) items[6 * i + j] = six[j];
            t[i] = Tx(address(b), abi.encodeWithSignature("pause(uint32)", r[i].eid)); // created closed
        }
        t[r.length] = Tx(address(b), abi.encodeWithSignature("propose(bytes)", abi.encode(uint8(6), items)));
        bytes32 live = _otherPaths(b, r);
        uint256 at = vm.getBlockTimestamp();
        _exec(t);
        _applyBridge(b);
        require(_otherPaths(b, r) == live, "simulated: another path's state changed");
        for (uint256 i; i < r.length; ++i) {
            _checkPath(b, r[i], bytes32(uint256(uint160(peers[i]))));
            what = string.concat(what, i == 0 ? "" : " ", _describe(b, r[i], peers[i]));
        }
        _writeFile(
            dir,
            string.concat("B2-", label),
            at,
            string.concat("Bridge path(s) to ", label, ": peer, limits, libraries, 3 DVNs"),
            string.concat(
                "ImdBridge.propose(BATCH). ", what,
                " Pauses each path first: it stays CLOSED until its file B3 (after SET_BRIDGE and the void sweep). ",
                "Anyone calls ImdBridge.applyPending() 48 h after it executes."
            ),
            config().governor,
            t
        );
    }

    function _checkPath(ImdBridge b, LzChains.Chain memory r, bytes32 peer32) internal view {
        require(b.peers(r.eid) == peer32, "simulated: peer");
        require(b.sendLibrary(r.eid) != address(0) && b.receiveLibrary(r.eid) != address(0), "simulated: libraries pinned");
        require(b.configured(b.sendLibrary(r.eid), r.eid) && b.configured(b.receiveLibrary(r.eid), r.eid), "simulated: ULN configs set");
        require(keccak256(b.enforcedOptions(r.eid)) == keccak256(LzPaths.enforcedOptions(r.chainId)), "simulated: enforced options");
        require(b.availableOut(r.eid) != 0 && b.availableIn(r.eid) != 0, "simulated: limits");
        require(b.paused(r.eid), "simulated: path paused until SET_BRIDGE, the void sweep and file B3");
        require(_delayIs(b, r), "simulated: delay settings (instant cap, claim delay, queue breaker)");
    }

    /// @dev What the signers read about the path, built from the SIMULATED bridge (its full windows after apply) and the one
    /// source of the settings, so the description cannot drift from the payload (wave-5 pre-fix 4).
    function _describe(ImdBridge b, LzChains.Chain memory r, address peer) internal view returns (string memory) {
        LzPaths.Link memory l = LzPaths.link(_local(), r.chainId);
        return string.concat(
            string.concat(
                "[eid ", vm.toString(uint256(r.eid)), ": peer ", vm.toString(peer), ", limits ", vm.toString(b.availableOut(r.eid) / 1e18),
                " out / ", vm.toString(b.availableIn(r.eid) / 1e18), " in imdUSD per ", vm.toString(l.window / 1 hours), " h, lzReceive gas ",
                vm.toString(uint256(r.receiveGas))
            ),
            string.concat(
                "; instant cap ", vm.toString(l.instantCap / 1e18), "/day, claim delay ", vm.toString(l.claimDelay / 1 hours),
                " h, queue breaker ", vm.toString(l.queueBreaker / 1e18), " over 4 UTC days; confirmations ",
                vm.toString(uint256(LzChains.byId(_local()).confirmations)), " out / ", vm.toString(uint256(r.confirmations)), " in; 3 required DVNs, optional NIL]"
            )
        );
    }

    function _delayIs(ImdBridge b, LzChains.Chain memory r) internal view returns (bool) {
        LzPaths.Link memory l = LzPaths.link(_local(), r.chainId);
        (,, uint64 capSD) = b.instantIn(r.eid);
        (,,, uint64 breakerSD, uint32 delay,,) = b.breakers(r.eid);
        return uint256(capSD) * 1e12 == l.instantCap && delay == l.claimDelay && uint256(breakerSD) * 1e12 == l.queueBreaker;
    }

    /// @dev The RAW state of every path of this chain that is not in `r` (no decayed figure: time alone must not move it).
    function _otherPaths(ImdBridge b, LzChains.Chain[] memory r) internal view returns (bytes32 h) {
        uint256[] memory all = LzPaths.remotes(_local());
        for (uint256 i; i < all.length; ++i) {
            uint32 eid = LzChains.byId(all[i]).eid;
            bool mine;
            for (uint256 j; j < r.length; ++j) mine = mine || r[j].eid == eid;
            if (!mine) h = keccak256(abi.encode(h, _raw(b, eid)));
        }
    }

    function _raw(ImdBridge b, uint32 eid) internal view returns (bytes32 h) {
        string[11] memory keyed = [
            "peers(uint32)", "enforcedOptions(uint32)", "paused(uint32)", "outbound(uint32)", "inbound(uint32)", "feeBps(uint32)",
            "sendLibrary(uint32)", "receiveLibrary(uint32)", "instantIn(uint32)", "breakers(uint32)", "breakerBuckets(uint32)"
        ];
        for (uint256 i; i < keyed.length; ++i) {
            (bool ok, bytes memory v) = address(b).staticcall(abi.encodeWithSignature(keyed[i], eid));
            require(ok, keyed[i]);
            h = keccak256(abi.encode(h, v));
        }
        h = keccak256(abi.encode(h, b.configured(b.sendLibrary(eid), eid), b.configured(b.receiveLibrary(eid), eid)));
    }

    /// @notice File B1, SET_BRIDGE (see the contract note): once per chain, only with LAUNCH_BRIDGE_RECHECK=clean.
    function setBridge() external {
        require(
            keccak256(bytes(vm.envOr("LAUNCH_BRIDGE_RECHECK", string("")))) == keccak256("clean"),
            "SET_BRIDGE is one-time: set LAUNCH_BRIDGE_RECHECK=clean only once the bridge re-check (07 O11) is clean"
        );
        (ImdUSD usd, Parameters p, ImdBridge b, string memory dir) = _start();
        if (usd.bridge() != address(0)) return console2.log("file B1 not written: imdUSD's bridge is already set", usd.bridge());
        if (p.locked() & ((uint256(1) << p.SET_BRIDGE()) | (uint256(1) << p.BATCH())) != 0) {
            return console2.log("file B1 not written: a proposal on chain holds SET_BRIDGE");
        }
        uint256 at = vm.getBlockTimestamp();
        Tx[] memory t = new Tx[](1);
        t[0] = Tx(address(p), abi.encodeWithSignature("propose(bytes)", abi.encode(p.SET_BRIDGE(), address(b))));
        _exec(t);
        _applyParams(address(p), p.SET_BRIDGE());
        require(usd.bridge() == address(b) && usd.isMinter(address(b)), "simulated: SET_BRIDGE");
        // C2: the minters are exactly the Ledger, the hub and this bridge.
        require(usd.isMinter(_piece("Ledger")) && usd.isMinter(address(_hub())), "simulated: Ledger and hub stay minters");
        _writeFile(
            dir,
            "B1",
            at,
            string.concat("ONE-TIME, FINAL: imdUSD bridge = ", vm.toString(address(b))),
            string.concat(
                "Parameters.propose(SET_BRIDGE, ImdBridge ", vm.toString(address(b)),
                "). ImdUSD.setBridge works once: this bridge becomes imdUSD's minter for good (pausable, never replaceable), for every path it has or ever gets. ",
                "Written only after the bridge re-check was declared clean. Anyone calls Parameters.applyPending() 48 h after it executes."
            ),
            config().governor,
            t
        );
    }

    /// @notice File B3, UNPAUSE of the named path(s) (see the contract note).
    function open() external {
        (ImdUSD usd,, ImdBridge b, string memory dir) = _start();
        (LzChains.Chain[] memory r, string memory label) = _remotes();
        require(usd.bridge() == address(b), "file B3: SET_BRIDGE (file B1) has not applied on this chain");
        require(
            keccak256(bytes(vm.envOr("LAUNCH_SWEEP_DONE", string("")))) == keccak256(bytes(vm.envString("LAUNCH_REMOTES"))),
            "file B3: do the void sweep of EACH path first (voidPayload of every stored payload no peer Sent matches at its nonce), then LAUNCH_SWEEP_DONE=<the same remotes>"
        );
        if (b.pendingEta() != 0) return console2.log("file B3 not written: a proposal is pending on the bridge (apply or cancel it first)");
        bytes[] memory items = new bytes[](r.length);
        for (uint256 i; i < r.length; ++i) {
            require(b.peers(r[i].eid) != bytes32(0) && b.paused(r[i].eid), "file B3: the path (file B2) is not set, or not paused");
            items[i] = abi.encode(uint8(5), r[i].eid);
        }
        bytes32 live = _otherPaths(b, r);
        uint256 at = vm.getBlockTimestamp();
        Tx[] memory t = new Tx[](1);
        t[0] = Tx(address(b), abi.encodeWithSignature("propose(bytes)", r.length == 1 ? items[0] : abi.encode(uint8(6), items)));
        _exec(t);
        _applyBridge(b);
        require(_otherPaths(b, r) == live, "simulated: another path's state changed");
        for (uint256 i; i < r.length; ++i) {
            require(!b.paused(r[i].eid), "simulated: path open");
            require(b.availableInstant(r[i].eid) == 0, "simulated: the instant allowance starts empty at the reopening");
        }
        _writeFile(
            dir,
            string.concat("B3-", label),
            at,
            string.concat("Open the bridge path(s) to ", label, " (UNPAUSE)"),
            "ImdBridge.propose(UNPAUSE). Only after SET_BRIDGE applied on this chain and the void sweep. The instant allowance starts empty and refills over a day. Anyone calls ImdBridge.applyPending() 48 h after it executes.",
            config().governor,
            t
        );
    }

    /// @dev 48 h later anyone applies; one second earlier is refused first.
    function _applyBridge(ImdBridge b) internal {
        uint256 eta = b.pendingEta();
        vm.warp(eta - 1);
        (bool early,) = address(b).call(abi.encodeWithSignature("applyPending()"));
        require(!early, "simulated: bridge applied before the timelock");
        vm.warp(eta);
        vm.prank(address(0xdead));
        b.applyPending();
    }
}

contract BridgeBatchEth is BridgeBatch, EthEntry {}

contract BridgeBatchRobinhood is BridgeBatch, RobinhoodEntry {}

contract BridgeBatchBaseChain is BridgeBatch, BaseChainEntry {}
