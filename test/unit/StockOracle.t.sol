// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StockOracleBase} from "../utils/StockOracleBase.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";
import {MockDecimals, MockPhasedFeed} from "../utils/StockOracleMocks.sol";

/// @notice StockOracle, Design S: one test per rule of `price()` (R2-R7) and per failure
/// mode F1-F6 of the design report (as the code holds them: see F1), a fuzz against an independent model, and the scale. Multiplier,
/// issuer state and the governor: StockOracleMultiplier.t.sol; the config rule over every market: StocksConfigRules.t.sol;
/// the recorded feeds: StockOracleReplay.t.sol; live Morpho on 4663: test/fork/StockOracle.fork.t.sol. Bounds are asserted
/// against the answers the mock feed holds, never against the oracle's own state.
contract StockOracleTest is StockOracleBase {
    function setUp() public {
        _deploy();
    }

    /// Two rounds of `answer` in Monday's session: priced by both oracles from `monOpen + 2 min`.
    function _monday(int256 answer) internal {
        _print(monOpen + 1 minutes, answer);
        _print(monOpen + 2 minutes, answer);
    }

    // ================================================================== the scale; never zero, never garbage

    /// 1 token (1e18 raw) at $100 is worth 100e18 raw imdUSD in Morpho's own health formula.
    function test_scaleIsMorphos1e36() public {
        _monday(P);
        _at(monOpen + 10 minutes);
        uint256 p = o.price();
        assertEq(p, uint256(P) * 1e28, "answer x 1e28");
        assertEq(o.SCALE(), 1e28);
        // Morpho._isHealthy: maxBorrow = collateral.mulDivDown(price, ORACLE_PRICE_SCALE).wMulDown(lltv)
        uint256 ORACLE_PRICE_SCALE = 1e36; // morpho-blue ConstantsLib.sol
        assertEq(uint256(1e18) * p / ORACLE_PRICE_SCALE, 100e18, "one token is worth 100 imdUSD");
        // other decimals: 36 + loan - collateral - feed
        StockOracle.Config memory c = _cfg(false);
        c.loanToken = address(new MockDecimals(6));
        assertEq(new StockOracle(c).SCALE(), 1e16, "6-decimal loan token");
        c.loanToken = address(new MockDecimals(18));
        c.feed = address(new MockPhasedFeed(18));
        assertEq(new StockOracle(c).SCALE(), 1e18, "18-decimal feed");
    }

    /// R7: whatever the last two answers and the instant, price() reverts or returns min(a0, a1) x 1e28 with both answers
    /// valid and within JUMP: never 0, never above MAX_ANSWER, never above either answer.
    function testFuzz_R7_neverZeroNeverGarbage_neverAboveEitherAnswer(int256 a1, int256 a0, uint256 mode, uint256 ts) public {
        if (mode % 5 == 4) {
            int256 n = int256(MIN_ANSWER); // F7: around MIN_ANSWER
            (a1, a0) = (bound(a1, n - 2, n + 2), bound(a0, n - 2, n + 2));
        } else if (mode % 4 == 0) {
            (a1, a0) = (bound(a1, -5, 5), bound(a0, -5, 5));
        } else if (mode % 4 == 1) {
            (a1, a0) = (bound(a1, P * 9 / 10, P * 11 / 10), bound(a0, P * 9 / 10, P * 11 / 10));
        } else if (mode % 4 == 2) {
            int256 m = int256(MAX_ANSWER);
            (a1, a0) = (bound(a1, m - 2, m + 2), bound(a0, m - 2, m + 2));
        } else {
            (a1, a0) = (bound(a1, type(int192).min, type(int192).max), bound(a0, type(int192).min, type(int192).max));
        }
        _print(monOpen + 1 minutes, a1);
        _print(monOpen + 2 minutes, a0);
        _at(bound(ts, monOpen + 2 minutes, wedStart + 1 days));
        for (uint256 k; k < 2; ++k) {
            (bool ok, uint256 v,) = _try(k == 0 ? o : oS);
            if (!ok) continue;
            assertTrue(a0 > 0 && a1 > 0, "a non-positive answer is never priced");
            assertTrue(uint256(a0) <= MAX_ANSWER && uint256(a1) <= MAX_ANSWER, "an answer above MAX_ANSWER is never priced");
            assertTrue(uint256(a0) >= MIN_ANSWER && uint256(a1) >= MIN_ANSWER, "an answer below MIN_ANSWER is never priced");
            assertGe(v, MIN_ANSWER, "never below MIN_ANSWER");
            assertGt(v, 0, "never zero");
            assertLe(v, MAX_ANSWER, "never above MAX_ANSWER");
            assertEq(v, uint256(a0 < a1 ? a0 : a1), "min of the last two");
            uint256 d = uint256(a0 > a1 ? a0 - a1 : a1 - a0);
            assertLe(d * 10_000, uint256(a1) * JUMP, "within JUMP");
            // Morpho: collateral x price never overflows for any collateral up to 1e36 raw (1e18 whole tokens)
            assertLt(v * SCALE, type(uint256).max / 1e36);
        }
    }

    // ================================================================== R2: the latest round

    function test_R2_badLatestAnswerReverts() public {
        _print(monOpen + 1 minutes, P);
        int256[4] memory bad = [int256(0), -1, int256(MAX_ANSWER) + 1, 7424400000000000000]; // the last: a real wrong-scale round
        for (uint256 i; i < 4; ++i) {
            _print(monOpen + 10 minutes + i, bad[i]);
            _unpriced(o, StockOracle.BadAnswer.selector);
            _unpriced(oS, StockOracle.BadAnswer.selector);
        }
        // MAX_ANSWER itself is an answer (and the round before it must be within JUMP); one above it is not, even within JUMP
        _print(monOpen + 20 minutes, int256(MAX_ANSWER) - 1);
        _print(monOpen + 21 minutes, int256(MAX_ANSWER));
        assertEq(_priced(o), MAX_ANSWER - 1);
        _print(monOpen + 22 minutes, int256(MAX_ANSWER) + 1);
        _unpriced(o, StockOracle.BadAnswer.selector);
        // a broken feed reverts
        feed.setBroken(true);
        _unpriced(o, StockOracle.BadRound.selector);
        // a feed with no round at all
        StockOracle.Config memory c = _cfg(false);
        c.feed = address(new MockPhasedFeed(8));
        _unpriced(new StockOracle(c), StockOracle.BadAnswer.selector);
    }

    function test_R2_undatedAndFutureDatedRounds() public {
        _monday(P);
        _at(monOpen + 10 minutes);
        feed.pushAt(P, 0);
        _unpriced(o, StockOracle.BadTime.selector);
        feed.pushAt(P, monOpen + 10 minutes + 1);
        _unpriced(o, StockOracle.BadTime.selector);
        _at(monOpen + 10 minutes + 1);
        _unpriced(o, StockOracle.BadRound.selector); // now dated, but the round before it is the undated one
        feed.pushAt(P, monOpen + 10 minutes + 1);
        assertEq(_priced(o), uint256(P));
        feed.pushAt(P, monOpen + 10 minutes); // dated before the round before it
        _unpriced(o, StockOracle.BadRound.selector);
        feed.pushAt(P, monOpen + 10 minutes + 1);
        assertEq(_priced(o), uint256(P));
    }

    /// Age is open-market time (`calendar.openTime`): a weekend does not age an answer.
    function test_R2_aWeekendDoesNotAgeAnAnswer() public {
        // Fri 15:30 New York: 4.5 h of open time before the weekend, then Sun 20:00 -> Tue 15:00 = 43 h; 96 h of wall time
        _print(friOpen + 5 hours, P);
        _print(friOpen + 6 hours, P);
        _at(tueOpen + 5.5 hours);
        assertEq(_priced(o), uint256(P));
    }

    function test_R2_staleExactlyPast49hOfOpenTime() public {
        // Mon 11:00 New York -> Wed 12:00 = 49 h of open time (all inside windows)
        _print(monOpen + 1 hours, P);
        _print(monOpen + 1.5 hours, P);
        _at(wedStart + 16 hours);
        assertEq(_priced(o), uint256(P), "49 h exactly: not stale");
        _at(wedStart + 16 hours + 1);
        _unpriced(o, StockOracle.Stale.selector);
        _unpriced(oS, StockOracle.Stale.selector);
        // across a weekend (wall time far past 49 h): Fri 10:00 -> Tue 11:00 New York = 10 h + 39 h = 49 h of open time exactly
        _print(friOpen + 30 minutes, P);
        _print(friOpen + 30 minutes, P);
        _at(tueOpen + 1.5 hours);
        assertEq(_priced(o), uint256(P), "49 h of open time exactly, 97 h of wall time: not stale");
        _at(tueOpen + 1.5 hours + 1);
        _unpriced(o, StockOracle.Stale.selector);
    }

    // ================================================================== R3: regular session only

    /// Priced only in a REGULAR session; whatever the feed, nothing else.
    function testFuzz_R3_closedIsClosed(uint256 ts) public {
        ts = bound(ts, friOpen, wedStart + 3 days); // to Friday night
        for (uint256 t = friOpen - 1 hours; t <= ts; t += 1 hours) feed.pushAt(P, t); // a live feed, flat
        _at(ts);
        (uint8 kind,,,) = cal.session(ts);
        (bool ok,,) = _try(o);
        (bool okS,,) = _try(oS);
        if (kind != 1) {
            assertFalse(ok || okS, "not REGULAR: unpriced");
            _unpriced(o, StockOracle.Closed.selector);
        } else {
            assertTrue(ok, "REGULAR with two fresh rounds within JUMP: priced");
        }
    }

    function test_R3_sessionEdges_weekendHolidayEarlyAndFastClose() public {
        _print(friOpen - 2 hours, P);
        _print(friOpen - 1 hours, P);
        _at(friOpen - 1);
        _unpriced(o, StockOracle.Closed.selector);
        _at(friOpen);
        assertEq(_priced(o), uint256(P), "09:30:00 is in session");
        _at(friClose - 1);
        assertEq(_priced(o), uint256(P));
        _at(friClose);
        _unpriced(o, StockOracle.Closed.selector);
        _print(friEnd + 20 hours, 99e8); // a weekend print
        _unpriced(o, StockOracle.Closed.selector);
        _at(monStart + 1 hours); // Sunday 21:00: the 24-hour window, not a regular session
        _unpriced(o, StockOracle.Closed.selector);
        _at(monOpen);
        assertEq(_priced(o), 99e8, "the weekend print within JUMP prices at the open (F3)");
        // the Safe closes Tuesday at once: Tuesday's session is unpriced, Monday's is untouched
        _at(monOpen + 1 hours);
        vm.prank(governor);
        cal.closeDay(uint32(FRI + 4));
        assertEq(_priced(o), 99e8);
        _print(tueOpen + 1 hours, 99e8);
        _unpriced(o, StockOracle.Closed.selector);
        _print(wedStart + 13 hours + 31 minutes, 98e8);
        assertEq(_priced(o), 98e8);
        // Thanksgiving 2026-11-26: no session; the day after closes at 13:00
        uint256 thu = cal.daysFromCivil(2026, 11, 26) * 1 days + 5 hours; // midnight New York (EST)
        feed.pushAt(P, thu - 9 hours);
        feed.pushAt(P, thu - 8 hours);
        _at(thu + 14 hours + 30 minutes);
        _unpriced(o, StockOracle.Closed.selector);
        _at(thu + 1 days + 9 hours + 35 minutes);
        assertEq(_priced(o), uint256(P));
        _at(thu + 1 days + 13 hours - 1);
        assertEq(_priced(o), uint256(P));
        _at(thu + 1 days + 13 hours);
        _unpriced(o, StockOracle.Closed.selector);
    }

    // ================================================================== R4: the round before, same proxy phase

    function test_R4_firstRoundOfAPhaseIsNoPrevious() public {
        _print(monOpen + 1 minutes, P);
        _at(monOpen + 10 minutes);
        _unpriced(o, StockOracle.NoPrevious.selector); // the feed's very first round
        _print(monOpen + 11 minutes, P);
        assertEq(_priced(o), uint256(P));
        // the proxy moves to a new aggregator: no round yet, then its first round
        feed.newPhase();
        _unpriced(o, StockOracle.BadAnswer.selector);
        _print(monOpen + 12 minutes, 96e8);
        _unpriced(o, StockOracle.NoPrevious.selector);
        _unpriced(oS, StockOracle.NoPrevious.selector);
        // its second round: priced from the new phase only (the old phase's $100 is never read)
        _print(monOpen + 13 minutes, 97e8);
        assertEq(_priced(o), 96e8);
    }

    function test_R4_badPreviousRound() public {
        _monday(P);
        _print(monOpen + 3 minutes, P);
        _at(monOpen + 10 minutes);
        feed.setRound(1, 2, 0, 0); // a hole (the aggregator never had it)
        _unpriced(o, StockOracle.BadRound.selector);
        int256[3] memory bad = [int256(0), -1, int256(MAX_ANSWER) + 1];
        for (uint256 i; i < 3; ++i) {
            feed.setRound(1, 2, bad[i], monOpen + 2 minutes);
            _unpriced(o, StockOracle.BadAnswer.selector);
        }
        feed.setRound(1, 2, P, monOpen + 3 minutes + 1); // dated after the latest
        _unpriced(o, StockOracle.BadRound.selector);
        feed.setRound(1, 2, P, monOpen + 3 minutes); // the same second: fine
        assertEq(_priced(o), uint256(P));
    }

    // ================================================================== R5: SESSION_ROUNDS

    function test_R5_sessionRounds_bothRoundsInThisSession() public {
        _print(friClose - 1 hours, P);
        _print(monOpen - 10 minutes, P); // pre-market
        _at(monOpen + 1 minutes);
        _unpriced(oS, StockOracle.NotYet.selector);
        assertEq(_priced(o), uint256(P), "off: the standing answers price at the open");
        _print(monOpen + 2 minutes, P); // the first in-session round: the one before it is still pre-open
        _unpriced(oS, StockOracle.NotYet.selector);
        _print(monOpen + 3 minutes, 101e8);
        assertEq(_priced(oS), uint256(P));
        // a round printed at the open itself counts as in-session
        _print(tueOpen, P);
        _print(tueOpen + 1, P);
        assertEq(_priced(oS), uint256(P));
        // and yesterday's rounds never count today
        _at(wedStart + 13 hours + 30 minutes);
        _unpriced(oS, StockOracle.NotYet.selector);
        assertEq(_priced(o), uint256(P));
    }

    // ================================================================== R6: JUMP, exact edges

    function test_R6_jumpEdges() public {
        int256[4] memory a0 = [int256(105e8), 105e8 + 1, 95e8, 95e8 - 1];
        bool[4] memory ok = [true, false, true, false];
        for (uint256 i; i < 4; ++i) {
            _print(monOpen + 10 minutes * (i + 1), P);
            _print(monOpen + 10 minutes * (i + 1) + 1, a0[i]);
            if (ok[i]) assertEq(_priced(o), uint256(a0[i] < P ? a0[i] : P));
            else _unpriced(o, StockOracle.Jump.selector);
        }
        // measured against the round before (a1), not the latest
        _print(tueOpen + 1 minutes, 100e8);
        _print(tueOpen + 2 minutes, 95e8); // -5.00% of 100: priced
        assertEq(_priced(o), 95e8);
        _print(tueOpen + 3 minutes, 99.75e8); // +5.00% of 95: priced at 95
        assertEq(_priced(o), 95e8);
        _print(tueOpen + 4 minutes, 104.7375e8 + 1); // +5.00% of 99.75, plus 1
        _unpriced(o, StockOracle.Jump.selector);
    }

    // ================================================================== F1-F6

    /// F1 (as the code holds it): one wrong LOW round within JUMP of its neighbours prices while it is one of the last two
    /// rounds, from its print to the SECOND round after it (says "until the next round": one round short, see
    ///); never below (1 - JUMP) x the honest round it is compared with; gone once two honest rounds follow.
    function test_F1_wrongLowRoundWithinJump() public {
        _monday(P);
        _print(monOpen + 3 minutes, 96e8); // wrong, -4%
        assertEq(_priced(o), 96e8, "prices while it is the latest");
        _print(monOpen + 4 minutes, P); // honest again: +4.17% of 96, within JUMP
        assertEq(_priced(o), 96e8, "and while it is the round before");
        _print(monOpen + 5 minutes, P);
        assertEq(_priced(o), uint256(P), "gone after the second round after it");
        // beyond JUMP of the honest level on both sides: never priced
        _print(monOpen + 6 minutes, 94e8);
        _unpriced(o, StockOracle.Jump.selector);
        _print(monOpen + 7 minutes, P);
        _unpriced(o, StockOracle.Jump.selector);
        _print(monOpen + 8 minutes, P);
        assertEq(_priced(o), uint256(P));
    }

    /// F1 + F2 fuzzed: the honest market flat at H; one wrong round w of any value anywhere; every priced value is in
    /// [H x (1 - JUMP), H] (never lent against more than the honest answer), and H again two rounds after w.
    function testFuzz_F1_F2_oneWrongRound(uint256 wRaw, uint256 at, uint256 n, bool near) public {
        n = bound(n, 3, 12);
        at = bound(at, 0, n - 1);
        // half the runs near the honest level (inside and just past JUMP, where the rule decides), half anywhere
        uint256 w = near ? bound(wRaw, uint256(P) * 90 / 100, uint256(P) * 110 / 100) : bound(wRaw, 1, MAX_ANSWER);
        for (uint256 i; i < n; ++i) {
            _print(monOpen + (i + 1) * 1 minutes, i == at ? int256(w) : P);
            (bool ok, uint256 v,) = _try(o);
            if (!ok) continue;
            assertLe(v, uint256(P), "F2: never above the honest answer");
            assertGe(v * 10_000, uint256(P) * (10_000 - JUMP), "F1: never below honest x (1 - JUMP)");
            if (i >= at + 2) assertEq(v, uint256(P), "two honest rounds after it: the wrong one is gone");
        }
    }

    /// F2: one wrong HIGH round never prices; two consecutive ones within JUMP do (a persistent feed failure).
    function test_F2_wrongHighRound() public {
        _monday(P);
        _print(monOpen + 3 minutes, 104e8);
        assertEq(_priced(o), uint256(P), "min of the two");
        _print(monOpen + 4 minutes, P);
        assertEq(_priced(o), uint256(P));
        _print(monOpen + 5 minutes, 104e8);
        _print(monOpen + 6 minutes, 104e8);
        assertEq(_priced(o), 104e8, "two consecutive wrong rounds");
    }

    /// F3: on a SESSION_ROUNDS-off market a pre-market print within JUMP sets the opening price when it is LOWER (min caps
    /// a higher one); on a SESSION_ROUNDS market nothing prices until two in-session rounds.
    function test_F3_preMarketPrint() public {
        _print(friClose - 1 minutes, P);
        _print(monOpen - 30 minutes, 97e8);
        _at(monOpen);
        assertEq(_priced(o), 97e8, "a lower pre-market print within JUMP sets the open");
        _unpriced(oS, StockOracle.NotYet.selector);
        _print(tueOpen - 30 minutes, 98e8);
        _print(tueOpen - 20 minutes, 102e8);
        _at(tueOpen);
        assertEq(_priced(o), 98e8, "a higher one does not");
        _print(wedStart + 13 hours, 92e8); // Wed 09:00 New York: -9.8%
        _at(wedStart + 13 hours + 30 minutes);
        _unpriced(o, StockOracle.Jump.selector);
    }

    /// F4: a gap waits for the open, even once the feed has confirmed it overnight; a gap past JUMP printed only once prices
    /// when a second round confirms the new level.
    function test_F4_gapWaitsForTheOpen() public {
        _print(friClose - 2 minutes, P);
        _print(friClose - 1 minutes, P);
        _print(friEnd + 1 hours, 80e8); // Friday night news: -20%
        _print(monStart + 8 hours, 80.5e8); // Monday 04:00 New York: confirmed
        for (uint256 t = friEnd + 1 hours; t < monOpen; t += 1 hours) {
            _at(t);
            (bool ok,,) = _try(o);
            assertFalse(ok, "never priced before the open");
        }
        _at(monOpen);
        assertEq(_priced(o), 80e8, "at the open: the gap level");
        _print(tueOpen - 1 minutes, 60e8); // Tuesday 09:29: -25% printed once
        _at(tueOpen);
        _unpriced(o, StockOracle.Jump.selector);
        _print(tueOpen + 1 minutes, 60.5e8);
        assertEq(_priced(o), 60e8, "the gap level, from the second round");
    }

    /// F5: a dead feed, a proxy phase change, or any issuer action: unpriced (fails closed).
    function test_F5_failsClosed() public {
        _monday(P);
        _at(monOpen + 10 minutes);
        assertEq(_priced(o), uint256(P));
        token.setPaused(true); // an issuer action
        _unpriced(o, StockOracle.Frozen.selector);
        token.setPaused(false);
        feed.setBroken(true); // a broken proxy
        _unpriced(o, StockOracle.BadRound.selector);
        feed.setBroken(false);
        _at(wedStart + 16 hours); // a dead feed: no round for over 49 h of open-market time
        _unpriced(o, StockOracle.Stale.selector);
        feed.newPhase(); // a phase change
        _print(wedStart + 16 hours + 1 minutes, P);
        _unpriced(o, StockOracle.NoPrevious.selector);
    }

    /// F6: at a fast open the price is the lower of the last two rounds: one round under a rising market, never more.
    function test_F6_fastOpenUnderPricesByOneRound() public {
        _print(friClose - 1 minutes, P);
        _print(monOpen - 1 minutes, P);
        int256[5] memory up = [int256(103e8), 105e8, 107e8, 109e8, 111e8];
        int256 prev = P;
        for (uint256 i; i < 5; ++i) {
            _print(monOpen + i * 30, up[i]);
            assertEq(_priced(o), uint256(prev), "priced at the round before");
            prev = up[i];
        }
    }

    // ================================================================== the independent model

    struct Rd {
        int256 a;
        uint256 t;
    }

    function _regular(uint256 x) internal view returns (bool, uint256) {
        uint256[4] memory opens = [friOpen, monOpen, tueOpen, wedStart + 13 hours + 30 minutes];
        for (uint256 i; i < 4; ++i) {
            if (x >= opens[i] && x < opens[i] + 6.5 hours) return (true, opens[i]);
        }
        return (false, 0);
    }

    /// Open-market time of [a, b]: the windows Thu 20:00 -> Fri 20:00 and Sun 20:00 -> Wed 20:00 (New York, contiguous).
    function _openTime(uint256 a, uint256 b) internal view returns (uint256 tot) {
        uint256[2] memory s = [FRI * 1 days, monStart];
        uint256[2] memory e = [friEnd, wedStart + 1 days];
        for (uint256 i; i < 2; ++i) {
            uint256 lo = a > s[i] ? a : s[i];
            uint256 hi = b < e[i] ? b : e[i];
            if (hi > lo) tot += hi - lo;
        }
    }

    /// the design report written again from the spec, with this week's calendar by hand.
    function _model(Rd[] memory r, uint256 n, uint256 x, bool sr) internal view returns (uint256 v, bytes4 why) {
        if (n == 0) return (0, StockOracle.BadAnswer.selector);
        Rd memory l = r[n - 1];
        if (l.a <= 0 || uint256(l.a) > MAX_ANSWER) return (0, StockOracle.BadAnswer.selector);
        if (x - l.t > 49 hours && _openTime(l.t, x) > 49 hours) return (0, StockOracle.Stale.selector);
        (bool reg, uint256 open) = _regular(x);
        if (!reg) return (0, StockOracle.Closed.selector);
        if (n == 1) return (0, StockOracle.NoPrevious.selector);
        Rd memory p = r[n - 2];
        if (p.a <= 0 || uint256(p.a) > MAX_ANSWER) return (0, StockOracle.BadAnswer.selector);
        if (sr && p.t < open && x < open + 30 minutes) return (0, StockOracle.NotYet.selector); // SESSION_WAIT (SOS-1)
        uint256 a0 = uint256(l.a);
        uint256 a1 = uint256(p.a);
        uint256 d = a0 > a1 ? a0 - a1 : a1 - a0;
        if (d * 10_000 > a1 * JUMP) return (0, StockOracle.Jump.selector);
        return (a0 < a1 ? a0 : a1, bytes4(0));
    }

    /// The contract equals the model (value, or the revert reason) at every step of a random history: rounds of random
    /// size (inside and past JUMP, garbage, zero), random gaps across sessions, nights and the weekend, proxy phase changes.
    function testFuzz_modelAgreement(uint256 seed) public {
        Rd[] memory r = new Rd[](40);
        uint256 n;
        uint256 t = friOpen - 1 hours;
        int256 last = P;
        for (uint256 i; i < 40; ++i) {
            uint256 z = uint256(keccak256(abi.encode(seed, i)));
            uint256 kind = z % 16;
            t += (z >> 8) % 4 == 0 ? (z >> 16) % 30 hours : (z >> 16) % 20 minutes;
            if (t > wedStart + 1 days) break;
            if (kind == 0) {
                feed.newPhase();
                n = 0;
            } else {
                int256 a;
                if (kind == 1) a = int256(MAX_ANSWER) + 1;
                else if (kind == 2) a = 0;
                else if (kind < 5) a = last * int256(9_000 + (z >> 32) % 2_000) / 10_000; // up to +-10%
                else a = last * int256(9_700 + (z >> 32) % 600) / 10_000; // up to +-3%
                if (a > 0 && uint256(a) <= MAX_ANSWER) last = a;
                _print(t, a);
                r[n++] = Rd(a, t);
            }
            uint256 x = t + (z >> 64) % 3 hours;
            if (x > wedStart + 1 days) x = wedStart + 1 days;
            _at(x);
            for (uint256 k; k < 2; ++k) {
                (uint256 mv, bytes4 mwhy) = _model(r, n, x, k == 1);
                (bool ok, uint256 v, bytes4 why) = _try(k == 0 ? o : oS);
                if (mwhy == bytes4(0)) {
                    assertTrue(ok, string.concat("model prices, contract reverts ", vm.toString(why)));
                    assertEq(v, mv);
                } else {
                    assertFalse(ok, "model unpriced, contract priced");
                    assertEq(why, mwhy, "the same reason");
                }
            }
        }
    }

    // ================================================================== config and gas

    /// Every case is checked (`_refused` uses try/catch: under `vm.expectRevert` + `new` a suite once stopped at the first).
    function test_badConfigRefused() public {
        StockOracle.Config memory c = _cfg(false);
        c.jump = 0;
        _refused(c);
        c = _cfg(false);
        c.jump = 2_001;
        _refused(c);
        c = _cfg(false);
        c.jump = 2_000;
        new StockOracle(c);
        c = _cfg(false);
        c.smallStep = 0.05e18 + 1;
        _refused(c);
        c = _cfg(false);
        c.token = address(loan); // no registry, no multiplier
        _refused(c);
        c = _cfg(false);
        c.calendar = address(0xCA1);
        _refused(c);
        c = _cfg(false);
        c.morpho = address(0);
        _refused(c);
        c = _cfg(false);
        c.governor = address(0);
        _refused(c);
        c = _cfg(false);
        c.maxAnswer = 0;
        _refused(c);
        c = _cfg(false);
        c.minAnswer = 0; // the answer floor: a floor is required
        _refused(c);
        c = _cfg(false);
        c.minAnswer = c.maxAnswer;
        _refused(c);
        c = _cfg(false);
        c.pulse = address(0xBEEF); // a Pulse with no code
        _refused(c);
        c = _cfg(false);
        c.maxAnswer = uint256(type(uint128).max) + 1;
        _refused(c);
        c = _cfg(false);
        c.loanToken = address(new MockDecimals(2)); // 36 + 2 - 18 - 8 >= 0 is fine
        new StockOracle(c);
        c.feed = address(new MockPhasedFeed(30)); // 18 + 30 > 38
        _refused(c);
        c = _cfg(false);
        c.loanToken = address(new MockDecimals(37));
        _refused(c);
    }

    function _refused(StockOracle.Config memory c) internal {
        try new StockOracle(c) returns (StockOracle) {
            revert("constructed");
        } catch (bytes memory e) {
            assertEq(bytes4(e), StockOracle.BadConfig.selector);
        }
    }

    function test_gas_priceOnAMockFeed() public {
        _monday(P);
        _at(monOpen + 10 minutes);
        uint256 g = gasleft();
        o.price();
        emit log_named_uint("gas price() (2 feed reads)", g - gasleft());
        g = gasleft();
        oS.price();
        emit log_named_uint("gas price() SESSION_ROUNDS", g - gasleft());
    }
}
