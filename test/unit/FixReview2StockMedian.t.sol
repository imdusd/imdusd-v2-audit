// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StockOracleBase} from "../utils/StockOracleBase.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";

/// REGRESSION, a review before wave 7 (the soft line, doubts 1 and 2) (the review's proof passed before the fix). PROPERTY
/// (the held median): below the soft line the price is the median of the answers held at 5 instants 75 s apart over the last
/// HOLD_DROP (or the latest answer when higher), so
///  - a crash trading around the line prices: one stray round above it held at a minority of the instants does not restart
///    the hold (doubt 1: the code before the fix never priced an hour at $60 with a $66 tick every 4m50s);
///  - in a fall that does not reverse the price is the answer held 150 s ago, not 300 s ago: in the reviewer's steady fall
///    price / latest stays under Morpho's LIF for the market (doubt 2: before the fix 1.227 > 1.15).
/// Market as StockOracleSoftLine: C $100, SOFT 35% ($65), DOWN 60% ($40), CRCL/MSTR numbers (LLTV 38.5%, LIF 1.15).
contract FixReview2StockMedianTest is StockOracleBase {
    StockOracle internal oS;
    uint256 internal constant LIF_BPS = 11_500; // min(1.15, 1 / (1 - 0.3 x (1 - 0.385)))

    function setUp() public {
        _deploy();
        StockOracle.Config memory c = _cfg(false);
        (c.down, c.soft) = (6_000, 3_500);
        oS = new StockOracle(c);
    }

    function _monday() internal {
        _print(friOpen, P);
        _print(friClose - 31 minutes, P);
        _print(friClose - 1 minutes, P);
        vm.warp(friClose + 1);
        uint80 id = feed.latestId();
        while (true) {
            (,,, uint256 at,) = feed.getRoundData(id);
            if (at <= friClose - 30 minutes) break;
            --id;
        }
        oS.checkpoint(id);
        _print(monOpen + 1 minutes, P);
    }

    /// Doubt 1, inverted: an hour at $60 with one $66 round every 4m50s (each standing 10 s). Once the drop has held 150 s
    /// every instant under the line prices, at $60.
    function test_FR2S_flappingAroundTheSoftLinePrices() public {
        _monday();
        uint256 t0 = monOpen + 2 hours;
        uint256 pricedUnder;
        uint256 unpricedLate;
        for (uint256 k; k < 12; ++k) {
            uint256 s = t0 + k * 5 minutes;
            feed.pushAt(60e8, s);
            for (uint256 x = s; x < s + 4 minutes + 50; x += 10) {
                vm.warp(x);
                (bool ok, uint256 v,) = _try(oS);
                if (ok) {
                    ++pricedUnder;
                    assertEq(v, 60e8, "priced at the held answer");
                } else if (x >= t0 + 150) {
                    ++unpricedLate;
                }
            }
            vm.warp(s + 4 minutes + 50);
            feed.pushAt(66e8, s + 4 minutes + 50);
        }
        assertEq(unpricedLate, 0, "a stray round above the line restarted the hold");
        assertGt(pricedUnder, 300, "before the fix: 0");
    }

    /// Doubt 2, inverted: the reviewer's steady fall ($64, -$1 every 30 s). price / latest = 49 / 44 = 1.114 < LIF 1.15
    /// (before the fix: 54 / 44 = 1.227).
    function test_FR2S_steadyFallStaysInsideTheIncentive() public {
        _monday();
        uint256 t0 = monOpen + 2 hours;
        int256 a = 64e8;
        uint256 t = t0;
        feed.pushAt(a, t);
        for (uint256 i; i < 20; ++i) {
            t += 30;
            a -= 1e8;
            feed.pushAt(a, t);
        }
        vm.warp(t);
        uint256 p = _priced(oS);
        assertEq(p, 49e8, "the answer held 150 s ago");
        assertLt(p * 10_000 / uint256(a), LIF_BPS, "price / latest under Morpho's incentive");
    }

    /// FUZZ the bound behind doubt 2: any fall that does not reverse (each round at or below the one before, 5-120 s apart,
    /// any step down to just above DOWN): wherever it prices under the line, the price is exactly the answer held 150 s ago,
    /// never below the latest answer, never at or above the line.
    function testFuzz_FR2S_nonReversingFallPricesAtTheAnswerHeld150sAgo(uint256 seed, uint256 n) public {
        _monday();
        n = bound(n, 3, 40);
        uint256 t = monOpen + 2 hours;
        uint256[] memory ts = new uint256[](n);
        uint256[] memory as_ = new uint256[](n);
        uint256 a = 70e8;
        for (uint256 i; i < n; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            t += 5 + r % 116;
            uint256 step = (r >> 32) % 4e8;
            a = a > 41e8 + step ? a - step : 41e8;
            (ts[i], as_[i]) = (t, a);
        }
        uint256 pushed;
        for (uint256 x = ts[0]; x <= t + 6 minutes; x += 17) {
            for (; pushed < n && ts[pushed] <= x; ++pushed) feed.pushAt(int256(as_[pushed]), ts[pushed]);
            vm.warp(x);
            (bool ok, uint256 v,) = _try(oS);
            uint256 held150 = _heldAt(ts, as_, x - 150);
            uint256 latest = _heldAt(ts, as_, x);
            if (ok && v < 65e8) {
                assertEq(v, held150, "the answer held 150 s ago");
                assertGe(v, latest);
            }
            if (latest < 65e8 && held150 < 65e8) assertTrue(ok, "a drop held 150 s did not price");
        }
    }

    /// The answer held at `x` (the Monday open's $100 before the first fuzzed round).
    function _heldAt(uint256[] memory ts, uint256[] memory as_, uint256 x) internal pure returns (uint256 v) {
        v = uint256(P);
        for (uint256 i; i < ts.length && ts[i] <= x; ++i) v = as_[i];
    }

    /// MEASURE (the reviewer's worst case): 127 rounds inside HOLD_DROP, C stored.
    function test_FR2S_measure_heldBranch127Rounds() public {
        _monday();
        uint256 t0 = monOpen + 2 hours;
        feed.pushAt(60e8, t0);
        for (uint256 i = 1; i < 127; ++i) feed.pushAt(int256(60e8 - int256(i) * 1e6), t0 + 2 * i);
        vm.warp(t0 + 5 minutes + 2);
        uint256 g = gasleft();
        (bool ok,,) = _try(oS);
        g -= gasleft();
        assertTrue(ok, "priced");
        emit log_named_uint("price() gas, 127 rounds in the hold window", g);
    }
}
