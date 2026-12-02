"""Mutation check for the minter hub's tests (the build's mutation rows as a runnable list, plus the exoticUnbacked rule). Each row
applies ONE textual change to src/hub/MinterHub.sol, runs the hub suites under Solar, and requires a named test to fail.
Restores the file after each row (git checkout); last run before wave 7 (rows of a review before wave 7 added): 35/35 killed. Run from the repo root, in a worktree no other build is using:
python3 -I test/fixtures/hub/mutants.py"""
import json, subprocess, sys

H = "src/hub/MinterHub.sol"
ROWS = [
    ("P1 mint ignores the row cap", H, "if (_used(s) + amount > s.cap) revert OverCap();", "", "testFuzz_P1_noMintOverTheCap|test_P1_capUp"),
    ("P2 bad not counted against the cap", H, "return uint256(s.outstanding) + s.bad + s.covered;", "return uint256(s.outstanding) + s.covered;", "test_P2_reportedLossFreesNoRoom"),
    ("A covered not counted against the cap (a review before wave 6)", H, "return uint256(s.outstanding) + s.bad + s.covered;", "return uint256(s.outstanding) + s.bad;", None),
    ("A the reserve's cover frees the row's room", H, "        s.covered += uint128(paid);\n        totalBad -= uint128(paid);\n        totalCovered += uint128(paid);",
     "        totalBad -= uint128(paid);\n        _less(s, paid);", None),
    ("A restore mints nothing back into the reserve", H, "        if (fc != 0) token.mint(address(this), fc);", "", None),
    ("A repayReserve lowers covered without pulling imdUSD", H, "        token.transferFrom(msg.sender, address(this), paid);\n    }", "    }", None),
    ("A RELEASE_COVERED not clamped at apply", H, "                if (amount > c) amount = c;\n", "", "test_A_releaseCoveredIsClampedAtApply"),
    ("A lossOf leaves out covered", H, "            (bad, mark) = (uint256(s.bad) + s.covered, s.mark);", "            (bad, mark) = (uint256(s.bad), s.mark);", None),
    ("P3 no total check at mint", H, "if (tu > totalCap) revert OverTotal();", "", "test_P3_totals"),
    ("P3 no exotic check at mint", H, "if (eu > exoticCap) revert OverExotic();", "", "test_P3_totals"),
    ("P5 lowerCap leaves the pending loosening", H, "_clear(SET_CAP | uint8(index));\n        if (cap < s.cap) {", "if (cap < s.cap) {", "testFuzz_P5_instantLowersNeverRevertAndStick|test_P5_strangerAppliesTheRaiseJustBeforeTheLower"),
    ("P5 freeze leaves the pending UNFREEZE", H, "_clear(UNFREEZE | uint8(index));", "", "testFuzz_P5_instantLowersNeverRevertAndStick"),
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
    ("J0 apply reads the reserve of this instant", H, "        _check(payload, low < r ? low : r);", "        _check(payload, r);", "test_J0_spokeRoundTripCannotApplyAnExoticCapTheReserveDoesNotBack"),
    ("J0 a cover does not lower the low-water mark", H, "            token.burn(address(this), burned + paid);\n            _fell();", "            token.burn(address(this), burned + paid);", "test_J0_spokeRoundTripCannotApplyAnExoticCapTheReserveDoesNotBack"),
    ("J0 RELEASE_RESERVE does not lower the mark", H, "            token.transfer(treasury, amount);\n            _fell();", "            token.transfer(treasury, amount);", "test_J0_releaseInsideTheWindowLowersTheMark"),
    ("J0 propose does not start the mark", H, "            reserveLow = reserve();\n", "", "test_J0_backedRaiseApplies_lateTopUpDoesNot"),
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
    ("R1a every reserve-kind propose restarts reserveLow", H, ") && pendingKinds & RESERVE_KINDS == 1 << kind) {", ")) {", "test_R1a_secondReserveKindKeepsTheLowWaterMark"),
    ("R1c feeBase reads a record of 0 as a real 0", "src/ImdUSD.sol", "return m == 0 || m > c ? c : m;", "return m > c ? c : m;", "test_known_R1c_recordZeroWindowCountsAFreshMintAtOnce"),
    ("R1 _noteStart: an all-zero record in bucket 0 is a record", "src/ImdUSD.sol", "        if (rb == b && rec != 0) {\n", "        if (rb == b) {\n", "test_bucketZero_firstNonZeroStartIsRecorded"),
    ("R1 _noteStart: an all-zero record is a previous bucket of 0", "src/ImdUSD.sol", "rb + 1 == b && rec != 0 ? (rec >> 112) & LOW_MASK : at", "rb + 1 == b ? (rec >> 112) & LOW_MASK : at", "test_bucketOne_emptyRecordIsNotAPreviousBucket"),
    ("J4 RETIRE_SLEEVE_TOKEN validated as 2 words", "src/ParametersRules.sol", "(, address t,) = abi.decode(payload, (uint8, address, bool));", "(, address t) = abi.decode(payload, (uint8, address));", "test_J4_shortRetirePayloadIsRefusedAtPropose"),
]

def run():
    out = subprocess.run(["forge", "test", "--use", "solar", "--no-dynamic-test-linking", "--out", "/tmp/solar-d1hub-mut", "--cache-path",
                          "/tmp/solar-d1hub-mut-cache", "--match-path",
                          "{test/unit/MinterHub.t.sol,test/invariant/HubInvariants.t.sol,test/unit/GovernedByKindCancel.t.sol,test/unit/Core.t.sol,test/unit/AuditD1ExoticMargin.t.sol,test/unit/AuditD1ReserveOrder.t.sol,test/unit/AuditW6JudgeHub.t.sol,test/unit/AuditW6JudgeRetire.t.sol,test/unit/FixReviewD1BrakeRoundTrip.t.sol,test/unit/FixReview2D1BrakeRefill.t.sol,test/unit/FramingR1HubBrake.t.sol}",
                          "--json"], capture_output=True, text=True)
    failed = set()
    try:
        j = json.loads(out.stdout[out.stdout.index("{"):])
        for suite in j.values():
            for name, r in suite["test_results"].items():
                if r["status"] != "Success":
                    failed.add(name.split("(")[0])
    except Exception:
        return None
    return failed

killed = 0
for (label, f, old, new, want) in ROWS:
    src = open(f).read()
    if src.count(old) != 1:
        print(f"SKIP (pattern count {src.count(old)}): {label}")
        continue
    open(f, "w").write(src.replace(old, new))
    try:
        failed = run()
    finally:
        subprocess.run(["git", "checkout", "--", f])
    if failed is None:
        print(f"KILLED (does not compile): {label}")
        killed += 1
        continue
    hit = sorted(failed) if want is None else [w for w in want.split("|") if w in failed]
    status = "KILLED" if hit else "SURVIVED"
    killed += bool(hit)
    print(f"{status}: {label} -> failing: {sorted(failed)}", flush=True)
print(f"{killed}/{len(ROWS)} killed")
sys.exit(0 if killed == len(ROWS) else 1)
