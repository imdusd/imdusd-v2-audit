#!/usr/bin/env python3
"""Mutation check for the StockOracle (design S) / MarketCalendar2 property tests: each property test must FAIL on a deliberately
broken variant of the contract.

    python3 -I test/fixtures/stock-oracle/mutants.py [--offline] [filter]        (from the repo root; Solar, a temp copy, ~2 min)

For every row: copy the repo's src/ test/ script/ to a temp dir (lib symlinked), apply ONE textual change to the contract,
run the named test, and require it to fail. A row whose text is not found, or whose test still passes, is an error.
Fork rows need ROBINHOOD_RPC_URL; `--offline` leaves them out and says so (a fork row that cannot run is an ERROR, never a
kill: an internal review). Every row must fail its NAMED test (forge --json); a compile error, no results or a named
test that did not run is an ERROR (the shared runner test/fixtures/mutlib.py).
"""
import os, sys, shutil, subprocess, tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), '..', '..', '..'))
O = 'src/stocks/StockOracle.sol'
C = 'src/stocks/MarketCalendar2.sol'
U = 'test/unit/StockOracle.t.sol'
MU = 'test/unit/StockOracleMultiplier.t.sol'
W1 = 'test/unit/W8bL1.t.sol'
W2 = 'test/unit/W8bL2.t.sol'
K = 'test/unit/MarketCalendar2.t.sol'
RP = 'test/unit/StockOracleReplay.t.sol'
FK = 'test/fork/StockOracle.fork.t.sol'
SR = 'test/unit/StocksConfigRules.t.sol'
DC = 'script/DeployConfig.sol'

LATEST_BAD = '''        if (answer <= 0 || uint256(answer) < MIN_ANSWER || uint256(answer) > MAX_ANSWER) revert BadAnswer();
        if (at == 0 || at > block.timestamp) revert BadTime();'''
STALE = 'if (block.timestamp - t0 > MAX_AGE && calendar.openTime(t0, block.timestamp) > MAX_AGE) revert Stale();'
CLOSED = 'if (kind != K_REGULAR) revert Closed();'
NOPREV = 'if (uint64(id) <= 1) revert NoPrevious();'
PREV_ROUND = 'if (!ok || t1 == 0 || t1 > t0) revert BadRound();'
PREV_ANS = 'if (ans1 <= 0 || uint256(ans1) < MIN_ANSWER || uint256(ans1) > MAX_ANSWER) revert BadAnswer();'
GRACE = 'if (address(pulse) != address(0) && pulse.inGrace()) revert Grace();'
S12 = 'test/unit/AuditS12StockFloor.t.sol'
NOTYET = 'if (t0 <= last || (SESSION_ROUNDS && t1 < open && block.timestamp < open + SESSION_WAIT)) revert NotYet();'
NOSR = NOTYET.replace(' || (SESSION_ROUNDS && t1 < open && block.timestamp < open + SESSION_WAIT)', '')
G = 'test/unit/AuditGoalStocks.t.sol'
STEP_SAT = 'if (base != 0 && diff / base < step) step = Math.mulDiv(diff, WAD, base, Math.Rounding.Ceil);'
STEP_OLD = '''        uint256 step = type(uint256).max / WAD;
        if (base != 0 && diff / base < step) step = Math.mulDiv(diff, WAD, base, Math.Rounding.Ceil);'''
# goal audit 2 SO-1: every term of the latest-change time, the pending sync record, effectiveAt in settled
LAST_EFF = '(bool f, uint256 last) = _hold();'
LAST_SYNC = '        if (syncedAt > last) last = syncedAt;\n'
LAST_HELD = '        if (heldAt > last) last = heldAt;\n'
HELD_REC = '''        if (!ok) {
            heldAt = uint64(block.timestamp);
            return;
        }'''
SETTLED_AT = 'current == next && at <= block.timestamp'
G2 = 'test/unit/Goal2StockOracle.t.sol'
FM = 'test/fork/StockMultiplier.fork.t.sol'
FLOOR = '            if (s < floor) s = floor;\n'
JUMPL = 'if ((a0 > a1 ? a0 - a1 : a1 - a0) * BPS > a1 * JUMP) revert Jump();'
MIN = 'return (a0 < a1 ? a0 : a1) * SCALE;'
SETTLE = '''if (!pendingRelease && calendar.openTime(syncedAt, at > syncedAt ? at : syncedAt) >= STEP_SETTLE) {
            baseMultiplier = seenMultiplier;
        }'''
