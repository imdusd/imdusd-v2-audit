"""Mutation check for the fee-only toll hook (src/peg/PegHook.sol), goal audit fixes (peg-toll-hook F1, the path toll: the
toll priced on the path). Each row applies ONE textual change, runs the hook suites under Solar, and is KILLED only when a NAMED
expected test fails (the shared runner test/fixtures/mutlib.py: a harness error, a compile error or a baseline that is not green is
an ERROR, exit 1). Restores the file after each row (git checkout), so run it only on COMMITTED source, in a worktree no other
build is using:
    python3 -I test/fixtures/peg-hook/mutants.py [label filter]
EQUIVALENT, not rows: the early return on a zero end rate (the rate never falls along a move away from $1, so the walk would sum
0 anyway: gas only), `if (!found) continue;` (a word's last or first tick read as a tick has liquidityNet 0), and pricing a piece outside B0..B4 by
the in-band formula (the rate is constant there, so the same answer at any price the q math does not overflow at)."""
import os, sys

P = "src/peg/PegHook.sol"
SPLIT = "testFuzz_F1_splitAtWallPaysTheSameToll|test_F1_twoSwapsOverTheWallPayTheSameToll|testFuzz_splitAnyWayPaysTheSameToll|test_crossingThePegPaysOnlyTheAwayPart"
ROWS = [
    ("the toll priced at the swap's end (the old rule)", P, "        uint256 surcharge = FullMath.mulDiv(abs, n, d * (PIPS * FINE));",
     "        uint256 surcharge = abs * surchargeFor(end, p.zeroForOne) / PIPS; n;", "test_F1_twoSwapsOverTheWallPayTheSameToll|test_singleSwapPaysThePathAverage"),
    ("the path starts where the swap ends", P, "        uint160 start = lastSqrtPriceX96;", "        uint160 start = end;",
     "test_F1_twoSwapsOverTheWallPayTheSameToll|test_singleSwapPaysThePathAverage"),
    ("the start is never moved on", P, "        lastSqrtPriceX96 = end;\n        // The rate never falls", "        // The rate never falls", SPLIT),
    ("the start is not set at initialize", P, "        lastSqrtPriceX96 = sqrtPriceX96;\n", "", "test_FR3_firstSwapPastTheBandAfterInitialize"),
    ("walking up ignores the liquidity a crossed tick adds", P, "                w.liq += net;", "                net;", "testFuzz_splitAnyWayPaysTheSameToll"),
    ("walking down ignores the liquidity a crossed tick takes", P, "                w.liq -= net;", "                net;", "testFuzz_splitAnyWayPaysTheSameToll"),
    ("no split at the rate's breakpoints", P, "                _piece(w, lo, b[i]);\n                lo = b[i];", "                b[i];", SPLIT),
    ("the quote and stable measures swapped", P, "p = (w.unspec1 == stableIsToken0) ?", "p = (w.unspec1 != stableIsToken0) ?", SPLIT),
    ("the rate rounded to whole pips on the path", P, "        if (dev < wall) return SOFT_CAP * FINE * (dev - band) / (wall - band);",
     "        if (dev < wall) return SOFT_CAP * (dev - band) / (wall - band) * FINE;", "test_F1_twoSwapsOverTheWallPayTheSameToll|testFuzz_F1_splitAtWallPaysTheSameToll"),
    ("G2 F1 the early return tests the whole-pip rate", P, "        if (_rate(stablePrice(end), stableIsToken0 == p.zeroForOne) == 0) return (IHooks.afterSwap.selector, 0);",
     "        if (surchargeFor(end, p.zeroForOne) == 0) return (IHooks.afterSwap.selector, 0);", "test_F1g2_splitAtSubPipEdgeBuy|test_F1g2_splitAtSubPipEdgeSell"),
    ("9c PegHook built at an address without its hook bits", P, "        if (uint160(address(this)) & Hooks.ALL_HOOK_MASK != FLAGS) revert HookAddressMismatch();\n", "", "test_constructorNeedsItsAddresses"),
]

PEG_MATCH = "{test/unit/PegHook.t.sol,test/unit/GoalEPegToll.t.sol}"
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import mutlib  # the shared runner: a harness error is an ERROR (exit 1), never a kill; killed = a named test failed
mutlib.main("peg-hook", ROWS, sys.argv[1:], mutlib.solar(PEG_MATCH, "solar-d1peg-mut"))
