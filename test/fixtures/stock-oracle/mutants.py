#!/usr/bin/env python3
"""Mutation check for the StockOracle / MarketCalendar2 property tests: each property test must FAIL on a deliberately
broken variant of the contract.

    python3 -I test/fixtures/stock-oracle/mutants.py [filter]        (from the repo root; Solar, a temp copy, ~2 min)

For every row: copy the repo's src/ test/ script/ to a temp dir (lib symlinked), apply ONE textual change to the contract,
run the named test, and require it to fail. A row whose text is not found, or whose test still passes, is an error.
Fork rows run only with ROBINHOOD_RPC_URL set.
"""
import os, sys, shutil, subprocess, tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), '..', '..', '..'))
O = 'src/stocks/StockOracle.sol'
C = 'src/stocks/MarketCalendar2.sol'
U = 'test/unit/StockOracle.t.sol'
MU = 'test/unit/StockOracleMultiplier.t.sol'
K = 'test/unit/MarketCalendar2.t.sol'
RP = 'test/unit/StockOracleReplay.t.sol'
FK = 'test/fork/StockOracle.fork.t.sol'
MC = 'test/unit/StockOracleMedianClose.t.sol'
SL = 'test/unit/StockOracleSoftLine.t.sol'
SR = 'test/unit/StocksConfigRules.t.sol'
FS = 'test/unit/FixReview2StockMedian.t.sol'
DC = 'script/DeployConfig.sol'
W7R = 'test/unit/StockOracleW7Recheckpoint.t.sol'
RH = 'test/unit/StockOracleRiseHold.t.sol'
XR = 'test/unit/StockOracleRecoveryCrossing.t.sol'
OP = 'test/unit/StockOracleOpenPrint.t.sol'
MG = 'test/unit/StockOracleMondayGap.t.sol'
D16 = '            if (at >= open && oldest < open) revert OpenGrace();\n'
D16L = 'if (at >= open && oldest < open) revert OpenGrace();'

LATEST_BAD = '''        if (answer <= 0 || uint256(answer) > MAX_ANSWER) revert BadAnswer();
        if (at == 0 || at > block.timestamp) revert BadTime();'''
