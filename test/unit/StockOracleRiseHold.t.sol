// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StockOracleBase} from "../utils/StockOracleBase.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";
import {StocksConfig} from "../../script/DeployConfig.sol";

/// The rise rule (a review before wave 7, C12): in session a price above the held median counts
/// only once held. M = the median of the answers held at the 5 instants 75 s apart ending now (the soft line's samples,
/// the held median); above the soft line price = min(latest, M, C x (1 + UP)); under it max(M, latest) once M is under it
/// (unchanged). The rule applies at EVERY level above the soft line, not only above C or a higher line: a wrong high round
/// anywhere above the honest held level would otherwise price (W2: one $125 round during a crash held at $50 priced $120).
/// Properties (each fuzzed against an independent model of the honest path):
///  H1 wrong rounds (any value up to MAX_ANSWER) held at a minority (<= 2) of the 5 instants never raise the price above the
///     highest honest answer held at those instants (the honest price at most HOLD_DROP = 300 s ago), nor above the honest
///     latest answer when the latest round is honest; on a flat honest path (a held crash: W2) never above it. Residual: in a
///     real fall a wrong high round standing at the 2 newest instants prices the highest honest answer of the window (up to
///     a(now - 300 s) for < 150 s), where the code before the rise rule priced min(wrong, C x (1 + UP));
///  H2 a real rise standing from t prices (min(level, cap)) from exactly t + 2 x DROP_STEP, the held level until then;
///  H3 the down side is unchanged: above the soft line a fall prices at once; under it the held-median rule;
///  H4 off-session (24-hour markets) unchanged: min(H, C) within BOUND;
///  H5 per market (StocksConfig): one wrong high round in a held crash prices nothing above the crash (RiseNotHeld where
///     the crash is under the soft line: the recovery rule); a real rally prices after 150 s;
///  H7 at every level: a wrong round below C during a held crash is not priced either (a hold only above C is not sound).
contract StockOracleRiseHoldTest is StockOracleBase {
    uint256 internal constant STEP = 75;

    // honest path (time, answer) and the rounds actually printed (wrong rounds overlaid)
    uint256[] internal hT;
    uint256[] internal hA;

    function setUp() public {
        _deploy();
    }

    function _monday() internal {
        _print(friOpen, P);
        _print(friClose - 40 minutes, P);
        vm.warp(friClose + 1);
        o24.checkpoint(_heldId(friClose - 30 minutes));
        oReg.checkpoint(_heldId(friClose - 30 minutes));
    }

    function _heldId(uint256 ts) internal view returns (uint80 id) {
        id = feed.latestId();
        while (true) {
            (,,, uint256 at,) = feed.getRoundData(id);
            if (at <= ts) return id;
            --id;
        }
    }

    function _honestAt(uint256 x) internal view returns (uint256) {
        uint256 i = hT.length;
        while (i > 0 && hT[i - 1] > x) --i;
        return i == 0 ? uint256(P) : hA[i - 1];
    }

    // ------------------------------------------------------------------ W2 regression (the review's proof, inverted)

    /// REGRESSION: test_W2_oneHighRoundPricesAtOnceDuringAHeldCrash priced $120 before the fix.
    /// CRCL bands (regular hours, UP 20%, SOFT 35%, DOWN 60%): real crash to $50 held, one $125 round 10 s later: never priced
    /// above the crash. The rise rule priced the held $50; the recovery rule (the round crosses the soft line while M is under it)
    /// leaves it unpriced (RiseNotHeld) until the correction, then $50 again.
    function test_W2_oneHighRoundDuringAHeldCrashDoesNotPrice() public {
        StockOracle.Config memory c = _cfg(false);
        c.down = 6000;
        c.soft = 3500;
        StockOracle crcl = new StockOracle(c);
        _print(monOpen + 1 minutes, P);
        _print(monClose - 40 minutes, P);
        vm.warp(monClose + 1);
        crcl.checkpoint(_heldId(monClose - 30 minutes)); // C = $100
        _print(tueOpen + 1 minutes, P);
        _print(tueOpen + 60 minutes, 50e8); // a real -50% crash, held
        vm.warp(tueOpen + 70 minutes);
        assertEq(_priced(crcl), 50e8, "the held crash prices");
        _print(tueOpen + 70 minutes + 10, 125e8); // one wrong high round
        _unpriced(crcl, StockOracle.RiseNotHeld.selector); // was $120 at once (before the fix), $50 under the rise rule
        vm.warp(tueOpen + 70 minutes + 149);
        _unpriced(crcl, StockOracle.RiseNotHeld.selector); // held at 2 of 5 instants: never priced up
        _print(tueOpen + 70 minutes + 140, 50e8); // corrected 130 s later
        vm.warp(tueOpen + 75 minutes);
        assertEq(_priced(crcl), 50e8);
        // the rise rule above the line: a recovery to $70 held, then one wrong $125 round: the held $70, not $120
        _print(tueOpen + 80 minutes, 70e8);
        vm.warp(tueOpen + 80 minutes + 150);
        assertEq(_priced(crcl), 70e8, "the recovery held");
        _print(tueOpen + 80 minutes + 160, 125e8);
        assertEq(_priced(crcl), 70e8, "one wrong high round above the line: the held median (was $120 at once)");
        vm.warp(tueOpen + 80 minutes + 160 + 149);
        assertEq(_priced(crcl), 70e8, "held at 2 of 5 instants: still the median");
    }

    // ------------------------------------------------------------------ H1: wrong high rounds, any placement

    /// FUZZ H1: an honest path of up to 10 rounds (each within +-15% of $100, never under the soft line) over 20 min of
    /// Tuesday's session, with up to 2 wrong rounds (any value up to MAX_ANSWER) each standing under 150 s and more than
    /// 5 min apart (so at most 2 of any 5 instants 75 s apart are wrong). At sampled instants the price is never above the highest
    /// honest answer held at the 5 instants, never above the honest latest when the latest round is honest, and equal to
    /// the honest level (capped) on a path flat over the window.
    function testFuzz_H1_wrongHighRoundsNeverPriceAboveTheHonestHeldLevel(uint256 seed, uint256 nHonest, uint256 nWrong)
        public
    {
        _monday();
        nHonest = bound(nHonest, 0, 10);
        nWrong = bound(nWrong, 0, 2);
        uint256 t0 = tueOpen + 30 minutes;
        _print(tueOpen + 1 minutes, P);
        hT.push(tueOpen + 1 minutes);
        hA.push(uint256(P));
        uint256 t = t0;
        for (uint256 i; i < nHonest; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, "h", i)));
            t += 1 + r % 3 minutes;
            hT.push(t);
            hA.push(85e8 + (r >> 64) % 30e8);
        }
        uint256 end = t + 8 minutes > t0 + 20 minutes ? t + 8 minutes : t0 + 20 minutes;
        // the wrong episodes: [w, w + d) with d < 150 s, more than HOLD_DROP apart
        uint256[2] memory wS;
        uint256[2] memory wE;
        uint256[2] memory wV;
        for (uint256 i; i < nWrong; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, "w", i)));
            wS[i] = t0 + i * 10 minutes + r % 4 minutes;
            wE[i] = wS[i] + 1 + (r >> 32) % 148;
            wV[i] = uint256(P) + 1 + (r >> 64) % (MAX_ANSWER - uint256(P));
        }
        // print in time order: honest rounds, each wrong round at its start, the honest value back at its end
        uint256 hi;
        uint256[2] memory wDone; // 1 = printed the wrong round, 2 = printed the correction
        for (uint256 x = t0; x <= end; ++x) {
            bool any;
            for (; hi < hT.length && hT[hi] <= x; ++hi) {
                if (hT[hi] < t0) continue;
                feed.pushAt(int256(hA[hi]), hT[hi]);
                any = true;
            }
            for (uint256 i; i < nWrong; ++i) {
                if (wDone[i] == 0 && wS[i] == x) {
                    if (vm.getBlockTimestamp() < x) vm.warp(x);
                    feed.pushAt(int256(wV[i]), x);
                    wDone[i] = 1;
                    any = true;
                } else if (wDone[i] == 1 && wE[i] == x) {
                    if (vm.getBlockTimestamp() < x) vm.warp(x);
                    feed.pushAt(int256(_honestAt(x)), x);
                    wDone[i] = 2;
                    any = true;
                }
            }
            if (!any && x % 23 != 0) continue;
            vm.warp(x);
            _checkH1(x, wS, wE, nWrong);
        }
    }

    function _wrongAt(uint256 s, uint256[2] memory wS, uint256[2] memory wE, uint256 nWrong) internal pure returns (bool) {
        for (uint256 i; i < nWrong; ++i) if (s >= wS[i] && s < wE[i]) return true;
        return false;
    }

    function _checkH1(uint256 x, uint256[2] memory wS, uint256[2] memory wE, uint256 nWrong) internal view {
        (bool ok, uint256 v,) = _try(oReg);
        if (!ok) return;
        uint256 maxH;
        uint256[5] memory h;
        uint256 wrongs;
        bool flat = true;
        for (uint256 k; k < 5; ++k) {
            uint256 s = x - k * STEP;
            h[k] = _honestAt(s);
            if (h[k] > maxH) maxH = h[k];
            if (_wrongAt(s, wS, wE, nWrong)) ++wrongs;
            if (k > 0 && h[k] != h[0]) flat = false;
        }
        assertLe(wrongs, 2, "harness: a minority of wrong instants");
        assertLe(v, maxH, "H1: above every honest answer held over the last 5 min");
        if (!_wrongAt(x, wS, wE, nWrong)) assertLe(v, _honestAt(x), "H1: above the honest latest answer");
        uint256 cap = uint256(P) * 12 / 10;
        if (flat) assertEq(v, h[0] < cap ? h[0] : cap, "H1: a flat honest path prices its level");
    }

    // ------------------------------------------------------------------ H2: a real rise prices within the hold

    /// FUZZ H2: a real rise from $100 to L (up to 3x C) at t, re-printed every r seconds: the held $100 until t + 150 s, then
    /// min(L, C x 1.2), on both oracles in session.
    function testFuzz_H2_realRisePricesFromTwoSteps(uint256 level, uint256 r, uint256 dt) public {
        _monday();
        level = bound(level, uint256(P) + 1, 3 * uint256(P));
        r = bound(r, 5, 2 minutes);
        dt = bound(dt, 6 minutes, 5 hours);
        _print(tueOpen + 1 minutes, P);
        uint256 t = tueOpen + dt;
        uint256 cap = uint256(P) * 12 / 10;
        uint256 want = level < cap ? level : cap;
        uint256 next = t;
        for (uint256 x = t; x <= t + 200; ++x) {
            if (x == next) {
                if (vm.getBlockTimestamp() < x) vm.warp(x);
                feed.pushAt(int256(level), x);
                next += r;
            }
            if (x % 11 != 0 && x != t + 149 && x != t + 150) continue;
            vm.warp(x);
            uint256 v = _priced(oReg);
            assertEq(_priced(o24), v, "the 24-hour market in session: the same rule");
            if (x < t + 150) assertEq(v, uint256(P), "H2: before the rise is held, the held level");
            else assertEq(v, want, "H2: held at 3 of 5 instants: priced, capped");
        }
    }

    // ------------------------------------------------------------------ H3: the down side unchanged

    /// FUZZ H3: above the soft line a fall from a held level prices at once (the latest answer), at any point in the window.
    function testFuzz_H3_fallAboveTheSoftLinePricesAtOnce(uint256 from, uint256 to, uint256 dt) public {
        _monday();
        from = bound(from, 66e8, 140e8);
        to = bound(to, 66e8, from);
        dt = bound(dt, 1, 4 minutes);
        _print(tueOpen + 10 minutes, int256(from)); // held from here
        _print(tueOpen + 16 minutes + dt, int256(to));
        uint256 v = _priced(oReg);
        uint256 cap = uint256(P) * 12 / 10;
        assertEq(v, to < cap ? to : cap, "H3: the latest answer at once (capped)");
    }

    // ------------------------------------------------------------------ H4: off-session unchanged

    function test_H4_offSessionMinOfHeldAndCloseUnchanged() public {
        _monday();
        _print(monOpen + 1 minutes, P);
        _print(monClose - 40 minutes, P);
        _print(monClose + 5 minutes, 108e8); // after the close: a rise is never priced off-session
        vm.warp(tueStart + 20 minutes);
        assertEq(_priced(o24), uint256(P), "min(H, C) = C");
        _print(tueStart + 30 minutes, 95e8);
        vm.warp(tueStart + 30 minutes + HOLD);
        assertEq(_priced(o24), 95e8, "a fall held over HOLD");
    }

    // ------------------------------------------------------------------ H5: every configured market

    /// Per market (StocksConfig's bands, C = $100): a real crash between the soft line and DOWN (or, with no held region, just
    /// above DOWN) held 10 min, then one wrong round at 3x C: never priced above the crash level; then a real rally to C x
    /// (1 + UP / 2) prices from 150 s after it; and, on a 24-hour market, the evening rule is min(H, C).
    function test_H5_everyMarket_oneHighRoundInAHeldCrash_andARealRally() public {
        StocksConfig.Ticker[] memory tk = StocksConfig.tickers();
        for (uint256 i; i < tk.length; ++i) {
            _deploy();
            StockOracle.Config memory c = _cfg(tk[i].hours24);
            (c.hold, c.bound, c.up, c.down, c.soft) = (tk[i].hold, tk[i].bound, tk[i].up, tk[i].down, tk[i].soft);
            StockOracle o = new StockOracle(c);
            string memory n = string(abi.encodePacked(tk[i].name));
            _print(monOpen + 1 minutes, P);
            _print(monClose - 40 minutes, P);
            vm.warp(monClose + 1);
            o.checkpoint(_heldId(monClose - 30 minutes));
            // the crash level: just past the soft line when there is a held region, else just inside DOWN
            uint256 crash = tk[i].soft < tk[i].down
                ? uint256(P) * (10_000 - (tk[i].soft + tk[i].down) / 2) / 10_000
                : uint256(P) * (10_000 - tk[i].down + 10) / 10_000;
            _print(tueOpen + 1 minutes, P);
            _print(tueOpen + 60 minutes, int256(crash));
            vm.warp(tueOpen + 70 minutes);
            assertEq(_priced(o), crash, string.concat(n, ": the held crash prices"));
            _print(tueOpen + 70 minutes + 10, 3 * P);
            // the recovery rule: with a held region the crash is under the soft line, so the wrong round crosses it with M under it:
            // unpriced (RiseNotHeld); with none (SOFT == DOWN) the crash is above the line: the crash level
            bool held = tk[i].soft < tk[i].down;
            if (held) _unpriced(o, StockOracle.RiseNotHeld.selector);
            else assertEq(_priced(o), crash, string.concat(n, ": one wrong high round: the crash level"));
            _print(tueOpen + 70 minutes + 60, int256(crash));
            uint256 rally = uint256(P) * (10_000 + tk[i].up / 2) / 10_000;
            uint256 tr = tueOpen + 80 minutes;
            _print(tr, int256(rally));
            vm.warp(tr + 149);
            if (held) _unpriced(o, StockOracle.RiseNotHeld.selector);
            else assertEq(_priced(o), crash, string.concat(n, ": the rally not yet held"));
            vm.warp(tr + 150);
            assertEq(_priced(o), rally, string.concat(n, ": the rally priced after 150 s"));
            if (tk[i].hours24) {
                _print(tueClose - 40 minutes, P);
                vm.warp(tueClose + 1);
                o.checkpoint(_heldId(tueClose - 30 minutes));
                _print(tueClose + 10 minutes, int256(uint256(P) * (10_000 + tk[i].bound / 2) / 10_000));
                vm.warp(wedStart + 30 minutes);
                assertEq(_priced(o), uint256(P), string.concat(n, ": off-session min(H, C)"));
            }
        }
    }

    // ------------------------------------------------------------------ W1: the off-session worst ratio, every 24-hour market

    /// W1, a review before wave 7 (StocksConfigRules R4 states it, this measures it on the oracle): off session a 24-hour market prices
    /// min(H, C); after a real fall to exactly C x (1 - BOUND) the price stays C for HOLD: price / latest = 1 / (1 - BOUND)
    /// (SPY 1.087 > LIF 1.074), then the latest.
    function test_W1_offSessionWorstRatio_every24HourMarket() public {
        StocksConfig.Ticker[] memory tk = StocksConfig.tickers();
        for (uint256 i; i < tk.length; ++i) {
            if (!tk[i].hours24) continue;
            _deploy();
            StockOracle.Config memory c = _cfg(true);
            (c.hold, c.bound, c.up, c.down, c.soft) = (tk[i].hold, tk[i].bound, tk[i].up, tk[i].down, tk[i].soft);
            StockOracle o = new StockOracle(c);
            string memory n = string(abi.encodePacked(tk[i].name));
            _print(monOpen + 1 minutes, P);
            _print(monClose - 40 minutes, P);
            vm.warp(monClose + 1);
            o.checkpoint(_heldId(monClose - 30 minutes)); // C = $100
            uint256 low = uint256(P) * (10_000 - tk[i].bound) / 10_000;
            _print(tueStart + 30 minutes, int256(low));
            vm.warp(tueStart + 30 minutes + tk[i].hold - 1);
            uint256 v = _priced(o);
            assertEq(v, uint256(P), string.concat(n, ": C for HOLD after the fall"));
            assertEq(v * 1e18 / low, 1e18 * 10_000 / (10_000 - tk[i].bound), string.concat(n, ": price / latest = 1 / (1 - BOUND)"));
            vm.warp(tueStart + 30 minutes + tk[i].hold);
            assertEq(_priced(o), low, string.concat(n, ": then the latest"));
        }
    }

    // ------------------------------------------------------------------ H7: at every level, not only above C

    /// The rule applies at every level above the soft line: a wrong round BELOW C (but above a held crash) is not priced
    /// either. A rule that held only rises above C (or any higher line) would price it: with SPY's bands (LLTV 77%, LIF
    /// 1.074) a crash held at $81 and one $99.9 round lend 0.77 x 99.9 = 76.9 against stock worth 81: 81 / 76.9 = 1.053 < LIF.
    function test_H7_theHoldAppliesBelowCToo() public {
        StockOracle.Config memory c = _cfg(false);
        (c.bound, c.up, c.down, c.soft) = (800, 1000, 2000, 2000); // SPY
        StockOracle spy = new StockOracle(c);
        _print(monOpen + 1 minutes, P);
        _print(monClose - 40 minutes, P);
        vm.warp(monClose + 1);
        spy.checkpoint(_heldId(monClose - 30 minutes));
        _print(tueOpen + 1 minutes, P);
        _print(tueOpen + 30 minutes, 81e8); // a real -19% held
        vm.warp(tueOpen + 40 minutes);
        assertEq(_priced(spy), 81e8);
        _print(tueOpen + 40 minutes + 5, 99.9e8); // one wrong round under C
        assertEq(_priced(spy), 81e8, "below C as above it: not priced until held");
        vm.warp(tueOpen + 40 minutes + 149);
        assertEq(_priced(spy), 81e8);
    }

    // ------------------------------------------------------------------ gas

    function test_H6_gasAboveTheSoftLine() public {
        _monday();
        uint256 t = tueOpen + 2 hours;
        for (uint256 i; i < 12; ++i) _print(t + i * 25, int256(100e8 + i * 1e8)); // 12 rounds inside HOLD_DROP
        vm.warp(t + 5 minutes);
        uint256 g = gasleft();
        uint256 p = oReg.price();
        uint256 used = g - gasleft();
        emit log_named_uint("price() gas, above the soft line, 12 rounds in the window (C stored)", used);
        assertEq(p / SCALE, 106e8, "the median of the 5 held samples");
        vm.warp(t + 2 hours);
        g = gasleft();
        oReg.price();
        emit log_named_uint("price() gas, above the soft line, no round in the window (C stored)", g - gasleft());
        assertLt(used, 200_000, "gas"); // the held branch's bound (StockOracleSoftLine S7)
    }
}
