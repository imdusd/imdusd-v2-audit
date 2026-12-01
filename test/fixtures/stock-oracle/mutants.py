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

LATEST_BAD = '''        if (answer <= 0 || uint256(answer) > MAX_ANSWER) revert BadAnswer();
        if (at == 0 || at > block.timestamp) revert BadTime();'''
MUTANTS = [
    # (property, file, old, new, test file, test name)
    ('O1 zero answer priced', O, LATEST_BAD, LATEST_BAD.replace('answer <= 0', 'answer < 0'), U, 'test_O1_zeroNegativeAndGarbageAnswersRevert'),
    ('O1 garbage answer priced', O, LATEST_BAD, LATEST_BAD.replace(' || uint256(answer) > MAX_ANSWER', ''), U, 'test_O1_zeroNegativeAndGarbageAnswersRevert'),
    ('O1 garbage answer priced (fuzz)', O, LATEST_BAD, LATEST_BAD.replace(' || uint256(answer) > MAX_ANSWER', ''), U, 'testFuzz_O1_neverZeroNeverGarbage'),
    ('O1 scale off by 10', O, 'MORPHO_SCALE_DECIMALS + loanDec - tokenDec - feedDec);', 'MORPHO_SCALE_DECIMALS + loanDec - tokenDec - feedDec - 1);', U, 'test_O1_scaleIsMorphos1e36'),
    ('O1 scale off by 10 (live Morpho)', O, 'MORPHO_SCALE_DECIMALS + loanDec - tokenDec - feedDec);', 'MORPHO_SCALE_DECIMALS + loanDec - tokenDec - feedDec - 1);', FK, 'test_fork_F2_F3_F4_F5_morphoMarket'),
    ('O2 no clamp above', O, 'return (a < cap ? a : cap) * SCALE;', 'return a * SCALE;', U, 'test_O2_exactEdges'),
    ('O2 no clamp above (fuzz)', O, 'return (a < cap ? a : cap) * SCALE;', 'return a * SCALE;', U, 'testFuzz_O2_sessionFollowsClampsOrRefuses'),
    ('O2 priced below the range', O, 'if (a * BPS < c * (BPS - DOWN)) revert BelowRange();', '', U, 'test_O2_exactEdges'),
    ('O2 priced below the range (fuzz)', O, 'if (a * BPS < c * (BPS - DOWN)) revert BelowRange();', '', U, 'testFuzz_O2_sessionFollowsClampsOrRefuses'),
    ('O3 off-session rise priced', O, 'return (h < c ? h : c) * SCALE;', 'return h * SCALE;', U, 'test_O3_offSessionRiseIsCappedAtTheClose'),
    ('O3 off-session rise priced (fuzz)', O, 'return (h < c ? h : c) * SCALE;', 'return h * SCALE;', U, 'testFuzz_O3_O4_boundsAgainstHeldAnswers'),
    ('O3 off-session rise priced (replay)', O, 'return (h < c ? h : c) * SCALE;', 'return h * SCALE;', RP, 'test_replay_USO'),
    ('O4 no hold: latest answer off-session', O, '_walk(id, a, at, block.timestamp - HOLD, lastClose, c);', '_walk(id, a, at, block.timestamp, lastClose, c);', U, 'test_O4_dipShorterThanHoldIsIgnored_longerIsFollowed'),
    ('O4 no hold (replay, 2026-10-20)', O, '_walk(id, a, at, block.timestamp - HOLD, lastClose, c);', '_walk(id, a, at, block.timestamp, lastClose, c);', RP, 'test_replay_night20261020_falsePrintsIgnored'),
    ('O4 no hold (replay, TSLA)', O, '_walk(id, a, at, block.timestamp - HOLD, lastClose, c);', '_walk(id, a, at, block.timestamp, lastClose, c);', RP, 'test_replay_TSLA'),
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
    ('O8 multiplied by the multiplier', O, 'return (a < cap ? a : cap) * SCALE;', 'return (a < cap ? a : cap) * SCALE * seenMultiplier / WAD;', MU, 'test_O8_dividendStep_frozenFromScheduleToSync_thenPricedUnchanged'),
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
    ('O10 a hole is read as a round', O, 'if (!ok || t == 0 || t > at) revert BadRound();', 'if (!ok || t > at) revert BadRound();', U, 'test_O10_holeOrBadAnswerInsideTheWindowReverts'),
    ('O10 a zero answer inside the window', O, '''            if (inWindow || isClose) {
                if (answer <= 0 || uint256(answer) > MAX_ANSWER) revert BadAnswer();''', '''            if (inWindow || isClose) {
                if (answer < 0 || uint256(answer) > MAX_ANSWER) revert BadAnswer();''', U, 'test_O10_holeOrBadAnswerInsideTheWindowReverts'),
    ('O10 the walk leaves the phase', O, 'if (n <= 1) revert PhaseTooYoung(); // the phase is younger than the window or the close', 'if (n <= 1) return (h, c == 0 ? a : c);', U, 'test_O10_phaseChange_offSessionWaitsHold_sessionDoesNot'),
    ('checkpoint: a round after the close', O, 'if (!ok || at == 0 || at > lastClose) revert BadRound();', 'if (!ok || at == 0) revert BadRound();', U, 'testFuzz_checkpoint_onlyTheCloseRound'),
    ('checkpoint: an older round', O, 'if (hasNext && atN <= lastClose) revert BadRound();', '', U, 'testFuzz_checkpoint_onlyTheCloseRound'),
    ('checkpoint: while frozen', O, '''    function checkpoint(uint80 roundId) external {
        if (frozen()) revert Frozen();''', '    function checkpoint(uint80 roundId) external {', U, 'test_checkpoint_edges'),
    ('checkpoint: an old phase after the new one began', O, 'if (!okP || atP <= lastClose) revert BadRound(); // atP == 0 (no such round) is refused here too', '', U, 'test_checkpoint_oldPhaseNeedsTheNextPhaseToStartAfterTheClose'),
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
        r = subprocess.run(['forge', 'test', '--use', 'solar', '--out', '/tmp/solar-d1so-mut', '--cache-path',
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
