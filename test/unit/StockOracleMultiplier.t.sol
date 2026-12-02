// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StockOracleBase} from "../utils/StockOracleBase.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";

/// @notice StockOracle, properties O8 (multiplier), O9 (issuer state) and O12 (no owner).
///  O8a from the block a change is scheduled until it is recorded AND released, the oracle is unpriced;
///  O8b a step of at most SMALL_STEP is released by `sync` and misprices by at most the step;
///  O8c a larger step is released only by an answer printed at or after the first regular open that follows it and
///      continuous with the close answer stored before it; never by the first answer after the change alone;
///  O8d the oracle never multiplies by the multiplier;
///  O8e the forced release is the governor's, takes 48 h, and exists only while that freeze stands;
///  O9  any issuer hold, or an unreadable flag, is unpriced;
///  O12 nothing else is governed.
contract StockOracleMultiplierTest is StockOracleBase {
    function setUp() public {
        _deploy();
        _print(friOpen + 1 hours, P);
        _at(friClose);
        o24.checkpoint(feed.latestId());
        oReg.checkpoint(feed.latestId());
    }

    function _schedule(uint256 mult, uint256 lead) internal {
        token.scheduleMultiplier(mult, vm.getBlockTimestamp() + lead);
    }

    // ================================================================== O8a / O8b / O8d: a dividend step

    function test_O8_dividendStep_frozenFromScheduleToSync_thenPricedUnchanged() public {
        _at(monOpen + 10 minutes);
        assertEq(_priced(oReg), uint256(P));
        _schedule(1.002267e18, 563); // SGOV's November step, scheduled 9.5 minutes ahead
        _unpriced(oReg, StockOracle.Frozen.selector); // from the block it is scheduled
        _unpriced(o24, StockOracle.Frozen.selector);
        vm.expectRevert(StockOracle.MultiplierPending.selector);
        oReg.sync(); // not yet in effect
        uint80 latest = feed.latestId();
        vm.expectRevert(StockOracle.Frozen.selector);
        oReg.checkpoint(latest);
        _at(monOpen + 10 minutes + 563);
        assertEq(token.uiMultiplier(), 1.002267e18);
        _unpriced(oReg, StockOracle.Frozen.selector); // in effect, not recorded
        vm.prank(stranger);
        oReg.sync();
        assertFalse(oReg.pendingRelease(), "a small step is released by sync");
        assertEq(oReg.seenMultiplier(), 1.002267e18);
        assertEq(_priced(oReg), uint256(P), "O8d: the feed answer, never multiplied by the multiplier");
        _unpriced(o24, StockOracle.Frozen.selector); // each oracle records it for itself
        o24.sync();
        assertEq(_priced(o24), uint256(P));
        o24.sync(); // idempotent
        assertEq(o24.freezeId(), 0);
    }

    /// O8b: the error of a small step is the step: the price is the feed's, which is within the step of the true value
    /// whichever leg the feed has caught up with.
    function testFuzz_O8_smallStepMispricesByAtMostTheStep(uint256 step, bool feedCaughtUp) public {
        step = bound(step, 1, 0.01e18);
        _at(monOpen + 10 minutes);
        _schedule(1e18 + step, 0);
        oReg.sync();
        assertFalse(oReg.pendingRelease());
        uint256 truth = uint256(P) * (1e18 + step) / 1e18; // the token is now worth the old price x the new multiplier
        if (feedCaughtUp) {
            _print(monOpen + 11 minutes, int256(truth));
            _at(monOpen + 16 minutes); // the open rule: the first in-session round holds every sample instant
        }
        uint256 v = _priced(oReg);
        assertLe((truth > v ? truth - v : v - truth) * 1e18, step * v + 1e18, "within the step of the true value");
    }

    function test_O8_stepJustAboveSmallIsStrict() public {
        _at(monOpen + 10 minutes);
        _schedule(1.01e18 + 1, 0);
        oReg.sync();
        assertTrue(oReg.pendingRelease());
        _unpriced(oReg, StockOracle.Frozen.selector);
    }

    /// Small steps are measured from the multiplier at the last checkpoint: they cannot add up past SMALL_STEP unseen.
    function test_O8_smallStepsAccumulateUntilACheckpoint() public {
        _at(monOpen + 10 minutes);
        _schedule(1.006e18, 0);
        oReg.sync();
        assertFalse(oReg.pendingRelease());
        _schedule(1.012e18, 0); // +0.6% again: 1.2% since the last checkpoint
        oReg.sync();
        assertTrue(oReg.pendingRelease(), "1.2% since the stored close: the strict rule");
        // o24 checkpoints in between (Monday's close), so each step is small for it
        o24.sync();
        assertTrue(o24.pendingRelease());
    }

    function test_O8_checkpointResetsTheBase() public {
        _at(monOpen + 10 minutes);
        _schedule(1.006e18, 0);
        o24.sync();
        _at(monClose);
        o24.checkpoint(feed.latestId());
        assertEq(o24.baseMultiplier(), 1.006e18);
        _schedule(1.012e18, 0);
        o24.sync();
        assertFalse(o24.pendingRelease(), "0.6% since the last stored close");
    }

    // ================================================================== O8c: a split

    function _split10() internal {
        // Saturday: a 10-for-1 split takes effect; the token price must stay $100 (price/10 x multiplier 10)
        _at(friEnd + 10 hours);
        _schedule(10e18, 600);
        _unpriced(o24, StockOracle.Frozen.selector);
        _at(friEnd + 11 hours);
        vm.prank(stranger);
        o24.sync();
    }

    function test_O8_split_releasedOnlyByAContinuousAnswerAfterTheNextOpen() public {
        _split10();
        assertTrue(o24.pendingRelease());
        assertEq(o24.preClose(), uint256(P), "the close answer stored before the change");
        assertEq(o24.releaseFrom(), monOpen, "the first regular open after the change");
        assertEq(o24.band(), 0.1e18, "min(BOUND, 40% of the step)");
        // the first answer after the change is correct and continuous, but printed before the open: no release
        _print(monStart + 5 minutes, P);
        vm.expectRevert(StockOracle.TooEarly.selector);
        o24.release();
        _at(monStart + 30 minutes);
        _unpriced(o24, StockOracle.Frozen.selector);
        // at the open the feed prints with one leg stale: the old share price x the new multiplier = $1,000
        _print(monOpen + 1 minutes, 10 * P);
        vm.expectRevert(StockOracle.NotContinuous.selector);
        o24.release();
        _unpriced(o24, StockOracle.Frozen.selector);
        // or the other way round: the new share price x the old multiplier = $10
        _print(monOpen + 2 minutes, P / 10);
        vm.expectRevert(StockOracle.NotContinuous.selector);
        o24.release();
        // a correct print (a real +3% day) releases, for anyone
        _print(monOpen + 3 minutes, 103e8);
        vm.prank(stranger);
        o24.release();
        assertFalse(o24.pendingRelease());
        // the open rule: no price until in-session rounds hold every sample instant (the first one + 300 s); the rise rule: the
        // stale-leg $1,000 round held at one instant never prices
        _unpriced(o24, StockOracle.OpenGrace.selector);
        _at(monOpen + 1 minutes + 300);
        assertEq(_priced(o24), 103e8, "the median of 1000, 10, 103, 103, 103");
        assertEq(o24.baseMultiplier(), 10e18);
        vm.expectRevert(StockOracle.NotPending.selector);
        o24.release();
    }

    function test_O8_split_feedNeverCorrected_staysFrozen_until48hForce() public {
        _split10();
        _print(monOpen + 1 minutes, 10 * P);
        // never corrected: frozen through the week
        for (uint256 t = monOpen + 1 hours; t < wedStart + 2 days; t += 7 hours) {
            _at(t);
            _unpriced(o24, StockOracle.Frozen.selector);
            vm.expectRevert(StockOracle.NotContinuous.selector);
            o24.release();
        }
        // only the governor starts the forced release, and it takes 48 h
        vm.expectRevert(StockOracle.NotGovernor.selector);
        o24.proposeForce();
        vm.expectRevert(StockOracle.NoForce.selector);
        o24.forceRelease();
        vm.prank(governor);
        o24.proposeForce();
        uint256 eta = o24.forceEta();
        assertEq(eta, vm.getBlockTimestamp() + 48 hours);
        _at(eta - 1);
        vm.expectRevert(StockOracle.TooEarly.selector);
        o24.forceRelease();
        _unpriced(o24, StockOracle.Frozen.selector);
        _at(eta);
        vm.prank(stranger);
        o24.forceRelease();
        assertFalse(o24.pendingRelease());
        assertFalse(o24.frozen());
        vm.expectRevert(StockOracle.NotPending.selector);
        o24.forceRelease();
    }

    function test_O8_force_onlyWhilePending_cancellable_expires_boundToOneFreeze() public {
        vm.prank(governor);
        vm.expectRevert(StockOracle.NotPending.selector);
        o24.proposeForce(); // nothing to release: the governor has no input
        vm.expectRevert(StockOracle.NotPending.selector);
        o24.forceRelease();
        _split10();
        vm.prank(governor);
        o24.proposeForce();
        // a cancelled proposal cannot run
        vm.expectRevert(StockOracle.NotGovernor.selector);
        o24.cancelForce();
        vm.prank(governor);
        o24.cancelForce();
        _at(vm.getBlockTimestamp() + 48 hours);
        vm.expectRevert(StockOracle.NoForce.selector);
        o24.forceRelease();
        // an expired one cannot run
        vm.prank(governor);
        o24.proposeForce();
        _at(vm.getBlockTimestamp() + 48 hours + 14 days + 1);
        vm.expectRevert(StockOracle.TooEarly.selector);
        o24.forceRelease();
        // a proposal for one freeze does not release the next: the multiplier moves again before it runs
        vm.prank(governor);
        o24.proposeForce();
        _schedule(20e18, 0);
        _at(vm.getBlockTimestamp() + 48 hours);
        vm.expectRevert(StockOracle.MultiplierPending.selector);
        o24.forceRelease(); // the new multiplier is not recorded
        o24.sync();
        vm.expectRevert(StockOracle.NoForce.selector);
        o24.forceRelease(); // and once recorded it is another freeze
        assertTrue(o24.pendingRelease());
    }

    /// A release honoured by the feed while the issuer still holds its oracle flag is refused (Chainlink holds the last good
    /// value during the pause: that value is continuous by construction and proves nothing).
    function test_O8_releaseRefusedWhileTheIssuerHolds() public {
        _split10();
        token.setOraclePaused(true);
        _print(monOpen + 1 minutes, P);
        vm.expectRevert(StockOracle.MultiplierPending.selector);
        o24.release();
        token.setOraclePaused(false);
        o24.release();
    }

    /// A 10% stock dividend (multiplier x 1.1, band 4%) with a real 6% move stays frozen for the governor; a 3% move releases.
    function test_O8_stockDividendWithALargeRealMove() public {
        _at(friEnd + 10 hours);
        _schedule(1.1e18, 0);
        o24.sync();
        assertEq(o24.band(), 0.04e18);
        _print(monOpen + 1 minutes, 106e8);
        vm.expectRevert(StockOracle.NotContinuous.selector);
        o24.release();
        _print(monOpen + 2 minutes, 94e8);
        vm.expectRevert(StockOracle.NotContinuous.selector);
        o24.release();
        vm.prank(governor);
        o24.proposeForce();
        _print(monOpen + 3 minutes, 103e8);
        o24.release();
        assertEq(o24.forceEta(), 0, "a release clears the pending force");
        _unpriced(o24, StockOracle.OpenGrace.selector); // the open rule: the first in-session round was at monOpen + 1 min
        _at(monOpen + 1 minutes + 300);
        assertEq(_priced(o24), 103e8, "the median of 106, 94, 103, 103, 103");
    }

    /// The feed re-prices BEFORE the multiplier moves (new share price x old multiplier): no freeze yet, and the session
    /// and off-session bounds refuse it.
    function test_O8_split_feedLegEarly_isOutOfRange() public {
        _print(monOpen + 10 minutes, P / 10);
        _unpriced(oReg, StockOracle.BelowRange.selector);
        _print(monClose - 1 hours, P);
        _print(monClose + 10 minutes, P / 10);
        _unpriced(o24, StockOracle.OutOfBound.selector);
        _print(monClose + 20 minutes, 10 * P);
        _unpriced(o24, StockOracle.OutOfBound.selector);
    }

    function test_O8_reverseSplitAndSecondChangeWhilePending() public {
        _at(friEnd + 10 hours);
        _schedule(0.1e18, 0); // 1-for-10
        o24.sync();
        assertTrue(o24.pendingRelease());
        assertEq(o24.band(), 0.1e18);
        uint256 id = o24.freezeId();
        // a second change while pending: still pending, the stored close and the band are kept, the open is re-counted
        _at(monOpen + 1 hours);
        _schedule(0.1001e18, 0);
        o24.sync();
        assertEq(o24.freezeId(), id + 1);
        assertEq(o24.preClose(), uint256(P));
        assertEq(o24.band(), 0.1e18);
        assertEq(o24.releaseFrom(), tueOpen);
        _print(monOpen + 2 hours, P);
        vm.expectRevert(StockOracle.TooEarly.selector);
        o24.release();
        _print(tueOpen, P);
        o24.release();
    }

    /// A multiplier of zero and back: sync never reverts, so the freeze always has an exit (the governor's).
    function test_O8_multiplierToZeroAndBack_syncNeverReverts() public {
        _at(friEnd + 10 hours);
        _schedule(0, 0);
        o24.sync();
        assertTrue(o24.pendingRelease());
        vm.prank(governor);
        o24.proposeForce();
        _at(vm.getBlockTimestamp() + 48 hours);
        o24.forceRelease();
        assertEq(o24.baseMultiplier(), 0);
        _schedule(1e18, 0);
        o24.sync(); // from a base of 0: a step with no bound, not a division by zero
        assertTrue(o24.pendingRelease());
        assertEq(o24.band(), 0.1e18);
    }

    function test_O8_largeStepWithNoStoredClose_onlyTheGovernorReleases() public {
        StockOracle fresh = new StockOracle(_cfg(true)); // never checkpointed
        _at(friEnd + 10 hours);
        _schedule(2e18, 0);
        fresh.sync(); // never reverts for want of a checkpoint (a revert here would freeze the market with no way out)
        assertTrue(fresh.pendingRelease());
        _print(monOpen + 1, P);
        vm.expectRevert(StockOracle.NoClose.selector);
        fresh.release();
        vm.prank(governor);
        fresh.proposeForce();
        _at(vm.getBlockTimestamp() + 48 hours);
        fresh.forceRelease();
        assertFalse(fresh.frozen());
    }

    /// O8a over random orderings of schedule, effect, sync, print, release and checkpoint: whenever a change is scheduled,
    /// unrecorded or awaiting release, price() reverts Frozen; and a release happened only on an eligible answer.
    function testFuzz_O8_frozenUnderEveryOrdering(uint256 seed) public {
        _at(monStart + 1 hours);
        uint256 mult = 1e18;
        for (uint256 i; i < 14; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 act = r % 6;
            bool wasPending = o24.pendingRelease();
            if (act == 0) {
                mult = mult * (r >> 8 & 1 == 0 ? 1_002 : (r >> 9 & 1 == 0 ? 2_000 : 500)) / 1_000;
                _schedule(mult, (r >> 16) % 2 == 0 ? 0 : 600);
            } else if (act == 1) {
                _at(vm.getBlockTimestamp() + 1 + (r >> 8) % 9 hours);
            } else if (act == 2) {
                try o24.sync() {} catch {}
            } else if (act == 3) {
                feed.pushAt((r >> 8) % 4 == 0 ? P * 2 : P + int256((r >> 16) % 3e8), vm.getBlockTimestamp());
            } else if (act == 4) {
                (, int256 a,, uint256 at,) = feed.latestRoundData();
                try o24.release() {
                    assertTrue(wasPending);
                    assertGe(at, o24.releaseFrom(), "released only by an answer printed from the next open on");
                    uint256 p = o24.preClose();
                    uint256 d = uint256(a) > p ? uint256(a) - p : p - uint256(a);
                    assertLe(d * 1e18, uint256(o24.band()) * p, "and continuous with the stored close");
                } catch {}
            } else {
                try o24.checkpoint(feed.latestId()) {} catch {}
            }
            if (wasPending && !o24.pendingRelease()) assertEq(act, 4, "only release() ends a strict freeze here");
            bool held = token.newUIMultiplier() != token.uiMultiplier() || token.uiMultiplier() != o24.seenMultiplier()
                || o24.pendingRelease();
            if (held) _unpriced(o24, StockOracle.Frozen.selector);
            assertEq(o24.frozen(), held);
        }
    }

    // ================================================================== O9: issuer state

    function test_O9_everyIssuerHoldIsUnpriced() public {
        _at(monOpen + 10 minutes);
        assertEq(_priced(oReg), uint256(P));
        token.setPaused(true);
        _unpriced(oReg, StockOracle.Frozen.selector);
        token.setPaused(false);
        token.setOraclePaused(true);
        _unpriced(oReg, StockOracle.Frozen.selector);
        token.setOraclePaused(false);
        reg.setPaused(true);
        _unpriced(oReg, StockOracle.Frozen.selector);
        reg.setPaused(false);
        reg.setBlocked(morpho, true);
        _unpriced(oReg, StockOracle.Frozen.selector);
        _unpriced(o24, StockOracle.Frozen.selector);
        reg.setBlocked(morpho, false);
        reg.setBlocked(stranger, true); // someone else's block is not the market's
        assertEq(_priced(oReg), uint256(P));
    }

    function test_O9_anUnreadableFlagIsAHold() public {
        _at(monOpen + 10 minutes);
        bytes[6] memory reads = [
            abi.encodeWithSignature("paused()"),
            abi.encodeWithSignature("oraclePaused()"),
            abi.encodeWithSignature("uiMultiplier()"),
            abi.encodeWithSignature("newUIMultiplier()"),
            abi.encodeWithSignature("paused()"),
            abi.encodeWithSignature("isBlocked(address)", morpho)
        ];
        for (uint256 i; i < 6; ++i) {
            address target = i < 4 ? address(token) : address(reg);
            vm.mockCallRevert(target, reads[i], "upgraded away");
            _unpriced(oReg, StockOracle.Frozen.selector);
            vm.clearMockedCalls();
            vm.mockCall(target, reads[i], ""); // returns nothing
            _unpriced(oReg, StockOracle.Frozen.selector);
            vm.clearMockedCalls();
            assertEq(_priced(oReg), uint256(P));
        }
    }

    // ================================================================== O12: no owner

    function test_O12_parametersAreImmutable_andTheGovernorHasOneInput() public {
        assertEq(o24.VERSION(), 1);
        assertEq(o24.token(), address(token));
        assertEq(o24.registry(), address(reg));
        assertEq(o24.feed(), address(feed));
        assertEq(address(o24.calendar()), address(cal));
        assertEq(o24.morpho(), morpho);
        assertEq(o24.governor(), governor);
        assertTrue(o24.HOURS24());
        assertFalse(oReg.HOURS24());
        assertEq(o24.HOLD(), HOLD);
        assertEq(oReg.HOLD(), 0);
        assertEq(o24.BOUND(), BOUND);
        assertEq(o24.UP(), UP);
        assertEq(o24.DOWN(), DOWN);
        assertEq(o24.SMALL_STEP(), 0.01e18);
        assertEq(o24.MAX_ANSWER(), MAX_ANSWER);
        assertEq(o24.MAX_AGE(), 49 hours);
        assertEq(o24.MAX_ROUNDS(), 128);
        // the governor's two entry points do nothing when no strict freeze stands
        _at(monOpen + 10 minutes);
        bytes32 slot0 = vm.load(address(o24), bytes32(0));
        vm.startPrank(governor);
        vm.expectRevert(StockOracle.NotPending.selector);
        o24.proposeForce();
        o24.cancelForce();
        vm.stopPrank();
        assertEq(vm.load(address(o24), bytes32(0)), slot0);
        assertEq(_priced(o24), uint256(P));
    }
}
