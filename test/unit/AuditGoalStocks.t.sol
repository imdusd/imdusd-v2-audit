// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StockOracleBase} from "../utils/StockOracleBase.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";
import {MarketCalendar2} from "../../src/stocks/MarketCalendar2.sol";
import {Gov} from "../utils/Gov.sol";

/// @notice Goal audit (job 92cb2435, snapshot ff1c192): the stock oracle and its calendar. Each finding's proof
/// (the goal job's items 0039-0041) as a regression that fails before the fix and passes after,
/// plus fuzz over round sequences (stalls, gaps, small and large multiplier steps, session boundaries, forced releases).
///  SMF-1  a stalled feed never compounds multiplier error: nothing prices on a latest round older than the last recorded
///         multiplier change, so the price is never above the token's value at the latest answer.
///  SOS-1  a SESSION_ROUNDS market has the off rule's staleness bound after SESSION_WAIT of a session.
///  SMF-2  sync never reverts on a settled multiplier: a freeze always reaches the Safe's forced release.
///  cal F1 openTime(a, b) <= b - a under any offset-table step (each second counted once).
contract AuditGoalStocksTest is StockOracleBase {
    uint8 internal constant SET_OFFSETS = 2;
    uint256 internal constant WAIT = 30 minutes; // StockOracle.SESSION_WAIT (a literal: the regressions compile on the code before the fix)

    function setUp() public {
        _deploy();
    }

    /// @dev Two rounds of P at Monday's open (the SMF tests' and the fuzz's start).
    function _base() internal {
        _print(monOpen + 1 minutes, P);
        _print(monOpen + 2 minutes, P);
    }

    function _schedule(uint256 m, uint256 lead) internal {
        token.scheduleMultiplier(m, vm.getBlockTimestamp() + lead);
    }

    function _stepOf(uint256 a, uint256 b) internal pure returns (uint256) {
        uint256 d = a > b ? a - b : b - a;
        return (d * 1e18 + b - 1) / b;
    }

    /// @dev Priced within SMALL_STEP of `truth`, or unpriced NotYet (the property SMF-1 asks: never a compounded error).
    function _withinOrNotYet(StockOracle x, uint256 truth) internal view {
        (bool ok, uint256 v, bytes4 why) = _try(x);
        if (!ok) {
            assertEq(why, StockOracle.NotYet.selector, "unpriced only as NotYet");
            return;
        }
        assertLe(_stepOf(v, truth), x.SMALL_STEP(), "P2: price within SMALL_STEP of the value");
    }

    // ================================================================== SMF-1 (proof 0040, finding 1)

    /// The proof's fuzz: the feed stalls inside MAX_AGE while two small steps each settle on open-market time. Before the
    /// fix the price was the 24 h-old answer, off by s1 + s2 > SMALL_STEP; now it is unpriced until the feed prints.
    function testFuzz_SMF1_stalledFeed_stepChainNeverMisprices(uint256 s1, uint256 s2, bool down) public {
        s1 = bound(s1, 0.006e18, 0.01e18);
        s2 = bound(s2, 0.006e18, 0.0099e18); // under 1% after the down step's truncation
        _base();
        _at(monOpen + 10 minutes);
        uint256 m1 = down ? 1e18 - s1 : 1e18 + s1;
        _schedule(m1, 0);
        vm.prank(stranger);
        o.sync();
        assertFalse(o.pendingRelease());
        _at(tueOpen + 11 minutes); // 24 h 1 min of open-market time after the first sync; no round since monOpen + 2 min
        uint256 m2 = down ? m1 * (1e18 - s2) / 1e18 : m1 * (1e18 + s2) / 1e18;
        _schedule(m2, 0);
        vm.prank(stranger);
        o.sync();
        assertFalse(o.pendingRelease(), "second small step released (the base moved on time: a freeze policy only now)");
        uint256 truth = uint256(P) * m2 / 1e18;
        _withinOrNotYet(o, truth);
        _unpriced(o, StockOracle.NotYet.selector);
        // once the feed prints under the current multiplier, it prices the value exactly (both legs caught up)
        _print(tueOpen + 12 minutes, int256(truth));
        _print(tueOpen + 13 minutes, int256(truth));
        assertEq(_priced(o), truth);
    }

    /// The proof's three 1% steps inside one MAX_AGE (about 3% off before the fix).
    function test_SMF1_threeStepsInsideMaxAge() public {
        _base();
        uint256 m = 1e18;
        uint256[3] memory at = [monOpen + 10 minutes, tueOpen + 11 minutes, wedStart + 13 hours + 30 minutes + 12 minutes];
        for (uint256 i; i < 3; ++i) {
            _at(at[i]);
            m = m * 1.01e18 / 1e18;
            _schedule(m, 0);
            o.sync();
            assertFalse(o.pendingRelease());
        }
        _withinOrNotYet(o, uint256(P) * m / 1e18);
        _unpriced(o, StockOracle.NotYet.selector);
    }

    /// Edge: a round in the same block as the sync is not after it (the DON may still print in the old unit).
    function test_SMF1_roundAtTheSyncInstantIsNotAfterIt() public {
        _base();
        _at(monOpen + 10 minutes);
        _schedule(0.995e18, 0);
        o.sync();
        _print(monOpen + 10 minutes, int256(uint256(P) * 0.995e18 / 1e18));
        _unpriced(o, StockOracle.NotYet.selector);
        _print(monOpen + 10 minutes + 1, int256(uint256(P) * 0.995e18 / 1e18));
        assertEq(_priced(o), uint256(P) * 0.995e18 / 1e18, "priced once a round is after the sync");
    }

    /// After the Safe's forced release of a split the rounds printed before the recorded change (the old unit) no longer
    /// price: the market waits for a round after it.
    function test_SMF1_forcedReleaseWaitsForARoundAfterTheChange() public {
        _print(friClose - 2 minutes, P);
        _print(friClose - 1 minutes, P);
        _at(friEnd + 10 hours);
        _schedule(10e18, 0);
        o.sync();
        assertTrue(o.pendingRelease());
        _fz = o.freezeId();
        vm.prank(governor);
        o.proposeForce(_fz);
        _at(o.forceEta()); // Mon 06:00 New York
        _fz = o.freezeId();
        vm.prank(governor);
        o.forceRelease(_fz);
        _at(monOpen + 1 minutes);
        _unpriced(o, StockOracle.NotYet.selector); // Friday's old-unit rounds
        _print(monOpen + 2 minutes, 10 * P);
        _print(monOpen + 3 minutes, 10 * P);
        assertEq(_priced(o), 10 * uint256(P));
    }

    // ================================================================== SOS-1 (proof 0039)

    /// The proof: a -11% gap at Monday's open (past JUMP), then one heartbeat round per session, each step under the 0.5%
    /// deviation: the SESSION_ROUNDS market never priced (90 sessions) while the off market priced on Tuesday. Now both price
    /// in the same session (the bound is the heartbeat + SESSION_WAIT).
    function test_SOS1_sessionRoundsGapPricesWithinTheHeartbeat() public {
        _print(friClose - 2 minutes, P);
        _print(friClose - 1 minutes, P);
        int256 a = 89e8;
        uint256 day = FRI + 3;
        uint256 firstO;
        uint256 firstS;
        for (uint256 rounds; rounds < 20; ++day) {
            if (!cal.isTradingDay(day)) continue;
            (, uint64 op, uint64 cl,) = cal.windowOf(day);
            _print(op + 1 minutes, a);
            for (uint256 k; k < 3; ++k) {
                _at(op + 2 hours + k * 1 hours);
                (bool okO,,) = _try(o);
                if (okO && firstO == 0) firstO = day;
                (bool okS,,) = _try(oS);
                if (okS && firstS == 0) firstS = day;
            }
            _at(cl - 1);
            a = a * 996 / 1000;
            ++rounds;
        }
        assertEq(firstO, FRI + 4, "o prices one heartbeat after the gap (Tuesday)");
        assertEq(firstS, firstO, "SOS-1: the SESSION_ROUNDS market prices in the same session");
    }

    /// SESSION_WAIT edges: inside it two rounds of the session are required; from it the off rule prices.
    function test_SOS1_sessionWaitEdges() public {
        _print(friClose - 1 hours, P);
        _print(monOpen - 10 minutes, 99e8); // pre-market
        _print(monOpen + 5 minutes, 99.5e8); // one round of the session
        _at(monOpen + WAIT - 1);
        _unpriced(oS, StockOracle.NotYet.selector);
        _at(monOpen + WAIT);
        assertEq(_priced(oS), 99e8, "from SESSION_WAIT: the off rule (min of the last two rounds)");
        assertEq(_priced(o), 99e8);
        // the next session starts the wait again
        _at(tueOpen + 1 minutes);
        _unpriced(oS, StockOracle.NotYet.selector);
        _at(tueOpen + 30 minutes);
        assertEq(_priced(oS), 99e8);
    }

    // ================================================================== SMF-2 (proof 0040, finding 2)

    /// The proof: an absurd multiplier made sync overflow, so no freeze was recorded and proposeForce reverted NotPending.
    function test_SMF2_hugeMultiplierFreezesWithAnExit() public {
        _base();
        _at(monOpen + 10 minutes);
        _schedule(type(uint256).max / 1e17, 0);
        assertTrue(o.frozen());
        (bool ok,) = address(o).call(abi.encodeCall(StockOracle.sync, ()));
        assertTrue(ok, "P3: sync never reverts");
        assertTrue(o.pendingRelease());
        _fz = o.freezeId();
        vm.prank(governor);
        o.proposeForce(_fz);
        _at(o.forceEta());
        _fz = o.freezeId();
        vm.prank(governor);
        o.forceRelease(_fz);
        assertEq(o.baseMultiplier(), type(uint256).max / 1e17);
        // and back down from the huge base: still no overflow
        _schedule(1e18, 0);
        o.sync();
        assertTrue(o.pendingRelease());
    }

    /// Any settled multiplier, from any base (1e18 or a huge one reached by a forced release): sync records it.
    function testFuzz_SMF2_syncNeverRevertsOnASettledMultiplier(uint256 m1, uint256 m2) public {
        _at(monOpen + 10 minutes);
        _schedule(m1, 0);
        o.sync();
        if (o.pendingRelease()) {
            _fz = o.freezeId();
            vm.prank(governor);
            o.proposeForce(_fz);
            _at(o.forceEta());
            _fz = o.freezeId();
            vm.prank(governor);
            o.forceRelease(_fz);
        }
        _schedule(m2, 0);
        o.sync(); // never reverts
        assertEq(o.seenMultiplier(), m2);
        assertFalse(o.frozen() && !o.pendingRelease() && !o.issuerHold(), "recorded: frozen only by a pending release");
    }

    // ================================================================== stock-calendar F1 (proof 0041)

    function _offsetStep(uint256 fromDay, uint256 off) internal {
        uint64[] memory e = new uint64[](1);
        e[0] = uint64(fromDay << 32 | off);
        uint256 kept_ = cal.keptOffsets(); // goal audit GLP-5: SET_OFFSETS names the kept entries
        vm.prank(governor);
        Gov.tlOf(address(cal)).queue(address(cal), abi.encode(SET_OFFSETS, kept_, e));
        _at(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(cal));
    }

    /// The proof: a 5 h -> 4 h step from a Tuesday overlaps Monday's and Tuesday's windows by an hour, counted twice.
    function test_CAL1_offsetStepCountsEachSecondOnce() public {
        uint256 mon = cal.daysFromCivil(2026, 12, 7); // Monday, EST (computed 5 h)
        uint256 tue = mon + 1;
        _at(mon * 1 days - 3 days);
        _offsetStep(tue, 4 hours);
        uint256 a = tue * 1 days; // Mon 19:00 New York (EST) = Tue 00:00 UTC
        uint256 b = a + 1 hours;
        assertLe(cal.openTime(a, b), b - a, "openTime(a, b) <= b - a");
        assertEq(cal.openTime(a, b), 1 hours, "the overlap hour is open-market time once");
        // the whole two days: Monday's window + Tuesday's, the overlap once (24 h + 24 h - 1 h)
        (uint64 ms,,,) = cal.windowOf(mon);
        (,,, uint64 te) = cal.windowOf(tue);
        assertEq(cal.openTime(ms, te), te - ms);
    }

    /// Fuzz: any offset step (0, 4 h, 5 h) from any later weekday or weekend day, any span up to MAX_SPAN: each second at
    /// most once, and additive at any split point.
    function testFuzz_CAL1_openTimeNeverExceedsTheSpan(uint256 seed) public {
        uint256 d0 = cal.daysFromCivil(2026, 12, 1);
        _at(d0 * 1 days);
        uint256 z = uint256(keccak256(abi.encode(seed)));
        uint256 n = 1 + z % 3;
        uint64[] memory e = new uint64[](n);
        uint256 day = d0 + 2;
        for (uint256 i; i < n; ++i) {
            day += 1 + (z >> (8 + i * 16)) % 6;
            uint256 k = (z >> (12 + i * 16)) % 3;
            e[i] = uint64(day << 32 | (k == 0 ? 0 : k == 1 ? 4 hours : 5 hours));
        }
        uint256 kept_ = cal.keptOffsets(); // goal audit GLP-5: SET_OFFSETS names the kept entries
        vm.prank(governor);
        Gov.tlOf(address(cal)).queue(address(cal), abi.encode(SET_OFFSETS, kept_, e));
        _at(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(cal));
        uint256 a = d0 * 1 days + (z >> 80) % 20 days;
        uint256 b = a + (z >> 120) % (cal.MAX_SPAN() + 1);
        uint256 c = a + (b - a) * ((z >> 160) % 101) / 100;
        uint256 t = cal.openTime(a, b);
        assertLe(t, b - a, "each second at most once");
        assertEq(cal.openTime(a, c) + cal.openTime(c, b), t, "additive");
    }

    // ================================================================== fuzz over round sequences

    /// Random histories of honest prints (the DON prints the underlying x the multiplier in force), stalls of minutes to
    /// 30 h across nights, the weekend and sessions, small (<= 1%, either way) and large (x2 / /2) multiplier steps
    /// scheduled now or 10 min ahead, syncs, forced releases. The underlying is constant, so the token's value is P x the
    /// current multiplier. Whenever either oracle prices: never above the value, and not under it by more than JUMP. Whenever
    /// it is unpriced NotYet: no round since the last recorded change, or (SESSION_ROUNDS) inside SESSION_WAIT of the session.
    function testFuzz_S_roundSequences_neverAboveTheValue(uint256 seed) public {
        _base();
        _at(monOpen + 3 minutes);
        for (uint256 i; i < 40; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 act = r % 9;
            uint256 m = token.uiMultiplier();
            if (act == 0) {
                _at(vm.getBlockTimestamp() + 1 + (r >> 8) % 20 minutes);
            } else if (act == 1) {
                _at(vm.getBlockTimestamp() + 1 hours + (r >> 8) % 30 hours);
            } else if (act == 2 || act == 3) {
                feed.pushAt(int256(uint256(P) * m / 1e18), vm.getBlockTimestamp());
            } else if (act == 4) {
                uint256 s = 1 + (r >> 8) % 0.01e18;
                uint256 next = (r >> 80) & 1 == 0 ? m * (1e18 + s) / 1e18 : m * (1e18 - s) / 1e18;
                if (token.newUIMultiplier() == m && next != 0) _schedule(next, (r >> 90) & 1 == 0 ? 0 : 10 minutes);
            } else if (act == 5) {
                if (token.newUIMultiplier() == m) _schedule((r >> 8) & 1 == 0 ? m * 2 : m / 2 + 1, 0);
            } else if (act == 6) {
                try o.sync() {} catch {}
                try oS.sync() {} catch {}
            } else if (act == 7) {
                vm.startPrank(governor);
                _fz = o.freezeId();
                try o.proposeForce(_fz) {} catch {}
                _fz = oS.freezeId();
                try oS.proposeForce(_fz) {} catch {}
                vm.stopPrank();
            } else {
                _fz = o.freezeId();
                vm.prank(governor);
                try o.forceRelease(_fz) {} catch {}
                _fz = oS.freezeId();
                vm.prank(governor);
                try oS.forceRelease(_fz) {} catch {}
            }
            _check(o);
            _check(oS);
        }
    }

    function _check(StockOracle x) internal view {
        uint256 truth = uint256(P) * token.uiMultiplier() / 1e18;
        (bool ok, uint256 v, bytes4 why) = _try(x);
        if (ok) {
            assertLe(v, truth, "never above the token's value");
            assertGe(v * 10_000 + 10_000, truth * (10_000 - JUMP), "not under it by more than JUMP");
            return;
        }
        if (why != StockOracle.NotYet.selector) return;
        (, , , uint256 t0,) = feed.latestRoundData();
        if (t0 <= x.syncedAt()) return;
        (, , uint64 open,) = cal.session(vm.getBlockTimestamp());
        assertTrue(x.SESSION_ROUNDS() && vm.getBlockTimestamp() < open + WAIT, "NotYet only for its two causes");
    }
}
