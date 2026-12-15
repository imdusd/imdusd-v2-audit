// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {StockOracleBase} from "../utils/StockOracleBase.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";

/// @notice Goal audit 2 fixes, stock oracle.
///
/// SO-1 PROPERTY (P1 of the stock-oracle sheet, for every multiplier route): whenever `price()` returns v, the latest round
/// was printed after the token's LATEST multiplier change, so v = min(a0, a1) <= a0 = the token's value under the current
/// multiplier. Routes that write the multiplier state, each driven below in random order with feed prints in the live unit,
/// syncs by anyone (or none) and time:
///   token  W1 updateMultiplier(m, at) that takes effect (at >= now), W2 the same overwriting a change still pending,
///          W3 updateMultiplier(m) (at once, effectiveAt = now), W4 a schedule back to the old value while a change is live
///          (the SO-1 shape: sync was refused while it stood), W5 a same-value schedule (settled, effectiveAt still to come),
///          W6 a change before the oracle was deployed, W7 effectiveAt() unreadable (a beacon upgrade);
///   oracle sync (settled: record + step; unsettled: heldAt), forceRelease, constructor.
/// Readers: price (Frozen, NotYet), frozen, sync's step base, forceRelease's settled check, the keeper's syncStep
/// (lib/oracles.mjs: syncs every pass while a change is pending), Morpho's borrow/liquidate through price.
/// Each regression below fails on 619ffff (SO-1 proofs: 20000000000 > 10000000000); the property fuzz fails there too.
///
/// SO-3 PROPERTY: `sync` releases a step iff its exact ratio ceil(|m - base| x 1e18 / base) <= SMALL_STEP, at any base.
contract Goal2StockOracleTest is StockOracleBase {
    function setUp() public {
        _deploy();
    }

    // ================================================================ SO-1 regressions (the three delivered proofs)

    /// stock-oracle-order F1 (SOO-1): 2x takes effect and the return is scheduled in the same block.
    function test_SO1_order_unrecordedReversalNeverPricesOtherUnitRounds() public {
        _print(monOpen + 1 minutes, P);
        _print(monOpen + 2 minutes, P);
        assertEq(_priced(o), uint256(P));
        _at(monOpen + 10 minutes);
        token.updateMultiplier(2e18, vm.getBlockTimestamp());
        token.updateMultiplier(1e18, vm.getBlockTimestamp() + 20 minutes);
        vm.prank(stranger);
        o.sync(); // never a revert while the return is pending: it records the time it saw it pending
        assertEq(o.heldAt(), vm.getBlockTimestamp());
        _unpriced(o, StockOracle.Frozen.selector);
        _print(monOpen + 12 minutes, 2 * P);
        _print(monOpen + 14 minutes, 2 * P);
        _at(monOpen + 30 minutes);
        assertEq(token.uiMultiplier(), 1e18);
        vm.prank(stranger);
        o.sync();
        assertFalse(o.frozen());
        _unpriced(o, StockOracle.NotYet.selector); // the B-unit rounds predate the return (effectiveAt)
        _print(monOpen + 31 minutes, P);
        _unpriced(o, StockOracle.Jump.selector); // the round before it is in B units: 2x apart
        _print(monOpen + 32 minutes, P);
        assertLe(_priced(o), uint256(P), "P1: never above the value under the current multiplier");
    }

    /// stock-oracle-econ F1 (SOE-1): the return scheduled one block later, 1 h out.
    function test_SO1_econ_unsyncedReversalNeverPricesForeignUnitRound() public {
        _print(monOpen + 1 minutes, P);
        _print(monOpen + 2 minutes, P);
        _at(monOpen + 10 minutes);
        token.updateMultiplier(2e18, monOpen + 10 minutes);
        assertTrue(o.frozen());
        vm.roll(block.number + 1);
        _at(monOpen + 10 minutes + 12);
        token.updateMultiplier(1e18, monOpen + 70 minutes);
        vm.prank(stranger);
        (bool okSync,) = address(o).call(abi.encodeCall(StockOracle.sync, ()));
        assertTrue(okSync, "sync never reverts while the correction is scheduled");
        _print(monOpen + 20 minutes, 2 * P);
        _print(monOpen + 50 minutes, 2 * P + 1e8);
        _at(monOpen + 70 minutes);
        o.sync();
        assertFalse(o.frozen());
        _unpriced(o, StockOracle.NotYet.selector);
        assertGt(o.heldAt(), 0);
    }

    /// stock-oracle-math C1 (SOM-1): a change and its reversal at once, nobody syncs in between (no keeper needed).
    function test_SO1_math_changeAndBackNoSyncNeverPricesForeignUnitRounds() public {
        _print(monOpen + 1 minutes, P);
        _print(monOpen + 2 minutes, P);
        _at(monOpen + 10 minutes);
        token.updateMultiplier(2e18); // 2-for-1 at once
        _print(monOpen + 20 minutes, 2 * P);
        _print(monOpen + 21 minutes, 2 * P);
        _at(monOpen + 30 minutes);
        token.updateMultiplier(1e18); // reverted at once; nobody synced
        assertFalse(o.frozen());
        _unpriced(o, StockOracle.NotYet.selector);
        assertEq(o.syncedAt(), 0);
        assertEq(o.heldAt(), 0);
    }

    // ================================================================ SO-1 routes one by one

    /// W5: a same-value schedule reads settled but its effectiveAt is still to come: frozen, and nothing printed before it
    /// prices afterwards (the earlier effectiveAt it overwrote may have been a real change: SO-1 W3 + W5).
    function test_SO1_W5_sameValueScheduleFreezesUntilItPasses() public {
        _print(monOpen + 1 minutes, P);
        _print(monOpen + 2 minutes, P);
        _at(monOpen + 10 minutes);
        token.updateMultiplier(1e18, vm.getBlockTimestamp() + 10 minutes);
        assertEq(token.uiMultiplier(), token.newUIMultiplier());
        assertTrue(o.frozen());
        o.sync();
        assertEq(o.heldAt(), vm.getBlockTimestamp(), "recorded as pending");
        _at(monOpen + 20 minutes);
        assertFalse(o.frozen());
        _unpriced(o, StockOracle.NotYet.selector);
        _print(monOpen + 21 minutes, P);
        assertEq(_priced(o), uint256(P));
    }

    /// W6: a change that took effect just before the oracle was deployed: rounds printed before it never price.
    function test_SO1_W6_changeBeforeDeployment() public {
        _print(monOpen + 1 minutes, P);
        _print(monOpen + 2 minutes, P);
        _at(monOpen + 10 minutes);
        token.updateMultiplier(2e18);
        StockOracle x = new StockOracle(_cfg(false));
        assertEq(x.seenMultiplier(), 2e18);
        assertFalse(x.frozen());
        _unpriced(x, StockOracle.NotYet.selector);
        _print(monOpen + 11 minutes, 2 * P);
        _print(monOpen + 12 minutes, 2 * P);
        assertEq(_priced(x), 2 * uint256(P));
    }

    /// W7: an unreadable effectiveAt (the issuer upgrades the token away from it) FAILS CLOSED since wave 8b L2 (it was "not a
    /// freeze by itself", and an unsynced A -> B -> A then let B-unit rounds price): the market reads frozen, `sync` records
    /// only `heldAt`, and nothing prices until the getter answers and the feed prints after the latest change.
    function test_SO1_W7_unreadableEffectiveAtFailsClosed() public {
        _print(monOpen + 1 minutes, P);
        _print(monOpen + 2 minutes, P);
        _at(monOpen + 10 minutes);
        vm.mockCallRevert(address(token), abi.encodeWithSignature("effectiveAt()"), "upgraded away");
        _unpriced(o, StockOracle.Frozen.selector);
        token.updateMultiplier(2e18, vm.getBlockTimestamp());
        token.updateMultiplier(1e18, vm.getBlockTimestamp() + 20 minutes);
        _print(monOpen + 12 minutes, 2 * P);
        _print(monOpen + 14 minutes, 2 * P);
        _at(monOpen + 29 minutes);
        o.sync(); // the keeper, while frozen: records heldAt only
        assertEq(o.heldAt(), vm.getBlockTimestamp());
        _at(monOpen + 30 minutes);
        o.sync();
        _unpriced(o, StockOracle.Frozen.selector);
        vm.clearMockedCalls();
        o.sync();
        _unpriced(o, StockOracle.NotYet.selector);
        _print(monOpen + 31 minutes, P);
        _print(monOpen + 32 minutes, P);
        assertEq(_priced(o), uint256(P));
    }

    // ================================================================ SO-1 property over orderings

    /// The property over random orderings of every token route (W1-W5), prints in the live unit, syncs by anyone or none,
    /// the governor's force and time, checked after EVERY step. `keeper`: sync every step while frozen. `blind`: effectiveAt
    /// unreadable (W7), then only with the keeper (the fallback's stated condition).
    /// forge-config: default.fuzz.runs = 1024
    function testFuzz_SO1_neverPricesARoundOlderThanTheLatestChange(uint256 seed, bool keeper, bool blind) public {
        if (blind) keeper = true;
        if (blind) vm.mockCallRevert(address(token), abi.encodeWithSignature("effectiveAt()"), "upgraded away");
        _print(monOpen + 1 minutes, P);
        _print(monOpen + 2 minutes, P);
        _at(monOpen + 3 minutes);
        uint256[5] memory mults = [uint256(1e18), 2e18, 1.002e18, 0.5e18, 1.0005e18];
        uint256 due; // the token's effectiveAt, tracked here (the blind run cannot read it)
        for (uint256 i; i < 40; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 act = r % 9; // 8 also drives the issuer correction below
            uint256 m = mults[(r >> 8) % 5];
            uint256 now_ = vm.getBlockTimestamp();
            if (act == 0) {
                due = now_ + [uint256(0), 1, 10 minutes, 1 hours][(r >> 16) % 4];
                token.updateMultiplier(m, due); // W1/W2/W4
            } else if (act == 1) {
                due = now_;
                token.updateMultiplier(m); // W3
            } else if (act == 2) {
                due = now_ + 1 + (r >> 16) % 1 hours;
                token.updateMultiplier(token.uiMultiplier(), due); // W5
            }
            else if (act == 3 || act == 4) feed.pushAt(int256(uint256(P) * token.uiMultiplier() / 1e18), now_); // a round, live unit
            else if (act == 5) _at(now_ + 1 + (r >> 16) % 40 minutes);
            else if (act == 6) {
                vm.prank(stranger);
                try o.sync() {} catch {} // never reverts on this code (regressions above); the property is the price's
            } else if (act == 7) {
                _fz = o.freezeId();
                vm.prank(governor);
                try o.proposeForce(_fz) {} catch {}
            } else {
                _fz = o.freezeId();
                vm.prank(governor);
                try o.forceRelease(_fz) {} catch {}
            }
            if (act == 8 && due > now_) {
                // the SO-1 shape: the pending change takes effect and, in the same block (before any keeper's sync), the
                // issuer schedules the return; the keeper syncs only after the issuer's transaction
                uint256 back = token.uiMultiplier();
                _at(due);
                due = due + 1 + (r >> 24) % 30 minutes;
                token.updateMultiplier(back, due);
            }
            if (keeper && o.frozen()) try o.sync() {} catch {} // never reverts on this code
            _check(o);
        }
        vm.clearMockedCalls();
    }

    /// P1 at this instant: a priced value is never above P x the live multiplier (every round is printed in the live unit).
    function _check(StockOracle x) internal view {
        (bool ok, uint256 v,) = _try(x);
        if (ok) assertLe(v, uint256(P) * token.uiMultiplier() / 1e18, "SO-1 P1: priced above the value under the current multiplier");
    }

    /// syncedAt still bounds the price after a recorded change: the DON's own lag (rounds printed after the change takes
    /// effect, still in the old unit, before anyone syncs) is refused until a round after the sync (SMF-1, kept).
    function test_SO1_syncedAtStillBoundsALaggingDon() public {
        _print(monOpen + 1 minutes, P);
        _print(monOpen + 2 minutes, P);
        _at(monOpen + 10 minutes);
        token.updateMultiplier(1.005e18); // a small step, effective now
        _print(monOpen + 11 minutes, P); // the DON lags: old unit
        _print(monOpen + 12 minutes, P);
        _at(monOpen + 15 minutes);
        o.sync();
        assertFalse(o.pendingRelease());
        _unpriced(o, StockOracle.NotYet.selector);
    }

    // ================================================================ SO-3

    /// The rounding at the limit: a ratio just above SMALL_STEP (1e16 + 0.99 wei) is a large step (floor would release it).
    function test_SO3_ratioRoundedUpAtTheLimit() public {
        uint256 base = 1e18 + 1;
        token.updateMultiplier(base);
        StockOracle x = new StockOracle(_cfg(false));
        token.updateMultiplier(base + 1e16 + 1);
        x.sync();
        assertTrue(x.pendingRelease(), "1e16 + 0.99 wei of ratio is over SMALL_STEP 1e16");
    }

    /// The delivered proof (stock-oracle-math C3): a 0.5% step at base 1e70 is released by sync.
    function test_SO3_smallStepAtALargeBaseIsReleased() public {
        token.updateMultiplier(1e70);
        StockOracle x = new StockOracle(_cfg(false));
        token.updateMultiplier(1e70 + 5e67);
        x.sync();
        assertFalse(x.pendingRelease(), "0.5% step <= SMALL_STEP 1% is released by sync");
    }

    /// The property at every base: released iff the exact ratio (rounded up) <= SMALL_STEP; never a revert.
    function testFuzz_SO3_stepIsTheExactRatioAtAnyBase(uint256 base, uint256 stepBps, bool up) public {
        base = bound(base, 1, type(uint256).max / 2);
        stepBps = bound(stepBps, 0, 300); // 0% .. 3% (SMALL_STEP 1%)
        uint256 diff = Math.mulDiv(base, stepBps, 10_000);
        uint256 m = up ? base + diff : base - diff;
        vm.assume(m != 0 && m != base);
        token.updateMultiplier(base);
        StockOracle x = new StockOracle(_cfg(false));
        token.updateMultiplier(m);
        x.sync();
        uint256 d = m > base ? m - base : base - m;
        bool small = Math.mulDiv(d, 1e18, base, Math.Rounding.Ceil) <= 0.01e18;
        assertEq(x.pendingRelease(), !small, "released iff the exact ratio <= SMALL_STEP");
    }

    /// Saturation stays only where the ratio itself is out of range (a tiny base): a freeze, never a revert.
    function test_SO3_hugeRatioSaturatesToAFreeze() public {
        token.updateMultiplier(1);
        StockOracle x = new StockOracle(_cfg(false));
        token.updateMultiplier(type(uint256).max);
        x.sync();
        assertTrue(x.pendingRelease());
    }
}