MUTANTS = [
    # (property, file, old, new, test file, test name)
    ('O1 zero answer priced', O, LATEST_BAD, LATEST_BAD.replace('answer <= 0', 'answer < 0'), U, 'test_O1_zeroNegativeAndGarbageAnswersRevert'),
    ('O1 garbage answer priced', O, LATEST_BAD, LATEST_BAD.replace(' || uint256(answer) > MAX_ANSWER', ''), U, 'test_O1_zeroNegativeAndGarbageAnswersRevert'),
    ('O1 garbage answer priced (fuzz)', O, LATEST_BAD, LATEST_BAD.replace(' || uint256(answer) > MAX_ANSWER', ''), U, 'testFuzz_O1_neverZeroNeverGarbage'),
    ('O1 scale off by 10', O, 'MORPHO_SCALE_DECIMALS + loanDec - tokenDec - feedDec);', 'MORPHO_SCALE_DECIMALS + loanDec - tokenDec - feedDec - 1);', U, 'test_O1_scaleIsMorphos1e36'),
    ('O1 scale off by 10 (live Morpho)', O, 'MORPHO_SCALE_DECIMALS + loanDec - tokenDec - feedDec);', 'MORPHO_SCALE_DECIMALS + loanDec - tokenDec - feedDec - 1);', FK, 'test_fork_F2_F3_F4_F5_morphoMarket'),
    ('O2 no clamp above', O, 'return (v < cap ? v : cap) * SCALE;', 'return v * SCALE;', U, 'test_O2_exactEdges'),
    ('O2 no clamp above (fuzz)', O, 'return (v < cap ? v : cap) * SCALE;', 'return v * SCALE;', U, 'testFuzz_O2_sessionFollowsClampsOrRefuses'),
    ('O2 priced below the range', O, 'if (a * BPS < c * (BPS - DOWN)) revert BelowRange();', '', U, 'test_O2_exactEdges'),
    ('O2 priced below the range (fuzz)', O, 'if (a * BPS < c * (BPS - DOWN)) revert BelowRange();', '', U, 'testFuzz_O2_sessionFollowsClampsOrRefuses'),
    ('O3 off-session rise priced', O, 'return (h < c ? h : c) * SCALE;', 'return h * SCALE;', U, 'test_O3_offSessionRiseIsCappedAtTheClose'),
    ('O3 off-session rise priced (fuzz)', O, 'return (h < c ? h : c) * SCALE;', 'return h * SCALE;', U, 'testFuzz_O3_O4_boundsAgainstHeldAnswers'),
    ('O3 off-session rise priced (replay)', O, 'return (h < c ? h : c) * SCALE;', 'return h * SCALE;', RP, 'test_replay_USO'),
    ('O4 no hold: latest answer off-session', O, '_walk(id, a, at, block.timestamp - HOLD, lastClose, c == 0);', '_walk(id, a, at, block.timestamp, lastClose, c == 0);', U, 'test_O4_dipShorterThanHoldIsIgnored_longerIsFollowed'),
    ('O4 no hold (replay, 2026-10-20)', O, '_walk(id, a, at, block.timestamp - HOLD, lastClose, c == 0);', '_walk(id, a, at, block.timestamp, lastClose, c == 0);', RP, 'test_replay_night20261020_falsePrintsIgnored'),
    ('O4 no hold (replay, TSLA)', O, '_walk(id, a, at, block.timestamp - HOLD, lastClose, c == 0);', '_walk(id, a, at, block.timestamp, lastClose, c == 0);', RP, 'test_replay_TSLA'),
    ('O4 the answer standing at the window start is dropped', O, 'if (uint256(answer) > h) h = uint256(answer);', 'if (t > windowStart && uint256(answer) > h) h = uint256(answer);', U, 'test_O4_dipShorterThanHoldIsIgnored_longerIsFollowed'),
    ('O4 standing answer dropped (fuzz)', O, 'if (uint256(answer) > h) h = uint256(answer);', 'if (t > windowStart && uint256(answer) > h) h = uint256(answer);', U, 'testFuzz_O3_O4_boundsAgainstHeldAnswers'),
    ('O4 no outer bound', O, 'if ((a > c ? a - c : c - a) * BPS > c * BOUND) revert OutOfBound();', '', U, 'test_O4_dipShorterThanHoldIsIgnored_longerIsFollowed'),
    ('O4 no outer bound (fuzz)', O, 'if ((a > c ? a - c : c - a) * BPS > c * BOUND) revert OutOfBound();', '', U, 'testFuzz_O3_O4_boundsAgainstHeldAnswers'),
    ('O5 no open grace', O, 'if (at < open && block.timestamp < uint256(open) + OPEN_GRACE) revert OpenGrace();', '', U, 'test_O5_sessionLiveness'),
    ('O5 open grace never ends', O, 'if (at < open && block.timestamp < uint256(open) + OPEN_GRACE) revert OpenGrace();', 'if (at < open) revert OpenGrace();', U, 'test_O5_sessionLiveness'),
    ('O5 no 20:00 grace', O, 'if (block.timestamp < uint256(extendedStart) + EXTENDED_GRACE) revert EveningGrace();', '', U, 'test_O5_offSessionLiveFrom2015'),
    ('O5 no 20:00 grace (replay)', O, 'if (block.timestamp < uint256(extendedStart) + EXTENDED_GRACE) revert EveningGrace();', '', RP, 'test_replay_night20261020_falsePrintsIgnored'),
    ('O5 walk cannot find the close (limit 127)', O, 'uint256 public constant MAX_ROUNDS = 128;', 'uint256 public constant MAX_ROUNDS = 127;', U, 'test_O5_beyondMaxRounds_oneCheckpointByAnyone'),
    ('O6 regular-hours market priced off-session', O, 'if (kind == K_CLOSED || (kind != K_REGULAR && !HOURS24)) revert Closed();', 'if (kind == K_CLOSED) revert Closed();', U, 'testFuzz_O6_closedIsClosed'),
    ('O6 priced while closed', O, 'if (kind == K_CLOSED || (kind != K_REGULAR && !HOURS24)) revert Closed();', 'if (kind != K_REGULAR && !HOURS24) revert Closed();', U, 'test_O6_weekendHolidayAndFastClose'),
    ('O6 priced while closed (replay)', O, 'if (kind == K_CLOSED || (kind != K_REGULAR && !HOURS24)) revert Closed();', 'if (kind != K_REGULAR && !HOURS24) revert Closed();', RP, 'test_replay_SPY'),
    ('O7 no staleness bound', O, 'if (block.timestamp - at > MAX_AGE && calendar.openTime(at, block.timestamp) > MAX_AGE) revert Stale();', '', U, 'test_O7_ageIsOpenMarketTime'),
    ('O7 wall-clock age', O, 'if (block.timestamp - at > MAX_AGE && calendar.openTime(at, block.timestamp) > MAX_AGE) revert Stale();', 'if (block.timestamp - at > MAX_AGE) revert Stale();', U, 'test_O7_ageIsOpenMarketTime'),
    ('O7 max age one heartbeat', O, 'uint256 public constant MAX_AGE = 49 hours;', 'uint256 public constant MAX_AGE = 25 hours;', U, 'test_O7_oneMissedHeartbeatAnywhere_2026to2028'),
    ('O7 future-dated round', O, LATEST_BAD, LATEST_BAD.replace(' || at > block.timestamp', ''), U, 'test_O7_undatedAndFutureDatedRoundsRevert'),
    ('O7 undated round', O, LATEST_BAD, LATEST_BAD.replace('at == 0 || ', ''), U, 'test_O7_undatedAndFutureDatedRoundsRevert'),
    ('O8 a scheduled change does not freeze', O, 'return (ok1 && ok2 && current == next, current);', 'return (ok1 && ok2, current);', MU, 'test_O8_dividendStep_frozenFromScheduleToSync_thenPricedUnchanged'),
    ('O8 an unrecorded change does not freeze', O, 'return !ok || current != seenMultiplier;', 'return !ok;', MU, 'test_O8_dividendStep_frozenFromScheduleToSync_thenPricedUnchanged'),
    ('O8 an unrecorded change does not freeze (orderings)', O, 'return !ok || current != seenMultiplier;', 'return !ok;', MU, 'testFuzz_O8_frozenUnderEveryOrdering'),
    ('O8 multiplied by the multiplier', O, 'return (v < cap ? v : cap) * SCALE;', 'return (v < cap ? v : cap) * SCALE * seenMultiplier / WAD;', MU, 'test_O8_dividendStep_frozenFromScheduleToSync_thenPricedUnchanged'),
    ('O8 every step released by sync', O, 'if (!pendingRelease && step <= SMALL_STEP) {', 'if (!pendingRelease) {', MU, 'test_O8_stepJustAboveSmallIsStrict'),
    ('O8 small steps do not accumulate', O, 'emit MultiplierSeen(current, step, false);', 'baseMultiplier = current; emit MultiplierSeen(current, step, false);', MU, 'test_O8_smallStepsAccumulateUntilACheckpoint'),
    ('O8 released by an answer before the next open', O, 'if (at < releaseFrom) revert TooEarly();', '', MU, 'test_O8_split_releasedOnlyByAContinuousAnswerAfterTheNextOpen'),
    ('O8 released before the next open (orderings)', O, 'if (at < releaseFrom) revert TooEarly();', '', MU, 'testFuzz_O8_frozenUnderEveryOrdering'),
    # on SGOV's recorded step either guard alone refuses the 11-02 04:00 answer (it is early AND 0.24% off); both removed:
    ('O8 strict release with neither guard (replay, SGOV)', O, """        if (at < releaseFrom) revert TooEarly();
        uint256 p = preClose;
        if (p == 0) revert NoClose();
        if ((a > p ? a - p : p - a) * WAD > uint256(band) * p) revert NotContinuous();""", '', RP, 'test_replay_SGOV_strictRule_notReleasedByTheFirstAnswerAfterTheStep'),
    ('O8 released by a discontinuous answer', O, 'if ((a > p ? a - p : p - a) * WAD > uint256(band) * p) revert NotContinuous();', '', MU, 'test_O8_split_releasedOnlyByAContinuousAnswerAfterTheNextOpen'),
    ('O8 band = the whole step', O, 'uint256 public constant BAND_OF_STEP = 0.4e18;', 'uint256 public constant BAND_OF_STEP = 1e18;', MU, 'test_O8_stockDividendWithALargeRealMove'),
    ('O8 released while the issuer holds', O, 'if (!ok || current != seenMultiplier || issuerHold()) revert MultiplierPending();', 'if (!ok || current != seenMultiplier) revert MultiplierPending();', MU, 'test_O8_releaseRefusedWhileTheIssuerHolds'),
    ('O8 forced release without the delay', O, 'if (block.timestamp < eta || block.timestamp > eta + FORCE_EXPIRY) revert TooEarly();', 'if (block.timestamp > eta + FORCE_EXPIRY) revert TooEarly();', MU, 'test_O8_split_feedNeverCorrected_staysFrozen_until48hForce'),
    ('O8 forced release by anyone', O, '''    function proposeForce() external {
        if (msg.sender != governor) revert NotGovernor();''', '    function proposeForce() external {', MU, 'test_O8_split_feedNeverCorrected_staysFrozen_until48hForce'),
    ('O8 forced release of another freeze', O, 'if (eta == 0 || forceId != freezeId) revert NoForce();', 'if (eta == 0) revert NoForce();', MU, 'test_O8_force_onlyWhilePending_cancellable_expires_boundToOneFreeze'),
    ('O8 force proposed with nothing pending', O, '''        if (msg.sender != governor) revert NotGovernor();
        if (!pendingRelease) revert NotPending();
        forceEta''', '''        if (msg.sender != governor) revert NotGovernor();
        forceEta''', MU, 'test_O12_parametersAreImmutable_andTheGovernorHasOneInput'),
    ('O9 a blocked Morpho is priced', O, '''
            || _flag(registry, abi.encodeWithSignature("isBlocked(address)", morpho));''', ';', MU, 'test_O9_everyIssuerHoldIsUnpriced'),
    ('O9 the oracle flag is ignored', O, ' || _flag(token, abi.encodeWithSignature("oraclePaused()"))', '', MU, 'test_O9_everyIssuerHoldIsUnpriced'),
    ('O9 the oracle flag is ignored (live token)', O, ' || _flag(token, abi.encodeWithSignature("oraclePaused()"))', '', FK, 'test_fork_F2_F3_F4_F5_morphoMarket'),
    ('O9 an unreadable flag is not a hold', O, 'return !ok || v != 0;', 'return ok && v != 0;', MU, 'test_O9_anUnreadableFlagIsAHold'),
    ('O10 unbounded walk', O, '''            if (++reads > MAX_ROUNDS) {
                if (inWindow) revert TooManyRounds();
                revert NoClose();
            }''', '            ++reads;', U, 'test_O10_walkIsBoundedAt128'),
    ('O10 reads past the window', O, 'if (t <= windowStart) inWindow = false;', 'if (t < windowStart - 1 hours) inWindow = false;', U, 'test_O10_typicalWalkReadsFewRounds'),
    ('O10 a hole is read as a round', O, 'if (!ok || t == 0 || t > at) revert BadRound();\n            at = t;', 'if (!ok || t > at) revert BadRound();\n            at = t;', U, 'test_O10_holeOrBadAnswerInsideTheWindowReverts'),
    ('O10 a zero answer inside the window', O, '''            if (inWindow || sample) {
                if (answer <= 0 || uint256(answer) > MAX_ANSWER) revert BadAnswer();''', '''            if (inWindow || sample) {
                if (answer < 0 || uint256(answer) > MAX_ANSWER) revert BadAnswer();''', U, 'test_O10_holeOrBadAnswerInsideTheWindowReverts'),
    ('O10 the walk leaves the phase', O, 'if (n <= 1) revert PhaseTooYoung(); // the phase is younger than the window or the close\'s samples', 'if (n <= 1) break;', U, 'test_O10_phaseChange_offSessionWaitsHold_sessionDoesNot'),
    ('checkpoint: a round after the first sample instant', O, 'if (!ok || at == 0 || at > lastClose - CLOSE_WINDOW) revert BadRound();', 'if (!ok || at == 0) revert BadRound();', U, 'testFuzz_checkpoint_onlyTheFirstSampleRound'),
    ('checkpoint: an older round', O, """            } else if (j == 0) {
                revert BadRound(); // `roundId` is not the round held at the first sample instant
            }""", '            }', U, 'testFuzz_checkpoint_onlyTheFirstSampleRound'),
    ('checkpoint: while frozen', O, '''    function checkpoint(uint80 roundId) external {
        if (frozen()) revert Frozen();''', '    function checkpoint(uint80 roundId) external {', U, 'test_checkpoint_edges'),
    ('checkpoint: an old phase after the new one began', O, 'if (!hasA || tA >= tB) return (b, aB, tB);', 'if (!hasA) return (b, aB, tB);', U, 'test_checkpoint_walksAcrossAProxyPhaseChange'),
    # (a hole on the forward walk: `if (!hasA) revert BadRound();` is defensive; without it the hole reads updatedAt 0 and
    #  `nAt < at` refuses it with the same error: an equivalent mutant, not listed)
    ('checkpoint: the walk forward is unbounded', O, 'if (++reads > MAX_ROUNDS) revert TooManyRounds();\n            if (nAt < at) revert BadRound();', '++reads;\n            if (nAt < at) revert BadRound();', MC, 'test_checkpoint_walkForwardIsBounded'),
    # ---- the median close
    ('M C = the highest sample', O, 'return v[SAMPLES / 2];', 'return v[SAMPLES - 1];', MC, 'test_D1b_oneWrongHighRoundAtTheClose_isNotPriced'),
    ('M C = the lowest sample', O, 'return v[SAMPLES / 2];', 'return v[0];', MC, 'test_D1_oneWrongLowRoundAtTheClose_isNotTheAnchor'),
    ('M C = the lowest sample (fuzz)', O, 'return v[SAMPLES / 2];', 'return v[0];', MC, 'testFuzz_M1_M3_wrongRoundsCannotMoveC'),
    ('M unsorted: C = the 15:45 sample', O, """            for (; k != 0 && v[k - 1] > x; --k) {
                v[k] = v[k - 1];
            }
            v[k] = x;
        }
        return v[SAMPLES / 2];""", """        }
        return v[SAMPLES / 2];""", MC, 'testFuzz_M1_M3_wrongRoundsCannotMoveC'),
    ('M one sample (the close itself)', O, 'uint256 public constant SAMPLES = 7;', 'uint256 public constant SAMPLES = 1;', MC, 'test_D1_oneWrongLowRoundAtTheClose_isNotTheAnchor'),
    ('M samples 1 min apart', O, 'uint256 public constant SAMPLE_STEP = 5 minutes;', 'uint256 public constant SAMPLE_STEP = 1 minutes;', MC, 'testFuzz_M2_realMoveThatHoldsSetsC'),
    ('M samples 1 min apart (early close)', O, 'uint256 public constant SAMPLE_STEP = 5 minutes;', 'uint256 public constant SAMPLE_STEP = 1 minutes;', MC, 'test_M5_earlyCloseSamplesBefore1300'),
    ('M the walk takes the close sample from the latest only', O, '        while (j != 0 && at <= lastClose - (SAMPLES - j) * SAMPLE_STEP) v[--j] = a;', '        if (j != 0 && at <= lastClose) v[--j] = a;', MC, 'test_M3_latestRoundHoldsSeveralSamples'),
    ('M the walk and the checkpoint disagree', O, '        uint256 c = _median(v);\n', '        uint256 c = v[SAMPLES - 1];\n', MC, 'testFuzz_M1_M3_wrongRoundsCannotMoveC'),
    ('M the checkpoint keeps a sample with a bad answer', O, """            if (holds) {
                if (answer <= 0 || uint256(answer) > MAX_ANSWER) revert BadAnswer();""", '            if (holds) {', U, 'test_checkpoint_edges'),
    ('checkpoint: stored close used for another close', O, 'uint256 c = closeTime == lastClose ? closeAnswer : 0;', 'uint256 c = closeTime != 0 ? closeAnswer : 0;', U, 'test_checkpoint_storedCloseIsUsedOnlyForItsClose'),
    # ---- calendar
    ('K1 regular open 09:00', C, 'OPEN_SEC = 9 hours + 30 minutes;', 'OPEN_SEC = 9 hours;', K, 'testFuzz_K1_edgesOfTheRegularSession'),
    ('K1 daylight saving ends a week late', C, 'return day >= start && day < end;', 'return day >= start && day < end + 7;', K, 'test_K2_daylightSavingSundays'),
    ('K2 the window starts at midnight', C, 'WINDOW_LEAD = 4 hours;', 'WINDOW_LEAD = 0 hours;', K, 'test_K2_weekInEdt'),
    ('K2 Saturday trades', C, 'return wd != 0 && wd != 6 && status != CLOSED_DAY;', 'return wd != 0 && status != CLOSED_DAY;', K, 'test_K2_weekInEdt'),
    ('K2 a holiday trades', C, 'return wd != 0 && wd != 6 && status != CLOSED_DAY;', 'return wd != 0 && wd != 6;', K, 'test_K2_holidayAndEarlyClose'),
    ('K2 early-close window runs to 20:00', C, 'EARLY_END_SEC = 17 hours;', 'EARLY_END_SEC = 20 hours;', K, 'test_K2_holidayAndEarlyClose'),
    ('K2 the calendar feeds the oracle (replay)', C, 'WINDOW_LEAD = 4 hours;', 'WINDOW_LEAD = 3 hours;', RP, 'test_replay_SPY'),
    ('K3 last close skips a day', C, 'for (uint256 k = 1; k <= LOOK_DAYS && k <= day; ++k) {', 'for (uint256 k = 2; k <= LOOK_DAYS && k <= day; ++k) {', K, 'testFuzz_K3_lastCloseIsTheMostRecent'),
    ('K3 a close in the future', C, 'if (close <= ts) return uint64(close);', 'return uint64(close);', K, 'testFuzz_K3_lastCloseIsTheMostRecent'),
    ('K4 open time misses the window begun the day before', C, '        if (first != 0) --first;\n', '', K, 'testFuzz_K4_openTimeMeasuresTheWindows'),
    ('K4 open time counts closed time', C, '''            if (s < from) s = from;
            if (e > to) e = to;''', '''            s = from;
            e = to;''', K, 'test_K4_openTimeOverAWeekendAndAHoliday'),
    ('K5 fast close after the close', C, 'if (block.timestamp >= close || day > block.timestamp / 1 days + FAST_CLOSE_DAYS) revert BadDay(day);', 'if (day > block.timestamp / 1 days + FAST_CLOSE_DAYS) revert BadDay(day);', K, 'test_K5_closeDayRefusedAfterTheClose_andForStrangers'),
    ('K5 fast close after the close (fuzz)', C, 'if (block.timestamp >= close || day > block.timestamp / 1 days + FAST_CLOSE_DAYS) revert BadDay(day);', 'if (day > block.timestamp / 1 days + FAST_CLOSE_DAYS) revert BadDay(day);', K, 'testFuzz_K5_closeDayOnlyRemovesPricedTime'),
    ('O1 DOWN of 100% accepted (a later config case: the test checked only its first before a review before wave 7)', O, ' || c.down == 0 || c.down >= BPS', ' || c.down == 0', U, 'test_O1_badConfigRefused'),
    # The SOFT line: StockOracleSoftLine.t.sol, StocksConfigRules.t.sol R3.
    # (a, `l` renamed `m`: the held median)
    ('D8 no soft line: a glitch past it prices at once', O, 'if (a * BPS < c * (BPS - SOFT)) {', 'if (false) {', SL, 'test_S1_oneGlitchRoundNeverPricesUnderTheSoftLine'),
    ('D8 no soft line (fuzz)', O, 'if (a * BPS < c * (BPS - SOFT)) {', 'if (false) {', SL, 'testFuzz_S1_S3_S4_glitchPlacements'),
    ('D8 no hold: the latest answer under the line', O, '(uint256 m, uint256 oldest) = _dropMedian(id, a, at);', '(uint256 m, uint256 oldest) = (a, at);', SL, 'test_S1_oneGlitchRoundNeverPricesUnderTheSoftLine'),
    ('D8 a held drop never prices', O, 'if (m * BPS >= c * (BPS - SOFT)) revert DropNotHeld();', 'revert DropNotHeld();', SL, 'testFuzz_S2_realCrashPricesWithinTwoStepsPlusOneRound'),
    ('D8 held price = the latest (lowest) answer', O, '                return (m > a ? m : a) * SCALE;', '                return a * SCALE;', FS, 'test_FR2S_steadyFallStaysInsideTheIncentive'),
    ('D8 held price = the latest (fuzz)', O, '                return (m > a ? m : a) * SCALE;', '                return a * SCALE;', SL, 'testFuzz_S1_S3_S4_glitchPlacements'),
    ('D8 the hold 15 min (DROP_STEP 225 s)', O, 'uint256 public constant DROP_STEP = 75 seconds;', 'uint256 public constant DROP_STEP = 225 seconds;', SL, 'testFuzz_S2_realCrashPricesWithinTwoStepsPlusOneRound'),
    # the held median (a review before wave 7): FixReview2StockMedian.t.sol.
    ('D9b the highest held sample (the rule before the fix): a stray tick restarts the hold', O, '        return (v[DROP_SAMPLES / 2], at);', '        return (v[DROP_SAMPLES - 1], at);', FS, 'test_FR2S_flappingAroundTheSoftLinePrices'),
    ('D9b the highest held sample: the price lags 300 s', O, '        return (v[DROP_SAMPLES / 2], at);', '        return (v[DROP_SAMPLES - 1], at);', FS, 'test_FR2S_steadyFallStaysInsideTheIncentive'),
    ('D9b the lowest held sample: one glitch prices', O, '        return (v[DROP_SAMPLES / 2], at);', '        return (v[0], at);', SL, 'test_S1_oneGlitchRoundNeverPricesUnderTheSoftLine'),
    ('D9b three samples (a 150 s hold)', O, 'uint256 public constant DROP_SAMPLES = 5;', 'uint256 public constant DROP_SAMPLES = 3;', SL, 'test_S1_oneGlitchRoundNeverPricesUnderTheSoftLine'),
    ('D9b a median past DOWN prices', O, '            if (m * BPS < c * (BPS - DOWN)) revert BelowRange();\n', '', SL, 'test_S3_hardBandAndAboveTheSoftLineUnchanged'),
    ('D9b the median even when the latest answer is higher (a rebound under-prices)', O, '                return (m > a ? m : a) * SCALE;', '                return m * SCALE;', SL, 'testFuzz_S1_S3_S4_glitchPlacements'),
    ('D9b the samples skip the round standing at an instant', O, '            while (at > s) {', '            while (at >= s) {', FS, 'testFuzz_FR2S_nonReversingFallPricesAtTheAnswerHeld150sAgo'),
    ('D9b no round cap in the sample walk', O, '                if (++reads > MAX_ROUNDS) revert TooManyRounds();\n                (bool ok, int256 answer, uint256 t) = _round(uint80(phase | --n));\n                if (!ok || t == 0 || t > at) revert BadRound();\n                if (answer <= 0', '                (bool ok, int256 answer, uint256 t) = _round(uint80(phase | --n));\n                if (!ok || t == 0 || t > at) revert BadRound();\n                if (answer <= 0', SL, 'test_S2_tooManyRoundsInTheWindowFailsClosed'),
    ('D8 SOFT above DOWN accepted', O, 'c.soft == 0 || c.soft > c.down', 'c.soft == 0', SL, 'test_S0_softLineConfig'),
    ('D8 a market with SOFT past the over-lend bound', DC, 'RobinhoodConfig.CL_MSTR, false, 0, 1000, 2000, 6000, 3500,', 'RobinhoodConfig.CL_MSTR, false, 0, 1000, 2000, 6000, 500,', SR, 'test_R3_softLine_everyMarket'),
    ('D9b R4 a fourth market past its incentive (SPY with a held region)', DC, 'RobinhoodConfig.CL_SPY, true, 3600, 800, 1000, 2000, 2000,', 'RobinhoodConfig.CL_SPY, true, 3600, 800, 1000, 2000, 500,', SR, 'test_R4_priceOverLatest_everyMarket'),
    ('D8 a widened DOWN with no held region', DC, 'false, 0, 300, 100, 1200, 300, 0.86e18', 'false, 0, 300, 100, 1200, 1200, 0.86e18', SR, 'test_R3_softLine_everyMarket'),
    # A review before wave 7: R4 states every market's worst ratio in AND off session (StocksConfigRules).
    ('W1 R4 SPY off session inside its incentive (BOUND 6%)', DC, 'RobinhoodConfig.CL_SPY, true, 3600, 800,', 'RobinhoodConfig.CL_SPY, true, 3600, 600,', SR, 'test_R4_priceOverLatest_everyMarket'),
    ('W1 R4 a second off-session market past its incentive (AAPL BOUND 12%)', DC, 'RobinhoodConfig.CL_AAPL, true, 3600, 1000,', 'RobinhoodConfig.CL_AAPL, true, 3600, 1200,', SR, 'test_R4_priceOverLatest_everyMarket'),
    ('W1 off session the latest answer (no min(H, C))', O, 'return (h < c ? h : c) * SCALE;', 'return a * SCALE;', RH, 'test_W1_offSessionWorstRatio_every24HourMarket'),
    # the rise rule (a review before wave 7): above the soft line a rise counts only once held
    # (StockOracleRiseHold.t.sol; the replay's model in gen.py).
    ('D12 no rise hold (before the fix)', O, 'uint256 v = a < m ? a : m;', 'uint256 v = a;', RH, 'test_W2_oneHighRoundDuringAHeldCrashDoesNotPrice'),
    ('D12 no rise hold (fuzz, wrong rounds)', O, 'uint256 v = a < m ? a : m;', 'uint256 v = a;', RH, 'testFuzz_H1_wrongHighRoundsNeverPriceAboveTheHonestHeldLevel'),
    ('D12 no rise hold (fuzz, real rise)', O, 'uint256 v = a < m ? a : m;', 'uint256 v = a;', RH, 'testFuzz_H2_realRisePricesFromTwoSteps'),
    ('D12 no rise hold (every market)', O, 'uint256 v = a < m ? a : m;', 'uint256 v = a;', RH, 'test_H5_everyMarket_oneHighRoundInAHeldCrash_andARealRally'),
    ('D12 no rise hold (replay vs the model)', O, 'uint256 v = a < m ? a : m;', 'uint256 v = a;', RP, 'test_replay_NVDA'),
    ('D12 no rise hold (soft-line model)', O, 'uint256 v = a < m ? a : m;', 'uint256 v = a;', SL, 'test_S3_hardBandAndAboveTheSoftLineUnchanged'),
    ('D12 the median on the way down too (a fall waits)', O, 'uint256 v = a < m ? a : m;', 'uint256 v = m;', RH, 'testFuzz_H3_fallAboveTheSoftLinePricesAtOnce'),
    ('D12 the hold only above C', O, 'uint256 v = a < m ? a : m;', 'uint256 v = a > c && m < a ? m : a;', RH, 'test_H7_theHoldAppliesBelowCToo'),
    ('D12 a median past DOWN above the line prices', O, '            if (m * BPS < c * (BPS - DOWN)) revert BelowRange();\n', '', SL, 'test_S3_hardBandAndAboveTheSoftLineUnchanged'),
    # the recovery rule (a review before wave 7): a recovery across the soft line not yet held is unpriced (RiseNotHeld)
    # (StockOracleRecoveryCrossing.t.sol; the review's proofs inverted).
    ('D15 no crossing revert (before the fix)', O, '            if (m * BPS < c * (BPS - SOFT)) revert RiseNotHeld();\n', '', XR, 'test_X5_recoveryAcrossTheLineIsUnpricedUntilHeld_notTheCrashLevel'),
    ('D15 no crossing revert (fuzz, first round)', O, '            if (m * BPS < c * (BPS - SOFT)) revert RiseNotHeld();\n', '', XR, 'testFuzz_X5_firstRoundAboveTheLineNeverPricesTheHeldCrash'),
    ('D15 no crossing revert (fuzz, a higher round lowers the price)', O, '            if (m * BPS < c * (BPS - SOFT)) revert RiseNotHeld();\n', '', XR, 'testFuzz_X1_X2_aHigherRoundNeverLowersThePrice'),
    ('D15 no crossing revert (fuzz, real recovery)', O, '            if (m * BPS < c * (BPS - SOFT)) revert RiseNotHeld();\n', '', XR, 'testFuzz_X3_realRecoveryPricesOnceHeld'),
    ('D15 no crossing revert (every held market)', O, '            if (m * BPS < c * (BPS - SOFT)) revert RiseNotHeld();\n', '', XR, 'test_X3_everyHeldMarket'),
    ('D15 no crossing revert (fuzz, glitch in a held crash)', O, '            if (m * BPS < c * (BPS - SOFT)) revert RiseNotHeld();\n', '', XR, 'testFuzz_X4_glitchHighRoundInAHeldCrashNeverInflates'),
    ('D15 no crossing revert (W2 regression)', O, '            if (m * BPS < c * (BPS - SOFT)) revert RiseNotHeld();\n', '', RH, 'test_W2_oneHighRoundDuringAHeldCrashDoesNotPrice'),
    ('D15 no crossing revert (every market, H5)', O, '            if (m * BPS < c * (BPS - SOFT)) revert RiseNotHeld();\n', '', RH, 'test_H5_everyMarket_oneHighRoundInAHeldCrash_andARealRally'),
    ('D15 no crossing revert (soft-line model)', O, '            if (m * BPS < c * (BPS - SOFT)) revert RiseNotHeld();\n', '', SL, 'testFuzz_S1_S3_S4_glitchPlacements'),
    ('D15 M at the line counts as under it', O, 'if (m * BPS < c * (BPS - SOFT)) revert RiseNotHeld();', 'if (m * BPS <= c * (BPS - SOFT)) revert RiseNotHeld();', XR, 'test_X3_recoveryToExactlyTheLine'),
    ('D15 the crossing measured at DOWN (never fires)', O, 'if (m * BPS < c * (BPS - SOFT)) revert RiseNotHeld();', 'if (m * BPS < c * (BPS - DOWN)) revert RiseNotHeld();', XR, 'test_X5_recoveryAcrossTheLineIsUnpricedUntilHeld_notTheCrashLevel'),
    ('D15 the crossing prices the line (min(a, max(M, line)): W2 again)', O, 'if (m * BPS < c * (BPS - SOFT)) revert RiseNotHeld();', 'if (m * BPS < c * (BPS - SOFT)) m = c * (BPS - SOFT) / BPS;', XR, 'testFuzz_X4_glitchHighRoundInAHeldCrashNeverInflates'),
    ('D15 the crossing prices the answer (no hold at all)', O, 'if (m * BPS < c * (BPS - SOFT)) revert RiseNotHeld();', 'if (m * BPS < c * (BPS - SOFT)) m = a;', RH, 'test_W2_oneHighRoundDuringAHeldCrashDoesNotPrice'),
    ('D15 a crossing never ends (unpriced above the line while M is under the cap)', O, 'if (m * BPS < c * (BPS - SOFT)) revert RiseNotHeld();', 'if (m * BPS < c * (BPS + UP)) revert RiseNotHeld();', XR, 'testFuzz_X7_flickerAcrossTheLineNeverKeepsACrashUnpriced'),
    ('D15 a crossing never ends (real recovery)', O, 'if (m * BPS < c * (BPS - SOFT)) revert RiseNotHeld();', 'if (m * BPS < c * (BPS + UP)) revert RiseNotHeld();', XR, 'testFuzz_X3_realRecoveryPricesOnceHeld'),
    # the open rule (a review before wave 7): once an in-session round printed, no price while a pre-open round holds a sample
    # instant (StockOracleOpenPrint.t.sol).
    ('D16 no open-print check (before the fix): regular hours', O, D16, '', OP, 'test_D16_R1_regularHours_preOpenPrintNeverPricesTheOpen'),
    ('D16 no open-print check: 24-hour step down', O, D16, '', OP, 'test_D16_R2_24hour_noStepDownAtTheOpen'),
    ('D16 no open-print check: 24-hour push past BOUND', O, D16, '', OP, 'test_D16_R3_24hour_pushPastBoundNeverPricesAtTheOpen'),
    ('D16 no open-print check (fuzz, model)', O, D16, '', OP, 'testFuzz_D16_P1_noPreOpenRoundSetsTheInSessionPrice'),
    ('D16 no open-print check (fuzz, real open + 300 s)', O, D16, '', OP, 'testFuzz_D16_P2_realOpenPricesFromItsPrintPlus300'),
    ('D16 no open-print check (early-close day)', O, D16, '', OP, 'test_D16_P2_earlyCloseDay'),
    ('D16 no open-print check (late first round)', O, D16, '', OP, 'test_D16_P3_noInSessionRound_standingAnswerFromOpenPlus5Min_residual'),
    ('D16 no open-print check (replay CRCL)', O, D16, '', RP, 'test_replay_CRCL'),
    ('D16 no open-print check (replay SPY)', O, D16, '', RP, 'test_replay_SPY'),
    ('D16 the latest round checked instead of the oldest sample (never fires)', O, D16L, 'if (at >= open && at < open) revert OpenGrace();', OP, 'test_D16_R1_regularHours_preOpenPrintNeverPricesTheOpen'),
    ('D16 strict form: quiet feeds never price (SGOV)', O, D16L, 'if (oldest < open) revert OpenGrace();', OP, 'test_D16_P3_noInSessionRound_standingAnswerFromOpenPlus5Min_residual'),
    ('D16 strict form (replay SGOV)', O, D16L, 'if (oldest < open) revert OpenGrace();', RP, 'test_replay_SGOV'),
    ('D16 strict form (O5: the standing answer from open + 5 min)', O, D16L, 'if (oldest < open) revert OpenGrace();', U, 'test_O5_sessionLiveness'),
    ('D16 a round at 09:30:00 counts as pre-open', O, D16L, 'if (at >= open && oldest <= open) revert OpenGrace();', OP, 'test_D16_P2_printExactlyAtTheOpen'),
    ('D16 a round at 09:30:00 counts as pre-open (Monday gap)', O, D16L, 'if (at >= open && oldest <= open) revert OpenGrace();', MG, 'test_gapInsideTheLast15Minutes'),
    ('D16 the latest at exactly 09:30:00 skips the rule', O, D16L, 'if (at > open && oldest < open) revert OpenGrace();', OP, 'test_D16_P2_printExactlyAtTheOpen'),
    ('D16 a pre-open round in the last 5 min counts as in session', O, '        return (v[DROP_SAMPLES / 2], at);', '        return (v[DROP_SAMPLES / 2], at + OPEN_GRACE);', OP, 'test_D16_R1_regularHours_preOpenPrintNeverPricesTheOpen'),
    # A review before wave 7: the step base moves only with a NEW close no recorded change overlaps
    # (StockOracleW7Recheckpoint.t.sol).
    ('D1w7 every checkpoint resets the base (before the fix)', O, '        if (syncedAt <= lastClose - CLOSE_WINDOW) baseMultiplier = seenMultiplier;', '        baseMultiplier = seenMultiplier;', W7R, 'test_D1_smallStepsChainedByRecheckpointsFreeze'),
    ('D1w7 every checkpoint resets the base (fuzz)', O, '        if (syncedAt <= lastClose - CLOSE_WINDOW) baseMultiplier = seenMultiplier;', '        baseMultiplier = seenMultiplier;', W7R, 'testFuzz_D1_M1_M2_stepBaseUnderEveryOrder'),
    ('D1w7 the guard measured from the close, not the window start', O, 'if (syncedAt <= lastClose - CLOSE_WINDOW)', 'if (syncedAt <= lastClose)', W7R, 'test_D1_firstCheckpointAfterALateSyncKeepsTheBase'),
    ('D1w7 syncedAt never written', O, '        syncedAt = uint64(block.timestamp);\n', '', W7R, 'test_D1_firstCheckpointAfterALateSyncKeepsTheBase'),
    ('D1w7 syncedAt never written (re-checkpoints)', O, '        syncedAt = uint64(block.timestamp);\n', '', W7R, 'test_D1_smallStepsChainedByRecheckpointsFreeze'),
    ('D1w7 a clean close never resets the base', O, '        if (syncedAt <= lastClose - CLOSE_WINDOW) baseMultiplier = seenMultiplier;\n', '', W7R, 'test_D1_newCleanCloseMovesTheBase'),
    ('K5 fast close by anyone', C, 'function closeDay(uint32 day) external onlyGovernor {', 'function closeDay(uint32 day) external {', K, 'test_K5_closeDayRefusedAfterTheClose_andForStrangers'),
    ('K6 the timelock sets today', C, "if (list[i] <= today || wd == 0 || wd == 6) revert BadDay(list[i]);", "if (list[i] < today || wd == 0 || wd == 6) revert BadDay(list[i]);", K, 'testFuzz_K6_timelockNeverTouchesTodayOrBefore'),
    ('K7 any offset', C, 'if (day <= prev || (off != 0 && off != 4 hours && off != 5 hours)) revert BadOffset(list[i]);', 'if (day <= prev) revert BadOffset(list[i]);', K, 'test_K7_badOffsetsRefused_andFutureEntriesReplaced'),
    ('K7 an offset from today', C, 'uint256 prev = today;', 'uint256 prev = today - 1;', K, 'testFuzz_K7_offsetsMoveFutureWindowsOnly'),
    ('K7 the table is ignored', C, 'if (uint32(e) != 0) return uint32(e);', '', K, 'test_K7_permanentDaylightTime_thenBackToTheRule'),
    ('K7 future entries are not replaced', C, 'while (_offsets.length > keep) _offsets.pop();', '', K, 'test_K7_badOffsetsRefused_andFutureEntriesReplaced'),
]


