// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StockOracleBase} from "../utils/StockOracleBase.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";

/// THE SOFT LINE, REFINED BY THE HELD MEDIAN (a review before wave 7). With DOWN 60% (CRCL, MSTR: DOWN
/// per market) one glitch round could price and liquidate at once; below C x (1 - SOFT) (35%, the old line) an answer prices only once
/// the drop is HELD: at the median M of the answers held at 5 instants 75 s apart over the last HOLD_DROP (5 min), now
/// included, while M is under the line (or at the latest answer when higher). DOWN stays the hard band. Properties:
///  S1 glitch rounds below the soft line held at a minority of the instants never price below it (fuzzed placements);
///  S2 a real crash prices within 2 x DROP_STEP (150 s) + one round, and stray rounds above the line held at a minority of
///     the instants neither stop nor delay it (a review before wave 7);
///  S3 above the soft line min(answer, M, C x (1 + UP)) (the rise rule: a rise counts once held), RiseNotHeld while M is
///     still under the line (the recovery rule: a recovery across the line not yet held); below DOWN (the answer or M):
///     BelowRange; never 0;
///  S4 borrowing side: in a held crash the price is >= the latest answer a, < C x (1 - SOFT), price / a <= (1 - SOFT) /
///     (1 - DOWN) on any path and <= a(now - 150 s) / a in a fall that does not reverse (a review before wave 7: under
///     Morpho's LIF in the reviewer's steady fall; StocksConfigRules R3/R4 bound the over-lending inside the incentive);
///  S5 the 24-hour market's off-session rule is consistent: a glitch past BOUND is OutOfBound there, never priced;
///  S6 the Monday gap past the soft line but inside DOWN now prices at the open once held (was: unpriced until the close);
///     past DOWN it waits for the close as before;
///  S7 gas of the held branch.
/// Market: C = $100, SOFT 35% ($65), DOWN 60% ($40), UP 20% ($120), BOUND 10%, HOLD 1 h.
contract StockOracleSoftLineTest is StockOracleBase {
    uint256 internal constant SDOWN = 6_000;
    uint256 internal constant SOFTL = 3_500;
    uint256 internal constant SOFT_LINE = 65e8;
    uint256 internal constant HARD = 40e8;
    StockOracle internal oS; // regular hours
    StockOracle internal oS24; // 24-hour

    uint256[] internal mT;
    int256[] internal mA;

    function setUp() public {
        _deploy();
        StockOracle.Config memory c = _cfg(false);
        (c.down, c.soft) = (SDOWN, SOFTL);
        oS = new StockOracle(c);
        c = _cfg(true);
        (c.down, c.soft) = (SDOWN, SOFTL);
        oS24 = new StockOracle(c);
    }

    /// S0: 0 < SOFT <= DOWN at construction (SOFT == DOWN: no held region).
    function test_S0_softLineConfig() public {
        StockOracle.Config memory c = _cfg(false);
        (c.down, c.soft) = (SDOWN, 0);
        _refused(c);
        c.soft = SDOWN + 1;
        _refused(c);
        c.soft = SDOWN;
        assertEq(new StockOracle(c).SOFT(), SDOWN);
        assertEq(oS.SOFT(), SOFTL);
        assertEq(oS.HOLD_DROP(), 5 minutes);
    }

    /// try/catch, not vm.expectRevert: a reverting `new` under expectRevert ended the test function there (the later
    /// cases never ran; found while killing this test's mutant).
    function _refused(StockOracle.Config memory c) internal {
        try new StockOracle(c) returns (StockOracle) {
            revert("constructed");
        } catch (bytes memory e) {
            assertEq(bytes4(e), StockOracle.BadConfig.selector);
        }
    }

    /// Friday's close at $100 over its whole sample window, checkpointed; Monday's open at $100.
    function _monday() internal {
        _print(friOpen, P);
        _print(friClose - 31 minutes, P);
        _print(friClose - 1 minutes, P);
        vm.warp(friClose + 1);
        oS.checkpoint(_heldId(friClose - 30 minutes));
        oS24.checkpoint(_heldId(friClose - 30 minutes));
        _print(monOpen + 1 minutes, P);
        _rec(friOpen, P);
        _rec(friClose - 31 minutes, P);
        _rec(friClose - 1 minutes, P);
        _rec(monOpen + 1 minutes, P);
    }

    function _rec(uint256 t, int256 a) internal {
        mT.push(t);
        mA.push(a);
    }

    function _push(uint256 t, int256 a) internal {
        if (vm.getBlockTimestamp() < t) vm.warp(t);
        feed.pushAt(a, t);
        _rec(t, a);
    }

    function _heldId(uint256 t) internal view returns (uint80 id) {
        id = feed.latestId();
        while (true) {
            (,,, uint256 at,) = feed.getRoundData(id);
            if (at <= t) return id;
            --id;
        }
    }

    /// The answer held at `x` in the model's list.
    function _heldAt(uint256 x) internal view returns (uint256) {
        uint256 i = mT.length;
        while (mT[i - 1] > x) --i;
        return uint256(mA[i - 1]);
    }

    /// The model (independent of the contract): in session with C = $100.
    /// (priced, value, M = the median of the answers held at x, x - 75 s, ..., x - 300 s, the latest answer)
    function _model(uint256 x) internal view returns (bool ok, uint256 v, uint256 l, uint256 a) {
        a = _heldAt(x);
        uint256[5] memory w;
        for (uint256 k; k < 5; ++k) w[k] = _heldAt(x - k * 75);
        // the median by counting (no sort): the value with at least 3 samples <= it and 3 >= it
        for (uint256 k; k < 5; ++k) {
            uint256 le;
            uint256 ge;
            for (uint256 m; m < 5; ++m) {
                if (w[m] <= w[k]) ++le;
                if (w[m] >= w[k]) ++ge;
            }
            if (le >= 3 && ge >= 3) l = w[k];
        }
        if (a < HARD || l < HARD) return (false, 0, l, a);
        if (a < SOFT_LINE) {
            if (l >= SOFT_LINE) return (false, 0, l, a);
            return (true, l > a ? l : a, l, a);
        }
        // the recovery rule: a recovery across the line not yet held (M still under it): unpriced (RiseNotHeld)
        if (l < SOFT_LINE) return (false, 0, l, a);
        // the rise rule: above the line a rise counts only once held: min(answer, M, cap)
        v = a < l ? a : l;
        return (true, v < 120e8 ? v : 120e8, l, a);
    }

    // ------------------------------------------------------------------ S1 S2 S3 S4: fuzzed round placements in session

    /// FUZZ: up to 12 rounds in a 40-minute stretch of Monday's session, each $100 or a glitch anywhere in $30-$99 (some past
    /// DOWN), placed 1 s to 4 min apart; the price at any instant in the stretch equals the model, and S1 / S4 hold.
    function testFuzz_S1_S3_S4_glitchPlacements(uint256 seed, uint256 n, uint256 q) public {
        _monday();
        n = bound(n, 1, 12);
        uint256 t = monOpen + 2 hours;
        uint256 first = mT.length;
        for (uint256 i; i < n; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            t += 1 + (r >> 8) % 4 minutes;
            _rec(t, r % 3 == 0 ? P : int256(30e8 + (r >> 40) % 70e8)); // the model's list; printed as time reaches it
        }
        uint256 end = t + 10 minutes;
        uint256 x = monOpen + 2 hours;
        uint256 pushed = first;
        for (uint256 k; k < 10; ++k) {
            x += 1 + uint256(keccak256(abi.encode(q, k))) % ((end - monOpen - 2 hours) / 5);
            if (x > end) break;
            for (; pushed < mT.length && mT[pushed] <= x; ++pushed) feed.pushAt(mA[pushed], mT[pushed]);
            vm.warp(x);
            (bool ok, uint256 v,) = _try(oS);
            (bool mok, uint256 mv, uint256 l, uint256 a) = _model(x);
            assertEq(ok, mok, "priced or not");
            assertEq(v, mv, "value");
            if (ok) {
                assertGt(v, 0, "S3: never 0");
                // S1: priced under the soft line only when the median of the held samples is under it
                if (v < SOFT_LINE) assertLt(l, SOFT_LINE, "S1: priced under the soft line before the drop held");
                if (a < SOFT_LINE) {
                    // S4: >= the latest answer, bounded against it by (1 - SOFT) / (1 - DOWN)
                    assertGe(v, a, "S4: below the latest answer");
                    assertLe(v * (10_000 - SDOWN), a * (10_000 - SOFTL), "S4: the over-lending bound");
                } else {
                    assertLe(v, a, "S3: above the soft line never above the latest answer");
                    assertLe(v, l, "the rise rule: never above the held median");
                }
            }
        }
    }

    /// S1, the plain case: one glitch round at $50, corrected a minute later: never priced under $65; and a glitch that holds
    /// at a majority of the instants (2 x DROP_STEP) is priced (the drop is believed once it has held).
    function test_S1_oneGlitchRoundNeverPricesUnderTheSoftLine() public {
        _monday();
        uint256 t = monOpen + 2 hours;
        _push(t, 50e8);
        for (uint256 x = t; x < t + 60; x += 5) {
            vm.warp(x);
            _unpriced(oS, StockOracle.DropNotHeld.selector);
        }
        _push(t + 60, P);
        assertEq(_priced(oS), uint256(P), "back at once");
        // a glitch that stands HOLD_DROP is a real move
        uint256 u = t + 10 minutes;
        _push(u, 50e8);
        vm.warp(u + 150 - 1);
        _unpriced(oS, StockOracle.DropNotHeld.selector);
        vm.warp(u + 150);
        assertEq(_priced(oS), 50e8, "held at 3 of 5 instants: priced");
        vm.warp(u + 10 minutes);
        assertEq(_priced(oS), 50e8, "and while it stands");
    }

    /// S2: a real crash to $X (between DOWN and the soft line), rounds every r seconds, prices within 2 x DROP_STEP + one round
    /// (the drop held at the 3 newest of the 5 instants), and keeps pricing.
    function testFuzz_S2_realCrashPricesWithinTwoStepsPlusOneRound(uint256 x, uint256 r, uint256 drift) public {
        _monday();
        x = bound(x, HARD, SOFT_LINE - 1);
        r = bound(r, 10, 2 minutes); // real feeds: at most ~8 rounds in 5 min (47 an hour measured); past 128: test_S2_tooManyRounds
        uint256 t0 = monOpen + 2 hours;
        uint256 first;
        uint256 next = t0;
        int256 a = int256(x);
        for (uint256 t = t0; t <= t0 + 5 minutes + r + 1; ++t) {
            if (t == next) {
                feed.pushAt(a, t);
                next += r;
                // the crash may keep falling a little, never past DOWN
                if (drift % 2 == 1 && a > int256(HARD) + 1e8) a -= 1e6;
            }
            if (t % 7 != 0 && t != t0 + 150 && t + 1 != next) continue; // sample the instants that matter
            vm.warp(t);
            (bool ok, uint256 v,) = _try(oS);
            if (ok && first == 0) {
                first = t;
                assertLt(v, SOFT_LINE);
                assertGe(v, HARD);
            }
            if (!ok) assertLt(t, t0 + 150, "unpriced after 2 x DROP_STEP");
        }
        assertGt(first, 0, "never priced");
        assertLe(first, t0 + 150 + r, "S2: priced later than 2 x DROP_STEP + one round");
        assertGe(first, t0 + 150, "priced before the drop held at a majority of the instants");
    }

    /// S3: past DOWN is the hard band, held or not (the answer, or the median of the held samples); above the soft line the rule
    /// is unchanged.
    function test_S3_hardBandAndAboveTheSoftLineUnchanged() public {
        _monday();
        uint256 t = monOpen + 2 hours;
        _push(t, 39e8);
        vm.warp(t + 1 hours);
        _unpriced(oS, StockOracle.BelowRange.selector);
        _push(t + 1 hours + 1, 66e8);
        // the rise rule: the recovery counts once held; until then M is the held $39, past DOWN
        _unpriced(oS, StockOracle.BelowRange.selector);
        vm.warp(t + 1 hours + 1 + 150);
        assertEq(_priced(oS), 66e8, "just above the soft line: the answer once held");
        _push(t + 1 hours + 2 + 150, 130e8);
        assertEq(_priced(oS), 66e8, "a rise: not before it is held");
        vm.warp(t + 1 hours + 2 + 300);
        assertEq(_priced(oS), 120e8, "capped at C x (1 + UP)");
        // a crash past DOWN that bounces to just inside it: the median of the held samples is still past DOWN
        uint256 u = t + 3 hours;
        _push(u, 30e8);
        _push(u + 4 minutes, 45e8);
        vm.warp(u + 4 minutes + 10);
        _unpriced(oS, StockOracle.BelowRange.selector);
        vm.warp(u + 4 minutes + 150);
        assertEq(_priced(oS), 45e8, "the bounce held at 3 of 5 instants");
    }

    /// More than MAX_ROUNDS rounds inside HOLD_DROP (a feed printing every 2 s): the walk fails closed (TooManyRounds), never
    /// a price under the soft line.
    function test_S2_tooManyRoundsInTheWindowFailsClosed() public {
        _monday();
        uint256 t0 = monOpen + 2 hours;
        for (uint256 t = t0; t <= t0 + 300; t += 2) _push(t, 52e8);
        _unpriced(oS, StockOracle.TooManyRounds.selector);
    }

    // ------------------------------------------------------------------ S5: the 24-hour market off-session

    /// FUZZ: in the evening window a glitch below the soft line is past BOUND (10%): OutOfBound, never priced; in session
    /// the 24-hour market follows the same soft rule as the regular one.
    function testFuzz_S5_offSessionConsistent(uint256 g, uint256 dt) public {
        _monday();
        g = bound(g, 30e8, SOFT_LINE - 1);
        dt = bound(dt, 15 minutes, 3 hours);
        _print(monClose + 1 minutes, P);
        vm.warp(monClose + 2 minutes);
        oS24.checkpoint(_heldId(monClose - 30 minutes));
        uint256 t = (FRI + 4) * 1 days + dt; // Monday 20:00 + dt (the 24-hour window)
        _print(t, int256(g));
        for (uint256 x = t; x < t + 2 hours; x += 13 minutes) {
            vm.warp(x);
            (uint8 kind,,,) = cal.session(x);
            if (kind != 2) continue;
            (bool ok,, bytes4 why) = _try(oS24);
            assertFalse(ok, "S5: a glitch past BOUND priced off-session");
            assertTrue(why == StockOracle.OutOfBound.selector || why == StockOracle.EveningGrace.selector, "reason");
        }
    }

    // ------------------------------------------------------------------ S6: the Monday gap

    /// A -40% gap (past the soft line, inside DOWN) printed from Sunday 20:00: the regular-hours market prices it at the open
    /// once OPEN_GRACE passes (it has held all night); the 24-hour market is OutOfBound all night and prices at the open the
    /// same way. A -65% gap (past DOWN) waits for Monday's close as before.
    function test_S6_mondayGap_softAndHard() public {
        _print(friOpen, P);
        _print(friClose - 31 minutes, P);
        _print(friClose - 1 minutes, P);
        vm.warp(friClose + 1);
        oS.checkpoint(_heldId(friClose - 30 minutes));
        oS24.checkpoint(_heldId(friClose - 30 minutes));
        for (uint256 t = monStart + 10 minutes; t < monOpen; t += 30 minutes) _print(t, 60e8);
        vm.warp(monOpen - 1);
        (bool ok,,) = _try(oS24);
        assertFalse(ok, "24h: out of bound overnight");
        vm.warp(monOpen + 5 minutes - 1);
        _unpriced(oS, StockOracle.OpenGrace.selector);
        vm.warp(monOpen + 5 minutes);
        assertEq(_priced(oS), 60e8, "regular: the held gap prices at 09:35");
        assertEq(_priced(oS24), 60e8, "24h: likewise");
        // past DOWN: unpriced until the close re-anchors C
        _print(monOpen + 6 minutes, 35e8);
        for (uint256 t = monOpen + 7 minutes; t < monClose; t += 47 minutes) {
            vm.warp(t);
            _unpriced(oS, StockOracle.BelowRange.selector);
        }
    }

    // ------------------------------------------------------------------ S7: gas

    function test_S7_gasOfTheHeldBranch() public {
        _monday();
        uint256 t = monOpen + 2 hours;
        for (uint256 i; i < 12; ++i) _push(t + i * 25, int256(50e8 + i * 1e8)); // 12 rounds inside HOLD_DROP
        vm.warp(t + 5 minutes); // the window [t, t + 5 min] holds all 12 (the first one standing at its start)
        uint256 g = gasleft();
        uint256 p = oS.price();
        uint256 used = g - gasleft();
        emit log_named_uint("price() gas, held branch, 12 rounds in the window (C stored)", used);
        assertGt(p, 0);
        _push(t + 2 hours, P);
        vm.warp(t + 2 hours + 2 * 75); // the recovery rule: the recovery prices once held at 3 of the 5 instants
        g = gasleft();
        oS.price();
        emit log_named_uint("price() gas, above the soft line (C stored)", g - gasleft());
        assertLt(used, 200_000, "held branch gas"); // measured: Solar 104,810, solc 0.8.38 via-IR 131,711 (12 mock rounds)
    }
}
