// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StockOracleBase} from "../utils/StockOracleBase.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";

/// @notice THE MEDIAN CLOSE (after a review before wave 7). C = the median of the answers HELD
/// at the 7 instants 5 min apart that end at the regular close (15:30 .. 16:00; 12:30 .. 13:00 on an early close).
///  M1 wrong answers held at up to 3 of the 7 instants (any 3 wrong rounds each held under 5 min, anywhere in the window)
///     leave C between the lowest and the highest HONEST sample;
///  M2 a real move printed at or before 15 min before the close and held to it sets C; one printed later does not;
///  M3 the checkpoint (walking forward from the first sample's round) and price()'s own walk (back from the latest)
///     find the same C, equal to an independent model's, for any placement and timing of rounds;
///  M4 the review's D1 proofs, flipped: a x2 spike at 15:59:58 is not priced at 16:00:00, a -50% glitch is not C;
///  M5 early closes sample 12:30 .. 13:00; a multiplier change inside the window is handled as everywhere (frozen from
///     schedule to sync; a large step until release) and a stale-leg minority does not move C.
/// Base config (StockOracleBase): BOUND 10%, UP 20%, DOWN 35%, HOLD 1 h.
contract StockOracleMedianCloseTest is StockOracleBase {
    uint256 internal constant STEP = 5 minutes;

    function setUp() public {
        _deploy();
        _print(friOpen, P);
        _print(friClose - 1 minutes, P); // Friday's close $100
        _at(friClose + 1);
        o24.checkpoint(_heldId(friClose - 30 minutes));
        oReg.checkpoint(_heldId(friClose - 30 minutes));
        _print(monOpen + 1 minutes, P);
    }

    /// @dev The id of the round the mock feed holds at `t` (latest phase, walking back).
    function _heldId(uint256 t) internal view returns (uint80 id) {
        id = feed.latestId();
        while (true) {
            (,,, uint256 at,) = feed.getRoundData(id);
            if (at <= t) return id;
            --id;
        }
    }

    // ================================================================== M4: the review's D1 proofs, flipped

    /// D1 (the review's test_D1_oneWrongRoundAtTheClose): a -50% round at 15:59:58, corrected at 16:00:30. Before the fix the
    /// 24-hour oracle priced $50 at 16:00:00, the checkpoint stored it, and all of Tuesday priced the honest $100 at $60.
    function test_D1_oneWrongLowRoundAtTheClose_isNotTheAnchor() public {
        _print(monClose - 20 minutes, P);
        _print(monClose - 2 seconds, 50e8); // one wrong round: -50%
        vm.warp(monClose);
        _unpriced(o24, StockOracle.OutOfBound.selector); // unpriced for 30 s, never $50
        o24.checkpoint(_heldId(monClose - 30 minutes));
        oReg.checkpoint(_heldId(monClose - 30 minutes));
        assertEq(o24.closeAnswer(), 100e8, "C is the median: the glitch held one sample of seven");
        assertEq(oReg.closeAnswer(), 100e8);
        _print(monClose + 30 seconds, P); // corrected
        vm.warp(monClose + 31 seconds);
        assertEq(_priced(o24), 100e8);
        _print(tueOpen + 1 minutes, P);
        _print(tueOpen + 3 hours, P);
        assertEq(_priced(o24), 100e8, "next session: the honest $100");
        assertEq(_priced(oReg), 100e8);
        _print(tueClose - 1 minutes, P);
        vm.warp(tueClose - 1);
        assertEq(_priced(oReg), 100e8);
    }

    /// D1b: a x2 round at 15:59:58. Before the fix: $120 at 15:59:59 (session cap) and $200 at 16:00:00. Since the rise rule the
    /// in-session price is not raised at all (a rise counts only once held).
    function test_D1b_oneWrongHighRoundAtTheClose_isNotPriced() public {
        _print(monClose - 2 seconds, 200e8);
        vm.warp(monClose - 1);
        assertEq(_priced(o24), 100e8, "in session: the held answer (the rise rule), not the cap");
        vm.warp(monClose);
        _unpriced(o24, StockOracle.OutOfBound.selector); // $200 is 100% from the median close: never priced
        _print(monClose + 30 seconds, P);
        vm.warp(monClose + 31 seconds);
        assertEq(_priced(o24), 100e8, "min(H, C): C is $100, the spike never was");
        o24.checkpoint(_heldId(monClose - 30 minutes));
        assertEq(o24.closeAnswer(), 100e8);
    }

    /// The same with the price walk (no checkpoint): a regular-hours market on Tuesday morning.
    function test_D1_walkFindsTheMedianToo() public {
        _print(monClose - 2 seconds, 50e8);
        _print(monClose + 30 seconds, P);
        _print(tueOpen + 1 minutes, int256(MAX_ANSWER)); // far above the cap: the price shows C x 1.2 once held
        _at(tueOpen + 1 minutes + 300); // the first in-session round holds every sample instant (the open rule)
        assertEq(_priced(oReg), 120e8, "walked C = $100");
    }

    // ================================================================== M1 + M3: wrong samples, any placement

    uint256[] internal rT;
    int256[] internal rA;
    bool[] internal rW;

    function _push(uint256 t, int256 a, bool wrong) internal {
        // insert sorted by time; equal times are nudged later by a second
        uint256 i = rT.length;
        rT.push(t);
        rA.push(a);
        rW.push(wrong);
        while (i > 0 && rT[i - 1] >= rT[i]) {
            if (rT[i - 1] == rT[i]) rT[i] += 1;
            if (rT[i - 1] > rT[i]) {
                (rT[i - 1], rT[i]) = (rT[i], rT[i - 1]);
                (rA[i - 1], rA[i]) = (rA[i], rA[i - 1]);
                (rW[i - 1], rW[i]) = (rW[i], rW[i - 1]);
            }
            --i;
        }
    }

    /// @dev Model: the index of the round held at `t` among rT (+1; 0 none).
    function _held(uint256 t) internal view returns (uint256 i) {
        for (i = rT.length; i > 0 && rT[i - 1] > t; --i) {}
    }

    function _modelMedian(uint256 close) internal view returns (uint256 c, uint256 lo, uint256 hi, uint256 wrongSamples) {
        uint256[7] memory v;
        lo = type(uint256).max;
        for (uint256 j; j < 7; ++j) {
            uint256 i = _held(close - (6 - j) * STEP);
            v[j] = uint256(rA[i - 1]);
            if (rW[i - 1]) {
                ++wrongSamples;
            } else {
                if (v[j] < lo) lo = v[j];
                if (v[j] > hi) hi = v[j];
            }
        }
        for (uint256 i = 1; i < 7; ++i) {
            for (uint256 k = i; k > 0 && v[k - 1] > v[k]; --k) (v[k - 1], v[k]) = (v[k], v[k - 1]);
        }
        c = v[3];
    }

    /// M1 + M3: honest rounds wander inside +-10% at random instants; up to 3 wrong rounds (any value up to MAX_ANSWER, each
    /// corrected under 5 min later) anywhere in the window. C stays inside the honest samples' range, equals the model's
    /// median, and the checkpoint and the walk agree.
    function testFuzz_M1_M3_wrongRoundsCannotMoveC(uint256 seed, uint256 nHonest, uint256 nWrong) public {
        nHonest = bound(nHonest, 0, 20);
        nWrong = bound(nWrong, 0, 3);
        uint256 s0 = monClose - 30 minutes;
        _push(monClose - 45 minutes, P, false);
        for (uint256 i; i < nHonest; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, "h", i)));
            _push(monClose - 45 minutes + 1 + r % (45 minutes), int256(90e8 + (r >> 64) % 20e8), false);
        }
        for (uint256 i; i < nWrong; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, "w", i)));
            uint256 t = s0 - 4 minutes + r % (34 minutes);
            uint256 d = 1 + (r >> 64) % (STEP - 3); // held under 5 min (nudges included): at most one sample instant
            int256 bad = int256(1 + (r >> 128) % MAX_ANSWER);
            // the honest value it hides, restored at t + d
            uint256 h = _held(t);
            int256 back = h == 0 ? P : rA[h - 1];
            uint256 k = h;
            while (k > 0 && rW[k - 1]) --k; // restore the last HONEST value
            if (k != 0) back = rA[k - 1];
            _push(t, bad, true);
            // drop honest rounds inside (t, t + d): the correction is the next round
            _push(t + d, back, false);
        }
        // honest rounds inside a wrong round's hold would end it early: harmless (fewer wrong samples); count from the model
        for (uint256 i; i < rT.length; ++i) feed.pushAt(rA[i], rT[i]);
        (uint256 c, uint256 lo, uint256 hi, uint256 wrongSamples) = _modelMedian(monClose);
        assertLe(wrongSamples, 3, "each wrong round is held under 5 min: at most one instant each");
        vm.warp(monClose + 1 hours);
        o24.checkpoint(_heldId(s0));
        assertEq(o24.closeAnswer(), c, "M3: the checkpoint is the model's median");
        assertGe(c, lo, "M1: never below the lowest honest sample");
        assertLe(c, hi, "M1: never above the highest honest sample");
        // M3: price()'s walk (no checkpoint on oReg) finds the same C
        _print(tueOpen + 1 minutes, int256(MAX_ANSWER));
        _at(tueOpen + 1 minutes + 300); // held (the rise rule) at every instant: the first in-session round (the open rule)
        assertEq(_priced(oReg), c * (10_000 + UP) / 10_000, "M3: the walk's C is the checkpoint's");
    }

    /// M2: a real move printed at or before close - 15 min and held to the close sets C, whatever came before; one printed
    /// after close - 15 min holds at most 3 instants and does not.
    function testFuzz_M2_realMoveThatHoldsSetsC(uint256 level, uint256 at, uint256 before) public {
        level = bound(level, 1e8, MAX_ANSWER);
        before = bound(before, 1e8, MAX_ANSWER);
        at = bound(at, monClose - 40 minutes, monClose);
        _print(monClose - 45 minutes, int256(before));
        _print(at, int256(level));
        vm.warp(monClose + 1);
        o24.checkpoint(_heldId(monClose - 30 minutes));
        if (at <= monClose - 15 minutes) assertEq(o24.closeAnswer(), level, "held 4+ of 7 instants: C");
        else assertEq(o24.closeAnswer(), before, "held 3 or fewer: not C");
    }

    // ================================================================== M5: early close, multiplier inside the window

    /// The Friday after Thanksgiving 2026 closes at 13:00 (EST = UTC-5): the samples are 12:30 .. 13:00.
    function test_M5_earlyCloseSamplesBefore1300() public {
        uint256 mid = cal.daysFromCivil(2026, 11, 27) * 1 days + 5 hours; // midnight New York
        uint256 close = mid + 13 hours;
        _print(mid + 9 hours + 31 minutes, P);
        _print(close - 16 minutes, 104e8); // 12:44: holds 12:45 .. 13:00 (4 of 7)
        _print(close - 1 minutes, 300e8); // 12:59: a spike, one instant
        vm.warp(close + 1);
        (, uint64 lastClose,,) = cal.session(close + 1);
        assertEq(lastClose, close, "13:00 is the close");
        o24.checkpoint(_heldId(close - 30 minutes));
        assertEq(o24.closeAnswer(), 104e8);
        assertEq(o24.closeTime(), close);
        // the round held at 16:00 (the spike) plays no part
        uint80 late = _heldId(close - 16 minutes);
        vm.expectRevert(StockOracle.BadRound.selector);
        o24.checkpoint(late);
    }

    /// A small dividend step (+0.5%) lands inside the window: frozen from schedule to sync (no price, no checkpoint), and C
    /// is the median of the window, off from the new units by at most the step (as everywhere after a small step); the step
    /// base stays the pre-change multiplier (wave-7 r1 D1).
    function test_M5_smallStepInsideTheWindow() public {
        _at(monClose - 16 minutes);
        token.scheduleMultiplier(1.005e18, monClose - 15 minutes);
        _unpriced(o24, StockOracle.Frozen.selector);
        _at(monClose - 14 minutes);
        o24.sync();
        assertFalse(o24.pendingRelease());
        _print(monClose - 13 minutes, 100.5e8); // the feed catches up: holds 15:50 .. 16:00 (3 of 7)
        vm.warp(monClose + 1);
        o24.checkpoint(_heldId(monClose - 30 minutes));
        assertEq(o24.closeAnswer(), 100e8, "within the step of the new units");
        // wave-7 r1 D1: the change was recorded inside the window (C holds pre-change answers), so the step base stays the
        // pre-change multiplier: a further step is measured from it (StockOracleW7Recheckpoint.t.sol)
        assertEq(o24.baseMultiplier(), 1e18, "a window the change overlaps keeps the base");
        assertEq(o24.seenMultiplier(), 1.005e18);
    }

    /// A 10-for-1 split lands at 15:40: the market is frozen until `release` (next open, continuous with Friday's median
    /// close); a stale-leg answer ($10: the price leg divided, the multiplier not yet in) held one instant does not move C.
    function test_M5_largeStepInsideTheWindow() public {
        _at(monClose - 21 minutes);
        token.scheduleMultiplier(10e18, monClose - 20 minutes);
        _at(monClose - 19 minutes);
        o24.sync();
        assertTrue(o24.pendingRelease(), "a large step");
        assertEq(o24.preClose(), 100e8, "Friday's median close");
        _print(monClose - 18 minutes, 10e8); // stale leg, corrected 3 min later: holds 15:45 only
        _print(monClose - 15 minutes + 1, P);
        vm.warp(monClose + 1);
        uint80 first = _heldId(monClose - 30 minutes);
        vm.expectRevert(StockOracle.Frozen.selector);
        o24.checkpoint(first);
        _unpriced(o24, StockOracle.Frozen.selector);
        _print(tueOpen + 1 minutes, P); // continuous with $100
        o24.release();
        o24.checkpoint(_heldId(monClose - 30 minutes));
        assertEq(o24.closeAnswer(), 100e8, "the stale leg held one instant of seven");
        assertEq(o24.baseMultiplier(), 10e18);
        _unpriced(o24, StockOracle.OpenGrace.selector); // the open rule: the first in-session round holds every instant at + 300 s
        _at(tueOpen + 1 minutes + 300);
        assertEq(_priced(o24), 100e8);
    }

    /// M3: the latest round can hold several samples itself (printed 15:40, the close at 16:00: 5 of 7): the walk fills
    /// every one of them from it, and agrees with the checkpoint.
    function test_M3_latestRoundHoldsSeveralSamples() public {
        _print(monClose - 60 minutes, P);
        _print(monClose - 20 minutes, 104e8);
        vm.warp(monClose + 1);
        assertEq(_priced(o24), 104e8, "walked C = 104 (5 of 7), H = 104");
        o24.checkpoint(_heldId(monClose - 30 minutes));
        assertEq(o24.closeAnswer(), 104e8);
    }

    /// The forward walk reads at most MAX_ROUNDS rounds past the first sample's round (fail closed: TooManyRounds; the
    /// price() walk then reverts too, so a feed printing more than 128 rounds in the last 30 min leaves the market unpriced
    /// until the next close).
    function test_checkpoint_walkForwardIsBounded() public {
        uint256 s0 = monClose - 30 minutes;
        for (uint256 i = 1; i <= 128; ++i) _print(s0 + i * 13, P + int256(i % 3));
        vm.warp(monClose + 1);
        uint80 first = _heldId(s0);
        uint256 snap = vm.snapshotState();
        o24.checkpoint(first); // 128 rounds after the first: accepted
        vm.revertToState(snap);
        _print(s0 + 129 * 13, P);
        vm.warp(monClose + 2);
        vm.expectRevert(StockOracle.TooManyRounds.selector);
        o24.checkpoint(first);
    }

    // ================================================================== gas (mock feed; the real proxy: the fork test)

    function test_gas_medianClose() public {
        // a busy window: one round a minute from 15:00 to 16:00 (60 rounds), then two after the close
        for (uint256 i; i < 60; ++i) _print(monClose - 60 minutes + i * 60, P + int256(i % 7));
        _print(monClose + 10 minutes, P);
        _print(tueStart + 1 hours, P);
        _at(tueOpen + 10 minutes);
        uint256 g = gasleft();
        oReg.price();
        emit log_named_uint("gas price(), session, close not stored, walk ~35 rounds", g - gasleft());
        uint80 first = _heldId(monClose - 30 minutes);
        g = gasleft();
        oReg.checkpoint(first);
        emit log_named_uint("gas checkpoint(), 31 rounds in the window", g - gasleft());
        g = gasleft();
        oReg.price();
        emit log_named_uint("gas price(), session, close stored", g - gasleft());
    }
}
