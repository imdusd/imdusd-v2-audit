// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StockOracleBase} from "../utils/StockOracleBase.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";
import {StocksConfig} from "../../script/DeployConfig.sol";

/// The recovery rule (a review before wave 7, C13): a recovery across the soft line that has not held yet is
/// UNPRICED (RiseNotHeld). Under the rise rule alone the round that carried a real recovery from just under C x (1 - SOFT) to
/// just above it moved the price from ~the line (max(M, answer)) DOWN to M, the stale crash level (as low as C x (1 - DOWN)),
/// while the market rose: an honest borrower healthy one round earlier could be liquidated under the market (CRCL / MSTR up
/// to -38%, SGOV -9.3% in one round). Now, in session, an answer at or above the line while M is still under it reverts.
/// Properties:
///  X1 the price never steps DOWN when a new round prints higher than the previous one: priced just before and just after
///     the round (same instant) => after >= before; fuzzed over round paths through the line both ways, both oracles;
///  X2 the price equals an independent model of the soft line / the held median / the rise rule / the recovery rule at every sampled instant, and RiseNotHeld comes
///     exactly when the answer is at or above the line, M under it and both inside DOWN;
///  X3 a real recovery across the line prices min(level, cap) from exactly t + 2 x DROP_STEP (150 s), unpriced before;
///     every StocksConfig market with a held region (SOFT < DOWN);
///  X4 a wrong high round during a held crash never prices above the crash (W2 regression): at or above the line it is
///     unpriced until corrected; under the line max(M, answer) prices it at once as before (C4, bounded by R3);
///  X5 the review's proofs (2 / 2 PASS before the fix = the defect) inverted.
/// Every earlier rule is pinned by its own suite and unchanged: soft-line hold (StockOracleSoftLine), DOWN, rise hold
/// (StockOracleRiseHold), median close (StockOracleMedianClose), off-session min(H, C) (StockOracle, StockOracleRiseHold H4),
/// checkpoint, R4 (StocksConfigRules).
/// Market (unless stated): CRCL bands, C = $100, SOFT 35% (line $65), DOWN 60% ($40), UP 20% (cap $120).
contract StockOracleRecoveryCrossingTest is StockOracleBase {
    uint256 internal constant LINE = 65e8;
    uint256 internal constant HARD = 40e8;
    uint256 internal constant CAP = 120e8;
    StockOracle internal cR; // regular hours
    StockOracle internal c24; // 24-hour (same rule in session)

    uint256[] internal mT;
    uint256[] internal mA;

    function setUp() public {
        _deploy();
        StockOracle.Config memory c = _cfg(false);
        (c.down, c.soft) = (6000, 3500);
        cR = new StockOracle(c);
        c = _cfg(true);
        (c.down, c.soft) = (6000, 3500);
        c24 = new StockOracle(c);
        _print(monOpen + 1 minutes, P);
        _print(monClose - 40 minutes, P);
        vm.warp(monClose + 1);
        cR.checkpoint(_heldId(monClose - 30 minutes)); // C = $100
        c24.checkpoint(_heldId(monClose - 30 minutes));
        _print(tueOpen + 1 minutes, P);
        _rec(monClose - 40 minutes, uint256(P));
        _rec(tueOpen + 1 minutes, uint256(P));
    }

    function _heldId(uint256 ts) internal view returns (uint80 id) {
        id = feed.latestId();
        while (true) {
            (,,, uint256 at,) = feed.getRoundData(id);
            if (at <= ts) return id;
            --id;
        }
    }

    function _rec(uint256 t, uint256 a) internal {
        mT.push(t);
        mA.push(a);
    }

    function _heldAt(uint256 x) internal view returns (uint256) {
        uint256 i = mT.length;
        while (mT[i - 1] > x) --i;
        return mA[i - 1];
    }

    /// The model (independent of the contract), in session with C = $100: (priced, value, M, latest, RiseNotHeld expected).
    function _model(uint256 x) internal view returns (bool ok, uint256 v, uint256 l, uint256 a, bool rise) {
        a = _heldAt(x);
        uint256[5] memory w;
        for (uint256 k; k < 5; ++k) w[k] = _heldAt(x - k * 75);
        for (uint256 k; k < 5; ++k) {
            uint256 le;
            uint256 ge;
            for (uint256 j; j < 5; ++j) {
                if (w[j] <= w[k]) ++le;
                if (w[j] >= w[k]) ++ge;
            }
            if (le >= 3 && ge >= 3) l = w[k];
        }
        if (a < HARD || l < HARD) return (false, 0, l, a, false);
        if (a < LINE) {
            if (l >= LINE) return (false, 0, l, a, false);
            return (true, l > a ? l : a, l, a, false);
        }
        if (l < LINE) return (false, 0, l, a, true); // the recovery rule
        v = a < l ? a : l;
        return (true, v < CAP ? v : CAP, l, a, false);
    }

    // ------------------------------------------------------------------ X5: the review's proofs, inverted

    /// REGRESSION of the review's proof test_C13_recoveryAcrossTheSoftLinePricesLowerThanOneRoundEarlier (priced $45 after $64 -> $66 on
    /// before the fix): the crossing round is unpriced until held, then the answer.
    function test_X5_recoveryAcrossTheLineIsUnpricedUntilHeld_notTheCrashLevel() public {
        _print(tueOpen + 60 minutes, 45e8); // a real -55% crash, held
        vm.warp(tueOpen + 70 minutes);
        assertEq(_priced(cR), 45e8, "the held crash prices");
        _print(tueOpen + 70 minutes, 64e8); // recovery, still under the line
        vm.warp(tueOpen + 70 minutes + 5);
        assertEq(_priced(cR), 64e8, "under the line: max(M, answer) = the answer");
        _print(tueOpen + 70 minutes + 10, 66e8); // the market rises across the line
        vm.warp(tueOpen + 70 minutes + 15);
        _unpriced(cR, StockOracle.RiseNotHeld.selector); // was $45 (the crash level) before the fix
        vm.warp(tueOpen + 70 minutes + 10 + 70);
        _unpriced(cR, StockOracle.RiseNotHeld.selector);
        vm.warp(tueOpen + 70 minutes + 10 + 151);
        assertEq(_priced(cR), 66e8, "held at 3 of 5: the answer");
    }

    /// REGRESSION of the review's proof testFuzz_C13_firstRoundAboveTheLinePricesTheHeldCrash (priced x before the fix): any held crash x
    /// inside the held region, any recovery answer above the line: the first round above it is unpriced, never x.
    function testFuzz_X5_firstRoundAboveTheLineNeverPricesTheHeldCrash(uint256 x, uint256 up) public {
        x = bound(x, HARD + 1, LINE - 1);
        up = bound(up, LINE, 120e8);
        _print(tueOpen + 60 minutes, int256(x));
        vm.warp(tueOpen + 70 minutes);
        _print(tueOpen + 70 minutes, int256(up));
        vm.warp(tueOpen + 70 minutes + 1);
        _unpriced(cR, StockOracle.RiseNotHeld.selector);
        _unpriced(c24, StockOracle.RiseNotHeld.selector);
    }

    // ------------------------------------------------------------------ X1 + X2: round paths through the line, both ways

    /// FUZZ: up to 14 rounds over Tuesday's session, each anywhere in $30-$130 (through the hard band, the held region, the
    /// line and above the cap), 1 s to 4 min apart. At every round: the price just before and just after it at the same
    /// instant; a higher round never lowers the price (X1). At those instants and at sampled ones the price equals the model
    /// (X2) on both oracles.
    function testFuzz_X1_X2_aHigherRoundNeverLowersThePrice(uint256 seed, uint256 n, bool start) public {
        n = bound(n, 1, 14);
        uint256 t = tueOpen + 60 minutes;
        if (start) {
            // start inside a crash held under the line, so most paths cross it upwards
            _print(t, 50e8);
            _rec(t, 50e8);
            t += 10 minutes;
        }
        for (uint256 i; i < n; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            t += 1 + (r >> 8) % 4 minutes;
            uint256 a = 30e8 + (r >> 40) % 100e8;
            vm.warp(t);
            uint256 prev = _heldAt(t);
            (bool ok0, uint256 v0,) = _try(cR);
            (bool ok0b, uint256 v0b,) = _try(c24);
            _check(t);
            feed.pushAt(int256(a), t);
            _rec(t, a);
            (bool ok1, uint256 v1,) = _try(cR);
            (bool ok1b, uint256 v1b,) = _try(c24);
            _check(t);
            if (a > prev) {
                if (ok0 && ok1) assertGe(v1, v0, "X1: a higher round lowered the price (regular)");
                if (ok0b && ok1b) assertGe(v1b, v0b, "X1: a higher round lowered the price (24-hour)");
            }
            // and sampled instants between rounds
            uint256 mid = t + 1 + (r >> 120) % 3 minutes;
            vm.warp(mid);
            _check(mid);
            t = mid;
        }
    }

    function _check(uint256 x) internal view {
        (bool mok, uint256 mv, uint256 l, uint256 a, bool rise) = _model(x);
        (bool ok, uint256 v, bytes4 why) = _try(cR);
        (bool okb, uint256 vb, bytes4 whyb) = _try(c24);
        assertEq(ok, mok, "X2: priced or not");
        assertEq(v, mv, "X2: value");
        assertEq(okb, mok, "X2: priced or not (24-hour)");
        assertEq(vb, mv, "X2: value (24-hour)");
        assertEq(!ok && why == StockOracle.RiseNotHeld.selector, rise, "X2: RiseNotHeld exactly at an unheld crossing");
        assertEq(!okb && whyb == StockOracle.RiseNotHeld.selector, rise, "X2: RiseNotHeld (24-hour)");
        if (ok && a >= LINE) assertGe(v, LINE, "the recovery rule: an answer above the line never prices under it");
    }

    // ------------------------------------------------------------------ X3: a real recovery prices once held

    /// FUZZ X3: a crash held at x (inside the held region), then a real recovery to y >= the line standing from t: unpriced
    /// (RiseNotHeld) at every instant before t + 150 s, min(y, cap) from t + 150 s.
    function testFuzz_X3_realRecoveryPricesOnceHeld(uint256 x, uint256 y, uint256 dt) public {
        x = bound(x, HARD, LINE - 1);
        y = bound(y, LINE, 300e8);
        dt = bound(dt, 0, 149);
        _print(tueOpen + 60 minutes, int256(x));
        vm.warp(tueOpen + 70 minutes);
        assertEq(_priced(cR), x);
        uint256 t = tueOpen + 70 minutes;
        _print(t, int256(y));
        vm.warp(t + dt);
        _unpriced(cR, StockOracle.RiseNotHeld.selector);
        _unpriced(c24, StockOracle.RiseNotHeld.selector);
        vm.warp(t + 150);
        uint256 want = y < CAP ? y : CAP;
        assertEq(_priced(cR), want, "priced once held at 3 of 5");
        assertEq(_priced(c24), want);
    }

    /// X3 at the edge: a recovery to exactly the line prices the line once held (M == C x (1 - SOFT) is not under it).
    function test_X3_recoveryToExactlyTheLine() public {
        _print(tueOpen + 60 minutes, 50e8);
        uint256 t = tueOpen + 70 minutes;
        _print(t, int256(LINE));
        vm.warp(t + 149);
        _unpriced(cR, StockOracle.RiseNotHeld.selector);
        vm.warp(t + 150);
        assertEq(_priced(cR), LINE, "M at the line: priced");
    }

    /// X3 on every StocksConfig market with a held region: crash held midway between SOFT and DOWN, recovery to C.
    function test_X3_everyHeldMarket() public {
        StocksConfig.Ticker[] memory tk = StocksConfig.tickers();
        uint256 seen;
        for (uint256 i; i < tk.length; ++i) {
            if (tk[i].soft >= tk[i].down) continue;
            ++seen;
            _deploy();
            StockOracle.Config memory c = _cfg(tk[i].hours24);
            (c.hold, c.bound, c.up, c.down, c.soft) = (tk[i].hold, tk[i].bound, tk[i].up, tk[i].down, tk[i].soft);
            StockOracle o = new StockOracle(c);
            string memory nm = string(abi.encodePacked(tk[i].name));
            _print(monOpen + 1 minutes, P);
            _print(monClose - 40 minutes, P);
            vm.warp(monClose + 1);
            o.checkpoint(_heldId(monClose - 30 minutes));
            uint256 crash = uint256(P) * (10_000 - (tk[i].soft + tk[i].down) / 2) / 10_000;
            uint256 under = uint256(P) * (10_000 - tk[i].soft) / 10_000 - 1; // just under the line
            _print(tueOpen + 1 minutes, P);
            _print(tueOpen + 60 minutes, int256(crash));
            vm.warp(tueOpen + 70 minutes);
            assertEq(_priced(o), crash, string.concat(nm, ": held crash"));
            _print(tueOpen + 70 minutes, int256(under));
            assertEq(_priced(o), under, string.concat(nm, ": under the line at once"));
            uint256 t = tueOpen + 71 minutes;
            _print(t, P);
            _unpriced(o, StockOracle.RiseNotHeld.selector);
            vm.warp(t + 149);
            _unpriced(o, StockOracle.RiseNotHeld.selector);
            vm.warp(t + 150);
            assertEq(_priced(o), uint256(P), string.concat(nm, ": the recovery priced once held"));
        }
        assertGt(seen, 0, "no market with a held region");
    }

    // ------------------------------------------------------------------ X4: a glitch high round during a held crash

    /// FUZZ X4: a crash held at x, one wrong round w (any value from x to MAX_ANSWER) standing d < 150 s, then corrected to x:
    /// at every 7 s of the episode and after it, never priced above x when w is at or above the line (RiseNotHeld while it
    /// stands); under the line it prices max(M, w) = w at once (C4: unchanged, bounded by StocksConfigRules R3).
    function testFuzz_X4_glitchHighRoundInAHeldCrashNeverInflates(uint256 x, uint256 w, uint256 d) public {
        x = bound(x, HARD, LINE - 1);
        w = bound(w, x, MAX_ANSWER);
        d = bound(d, 1, 149);
        _print(tueOpen + 60 minutes, int256(x));
        uint256 t = tueOpen + 70 minutes;
        _print(t, int256(w));
        for (uint256 s = t; s < t + d; s += 7) {
            vm.warp(s);
            (bool ok, uint256 v, bytes4 why) = _try(cR);
            if (w >= LINE) {
                assertFalse(ok, "X4: a wrong round across the line priced");
                assertEq(why, StockOracle.RiseNotHeld.selector);
            } else {
                assertTrue(ok);
                assertEq(v, w, "C4: under the line max(M, answer)");
            }
        }
        _print(t + d, int256(x));
        vm.warp(t + d + 1);
        assertEq(_priced(cR), x, "corrected: the crash level");
        vm.warp(t + 10 minutes);
        assertEq(_priced(cR), x);
    }

    /// FUZZ X7 (C13 "a crash it keeps unliquidated"): after a held crash the answer flickers between a level x under the line
    /// and y at or above it, each stay 1-200 s, for 30 min. An answer under the line is unpriced only by DropNotHeld (M above
    /// the line: the market mostly above it, no held crash), one above it only by RiseNotHeld (M under it); while the crash
    /// holds (M under the line) every answer under it prices (a crashed position stays liquidatable); and no unpriced stretch
    /// lasts 150 s: a stay on either side that long holds at 3 of the 5 instants and prices, and a shorter one cannot move
    /// M across the line.
    function testFuzz_X7_flickerAcrossTheLineNeverKeepsACrashUnpriced(uint256 seed, uint256 x, uint256 y) public {
        x = bound(x, HARD, LINE - 1);
        y = bound(y, LINE, 120e8);
        _print(tueOpen + 60 minutes, int256(x));
        uint256 t = tueOpen + 70 minutes;
        uint256 end = t + 30 minutes;
        uint256 next = t;
        bool up;
        uint256 i;
        uint256 unpricedSince;
        for (uint256 s = t; s <= end; s += 5) {
            while (next <= s) {
                up = !up;
                feed.pushAt(int256(up ? y : x), next);
                next += 1 + uint256(keccak256(abi.encode(seed, i++))) % 200;
            }
            vm.warp(s);
            (bool ok,, bytes4 why) = _try(cR);
            if (ok) {
                unpricedSince = 0;
            } else {
                assertEq(why, up ? StockOracle.RiseNotHeld.selector : StockOracle.DropNotHeld.selector, "X7: reason");
                if (unpricedSince == 0) unpricedSince = s;
                assertLt(s - unpricedSince, 150, "X7: unpriced for 150 s or more");
            }
        }
    }

    /// Markets with no held region (SOFT == DOWN) are unaffected: M under the line is past DOWN (BelowRange first).
    function test_X6_noHeldRegionUnaffected() public {
        StockOracle.Config memory c = _cfg(false);
        (c.down, c.soft) = (2000, 2000);
        StockOracle o = new StockOracle(c);
        vm.warp(tueOpen + 2 minutes);
        o.checkpoint(_heldId(monClose - 30 minutes));
        _print(tueOpen + 60 minutes, 79e8); // past DOWN: BelowRange
        vm.warp(tueOpen + 70 minutes);
        _unpriced(o, StockOracle.BelowRange.selector);
        _print(tueOpen + 70 minutes, 95e8); // the recovery: M still $79, past DOWN: BelowRange, never RiseNotHeld
        _unpriced(o, StockOracle.BelowRange.selector);
        vm.warp(tueOpen + 70 minutes + 150);
        assertEq(_priced(o), 95e8);
    }
}
