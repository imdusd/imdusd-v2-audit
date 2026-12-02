// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StockOracleBase} from "../utils/StockOracleBase.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";
import {MarketCalendar2} from "../../src/stocks/MarketCalendar2.sol";
import {MockDecimals, MockPhasedFeed} from "../utils/StockOracleMocks.sol";

/// @notice StockOracle, properties O1-O7 and O10 and the close checkpoint (O8, O9, O12: StockOracleMultiplier.t.sol;
/// O11 on live Morpho: test/fork/StockOracle.fork.t.sol). Each test names the property it proves; bounds are asserted
/// against the answers the mock feed held, never against the oracle's own state.
contract StockOracleTest is StockOracleBase {
    function setUp() public {
        _deploy();
    }

    // ================================================================== O1: never zero, never garbage; the scale

    /// O1 scale: 1 token (1e18 raw) at $100 is worth 100e18 raw imdUSD in Morpho's own health formula.
    function test_O1_scaleIsMorphos1e36() public {
        _print(friOpen - 10 minutes, P); // held at... no close yet: use Monday
        _at(monOpen + 10 minutes);
        uint256 p = oReg.price();
        assertEq(p, uint256(P) * 1e28, "answer x 1e28");
        assertEq(oReg.SCALE(), 1e28);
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

    /// O1: whatever the latest answer and the instant, price() reverts or returns v x 1e28 with v > 0 one of: the latest
    /// answer, the close answer, the session clamp on it. Never 0, never above MAX_ANSWER.
    function testFuzz_O1_neverZeroNeverGarbage(int256 answer, uint256 mode, uint256 ts, bool hours24, bool stored) public {
        _print(friOpen + 1 hours, P); // the answer held at Friday's close
        if (mode % 4 == 0) answer = bound(answer, -5, 5);
        else if (mode % 4 == 1) answer = bound(answer, 1, 3 * P);
        else if (mode % 4 == 2) answer = bound(answer, int256(MAX_ANSWER) - 2, int256(MAX_ANSWER) + 2);
        else answer = bound(answer, type(int192).min, type(int192).max);
        ts = bound(ts, friClose + 2, wedStart);
        StockOracle o = hours24 ? o24 : oReg;
        if (stored) {
            _at(friClose + 1);
            o.checkpoint(feed.latestId());
        }
        _print(friClose + 1, answer);
        _at(ts);
        (bool ok, uint256 v,) = _try(o);
        if (!ok) return;
        assertGt(v, 0, "never zero");
        assertLe(v, MAX_ANSWER, "never above MAX_ANSWER");
        assertGt(answer, 0, "a non-positive answer is never priced");
        uint256 clamp = uint256(P) * (10_000 + UP) / 10_000;
        assertTrue(v == uint256(answer) || v == uint256(P) || v == clamp, "an answer the feed held, or the clamp on it");
        // Morpho: collateral x price never overflows for any collateral up to 1e36 raw (1e18 whole tokens)
        assertLt(v * SCALE, type(uint256).max / 1e36);
    }

    function test_O1_zeroNegativeAndGarbageAnswersRevert() public {
        _print(friOpen, P);
        int256[4] memory bad = [int256(0), -1, int256(MAX_ANSWER) + 1, 7424400000000000000]; // the last: a real wrong-scale round
        for (uint256 i; i < 4; ++i) {
            _print(monOpen + 10 minutes + i, bad[i]);
            _unpriced(oReg, StockOracle.BadAnswer.selector);
            _unpriced(o24, StockOracle.BadAnswer.selector);
        }
        // each garbage round alone (the rise rule: the in-session window walk also refuses a bad round it reads, so the latest
        // round's own check is tested where no other round is in the window)
        for (uint256 i; i < 4; ++i) {
            uint256 t = monOpen + 30 minutes + i * 10 minutes;
            _print(t, bad[i]);
            vm.warp(t + 6 minutes);
            _unpriced(oReg, StockOracle.BadAnswer.selector);
            _unpriced(o24, StockOracle.BadAnswer.selector);
        }
        _print(monOpen + 80 minutes, P); // the bad rounds leave the window again
        _print(monOpen + 81 minutes, int256(MAX_ANSWER));
        // the rise rule: in session every price reads the answers held over the last HOLD_DROP, so a garbage round still held
        // at one of those instants keeps the market unpriced (fail closed) until it has left the window
        _print(monOpen + 90 minutes, bad[2]);
        _print(monOpen + 90 minutes + 30, int256(MAX_ANSWER));
        _unpriced(oReg, StockOracle.BadAnswer.selector);
        _at(monOpen + 96 minutes);
        // MAX_ANSWER itself is an answer; it is far above the session clamp
        assertEq(_priced(oReg), uint256(P) * 12 / 10);
        // a broken feed reverts
        feed.setBroken(true);
        _unpriced(oReg, StockOracle.BadRound.selector);
    }

    /// Every case is checked (a review before wave 7): under `vm.expectRevert` + `new StockOracle(c)` this suite stopped
    /// after the first case (a mutant removing `down >= BPS` survived); `_refused` uses try/catch.
    function test_O1_badConfigRefused() public {
        StockOracle.Config memory c = _cfg(true);
        c.bound = 0;
        _refused(c);
        c = _cfg(true);
        c.hold = 0;
        _refused(c);
        c = _cfg(false);
        c.hold = 1;
        _refused(c);
        c = _cfg(true);
        c.down = 10_000;
        _refused(c);
        c = _cfg(true);
        c.token = address(loan); // no registry, no multiplier
        _refused(c);
        c = _cfg(true);
        c.calendar = address(0xCA1);
        _refused(c);
        c = _cfg(true);
        c.maxAnswer = 0;
        _refused(c);
        c = _cfg(true);
        c.loanToken = address(new MockDecimals(2)); // 36 + 2 - 18 - 8 >= 0 is fine
        new StockOracle(c);
        c.feed = address(new MockPhasedFeed(30)); // 18 + 30 > 38
        _refused(c);
    }

    function _refused(StockOracle.Config memory c) internal {
        try new StockOracle(c) returns (StockOracle) {
            revert("constructed");
        } catch (bytes memory e) {
            assertEq(bytes4(e), StockOracle.BadConfig.selector);
        }
    }

    // ================================================================== O2: the session, both directions

    /// O2: in session the price is the latest answer inside [C(1-DOWN), C(1+UP)], the clamp above it, unpriced below it; a
    /// rise above the held answer counts only once held (the rise rule: 2 x DROP_STEP = 150 s), a fall at once.
    function testFuzz_O2_sessionFollowsClampsOrRefuses(uint256 answer, uint256 when, bool hours24, bool stored) public {
        StockOracle o = hours24 ? o24 : oReg;
        _print(friOpen + 1 hours, P);
        if (stored) {
            _at(friClose);
            vm.prank(stranger);
            o.checkpoint(feed.latestId());
        }
        answer = bound(answer, 1, uint256(P) * 3);
        _print(monOpen, P); // the open's first round (the open rule: an in-session round holds every sample from open + 300 s)
        when = bound(when, monOpen + 5 minutes, monClose - 151);
        _print(when, int256(answer));
        (bool ok, uint256 v, bytes4 why) = _try(o);
        uint256 c = uint256(P);
        if (answer * 10_000 < c * (10_000 - DOWN)) {
            assertFalse(ok, "below the range is unpriced");
            assertEq(why, StockOracle.BelowRange.selector);
            return;
        }
        assertEq(v, answer < c ? answer : c, "at the print: a fall at once, a rise not before it is held");
        _at(when + 150);
        v = _priced(o);
        if (answer > c * (10_000 + UP) / 10_000) {
            assertEq(v, c * (10_000 + UP) / 10_000, "above the range is clamped");
        } else {
            assertEq(v, answer, "inside the range the latest answer, held, is the price");
        }
    }

    function test_O2_exactEdges() public {
        _print(friOpen + 1 hours, P);
        _print(monOpen, P); // the open rule: every sample instant is held in session from monOpen + 300 s
        uint256 t0 = monOpen + 5 minutes;
        _print(t0 + 1, P * 65 / 100); // exactly C x (1 - 35%)
        assertEq(_priced(oReg), uint256(P) * 65 / 100, "an honest fall of DOWN is followed at once");
        _print(t0 + 2, P * 65 / 100 - 1);
        _unpriced(oReg, StockOracle.BelowRange.selector);
        _print(t0 + 3, P * 120 / 100);
        assertEq(_priced(oReg), uint256(P), "the rise rule: a rise is not priced before it is held");
        _at(t0 + 3 + 150);
        assertEq(_priced(oReg), uint256(P) * 120 / 100, "held at 3 of 5 instants: priced");
        _print(t0 + 4 + 150, P * 120 / 100 + 1);
        _at(t0 + 4 + 300);
        assertEq(_priced(oReg), uint256(P) * 120 / 100, "no value above C x (1 + UP) is lent against");
    }

    // ================================================================== O3 / O4: off-session

    /// O3: a rise off-session never adds borrowing power: the price stays C.
    function test_O3_offSessionRiseIsCappedAtTheClose() public {
        _print(friOpen + 1 hours, P);
        _print(monClose - 1 hours - 1, 104e8); // the answer held at Monday's close
        _print(monClose + 5 minutes, 109e8);
        assertEq(_priced(o24), 104e8, "post-market rise: the close answer");
        _print(tueStart + 2 hours, 112e8);
        assertEq(_priced(o24), 104e8, "overnight rise: the close answer");
        _print(tueStart + 3 hours, 115e8); // more than BOUND above C
        _unpriced(o24, StockOracle.OutOfBound.selector);
        _print(tueStart + 4 hours, 104e8 * 110 / 100); // exactly BOUND
        assertEq(_priced(o24), 104e8);
        _unpriced(oReg, StockOracle.Closed.selector);
    }

    /// O4: a dip shorter than HOLD never lowers the price; a fall that lasts HOLD is followed in full; beyond BOUND unpriced.
    function test_O4_dipShorterThanHoldIsIgnored_longerIsFollowed() public {
        _print(friOpen + 1 hours, P);
        _print(monClose - 1 hours - 1, 104e8);
        uint256 t0 = tueStart + 2 hours;
        _print(t0, 97e8); // a fall
        assertEq(_priced(o24), 104e8, "at the print: the answer held before it is still inside HOLD");
        _at(t0 + HOLD - 1);
        assertEq(_priced(o24), 104e8, "one second short of HOLD");
        _at(t0 + HOLD);
        assertEq(_priced(o24), 97e8, "held for the whole of HOLD: followed in full");
        // a second, shorter dip and a recovery
        _print(t0 + HOLD + 10 minutes, 95e8);
        assertEq(_priced(o24), 97e8, "the lower print waits its own HOLD");
        _print(t0 + HOLD + 20 minutes, 99e8);
        assertEq(_priced(o24), 99e8, "a rise back is followed at once (up to C)");
        _at(t0 + 2 * HOLD + 19 minutes);
        assertEq(_priced(o24), 99e8);
        // beyond BOUND below the close: unpriced, however long it stands
        _print(t0 + 3 * HOLD, 104e8 * 90 / 100 - 1);
        _unpriced(o24, StockOracle.OutOfBound.selector);
        _at(t0 + 5 * HOLD);
        _unpriced(o24, StockOracle.OutOfBound.selector);
        _print(t0 + 5 * HOLD + 1, 104e8 * 90 / 100); // exactly BOUND
        _at(t0 + 6 * HOLD + 1);
        assertEq(_priced(o24), 104e8 * 90 / 100);
    }

    /// Timing: at 16:00 the price is continuous (it moves from the answer to min(high, C) with C that same answer).
    function test_O34_continuousAtTheClose() public {
        _print(friOpen + 1 hours, P);
        _print(monOpen + 1 hours, 98e8);
        _at(monClose - 1);
        assertEq(_priced(o24), 98e8);
        _at(monClose);
        assertEq(_priced(o24), 98e8, "16:00:00 is off-session; C is the answer held now");
        _unpriced(oReg, StockOracle.Closed.selector);
    }

    // ================================================================== O2-O4, O6, O7 against a model

    uint256[] internal mT;
    int256[] internal mA;

    /// The whole rule against an independent model over random rounds and instants, Fri 2026-10-16 to Wed 10-21.
    function testFuzz_O2_O3_O4_modelAgreement(uint256 seed, uint256 n, uint256 ts, bool hours24) public {
        n = bound(n, 1, 45);
        uint256 t = friOpen - 30 minutes;
        int256 a = P;
        for (uint256 i; i < n; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            mT.push(t);
            mA.push(a);
            uint256 g = r % 8 == 0 ? 2 hours + (r >> 8) % 20 hours : 1 + (r >> 8) % 40 minutes;
            t += g;
            int256 d = int256((r >> 40) % 601) - 300; // +-3%
            if ((r >> 80) % 16 == 0) d = int256((r >> 90) % 3001) - 1500; // a spike of up to +-15%
            a = a * (10_000 + d) / 10_000;
            if ((r >> 120) % 40 == 0) a = int256((r >> 130) % 3) - 1; // -1, 0, 1
            if (a == 0 && (r >> 140) % 2 == 0) a = P;
            if (t > wedStart + 2 hours) break;
        }
        ts = bound(ts, mT[0], wedStart + 2 hours);
        uint256 m;
        for (; m < mT.length && mT[m] <= ts; ++m) feed.pushAt(mA[m], mT[m]);
        vm.warp(ts);
        (bool ok, uint256 v,) = _try(hours24 ? o24 : oReg);
        (bool mok, uint256 mv) = _model(ts, m, hours24);
        assertEq(ok, mok, "priced or not");
        assertEq(v, mv, "value");
    }

    function _valid(int256 a) internal pure returns (bool) {
        return a > 0 && uint256(a) <= MAX_ANSWER;
    }

    /// @dev The answer held at `at` among the first `m` rounds (index + 1; 0 = none).
    function _heldAt(uint256 at, uint256 m) internal view returns (uint256 i) {
        for (i = m; i > 0 && mT[i - 1] > at; --i) {}
    }

    /// @dev The median close of `lastClose` among the first `m` rounds: the median of the answers held at the 7 instants
    /// 5 min apart ending at the close (false: a sample has no round or an invalid one).
    function _medianClose(uint256 lastClose, uint256 m) internal view returns (bool, uint256) {
        uint256[7] memory v;
        for (uint256 k; k < 7; ++k) {
            uint256 i = _heldAt(lastClose - (6 - k) * 5 minutes, m);
            if (i == 0 || !_valid(mA[i - 1])) return (false, 0);
            v[k] = uint256(mA[i - 1]);
        }
        for (uint256 i = 1; i < 7; ++i) {
            for (uint256 k = i; k > 0 && v[k - 1] > v[k]; --k) (v[k - 1], v[k]) = (v[k], v[k - 1]);
        }
        return (true, v[3]);
    }

    function _model(uint256 ts, uint256 m, bool hours24) internal view returns (bool, uint256) {
        int256 a = mA[m - 1];
        uint256 at = mT[m - 1];
        if (!_valid(a)) return (false, 0);
        // open-market time since the print
        uint256[2][4] memory w = [
            [FRI * 1 days, friEnd], [monStart, tueStart], [tueStart, wedStart], [wedStart, wedStart + 1 days]
        ];
        uint256 age;
        for (uint256 i; i < 4; ++i) {
            uint256 s = w[i][0] > at ? w[i][0] : at;
            uint256 e = w[i][1] < ts ? w[i][1] : ts;
            if (e > s) age += e - s;
        }
        if (age > 49 hours) return (false, 0);
        // the session
        bool regular;
        uint256 lastClose;
        uint256 open;
        uint256 start;
        if (ts < friEnd) {
            (start, open) = (FRI * 1 days, friOpen);
            regular = ts >= friOpen && ts < friClose;
            lastClose = ts >= friClose ? friClose : friClose - 1 days;
        } else if (ts < monStart) {
            return (false, 0);
        } else if (ts < tueStart) {
            (start, open) = (monStart, monOpen);
            regular = ts >= monOpen && ts < monClose;
            lastClose = ts >= monClose ? monClose : friClose;
        } else if (ts < wedStart) {
            (start, open) = (tueStart, tueOpen);
            regular = ts >= tueOpen && ts < tueClose;
            lastClose = ts >= tueClose ? tueClose : monClose;
        } else {
            (start, open) = (wedStart, wedStart + 13 hours + 30 minutes);
            lastClose = tueClose;
        }
        if (!regular && !hours24) return (false, 0);
        (bool cok, uint256 c) = _medianClose(lastClose, m);
        if (regular) {
            if (at < open && ts < open + 5 minutes) return (false, 0);
            if (!cok) return (false, 0);
            if (uint256(a) * 10_000 < c * (10_000 - DOWN)) return (false, 0);
            // M: the median of the answers held at ts - k x 75 s (k = 0..4); every round walked through must be valid
            uint256 oldest = _heldAt(ts - 300, m);
            if (oldest == 0) return (false, 0);
            for (uint256 i = oldest; i <= m; ++i) {
                if (!_valid(mA[i - 1])) return (false, 0);
            }
            // the open rule: once a round printed at or after the open, no round printed before it may hold a sample instant
            if (at >= open && mT[oldest - 1] < open) return (false, 0);
            uint256[5] memory s;
            for (uint256 k; k < 5; ++k) s[k] = uint256(mA[_heldAt(ts - k * 75, m) - 1]);
            for (uint256 i = 1; i < 5; ++i) {
                for (uint256 k = i; k > 0 && s[k - 1] > s[k]; --k) (s[k - 1], s[k]) = (s[k], s[k - 1]);
            }
            if (s[2] * 10_000 < c * (10_000 - DOWN)) return (false, 0);
            // SOFT == DOWN here (no held region): min(answer, M, cap) (the rise rule)
            uint256 cap = c * (10_000 + UP) / 10_000;
            uint256 v = uint256(a) < s[2] ? uint256(a) : s[2];
            return (true, v < cap ? v : cap);
        }
        if (ts < start + 15 minutes) return (false, 0);
        // the highest answer held in [ts - HOLD, ts]
        uint256 first = _heldAt(ts - HOLD, m);
        if (first == 0) return (false, 0); // the feed's first round is younger than the window
        uint256 h;
        for (uint256 i = first; i <= m; ++i) {
            if (!_valid(mA[i - 1])) return (false, 0);
            if (uint256(mA[i - 1]) > h) h = uint256(mA[i - 1]);
        }
        if (!cok) return (false, 0);
        uint256 cc = c;
        uint256 diff = uint256(a) > cc ? uint256(a) - cc : cc - uint256(a);
        if (diff * 10_000 > cc * BOUND) return (false, 0);
        return (true, h < cc ? h : cc);
    }

    /// O3 / O4 stated directly on what the feed held (not through the model's price): off-session, any priced value is
    /// <= C, <= the highest answer held in the last HOLD, and < C only if no answer held in the last HOLD reached C.
    function testFuzz_O3_O4_boundsAgainstHeldAnswers(uint256 seed, uint256 n, uint256 ts) public {
        n = bound(n, 2, 30);
        uint256 t = monClose - 3 hours;
        int256 a = P;
        _print(friOpen, P);
        mT.push(friOpen);
        mA.push(P);
        for (uint256 i; i < n; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            mT.push(t);
            mA.push(a);
            t += 1 + (r >> 8) % 50 minutes;
            a = a * (10_000 + int256((r >> 40) % 801) - 400) / 10_000;
        }
        ts = bound(ts, tueStart + 15 minutes, tueOpen - 1);
        uint256 m;
        for (m = 1; m < mT.length && mT[m] <= ts; ++m) feed.pushAt(mA[m], mT[m]);
        vm.warp(ts);
        (bool ok, uint256 v,) = _try(o24);
        if (!ok) return;
        (, uint256 c) = _medianClose(monClose, m);
        uint256 high;
        for (uint256 i = _heldAt(ts - HOLD, m); i <= m; ++i) {
            if (uint256(mA[i - 1]) > high) high = uint256(mA[i - 1]);
        }
        assertLe(v, c, "O3: never above the close answer");
        assertLe(v, high, "O3: never above the highest answer held in the last HOLD");
        if (v < c) assertLt(high, c, "O4: below C only if nothing held in the last HOLD reached C");
        assertEq(v, high < c ? high : c);
        uint256 latest = uint256(mA[m - 1]);
        assertLe((latest > c ? latest - c : c - latest) * 10_000, c * BOUND, "O4: a latest answer beyond BOUND is unpriced");
    }

    // ================================================================== O5: liveness

    /// O5: in a session with a live feed and an answer in range, price() returns from at most 5 minutes after the open,
    /// with no call of ours while at most MAX_ROUNDS rounds printed since the close, and with one stranger's checkpoint after.
    function test_O5_sessionLiveness() public {
        _print(friOpen + 1 hours, P);
        _at(monOpen);
        _unpriced(oReg, StockOracle.OpenGrace.selector); // the standing answer was printed before the open
        _at(monOpen + 5 minutes - 1);
        _unpriced(oReg, StockOracle.OpenGrace.selector);
        _at(monOpen + 5 minutes);
        assertEq(_priced(oReg), uint256(P), "5 minutes in: the standing answer prices, nobody called anything");
        assertEq(oReg.closeTime(), 0, "no checkpoint was needed");
        // an in-session rise prices once held (the rise rule: 2 x DROP_STEP), a fall at once
        _at(tueOpen);
        _unpriced(oReg, StockOracle.OpenGrace.selector);
        _print(tueOpen + 1, 101e8);
        // the open rule: once a round prints in session, no price until it holds every sample instant (its print + 300 s)
        _unpriced(oReg, StockOracle.OpenGrace.selector);
        _at(tueOpen + 1 + 300 - 1);
        _unpriced(oReg, StockOracle.OpenGrace.selector);
        _at(tueOpen + 1 + 300);
        assertEq(_priced(oReg), 101e8);
        _print(tueOpen + 400, 99e8);
        assertEq(_priced(oReg), 99e8, "a fall at once");
    }

    function test_O5_beyondMaxRounds_oneCheckpointByAnyone() public {
        _print(friOpen + 1 hours, P);
        for (uint256 i = 1; i <= 128; ++i) _print(friClose + i * 60, P + int256(i));
        _at(monOpen + 5 minutes);
        assertEq(_priced(oReg), uint256(P) + 128, "128 rounds since the close: the walk still finds C");
        _print(monOpen + 6 minutes, P + 129);
        _unpriced(oReg, StockOracle.NoClose.selector); // 129 reads would be needed
        vm.prank(stranger);
        oReg.checkpoint(uint80(1 << 64 | 1));
        // the open rule: the first in-session round (monOpen + 6 min) prices once it holds every sample instant
        _unpriced(oReg, StockOracle.OpenGrace.selector);
        _at(monOpen + 6 minutes + 300);
        assertEq(_priced(oReg), uint256(P) + 129, "one permissionless checkpoint restores the price");
        assertEq(oReg.closeAnswer(), uint256(P));
        assertEq(oReg.closeTime(), friClose);
    }

    function test_O5_offSessionLiveFrom2015() public {
        _print(friOpen + 1 hours, P);
        _at(monStart);
        _unpriced(o24, StockOracle.EveningGrace.selector);
        _print(monStart + 3 minutes, 93e8); // a false print in the first minutes (2026-10-20 20:02-20:06)
        _unpriced(o24, StockOracle.EveningGrace.selector);
        _print(monStart + 7 minutes, P);
        _at(monStart + 15 minutes - 1);
        _unpriced(o24, StockOracle.EveningGrace.selector);
        _at(monStart + 15 minutes);
        assertEq(_priced(o24), uint256(P), "from 20:15, and the false print never lowered it");
        // the 20:00 after a regular close has its own grace
        _at(tueStart + 14 minutes);
        _unpriced(o24, StockOracle.EveningGrace.selector);
        _at(monClose + 1);
        assertEq(_priced(o24), uint256(P), "16:00-20:00 has none");
    }

    // ================================================================== O6: closed is closed

    /// O6: priced only inside the regular session (regular-hours) or the 24-hour window (24-hour).
    function testFuzz_O6_closedIsClosed(uint256 ts) public {
        _print(friOpen + 1 hours, P);
        ts = bound(ts, friOpen + 1 hours, wedStart + 3 days); // to Friday night
        // a live feed: one print an hour, flat
        for (uint256 t = friOpen + 2 hours; t <= ts; t += 4 hours) feed.pushAt(P, t);
        _at(ts);
        (uint8 kind,,,) = cal.session(ts);
        (bool okR,,) = _try(oReg);
        (bool ok24,,) = _try(o24);
        if (kind == 0) assertFalse(okR || ok24, "CLOSED: both unpriced");
        if (kind == 2) assertFalse(okR, "EXTENDED: a regular-hours market is unpriced");
        if (okR) assertEq(kind, 1);
        if (ok24) assertTrue(kind != 0);
    }

    function test_O6_weekendHolidayAndFastClose() public {
        _print(friOpen + 1 hours, P);
        _at(friEnd);
        _unpriced(o24, StockOracle.Closed.selector);
        _print(friEnd + 20 hours, 60e8); // a weekend print cannot price
        _unpriced(o24, StockOracle.Closed.selector);
        _unpriced(oReg, StockOracle.Closed.selector);
        _print(monStart + 20 minutes, P);
        assertEq(_priced(o24), uint256(P));
        // the Safe closes Tuesday at once: the whole of Tuesday's window is unpriced, Monday's is untouched
        _at(monOpen + 1 hours);
        vm.prank(governor);
        cal.closeDay(uint32(FRI + 4));
        assertEq(_priced(oReg), uint256(P));
        _print(tueStart + 1 hours, P);
        _unpriced(o24, StockOracle.Closed.selector);
        _print(tueOpen + 1 hours, P);
        _unpriced(oReg, StockOracle.Closed.selector);
        // Wednesday prices against MONDAY's close answer (a real held answer; governance supplied none)
        _print(wedStart + 13 hours + 31 minutes, 99e8);
        _unpriced(oReg, StockOracle.OpenGrace.selector); // the open rule: from 09:36
        _at(wedStart + 13 hours + 36 minutes);
        assertEq(_priced(oReg), 99e8);
        // Thanksgiving 2026-11-26: no window; the day after closes at 13:00
        uint256 thu = cal.daysFromCivil(2026, 11, 26) * 1 days + 5 hours; // midnight New York (EST)
        feed.pushAt(P, thu - 9 hours);
        _at(thu + 12 hours);
        _unpriced(o24, StockOracle.Closed.selector);
        _at(thu + 1 days + 9 hours + 35 minutes);
        assertEq(_priced(oReg), uint256(P));
        _at(thu + 1 days + 13 hours);
        _unpriced(oReg, StockOracle.Closed.selector);
        assertEq(_priced(o24), uint256(P), "early close: the window runs to 17:00");
        _at(thu + 1 days + 17 hours);
        _unpriced(o24, StockOracle.Closed.selector);
    }

    // ================================================================== O7: stale is unpriced

    function test_O7_ageIsOpenMarketTime() public {
        _print(friOpen + 1 hours, P);
        _print(friEnd - 1 hours, P); // Fri 19:00: 1 h of open time before the weekend
        _at(tueStart + 23 hours); // + Sun 20:00 -> Tue 19:00 = 47 h: 48 h of open time, 96 h of wall time
        assertEq(_priced(o24), uint256(P), "a weekend does not age an answer");
        _at(wedStart); // 49 h exactly
        _unpriced(o24, StockOracle.EveningGrace.selector); // not Stale
        _at(wedStart + 1);
        _unpriced(o24, StockOracle.Stale.selector);
        _unpriced(oReg, StockOracle.Stale.selector);
    }

    function test_O7_undatedAndFutureDatedRoundsRevert() public {
        _print(friOpen + 1 hours, P);
        _at(friClose);
        oReg.checkpoint(feed.latestId());
        _at(monOpen + 10 minutes);
        feed.pushAt(P, 0);
        _unpriced(oReg, StockOracle.BadTime.selector);
        feed.pushAt(P, monOpen + 10 minutes + 1);
        _unpriced(oReg, StockOracle.BadTime.selector);
        feed.pushAt(P, monOpen + 10 minutes);
        // the rise rule: the undated / future-dated rounds stand inside the last HOLD_DROP: in session unpriced (fail closed)
        _unpriced(oReg, StockOracle.BadRound.selector);
        _at(monOpen + 15 minutes);
        assertEq(_priced(oReg), uint256(P), "once they have left the window");
        // a feed with no round at all
        StockOracle.Config memory c = _cfg(false);
        c.feed = address(new MockPhasedFeed(8));
        StockOracle empty = new StockOracle(c);
        _unpriced(empty, StockOracle.BadAnswer.selector);
    }

    /// O7 over the whole calendar (FRAMING lesson 10): the feed prints once per window (its 24 h heartbeat pauses while the
    /// market is closed). With ONE heartbeat missed at any position the answer is never stale; with two it always is.
    function test_O7_oneMissedHeartbeatAnywhere_2026to2028() public {
        uint256 first = cal.daysFromCivil(2026, 11, 23);
        uint256 last = cal.daysFromCivil(2028, 12, 22);
        uint256[3] memory start; // the last three windows' starts
        uint256 checked;
        for (uint256 day = first; day <= last; ++day) {
            if (!cal.isTradingDay(day)) continue;
            (uint64 s,,, uint64 e) = cal.windowOf(day);
            (start[0], start[1], start[2]) = (start[1], start[2], s);
            if (start[0] == 0) continue;
            // printed at the start of the window before last; the print of the last window is missing
            assertLe(cal.openTime(start[1], e - 1), 49 hours, "one missed heartbeat must not be stale");
            // printed two windows back; two prints missing
            if (e - s == 24 hours) assertGt(cal.openTime(start[0], e - 1), 49 hours, "two missed heartbeats are stale");
            if (checked++ % 25 == 0) {
                // and through the oracle itself
                vm.warp(start[1]);
                feed.pushAt(P, start[1]);
                vm.warp(e - 1);
                (,, bytes4 why) = _try(o24);
                assertTrue(why != StockOracle.Stale.selector, "oracle: one missed heartbeat");
                vm.warp(e + 3 days + 20 hours); // well into later windows with no print
                (,, why) = _try(o24);
                assertTrue(why == StockOracle.Stale.selector || why == StockOracle.Closed.selector, "oracle: stale later");
            }
        }
        assertGt(checked, 500);
    }

    // ================================================================== O10: bounded cost, phases, holes

    function _getRound() internal pure returns (bytes memory) {
        return abi.encodeWithSignature("getRoundData(uint80)");
    }

    function _dense128() internal returns (uint256 t) {
        _print(friOpen + 1 hours, P);
        _at(monClose);
        o24.checkpoint(feed.latestId()); // C stored: the walk covers HOLD only
        t = tueStart + 2 hours;
        for (uint256 i; i < 128; ++i) _print(t + i * 20, P - int256(i)); // 128 rounds inside 43 minutes
        _at(t + 128 * 20);
    }

    /// O10: the walk reads at most MAX_ROUNDS rounds beyond the latest.
    function test_O10_walkReadsExactly128RoundsAtTheLimit() public {
        _dense128();
        // the window holds 128 rounds and the one standing when it began: latest + 128 reads
        vm.expectCall(address(feed), bytes.concat(bytes4(keccak256("getRoundData(uint80)"))), 128);
        assertEq(_priced(o24), uint256(P), "the highest held in the hour is the one standing at its start");
    }

    /// O10: one round more and it reverts (fail closed), until the window holds fewer.
    function test_O10_walkIsBoundedAt128() public {
        uint256 t = _dense128();
        assertEq(_priced(o24), uint256(P));
        _print(t + 128 * 20 + 1, P - 128);
        _unpriced(o24, StockOracle.TooManyRounds.selector); // 129 rounds in the window
        _at(t + 128 * 20 + 1 + HOLD - 20 * 60);
        assertEq(_priced(o24), uint256(P) - 68, "priced again once the window holds fewer rounds");
    }

    /// O10: no account can raise the cost: only the feed's own prints lengthen the walk (checkpoints shorten it).
    function test_O10_typicalWalkReadsFewRounds() public {
        _print(friOpen + 1 hours, P);
        _at(monClose);
        vm.prank(stranger);
        o24.checkpoint(feed.latestId());
        _print(tueStart + 1 hours, 99e8);
        _print(tueStart + 2 hours, 98e8);
        _at(tueStart + 2 hours + 30 minutes);
        vm.expectCall(address(feed), bytes.concat(bytes4(keccak256("getRoundData(uint80)"))), 1);
        assertEq(_priced(o24), 99e8);
    }

    function test_O10_sessionWithAStoredCloseReadsOnlyTheLatestRound() public {
        _print(friOpen + 1 hours, P);
        _at(monClose);
        o24.checkpoint(feed.latestId());
        _print(tueStart + 2 hours, 98e8);
        _at(tueOpen + 10 minutes);
        vm.expectCall(address(feed), bytes.concat(bytes4(keccak256("getRoundData(uint80)"))), 0);
        assertEq(_priced(o24), 98e8);
    }

    function test_O10_phaseChange_offSessionWaitsHold_sessionDoesNot() public {
        _print(friOpen + 1 hours, P);
        _at(monClose);
        o24.checkpoint(feed.latestId());
        oReg.checkpoint(feed.latestId());
        feed.newPhase(); // the proxy moves to a new aggregator
        _at(tueStart + 2 hours);
        _unpriced(o24, StockOracle.BadAnswer.selector); // the new phase has no round yet
        _print(tueStart + 2 hours, 99e8);
        _unpriced(o24, StockOracle.PhaseTooYoung.selector);
        _at(tueStart + 2 hours + HOLD - 1);
        _unpriced(o24, StockOracle.PhaseTooYoung.selector);
        _at(tueStart + 2 hours + HOLD);
        assertEq(_priced(o24), 99e8, "priced once the new phase is HOLD old");
        // the session rule needs only the latest round (with the stored close)
        _at(tueOpen + 10 minutes);
        assertEq(_priced(oReg), 99e8);
        // without a stored close for the last close, the walk cannot leave the phase: NoClose until a checkpoint
        _print(tueClose - 1 hours, 99e8);
        _at(tueClose + 1 hours + 1);
        assertEq(_priced(o24), 99e8, "the close round is inside the new phase");
        _at(wedStart + 13 hours + 40 minutes);
        assertEq(_priced(oReg), 99e8);
    }

    function test_O10_phaseYoungerThanTheClose_needsTheCheckpoint() public {
        _print(friOpen + 1 hours, P);
        _at(monClose + 1);
        feed.newPhase();
        _print(monClose + 2, 99e8);
        _at(tueOpen + 6 minutes);
        _unpriced(oReg, StockOracle.PhaseTooYoung.selector); // the walk would have to leave the phase
        // the old phase stays readable through the proxy: the close is provable
        vm.prank(stranger);
        oReg.checkpoint(uint80(1 << 64 | 1));
        assertEq(_priced(oReg), 99e8);
        assertEq(oReg.closeAnswer(), uint256(P));
    }

    function test_O10_holeOrBadAnswerInsideTheWindowReverts() public {
        _print(friOpen + 1 hours, P);
        _at(monClose);
        o24.checkpoint(feed.latestId());
        _print(tueStart + 2 hours, 99e8); // round 2
        _print(tueStart + 2 hours + 10 minutes, 98e8); // round 3
        _print(tueStart + 2 hours + 20 minutes, 99e8); // round 4
        assertEq(_priced(o24), uint256(P));
        feed.setRound(1, 3, 0, 0); // a round the aggregator never had: zeros
        _unpriced(o24, StockOracle.BadRound.selector);
        feed.setRound(1, 3, 0, tueStart + 2 hours + 10 minutes); // a zero answer inside the window
        _unpriced(o24, StockOracle.BadAnswer.selector);
        feed.setRound(1, 3, -5, tueStart + 2 hours + 10 minutes);
        _unpriced(o24, StockOracle.BadAnswer.selector);
        feed.setRound(1, 3, 98e8, tueStart + 2 hours + 30 minutes); // timestamps out of order
        _unpriced(o24, StockOracle.BadRound.selector);
        feed.setRound(1, 3, 98e8, tueStart + 2 hours + 10 minutes);
        assertEq(_priced(o24), uint256(P));
        // once HOLD has passed the bad round is outside the window and is not read
        feed.setRound(1, 3, 0, tueStart + 2 hours + 10 minutes);
        _at(tueStart + 2 hours + 20 minutes + HOLD);
        assertEq(_priced(o24), 99e8);
    }

    // ================================================================== the close checkpoint

    /// Every wrong round id is refused; the right one (held at the FIRST sample instant, close - 30 min) is accepted from
    /// any caller at any time until the next close, and stores the median close.
    function testFuzz_checkpoint_onlyTheFirstSampleRound(uint256 pick, uint256 when, address caller) public {
        // rounds 1..12; round 7 is held at Monday 15:30 (the first sample instant), round 8 from 15:59:59
        for (uint256 i; i < 6; ++i) _print(friOpen + 1 hours + i * 1 hours, P + int256(i));
        _print(monOpen + 1 hours, 105e8 + 6);
        _print(monClose - 1, 106e8); // round 8: printed one second before the close: one sample of seven
        for (uint256 i; i < 4; ++i) _print(monClose + 1 + i * 30 minutes, 107e8 + int256(i));
        when = bound(when, monClose + 2 hours, tueClose - 1);
        _at(when);
        uint80 id = uint80(1 << 64 | bound(pick, 0, 14));
        vm.assume(caller != address(0));
        vm.prank(caller);
        try o24.checkpoint(id) {
            assertEq(uint64(id), 7, "only the round held at the first sample instant");
            assertEq(o24.closeAnswer(), 105e8 + 6, "the median: six samples of round 7, one of round 8");
            assertEq(o24.closeTime(), monClose);
        } catch {
            assertTrue(uint64(id) != 7, "the right round was refused");
        }
    }

    function test_checkpoint_edges() public {
        _print(friOpen + 1 hours, P);
        // before the next round exists, the latest round holds every sample
        _at(friClose);
        o24.checkpoint(uint80(1 << 64 | 1));
        assertEq(o24.closeTime(), friClose);
        // a round printed exactly at the close is the one held at the close (one sample of seven)
        _print(monClose, 102e8); // round 2
        _print(monClose + 1, 103e8); // round 3
        vm.expectRevert(StockOracle.BadRound.selector);
        o24.checkpoint(uint80(1 << 64 | 2)); // printed after the first sample instant
        vm.expectRevert(StockOracle.BadRound.selector);
        o24.checkpoint(uint80(1 << 64 | 3));
        vm.expectRevert(StockOracle.BadRound.selector);
        o24.checkpoint(uint80(1 << 64 | 4)); // does not exist
        vm.expectRevert(StockOracle.BadRound.selector);
        o24.checkpoint(uint80(2 << 64 | 1)); // no such phase
        vm.expectRevert(StockOracle.BadRound.selector);
        o24.checkpoint(0);
        o24.checkpoint(uint80(1 << 64 | 1));
        assertEq(o24.closeAnswer(), uint256(P), "six samples of $100, one of $102");
        assertEq(o24.closeTime(), monClose);
        // on the weekend and later the close stays provable
        _at(tueStart + 5 hours);
        oReg.checkpoint(uint80(1 << 64 | 1));
        assertEq(oReg.closeTime(), monClose);
        // refused while frozen
        token.setPaused(true);
        vm.expectRevert(StockOracle.Frozen.selector);
        o24.checkpoint(uint80(1 << 64 | 1));
        token.setPaused(false);
        // a garbage answer that holds a sample is never stored
        feed.setRound(1, 2, 0, monClose);
        vm.expectRevert(StockOracle.BadAnswer.selector);
        o24.checkpoint(uint80(1 << 64 | 1));
        // a hole on the way is refused
        feed.setRound(1, 2, 0, 0);
        vm.expectRevert(StockOracle.BadRound.selector);
        o24.checkpoint(uint80(1 << 64 | 1));
    }

    /// Phases: the walk forward follows the proxy into the next phase from its first round; an old phase's round counts
    /// only while the next phase has not begun.
    function test_checkpoint_walksAcrossAProxyPhaseChange() public {
        _print(friOpen + 1 hours, P); // phase 1 round 1
        _print(monClose - 20 minutes, 101e8); // phase 1 round 2: held 15:40 .. (samples 15:40, 15:45)
        feed.newPhase();
        _print(monClose - 12 minutes, 102e8); // phase 2 round 1: samples 15:50, 15:55, 16:00
        _at(monClose + 1 hours);
        vm.expectRevert(StockOracle.BadRound.selector);
        o24.checkpoint(uint80(1 << 64 | 2)); // printed after the first sample instant
        o24.checkpoint(uint80(1 << 64 | 1));
        // samples: 100, 100, 100 (15:30, 15:35), 101, 101, 102, 102 -> sorted 100,100,101,101,102,102 + one 100
        assertEq(o24.closeAnswer(), 101e8);
        // a round of an old phase printed AFTER the next phase began is not the proxy's answer
        _print(tueClose - 40 minutes, 103e8); // phase 2 round 2: held at Tuesday 15:30
        feed.pushAt(150e8, tueClose - 20 minutes); // phase 2 round 3: the old aggregator prints on after the switch
        feed.newPhase();
        feed.pushAt(104e8, tueClose - 25 minutes); // phase 3 round 1 at 15:35
        _at(tueClose + 1 hours);
        vm.expectRevert(StockOracle.BadRound.selector);
        o24.checkpoint(uint80(3 << 64 | 1)); // printed after the first sample instant
        o24.checkpoint(uint80(2 << 64 | 2));
        // 15:30 -> 103, 15:35 .. 16:00 -> 104 (phase 2 round 3 is skipped: phase 3 had begun); counted, it would be 150
        assertEq(o24.closeAnswer(), 104e8);
        // Monday's round is not held at Tuesday 15:30
        vm.expectRevert(StockOracle.BadRound.selector);
        o24.checkpoint(uint80(1 << 64 | 2));
    }

    /// The stored close is used only for the close it was stored for; otherwise the walk, or NoClose.
    function test_checkpoint_storedCloseIsUsedOnlyForItsClose() public {
        _print(friOpen + 1 hours, P);
        _at(friClose);
        oReg.checkpoint(feed.latestId());
        _print(monOpen + 1 hours, 104e8);
        _at(monOpen + 1 hours + 300); // the open rule: the first in-session round holds every sample instant
        assertEq(_priced(oReg), 104e8);
        // Tuesday: the stored close is Friday's; the walk finds Monday's (104), so a 60 answer is below the range
        _print(tueOpen + 1, 67e8);
        _unpriced(oReg, StockOracle.BelowRange.selector); // 67 < 104 x 0.65 = 67.6, though 67 > 100 x 0.65
        _print(tueOpen + 2, 68e8);
        _unpriced(oReg, StockOracle.OpenGrace.selector); // the open rule
        _at(tueOpen + 2 + 300);
        assertEq(_priced(oReg), 68e8);
    }

    // ================================================================== gas (mock feed; the real aggregator: fork test)

    function test_gas_priceOnAMockFeed() public {
        _print(friOpen + 1 hours, P);
        _at(monClose);
        o24.checkpoint(feed.latestId());
        _at(tueOpen + 10 minutes);
        uint256 g = gasleft();
        o24.price();
        emit log_named_uint("gas price(), session, stored close", g - gasleft());
        _print(tueOpen + 20 minutes, P);
        _at(tueClose + 2 hours);
        g = gasleft();
        o24.price();
        emit log_named_uint("gas price(), off-session, walk finds the close (2 reads)", g - gasleft());
        o24.checkpoint(feed.latestId());
        for (uint256 i; i < 127; ++i) _print(wedStart + 1 hours + i * 20, P);
        _at(wedStart + 1 hours + 127 * 20 + 1);
        g = gasleft();
        o24.price();
        emit log_named_uint("gas price(), off-session, 128-round walk", g - gasleft());
    }
}
