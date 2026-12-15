// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StockOracleBase} from "../utils/StockOracleBase.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";

/// @notice StockOracle (design S): the multiplier, issuer state and no-owner properties. Kept from the
/// median-close oracle except the release by a continuous answer, which design S deleted (: a split waits for the
/// Safe's 48 h forced release).
///  O8a from the block a change is scheduled until it is recorded AND released, the oracle is unpriced;
///  O8b a step of at most SMALL_STEP from the step base is released by `sync`; quick small steps add up against the base (it
///      moves to a recorded change only after STEP_SETTLE of open-market time); nothing prices until the feed prints a round
///      after the recorded change (goal audit SMF-1), so the latest answer is the current multiplier's and the price is
///      never above the value;
///  O8c a larger step stays frozen until the forced release;
///  O8d the oracle never multiplies by the multiplier;
///  O8e the forced release is the governor's, takes 48 h, and exists only while that freeze stands;
///  O9  any issuer hold, or an unreadable flag, is unpriced;
///  O12 nothing else is governed.
contract StockOracleMultiplierTest is StockOracleBase {
    function setUp() public {
        _deploy();
        _print(monOpen + 1 minutes, P);
        _print(monOpen + 2 minutes, P);
    }

    function _schedule(uint256 mult, uint256 lead) internal {
        token.scheduleMultiplier(mult, vm.getBlockTimestamp() + lead);
    }

    // ================================================================== O8a / O8b / O8d: a dividend step

    function test_O8_dividendStep_frozenFromScheduleToSync_thenPricedUnchanged() public {
        _at(monOpen + 10 minutes);
        assertEq(_priced(o), uint256(P));
        _schedule(1.002267e18, 563); // SGOV's November step, scheduled 9.5 minutes ahead
        _unpriced(o, StockOracle.Frozen.selector); // from the block it is scheduled
        _unpriced(oS, StockOracle.Frozen.selector);
        o.sync(); // not yet in effect: records the time it saw the change pending (goal audit 2 SO-1), never a revert
        assertEq(o.heldAt(), vm.getBlockTimestamp());
        assertEq(o.syncedAt(), 0);
        _at(monOpen + 10 minutes + 563);
        assertEq(token.uiMultiplier(), 1.002267e18);
        _unpriced(o, StockOracle.Frozen.selector); // in effect, not recorded
        vm.prank(stranger);
        o.sync();
        assertFalse(o.pendingRelease(), "a small step is released by sync");
        assertEq(o.seenMultiplier(), 1.002267e18);
        _unpriced(o, StockOracle.NotYet.selector); // SMF-1: the latest round predates the recorded change
        _print(monOpen + 10 minutes + 563 + 1 minutes, P);
        assertEq(_priced(o), uint256(P), "O8d: the feed answer, never multiplied by the multiplier");
        _unpriced(oS, StockOracle.Frozen.selector); // each oracle records it for itself
        oS.sync();
        _print(monOpen + 22 minutes, P);
        assertEq(_priced(oS), uint256(P));
        oS.sync(); // idempotent
        assertEq(oS.freezeId(), 0);
    }

    /// O8b: after a small step nothing prices until the feed prints under it (SMF-1); then the price is the feed's, never
    /// above the true value and within the step of it whichever leg the feed has caught up with (one leg: min keeps the old).
    function testFuzz_O8_smallStepMispricesByAtMostTheStep(uint256 step, uint8 legs, bool up) public {
        step = bound(step, 1, 0.01e18);
        legs = uint8(bound(legs, 0, 2));
        _at(monOpen + 10 minutes);
        uint256 m = up ? 1e18 + step : 1e18 - step;
        _schedule(m, 0);
        o.sync();
        assertFalse(o.pendingRelease());
        uint256 truth = uint256(P) * m / 1e18; // the token is now worth the old price x the new multiplier
        for (uint256 i; i < legs; ++i) _print(monOpen + 11 minutes + i * 1 minutes, int256(truth));
        if (legs == 0) return _unpriced(o, StockOracle.NotYet.selector);
        uint256 v = _priced(o);
        assertLe(v, truth, "never above the value");
        assertLe((truth - v) * 1e18, step * v + 1e18, "within the step of the true value");
    }

    function test_O8_stepJustAboveSmallIsStrict() public {
        _at(monOpen + 10 minutes);
        _schedule(1.01e18 + 1, 0);
        o.sync();
        assertTrue(o.pendingRelease());
        _unpriced(o, StockOracle.Frozen.selector);
        _schedule(0.99e18 - 1, 0);
        oS.sync(); // down: the same bound (rounded up)
        assertTrue(oS.pendingRelease());
    }

    /// O8b: small steps chain against the base until the last change has stood STEP_SETTLE (24 h) of open-market time.
    function test_O8_smallStepsAddUpUntilTheLastOneSettles() public {
        _at(monOpen + 10 minutes);
        _schedule(1.006e18, 0);
        o.sync();
        oS.sync();
        _at(monOpen + 70 minutes);
        _schedule(1.012e18, 0); // +0.6% again, 1 h later: 1.2% from the base
        o.sync();
        assertTrue(o.pendingRelease(), "two quick steps: 1.2% from the base, the strict rule");
        assertEq(o.baseMultiplier(), 1e18);
        // oS records the second step a day of open-market time after the first. Wave 8b L4: the settle is measured up to the
        // CHANGE (1 h after the first), not to the late sync, so it is still 1.2% from the base and freezes (the old
        // assertion, released as 0.6% from a settled change, pinned the defect)
        _at(tueOpen + 10 minutes);
        oS.sync();
        assertTrue(oS.pendingRelease(), "a late sync does not settle a change made 1 h after the last");
        assertEq(oS.baseMultiplier(), 1e18);
        assertEq(oS.seenMultiplier(), 1.012e18);
    }

    /// A change made a full day of open-market time after the last one is measured from it (the base moves; wave 8b L4 keeps
    /// this: the settle runs to the new change's effectiveAt).
    function test_O8_aChangeADayLaterIsMeasuredFromTheSettledOne() public {
        _at(monOpen + 10 minutes);
        _schedule(1.006e18, 0);
        o.sync();
        _at(tueOpen + 10 minutes);
        _schedule(1.012e18, 0);
        o.sync();
        assertFalse(o.pendingRelease(), "0.6% from a settled change");
        assertEq(o.baseMultiplier(), 1.006e18);
        assertEq(o.seenMultiplier(), 1.012e18);
    }

    /// Open-market time, not wall time: a weekend does not settle a change.
    function test_O8_aWeekendDoesNotSettleAChange() public {
        _at(friEnd - 1 hours); // Fri 19:00 New York
        _schedule(1.006e18, 0);
        o.sync();
        _at(monStart + 1 hours); // 50 h of wall time, 2 h of open-market time
        _schedule(1.012e18, 0);
        o.sync();
        assertTrue(o.pendingRelease());
    }

    // ================================================================== O8c / O8e: a split

    function _split10() internal {
        // Saturday: a 10-for-1 split takes effect; the token price must stay $100 (price/10 x multiplier 10)
        _at(friEnd + 10 hours);
        _schedule(10e18, 600);
        _unpriced(o, StockOracle.Frozen.selector);
        _at(friEnd + 11 hours);
        vm.prank(stranger);
        o.sync();
    }

    /// A split is frozen until the Safe's forced release, whatever the feed prints (correct, one leg stale, either way).
    function test_O8_split_frozenUntilThe48hForcedRelease() public {
        _split10();
        assertTrue(o.pendingRelease());
        _print(monOpen + 1 minutes, 10 * P); // the old share price x the new multiplier: one leg stale
        _print(monOpen + 2 minutes, P);
        for (uint256 t = monOpen + 1 hours; t < wedStart + 2 days; t += 7 hours) {
            _at(t);
            _unpriced(o, StockOracle.Frozen.selector);
        }
        // only the governor starts the forced release, and it takes 48 h; only the governor lands it (wave 8b M1)
        _fz = o.freezeId();
        vm.expectRevert(StockOracle.NotGovernor.selector);
        o.proposeForce(_fz);
        _fz = o.freezeId();
        vm.expectRevert(StockOracle.NotGovernor.selector);
        o.forceRelease(_fz);
        _fz = o.freezeId();
        vm.expectRevert(StockOracle.NoForce.selector);
        vm.prank(governor);
        o.forceRelease(_fz);
        _at(wedStart + 13 hours + 30 minutes);
        _fz = o.freezeId();
        vm.prank(governor);
        o.proposeForce(_fz);
        uint256 eta = o.forceEta();
        assertEq(eta, vm.getBlockTimestamp() + 48 hours);
        _at(eta - 1);
        _fz = o.freezeId();
        vm.expectRevert(StockOracle.TooEarly.selector);
        vm.prank(governor);
        o.forceRelease(_fz);
        _unpriced(o, StockOracle.Frozen.selector);
        _at(eta); // Fri 09:30 New York
        _fz = o.freezeId();
        vm.prank(stranger);
        vm.expectRevert(StockOracle.NotGovernor.selector);
        o.forceRelease(_fz); // wave 8b M1: a stranger cannot land the Safe's proposal
        _fz = o.freezeId();
        vm.prank(governor);
        o.forceRelease(_fz);
        assertFalse(o.pendingRelease());
        assertFalse(o.frozen());
        assertEq(o.baseMultiplier(), 10e18);
        _fz = o.freezeId();
        vm.expectRevert(StockOracle.NotPending.selector);
        vm.prank(governor);
        o.forceRelease(_fz);
        // priced again by the S rule: the stale-leg round is long gone
        _print(eta + 1 minutes, P);
        _print(eta + 2 minutes, P);
        assertEq(_priced(o), uint256(P));
    }

    function test_O8_force_onlyWhilePending_cancellable_expires_boundToOneFreeze() public {
        _fz = o.freezeId();
        vm.prank(governor);
        vm.expectRevert(StockOracle.NotPending.selector);
        o.proposeForce(_fz); // nothing to release: the governor has no input
        _fz = o.freezeId();
        vm.expectRevert(StockOracle.NotPending.selector);
        vm.prank(governor);
        o.forceRelease(_fz);
        _split10();
        _fz = o.freezeId();
        vm.prank(governor);
        o.proposeForce(_fz);
        // a cancelled proposal cannot run
        vm.expectRevert(StockOracle.NotGovernor.selector);
        o.cancelForce();
        vm.prank(governor);
        o.cancelForce();
        _at(vm.getBlockTimestamp() + 48 hours);
        _fz = o.freezeId();
        vm.expectRevert(StockOracle.NoForce.selector);
        vm.prank(governor);
        o.forceRelease(_fz);
        // an expired one cannot run
        _fz = o.freezeId();
        vm.prank(governor);
        o.proposeForce(_fz);
        _at(vm.getBlockTimestamp() + 48 hours + 14 days + 1);
        _fz = o.freezeId();
        vm.expectRevert(StockOracle.TooEarly.selector);
        vm.prank(governor);
        o.forceRelease(_fz);
        // a proposal for one freeze does not release the next: the multiplier moves again before it runs
        _fz = o.freezeId();
        vm.prank(governor);
        o.proposeForce(_fz);
        _schedule(20e18, 0);
        _at(vm.getBlockTimestamp() + 48 hours);
        _fz = o.freezeId();
        vm.expectRevert(StockOracle.MultiplierPending.selector);
        vm.prank(governor);
        o.forceRelease(_fz); // the new multiplier is not recorded
        o.sync();
        _fz = o.freezeId();
        vm.expectRevert(StockOracle.NoForce.selector);
        vm.prank(governor);
        o.forceRelease(_fz); // and once recorded it is another freeze
        assertTrue(o.pendingRelease());
    }

    /// A split's feed leg early (new share price x old multiplier, before the multiplier moves): no freeze yet, and JUMP
    /// refuses it either way.
    function test_O8_split_feedLegEarly_isAJump() public {
        _print(monOpen + 10 minutes, P / 10);
        _unpriced(o, StockOracle.Jump.selector);
        _print(monOpen + 11 minutes, P);
        _print(monOpen + 12 minutes, 10 * P);
        _unpriced(o, StockOracle.Jump.selector);
    }

    function test_O8_reverseSplitAndSecondChangeWhilePending() public {
        _at(friEnd + 10 hours);
        _schedule(0.1e18, 0); // 1-for-10
        o.sync();
        assertTrue(o.pendingRelease());
        uint32 id = o.freezeId();
        _fz = o.freezeId();
        vm.prank(governor);
        o.proposeForce(_fz);
        // a second change while pending: still pending, the base kept, a new freeze (the proposal no longer applies)
        _at(monOpen + 1 hours);
        _schedule(0.1001e18, 0);
        o.sync();
        assertEq(o.freezeId(), id + 1);
        assertEq(o.baseMultiplier(), 1e18);
        assertTrue(o.pendingRelease());
        _at(vm.getBlockTimestamp() + 48 hours);
        _fz = o.freezeId();
        vm.expectRevert(StockOracle.NoForce.selector);
        vm.prank(governor);
        o.forceRelease(_fz);
    }

    /// A multiplier of zero and back: sync never reverts, so the freeze always has an exit (the governor's).
    function test_O8_multiplierToZeroAndBack_syncNeverReverts() public {
        _at(friEnd + 10 hours);
        _schedule(0, 0);
        o.sync();
        assertTrue(o.pendingRelease());
        _fz = o.freezeId();
        vm.prank(governor);
        o.proposeForce(_fz);
        _at(vm.getBlockTimestamp() + 48 hours);
        _fz = o.freezeId();
        vm.prank(governor);
        o.forceRelease(_fz);
        assertEq(o.baseMultiplier(), 0);
        _schedule(1e18, 0);
        o.sync(); // from a base of 0: a step with no bound, not a division by zero
        assertTrue(o.pendingRelease());
    }

    /// O8a over random orderings of schedule, effect, sync, print, propose, force: whenever a change is scheduled,
    /// unrecorded or awaiting release, price() reverts Frozen; a freeze ends only by the forced release.
    function testFuzz_O8_frozenUnderEveryOrdering(uint256 seed) public {
        _at(monOpen + 3 minutes);
        uint256 mult = 1e18;
        for (uint256 i; i < 14; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 act = r % 6;
            bool wasPending = o.pendingRelease();
            if (act == 0) {
                mult = mult * (r >> 8 & 1 == 0 ? 1_002 : (r >> 9 & 1 == 0 ? 2_000 : 500)) / 1_000;
                _schedule(mult, (r >> 16) % 2 == 0 ? 0 : 600);
            } else if (act == 1) {
                _at(vm.getBlockTimestamp() + 1 + (r >> 8) % 30 hours);
            } else if (act == 2) {
                try o.sync() {} catch {}
            } else if (act == 3) {
                feed.pushAt(P + int256((r >> 16) % 3e8), vm.getBlockTimestamp());
            } else if (act == 4) {
                _fz = o.freezeId();
                vm.prank(governor);
                try o.proposeForce(_fz) {} catch {}
            } else {
                _fz = o.freezeId();
                vm.prank(governor);
                try o.forceRelease(_fz) {
                    assertTrue(wasPending);
                } catch {}
            }
            if (wasPending && !o.pendingRelease()) assertEq(act, 5, "only forceRelease() ends a strict freeze");
            bool held = token.newUIMultiplier() != token.uiMultiplier() || token.uiMultiplier() != o.seenMultiplier()
                || o.pendingRelease() || token.effectiveAt() > vm.getBlockTimestamp(); // SO-1: a change still to come
            if (held) _unpriced(o, StockOracle.Frozen.selector);
            assertEq(o.frozen(), held);
        }
    }

    // ================================================================== O9: issuer state

    function test_O9_everyIssuerHoldIsUnpriced() public {
        _at(monOpen + 10 minutes);
        assertEq(_priced(o), uint256(P));
        token.setPaused(true);
        _unpriced(o, StockOracle.Frozen.selector);
        token.setPaused(false);
        token.setOraclePaused(true);
        _unpriced(o, StockOracle.Frozen.selector);
        token.setOraclePaused(false);
        reg.setPaused(true);
        _unpriced(o, StockOracle.Frozen.selector);
        reg.setPaused(false);
        reg.setBlocked(morpho, true);
        _unpriced(o, StockOracle.Frozen.selector);
        _unpriced(oS, StockOracle.Frozen.selector);
        reg.setBlocked(morpho, false);
        reg.setBlocked(stranger, true); // someone else's block is not the market's
        assertEq(_priced(o), uint256(P));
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
            _unpriced(o, StockOracle.Frozen.selector);
            vm.clearMockedCalls();
            vm.mockCall(target, reads[i], ""); // returns nothing
            _unpriced(o, StockOracle.Frozen.selector);
            vm.clearMockedCalls();
            assertEq(_priced(o), uint256(P));
        }
    }

    // ================================================================== O12: no owner

    function test_O12_parametersAreImmutable_andTheGovernorHasOneInput() public {
        assertEq(o.VERSION(), 2);
        assertEq(o.token(), address(token));
        assertEq(o.registry(), address(reg));
        assertEq(o.loanToken(), address(loan));
        assertEq(o.feed(), address(feed));
        assertEq(address(o.calendar()), address(cal));
        assertEq(o.morpho(), morpho);
        assertEq(o.governor(), governor);
        assertFalse(o.SESSION_ROUNDS());
        assertTrue(oS.SESSION_ROUNDS());
        assertEq(o.JUMP(), JUMP);
        assertEq(o.SMALL_STEP(), 0.01e18);
        assertEq(o.MAX_ANSWER(), MAX_ANSWER);
        assertEq(o.MAX_AGE(), 49 hours);
        assertEq(o.STEP_SETTLE(), 24 hours);
        assertEq(o.FORCE_DELAY(), 48 hours);
        // the governor's two entry points do nothing when no strict freeze stands
        _at(monOpen + 10 minutes);
        bytes32 slot0 = vm.load(address(o), bytes32(0));
        vm.startPrank(governor);
        _fz = o.freezeId();
        vm.expectRevert(StockOracle.NotPending.selector);
        o.proposeForce(_fz);
        o.cancelForce();
        vm.stopPrank();
        assertEq(vm.load(address(o), bytes32(0)), slot0);
        assertEq(_priced(o), uint256(P));
    }
}
