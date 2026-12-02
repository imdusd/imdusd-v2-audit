// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StockOracleBase} from "../utils/StockOracleBase.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";

/// The Monday gap (a fall past DOWN), re-derived on a review's 12 dates (expected instants from Python
/// zoneinfo + the NYSE list, not from MarketCalendar2) under the MEDIAN CLOSE, plus the after-close
/// gap and a gap printed inside the close's sample window. Base config: BOUND 10%, UP 20%, DOWN 35%, HOLD 1 h.
/// The D1 proofs of that review are regressions in StockOracleMedianClose.t.sol.
contract StockOracleMondayGapTest is StockOracleBase {
    function setUp() public {
        _deploy();
    }

    // ------------------------------------------------------------ the Monday gap, re-derived on 12 dates (no two overlap)
    /// Expected instants come from Python zoneinfo + the NYSE list (not from MarketCalendar2): for trading day D, the window
    /// start (20:00 NY the evening before), the previous trading close, D's close (13:00 on an early close) and the first
    /// open after it. The feed prints only inside open windows, every 30 min at :10/:40; the gap (-40%) from the window start.
    /// 24-hour: unpriced from the window start until closeD - 1, priced at closeD. Regular-hours: priced at nextOpen + 5 min
    /// (OPEN_GRACE: the latest print is pre-open), not before.
    function test_mondayGap_twelveDates() public {
        _case(1792368000, 1792180800, 1792440000, 1792503000); // 2026-10-19 Mon
        _case(1793581200, 1793390400, 1793653200, 1793716200); // 2026-11-02 Mon after DST ends
        _case(1795741200, 1795640400, 1795802400, 1796049000); // 2026-11-27 Fri early close (after Thanksgiving)
        _case(1798074000, 1798059600, 1798135200, 1798468200); // 2026-12-24 Thu early close, Christmas Fri
        _case(1800320400, 1800046800, 1800392400, 1800455400); // 2027-01-19 Tue after MLK
        _case(1805068800, 1804885200, 1805140800, 1805203800); // 2027-03-15 Mon after DST starts
        _case(1806278400, 1806004800, 1806350400, 1806413400); // 2027-03-29 Mon after Good Friday
        _case(1825635600, 1825444800, 1825707600, 1825770600); // 2027-11-08 Mon after DST ends
        _case(1827018000, 1827003600, 1827090000, 1827239400); // 2027-11-24 Wed before Thanksgiving
        _case(1846195200, 1846008000, 1846256400, 1846416600); // 2028-07-03 Mon early, July 4 Tue
        _case(1861059600, 1861045200, 1861131600, 1861453800); // 2028-12-22 Fri, Christmas Mon
        _case(1861923600, 1861736400, 1861995600, 1862058600); // 2029-01-01 Mon: a real holiday, past the table (fails open)
    }

    uint256 internal nextPrint;
    int256 internal level;

    function _feedTo(uint256 t) internal {
        for (; nextPrint <= t; nextPrint += 30 minutes) {
            (uint8 kind,,,) = cal.session(nextPrint);
            if (kind != 0) feed.pushAt(level, nextPrint);
        }
        vm.warp(t);
    }

    function _case(uint256 ws, uint256 prevClose, uint256 closeD, uint256 nextOpen) internal {
        // the previous close holds $100 over its whole sample window (printed 31 min and 1 min before it)
        level = P;
        nextPrint = prevClose - 31 minutes;
        _feedTo(prevClose);
        // the gap from the window start, prints at :10 / :40
        level = 60e8;
        nextPrint = ws + 10 minutes;
        _feedTo(ws + 14 minutes);
        _unpriced(o24, StockOracle.EveningGrace.selector);
        for (uint256 t = ws + 15 minutes; t < closeD; t += 23 minutes) {
            _feedTo(t);
            (bool ok,,) = _try(o24);
            assertFalse(ok, "24h priced before closeD");
            (ok,,) = _try(oReg);
            assertFalse(ok, "reg priced before closeD");
        }
        _feedTo(closeD - 1);
        (bool ok1,,) = _try(o24);
        assertFalse(ok1, "24h at closeD - 1");
        _feedTo(closeD);
        assertEq(_priced(o24), 60e8, "24h priced at closeD");
        o24.checkpoint(_heldId(closeD - 30 minutes));
        oReg.checkpoint(_heldId(closeD - 30 minutes));
        assertEq(o24.closeAnswer(), 60e8, "the gap held the whole window: it is C");
        for (uint256 t = closeD + 1; t < nextOpen + 5 minutes; t += 37 minutes) {
            _feedTo(t);
            (bool ok,,) = _try(oReg);
            assertFalse(ok, "reg priced before nextOpen + 5 min");
        }
        _feedTo(nextOpen + 5 minutes - 1);
        _unpriced(oReg, StockOracle.OpenGrace.selector);
        _feedTo(nextOpen + 5 minutes);
        assertEq(_priced(oReg), 60e8, "reg priced at nextOpen + 5 min");
        emit log_named_uint("24h unpriced hours from the window start", (closeD - ws) / 1 hours);
    }

    /// Earnings after the close (the common gap): -40% printed Mon 16:05. 24-hour: unpriced until Tue 16:00 (24 h).
    /// Regular-hours: Closed, then BelowRange all Tuesday, priced Wed 09:35 (41.5 h after the print).
    function test_gapAfterTheClose() public {
        _print(friOpen, P);
        _print(friClose - 1 minutes, P);
        _print(monOpen + 1 minutes, P);
        _print(monClose - 1 minutes, P);
        vm.warp(monClose + 1);
        o24.checkpoint(_heldId(monClose - 30 minutes));
        oReg.checkpoint(_heldId(monClose - 30 minutes));
        uint256 t = monClose + 5 minutes;
        for (; t < wedStart + 13 hours + 30 minutes + 5 minutes; t += 30 minutes) {
            _print(t, 60e8);
            (bool ok24,,) = _try(o24);
            (bool okR,,) = _try(oReg);
            if (t < tueClose) assertFalse(ok24, "24h priced before Tue 16:00");
            assertFalse(okR, "reg priced before Wed 09:35");
            if (t > tueClose && t < tueClose + 4 hours) assertTrue(ok24, "24h priced after Tue 16:00");
        }
        vm.warp(wedStart + 13 hours + 30 minutes + 5 minutes);
        assertEq(_priced(oReg), 60e8, "reg priced Wed 09:35");
    }

    /// NEW with the median close: a gap printed inside the close's sample window, after close - 15 min (news at 15:50), holds
    /// at most 3 of the 7 instants: it is not C. 24-hour: unpriced from the print (in session BelowRange, after it OutOfBound
    /// and on Tuesday BelowRange) until Tuesday's close, whose window it holds (24 h 10 min). Regular-hours: Wednesday's open (09:35 without a print at 09:30).
    /// A gap printed at or before 15:45 is C at 16:00 exactly as one printed earlier.
    function test_gapInsideTheLast15Minutes() public {
        _print(friOpen, P);
        _print(friClose - 1 minutes, P);
        _print(monOpen + 1 minutes, P);
        uint256 t = monClose - 10 minutes;
        uint256 first24;
        uint256 firstReg;
        for (; t < wedStart + 13 hours + 30 minutes + 15 minutes; t += 10 minutes) {
            (uint8 kind,,,) = cal.session(t);
            if (kind != 0) _print(t, 60e8);
            else vm.warp(t);
            (bool ok24,,) = _try(o24);
            (bool okR,,) = _try(oReg);
            if (ok24 && first24 == 0) first24 = t;
            if (okR && firstReg == 0) firstReg = t;
        }
        emit log_named_uint("gap at 15:50: 24h first priced, minutes after the print", (first24 - (monClose - 10 minutes)) / 60);
        emit log_named_uint("gap at 15:50: reg first priced, minutes after the print", (firstReg - (monClose - 10 minutes)) / 60);
        assertEq(first24, tueClose, "24h: Tuesday 16:00");
        // the open rule: a print at 09:30 holds every sample instant from 09:35; this loop samples every 10 min
        assertEq(firstReg, wedStart + 13 hours + 40 minutes, "reg: Wednesday 09:40 (prints at 09:30 and 09:40)");
    }

    function _heldId(uint256 t) internal view returns (uint80 id) {
        id = feed.latestId();
        while (true) {
            (,,, uint256 at,) = feed.getRoundData(id);
            if (at <= t) return id;
            --id;
        }
    }
}
