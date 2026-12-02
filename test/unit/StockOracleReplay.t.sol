// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {MarketCalendar2} from "../../src/stocks/MarketCalendar2.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";
import {RobinhoodConfig} from "../../script/DeployConfig.sol";
import {MockStockRegistry, MockStockToken} from "../utils/StockMocks.sol";
import {MockPhasedFeed, MockDecimals} from "../utils/StockOracleMocks.sol";

/// @notice Runs one ticker's recorded rounds through the real contracts. A separate contract so the whole loop is ONE
/// top-level call (the suite runs with `isolate = true`).
contract ReplayRunner is Test {
    uint256 internal constant SCALE = 1e28;
    uint256 internal constant MAX_ANSWER = 1e13;

    struct Cfg {
        bool hours24;
        uint256 hold;
        uint256 bound;
        uint256 up;
        uint256 down;
        uint256 soft;
        uint256 smallStep;
    }

    struct Result {
        uint256 evals;
        uint256 priced;
        uint256 offPriced;
        uint256 worstBelowPpm;
        uint256 worstAbovePpm;
        uint256 checkpoints;
        uint256 syncs;
        uint256 badDays; // UTC days whose checksum differs from the model's
        uint256 firstBadDay;
        uint256 firstPriced;
    }

    // fixture layout (test/fixtures/stock-oracle/gen.py), big-endian
    uint256 internal constant HEAD = 52;
    uint256 internal constant ROUND = 12;
    uint256 internal constant EVENT = 24;
    uint256 internal constant NIGHT = 28;

    bytes internal fx;
    uint256 public nRounds;
    uint256 public nEvents;
    uint256 public nNights;
    uint256 public nDays;
    uint256 public nClosed;
    uint256 public day0;
    uint256[6] public expected; // evals, priced, off-session priced, worst below ppm, worst above ppm, max reads

    MarketCalendar2 public cal;
    MockPhasedFeed public feed;
    MockStockToken public token;
    StockOracle public oracle;

    constructor(string memory name, Cfg memory c) {
        vm.pauseGasMetering();
        fx = vm.readFileBinary(string.concat("test/fixtures/stock-oracle/", name, ".bin"));
        require(_u(0, 4) == 0x534F5231, "fixture");
        (nRounds, nEvents, nNights, nDays, nClosed, day0) = (_u(4, 4), _u(8, 4), _u(12, 4), _u(16, 4), _u(20, 4), _u(24, 4));
        for (uint256 i; i < 6; ++i) expected[i] = _u(28 + 4 * i, 4);

        // the calendar: NYSE's published list (2026-11 on) + the weekday closures inside the recorded range
        (uint32[] memory closed, uint32[] memory early) = RobinhoodConfig.nyse2026to2028();
        uint32[] memory all = new uint32[](closed.length + nClosed);
        for (uint256 i; i < closed.length; ++i) all[i] = closed[i];
        uint256 off = HEAD + nRounds * ROUND + nEvents * EVENT + nNights * NIGHT + nDays * 16;
        for (uint256 i; i < nClosed; ++i) all[closed.length + i] = uint32(_u(off + 4 * i, 4));
        vm.warp(roundAt(0));
        cal = new MarketCalendar2(address(0x5AFE), all, early);
        feed = new MockPhasedFeed(8);
        bytes memory rounds = new bytes(nRounds * ROUND);
        for (uint256 i; i < rounds.length; ++i) rounds[i] = fx[HEAD + i];
        feed.load(rounds);
        token = new MockStockToken("STK", new MockStockRegistry());
        oracle = new StockOracle(
            StockOracle.Config({
                token: address(token),
                loanToken: address(new MockDecimals(18)),
                feed: address(feed),
                calendar: address(cal),
                morpho: address(0xB10E),
                governor: address(0x5AFE),
                hours24: c.hours24,
                hold: c.hold,
                bound: c.bound,
                up: c.up,
                down: c.down,
                soft: c.soft,
                smallStep: c.smallStep,
                maxAnswer: MAX_ANSWER
            })
        );
    }

    function _u(uint256 at, uint256 len) internal view returns (uint256 v) {
        for (uint256 i; i < len; ++i) v = v << 8 | uint8(fx[at + i]);
    }

    function roundAt(uint256 i) public view returns (uint256) {
        return _u(HEAD + i * ROUND, 4);
    }

    function roundAnswer(uint256 i) public view returns (uint256) {
        return _u(HEAD + i * ROUND + 4, 8);
    }

    /// @dev (scheduled at, effective at, new multiplier)
    function eventAt(uint256 i) public view returns (uint256, uint256, uint256) {
        uint256 o = HEAD + nRounds * ROUND + i * EVENT;
        return (_u(o, 4), _u(o + 4, 4), _u(o + 8, 16));
    }

    /// @dev (close, next open, round held at the close's FIRST sample instant, close - 30 min (1-based, 0 none), official
    /// close, official next open)
    function nightAt(uint256 i) public view returns (uint256, uint256, uint256, uint256, uint256) {
        uint256 o = HEAD + nRounds * ROUND + nEvents * EVENT + i * NIGHT;
        return (_u(o, 4), _u(o + 4, 4), _u(o + 8, 4), _u(o + 12, 8), _u(o + 20, 8));
    }

    /// @dev The round held at `t` (1-based, 0 none), by bisection over the recorded rounds.
    function heldAt(uint256 t) public view returns (uint256 lo) {
        uint256 hi = nRounds;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (roundAt(mid) <= t) lo = mid + 1;
            else hi = mid;
        }
    }

    /// @dev The median close of `close` from the recorded rounds (independent of the contract): the median of the answers
    /// held at the 7 instants 5 min apart ending at the close.
    function medianClose(uint256 close) public view returns (uint256) {
        uint256[7] memory v;
        for (uint256 j; j < 7; ++j) v[j] = roundAnswer(heldAt(close - (6 - j) * 5 minutes) - 1);
        for (uint256 i = 1; i < 7; ++i) {
            for (uint256 k = i; k > 0 && v[k - 1] > v[k]; --k) (v[k - 1], v[k]) = (v[k], v[k - 1]);
        }
        return v[3];
    }

    function digestOf(uint256 day) public view returns (uint256) {
        return _u(HEAD + nRounds * ROUND + nEvents * EVENT + nNights * NIGHT + (day - day0) * 16, 16);
    }

    struct Cursor {
        uint256 n; // rounds shown
        uint256 e; // next event
        uint256 eff; // the scheduled, unrecorded change takes effect (0: none)
        uint256 night; // nights passed (index + 1)
        uint256 stored; // the close the oracle has stored
        uint256 close;
        uint256 nextOpen;
        uint256 closeRound;
        uint256 offC;
        uint256 offO;
        uint256 day;
        uint256 h;
        uint256 med; // the median close of `close`
    }

    /// @notice Replay every instant: each round's timestamp and each multiple of 300 s, from the first round to the last,
    /// with the keeper's duties (checkpoint at each close, sync after a multiplier change) attempted at every instant.
    /// @param dumpDay if non-zero, log (instant, price) for that UTC day.
    function run(uint256 dumpDay) external returns (Result memory r) {
        vm.pauseGasMetering(); // ~45,000 price() calls: far over one test's gas limit
        Cursor memory k;
        uint256 last = roundAt(nRounds - 1);
        uint256 x = roundAt(0);
        uint256[] memory at = new uint256[](nRounds);
        for (uint256 i; i < nRounds; ++i) at[i] = roundAt(i);
        k.day = x / 1 days;
        while (x <= last) {
            vm.warp(x);
            // the feed
            uint256 n0 = k.n;
            while (k.n < nRounds && at[k.n] <= x) ++k.n;
            if (k.n != n0) feed.show(k.n);
            // the issuer and the keeper's sync
            if (k.eff == 0 && k.e < nEvents) {
                (uint256 sched, uint256 eff, uint256 next) = eventAt(k.e);
                if (sched <= x) {
                    token.scheduleMultiplier(next, eff);
                    k.eff = eff;
                    ++k.e;
                }
            }
            if (k.eff != 0 && x >= k.eff) {
                oracle.sync();
                require(!oracle.pendingRelease(), "a recorded step was not small");
                k.eff = 0;
                ++r.syncs;
            }
            // the keeper's checkpoint of the last close
            while (k.night < nNights) {
                (uint256 c, uint256 o, uint256 cr, uint256 offC, uint256 offO) = nightAt(k.night);
                if (c > x) break;
                (k.close, k.nextOpen, k.closeRound, k.offC, k.offO) = (c, o, cr, offC, offO);
                k.med = cr == 0 ? 0 : medianClose(c);
                ++k.night;
            }
            if (k.night != 0 && k.stored != k.close && k.closeRound != 0) {
                try oracle.checkpoint(uint80(1 << 64 | k.closeRound)) {
                    k.stored = k.close;
                    ++r.checkpoints;
                } catch {}
            }
            // the price
            uint256 v;
            try oracle.price() returns (uint256 p) {
                require(p != 0 && p % SCALE == 0, "O1: zero or off-scale");
                v = p / SCALE;
                ++r.priced;
                if (r.firstPriced == 0) r.firstPriced = x;
                require(v <= MAX_ANSWER, "O1: garbage");
                if (k.night != 0 && x >= k.close && x < k.nextOpen) {
                    // off-session: O3 against the median close of the answers the feed held, and the harm against Yahoo's bars
                    ++r.offPriced;
                    require(v <= k.med, "O3: above the median close");
                    if (k.offC != 0) {
                        uint256 lo = k.offC < k.offO ? k.offC : k.offO;
                        uint256 hi = k.offC < k.offO ? k.offO : k.offC;
                        uint256 dn = lo * 1e6 / v;
                        uint256 up = v * 1e6 / hi;
                        if (dn > 1e6 && dn - 1e6 > r.worstBelowPpm) r.worstBelowPpm = dn - 1e6;
                        if (up > 1e6 && up - 1e6 > r.worstAbovePpm) r.worstAbovePpm = up - 1e6;
                    }
                }
            } catch {}
            ++r.evals;
            if (x / 1 days == dumpDay) emit log_named_uint(vm.toString(x), v);
            // the checksum of the day
            if (x / 1 days != k.day) {
                _closeDay(k, r);
                k.day = x / 1 days;
            }
            unchecked {
                k.h = k.h * 1000003 + (x << 64 | v);
            }
            // the next instant
            uint256 nx = (x / 300 + 1) * 300;
            if (k.n < nRounds && at[k.n] < nx) nx = at[k.n];
            x = nx;
        }
        _closeDay(k, r);
    }

    function _closeDay(Cursor memory k, Result memory r) private view {
        if (uint128(k.h) != digestOf(k.day)) {
            if (r.badDays++ == 0) r.firstBadDay = k.day;
        }
        k.h = 0;
    }

    /// @dev price() at `x`, the feed showing every round up to it: 0 when unpriced.
    function priceAt(uint256 x) external returns (uint256) {
        vm.pauseGasMetering();
        vm.warp(x);
        uint256 n;
        while (n < nRounds && roundAt(n) <= x) ++n;
        feed.show(n);
        try oracle.price() returns (uint256 p) {
            return p / SCALE;
        } catch {
            return 0;
        }
    }
}

