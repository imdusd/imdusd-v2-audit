"""Regression for an internal review: a mutation list must never count a harness error as a kill.

1. parse(): compile errors, no JSON, an empty object and zero results raise HarnessError; a failing unit test, a broken
   invariant (by its invariant_failures name) and a skipped test are read right.
2. R7's proof, end to end: every mutation list runs against a `forge` on PATH that only errors (three shapes: an error and
   exit 1, a compile failure, an empty JSON object with exit 0). Each list must exit non-zero with an ERROR at the forge
   baseline (not an earlier check), count nothing as killed, and leave the worktree as it found it. A fourth stub is green
   at the baseline and errors on every mutant: each list must run its rows, report every row as an ERROR, 0 killed, exit 1.

    python3 -I test/fixtures/mutlib_selftest.py      (from the repo root; seconds, no real forge run)"""
import os, re, subprocess, sys, tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "test", "fixtures"))
import mutlib

LISTS = [
    ["test/fixtures/hub/mutants.py"], ["test/fixtures/bridge/mutants.py"], ["test/fixtures/morpho-lender/mutants.py"],
    ["test/fixtures/stable-module/mutants.py"], ["test/fixtures/fixed-loans/mutants.py"], ["test/fixtures/core/mutants.py"],
    ["test/fixtures/house-backstop/mutants.py"], ["script/house/mutate-house.py"], ["test/fixtures/reach-gate/mutants.py"],
    ["test/fixtures/stock-oracle/mutants.py", "--offline"],
]
STUBS = {
    "error": 'echo "Error: failed to acquire lock" >&2; exit 1',
    "compile": 'printf "Error: Compiler run failed:\\nerror: expected one of x\\n   --> src/Foo.sol:1:1\\n" >&2; exit 1',
    "empty": 'echo "{}"; exit 0',
    # green at the baseline (every test named by --match-test, else one test), then an error on every mutant: each ROW must
    # be an ERROR, never a kill
    "row": None,
}
bad = 0


def check(name, ok):
    global bad
    print(("ok   " if ok else "FAIL ") + name)
    bad += not ok


def raises(stdout, stderr, code):
    try:
        mutlib.parse(stdout, stderr, code)
        return False
    except mutlib.HarnessError:
        return True


check("parse: compile failure", raises("", "Error: Compiler run failed:\nerror: x\n  --> src/A.sol:1:1", 1))
check("parse: no JSON", raises("", "Error: failed to acquire lock", 1))
check("parse: empty object", raises("{}", "", 0))
check("parse: suite with no results", raises('{"a.t.sol:A":{"test_results":{}}}', "", 0))
ran, failed = mutlib.parse('{"a.t.sol:A":{"test_results":{"test_x()":{"status":"Failure"},"test_y()":{"status":"Success"},'
                           '"test_z()":{"status":"Skipped"},"invariant_a()":{"status":"Failure","invariant_failures":'
                           '[{"name":"invariant_b()"}]}}}}', "", 1)
check("parse: names, failures, invariant_failures, skipped",
      failed == {"test_x", "invariant_b"} and {"test_x", "test_y", "test_z", "invariant_a", "invariant_b"} <= ran)

stubdir = tempfile.mkdtemp(prefix="forge-stub-")
before = subprocess.run(["git", "status", "--porcelain"], cwd=ROOT, capture_output=True, text=True).stdout
ROW_STUB = f"""#!{sys.executable} -I
import json, os, re, sys
mark, a = os.environ["STUB_MARK"], sys.argv[1:]
# a baseline call = the first call of a list, or (stock-oracle) a grouped pattern "^(a|b)[(]"; every other call errors
base = not os.path.exists(mark) or ("--match-test" in a and a[a.index("--match-test") + 1].startswith("^("))
if not base:
    sys.stderr.write("Error: failed to acquire lock\\n"); sys.exit(1)
open(mark, "w").close()
pat = a[a.index("--match-test") + 1] if "--match-test" in a else "test_x"
names = re.findall(r"[A-Za-z_][A-Za-z0-9_]*", pat)
print(json.dumps({{"a.t.sol:A": {{"test_results": {{n + "()": {{"status": "Success"}} for n in names}}}}}}))
"""
for mode, body in STUBS.items():
    open(os.path.join(stubdir, "forge"), "w").write(ROW_STUB if body is None else "#!/bin/sh\n" + body + "\n")
    os.chmod(os.path.join(stubdir, "forge"), 0o755)
    for argv in LISTS:
        mark = os.path.join(stubdir, "baseline-done")
        if os.path.exists(mark):
            os.remove(mark)
        env = dict(os.environ, PATH=stubdir + os.pathsep + os.environ["PATH"], STUB_MARK=mark)
        p = subprocess.run([sys.executable, "-I", *argv], cwd=ROOT, env=env, capture_output=True, text=True, timeout=600)
        out = p.stdout + p.stderr
        if mode == "row":
            summary = [l for l in out.splitlines() if re.search(r": 0/\d+ killed by (a|the) named test", l)]
            ok = (p.returncode != 0 and "ERROR (baseline" not in out and bool(summary) and "ERROR: " in out
                  and not any(l.startswith("KILLED") or "'killed')" in l for l in out.splitlines()))
            check(f"{mode:8} {argv[0]}: exit {p.returncode}, {summary[0] if summary else out.strip()[-120:]}", ok)
            continue
        check(f"{mode:8} {argv[0]}: exit {p.returncode}, {'ERROR at the forge baseline' if 'ERROR (baseline' in out else out.strip()[-120:]}",
              p.returncode != 0 and "ERROR (baseline" in out and not any(l.startswith(("KILLED", "killed")) for l in out.splitlines()))
after = subprocess.run(["git", "status", "--porcelain"], cwd=ROOT, capture_output=True, text=True).stdout
check("worktree unchanged", before == after)
subprocess.run(["rm", "-rf", stubdir])
print(f"{'PASS' if not bad else 'FAIL'}: {bad} failures")
sys.exit(1 if bad else 0)
