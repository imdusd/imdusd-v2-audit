"""Mutation check for the HOUSE Backstop (the edge and blue sleeves of the house; an internal review: 93 lines changed
since 2026-11 with no list: the first-loss wait (goal-2 M05: `noteOwed`, the one writer), the wave-7 L6 claim window over the first-loss wait, the in-kind first
loss and its L5 cap, the sale path). Each row applies ONE textual change, runs the house suites under Solar, and is KILLED only
when a NAMED expected test fails (the shared runner test/fixtures/mutlib.py: a harness error, a compile error or a baseline
that is not green is an ERROR, exit 1). Restores the file after each row (git checkout), so run it only on COMMITTED source,
in a worktree no other build is using:
    python3 -I test/fixtures/house-backstop/mutants.py [label filter]"""
import os, sys

HB = "src/house/backstop/Backstop.sol"
SF = "src/house/feeds/SeatFeed.sol"
SJ = "src/house/seats/SeatJoin.sol"
# shared with the core (the structure pass: one Ledger)
BC = "src/common/BackstopCommon.sol"
PN = "src/PositionNFT.sol"
ROWS = [
    # ---- first loss: the wait, the window, FR1
    # Goal-2 M05-1/2/3: ONE writer of the wait, `noteOwed`, called after every change to owedBadDebt.
    ("G2 M05 a zero-length wait is recorded (HEFL-1/FR1)", HB, "        if (since == block.timestamp) return;\n", "", 'testFuzz_HEFL1_lapsedRequestNotRevivedBySameTxReport|test_HEFL1_sameTxReportDoesNotExtendALiveWindow|test_modelSeeds'),
    ("G2 M05 a wait never ends", HB, "        owedEndedAt = uint64(block.timestamp);\n    }", "    }", 'test_L6_aMaturedRequestDoesNotLapseDuringTheWait|test_M05_3_FB2_waitEndedByAnyonesCover|test_modelSeeds'),
    ("G2 M05-1 every wait starts a new chain", HB, "        if (since >= uint256(owedEndedAt) + CLAIM_WINDOW) owedStartedAt = uint64(since);", "        owedStartedAt = uint64(since);", 'test_M05_1_disjointShortWaitKeepsTheEarlierWindow|test_M05_1_FA1_secondWaitKeepsTheExtendedWindow|test_modelSeeds'),
    ("G2 M05 the chain never restarts (revives lapsed requests)", HB, "        if (since >= uint256(owedEndedAt) + CLAIM_WINDOW) owedStartedAt = uint64(since);", "        if (owedStartedAt == 0) owedStartedAt = uint64(since);", 'test_HEFL1_onlyRequestsTheWaitHeldGetTheWindow|test_waitOpenedByAStrangersRelisting|test_modelSeeds'),
    ("G2 M05 the chain gap is half a window", HB, "        if (since >= uint256(owedEndedAt) + CLAIM_WINDOW) owedStartedAt", "        if (since >= uint256(owedEndedAt) + CLAIM_WINDOW / 2) owedStartedAt", 'test_modelSeeds'),
    ("G2 M05-2 the wait start moves while a wait is open", HB, "            if (since == 0) owedSince = uint64(block.timestamp);\n", "            owedSince = uint64(block.timestamp);\n", 'test_M05_2_twoTypeChainKeepsItsStart|test_modelSeeds'),
    ("HEFL-1 a request lapsed before the wait is revived", HB, " && owedStartedAt < end && ended + CLAIM_WINDOW > end)", " && ended + CLAIM_WINDOW > end)", 'test_HEFL1_onlyRequestsTheWaitHeldGetTheWindow|test_modelSeeds'),
    ("G2 M05 a re-listing opens no wait", HB, '        noteOwed(); // goal-2 M05: a (re-)listed type with booked bad debt opens a wait\n', '', 'test_waitOpenedByAStrangersRelisting|test_modelSeeds'),
    ("G2 M05 a disable ends no wait", HB, '    function _listingChanged() internal override {\n        noteOwed();', '    function _listingChanged() internal override {', 'test_waitEndedByTheSafesDisable|test_modelSeeds'),
    ("W7 L6 no claim window over the wait", HB, '        if (ended >= matured && owedStartedAt < end && ended + CLAIM_WINDOW > end) end = ended + CLAIM_WINDOW;\n', '', 'test_L6_aMaturedRequestDoesNotLapseDuringTheWait|testFuzz_FR_L6_realWaitStillKeepsTheRequest|test_HEFL1_onlyRequestsTheWaitHeldGetTheWindow'),
    # EQUIVALENT, not a row: dropping `ended >= r.at + QUEUE &&` (ended + CLAIM_WINDOW > r.at + QUEUE + CLAIM_WINDOW already
    # implies it). Mutated instead: the window over the wait is a full CLAIM_WINDOW.
    ("W7 L6 the window over the wait is half a window", HB, ") end = ended + CLAIM_WINDOW;", ") end = ended + CLAIM_WINDOW / 2;", "testFuzz_FR_L6_realWaitStillKeepsTheRequest"),
    ("D2 withdraw while a first loss is owed", HB, "        if (owedBadDebt() != 0) revert FirstLossOwed();\n", "", 'test_D2_aMaturedWithdrawalWaitsForTheBookedFirstLoss'),
    ("C-r2 in kind outside reportLoss", HB, "        if (!ledger.reporting()) return covered;\n", "", 'test_inKindOnlyOnceAndOnlyInsideTheReport'),
    ("L5 in kind past the hub outstanding", HB, "        if (rest > c_) rest = c_;\n", "", 'test_L5_inKindNeverPaysForCancelledInterest'),
    # EQUIVALENT, not a row: wave-6 D1's re-read (`rest = bad - covered` instead) differs only by bad debt the cover
    # CANCELLED, which happens only when the cover reached the hub outstanding; collectable() is then 0 and L5 caps the
    # in-kind rest to it either way (the L5 row below is the binding line).
    ("J0 a held, refused token is skipped", HB, "            if (!ok || low == 0) {\n                uint256 ref", "            if (!ok && low != 0) continue;\n            if (!ok || low == 0) {\n                uint256 ref", 'test_pushedProofSkipsTheInKindFirstLoss'),
    ("HEFL-2 an unpriced held token is skipped", HB, "                revert FirstLossOwed();\n            }", "                continue;\n            }", 'test_HEFL2_unpricedWaitsUntilRetired|testFuzz_HEFL2_waitSurvivesAStaleLeg|test_deadFeedWaitsUnlessRetired'),
    ("HEFL-2 a retired token still waits", HB, "                if (_stillRetired(t) || Math.mulDiv(c, ref, 1e18) < DUST_VALUE) continue;", "                if (Math.mulDiv(c, ref, 1e18) < DUST_VALUE) continue;", 'test_HEFL2_unpricedWaitsUntilRetired'),
    ("HEFL-2 dust waits too", HB, "                if (_stillRetired(t) || Math.mulDiv(c, ref, 1e18) < DUST_VALUE) continue;", "                if (_stillRetired(t)) continue;", 'test_HEFL2_dustIsSkipped'),
    ("CBS-2 house dust reference refreshed only when a bucket converts", BC, "            if (good && high != 0) lastHigh[tokens[i]] = high;\n        }\n        uint256 h = openHead;", "            if (good && high != 0 && openHead != openDays.length && openDays[openHead] + 2 <= today) lastHigh[tokens[i]] = high;\n        }\n        uint256 h = openHead;", 'test_CBS2_depositRefreshesLastHigh'),
    ("in kind rounds the give down", HB, "uint256 give = Math.mulDiv(rest, 1e18, low, Math.Rounding.Ceil);", "uint256 give = Math.mulDiv(rest, 1e18, low);", 'test_inKindCoversTheRestAtTheLowAndStopsOncePaid'),
    ("in kind keeps the books' collateral", HB, "            coll[t] = c - give;\n", "", 'invariant_claimsEqualAssets'),
    ("in kind pays every token in full", HB, "            rest = value < rest ? rest - value : 0;", "            value;", 'test_inKindCoversTheRestAtTheLowAndStopsOncePaid'),
    ("the cover spends nothing from the books", HB, "            tracked -= covered;\n            emit BadDebtCovered", "            emit BadDebtCovered", 'invariant_claimsEqualAssets|testFuzz_B7_reportLossWaterfall'),
    ("the cover reaches under the floor", HB, "        uint256 amount = Math.min(bad, room);", "        uint256 amount = Math.min(bad, a); room;", 'test_coverStopsAtTheFloor'),
    ("W8b L5 refused-priced dust judged at the stale lastHigh", HB, "uint256 ref = high > lastHigh[t] ? high : lastHigh[t];", "uint256 ref = lastHigh[t];", 'test_refusedPricedHoldingJudgedAtLivePriceWaits'),
    ("W8b L6 netVested nets the whole owed loss", HB, "        return owed < c ? owed : c;", "        return owed;", 'test_netVestedNetsWhatACoverBurns'),
    ("M2 netVested does not net the owed loss", HB, "        a -= Math.min(owed, a - f);", "        owed;", 'test_M2_conversionNetsBookedBadDebt'),
    ("owedBadDebt counts a disabled type", HB, "            if (!ilks[ilk].on) continue; // a disabled type's losses", "            // a disabled type's losses", 'test_M2_disabledTypeNotNetted'),
    ("convert prices new money over an owed loss", BC, '        if (!ok || _lossBlocks()) return;', '        if (!ok) return;', 'test_RD_recapEatenByResidualBadDebt|test_V3_recapIntoAnOpenHole'),
    # ---- standing bid, exits, sale
    ("bid past the room", BC, "        if (spent > room) revert OverRoom();", "", 'test_bidOverRoomReverts'),
    ("bid at any price", BC, "if (!ok || Math.mulDiv(received, low, 1e18, Math.Rounding.Ceil) < spent) revert BadPrice();", "if (!ok) revert BadPrice();", 'test_bidAtALossReverts'),
    ("bid misses an imdUSD outflow", BC, "if (collAfter < collBefore || usdAfter + repaid < usdBefore) revert OverRoom();", "if (collAfter < collBefore) revert OverRoom();", 'test_closeRejectsUnderReportedBurn'),
    # EQUIVALENT, not a row: withdraw paying `vested()` instead of `netVested()`: D2 refuses a withdrawal while any first
    # loss is owed (owedBadDebt() != 0), and with nothing owed the two are equal (the D2 row is the binding line).
    ("withdraw without the queue", BC, "if (r.shares == 0 || block.timestamp < uint256(r.at) + QUEUE) revert NotReady();", "if (r.shares == 0) revert NotReady();", 'test_withdrawBeforeQueueReverts'),
    ("an unsent exit is lost", BC, "            unsent[msg.sender][tokens[i]] += collOut[i]; // a paused", "            // a paused", 'test_M3_blockedTokenNeverBlocksTheRest|test_M3_pausedTokenAndBlockedReceiver'),
    ("edge capacity ignores the owed loss", HB, "Math.max(EDGE_MULTIPLE * netVested(), bootstrap(ilk))", "Math.max(EDGE_MULTIPLE * vested(), bootstrap(ilk))", 'test_M2_exitBeforeCoverTakesItsShare'),
    ("sale past the limit", HB, "        if (amount > level) revert SaleLimit();\n", "", 'test_sellRateLimited'),
    ("sale at any price (no slippage floor)", HB, "if (got < minOut || got < floorOut) revert SaleShort();", "if (got < minOut) revert SaleShort();", 'test_sellRespectsLimitAndPrice'),
    ("sale by anyone", HB, "if (msg.sender != seller || seller == address(0)) revert Unauthorized();", "if (seller == address(0)) revert Unauthorized();", 'test_sellRespectsLimitAndPrice'),
    # Goal audit fixes (house): HS-2 SeatFeed fall cap against the live value, HS-3 the forced-sale claim window, TA-1 the
    # signature epoch (house PositionNFT). Not Backstop rows: this list is the house's.
    ("GoalE HS-2 an unrecorded rise is read at once", SF, "        uint256 v = _capped(m, t == c.at && c.base > x ? c.base : x); // what a poke would record (`_record`)\n        return v < x ? v : x;",
     "        uint256 v = _capped(m, t == c.at && c.base > x ? c.base : x); // what a poke would record (`_record`)\n        return v;",
     "test_HS2_unpokedRiseThenFallIsCapped|test_HS2_recordedRiseThenUnpokedFallIsCapped|testFuzz_HS2_capHoldsInEveryOrder"),
    ("GoalE HS-2 an unrecorded figure rise is read at once", SF, "        uint256 v = _cappedFigure(f, t == c.at && c.figureBase > x ? c.figureBase : x, c.figureCeil);\n        return v < x ? v : x;",
     "        uint256 v = _cappedFigure(f, t == c.at && c.figureBase > x ? c.figureBase : x, c.figureCeil);\n        return v;",
     "test_HS2_figureUnpokedRiseThenFallIsCapped|testFuzz_HS2_capHoldsInEveryOrder"),
    ("GoalE HS-2 an equal-time replacement keeps the old base", SF, "            else (c.base, c.figureBase) = (c.base > x ? c.base : uint128(x), c.figureBase > fx ? c.figureBase : fx);",
     "            else (c.base, c.figureBase) = (c.base, c.figureBase);", "test_HS2_equalTimeReplacementOfARecordedRiseIsCapped"),
    ("GoalE HS-2 an equal-time replacement steps (ratchet)", SF, "            else (c.base, c.figureBase) = (c.base > x ? c.base : uint128(x), c.figureBase > fx ? c.figureBase : fx);",
     "            else (c.base, c.figureBase) = (uint128(x), fx);", "test_fallCap_sameAttestationNeverStepsFurther"),
    # A review (FR-1): the figure's rise ceiling is fixed per attestation time (equal-time replacements cannot ratchet it).
    ("FR-1 the figure rise is not held under the time's ceiling", SF, "        uint256 highest = Math.min(base * (10_000 + MAX_FIGURE_RISE_BPS) / 10_000 + 1, ceil);",
     "        uint256 highest = base * (10_000 + MAX_FIGURE_RISE_BPS) / 10_000 + 1; ceil;",
     "test_FR1_equalTimeReplacementsNeverRatchetTheFigureUp|testFuzz_FR1_figureRiseAndFallCapsInEveryOrder"),
    ("FR-1 a new time keeps the old ceiling", SF, "(uint128(x), fx, _figureCeil(fx), t);", "(uint128(x), fx, c.figureCeil, t);",
     "test_FR1_equalTimeReplacementsNeverRatchetTheFigureUp"),
    ("GoalE HS-3 take opens no claim window", SJ, "            _sold(tokenId, owner);\n            _unlist(tokenId, owner);", "            _unlist(tokenId, owner);",
     "test_HS3_pendingClaimStaysTheBorrowersAfterTake"),
    ("GoalE HS-3 takeFloor opens no claim window", SJ, "            _sold(tokenId, owner);\n            _assign(tokenId, owner, treasury);", "            _assign(tokenId, owner, treasury);",
     "test_HS3_pendingClaimStaysTheBorrowersAfterTakeFloor|test_treasuryKeepsSeatAtFloor"),
    ("GoalE HS-3 the window includes its end", SJ, "address who = block.timestamp < sold.until ?", "address who = block.timestamp <= sold.until ?",
     "test_HS3_afterTheWindowCreditFollowsTheHolder"),
    # ---- Goal audit 2 fixes: SFJ-1 (earliest unexpired sale window), SFJ-2 (fall bound rounded up)
    ("G2 SFJ-1 a second forced sale replaces the window", SJ, "        if (soldFrom[tokenId].until > block.timestamp) return;\n", "",
     "test_SFJ1_secondTakeInsideWindowKeepsTheFirstBorrowersCredit|test_SFJ1_secondSaleByTakeFloorInsideWindowKeepsTheFirstBorrowersCredit"),
    ("G2 SFJ-1 an expired window is never replaced", SJ, "        if (soldFrom[tokenId].until > block.timestamp) return;\n", "        if (soldFrom[tokenId].until != 0) return;\n",
     "test_SFJ1_secondSaleAfterWindowOpensANewOne"),
    ("G2 SFJ-2 the fall bound rounds down", SF, "        return Math.mulDiv(base, 10_000 - MAX_FALL_PER_UPDATE_BPS, 10_000, Math.Rounding.Ceil);",
     "        return Math.mulDiv(base, 10_000 - MAX_FALL_PER_UPDATE_BPS, 10_000);",
     "test_SFJ2_smallFigureFallsAtMost20Percent|test_SFJ2_figureOneDoesNotFallToZero|testFuzz_SFJ2_eachNewAttestationFallsAtMost20Percent"),
    ("GoalE TA-1 house permit binds no epoch", PN, "keccak256(abi.encode(PERMIT_TYPEHASH, owner, id, operator, mask, _useNonce(owner), deadline, epochOf[id]));",
     "keccak256(abi.encode(PERMIT_TYPEHASH, owner, id, operator, mask, _useNonce(owner), deadline, 0));", "test_TA1_preSalePermitDoesNotRevive"),
    ("GoalE TA-1 house BorrowFor binds no epoch", PN, "_useNonce(owner), deadline, epochOf[id])\n", "_useNonce(owner), deadline, 0)\n",
     "test_TA1_preSaleBorrowForDoesNotRevive"),
    ("GoalE TA-1 house OpenFor binds no epoch", PN, "                epochOf[IPositionLedger(ledger).positionId(owner, ilk, salt)]\n", "                0\n",
     "test_TA1_preSaleOpenForDoesNotRevive"),
]

HOUSE_MATCH = "{test/house/unit/*,test/house/invariant/*,test/house/unit/panel/*}"
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import mutlib  # the shared runner: a harness error is an ERROR (exit 1), never a kill; killed = a named test failed
mutlib.main("house-backstop", ROWS, sys.argv[1:], mutlib.solar(HOUSE_MATCH, "solar-d1hb-mut"))
