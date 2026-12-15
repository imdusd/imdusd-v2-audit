// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {MarketCalendar2} from "../../src/stocks/MarketCalendar2.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";
import {RobinhoodConfig, StocksConfig} from "../../script/DeployConfig.sol";
import {MockStockRegistry, MockStockToken} from "../utils/StockMocks.sol";
import {MockPhasedFeed, MockDecimals} from "../utils/StockOracleMocks.sol";
import {Gov} from "../utils/Gov.sol";

/// @notice Runs one ticker's recorded rounds through the real contracts. A separate contract so the whole loop is ONE
/// top-level call (the suite runs with `isolate = true`).
contract ReplayRunner is Test {
    uint256 internal constant SCALE = 1e28;
    uint256 internal constant MAX_ANSWER = 1e13;

    struct Cfg {
        bool sessionRounds;
        uint256 jump;
        uint256 smallStep;
        uint256 minAnswer; // StocksConfig's MIN_ANSWER for the ticker (the answer floor)
    }

    struct Result {
        uint256 evals;
        uint256 priced;
        uint256 sessEvals;
        uint256 sessPriced;
        uint256 jumps;
        uint256 notYet;
        uint256 frozen;
        uint256 syncs;
        uint256 badDays; // UTC days whose checksum differs from the model's
        uint256 firstBadDay;
        uint256 firstPriced;
    }

    // fixture layout (test/fixtures/stock-oracle/gen.py), big-endian
    uint256 internal constant HEAD = 56;
    uint256 internal constant ROUND = 12;
    uint256 internal constant EVENT = 24;
    uint256 internal constant SESS = 8;

    bytes internal fx;
    uint256 public nRounds;
    uint256 public nEvents;
    uint256 public nSess;
    uint256 public nDays;
    uint256 public nClosed;
    uint256 public day0;
    uint256[7] public expected; // evals, priced, session evals, session priced, Jump, NotYet, Frozen

    MarketCalendar2 public cal;
    MockPhasedFeed public feed;
    MockStockToken public token;
    StockOracle public oracle;

    constructor(string memory name, Cfg memory c) {
        vm.pauseGasMetering();
        fx = vm.readFileBinary(string.concat("test/fixtures/stock-oracle/", name, ".bin"));
        require(_u(0, 4) == 0x534F5232, "fixture");
        (nRounds, nEvents, nSess, nDays, nClosed, day0) = (_u(4, 4), _u(8, 4), _u(12, 4), _u(16, 4), _u(20, 4), _u(24, 4));
        for (uint256 i; i < 7; ++i) expected[i] = _u(28 + 4 * i, 4);

        // the calendar: NYSE's published list (2026-11 on) + the weekday closures inside the recorded range
        (uint32[] memory closed, uint32[] memory early) = RobinhoodConfig.nyse2026to2028();
        uint32[] memory all = new uint32[](closed.length + nClosed);
        for (uint256 i; i < closed.length; ++i) all[i] = closed[i];
        uint256 off = HEAD + nRounds * ROUND + nEvents * EVENT + nSess * SESS + nDays * 16;
        for (uint256 i; i < nClosed; ++i) all[closed.length + i] = uint32(_u(off + 4 * i, 4));
        vm.warp(roundAt(0));
        cal = new MarketCalendar2(Gov.tl(address(0x5AFE)), all, early);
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
                sessionRounds: c.sessionRounds,
                jump: c.jump,
                smallStep: c.smallStep,
                maxAnswer: MAX_ANSWER,
                minAnswer: c.minAnswer,
                pulse: address(0) // the replay is the feed's data: the sequencer grace (F8) is chain liveness, not modelled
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

    /// @dev (regular open, regular close) of the i-th session (the model's calendar: Yahoo's trading days, tz database)
    function sessionAt(uint256 i) public view returns (uint256, uint256) {
        uint256 o = HEAD + nRounds * ROUND + nEvents * EVENT + i * SESS;
        return (_u(o, 4), _u(o + 4, 4));
    }

    function digestOf(uint256 day) public view returns (uint256) {
        return _u(HEAD + nRounds * ROUND + nEvents * EVENT + nSess * SESS + (day - day0) * 16, 16);
    }

    struct Cursor {
        uint256 n; // rounds shown
        uint256 e; // next event
        uint256 eff; // the scheduled, unrecorded change takes effect (0: none)
        uint256 s; // the current or next session
        uint256 day;
        uint256 h;
    }

    /// @notice Replay every instant (each round's timestamp, every 60 s in a regular session, every 1800 s otherwise, from
    /// the first round to the last) with the keeper's one duty (sync after a multiplier change).
    /// @param dumpDay if non-zero, log (instant, price) for that UTC day.
    function run(uint256 dumpDay) external returns (Result memory r) {
        vm.pauseGasMetering(); // ~50,000 price() calls: far over one test's gas limit
        Cursor memory k;
        uint256 last = roundAt(nRounds - 1);
        uint256 x = roundAt(0);
        uint256[] memory at = new uint256[](nRounds);
        for (uint256 i; i < nRounds; ++i) at[i] = roundAt(i);
        k.day = x / 1 days;
        while (x <= last) {
            vm.warp(x);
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
            // the session
            uint256 so;
            uint256 sc;
            while (k.s < nSess) {
                (so, sc) = sessionAt(k.s);
                if (sc > x) break;
                ++k.s;
            }
            bool reg = k.s < nSess && x >= so;
            // the price
            uint256 v;
            try oracle.price() returns (uint256 p) {
                require(p != 0 && p % SCALE == 0, "zero or off-scale");
                v = p / SCALE;
                require(v <= MAX_ANSWER, "garbage");
                require(v <= roundAnswer(k.n - 1), "above the latest answer");
                require(reg, "priced outside a regular session");
                ++r.priced;
                if (r.firstPriced == 0) r.firstPriced = x;
            } catch (bytes memory err) {
                bytes4 why = bytes4(err);
                if (why == StockOracle.Jump.selector) ++r.jumps;
                if (why == StockOracle.NotYet.selector) ++r.notYet;
                if (why == StockOracle.Frozen.selector) ++r.frozen;
            }
            ++r.evals;
            if (reg && x % 60 == 0) {
                ++r.sessEvals;
                if (v != 0) ++r.sessPriced;
            }
            if (x / 1 days == dumpDay) emit log_named_uint(vm.toString(x), v);
            // the checksum of the day
            if (x / 1 days != k.day) {
                _closeDay(k, r);
                k.day = x / 1 days;
            }
            unchecked {
                k.h = k.h * 1000003 + (x << 64 | v);
            }
            // the next instant: the next round, minute (in session) or half hour
            uint256 nx = (x / 1800 + 1) * 1800;
            if (k.s < nSess) {
                if (x >= so) {
                    uint256 m = (x / 60 + 1) * 60;
                    if (m < sc && m < nx) nx = m;
                } else if (so < nx) {
                    nx = so;
                }
            }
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

/// @notice THE REPLAY (design S): every recorded round of the nine 4663 stock feeds, 2026-06-22 to 11-20, with the
/// nine multiplier changes, through the real StockOracle and MarketCalendar2 with the per-ticker parameters of the design report
/// (StocksConfig). At every round time, every session minute and every half hour, price() must equal the reference model's
/// value (an independent Python implementation with the tz database's calendar: test/fixtures/stock-oracle/gen.py), or
/// revert where the model is unpriced; the counts of priced instants, session minutes priced, Jump / NotYet / Frozen
/// refusals must equal the model's. On top of that, asserted here: never priced outside a regular session, never above the
/// latest answer, never 0, never above MAX_ANSWER (the wrong-scale rounds at the head of each feed are unpriced); every
/// recorded multiplier step is released by `sync`. The model's accuracy against Yahoo's 1-minute bars (the design report's table) is in
/// test/fixtures/stock-oracle/summary.json; the contract reproduces the model instant by instant.
contract StockOracleReplayTest is Test {
    uint32 internal _fz; // wave 8b L1: the freeze id the force calls name (read before any prank)
    /// @dev The ticker's MIN_ANSWER as deployed (StocksConfig).
    function _minAnswer(string memory name) internal pure returns (uint256) {
        StocksConfig.Ticker[] memory t = StocksConfig.tickers();
        for (uint256 i; i < t.length; ++i) {
            if (t[i].name == bytes32(bytes(name))) return t[i].minAnswer;
        }
        revert("no such ticker");
    }

    function _replay(string memory name, bool sessionRounds, uint256 jump) internal {
        uint256 minAnswer = _minAnswer(name);
        ReplayRunner run = new ReplayRunner(name, ReplayRunner.Cfg(sessionRounds, jump, 0.01e18, minAnswer));
        ReplayRunner.Result memory r = run.run(vm.envOr("REPLAY_DUMP_DAY", uint256(0)));
        emit log_named_string("ticker", name);
        emit log_named_uint("  instants", r.evals);
        emit log_named_uint("  priced", r.priced);
        emit log_named_uint("  session minutes", r.sessEvals);
        emit log_named_uint("  session minutes priced", r.sessPriced);
        emit log_named_uint("  Jump / NotYet / Frozen", r.jumps * 1e12 + r.notYet * 1e6 + r.frozen);
        emit log_named_uint("  syncs", r.syncs);
        assertEq(r.badDays, 0, string.concat("days that differ from the model, first: ", vm.toString(r.firstBadDay)));
        assertEq(r.evals, run.expected(0), "instants");
        assertEq(r.priced, run.expected(1), "priced");
        assertEq(r.sessEvals, run.expected(2), "session minutes");
        assertEq(r.sessPriced, run.expected(3), "session minutes priced");
        assertEq(r.jumps, run.expected(4), "Jump refusals");
        assertEq(r.notYet, run.expected(5), "NotYet refusals");
        assertEq(r.frozen, run.expected(6), "Frozen instants");
        assertEq(r.jumps, 0, "REPORT 3.4: no JUMP refusal in five months");
        // the wrong-scale rounds at the head of each feed are never priced
        uint256 wrong;
        while (run.roundAnswer(wrong) > 1e13) ++wrong;
        if (keccak256(bytes(name)) != keccak256("SGOV")) assertGe(wrong, 7);
        if (wrong != 0) assertGt(r.firstPriced, run.roundAt(wrong), "priced while the feed held a wrong-scale answer");
        // MIN_ANSWER (the answer floor, F7) never binds on five months of honest answers: the counts above equal the model's,
        // which has no MIN_ANSWER, and the lowest honest answer is at least 7.8 x MIN_ANSWER on every ticker
        uint256 low = type(uint256).max;
        for (uint256 i = wrong; i < run.nRounds(); ++i) {
            uint256 a = run.roundAnswer(i);
            if (a <= 1e13 && a < low) low = a;
        }
        emit log_named_decimal_uint("  lowest honest answer / MIN_ANSWER", low * 1e4 / minAnswer, 4);
        assertGe(low * 10, minAnswer * 78, "MIN_ANSWER binds on the recorded data");
    }

    // the design report: SESSION_ROUNDS on CRCL, MSTR; JUMP 5%, SGOV 2%.
    function test_replay_SPY() public {
        _replay("SPY", false, 500);
    }

    function test_replay_AAPL() public {
        _replay("AAPL", false, 500);
    }

    function test_replay_NVDA() public {
        _replay("NVDA", false, 500);
    }

    function test_replay_TSLA() public {
        _replay("TSLA", false, 500);
    }

    function test_replay_USO() public {
        _replay("USO", false, 500);
    }

    function test_replay_SPCX() public {
        _replay("SPCX", false, 500);
    }

    function test_replay_CRCL() public {
        _replay("CRCL", true, 500);
    }

    function test_replay_MSTR() public {
        _replay("MSTR", true, 500);
    }

    function test_replay_SGOV() public {
        _replay("SGOV", false, 200);
    }

    // ------------------------------------------------------------------ SGOV's November dividend step, strict

    uint256 internal constant NOV02_0400 = 1793610000; // Mon 2026-11-02 04:00 New York (EST)
    uint256 internal constant NOV02_OPEN = NOV02_0400 + 5 hours + 30 minutes;

    /// Under the strict rule (SMALL_STEP 0) SGOV's 11-01 step (+0.2267%) freezes the market until the Safe's forced
    /// release (design S keeps no release by a continuous answer); after it, the next session prices from the feed.
    function test_replay_SGOV_strictRule_frozenUntilTheForcedRelease() public {
        ReplayRunner run = new ReplayRunner("SGOV", ReplayRunner.Cfg(false, 200, 0, _minAnswer("SGOV")));
        StockOracle o = run.oracle();
        (uint256 sched, uint256 eff, uint256 next) = run.eventAt(4); // Sun 2026-11-01 20:01 -> 20:10
        assertEq(next, 1009470411670283410);
        (,, uint256 before) = run.eventAt(3);
        // bring the token to the multiplier before the step (set-up only: the earlier steps are not this test's subject),
        // early enough that the release lands and the feed prints after the recorded change before Thursday's session
        // (goal audit SMF-1: nothing prices on a round older than the last recorded change)
        run.priceAt(NOV02_OPEN - 7 days);
        run.token().scheduleMultiplier(before, 0);
        o.sync();
        _fz = o.freezeId();
        vm.prank(address(0x5AFE));
        o.proposeForce(_fz);
        vm.warp(NOV02_OPEN - 7 days + 48 hours);
        _fz = o.freezeId();
        vm.prank(address(0x5AFE));
        o.forceRelease(_fz);
        assertGt(run.priceAt(NOV02_OPEN - 4 days + 1 hours), 0, "Thu 10-29 11:30 is priced");
        // the step
        vm.warp(sched);
        run.token().scheduleMultiplier(next, eff);
        assertTrue(o.frozen());
        run.priceAt(eff);
        o.sync();
        assertTrue(o.pendingRelease(), "strict rule");
        for (uint256 x = NOV02_OPEN; x < NOV02_OPEN + 2 days; x += 30 minutes) assertEq(run.priceAt(x), 0, "frozen");
        _fz = o.freezeId();
        vm.prank(address(0x5AFE));
        o.proposeForce(_fz);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        _fz = o.freezeId();
        vm.prank(address(0x5AFE));
        o.forceRelease(_fz);
        uint256 x2 = NOV02_OPEN + 4 days + 1 hours; // Fri 11-06 10:30, after the release at 09:00
        assertGt(run.priceAt(x2), 0, "priced in the session after the release");
    }
}
