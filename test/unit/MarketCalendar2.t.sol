// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {MarketCalendar2} from "../../src/stocks/MarketCalendar2.sol";
import {Governed} from "../../src/Governed.sol";
import {MarketCalendar} from "../utils/MarketCalendarV1.sol";
import {RobinhoodConfig} from "../../script/DeployConfig.sol";
import {Gov} from "../utils/Gov.sol";

/// @notice MarketCalendar2. PROPERTIES (each test names the one it proves):
///  K1 the regular session is exactly `MarketCalendar`'s (the audited one), for the same seed lists;
///  K2 a trading day's 24-hour window is 20:00 New York the evening before to 20:00 (17:00 on an early close); weekends and
///     holidays have none;
///  K3 `lastClose` is the most recent regular close at or before the instant (no session lies between it and the instant);
///  K4 `openTime` is the measure of the windows: additive, 1 per second inside a window and 0 outside;
///  K5 `closeDay` only removes priced time and never undoes a close that has happened;
///  K6 the timelock never reclassifies an instant of a day that is not after today, and nobody but the governor proposes;
///  K7 the offset table moves future windows only, by 4 h or 5 h, and the computed rule returns when an entry says so.
contract MarketCalendar2Test is Test {
    address internal governor = makeAddr("safe");
    MarketCalendar2 internal cal;
    MarketCalendar internal old;

    uint8 internal constant CLOSED = 0;
    uint8 internal constant REGULAR = 1;
    uint8 internal constant EXTENDED = 2;

    uint256 internal constant T0 = 1790000000; // 2026-09-21
    uint256 internal constant T1 = 1861920000; // 2029-01-01

    function setUp() public {
        (uint32[] memory closed, uint32[] memory early) = RobinhoodConfig.nyse2026to2028();
        cal = new MarketCalendar2(Gov.tl(governor), closed, early);
        old = new MarketCalendar(Gov.tl(governor), closed, early);
        vm.warp(_ny(2026, 10, 19, 10, 0, 4));
    }

    /// @dev New York wall time -> unix, with the UTC offset stated by the test (4 = EDT, 5 = EST).
    function _ny(uint256 y, uint256 m, uint256 d, uint256 h, uint256 min, uint256 off) internal view returns (uint256) {
        return cal.daysFromCivil(y, m, d) * 1 days + (h + off) * 1 hours + min * 1 minutes;
    }

    function _kind(uint256 ts) internal view returns (uint8 k) {
        (k,,,) = cal.session(ts);
    }

    function _lastClose(uint256 ts) internal view returns (uint256 c) {
        (, c,,) = cal.session(ts);
    }

    // ------------------------------------------------------------------ K2: known instants

    function test_K2_weekInEdt() public view {
        // Mon 2026-10-19 (EDT). Window: Sun 20:00 -> Mon 20:00, when Tuesday's begins.
        assertEq(_kind(_ny(2026, 10, 18, 19, 59, 4)), CLOSED, "Sunday 19:59");
        (uint8 k, uint64 lc, uint64 open, uint64 start) = cal.session(_ny(2026, 10, 18, 20, 0, 4));
        assertEq(k, EXTENDED, "Sunday 20:00");
        assertEq(lc, _ny(2026, 10, 16, 16, 0, 4), "last close = Friday 16:00");
        assertEq(open, _ny(2026, 10, 19, 9, 30, 4));
        assertEq(start, _ny(2026, 10, 18, 20, 0, 4));
        assertEq(_kind(_ny(2026, 10, 19, 9, 29, 4)), EXTENDED);
        assertEq(_kind(_ny(2026, 10, 19, 9, 30, 4)), REGULAR);
        assertEq(_lastClose(_ny(2026, 10, 19, 12, 0, 4)), _ny(2026, 10, 16, 16, 0, 4), "in session: Friday's close");
        assertEq(_kind(_ny(2026, 10, 19, 15, 59, 4) + 59), REGULAR);
        (k, lc, open, start) = cal.session(_ny(2026, 10, 19, 16, 0, 4));
        assertEq(k, EXTENDED, "16:00 is off-session");
        assertEq(lc, _ny(2026, 10, 19, 16, 0, 4), "and is the last close");
        assertEq(start, _ny(2026, 10, 18, 20, 0, 4), "still Monday's window");
        (k, lc, open, start) = cal.session(_ny(2026, 10, 19, 20, 0, 4));
        assertEq(k, EXTENDED);
        assertEq(start, _ny(2026, 10, 19, 20, 0, 4), "20:00 opens Tuesday's window");
        assertEq(open, _ny(2026, 10, 20, 9, 30, 4));
        assertEq(lc, _ny(2026, 10, 19, 16, 0, 4));
        // Friday 20:00 -> Sunday 20:00 closed
        assertEq(_kind(_ny(2026, 10, 23, 19, 59, 4)), EXTENDED);
        assertEq(_kind(_ny(2026, 10, 23, 20, 0, 4)), CLOSED);
        assertEq(_kind(_ny(2026, 10, 24, 12, 0, 4)), CLOSED);
        assertEq(_lastClose(_ny(2026, 10, 24, 12, 0, 4)), _ny(2026, 10, 23, 16, 0, 4), "closed time still knows the close");
        assertEq(_kind(_ny(2026, 10, 25, 19, 59, 4)), CLOSED);
        assertEq(_kind(_ny(2026, 10, 25, 20, 0, 4)), EXTENDED);
    }

    function test_K2_daylightSavingSundays() public view {
        // autumn: Fri 2026-10-30 is EDT, Mon 2026-11-02 is EST
        assertEq(_kind(_ny(2026, 10, 30, 19, 59, 4)), EXTENDED);
        assertEq(_kind(_ny(2026, 10, 30, 20, 0, 4)), CLOSED);
        assertEq(_kind(_ny(2026, 11, 1, 19, 59, 5)), CLOSED, "Sunday 19:59 EST");
        assertEq(_kind(_ny(2026, 11, 1, 20, 0, 5)), EXTENDED, "Sunday 20:00 EST");
        assertEq(_kind(_ny(2026, 11, 1, 20, 0, 4)), CLOSED, "an hour earlier (20:00 as EDT) is still closed");
        assertEq(_kind(_ny(2026, 11, 2, 9, 30, 5)), REGULAR);
        assertEq(_kind(_ny(2026, 11, 2, 9, 30, 4)), EXTENDED);
        assertEq(_lastClose(_ny(2026, 11, 2, 9, 30, 5)), _ny(2026, 10, 30, 16, 0, 4));
        // spring: Fri 2027-03-12 is EST, Mon 2027-03-15 is EDT
        assertEq(_kind(_ny(2027, 3, 12, 19, 59, 5)), EXTENDED);
        assertEq(_kind(_ny(2027, 3, 12, 20, 0, 5)), CLOSED);
        assertEq(_kind(_ny(2027, 3, 14, 19, 59, 4)), CLOSED);
        assertEq(_kind(_ny(2027, 3, 14, 20, 0, 4)), EXTENDED, "Sunday 20:00 EDT");
        assertEq(_kind(_ny(2027, 3, 15, 9, 30, 4)), REGULAR);
        assertEq(_kind(_ny(2027, 3, 15, 16, 0, 4)), EXTENDED);
    }

    function test_K2_holidayAndEarlyClose() public view {
        // Thanksgiving Thu 2026-11-26 (closed), Fri 11-27 early close 13:00 (EST)
        assertEq(_kind(_ny(2026, 11, 25, 19, 59, 5)), EXTENDED, "Wednesday's window runs to 20:00");
        for (uint256 h; h < 24; ++h) {
            assertEq(_kind(_ny(2026, 11, 25, 20, 0, 5) + h * 1 hours), CLOSED, "no window on the holiday");
        }
        assertEq(_lastClose(_ny(2026, 11, 26, 12, 0, 5)), _ny(2026, 11, 25, 16, 0, 5));
        (uint8 k, uint64 lc, uint64 open, uint64 start) = cal.session(_ny(2026, 11, 26, 20, 0, 5));
        assertEq(k, EXTENDED, "Thursday 20:00 opens Friday's window");
        assertEq(lc, _ny(2026, 11, 25, 16, 0, 5), "last close = Wednesday");
        assertEq(open, _ny(2026, 11, 27, 9, 30, 5));
        assertEq(start, _ny(2026, 11, 26, 20, 0, 5));
        assertEq(_kind(_ny(2026, 11, 27, 12, 59, 5)), REGULAR);
        (k, lc,,) = cal.session(_ny(2026, 11, 27, 13, 0, 5));
        assertEq(k, EXTENDED, "13:00 early close");
        assertEq(lc, _ny(2026, 11, 27, 13, 0, 5));
        assertEq(_kind(_ny(2026, 11, 27, 16, 59, 5)), EXTENDED);
        assertEq(_kind(_ny(2026, 11, 27, 17, 0, 5)), CLOSED, "an early-close day's window ends 17:00");
        assertEq(_lastClose(_ny(2026, 11, 28, 12, 0, 5)), _ny(2026, 11, 27, 13, 0, 5));
        (uint64 s, uint64 o, uint64 c, uint64 e) = cal.windowOf(cal.daysFromCivil(2026, 11, 27));
        assertEq(s, _ny(2026, 11, 26, 20, 0, 5));
        assertEq(o, _ny(2026, 11, 27, 9, 30, 5));
        assertEq(c, _ny(2026, 11, 27, 13, 0, 5));
        assertEq(e, _ny(2026, 11, 27, 17, 0, 5));
    }

    function test_K2_nextOpen() public {
        assertEq(cal.nextOpen(_ny(2026, 10, 19, 9, 29, 4)), _ny(2026, 10, 19, 9, 30, 4));
        assertEq(cal.nextOpen(_ny(2026, 10, 19, 9, 30, 4)), _ny(2026, 10, 20, 9, 30, 4), "strictly after");
        assertEq(cal.nextOpen(_ny(2026, 10, 30, 16, 0, 4)), _ny(2026, 11, 2, 9, 30, 5), "over the clock change");
        assertEq(cal.nextOpen(_ny(2026, 11, 25, 16, 0, 5)), _ny(2026, 11, 27, 9, 30, 5), "over the holiday");
        // eleven closed days in a row: no session to wait for
        uint32 d0 = uint32(cal.daysFromCivil(2027, 6, 7));
        uint32[] memory list = new uint32[](9);
        uint256 n;
        for (uint32 d = d0; n < 9; ++d) {
            if ((d + 4) % 7 != 0 && (d + 4) % 7 != 6) list[n++] = d;
        }
        vm.prank(governor);
        Gov.tlOf(address(cal)).queue(address(cal), abi.encode(uint8(1), uint8(1), list));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(cal));
        vm.expectRevert(MarketCalendar2.NoSession.selector);
        cal.nextOpen(uint256(d0) * 1 days);
    }

    // ------------------------------------------------------------------ K1, K3, K4: fuzz over 2026-2028

    function testFuzz_K1_regularSessionIsTheAuditedOne(uint256 ts) public view {
        ts = bound(ts, T0, T1);
        assertEq(_kind(ts) == REGULAR, old.isOpen(ts));
    }

    function testFuzz_K1_edgesOfTheRegularSession(uint256 day, uint256 edge, uint256 jitter) public view {
        day = bound(day, T0 / 1 days, T1 / 1 days);
        uint256[4] memory at = [uint256(13 hours + 30 minutes), 14 hours + 30 minutes, 20 hours, 21 hours];
        uint256 ts = day * 1 days + at[edge % 4] + bound(jitter, 0, 2) - 1;
        assertEq(_kind(ts) == REGULAR, old.isOpen(ts));
    }

    function testFuzz_K2_windowShape(uint256 ts) public view {
        ts = bound(ts, T0, T1);
        (uint8 k, uint64 lc, uint64 open, uint64 start) = cal.session(ts);
        if (k == CLOSED) {
            assertEq(open, 0);
            assertEq(start, 0);
            return;
        }
        assertLe(start, ts);
        assertEq(uint256(open) - start, 13 hours + 30 minutes, "the window starts 20:00 the evening before the 09:30 open");
        assertLt(ts - start, 24 hours, "a window is at most 24 hours");
        assertTrue(old.isOpen(open), "its open is a regular open");
        assertEq((open / 1 days + 4) % 7 != 0 && (open / 1 days + 4) % 7 != 6, true, "of a weekday");
        assertLe(lc, ts);
        if (k == EXTENDED) assertTrue(ts < open || lc > open, "off-session is before the open or after the close");
    }

    function testFuzz_K3_lastCloseIsTheMostRecent(uint256 ts) public view {
        ts = bound(ts, T0, T1);
        (uint8 k, uint64 lc, uint64 open,) = cal.session(ts);
        assertLe(lc, ts);
        assertEq(cal.lastClose(ts), lc, "one answer on both paths");
        assertTrue(old.isOpen(lc - 1) && !old.isOpen(lc), "it is a regular close");
        uint256 next = cal.nextOpen(lc);
        if (k == REGULAR) assertEq(next, open, "the only open since it is this session's");
        else assertGt(next, ts, "no session opened since");
    }

    function testFuzz_K4_openTimeMeasuresTheWindows(uint256 a, uint256 b, uint256 c) public view {
        a = bound(a, T0, T1);
        b = bound(b, a, a + 7 days);
        c = bound(c, b, b + 7 days);
        uint256 ab = cal.openTime(a, b);
        assertLe(ab, b - a);
        assertEq(ab + cal.openTime(b, c), cal.openTime(a, c), "additive");
        assertEq(cal.openTime(a, a + 1), _kind(a) == CLOSED ? 0 : 1, "one per second inside a window, none outside");
    }

    function test_K4_openTimeOverAWeekendAndAHoliday() public {
        // Fri 2026-10-23 16:00 -> Mon 10-26 09:30: 4 h Friday evening + 13.5 h from Sunday 20:00
        assertEq(cal.openTime(_ny(2026, 10, 23, 16, 0, 4), _ny(2026, 10, 26, 9, 30, 4)), 17 hours + 30 minutes);
        // Wed 2026-11-25 16:00 -> Mon 11-30 09:30: 4 h + Friday's short window (Thu 20:00 -> Fri 17:00) + 13.5 h
        assertEq(cal.openTime(_ny(2026, 11, 25, 16, 0, 5), _ny(2026, 11, 30, 9, 30, 5)), 4 hours + 21 hours + 13 hours + 30 minutes);
        assertEq(cal.openTime(T0, T0 + 14 days + 1), type(uint256).max, "too long a span is unbounded");
        vm.expectRevert(MarketCalendar2.BadSpan.selector);
        cal.openTime(T0 + 1, T0);
    }

    // ------------------------------------------------------------------ K5: closeDay

    function testFuzz_K5_closeDayOnlyRemovesPricedTime(uint256 now_, uint256 ahead, uint256 probe) public {
        now_ = bound(now_, T0, T1 - 30 days);
        vm.warp(now_);
        uint32 day = uint32(now_ / 1 days + bound(ahead, 0, 5)) - 1;
        probe = bound(probe, now_ - 5 days, now_ + 10 days);
        (uint8 k0, uint64 lc0,,) = cal.session(probe);
        uint64 nowClose = cal.lastClose(now_);
        (, uint64 open, uint64 close,) = cal.windowOf(day);
        vm.prank(governor);
        try cal.closeDay(day) {
            assertGt(open, now_, "the day's regular session had not started (the closeDay rule)");
            assertLe(day, now_ / 1 days + 3);
            assertEq(cal.dayStatus(day), 1);
            (uint8 k1, uint64 lc1,,) = cal.session(probe);
            if (k1 != CLOSED) assertEq(k1, k0, "priced time only shrinks");
            assertLe(lc1, lc0, "a close can only read as an older real close");
            if (lc1 != lc0) assertEq(lc0, close, "and only the closed day's own close goes");
            assertEq(cal.lastClose(now_), nowClose, "no close that has happened is undone");
            assertEq(_kind(uint256(close) - 1), CLOSED);
        } catch {
            uint256 wd = (uint256(day) + 4) % 7;
            assertTrue(open <= now_ || day > now_ / 1 days + 3 || wd == 0 || wd == 6, "refused a valid fast close");
        }
    }

    /// An internal review (the closeDay rule): refused once the day's regular session has STARTED (before the fix it was
    /// allowed until the close, so a mid-session closeDay unpriced every stock market at once under design S).
    function test_K5_closeDayRefusedOnceTheSessionStarted_andForStrangers() public {
        uint32 day = uint32(cal.daysFromCivil(2026, 10, 19));
        vm.warp(_ny(2026, 10, 19, 9, 0, 4)); // before the open: only the governor's call is refused for who sends it
        vm.expectRevert(Governed.NotGovernor.selector);
        cal.closeDay(day); // not the governor
        uint256[3] memory late = [_ny(2026, 10, 19, 16, 0, 4), _ny(2026, 10, 19, 12, 0, 4), _ny(2026, 10, 19, 9, 30, 4)];
        for (uint256 i; i < 3; ++i) {
            vm.warp(late[i]); // after the close, mid-session, at the open itself
            vm.prank(governor);
            vm.expectRevert(abi.encodeWithSelector(MarketCalendar2.BadDay.selector, day));
            cal.closeDay(day);
            assertEq(cal.dayStatus(day), 0, "still open");
        }
        // one second before the open it is allowed, and the session is gone
        vm.warp(_ny(2026, 10, 19, 9, 29, 4) + 59);
        vm.prank(governor);
        cal.closeDay(day);
        vm.warp(_ny(2026, 10, 19, 15, 59, 4) + 59);
        assertEq(_kind(vm.getBlockTimestamp()), CLOSED);
        assertEq(_lastClose(_ny(2026, 10, 20, 10, 0, 4)), _ny(2026, 10, 16, 16, 0, 4), "Tuesday is bounded against Friday's close");
    }

    // ------------------------------------------------------------------ K6: the timelock

    function testFuzz_K6_timelockNeverTouchesTodayOrBefore(uint256 now_, uint32 day, uint8 status, uint256 probe) public {
        now_ = bound(now_, T0, T1 - 30 days);
        vm.warp(now_);
        uint256 today = now_ / 1 days;
        day = uint32(bound(day, today - 3, today + 30));
        status = uint8(bound(status, 0, 2));
        uint32[] memory list = new uint32[](1);
        list[0] = day;
        vm.prank(governor);
        try Gov.tlOf(address(cal)).queue(address(cal), abi.encode(uint8(1), status, list)) {
            assertGt(day, today);
            vm.warp(now_ + 48 hours);
            uint256 applyDay = vm.getBlockTimestamp() / 1 days;
            probe = bound(probe, now_ - 5 days, (applyDay + 1) * 1 days - 1);
            (uint8 k0, uint64 lc0, uint64 o0, uint64 s0) = cal.session(probe);
            Gov.asGov(address(cal)); try Gov.tlOf(address(cal)).execute(Gov.idOf(address(cal))) {
                assertGt(day, applyDay, "applied only to a day after today");
                assertEq(cal.dayStatus(day), status);
                (uint8 k1, uint64 lc1, uint64 o1, uint64 s1) = cal.session(probe);
                assertEq(k1, k0, "no instant up to the end of today is reclassified");
                assertEq(lc1, lc0);
                assertEq(o1, o0);
                assertEq(s1, s0);
            } catch {
                assertLe(day, applyDay, "refused at apply only once the day is no longer in the future");
            }
        } catch {
            uint256 wd = (uint256(day) + 4) % 7;
            assertTrue(day <= today || wd == 0 || wd == 6);
        }
    }

    function test_K6_onlyTheGovernor_and48h() public {
        uint32[] memory list = new uint32[](1);
        list[0] = uint32(cal.daysFromCivil(2026, 12, 9));
        bytes memory p = abi.encode(uint8(1), uint8(1), list);
        vm.expectRevert();
        Gov.tlOf(address(cal)).queue(address(cal), p);
        vm.prank(governor);
        Gov.tlOf(address(cal)).queue(address(cal), p);
        vm.warp(vm.getBlockTimestamp() + 48 hours - 1);
        vm.expectRevert();
        Gov.exec(address(cal));
        vm.warp(vm.getBlockTimestamp() + 1);
        Gov.exec(address(cal));
        assertEq(_kind(_ny(2026, 12, 9, 12, 0, 5)), CLOSED);
        // bad kinds and statuses
        vm.startPrank(governor);
        vm.expectRevert();
        Gov.tlOf(address(cal)).queue(address(cal), abi.encode(uint8(1), uint8(3), list));
        vm.expectRevert();
        Gov.tlOf(address(cal)).queue(address(cal), abi.encode(uint8(9), uint8(1), list));
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ K7: the offset table

    function _entry(uint256 day, uint256 off) internal pure returns (uint64) {
        return uint64(day << 32 | off);
    }

    function test_K7_permanentDaylightTime_thenBackToTheRule() public {
        // a law makes daylight time permanent from Mon 2027-11-08; a later law returns to the rule from Mon 2028-01-10
        uint64[] memory t = new uint64[](2);
        t[0] = _entry(cal.daysFromCivil(2027, 11, 8), 4 hours);
        t[1] = _entry(cal.daysFromCivil(2028, 1, 10), 0);
        uint256 kept_ = cal.keptOffsets(); // goal audit GLP-5: SET_OFFSETS names the kept entries
        vm.prank(governor);
        Gov.tlOf(address(cal)).queue(address(cal), abi.encode(uint8(2), kept_, t));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(cal));
        assertEq(cal.offsets().length, 2);
        // the Friday before (computed EST since 11-07) is untouched
        assertEq(_kind(_ny(2027, 11, 5, 9, 30, 4)), REGULAR, "Fri 11-05 is still EDT by the rule");
        // Mon 11-08 would be EST by the rule; the table keeps it at UTC-4
        assertEq(_kind(_ny(2027, 11, 8, 9, 30, 4)), REGULAR);
        assertEq(_kind(_ny(2027, 11, 8, 16, 0, 4) - 1), REGULAR);
        assertEq(_kind(_ny(2027, 11, 8, 16, 0, 4)), EXTENDED);
        assertEq(_kind(_ny(2027, 11, 7, 20, 0, 4)), EXTENDED, "its window starts Sunday 20:00 at UTC-4");
        assertEq(_kind(_ny(2027, 12, 15, 9, 30, 4)), REGULAR);
        // from 2028-01-10 the computed rule (EST in January) is back
        assertEq(_kind(_ny(2028, 1, 10, 9, 30, 4)), EXTENDED);
        assertEq(_kind(_ny(2028, 1, 10, 9, 30, 5)), REGULAR);
        assertEq(cal.offsetOf(cal.daysFromCivil(2028, 7, 3)), 4 hours, "and daylight time in July");
    }

    function testFuzz_K7_offsetsMoveFutureWindowsOnly(uint256 now_, uint256 d1, uint256 d2, uint8 o1, uint8 o2, uint256 probe)
        public
    {
        now_ = bound(now_, T0, T1 - 60 days);
        vm.warp(now_);
        uint256 today = now_ / 1 days;
        uint256[3] memory offs = [uint256(0), 4 hours, 5 hours];
        uint64[] memory t = new uint64[](2);
        t[0] = _entry(bound(d1, today - 2, today + 20), offs[o1 % 3]);
        t[1] = _entry(bound(d2, today - 2, today + 40), offs[o2 % 3]);
        uint256 kept_ = cal.keptOffsets(); // goal audit GLP-5: SET_OFFSETS names the kept entries
        vm.prank(governor);
        try Gov.tlOf(address(cal)).queue(address(cal), abi.encode(uint8(2), kept_, t)) {
            assertTrue((t[0] >> 32) > today && (t[1] >> 32) > (t[0] >> 32), "accepted only ascending future days");
            vm.warp(now_ + 48 hours);
            uint256 applyDay = vm.getBlockTimestamp() / 1 days;
            probe = bound(probe, now_ - 5 days, (applyDay + 1) * 1 days - 1);
            (uint8 k0, uint64 lc0, uint64 op0, uint64 s0) = cal.session(probe);
            Gov.asGov(address(cal)); try Gov.tlOf(address(cal)).execute(Gov.idOf(address(cal))) {
                (uint8 k1, uint64 lc1, uint64 op1, uint64 s1) = cal.session(probe);
                assertEq(k1, k0, "no instant up to the end of today is reclassified");
                assertEq(lc1, lc0);
                assertEq(op1, op0);
                assertEq(s1, s0);
                uint256 off = cal.offsetOf(t[1] >> 32);
                assertTrue(off == 4 hours || off == 5 hours);
            } catch {
                assertLe(t[0] >> 32, applyDay);
            }
        } catch {
            assertTrue((t[0] >> 32) <= today || (t[1] >> 32) <= (t[0] >> 32));
        }
    }

    function test_K7_badOffsetsRefused_andFutureEntriesReplaced() public {
        uint256 today = vm.getBlockTimestamp() / 1 days;
        uint64[] memory t = new uint64[](1);
        uint256 kept_ = cal.keptOffsets(); // goal audit GLP-5: SET_OFFSETS names the kept entries
        vm.startPrank(governor);
        t[0] = _entry(today + 10, 3 hours);
        vm.expectRevert();
        Gov.tlOf(address(cal)).queue(address(cal), abi.encode(uint8(2), kept_, t));
        t[0] = _entry(today, 4 hours);
        vm.expectRevert();
        Gov.tlOf(address(cal)).queue(address(cal), abi.encode(uint8(2), kept_, t));
        t[0] = _entry(today + 10, 5 hours);
        Gov.tlOf(address(cal)).queue(address(cal), abi.encode(uint8(2), kept_, t));
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(cal));
        assertEq(cal.offsetOf(today + 10), 5 hours);
        // a second proposal replaces the entry while it is still in the future
        t[0] = _entry(today + 12, 4 hours);
        kept_ = cal.keptOffsets(); // goal audit GLP-5: SET_OFFSETS names the kept entries
        vm.prank(governor);
        Gov.tlOf(address(cal)).queue(address(cal), abi.encode(uint8(2), kept_, t));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(cal));
        assertEq(cal.offsets().length, 1);
        assertEq(cal.offsetOf(today + 10), 4 hours, "October: back on the computed rule");
        assertEq(cal.offsetOf(today + 12), 4 hours);
        // once its day has come, an entry stays
        vm.warp((today + 13) * 1 days);
        uint64[] memory none = new uint64[](0);
        kept_ = cal.keptOffsets(); // goal audit GLP-5: SET_OFFSETS names the kept entries
        vm.prank(governor);
        Gov.tlOf(address(cal)).queue(address(cal), abi.encode(uint8(2), kept_, none));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(cal));
        assertEq(cal.offsets().length, 1, "a past entry is kept");
    }

    function test_seed_andWeekendDaysRefused() public {
        (uint32[] memory closed, uint32[] memory early) = RobinhoodConfig.nyse2026to2028();
        assertEq(cal.seed(), keccak256(abi.encode(closed, early)));
        closed[0] = uint32(cal.daysFromCivil(2026, 10, 24)); // a Saturday
        vm.expectRevert();
        new MarketCalendar2(Gov.tl(governor), closed, early);
    }
}
