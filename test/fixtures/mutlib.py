"""Shared runner for every mutation list (an internal review).

The rule: a row counts as KILLED only when a NAMED expected test failed on the mutant.
Everything else is an ERROR that fails the run (exit 1): forge missing or timed out, no JSON, a compile error (in the mutated
file or anywhere else), zero test results, a row whose text is not found exactly once, a baseline that is not green, a wanted
test that does not exist, or a file left changed after the row. A harness error is never a kill.

Each list calls `main(title, rows, args, ...)`; rows are (label, path, old, new, want) with want = "nameA|nameB" (never None).
Before the rows, the unmutated suites run once and must be green (a test failing on clean code would "kill" every row) and
every wanted name must be defined in test/. Each run gets fresh fuzz / invariant failure dirs, so a counterexample persisted by
one row is never replayed into the next. Files are restored with `git checkout`, so the mutated files must be COMMITTED and
clean (checked), and the worktree must not be used by another build while a list runs.

    python3 -I test/fixtures/<list>/mutants.py [label filter]   (from the repo root)
"""
import json, os, re, subprocess, sys, tempfile

TIMEOUT = int(os.environ.get("MUT_TIMEOUT", "3600"))


class HarnessError(Exception):
    pass


def _last(text, n=1):
    lines = [l for l in text.strip().splitlines() if l.strip()]
    return " / ".join(lines[-n:])[:300] if lines else "(no output)"


def parse(stdout, stderr, code):
    """forge test --json output -> (ran, failed): sets of test names without '(...)'. A broken invariant campaign adds the
    names of the invariants that broke (forge keys a contract's whole campaign under one invariant name). Raises HarnessError
    when forge did not compile or produced no test results."""
    text = (stdout or "") + "\n" + (stderr or "")
    if "Compiler run failed" in text:
        m = re.search(r"-->\s*(\S+?):\d+|╭▸ (\S+?):\d+", text)
        where = (m.group(1) or m.group(2)) if m else "?"
        e = re.search(r"^(?:error|Error)[^\n]*: (?!Compiler run failed)[^\n]+", text, re.M)
        raise HarnessError(f"does not compile (first error in {where}): {e.group(0)[:200] if e else _last(text)}")
    try:
        j = json.loads(stdout[stdout.index("{"):])
    except Exception:
        raise HarnessError(f"no JSON from forge (exit {code}): {_last(stderr or stdout, 2)}")
    if not isinstance(j, dict):
        raise HarnessError("forge JSON is not an object")
    ran, failed = set(), set()
    for suite in j.values():
        for name, r in (suite.get("test_results") or {}).items():
            n = name.split("(")[0]
            ran.add(n)
            if r.get("status") not in ("Success", "Skipped"):
                broken = [f["name"].split("(")[0] for f in (r.get("invariant_failures") or []) if f.get("name")]
                ran.update(broken)
                failed.update(broken or [n])
    if not ran:
        raise HarnessError(f"forge produced no test results (exit {code}): {_last(stderr or stdout, 2)}")
    return ran, failed


def forge(args, cwd=None):
    """Run `forge test <args> --json` with fresh failure-persist dirs; return parse()'s (ran, failed)."""
    fails = tempfile.mkdtemp(prefix="mut-fails-")
    env = dict(os.environ, FOUNDRY_FUZZ_FAILURE_PERSIST_DIR=f"{fails}/fuzz", FOUNDRY_INVARIANT_FAILURE_PERSIST_DIR=f"{fails}/invariant")
    try:
        p = subprocess.run(["forge", "test", *args, "--json"], capture_output=True, text=True, env=env, cwd=cwd, timeout=TIMEOUT)
    except FileNotFoundError:
        raise HarnessError("forge not found on PATH")
    except subprocess.TimeoutExpired:
        raise HarnessError(f"forge timed out after {TIMEOUT} s")
    finally:
        subprocess.run(["rm", "-rf", fails])
    return parse(p.stdout, p.stderr, p.returncode)


def solar(match_path, out, extra=()):
    """The standard Solar run of a list: its own out/cache dirs, no dynamic test linking."""
    return lambda: forge(["--use", "solar", "--no-dynamic-test-linking", "--out", f"/tmp/{out}", "--cache-path", f"/tmp/{out}-cache",
                          "--match-path", match_path, *extra])


def _defined(names):
    """Names not defined as a function anywhere under test/."""
    missing = []
    for n in names:
        r = subprocess.run(["git", "grep", "--untracked", "-q", "-E", rf"function {re.escape(n)}\(", "--", "test"], capture_output=True)
        if r.returncode != 0:
            missing.append(n)
    return missing


def _clean(paths):
    r = subprocess.run(["git", "status", "--porcelain", "--", *sorted(paths)], capture_output=True, text=True)
    if r.returncode != 0:
        return f"git status failed: {_last(r.stderr)}"
    return r.stdout.strip()


def main(title, rows, args, run):
    """rows: (label, path, old, new, want). args: sys.argv[1:] (an optional label filter). run: () -> (ran, failed)."""
    flt = args[0] if args else ""
    rows = [r for r in rows if flt in r[0]]
    if not rows:
        print(f"ERROR: no row matches {flt!r}")
        sys.exit(1)
    for r in rows:
        if not r[4] or not isinstance(r[4], str):
            print(f"ERROR: row has no named expected test: {r[0]}")
            sys.exit(1)
    paths = {r[1] for r in rows}
    dirty = _clean(paths)
    if dirty:
        print(f"ERROR: mutated files must be committed and clean (restored by git checkout):\n{dirty}")
        sys.exit(1)
    wanted = sorted({w for r in rows for w in r[4].split("|")})
    missing = _defined(wanted)
    if missing:
        print(f"ERROR: wanted tests not defined under test/: {missing}")
        sys.exit(1)
    try:
        ran, failed = run()
    except HarnessError as e:
        print(f"ERROR (baseline, unmutated): {e}")
        sys.exit(1)
    if failed:
        print(f"ERROR (baseline, unmutated): not green, failing {sorted(failed)}")
        sys.exit(1)
    print(f"{title}: baseline green, {len(ran)} tests; {len(rows)} rows", flush=True)
    killed, survived, errors = [], [], []
    for (label, path, old, new, want) in rows:
        src = open(path).read()
        if src.count(old) != 1:
            errors.append(label)
            print(f"ERROR (text found {src.count(old)} times): {label}", flush=True)
            continue
        open(path, "w").write(src.replace(old, new))
        try:
            ran, failed = run()
        except HarnessError as e:
            ran, failed, err = None, None, str(e)
        finally:
            subprocess.run(["git", "checkout", "-q", "--", path])
        if open(path).read() != src:
            print(f"ERROR: {path} not restored after {label}; stopping")
            sys.exit(1)
        if failed is None:
            errors.append(label)
            print(f"ERROR: {label} -> {err}", flush=True)
            continue
        hit = [w for w in want.split("|") if w in failed]
        if hit:
            killed.append(label)
            print(f"KILLED: {label} -> {hit}; failing {len(failed)}", flush=True)
        else:
            survived.append(label)
            print(f"SURVIVED: {label} -> wanted {want}; failing {sorted(failed)[:8]}", flush=True)
    print(f"{title}: {len(killed)}/{len(rows)} killed by a named test, {len(survived)} survived, {len(errors)} errors")
    sys.exit(0 if len(killed) == len(rows) else 1)
