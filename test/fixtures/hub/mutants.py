"""Mutation check for the minter hub's tests (the build's mutation rows as a runnable list, plus the exoticUnbacked rule). Each row
applies ONE textual change to src/hub/MinterHub.sol, runs the hub suites under Solar, and requires a named test to fail.
Restores the file after each row (git checkout). An internal review: runs through test/fixtures/mutlib.py, so a
harness error is an ERROR (exit 1), never a kill, and every row names the test that must fail (earlier "N/N killed" lines from
this list could not be told from a run where forge never ran). Run from the repo root, in a worktree no other build is using:
python3 -I test/fixtures/hub/mutants.py"""
import os, sys

H = "src/hub/MinterHub.sol"
ROWS = [
    # The structure pass: the rows "an instant act leaves the pending loosening" are GONE with the code they mutated (no
    # contract holds or drops a pending change any more). Their property (nothing queued lands unless the Safe executes it; the
    # Safe's batch [timelock.cancelAll(target), act] withdraws it) is the Timelock's: test/fixtures/timelock/mutants.py.
    ("P1 mint ignores the row cap", H, "if (_used(s) + amount > s.cap) revert OverCap();", "", "testFuzz_P1_noMintOverTheCap|test_P1_capUp"),
    ("P2 bad not counted against the cap", H, "return uint256(s.outstanding) + s.bad + s.covered;", "return uint256(s.outstanding) + s.covered;", "test_P2_reportedLossFreesNoRoom"),
    ("A covered not counted against the cap (wave 6, the covered-row rule)", H, "return uint256(s.outstanding) + s.bad + s.covered;", "return uint256(s.outstanding) + s.bad;", 'testFuzz_P1toP16_everyActorAnyOrder|invariant_noPropertyBrokenByAnyAction'),
    ("A the reserve's cover frees the row's room", H, "        s.covered += uint128(paid);\n        totalBad -= uint128(paid);\n        totalCovered += uint128(paid);",
     "        totalBad -= uint128(paid);\n        _less(s, paid);", 'test_J2_reservePaidLossKeepsTheRowFrozen|testFuzz_P1toP16_everyActorAnyOrder'),
    ("A restore mints nothing back into the reserve", H, "        if (fc != 0) token.mint(address(this), fc);", "", 'invariant_I3_supplyIdentity|test_P12_supplyIdentity'),
    ("A repayReserve lowers covered without pulling imdUSD", H, "        token.transferFrom(msg.sender, address(this), paid);\n    }", "    }", 'test_P12_supplyIdentity|testFuzz_P1toP16_everyActorAnyOrder'),
    ("A RELEASE_COVERED not clamped at apply", H, "                if (amount > c) amount = c;\n", "", "test_A_releaseCoveredIsClampedAtApply"),
    ("A lossOf leaves out covered", H, "            (bad, mark) = (uint256(s.bad) + s.covered, s.mark);", "            (bad, mark) = (uint256(s.bad), s.mark);", 'test_J2_reservePaidLossKeepsTheRowFrozen|test_exoticLossBrakesOnlyPastReservePlusMargin'),
    ("P3 no total check at mint", H, "if (tu > totalCap) revert OverTotal();", "", "test_P3_totals"),
    ("P3 no exotic check at mint", H, "if (eu > exoticCap) revert OverExotic();", "", "test_P3_totals"),
    ("P5 markLoss can lower a mark at once", H, "        if (mark > cur) {\n            if (cur == 0) ++marks;", "        if (mark != cur) {\n            if (cur == 0) ++marks;", "testFuzz_P5_instantLowersNeverRevertAndStick"),
    ("P6 burn refused while frozen", H, "        if (amount > s.outstanding) revert OverBurn();\n        s.outstanding -= uint128(amount);",
     "        if (amount > s.outstanding || s.frozen) revert OverBurn();\n        s.outstanding -= uint128(amount);", "testFuzz_P6_burnIsAlwaysOpen"),
    ("P7 cover burns the hub's own balance, not the caller's", H, "        _uncount(index, s, paid, msg.sender);\n        token.burn(msg.sender, paid);",
     "        _uncount(index, s, paid, msg.sender);\n        token.burn(address(this), paid);", "test_P7_noSeizure"),
    ("P10 a mark counts above used (unbacked)", H, "                uint256 m = s.mark > used ? used : s.mark;\n                u += m > bad ? m : bad;\n            }\n        }\n        uint256 r",
     "                uint256 m = s.mark;\n                u += m > bad ? m : bad;\n            }\n        }\n        uint256 r", "test_P9_lossIsSeenByTheCoreBrake"),
    ("D2 exoticUnbacked counts non-exotic rows", H, "            if (!s.exotic) continue;\n            uint256 bad = s.bad;", "            uint256 bad = s.bad;", "test_nonExoticLossIgnoresTheMargin"),
    ("D2 exoticUnbacked ignores marks", H, "            uint256 m = s.mark > used ? used : s.mark;\n            u += m > bad ? m : bad;\n        }\n    }",
     "            uint256 m = 0; used;\n            u += m > bad ? m : bad;\n        }\n    }", "test_safeMarkOnAnExoticRowIsInsideTheMargin"),
    # Wave-6 swarm audit, panel 1 judge findings.
    ("J1 a spoke may mint into the hub's reserve", H, "        if (to == address(this)) revert BadConfig();\n", "", "test_J1_spokeCannotMintIntoTheReserve"),
    ("J0 apply reads the reserve of this instant", H, "        _check(payload, low < r ? low : r);", "        _check(payload, r);", "test_J0_spokeRoundTripCannotApplyAnExoticCapTheReserveDoesNotBack|testFuzz_G2_reserveKindJudgedAtItsQueueLessOutflow"),
    ("J0 a cover does not lower the low-water mark", H, "            token.burn(address(this), burned + paid);\n            _fell(burned + paid);", "            token.burn(address(this), burned + paid);", "test_J0_spokeRoundTripCannotApplyAnExoticCapTheReserveDoesNotBack"),
    ("J0 RELEASE_RESERVE does not lower the mark", H, "            token.transfer(treasury, amount);\n            _fell(amount);", "            token.transfer(treasury, amount);", "test_J0_releaseInsideTheWindowLowersTheMark"),
    ("J0 the queue does not start the mark", H, "        if (kind == SET_EXOTIC_CAP || kind == RELEASE_RESERVE) _reserveMarks[id] = reserve() + reserveOut;\n", "", "test_J0_backedRaiseApplies_lateTopUpDoesNot"),
    ("G2 the mark is keyed by the payload, not the operation", H, "        if (kind == SET_EXOTIC_CAP || kind == RELEASE_RESERVE) _reserveMarks[id] = reserve() + reserveOut;", "        if (kind == SET_EXOTIC_CAP || kind == RELEASE_RESERVE) { id = uint256(keccak256(payload)); if (_reserveMarks[id] == 0) _reserveMarks[id] = reserve() + reserveOut; }", "test_G2_samePayloadTwice_eachOperationItsOwnMark|test_G2_cancelThenQueueAgain_needsNoActOnTheHub"),
    ("G2 the mark outlives its execute", H, "        delete _reserveMarks[id];\n", "", "test_G2_samePayloadTwice_eachOperationItsOwnMark|test_G2_onlyReserveKindsOfThisHubCarryAMark"),
    ("J2 UNFREEZE ignores a reserve-paid loss", H, "if (s.bad != 0 || s.covered != 0 || s.mark != 0) revert BadConfig();", "if (s.bad != 0 || s.mark != 0) revert BadConfig();", "test_J2_reservePaidLossKeepsTheRowFrozen"),
    ("J3 the brake divides by circulating()", "src/LedgerBase.sol", "Math.mulDiv(token.feeBase(), params.unbackedBrake(), 1e18)", "Math.mulDiv(token.circulating(), params.unbackedBrake(), 1e18)", "test_J3_hubMintOneTransactionEarlierDoesNotLiftTheBrake"),
    # A review before wave 7 (FixReviewD1BrakeRoundTrip.t.sol): the bucket record holds the supply standing at the bucket's start.
    ("D1 an intra-transaction dip is recorded (each mint/burn's pre, as before the fix)", "src/ImdUSD.sol", "                _noteStart(pre);\n            }\n", "            }\n            _noteStart(pre);\n", "test_D1_roundTripDoesNotSwitchTheBrakeOn|test_D1_refinanceDoesNotBrakeItsOwnNewDebt|testFuzz_D1_roundTripsInsideABucketLeaveNoTrace"),
    # A review before wave 7, the fee-base rule (FixReview2D1BrakeRefill.t.sol): the bucket keeps the MINIMUM of transaction-start supplies.
    ("FR2 D1 the bucket keeps only its first record (before the fix: a refill counts at once)", "src/ImdUSD.sol", "            if (at < ((rec >> 112) & LOW_MASK)) _lows = (rec & ~(LOW_MASK << 112)) | (at << 112);\n", "", "test_FR2D1_refillAfterARealFallDoesNotLiftTheBrake|testFuzz_FR2D1_refillsNeverCountBeforeTheyStood|test_FR2D1_J3MintBorrowBurnStaysBraked"),
    ("FR2 D1 the bucket keeps the latest transaction-start supply, not the lowest", "src/ImdUSD.sol", "            if (at < ((rec >> 112) & LOW_MASK)) _lows", "            if (true) _lows", "test_FR2D1_refillAfterARealFallDoesNotLiftTheBrake|testFuzz_FR2D1_refillsNeverCountBeforeTheyStood"),
    ("D1 the bucket keeps its first record forever (a rise counts never / a fall never)", "src/ImdUSD.sol", "        if (rb == b && rec != 0) {\n", "        if (rec != 0) {\n", "testFuzz_J3_hubMintDoesNotCountUntilItStood|testFuzz_FR2D1_refillsNeverCountBeforeTheyStood"),
    ("D1 the previous bucket is forgotten (a rise counts after 0-1 h)", "src/ImdUSD.sol", "        uint256 prev = rb + 1 == b && rec != 0 ? (rec >> 112) & LOW_MASK : at;", "        uint256 prev = at;", "testFuzz_J3_hubMintDoesNotCountUntilItStood"),
    # A review before wave 7 (FramingR1HubBrake.t.sol).
    ("R1c feeBase reads a record of 0 as a real 0", "src/ImdUSD.sol", "return m == 0 || m - 1 > c ? c : m - 1;", "return m - 1 > c ? c : m - 1;", "test_known_R1c_recordZeroWindowCountsAFreshMintAtOnce"),
    ("BFB-2 a later zero supply is no record again", "src/ImdUSD.sol", "uint256 at = rec == 0 && pre == 0 ? 0 : Math.min(pre, LOW_MASK - 1) + 1;", "uint256 at = pre == 0 ? 0 : Math.min(pre, LOW_MASK - 1) + 1;", "test_C4_zeroRecordRecursAfterLaunch"),
    ("BFB-2 the launch's first write is a real 0", "src/ImdUSD.sol", "uint256 at = rec == 0 && pre == 0 ? 0 : Math.min(pre, LOW_MASK - 1) + 1;", "uint256 at = Math.min(pre, LOW_MASK - 1) + 1;", "test_known_R1c_recordZeroWindowCountsAFreshMintAtOnce"),
    ("R1 _noteStart: an all-zero record in bucket 0 is a record", "src/ImdUSD.sol", "        if (rb == b && rec != 0) {\n", "        if (rb == b) {\n", "test_bucketZero_firstNonZeroStartIsRecorded"),
    ("R1 _noteStart: an all-zero record is a previous bucket of 0", "src/ImdUSD.sol", "rb + 1 == b && rec != 0 ? (rec >> 112) & LOW_MASK : at", "rb + 1 == b ? (rec >> 112) & LOW_MASK : at", "test_bucketOne_emptyRecordIsNotAPreviousBucket"),
    # Wave-7 panel 1 judge (AuditW7JudgeHub.t.sol, test/house/unit/AuditW7JudgeOtherImd.t.sol).
    ("W7 L1 the mark falls TO the balance, not BY the outflow", H, "        return level > out ? level - out : 0;", "        out; uint256 r = token.balanceOf(address(this)); uint256 q = _reserveMarks[id] == 0 ? 0 : type(uint256).max; return r < q ? r : q;", "test_L1_parkedMintDoesNotHideTheRelease|test_L1_coverOutflowLowersTheMarkToo"),
    ("W7 L1 a cover outflow does not lower the mark", H, "            _fell(burned + paid);", "            _fell(0);", "test_L1_coverOutflowLowersTheMarkToo"),
    ("W7 L2 a frozen row's restore mints back covered", H, "        if (s.frozen) fc = 0;\n", "", "test_L2_frozenExoticRowCannotLiftTheExoticCeilingWithRestore|test_L2_frozenExoticRowCannotMoveANonExoticLossUnderTheMargin|test_L2_frozenRestoreStillMovesBad"),
    ("W7 L2 a frozen row's restore moves nothing (bad too)", H, "        if (s.frozen) fc = 0;", "        if (s.frozen) (fb, fc) = (0, 0);", "test_L2_frozenRestoreStillMovesBad"),
    ("W7 info house SET_OTHER_IMD lines unbounded at propose", "src/house/ParametersRules.sol", " || lines > type(uint128).max) revert OutOfBounds();", ") revert OutOfBounds(); lines;", "test_info_setOtherImdThatCannotApplyIsRefusedAtPropose"),
    ("J4 RETIRE_SLEEVE_TOKEN validated as 2 words", "src/ParametersRules.sol", "(, address t,) = abi.decode(payload, (uint8, address, bool));", "(, address t) = abi.decode(payload, (uint8, address));", "test_J4_shortRetirePayloadIsRefusedAtPropose"),
]

HUB_MATCH = "{test/unit/MinterHub.t.sol,test/invariant/HubInvariants.t.sol,test/unit/GovHubMarks.t.sol,test/unit/Core.t.sol,test/unit/AuditD1ExoticMargin.t.sol,test/unit/AuditD1ReserveOrder.t.sol,test/unit/AuditW6JudgeHub.t.sol,test/unit/AuditW6JudgeRetire.t.sol,test/unit/FixReviewD1BrakeRoundTrip.t.sol,test/unit/FixReview2D1BrakeRefill.t.sol,test/unit/FramingR1HubBrake.t.sol,test/unit/AuditW7JudgeHub.t.sol,test/house/unit/AuditW7JudgeOtherImd.t.sol,test/unit/AuditS12HubDrops.t.sol,test/unit/GoalDFeeBase.t.sol}"
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import mutlib  # the shared runner: a harness error is an ERROR (exit 1), never a kill; killed = a named test failed
mutlib.main("hub", ROWS, sys.argv[1:], mutlib.solar(HUB_MATCH, "solar-d1hub-mut"))