def main():
    flt = sys.argv[1] if len(sys.argv) > 1 else ''
    rpc = os.environ.get('ROBINHOOD_RPC_URL')
    tmp = tempfile.mkdtemp(prefix='d1so-mut-')
    for d in ('src', 'test', 'script'):
        shutil.copytree(os.path.join(ROOT, d), os.path.join(tmp, d))
    for f in ('foundry.toml', 'remappings.txt'):
        shutil.copy(os.path.join(ROOT, f), tmp)
    os.symlink(os.path.join(ROOT, 'lib'), os.path.join(tmp, 'lib'))
    bad = 0
    rows = []
    for name, path, old, new, tfile, test in MUTANTS:
        if flt and flt not in name and flt not in test:
            continue
        if tfile == FK and not rpc:
            rows.append((name, test, 'SKIPPED (no ROBINHOOD_RPC_URL)'))
            continue
        src = open(os.path.join(ROOT, path)).read()
        if src.count(old) != 1:
            rows.append((name, test, f'ERROR: text found {src.count(old)} times'))
            bad += 1
            continue
        open(os.path.join(tmp, path), 'w').write(src.replace(old, new))
        r = subprocess.run(['forge', 'test', '--use', 'solar', '--no-dynamic-test-linking', '--out', '/tmp/solar-d1so-mut', '--cache-path',
                            '/tmp/solar-d1so-mut-cache', '--match-path', tfile, '--match-test', '^' + test + '[(]'],
                           cwd=tmp, capture_output=True, text=True)
        open(os.path.join(tmp, path), 'w').write(src)
        out = r.stdout + r.stderr
        if '[FAIL' in out and r.returncode != 0:
            why = out.split('[FAIL')[1].split(']')[0].strip(': ')[:90]
            rows.append((name, test, 'killed: ' + why))
        elif '[PASS' in out:
            rows.append((name, test, 'SURVIVED'))
            bad += 1
        else:
            rows.append((name, test, 'ERROR: ' + out.strip().splitlines()[-1][:120]))
            bad += 1
        print(rows[-1], flush=True)
    shutil.rmtree(tmp)
    print(f'\n{len(rows)} mutants, {bad} not killed')
    print('\n| Broken variant | Test | Result |\n|---|---|---|')
    for n, t, res in rows:
        print(f'| {n} | `{t}` | {res} |')
    sys.exit(1 if bad else 0)


main()
