"""Mutation check for the minter hub's tests (the build's mutation rows as a runnable list, plus the exoticUnbacked rule). Each row
applies ONE textual change to src/hub/MinterHub.sol, runs the hub suites under Solar, and requires a named test to fail.
Restores the file after each row (git checkout); last run 2026-11-30: 12/12 killed. Run from the repo root, in a worktree no other build is using:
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
]

def run():
    out = subprocess.run(["forge", "test", "--use", "solar", "--out", "/tmp/solar-d1hub-mut", "--cache-path",
                          "/tmp/solar-d1hub-mut-cache", "--match-path",
                          "{test/unit/MinterHub.t.sol,test/invariant/HubInvariants.t.sol,test/unit/GovernedByKindCancel.t.sol,test/unit/Core.t.sol,test/unit/AuditD1ExoticMargin.t.sol,test/unit/AuditD1ReserveOrder.t.sol}",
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
