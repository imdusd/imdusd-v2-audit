// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StockOracleBase} from "../utils/StockOracleBase.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";

/// @notice The open rule (a review before wave 7): once a round has printed at or
/// after the regular open, a round printed before it never sets the price. No price (OpenGrace) until every one of M's five
/// sample instants is held by an in-session round, i.e. from the first in-session round + HOLD_DROP (300 s). Before the first
/// in-session round the earlier rule stands: OpenGrace until open + OPEN_GRACE, then the standing answer prices (quiet
/// feeds: SGOV prints in session on almost no day, SPY waits a median 53 min for its first in-session round).
///  D16-R1..R3  the review's three proofs, inverted: they priced the pre-open print before the fix
///  D16-P1      fuzz, three oracles: the price equals an independent model; once an in-session round exists, no price while a
///              pre-open round holds any sample instant (so no pre-open round sets the in-session price)
///  D16-P2      fuzz: a real open prices exactly from the first in-session round + 300 s, whatever printed before the open
///  D16-P3      no in-session round: the standing answer prices from open + 5 min (unchanged), the residual claim pinned
///  D16-E1/E2   the 24-hour window's 20:00 boundary has no counterpart: min(H, C) with H >= the latest answer, so a round
///              printed before 20:00 never prices below min(latest, C) and never above C
contract StockOracleOpenPrintTest is StockOracleBase {
    StockOracle internal cR; // regular hours, CRCL bands: SOFT 35% (line $65), DOWN 60% ($40)
    StockOracle internal c24; // 24-hour, base bands: SOFT == DOWN 35%, BOUND 10%, HOLD 60 min
    uint256 internal constant CRCL_DOWN = 6_000;
    uint256 internal constant CRCL_SOFT = 3_500;

    // every round pushed from Monday's close on (the model's view of the feed)
    uint256[] internal rT;
    uint256[] internal rA;

    function setUp() public {
        _deploy();
        StockOracle.Config memory c = _cfg(false);
        (c.down, c.soft) = (CRCL_DOWN, CRCL_SOFT);
        cR = new StockOracle(c);
        c24 = new StockOracle(_cfg(true));
        _print(monOpen + 1 minutes, P);
        _print(monClose - 40 minutes, P);
        vm.warp(monClose + 1);
        uint80 id = feed.latestId();
        cR.checkpoint(id); // C = $100
        c24.checkpoint(id);
        oReg.checkpoint(id);
        _rec(monClose - 40 minutes, uint256(P));
        _rec2(tueStart + 1 hours, P); // honest overnight prints at $100 (H = $100)
        _rec2(tueOpen - 90 minutes, P);
    }

    function _rec(uint256 t, uint256 a) internal {
        rT.push(t);
        rA.push(a);
    }

    function _rec2(uint256 t, int256 a) internal {
        _print(t, a);
        _rec(t, uint256(a));
    }

    // ================================================================== D16-R1..R3: the confirm's proofs, inverted

    /// R1 (the review's test_D1_regularHours_preOpenPrintPricesTheOpen): $66 pre-open, the real open $100 at 09:30:30. Before the fix the
    /// oracle priced $66 from 09:30:31 to 09:32:59. Now: unpriced until 09:35:30, then $100; never $66.
    function test_D16_R1_regularHours_preOpenPrintNeverPricesTheOpen() public {
        _print(tueOpen - 5 minutes, 66e8);
        vm.warp(tueOpen + 29);
        _unpriced(cR, StockOracle.OpenGrace.selector);
        _print(tueOpen + 30, P);
        for (uint256 t = tueOpen + 31; t < tueOpen + 330; t += 7) {
            vm.warp(t);
            _unpriced(cR, StockOracle.OpenGrace.selector);
        }
        vm.warp(tueOpen + 329);
        _unpriced(cR, StockOracle.OpenGrace.selector);
        vm.warp(tueOpen + 330);
        assertEq(_priced(cR), 100e8, "every sample instant held by the real open: $100");
    }

    /// R2 (proof test_D1_24hour_priceStepsDownAtTheOpenWithTheMarketFlat): $91 pre-open within BOUND, the real open $100. On
    /// before the fix the price stepped down to $91 at 09:30:31. Now it is $100 off-session, unpriced for 300 s, then $100.
    function test_D16_R2_24hour_noStepDownAtTheOpen() public {
        _print(tueOpen - 5 minutes, 91e8);
        vm.warp(tueOpen - 1);
        assertEq(_priced(c24), 100e8, "off-session: min(H, C) = $100");
        _print(tueOpen + 30, P);
        vm.warp(tueOpen + 31);
        _unpriced(c24, StockOracle.OpenGrace.selector);
        vm.warp(tueOpen + 330);
        assertEq(_priced(c24), 100e8, "in session: the real open, never the pre-open $91");
    }

    /// R3 (proof test_D1_24hour_pushPastBoundRefusedOffSessionPricesAtTheOpen): $66 pre-open past BOUND, refused off-session;
    /// before the fix it priced in session for 150 s. Now never.
    function test_D16_R3_24hour_pushPastBoundNeverPricesAtTheOpen() public {
        _print(tueOpen - 5 minutes, 66e8);
        vm.warp(tueOpen - 1);
        _unpriced(c24, StockOracle.OutOfBound.selector);
        _print(tueOpen + 30, P);
        vm.warp(tueOpen + 31);
        _unpriced(c24, StockOracle.OpenGrace.selector);
        vm.warp(tueOpen + 179);
        _unpriced(c24, StockOracle.OpenGrace.selector);
        vm.warp(tueOpen + 330);
        assertEq(_priced(c24), 100e8);
    }

    // ================================================================== D16-P1: the model, three oracles

    /// @dev The model's revert or price for the regular session at `ts` (all rounds in rT/rA printed at or before ts).
    function _model(uint256 ts, uint256 down, uint256 soft) internal view returns (bytes4 why, uint256 p) {
        uint256 n = rT.length;
        uint256 a = rA[n - 1];
        uint256 at = rT[n - 1];
        uint256 c = uint256(P);
        if (at < tueOpen && ts < tueOpen + 5 minutes) return (StockOracle.OpenGrace.selector, 0);
        if (a * 10_000 < c * (10_000 - down)) return (StockOracle.BelowRange.selector, 0);
        uint256[5] memory s;
        uint256 oldestAt;
        for (uint256 k; k < 5; ++k) {
            uint256 i = n;
            while (rT[i - 1] > ts - k * 75) --i;
            s[k] = rA[i - 1];
            oldestAt = rT[i - 1];
        }
        if (at >= tueOpen && oldestAt < tueOpen) return (StockOracle.OpenGrace.selector, 0);
        for (uint256 i = 1; i < 5; ++i) {
            for (uint256 k = i; k > 0 && s[k - 1] > s[k]; --k) (s[k - 1], s[k]) = (s[k], s[k - 1]);
        }
        uint256 m = s[2];
        if (m * 10_000 < c * (10_000 - down)) return (StockOracle.BelowRange.selector, 0);
        uint256 line = c * (10_000 - soft);
        if (a * 10_000 < line) {
            if (m * 10_000 >= line) return (StockOracle.DropNotHeld.selector, 0);
            return (bytes4(0), m > a ? m : a);
        }
        if (m * 10_000 < line) return (StockOracle.RiseNotHeld.selector, 0);
        uint256 cap = c * (10_000 + UP) / 10_000;
        p = a < m ? a : m;
        return (bytes4(0), p < cap ? p : cap);
    }

    /// P1: pre-open rounds of any value (a pusher's or a thin pre-market's), in-session rounds of any value from the open on,
    /// any instant of the first 30 min: the oracle agrees with the model, and once an in-session round has printed no price
    /// is given while a pre-open round holds any sample instant, so no round printed before the open ever sets the price.
    /// Every earlier rule (DOWN, the soft line both ways, the rise rule, the cap) is the model's too.
    function testFuzz_D16_P1_noPreOpenRoundSetsTheInSessionPrice(uint256 seed, uint8 which, uint256 nPre, uint256 nIn, uint256 ts)
        public
    {
        uint256 w = which % 3;
        StockOracle o = w == 0 ? cR : (w == 1 ? c24 : oReg);
        (uint256 down, uint256 soft) = w == 0 ? (CRCL_DOWN, CRCL_SOFT) : (DOWN, DOWN);
        nPre = bound(nPre, 0, 4);
        nIn = bound(nIn, 0, 8);
        ts = bound(ts, tueOpen, tueOpen + 30 minutes);
        uint256 t = tueOpen - 80 minutes;
        for (uint256 i; i < nPre; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, "pre", i)));
            t += 1 + r % 15 minutes;
            if (t >= tueOpen) break;
            _rec2(t, int256(30e8 + (r >> 64) % 110e8));
        }
        t = tueOpen + uint256(keccak256(abi.encode(seed, "first"))) % 10 minutes;
        uint256 first;
        for (uint256 i; i < nIn && t <= ts; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, "in", i)));
            _rec2(t, int256(30e8 + (r >> 64) % 110e8));
            if (first == 0) first = t;
            t += 1 + r % 4 minutes;
        }
        vm.warp(ts);
        (bool ok, uint256 v, bytes4 why) = _try(o);
        (bytes4 mWhy, uint256 mv) = _model(ts, down, soft);
        assertEq(why, mWhy, "the revert the model names");
        assertEq(v, mv, "the price the model names");
        if (ok && first != 0) {
            assertGe(ts - 300, first, "priced with an in-session round only once in-session rounds hold every sample instant");
        }
    }

    // ================================================================== D16-P2: a real open prices from its print + 300 s

    /// P2: whatever printed before the open (inside or past every band), the first in-session round at t1 (any time in the
    /// first 2 h) at a level L the bands accept, flat after: OpenGrace through t1 + 299, L from t1 + 300 exactly. Both kinds.
    function testFuzz_D16_P2_realOpenPricesFromItsPrintPlus300(uint256 pre, uint256 t1, uint256 level, bool hours24) public {
        StockOracle o = hours24 ? c24 : cR;
        pre = bound(pre, 1e8, 300e8);
        t1 = bound(t1, tueOpen, tueOpen + 2 hours);
        level = bound(level, 66e8, 120e8); // above both soft lines, at most the cap
        _print(tueOpen - 3 minutes, int256(pre));
        _print(t1, int256(level));
        vm.warp(t1 + 299);
        _unpriced(o, StockOracle.OpenGrace.selector);
        vm.warp(t1 + 300);
        assertEq(_priced(o), level, "the real open, from its print + 300 s");
    }

    /// P2 on the trading day after Thanksgiving (an early close at 13:00; the open is 09:30 as every day: the calendar has
    /// no early opens).
    function test_D16_P2_earlyCloseDay() public {
        uint256 mid = cal.daysFromCivil(2026, 11, 27) * 1 days + 5 hours; // midnight New York (EST)
        uint256 open = mid + 9 hours + 30 minutes;
        _print(mid - 2 days + 15 hours + 20 minutes, P); // held at Wednesday's 7 close samples
        vm.warp(mid - 2 days + 16 hours + 1);
        oReg.checkpoint(feed.latestId());
        _print(open - 2 minutes, 70e8);
        _print(open + 10, P);
        vm.warp(open + 309);
        _unpriced(oReg, StockOracle.OpenGrace.selector);
        vm.warp(open + 310);
        assertEq(_priced(oReg), uint256(P));
    }

    /// P2 edges: a round printed exactly at 09:30:00 is in session (it holds the open's samples), and the latest round
    /// printed exactly at the open already triggers the rule (the pre-open $66 never prices).
    function test_D16_P2_printExactlyAtTheOpen() public {
        _print(tueOpen - 5 minutes, 66e8);
        _print(tueOpen, P);
        for (uint256 t = tueOpen; t < tueOpen + 300; t += 13) {
            vm.warp(t);
            _unpriced(cR, StockOracle.OpenGrace.selector);
            _unpriced(c24, StockOracle.OpenGrace.selector);
        }
        vm.warp(tueOpen + 300);
        assertEq(_priced(cR), uint256(P), "held by the 09:30:00 round at every instant");
        assertEq(_priced(c24), uint256(P));
    }

    // ================================================================== D16-P3: no in-session round (unchanged) + residual

    /// P3: a feed with no in-session round (SGOV, often SPY): the standing answer is unpriced until open + 5 min and prices
    /// from then (the rule before the open rule, kept). RESIDUAL (claim): a feed that does not print on a large open move
    /// prices its pre-open answer from open + 5 min until its first in-session round; only the feed (Chainlink) controls
    /// that, as for a dead feed. The first in-session round then unprices the market for 300 s.
    function test_D16_P3_noInSessionRound_standingAnswerFromOpenPlus5Min_residual() public {
        _print(tueOpen - 5 minutes, 66e8);
        vm.warp(tueOpen + 5 minutes - 1);
        _unpriced(cR, StockOracle.OpenGrace.selector);
        vm.warp(tueOpen + 5 minutes);
        assertEq(_priced(cR), 66e8, "residual: a feed silent at the open prices its standing answer");
        vm.warp(tueOpen + 3 hours);
        assertEq(_priced(cR), 66e8);
        _print(tueOpen + 3 hours + 1, P);
        _unpriced(cR, StockOracle.OpenGrace.selector);
        vm.warp(tueOpen + 3 hours + 301);
        assertEq(_priced(cR), uint256(P));
    }

    // ================================================================== D16-E1/E2: the 20:00 boundary (no counterpart)

    /// E1: a LOW round printed before 20:00 (16:00-20:00 is closed) never prices at 20:15: H is the highest held over HOLD
    /// and is at least the latest answer, so the evening price is never below min(latest, C).
    function test_D16_E1_preBoundaryLowNeverLowersTheEveningPrice() public {
        _print(monClose + 3 hours, 91e8); // 19:00, inside BOUND
        _print(tueStart + 5 minutes, P);
        vm.warp(tueStart + 15 minutes);
        assertEq(_priced(c24), 100e8, "min(H, C): H includes the in-window $100");
    }

    /// E2 fuzz: any rounds before 20:00 and any in-window rounds after it: the 24-hour price from 20:15 is either unpriced or
    /// in [min(latest, C), C]. A HIGH pre-boundary round can hold the price above the latest answer for up to HOLD, by at most
    /// BOUND: the documented off-session lag (W1 / R4), the same as a high round printed after 20:00.
    function testFuzz_D16_E2_eveningPriceBetweenLatestAndClose(uint256 seed, uint256 nPre, uint256 nIn, uint256 ts) public {
        nPre = bound(nPre, 0, 4);
        nIn = bound(nIn, 1, 6);
        ts = bound(ts, tueStart + 15 minutes, tueStart + 3 hours);
        uint256 t = monClose + 5 minutes;
        for (uint256 i; i < nPre; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, "pre", i)));
            t += 1 + r % 50 minutes;
            if (t >= tueStart) break;
            _print(t, int256(50e8 + (r >> 64) % 100e8));
        }
        t = tueStart;
        for (uint256 i; i < nIn; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, "in", i)));
            t += 1 + r % 30 minutes;
            if (t > ts) break;
            _print(t, int256(85e8 + (r >> 64) % 30e8));
        }
        vm.warp(ts);
        (, int256 ai,,,) = feed.latestRoundData();
        uint256 a = uint256(ai);
        (bool ok, uint256 v,) = _try(c24);
        if (!ok) return;
        uint256 c = uint256(P);
        assertLe(v, c, "never above C");
        assertGe(v, a < c ? a : c, "never below min(latest, C)");
        assertLe(v * (10_000 - BOUND), a * 10_000 + 1, "above the latest answer by at most 1 / (1 - BOUND)");
    }
}
