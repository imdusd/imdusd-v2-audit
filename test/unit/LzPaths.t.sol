// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {LzChains, LzPaths} from "../../script/LzPaths.sol";
import {GoldenRobinhoodPath} from "../golden/GoldenRobinhoodPath.sol";
import {SetConfigParam} from "layerzero-v2/protocol/interfaces/IMessageLibManager.sol";
import {TwoChains} from "../utils/TwoChains.sol";
import {ImdBridge, IMintableBurnable} from "../../src/bridge/ImdBridge.sol";

/// @notice THE GENERIC PATH BUILDER (script/LzPaths.sol). Two kinds of proof:
///  - GOLDEN: for Ethereum-4663 it produces, byte for byte, what the hand-written builder produced (test/golden, frozen).
///  - PROPERTIES over EVERY declared path (both sides of every Link): limits mirror; a message's confirmations are the same number
///    at the sender's send library and the receiver's receive library, at or over the bridge's floors; the same three DVN
///    OPERATORS on both sides; DVNs strictly ascending; optional NIL; pins before config, on the configured libraries; the launch
///    delay settings; the enforced options with the destination's gas; the star (no path but to Ethereum).
contract LzPathsTest is TwoChains {
    struct Path {
        uint8 kind;
        uint32 eid;
        bytes32 peer;
        uint256 outLimit;
        uint256 outWindow;
        uint256 inLimit;
        uint256 inWindow;
        bytes options;
    }

    struct Side {
        LzChains.Chain local;
        LzChains.Chain remote;
        Path path;
        bytes[] items;
        LzPaths.UlnConfig sendUln;
        LzPaths.UlnConfig receiveUln;
        LzPaths.ExecutorConfig exec;
    }

    // ---------------------------------------------------------------- the breaker-vs-limit rule

    /// RULE (an internal review, then a governance decision / a review before wave 6): on every declared
    /// path, in both directions, the most the limiter can pass inside the breaker's window (limit + limit x span / window, the
    /// RateLimiter's own bound) is at most the queue breaker, so traffic the limit accepts can never trip a breaker: the
    /// limiter refuses at the source first. (Was: breaker >= limit, which held for ONE message only: two in-limit transfers of
    /// 11,010 two minutes apart, or 6,500 a day for four days, tripped a path.)
    function test_breakerNeverBelowTheDailyLimit() public pure {
        LzPaths.Link[] memory l = LzPaths.links();
        for (uint256 i; i < l.length; ++i) {
            uint256 w = l[i].window;
            assertGe(w, 1 hours, "window under ImdBridge's MIN_WINDOW");
            assertLe(w, 7 days, "window over ImdBridge's MAX_WINDOW");
            uint256 span = LzPaths.BREAKER_SPAN;
            assertLe(l[i].toEthereum + l[i].toEthereum * span / w, l[i].queueBreaker, "into Ethereum: the limit can queue past the breaker");
            assertLe(l[i].fromEthereum + l[i].fromEthereum * span / w, l[i].queueBreaker, "out of Ethereum: the limit can queue past the breaker");
            // and still one message the size of the old rule fits under the breaker
            assertGe(l[i].queueBreaker, l[i].toEthereum, "breaker below the limit into Ethereum");
            assertGe(l[i].queueBreaker, l[i].fromEthereum, "breaker below the limit out of Ethereum");
        }
        LzChains.Chain[] memory c = LzChains.all();
        assertEq(l.length, c.length - 1, "every chain beside Ethereum has its path checked");
    }

    // ---------------------------------------------------------------- golden

    /// DELIBERATE CHANGES since the frozen copy, and ONLY these (each is checked word by word: every other 32-byte word of every
    /// item is identical, so nothing else of the 4663 path moved):
    ///  - 2026-11-25 (governance): instant cap 5,000 -> 2,500 and queue breaker 50,000 -> 25,000 per path (the SET_DELAY item: two words).
    ///  - 2026-11-25 (measured 2026-11-29): confirmations of a message LEAVING 4663, 20 -> 18,000 (property F: LzChains
    ///    .ROBINHOOD_CONFIRMATIONS); one word per side: 4663's send-library ULN, Ethereum's receive-library ULN. Ethereum's 15 is
    ///    unchanged.
    ///  - 2026-11-29 (an internal review): daily limit 50,000 -> 25,000 each way per path (= the
    ///    breaker); the SET_PATH item: two words (out and in limit).
    ///  - 2026-11-30 (a governance decision, a review before wave 6): at most 25,000 in any four days = limit 12,500 over a
    ///    4-day window each way per path; the SET_PATH item: four words (out limit and window, in limit and window).
    ///  - 2026-11-30 (governance, later the same day): limit 50,000 per 4-day window each way, instant cap 10,000, breaker
    ///    100,000 per path. Against the golden copy the limit words are back at their frozen 50,000, so the SET_PATH item differs
    ///    in TWO words only (out and in window, 1 day -> 4 days); the SET_DELAY item in its cap (5,000 -> 10,000) and breaker
    ///    (50,000 -> 100,000) words.
    function testFuzz_goldenEthereum4663(bytes32 peer) public pure {
        _goldenSide(
            LzPaths.launchBatch(LzChains.ROBINHOOD, LzChains.ETHEREUM, peer),
            GoldenRobinhoodPath.launchBatch4663(GoldenRobinhoodPath.mainnetPath(peer)),
            "4663's batch"
        );
        _goldenSide(
            LzPaths.launchBatch(LzChains.ETHEREUM, LzChains.ROBINHOOD, peer),
            GoldenRobinhoodPath.launchBatchMainnet(GoldenRobinhoodPath.robinhoodPathOnMainnet(peer)),
            "Ethereum's batch"
        );
        _limitDiff(LzPaths.setPath(LzChains.ROBINHOOD, LzChains.ETHEREUM, peer), GoldenRobinhoodPath.mainnetPath(peer));
        _limitDiff(LzPaths.setPath(LzChains.ETHEREUM, LzChains.ROBINHOOD, peer), GoldenRobinhoodPath.robinhoodPathOnMainnet(peer));
        assertEq(LzPaths.enforcedOptions(LzChains.ROBINHOOD), GoldenRobinhoodPath.enforcedOptions());
        (bytes memory s, bytes memory r) = LzPaths.config(LzChains.ROBINHOOD, LzChains.ETHEREUM);
        (bytes memory gs, bytes memory gr) = GoldenRobinhoodPath.lzConfig4663();
        _configDiff(s, gs, r, gr, "4663's config");
        (s, r) = LzPaths.config(LzChains.ETHEREUM, LzChains.ROBINHOOD);
        (gs, gr) = GoldenRobinhoodPath.lzConfigMainnet();
        _configDiff(s, gs, r, gr, "Ethereum's config");
    }

    /// @dev The launch BATCH against the golden one: path and both pins identical; the delay item differs exactly in its cap and
    /// breaker words; the two config items as `_configDiff`.
    function _goldenSide(bytes memory got, bytes memory golden, string memory what) internal pure {
        (uint8 k, bytes[] memory a) = abi.decode(got, (uint8, bytes[]));
        (uint8 gk, bytes[] memory g) = abi.decode(golden, (uint8, bytes[]));
        assertEq(k, gk, what);
        assertEq(a.length, 6, what);
        assertEq(g.length, 6, what);
        _limitDiff(a[0], g[0]);
        assertEq(a[2], g[2], "send pin");
        assertEq(a[3], g[3], "receive pin");
        // SET_DELAY = (kind, eid, cap, delay, breaker, cutoff, version): words 2 and 4 changed, nothing else
        (uint256[] memory at, uint256[] memory was, uint256[] memory is_) = _wordDiffs(a[1], g[1]);
        assertEq(at.length, 2, "SET_DELAY: two words changed");
        assertEq(at[0], 2);
        assertEq(was[0], 5_000e18, "instant cap was");
        assertEq(is_[0], 10_000e18, "instant cap");
        assertEq(at[1], 4);
        assertEq(was[1], 50_000e18, "queue breaker was");
        assertEq(is_[1], 100_000e18, "queue breaker");
        _configDiff(a[4], g[4], a[5], g[5], what);
    }

    /// @dev SET_PATH against the golden one: exactly two words differ, the out and in windows (1 day -> 4 days); the limits are
    /// the golden 50,000 (now per 4-day window).
    function _limitDiff(bytes memory got, bytes memory golden) internal pure {
        (uint256[] memory at, uint256[] memory was, uint256[] memory is_) = _wordDiffs(got, golden);
        assertEq(at.length, 2, "SET_PATH: two words changed");
        for (uint256 i; i < 2; ++i) {
            assertEq(was[i], 1 days, "window was");
            assertEq(is_[i], 4 days, "window");
        }
        assertEq(LzPaths.LIMIT, 50_000e18, "limit = the golden copy's");
    }

    /// @dev The ULN/executor config items of one side: identical but for ONE word, 4663's confirmations 20 -> 18,000 (in the send
    /// item on 4663, in the receive item on Ethereum).
    function _configDiff(bytes memory s, bytes memory gs, bytes memory r, bytes memory gr, string memory what) internal pure {
        (uint256[] memory a1, uint256[] memory w1, uint256[] memory n1) = _wordDiffs(s, gs);
        (uint256[] memory a2, uint256[] memory w2, uint256[] memory n2) = _wordDiffs(r, gr);
        assertEq(a1.length + a2.length, 1, string.concat(what, ": exactly one word changed"));
        (uint256 was, uint256 is_) = a1.length == 1 ? (w1[0], n1[0]) : (w2[0], n2[0]);
        assertEq(was, 20, "4663's old confirmations");
        assertEq(is_, LzChains.ROBINHOOD_CONFIRMATIONS, "4663's confirmations now");
    }

    /// @dev The 32-byte words where `a` differs from `b` (same length required): index, old (b) and new (a) value.
    function _wordDiffs(bytes memory a, bytes memory b)
        internal
        pure
        returns (uint256[] memory at, uint256[] memory was, uint256[] memory is_)
    {
        assertEq(a.length, b.length, "same shape");
        assertEq(a.length % 32, 0);
        uint256 n = a.length / 32;
        (at, was, is_) = (new uint256[](n), new uint256[](n), new uint256[](n));
        uint256 m;
        for (uint256 i; i < n; ++i) {
            (uint256 x, uint256 y) = (_word(a, i), _word(b, i));
            if (x != y) (at[m], was[m], is_[m], m) = (i, y, x, m + 1);
        }
        assembly ("memory-safe") {
            mstore(at, m)
            mstore(was, m)
            mstore(is_, m)
        }
    }

    function _word(bytes memory a, uint256 i) internal pure returns (uint256 w) {
        assembly ("memory-safe") {
            w := mload(add(add(a, 32), mul(i, 32)))
        }
    }

    // ---------------------------------------------------------------- properties over every declared path

    function _side(uint256 local, uint256 remote, bytes32 peer) internal pure returns (Side memory x) {
        x.local = LzChains.byId(local);
        x.remote = LzChains.byId(remote);
        (uint8 kind, bytes[] memory items) = abi.decode(LzPaths.launchBatch(local, remote, peer), (uint8, bytes[]));
        assertEq(kind, 6, "a BATCH");
        assertEq(items.length, 6);
        x.items = items;
        (x.path.kind, x.path.eid, x.path.peer, x.path.outLimit, x.path.outWindow, x.path.inLimit, x.path.inWindow, x.path.options) =
            abi.decode(items[0], (uint8, uint32, bytes32, uint256, uint256, uint256, uint256, bytes));
        // pins (3, 4) BEFORE config (2, 2), in the batch order
        (uint8 k2, uint32 e2, address send) = abi.decode(items[2], (uint8, uint32, address));
        (uint8 k3, uint32 e3, address recv, uint256 grace) = abi.decode(items[3], (uint8, uint32, address, uint256));
        assertTrue(k2 == 3 && k3 == 4 && grace == 0, "library pins, no grace, before the config");
        assertTrue(e2 == x.remote.eid && e3 == x.remote.eid, "pins for this path");
        assertTrue(send == x.local.sendUln && recv == x.local.receiveUln, "the local chain's libraries");
        (uint8 k4, address l4, SetConfigParam[] memory sp) = abi.decode(items[4], (uint8, address, SetConfigParam[]));
        (uint8 k5, address l5, SetConfigParam[] memory rp) = abi.decode(items[5], (uint8, address, SetConfigParam[]));
        assertTrue(k4 == 2 && k5 == 2 && l4 == send && l5 == recv, "config on the pinned libraries");
        assertTrue(sp.length == 2 && rp.length == 1, "executor + ULN, ULN");
        assertTrue(sp[0].eid == x.remote.eid && sp[1].eid == x.remote.eid && rp[0].eid == x.remote.eid);
        assertTrue(sp[0].configType == 1 && sp[1].configType == 2 && rp[0].configType == 2);
        x.exec = abi.decode(sp[0].config, (LzPaths.ExecutorConfig));
        x.sendUln = abi.decode(sp[1].config, (LzPaths.UlnConfig));
        x.receiveUln = abi.decode(rp[0].config, (LzPaths.UlnConfig));
    }

    function _ulnOk(LzPaths.UlnConfig memory u, LzChains.Chain memory c) internal pure {
        assertEq(u.requiredDVNCount, 3);
        assertEq(u.requiredDVNs.length, 3);
        assertTrue(u.optionalDVNCount == 255 && u.optionalDVNThreshold == 0 && u.optionalDVNs.length == 0, "optional NIL");
        assertTrue(u.requiredDVNs[0] != address(0) && u.requiredDVNs[0] < u.requiredDVNs[1] && u.requiredDVNs[1] < u.requiredDVNs[2], "ascending");
        // exactly the three operators of this chain, by name
        for (uint256 i; i < 3; ++i) {
            address d = u.requiredDVNs[i];
            assertTrue(d == c.dvnLzLabs || d == c.dvnTwinstake || d == c.dvnP2p, "a DVN that is not one of the three operators");
        }
        assertTrue(c.dvnLzLabs != c.dvnTwinstake && c.dvnTwinstake != c.dvnP2p && c.dvnLzLabs != c.dvnP2p, "three operators");
    }

    function test_everyDeclaredPathHoldsTheProperties() public pure {
        LzPaths.Link[] memory links = LzPaths.links();
        assertEq(links.length + 1, LzChains.all().length, "one Link per chain beside Ethereum");
        bytes32 pa = bytes32(uint256(0xA));
        bytes32 pb = bytes32(uint256(0xB));
        for (uint256 i; i < links.length; ++i) {
            Side memory e = _side(LzChains.ETHEREUM, links[i].chainId, pb);
            Side memory s = _side(links[i].chainId, LzChains.ETHEREUM, pa);
            // SET_PATH
            assertTrue(e.path.kind == 1 && s.path.kind == 1 && e.path.eid == s.local.eid && s.path.eid == e.local.eid, "eids");
            assertTrue(e.path.peer == pb && s.path.peer == pa, "peers");
            assertEq(e.path.outLimit, s.path.inLimit, "Ethereum's out is the spoke's in");
            assertEq(e.path.inLimit, s.path.outLimit, "Ethereum's in is the spoke's out");
            assertTrue(e.path.outWindow == s.path.inWindow && e.path.inWindow == s.path.outWindow, "windows");
            assertTrue(e.path.outLimit != 0 && e.path.inLimit != 0, "open");
            assertLe(e.path.outLimit, 250_000_000e18, "MAX_LIMIT");
            assertLe(e.path.inLimit, 250_000_000e18, "MAX_LIMIT");
            // enforced options: type 3, executor, lzReceive, the DESTINATION's gas
            assertEq(e.path.options, abi.encodePacked(uint16(3), uint8(1), uint16(17), uint8(1), s.local.receiveGas));
            assertEq(s.path.options, abi.encodePacked(uint16(3), uint8(1), uint16(17), uint8(1), e.local.receiveGas));
            assertTrue(e.local.receiveGas >= 250_000 && s.local.receiveGas >= 250_000, "over the measured worst path");
            // confirmations: one number per direction, the same at both ends, at or over the bridge's floors
            assertEq(e.sendUln.confirmations, s.receiveUln.confirmations, "from Ethereum");
            assertEq(s.sendUln.confirmations, e.receiveUln.confirmations, "from the spoke");
            assertTrue(e.sendUln.confirmations == e.local.confirmations && s.sendUln.confirmations == s.local.confirmations);
            assertGe(e.sendUln.confirmations, 15);
            assertGe(s.sendUln.confirmations, 20);
            // DVNs, executor
            _ulnOk(e.sendUln, e.local);
            _ulnOk(e.receiveUln, e.local);
            _ulnOk(s.sendUln, s.local);
            _ulnOk(s.receiveUln, s.local);
            assertTrue(e.exec.executor == e.local.executor && s.exec.executor == s.local.executor && e.exec.executor != address(0));
            assertTrue(e.exec.maxMessageSize == 10_000 && s.exec.maxMessageSize == 10_000);
            // the delay settings, both sides, version 0 and no cutoff
            _delay(e.items[1], s.local.eid, links[i]);
            _delay(s.items[1], e.local.eid, links[i]);
        }
    }

    function _delay(bytes memory item, uint32 eid, LzPaths.Link memory l) internal pure {
        (uint8 k, uint32 e, uint256 cap, uint256 d, uint256 b, uint256 cut, uint256 ver) =
            abi.decode(item, (uint8, uint32, uint256, uint256, uint256, uint256, uint256));
        assertTrue(k == 15 && e == eid && cut == 0 && ver == 0);
        assertTrue(cap == l.instantCap && d == l.claimDelay && b == l.queueBreaker);
        assertTrue(cap != 0 && d >= 1 hours && b != 0 && cap % 1e12 == 0 && b % 1e12 == 0);
    }

    /// The contract writes its own defaults (internal constants, to fit the bridge's size limit) at a path's first
    /// SET_PATH, read back from its state: the launch numbers of every Link are those.
    function test_launchDelayNumbersAreTheContractsDefaults() public {
        _setUpChains();
        if (rh.bridge.peers(HOME_EID) == bytes32(0)) _open(); // a SET_PATH with no SET_DELAY: the bridge's defaults
        (,,, uint64 breakerSD, uint32 delay,,) = rh.bridge.breakers(HOME_EID);
        (,, uint64 capSD) = rh.bridge.instantIn(HOME_EID);
        LzPaths.Link[] memory links = LzPaths.links();
        for (uint256 i; i < links.length; ++i) {
            assertEq(links[i].instantCap, uint256(capSD) * 1e12);
            assertEq(links[i].claimDelay, delay);
            assertEq(links[i].queueBreaker, uint256(breakerSD) * 1e12);
        }
    }

    // ---------------------------------------------------------------- the star

    function buildPath(uint256 a, uint256 b) external pure returns (bytes memory) {
        return LzPaths.launchBatch(a, b, bytes32(uint256(1)));
    }

    /// Every ordered pair of declared chains: a path exists iff exactly one end is Ethereum (so 4663-Base is refused).
    function test_starOnly() public {
        LzChains.Chain[] memory c = LzChains.all();
        for (uint256 i; i < c.length; ++i) {
            for (uint256 j; j < c.length; ++j) {
                bool one = (c[i].chainId == 1) != (c[j].chainId == 1);
                if (!one) vm.expectRevert(abi.encodeWithSelector(LzPaths.NotAPath.selector, c[i].chainId, c[j].chainId));
                this.buildPath(c[i].chainId, c[j].chainId);
            }
        }
        vm.expectRevert(abi.encodeWithSelector(LzPaths.NotAPath.selector, uint256(4663), uint256(8453)));
        this.buildPath(4663, 8453);
        vm.expectRevert(abi.encodeWithSelector(LzPaths.NotAPath.selector, uint256(1), uint256(10)));
        this.buildPath(1, 10); // a chain with no Link
        assertEq(LzPaths.remotes(LzChains.ETHEREUM).length, LzPaths.links().length);
        assertEq(LzPaths.remotes(LzChains.BASE)[0], LzChains.ETHEREUM);
        assertEq(LzPaths.remotes(LzChains.ROBINHOOD).length, 1);
    }

    /// Chain descriptions are unique and complete (no zero field, no eid or chain id twice).
    function test_chainsAreDistinctAndComplete() public pure {
        LzChains.Chain[] memory c = LzChains.all();
        assertEq(c[0].chainId, 1);
        for (uint256 i; i < c.length; ++i) {
            assertTrue(
                c[i].name != 0 && c[i].endpoint != address(0) && c[i].sendUln != address(0) && c[i].receiveUln != address(0)
                    && c[i].executor != address(0) && c[i].sendUln != c[i].receiveUln
            );
            assertEq(LzChains.byId(c[i].chainId).eid, c[i].eid);
            assertEq(LzChains.byName(c[i].name).eid, c[i].eid);
            for (uint256 j; j < i; ++j) {
                assertTrue(c[j].chainId != c[i].chainId && c[j].eid != c[i].eid && c[j].name != c[i].name);
            }
        }
    }
}