MUTANTS = [
    # (property, file, old, new, test file, test name)  -- Design S
    ('R2 zero answer priced', O, LATEST_BAD, LATEST_BAD.replace('answer <= 0 || uint256(answer) < MIN_ANSWER', 'answer < 0'), U, 'test_R2_badLatestAnswerReverts'),
    # An internal review (the answer floor / the sequencer grace): F7 MIN_ANSWER, F8 the sequencer grace
    ('F7 latest under MIN_ANSWER priced', O, LATEST_BAD, LATEST_BAD.replace(' || uint256(answer) < MIN_ANSWER', ''), S12, 'test_F7_twoLowRoundsUnderMinAnswerAreUnpriced'),
    ('F7 latest under MIN_ANSWER priced (fall)', O, LATEST_BAD, LATEST_BAD.replace(' || uint256(answer) < MIN_ANSWER', ''), S12, 'test_F7_aFallPastMinAnswerFailsClosed'),
    ('F7 latest under MIN_ANSWER priced (fuzz)', O, LATEST_BAD, LATEST_BAD.replace(' || uint256(answer) < MIN_ANSWER', ''), U, 'testFuzz_R7_neverZeroNeverGarbage_neverAboveEitherAnswer'),
    ('F7 previous under MIN_ANSWER priced', O, PREV_ANS, PREV_ANS.replace(' || uint256(ans1) < MIN_ANSWER', ''), S12, 'test_F7_twoLowRoundsUnderMinAnswerAreUnpriced'),
    ('F7 MIN_ANSWER exclusive', O, LATEST_BAD, LATEST_BAD.replace('uint256(answer) < MIN_ANSWER', 'uint256(answer) <= MIN_ANSWER'), S12, 'test_F7_residual_atMinAnswerTwoRoundsPrice'),
    ('F7 config: no floor accepted', O, 'c.minAnswer == 0 || ', '', U, 'test_badConfigRefused'),
    ('F7 config: floor at the ceiling accepted', O, ' || c.minAnswer >= c.maxAnswer', '', U, 'test_badConfigRefused'),
    ('F7 config rule: SPY floor at the level (replay)', DC, 'false, 500, 0.77e18, 5_000e18, 69e8);', 'false, 500, 0.77e18, 5_000e18, 690e8);', RP, 'test_replay_SPY'),
    ('F7 config rule: SPY floor at the level (live)', DC, 'false, 500, 0.77e18, 5_000e18, 69e8);', 'false, 500, 0.77e18, 5_000e18, 690e8);', FK, 'test_fork_minAnswerFarUnderTheLiveAnswer'),
    ('F8 grace ignored', O, GRACE, '', S12, 'test_F8_noPriceInTheSequencerGrace'),
    ('F8 config: a Pulse with no code', O, ' || (c.pulse != address(0) && c.pulse.code.length == 0)', '', U, 'test_badConfigRefused'),
    ('R2 garbage answer priced', O, LATEST_BAD, LATEST_BAD.replace(' || uint256(answer) > MAX_ANSWER', ''), U, 'test_R2_badLatestAnswerReverts'),
    ('R2 garbage answer priced (fuzz)', O, LATEST_BAD, LATEST_BAD.replace(' || uint256(answer) > MAX_ANSWER', ''), U, 'testFuzz_R7_neverZeroNeverGarbage_neverAboveEitherAnswer'),
    ('R2 future-dated latest priced', O, LATEST_BAD, LATEST_BAD.replace(' || at > block.timestamp', ''), U, 'test_R2_undatedAndFutureDatedRounds'),
    ('R2 never stale', O, STALE, '', U, 'test_R2_staleExactlyPast49hOfOpenTime'),
    ('R2 stale one second early', O, STALE, STALE.replace('calendar.openTime(t0, block.timestamp) > MAX_AGE', 'calendar.openTime(t0, block.timestamp) >= MAX_AGE'), U, 'test_R2_staleExactlyPast49hOfOpenTime'),
    ('R2 age in wall time (a weekend ages)', O, STALE, 'if (block.timestamp - t0 > MAX_AGE) revert Stale();', U, 'test_R2_aWeekendDoesNotAgeAnAnswer'),
    ('R2 dead feed priced (F5)', O, STALE, '', U, 'test_F5_failsClosed'),
    ('R3 priced in the 24-hour window', O, CLOSED, 'if (kind == 0) revert Closed();', U, 'testFuzz_R3_closedIsClosed'),
    ('R3 priced in the 24-hour window (edges)', O, CLOSED, 'if (kind == 0) revert Closed();', U, 'test_R3_sessionEdges_weekendHolidayEarlyAndFastClose'),
    ('R3 priced in the 24-hour window (replay)', O, CLOSED, 'if (kind == 0) revert Closed();', RP, 'test_replay_SPY'),
    ('R3 priced in the 24-hour window (gap, F4)', O, CLOSED, 'if (kind == 0) revert Closed();', U, 'test_F4_gapWaitsForTheOpen'),
    ('R3 priced in the 24-hour window (model)', O, CLOSED, 'if (kind == 0) revert Closed();', U, 'testFuzz_modelAgreement'),
    ('R4 first round of a phase reads round 0', O, NOPREV, 'if (uint64(id) == 0) revert NoPrevious();', U, 'test_R4_firstRoundOfAPhaseIsNoPrevious'),
    ('R4 previous dated after the latest', O, PREV_ROUND, 'if (!ok || t1 == 0) revert BadRound();', U, 'test_R4_badPreviousRound'),
    ('R4 previous undated', O, PREV_ROUND, 'if (!ok || t1 > t0) revert BadRound();', U, 'test_R4_badPreviousRound'),
    ('R4 previous undated (latest check)', O, PREV_ROUND, 'if (!ok || t1 > t0) revert BadRound();', U, 'test_R2_undatedAndFutureDatedRounds'),
    ('R4 previous garbage', O, PREV_ANS, 'if (ans1 <= 0 || uint256(ans1) < MIN_ANSWER) revert BadAnswer();', U, 'test_R4_badPreviousRound'),
    ('R4 previous zero', O, PREV_ANS, 'if (ans1 < 0 || uint256(ans1) > MAX_ANSWER) revert BadAnswer();', U, 'test_R4_badPreviousRound'),
    ('R5 no SESSION_ROUNDS', O, NOTYET, NOSR, U, 'test_R5_sessionRounds_bothRoundsInThisSession'),
    ('R5 no SESSION_ROUNDS (F3)', O, NOTYET, NOSR, U, 'test_F3_preMarketPrint'),
    ('R5 no SESSION_ROUNDS (replay CRCL)', O, NOTYET, NOSR, RP, 'test_replay_CRCL'),
    ('R5 round at the open refused', O, NOTYET, NOTYET.replace('t1 < open', 't1 <= open'), U, 'test_R5_sessionRounds_bothRoundsInThisSession'),
    ('R5 SESSION_ROUNDS ignored (model)', O, NOTYET, NOSR, U, 'testFuzz_modelAgreement'),
    # Goal audit fixes (AuditGoalStocks.t.sol): SMF-1, SOS-1, SMF-2, stock-calendar F1
    ('SMF-1 a round before the recorded change prices', O, NOTYET, NOTYET.replace('t0 <= last || ', ''), G, 'test_SMF1_threeStepsInsideMaxAge'),
    ('SMF-1 a round before the recorded change prices (proof fuzz)', O, NOTYET, NOTYET.replace('t0 <= last || ', ''), G, 'testFuzz_SMF1_stalledFeed_stepChainNeverMisprices'),
    ('SMF-1 a round before the recorded change prices (sequences)', O, NOTYET, NOTYET.replace('t0 <= last || ', ''), G, 'testFuzz_S_roundSequences_neverAboveTheValue'),
    ('SMF-1 a round before the forced release prices', O, NOTYET, NOTYET.replace('t0 <= last || ', ''), G, 'test_SMF1_forcedReleaseWaitsForARoundAfterTheChange'),
    ('SMF-1 a round printed at the sync instant prices', O, NOTYET, NOTYET.replace('t0 <= last', 't0 < last'), G, 'test_SMF1_roundAtTheSyncInstantIsNotAfterIt'),
    ('SMF-1 dividend step priced before the next round', O, NOTYET, NOTYET.replace('t0 <= last || ', ''), MU, 'test_O8_dividendStep_frozenFromScheduleToSync_thenPricedUnchanged'),
    ('SMF-1 (replay SGOV)', O, NOTYET, NOTYET.replace('t0 <= last || ', ''), RP, 'test_replay_SGOV'),
    ('SOS-1 no SESSION_WAIT: a quiet tape never prices', O, NOTYET, NOTYET.replace(' && block.timestamp < open + SESSION_WAIT', ''), G, 'test_SOS1_sessionRoundsGapPricesWithinTheHeartbeat'),
    ('SOS-1 SESSION_WAIT edge inclusive', O, NOTYET, NOTYET.replace('block.timestamp < open + SESSION_WAIT', 'block.timestamp <= open + SESSION_WAIT'), G, 'test_SOS1_sessionWaitEdges'),
    ('SOS-1 SESSION_WAIT 0', O, 'uint256 public constant SESSION_WAIT = 30 minutes;', 'uint256 public constant SESSION_WAIT = 0;', U, 'test_R5_sessionRounds_bothRoundsInThisSession'),
    ('SOS-1 SESSION_WAIT 60 min', O, 'uint256 public constant SESSION_WAIT = 30 minutes;', 'uint256 public constant SESSION_WAIT = 60 minutes;', G, 'test_SOS1_sessionWaitEdges'),
    ('SOS-1 (sequences: NotYet only for its two causes)', O, NOTYET, NOTYET.replace(' && block.timestamp < open + SESSION_WAIT', ''), G, 'testFuzz_S_roundSequences_neverAboveTheValue'),
    # goal audit 2: SO-1 every route of the latest-change time, SO-3 the ratio
    ('SO-1 effectiveAt not read by price', O, LAST_EFF, '(bool f,) = _hold(); uint256 last;', G2, 'test_SO1_math_changeAndBackNoSyncNeverPricesForeignUnitRounds'),
    ('SO-1 effectiveAt not read by price (order)', O, LAST_EFF, '(bool f,) = _hold(); uint256 last;', G2, 'test_SO1_order_unrecordedReversalNeverPricesOtherUnitRounds'),
    ('SO-1 effectiveAt not read by price (property)', O, LAST_EFF, '(bool f,) = _hold(); uint256 last;', G2, 'testFuzz_SO1_neverPricesARoundOlderThanTheLatestChange'),
    ('SO-1 effectiveAt not read by price (W6 before deploy)', O, LAST_EFF, '(bool f,) = _hold(); uint256 last;', G2, 'test_SO1_W6_changeBeforeDeployment'),
    ('SO-1 effectiveAt not read by price (real token)', O, LAST_EFF, '(bool f,) = _hold(); uint256 last;', FM, 'test_fork_S1_unrecordedReturnNeverPricesTheOtherUnit'),
    ('SO-1 heldAt not read by price (W7)', O, LAST_HELD, '', G2, 'test_SO1_W7_unreadableEffectiveAtFallsBackToSyncRecords'),
    ('SO-1 heldAt not read by price (property, blind)', O, LAST_HELD, '', G2, 'testFuzz_SO1_neverPricesARoundOlderThanTheLatestChange'),
    ('SO-1 syncedAt not read by price', O, LAST_SYNC, '', G2, 'test_SO1_syncedAtStillBoundsALaggingDon'),
    ('SO-1 sync reverts while pending again', O, HELD_REC, '        if (!ok) revert MultiplierPending();', G2, 'test_SO1_order_unrecordedReversalNeverPricesOtherUnitRounds'),
    ('SO-1 sync reverts while pending again (econ)', O, HELD_REC, '        if (!ok) revert MultiplierPending();', G2, 'test_SO1_econ_unsyncedReversalNeverPricesForeignUnitRound'),
    ('SO-1 sync records nothing while pending (W7)', O, HELD_REC, '        if (!ok) return;', G2, 'test_SO1_W7_unreadableEffectiveAtFallsBackToSyncRecords'),
    ('SO-1 a change still to come reads settled (W5)', O, SETTLED_AT, 'current == next', G2, 'test_SO1_W5_sameValueScheduleFreezesUntilItPasses'),
    ('SO-1 a change still to come reads settled (property)', O, SETTLED_AT, 'current == next', MU, 'testFuzz_O8_frozenUnderEveryOrdering'),
    ('SO-3 saturation on diff x WAD again', O, STEP_OLD, '        uint256 step = base == 0 || diff > (type(uint256).max - base) / WAD ? type(uint256).max / WAD : (diff * WAD + base - 1) / base;', G2, 'test_SO3_smallStepAtALargeBaseIsReleased'),
    ('SO-3 saturation on diff x WAD again (fuzz)', O, STEP_OLD, '        uint256 step = base == 0 || diff > (type(uint256).max - base) / WAD ? type(uint256).max / WAD : (diff * WAD + base - 1) / base;', G2, 'testFuzz_SO3_stepIsTheExactRatioAtAnyBase'),
    ('SO-3 ratio rounded down', O, STEP_SAT, STEP_SAT.replace('Rounding.Ceil', 'Rounding.Floor'), G2, 'test_SO3_ratioRoundedUpAtTheLimit'),
    ('SMF-2 the step overflows', O, STEP_SAT, 'if (base != 0) step = Math.mulDiv(diff, WAD, base, Math.Rounding.Ceil);', G2, 'test_SO3_hugeRatioSaturatesToAFreeze'),
    ('SMF-2 the step overflows (fuzz)', O, STEP_SAT, 'if (base != 0) step = Math.mulDiv(diff, WAD, base, Math.Rounding.Ceil);', G, 'testFuzz_SMF2_syncNeverRevertsOnASettledMultiplier'),
    ('cal F1 overlapping windows counted twice', C, FLOOR, '', G, 'test_CAL1_offsetStepCountsEachSecondOnce'),
    ('cal F1 overlapping windows counted twice (fuzz)', C, FLOOR, '', G, 'testFuzz_CAL1_openTimeNeverExceedsTheSpan'),
    ('cal F1 the floor never advances', C, '                floor = e;\n', '', G, 'test_CAL1_offsetStepCountsEachSecondOnce'),
    ('R6 no JUMP', O, JUMPL, '', U, 'test_R6_jumpEdges'),
    ('R6 no JUMP (F1)', O, JUMPL, '', U, 'test_F1_wrongLowRoundWithinJump'),
    ('R6 no JUMP (F1/F2 fuzz)', O, JUMPL, '', U, 'testFuzz_F1_F2_oneWrongRound'),
    ('R6 no JUMP (F4)', O, JUMPL, '', U, 'test_F4_gapWaitsForTheOpen'),
    ('R6 JUMP edge exclusive', O, JUMPL, JUMPL.replace('* BPS > a1', '* BPS >= a1'), U, 'test_R6_jumpEdges'),
    ('R6 JUMP measured on the latest', O, JUMPL, JUMPL.replace('a1 * JUMP', 'a0 * JUMP'), U, 'test_R6_jumpEdges'),
    ('R6 JUMP (model)', O, JUMPL, JUMPL.replace('a1 * JUMP', 'a1 * JUMP * 2'), U, 'testFuzz_modelAgreement'),
    ('R7 latest answer, not the min (F2)', O, MIN, 'return a0 * SCALE;', U, 'test_F2_wrongHighRound'),
    ('R7 latest answer (F1/F2 fuzz)', O, MIN, 'return a0 * SCALE;', U, 'testFuzz_F1_F2_oneWrongRound'),
    ('R7 latest answer (F6)', O, MIN, 'return a0 * SCALE;', U, 'test_F6_fastOpenUnderPricesByOneRound'),
    ('R7 latest answer (replay NVDA)', O, MIN, 'return a0 * SCALE;', RP, 'test_replay_NVDA'),
    ('R7 latest answer (real rounds)', O, MIN, 'return a0 * SCALE;', FK, 'test_fork_F1_realRoundsMatchTheRule'),
    ('R7 previous answer, not the min (F1)', O, MIN, 'return a1 * SCALE;', U, 'test_F1_wrongLowRoundWithinJump'),
    ('R7 max, not the min (fuzz)', O, MIN, 'return (a0 > a1 ? a0 : a1) * SCALE;', U, 'testFuzz_R7_neverZeroNeverGarbage_neverAboveEitherAnswer'),
    ('scale off by 10', O, 'MORPHO_SCALE_DECIMALS + loanDec - tokenDec - feedDec);', 'MORPHO_SCALE_DECIMALS + loanDec - tokenDec - feedDec - 1);', U, 'test_scaleIsMorphos1e36'),
    ('scale off by 10 (live Morpho)', O, 'MORPHO_SCALE_DECIMALS + loanDec - tokenDec - feedDec);', 'MORPHO_SCALE_DECIMALS + loanDec - tokenDec - feedDec - 1);', FK, 'test_fork_F2_F3_F4_F5_morphoMarket'),
    ('config: JUMP 0 accepted', O, 'c.jump == 0 || c.jump > MAX_JUMP', 'c.jump > MAX_JUMP', U, 'test_badConfigRefused'),
    ('config: any JUMP', O, 'c.jump == 0 || c.jump > MAX_JUMP', 'c.jump == 0', U, 'test_badConfigRefused'),
    ('config: governor 0', O, '|| c.governor == address(0)', '', U, 'test_badConfigRefused'),
    ('F5 frozen ignored', O, 'if (f) revert Frozen();', '', U, 'test_F5_failsClosed'),
    ('O8 a pending release is not frozen', O, 'return (pendingRelease || issuerHold() ||', 'return (issuerHold() ||', MU, 'test_O8_split_frozenUntilThe48hForcedRelease'),
    ('O8 a scheduled change is not frozen', O, 'issuerHold() || !ok || current != seenMultiplier, at);', 'issuerHold() || current != seenMultiplier, at);', MU, 'test_O8_dividendStep_frozenFromScheduleToSync_thenPricedUnchanged'),
    ('O8 a step just above small released', O, 'if (!pendingRelease && step <= SMALL_STEP) {', 'if (!pendingRelease && step <= SMALL_STEP + 1) {', MU, 'test_O8_stepJustAboveSmallIsStrict'),
    ('O8 small steps never add up', O, SETTLE, 'if (!pendingRelease) baseMultiplier = seenMultiplier;', MU, 'test_O8_smallStepsAddUpUntilTheLastOneSettles'),
    ('O8 the base never moves on a settled change', O, SETTLE, '', MU, 'test_O8_aChangeADayLaterIsMeasuredFromTheSettledOne'),
    ('O8 settle in wall time', O, SETTLE, SETTLE.replace('calendar.openTime(syncedAt, at > syncedAt ? at : syncedAt)', '(at > syncedAt ? at - syncedAt : 0)'), MU, 'test_O8_aWeekendDoesNotSettleAChange'),
    ('W8b L4 settle measured to the call', O, SETTLE, SETTLE.replace('at > syncedAt ? at : syncedAt)', 'block.timestamp)'), MU, 'test_O8_smallStepsAddUpUntilTheLastOneSettles'),
    ('O8e force before 48 h', O, 'if (block.timestamp < eta || block.timestamp > eta + FORCE_EXPIRY) revert TooEarly();', 'if (block.timestamp > eta + FORCE_EXPIRY) revert TooEarly();', MU, 'test_O8_split_frozenUntilThe48hForcedRelease'),
    ('O8e force never expires', O, 'if (block.timestamp < eta || block.timestamp > eta + FORCE_EXPIRY) revert TooEarly();', 'if (block.timestamp < eta) revert TooEarly();', MU, 'test_O8_force_onlyWhilePending_cancellable_expires_boundToOneFreeze'),
    ('O8e force not bound to the freeze', O, 'if (eta == 0 || forceId != freezeId || id != freezeId) revert NoForce();', 'if (eta == 0 || id != freezeId) revert NoForce();', MU, 'test_O8_force_onlyWhilePending_cancellable_expires_boundToOneFreeze'),
    ('W8b L1 proposal names no freeze', O, '        if (id != freezeId) revert NoForce();\n        forceEta', '        forceEta', W1, 'test_heldProposeForceDoesNotLandOnTheNextFreeze'),
    ('W8b L1 release names no freeze', O, 'if (eta == 0 || forceId != freezeId || id != freezeId) revert NoForce();', 'if (eta == 0 || forceId != freezeId) revert NoForce();', W1, 'test_releaseNamesItsFreeze'),
    ('W8b L2 unreadable effectiveAt fails open', O, 'return (ok1 && ok2 && ok3 && current == next', 'return (ok1 && ok2 && current == next', W2, 'test_unreadableEffectiveAtFailsClosed'),
    ('O8e anyone proposes', O, """    function proposeForce(uint32 id) external {
        if (msg.sender != governor) revert NotGovernor();""", '    function proposeForce(uint32 id) external {', MU, 'test_O8_split_frozenUntilThe48hForcedRelease'),
    ('O8e the base stays after a release', O, '        baseMultiplier = current;\n        emit Released();', '        emit Released();', MU, 'test_O8_split_frozenUntilThe48hForcedRelease'),
    ('O8e a second change keeps the old proposal', O, '        ++freezeId; // a forced', '        // a forced', MU, 'test_O8_reverseSplitAndSecondChangeWhilePending'),
    ('O9 Morpho blocked is not a hold', O, """            || _flag(registry, abi.encodeWithSignature("isBlocked(address)", morpho));""", ';', MU, 'test_O9_everyIssuerHoldIsUnpriced'),
    ('O9 an unreadable flag is not a hold', O, 'return !ok || v != 0;', 'return ok && v != 0;', MU, 'test_O9_anUnreadableFlagIsAHold'),
    ('config rule: SGOV JUMP 15%', DC, 'RobinhoodConfig.CL_SGOV, false, 200,', 'RobinhoodConfig.CL_SGOV, false, 1500,', SR, 'test_R1_everyMarket'),
    ('config: CRCL SESSION_ROUNDS off', DC, 'RobinhoodConfig.CL_CRCL, true, 500,', 'RobinhoodConfig.CL_CRCL, false, 500,', SR, 'test_R2_valuesTheOracleAccepts_sessionRounds_andTheOperatorIsNotTheSafe'),
    # goal audit GLP-5: SET_OFFSETS bound to the table it replaces
    ('GLP-5 kept count not checked', C, '            if (kept != _kept(today)) revert BadOffset(kept);\n', '', 'test/unit/GoalDCalendarOffsets.t.sol', 'testFuzz_F6_offsetsApplyDate'),
    ('K5 fast close by anyone', C, 'function closeDay(uint32 day) external onlyGovernor {', 'function closeDay(uint32 day) external {', K, 'test_K5_closeDayRefusedOnceTheSessionStarted_andForStrangers'),
    ('K5 closeDay mid-session (S12)', C, 'uint256 open = uint256(day) * 1 days + offsetOf(day) + OPEN_SEC;', 'uint256 open = uint256(day) * 1 days + offsetOf(day) + CLOSE_SEC;', K, 'test_K5_closeDayRefusedOnceTheSessionStarted_andForStrangers'),
    ('K5 closeDay mid-session (fuzz)', C, 'uint256 open = uint256(day) * 1 days + offsetOf(day) + OPEN_SEC;', 'uint256 open = uint256(day) * 1 days + offsetOf(day) + CLOSE_SEC;', K, 'testFuzz_K5_closeDayOnlyRemovesPricedTime'),
    ('K6 the timelock sets today', C, "if (list[i] <= today || wd == 0 || wd == 6) revert BadDay(list[i]);", "if (list[i] < today || wd == 0 || wd == 6) revert BadDay(list[i]);", K, 'testFuzz_K6_timelockNeverTouchesTodayOrBefore'),
    ('K7 any offset', C, 'if (day <= prev || (off != 0 && off != 4 hours && off != 5 hours)) revert BadOffset(list[i]);', 'if (day <= prev) revert BadOffset(list[i]);', K, 'test_K7_badOffsetsRefused_andFutureEntriesReplaced'),
    ('K7 an offset from today', C, 'uint256 prev = today;', 'uint256 prev = today - 1;', K, 'testFuzz_K7_offsetsMoveFutureWindowsOnly'),
    ('K7 the table is ignored', C, 'if (uint32(e) != 0) return uint32(e);', '', K, 'test_K7_permanentDaylightTime_thenBackToTheRule'),
    ('K7 future entries are not replaced', C, 'while (_offsets.length > keep) _offsets.pop();', '', K, 'test_K7_badOffsetsRefused_andFutureEntriesReplaced'),
]


sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
import mutlib  # the shared parser: a harness error is an ERROR (exit 1), never a kill; killed = the named test failed


def _forge(tmp, tfile, pattern):
    return mutlib.forge(['--use', 'solar', '--no-dynamic-test-linking', '--out', '/tmp/solar-d1so-mut', '--cache-path',
                         '/tmp/solar-d1so-mut-cache', '--match-path', tfile, '--match-test', pattern], cwd=tmp)


def main():
    """[--offline] [filter]. --offline leaves the fork rows out (stated in the summary); without it a fork row needs
    ROBINHOOD_RPC_URL, and a fork row that cannot run is an ERROR (an internal review: a skipped row is never a kill)."""
    args = sys.argv[1:]
    offline = '--offline' in args
    args = [a for a in args if a != '--offline']
    flt = args[0] if args else ''
    rpc = os.environ.get('ROBINHOOD_RPC_URL')
    rows = [m for m in MUTANTS if not flt or flt in m[0] or flt in m[5]]
    left_out = [m for m in rows if offline and m[4] in (FK, FM)]
    rows = [m for m in rows if m not in left_out]
    if not rows:
        print(f'ERROR: no row matches {flt!r}')
        sys.exit(1)
    tmp = tempfile.mkdtemp(prefix='d1so-mut-')
    for d in ('src', 'test', 'script'):
        shutil.copytree(os.path.join(ROOT, d), os.path.join(tmp, d))
    for f in ('foundry.toml', 'remappings.txt'):
        shutil.copy(os.path.join(ROOT, f), tmp)
    os.symlink(os.path.join(ROOT, 'lib'), os.path.join(tmp, 'lib'))
    bad = 0
    out = []
    # Baseline: every named test runs and passes on the unmutated copy (a test failing on clean code would kill every row).
    for tfile in sorted({m[4] for m in rows}):
        if tfile in (FK, FM) and not rpc:
            continue
        names = sorted({m[5] for m in rows if m[4] == tfile})
        try:
            ran, failed = _forge(tmp, tfile, '^(' + '|'.join(names) + ')[(]')
        except mutlib.HarnessError as e:
            print(f'ERROR (baseline, {tfile}): {e}')
            sys.exit(1)
        if failed or set(names) - ran:
            print(f'ERROR (baseline, {tfile}): failing {sorted(failed)}, not run {sorted(set(names) - ran)}')
            sys.exit(1)
    for name, path, old, new, tfile, test in rows:
        if tfile in (FK, FM) and not rpc:
            out.append((name, test, 'ERROR: fork row not run (no ROBINHOOD_RPC_URL; pass --offline to leave the fork rows out)'))
            bad += 1
            print(out[-1], flush=True)
            continue
        src = open(os.path.join(ROOT, path)).read()
        if src.count(old) != 1:
            out.append((name, test, f'ERROR: text found {src.count(old)} times'))
            bad += 1
            continue
        open(os.path.join(tmp, path), 'w').write(src.replace(old, new))
        try:
            ran, failed = _forge(tmp, tfile, '^' + test + '[(]')
            if test in failed:
                res = 'killed'
            elif test in ran:
                res = 'SURVIVED'
                bad += 1
            else:
                res = 'ERROR: the named test did not run'
                bad += 1
        except mutlib.HarnessError as e:
            res = f'ERROR: {e}'[:160]
            bad += 1
        finally:
            open(os.path.join(tmp, path), 'w').write(src)
        out.append((name, test, res))
        print(out[-1], flush=True)
    shutil.rmtree(tmp)
    killed = sum(1 for r in out if r[2] == 'killed')
    print(f'\nstock-oracle: {killed}/{len(rows)} killed by the named test, {bad} not killed'
          + (f'; {len(left_out)} fork rows left out (--offline)' if left_out else ''))
    print('\n| Broken variant | Test | Result |\n|---|---|---|')
    for n, t, res in out:
        print(f'| {n} | `{t}` | {res} |')
    sys.exit(1 if bad or killed != len(rows) else 0)


main()
