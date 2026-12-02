// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StockOracleBase} from "../utils/StockOracleBase.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";

/// A review before wave 7 (Low), fixed: `checkpoint` used to reset the multiplier step base on EVERY call, also a
/// re-checkpoint of the same close (C unchanged), so steps of <= SMALL_STEP chained by re-checkpoints never froze (the
/// review's proof: six +1% steps = 6.15% in one evening, never pending; a stale-leg answer off by all of it priced).
/// Now a checkpoint moves the base only when its close's sample window began after the last recorded change
/// (`syncedAt <= lastClose - CLOSE_WINDOW`; a release, `_clear`, also moves it): a re-checkpoint after a later sync keeps
/// it. Properties:
///  M1 while not frozen: the recorded multiplier is within SMALL_STEP of the step base (sync's rule);
///  M2 while not frozen and a C is stored: the step base is within SMALL_STEP of the multiplier in force at every sample
///     instant of the stored C (equal to it when no change took effect inside the window), so no step chain, re-checkpoint
///     or sync order moves the multiplier more than SMALL_STEP from the base, nor more than 2 x SMALL_STEP from any multiplier
///     the stored C was observed under; past that the market freezes until `release` (continuity) or `forceRelease`.
contract StockOracleW7RecheckpointTest is StockOracleBase {
    uint256 internal constant SMALL = 0.01e18;

    function setUp() public {
        _deploy();
        _print(friOpen, P);
        _print(friClose - 40 minutes, P); // Friday's median close = $100
        _print(monStart + 30 minutes, P);
    }

    function _heldId(uint256 ts) internal view returns (uint80 id) {
        id = feed.latestId();
        while (true) {
            (,,, uint256 at,) = feed.getRoundData(id);
            if (at <= ts) return id;
            --id;
        }
    }

    /// Control (unchanged): one +6% step freezes until release.
    function test_D1_control_oneSixPercentStepFreezes() public {
        _at(monStart + 40 minutes);
        o24.checkpoint(_heldId(friClose - 30 minutes));
        token.scheduleMultiplier(1.06e18, vm.getBlockTimestamp() + 1);
        vm.warp(vm.getBlockTimestamp() + 2);
        o24.sync();
        assertTrue(o24.pendingRelease(), "one 6% step: frozen until release");
    }

    /// REGRESSION (the review's proof, inverted; passed = the defect before the fix): +1% steps chained by re-checkpoints of the
    /// SAME close. The re-checkpoint no longer moves the base, so the second step (2.01% from the base) freezes.
    function test_D1_smallStepsChainedByRecheckpointsFreeze() public {
        uint256 t = monStart + 40 minutes;
        _at(t);
        uint80 first = _heldId(friClose - 30 minutes);
        o24.checkpoint(first);
        uint256 m = 1e18;
        bool froze;
        for (uint256 i; i < 6; ++i) {
            m = m * 101 / 100;
            t += 5 minutes;
            _at(t);
            token.scheduleMultiplier(m, t + 1);
            _at(t + 2);
            o24.sync();
            if (o24.pendingRelease()) {
                froze = true;
                assertEq(i, 1, "the second +1% step (2.01% from the base) freezes");
                break;
            }
            o24.checkpoint(first); // the same close, again
            assertEq(o24.closeAnswer(), 100e8, "C unchanged");
            assertEq(o24.baseMultiplier(), 1e18, "a re-checkpoint of the same close keeps the base");
        }
        assertTrue(froze, "a chain of small steps past SMALL_STEP froze");
        assertTrue(o24.frozen());
        _unpriced(o24, StockOracle.Frozen.selector);
    }

    /// The review's second case: the FIRST checkpoint of a close taken after a sync that landed after the close's window
    /// began keeps the base (C may hold answers from before the change).
    function test_D1_firstCheckpointAfterALateSyncKeepsTheBase() public {
        // Monday: a +1% step synced at 15:50 (inside Monday's sample window 15:30-16:00)
        _print(monOpen + 1 minutes, P);
        _print(monClose - 40 minutes, P);
        _at(monClose - 10 minutes);
        token.scheduleMultiplier(1.01e18, monClose - 10 minutes + 1);
        _at(monClose - 10 minutes + 2);
        o24.sync();
        assertFalse(o24.pendingRelease());
        assertEq(o24.syncedAt(), monClose - 10 minutes + 2);
        _at(monClose + 1 minutes);
        o24.checkpoint(_heldId(monClose - 30 minutes));
        assertEq(o24.closeTime(), monClose, "a new close is stored");
        assertEq(o24.baseMultiplier(), 1e18, "its window overlaps the change: the base stays");
        // a second +1% (2.01% from the base) freezes
        token.scheduleMultiplier(1.0201e18, vm.getBlockTimestamp() + 1);
        _at(vm.getBlockTimestamp() + 2);
        o24.sync();
        assertTrue(o24.pendingRelease(), "measured from the kept base");
    }

    /// A new close whose window began after the last change moves the base (the designed reset, unchanged).
    function test_D1_newCleanCloseMovesTheBase() public {
        _at(monOpen + 10 minutes);
        token.scheduleMultiplier(1.01e18, monOpen + 10 minutes + 1);
        _at(monOpen + 10 minutes + 2);
        o24.sync();
        _print(monOpen + 20 minutes, P);
        _print(monClose - 40 minutes, P);
        _at(monClose + 1 minutes);
        o24.checkpoint(_heldId(monClose - 30 minutes));
        assertEq(o24.baseMultiplier(), 1.01e18, "a clean new close: base = the recorded multiplier");
        token.scheduleMultiplier(1.0201e18, vm.getBlockTimestamp() + 1);
        _at(vm.getBlockTimestamp() + 2);
        o24.sync();
        assertFalse(o24.pendingRelease(), "1% from the new base");
    }

    // ------------------------------------------------------------------ M1 / M2 fuzzed over op orders and times

    uint256[] internal effT; // when each multiplier took effect
    uint256[] internal effM;

    function _mAt(uint256 x) internal view returns (uint256 m) {
        m = 1e18;
        for (uint256 i; i < effT.length; ++i) if (effT[i] <= x) m = effM[i];
    }

    function _step(uint256 a, uint256 b) internal pure returns (uint256) {
        return ((a > b ? a - b : b - a) * 1e18 + b - 1) / b; // as sync: rounded up, from b
    }

    /// FUZZ: up to 40 ops over Monday-Tuesday (two more closes): schedule a step of 0.5-1% (mostly up), sync, checkpoint the last
    /// close (again or new), or let time pass; prints keep every close window held. M1 and M2 after every op while not frozen.
    function testFuzz_D1_M1_M2_stepBaseUnderEveryOrder(uint256 seed, uint8 n) public {
        uint256[4] memory prints = [monOpen + 1 minutes, monClose - 40 minutes, tueOpen + 1 minutes, tueClose - 40 minutes];
        uint256 next;
        uint256 t = monStart + 40 minutes;
        _at(t);
        o24.checkpoint(_heldId(friClose - 30 minutes));
        uint256 m = 1e18;
        uint256 ops = bound(n, 1, 40);
        for (uint256 i; i < ops; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            t += 1 + (r >> 16) % 90 minutes;
            if (t > wedStart) break;
            for (; next < 4 && prints[next] <= t; ++next) feed.pushAt(P, prints[next]);
            _at(t);
            uint256 op = r % 4;
            if (op == 0 && !o24.frozen()) {
                uint256 d = SMALL / 2 + (r >> 64) % (SMALL / 2 + 1); // 0.5% to 1%: two steps may pass SMALL_STEP together
                m = (r >> 128) % 4 != 0 ? m + m * d / 1e18 : m - m * d / 1e18;
                token.scheduleMultiplier(m, t + 1);
                effT.push(t + 1);
                effM.push(m);
                t += 2;
                _at(t);
            } else if (op == 1) {
                try o24.sync() {} catch {}
            } else if (op == 2) {
                uint64 lc = cal.lastClose(t);
                try o24.checkpoint(_heldId(lc - 30 minutes)) {} catch {}
            }
            if (o24.pendingRelease()) return; // a freeze: the release path (continuity / 48 h) is O8c's
            if (o24.frozen()) continue; // scheduled or unsynced: unpriced
            uint256 base = o24.baseMultiplier();
            assertLe(_step(o24.seenMultiplier(), base), SMALL, "M1: recorded multiplier past SMALL_STEP from the base");
            uint256 ct = o24.closeTime();
            for (uint256 k; k < 7; ++k) {
                uint256 u = _mAt(ct - k * 5 minutes);
                assertLe(_step(u, base), SMALL, "M2: the base past SMALL_STEP from a multiplier C was observed under");
            }
        }
    }
}