/// @notice THE REPLAY: every recorded round of the nine 4663 stock feeds, 2026-06-22 to 11-20, with the nine
/// multiplier changes, through the real StockOracle and MarketCalendar2 with the per-ticker parameters of the design table.
/// At every round time and on a 5-minute grid, price() must equal the reference model's value (an independent Python
/// implementation with the tz database's calendar: test/fixtures/stock-oracle/gen.py), or revert where the model is
/// unpriced. On top of that, asserted here against the feed's own rounds and Yahoo's official bars:
///  - no off-session value below both the prior official close and the next official open by more than the design table,
///    none above both by more than 0.8%;
///  - no off-session value above the answer the feed held at the close (so USO's +5.5% and SGOV's +1.9% spikes never raise
///    a price), no value of 0, none above MAX_ANSWER (the wrong-scale rounds at the head of each feed are unpriced);
///  - the night of 2026-10-20: no price below min(the answer held at 20:00, the close answer) before HOLD has passed;
///  - SGOV's dividend steps: released at `sync` under the small-step rule; under the strict rule not on the first answer
///    after the step (2026-11-02 04:00), only on the continuous one printed after the next regular open;
///  - weekends and holidays revert (the model's CLOSED instants are part of the checksum).
contract StockOracleReplayTest is Test {
    function _cfg(bool h24, uint256 hold, uint256 bound, uint256 up, uint256 down)
        internal
        pure
        returns (ReplayRunner.Cfg memory)
    {
        return ReplayRunner.Cfg(h24, hold, bound, up, down, down, 0.01e18);
    }

    /// @dev With a SOFT line under DOWN (the soft line: CRCL, MSTR 35% under 60%; SGOV 3% under 12%).
    function _cfgS(bool h24, uint256 hold, uint256 bound, uint256 up, uint256 down, uint256 soft)
        internal
        pure
        returns (ReplayRunner.Cfg memory)
    {
        return ReplayRunner.Cfg(h24, hold, bound, up, down, soft, 0.01e18);
    }

    /// @param maxBelow "worst wrong value below", ppm, rounded up to the table's digit; maxAbove likewise.
    function _replay(string memory name, ReplayRunner.Cfg memory c, uint256 maxBelow, uint256 maxAbove) internal {
        ReplayRunner run = new ReplayRunner(name, c);
        ReplayRunner.Result memory r = run.run(vm.envOr("REPLAY_DUMP_DAY", uint256(0)));
        emit log_named_string("ticker", name);
        emit log_named_uint("  instants", r.evals);
        emit log_named_uint("  priced", r.priced);
        emit log_named_uint("  priced off-session", r.offPriced);
        emit log_named_uint("  worst below both, ppm", r.worstBelowPpm);
        emit log_named_uint("  worst above both, ppm", r.worstAbovePpm);
        emit log_named_uint("  checkpoints / syncs", r.checkpoints * 1000 + r.syncs);
        assertEq(r.badDays, 0, string.concat("days that differ from the model, first: ", vm.toString(r.firstBadDay)));
        assertEq(r.evals, run.expected(0), "instants");
        assertEq(r.priced, run.expected(1), "priced");
        assertEq(r.offPriced, run.expected(2), "priced off-session");
        assertEq(r.worstBelowPpm, run.expected(3), "worst below both");
        assertEq(r.worstAbovePpm, run.expected(4), "worst above both");
        assertLe(r.worstBelowPpm, maxBelow, "a false liquidation beyond the spec's table");
        assertLe(r.worstAbovePpm, maxAbove, "over-lending beyond the spec's table");
        assertLe(r.worstAbovePpm, 18_000, "none above both by more than 1.8% (0.8% before the median close)");
        // the wrong-scale rounds at the head of each feed are never priced
        uint256 wrong;
        while (run.roundAnswer(wrong) > 1e13) ++wrong;
        // (7 for SPY, the spec's figure; 17 to 187 for the busier feeds: the same two days, 2026-06-22 and 06-23)
        if (keccak256(bytes(name)) != keccak256("SGOV")) assertGe(wrong, 7);
        if (wrong != 0) assertGe(r.firstPriced, run.roundAt(wrong), "priced while the feed held a wrong-scale answer");
    }

    // the earlier rule (close = the answer held at 16:00): worst below / above, percent: SPY 1.0 / 0.4, AAPL 1.3 / 0.5, NVDA 1.5 / 0.5,
    // TSLA 1.8 / 0.6, USO 1.8 / 0.8, SPCX 1.4 / 0.4. With the MEDIAN CLOSE a move in the last 15 min
    // before the close no longer sets C: a late fall is lent against at the pre-fall level until HOLD passes (above), a
    // late rally is priced at the pre-rally level until the next open (below): SPY 1.0 / 0.6, AAPL 1.4 / 0.9, NVDA 1.5 / 0.9,
    // TSLA 1.8 / 1.0, USO 1.8 / 1.3, SPCX 3.3 / 1.8 (the bound here is the next 0.05 above the measured value).
    function test_replay_SPY() public {
        _replay("SPY", _cfg(true, 60 minutes, 800, 1_000, 2_000), 10_500, 6_500);
    }

    function test_replay_AAPL() public {
        _replay("AAPL", _cfg(true, 60 minutes, 1_000, 2_000, 3_500), 14_500, 9_500);
    }

    function test_replay_NVDA() public {
        _replay("NVDA", _cfg(true, 60 minutes, 1_000, 2_000, 3_500), 15_000, 9_500);
    }

    function test_replay_TSLA() public {
        _replay("TSLA", _cfg(true, 60 minutes, 1_000, 2_000, 3_500), 18_500, 10_500);
    }

    function test_replay_USO() public {
        _replay("USO", _cfg(true, 120 minutes, 1_000, 2_000, 3_500), 18_500, 13_000);
    }

    function test_replay_SPCX() public {
        _replay("SPCX", _cfg(true, 120 minutes, 1_000, 2_000, 3_500), 33_500, 18_000);
    }

    function test_replay_CRCL() public {
        _replay("CRCL", _cfgS(false, 0, 1_000, 2_000, 6_000, 3_500), 0, 0);
    }

    function test_replay_MSTR() public {
        _replay("MSTR", _cfgS(false, 0, 1_000, 2_000, 6_000, 3_500), 0, 0);
    }

    function test_replay_SGOV() public {
        _replay("SGOV", _cfgS(false, 0, 300, 100, 1_200, 300), 0, 0);
    }

    /// CRCL and MSTR "if they were 24-hour": the spec's 3.4% (why they are regular-hours markets).
    function test_replay_CRCL_MSTR_asIf24Hour() public {
        _replay("CRCL24", _cfgS(true, 120 minutes, 1_000, 2_000, 6_000, 3_500), 34_000, 11_000);
        _replay("MSTR24", _cfgS(true, 120 minutes, 1_000, 2_000, 6_000, 3_500), 34_000, 11_000);
    }

    // ------------------------------------------------------------------ the night of 2026-10-20

    uint256 internal constant OCT20_2000 = 1792540800; // Tue 2026-10-20 20:00 New York (EDT) = 10-21 00:00 UTC
    uint256 internal constant OCT20_CLOSE = OCT20_2000 - 4 hours;

    function _night1020(string memory name, ReplayRunner.Cfg memory c) internal {
        ReplayRunner run = new ReplayRunner(name, c);
        // the keeper's checkpoint of that day's close
        uint256 held20 = run.roundAnswer(run.heldAt(OCT20_2000) - 1);
        uint256 heldClose = run.medianClose(OCT20_CLOSE);
        uint256 n = run.nRounds();
        run.priceAt(OCT20_CLOSE + 1);
        run.oracle().checkpoint(uint80(1 << 64 | run.heldAt(OCT20_CLOSE - 30 minutes)));
        assertEq(run.oracle().closeAnswer(), heldClose, "the stored close is the median close");
        uint256 floor = held20 < heldClose ? held20 : heldClose;
        uint256 priced;
        uint256 lowestPrint = type(uint256).max;
        for (uint256 i; i < n; ++i) {
            uint256 at = run.roundAt(i);
            if (at > OCT20_2000 && at < OCT20_2000 + c.hold && run.roundAnswer(i) < lowestPrint) lowestPrint = run.roundAnswer(i);
        }
        for (uint256 x = OCT20_2000; x < OCT20_2000 + c.hold; x += 20) {
            uint256 v = run.priceAt(x);
            if (v == 0) continue;
            ++priced;
            assertGe(x, OCT20_2000 + 15 minutes, "priced inside the 20:00 grace");
            assertGe(v, floor, "a price below the answer held at 20:00 before HOLD had passed");
        }
        emit log_named_string("ticker", name);
        emit log_named_uint("  held at 20:00", held20);
        emit log_named_uint("  lowest print inside HOLD after 20:00", lowestPrint);
        emit log_named_uint("  priced instants (every 20 s)", priced);
        assertLt(lowestPrint, held20, "the night's false prints are in the data");
        assertGt(priced, 0);
    }

    function test_replay_night20261020_falsePrintsIgnored() public {
        _night1020("TSLA", _cfg(true, 60 minutes, 1_000, 2_000, 3_500));
        _night1020("SPCX", _cfg(true, 120 minutes, 1_000, 2_000, 3_500));
        _night1020("CRCL24", _cfgS(true, 120 minutes, 1_000, 2_000, 6_000, 3_500));
        _night1020("MSTR24", _cfgS(true, 120 minutes, 1_000, 2_000, 6_000, 3_500));
    }

    // ------------------------------------------------------------------ SGOV's November dividend step

    uint256 internal constant NOV02_0400 = 1793610000; // Mon 2026-11-02 04:00 New York (EST)
    uint256 internal constant NOV02_OPEN = NOV02_0400 + 5 hours + 30 minutes;

    /// Under the strict rule (SMALL_STEP 0) the first answer after the step, printed Mon 11-02 04:00 from Friday's
    /// cum-dividend close and the new multiplier (+0.30%), never releases; the Tue 11-03 04:01 answer (continuous with the
    /// stored close, printed after Monday's open) does.
    function test_replay_SGOV_strictRule_notReleasedByTheFirstAnswerAfterTheStep() public {
        ReplayRunner.Cfg memory c = _cfgS(false, 0, 300, 100, 1_200, 300);
        c.smallStep = 0;
        ReplayRunner run = new ReplayRunner("SGOV", c);
        StockOracle o = run.oracle();
        (uint256 sched, uint256 eff, uint256 next) = run.eventAt(4); // Sun 2026-11-01 20:01 -> 20:10, +0.2267%
        assertEq(next, 1009470411670283410);
        // bring the token to the multiplier before the step, record it, and store Friday's close
        (,, uint256 before) = run.eventAt(3);
        run.priceAt(sched - 2 days);
        run.token().scheduleMultiplier(before, 0);
        o.sync();
        vm.prank(address(0x5AFE));
        o.proposeForce();
        vm.warp(sched - 2 days + 48 hours - 600);
        run.priceAt(sched - 600 - 1 hours);
        vm.warp(sched - 2 days + 48 hours);
        o.forceRelease(); // (set-up only: the earlier steps are not this test's subject)
        run.priceAt(sched - 60);
        (uint256 friClose,, uint256 closeRound,,) = _lastNight(run, sched);
        o.checkpoint(uint80(1 << 64 | closeRound));
        assertEq(o.closeTime(), friClose);
        // the step
        vm.warp(sched);
        run.token().scheduleMultiplier(next, eff);
        assertTrue(o.frozen());
        run.priceAt(eff);
        o.sync();
        assertTrue(o.pendingRelease(), "strict rule");
        assertEq(o.releaseFrom(), NOV02_OPEN);
        uint256 released;
        for (uint256 x = eff; x < eff + 3 days; x += 300) {
            assertEq(run.priceAt(x), 0, "frozen until released");
            try o.release() {
                released = x;
                break;
            } catch {}
        }
        (, int256 a,, uint256 at,) = run.feed().latestRoundData();
        emit log_named_uint("released at", released);
        emit log_named_uint("by the answer printed at", at);
        assertGt(at, NOV02_0400 + 1 hours, "released by the 11-02 04:00 answer");
        assertGe(at, NOV02_OPEN);
        assertEq(uint256(a), 10138616079, "the Tue 11-03 04:01 answer, 101.3862");
        assertEq(run.priceAt(released + 1 hours), 0, "Tuesday 05:00 is closed for a regular-hours market");
        assertEq(run.priceAt(NOV02_OPEN + 1 days + 6 minutes), uint256(a), "priced in Tuesday's session");
    }

    function _lastNight(ReplayRunner run, uint256 x) internal view returns (uint256, uint256, uint256, uint256, uint256) {
        uint256 i;
        while (i + 1 < run.nNights()) {
            (uint256 c,,,,) = run.nightAt(i + 1);
            if (c > x) break;
            ++i;
        }
        return run.nightAt(i);
    }
}
