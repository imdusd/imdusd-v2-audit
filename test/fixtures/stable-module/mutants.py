"""Mutation check for the stable module's tests (the build's mutation rows as a runnable list,
with the later behaviours added). Each row applies ONE textual change to
src/peg/StableModule.sol, runs the module suites under Solar, and requires a named test to fail. Restores the file after each
row (git checkout); last run 2026-11-30: 9/9 killed. Run from the repo root, in a worktree no other build is using: python3 -I test/fixtures/stable-module/mutants.py"""
import json, subprocess, sys

S = "src/peg/StableModule.sol"
ROWS = [
    ("M2a no band check in mint", S, "if (!inBand) revert OutOfBand();", "inBand;", "test_P2_mintOnlyInBandFreshAndUnderTheCap|test_T3_depegTo88AndBack"),
    ("M2b no reopen delay in poke", S, "if (block.timestamp - since >= l.reopenDelay) {", "if (true) {", "test_T3_depegTo88AndBack"),
    ("mint ignores the round history inside reopenDelay", S, "if (!inBand || !held) return (p, inBand);", "return (p, inBand);", "test_depegBetweenPokesHoldsMintingForTheDelay"),
    ("M3c mint allowed onto an unsound leg", S, "if (!_sound(l, s, scale)) revert Impaired();", "s;", "test_P10_T5_vaultLoss"),
    ("M6 MAX_EXIT_FEE 2%", S, "MAX_EXIT_FEE = 0.01e18;", "MAX_EXIT_FEE = 0.02e18;", "test_P12_governanceBounds"),
    ("settleLoss burns nothing", S, "            uint256 paid = hub.restore(held < owed ? held : owed);\n            hub.burn(paid);", "            uint256 paid = 0;", "test_recoveredFreezeIsUnbookedAndTheBrakeClears"),
    ("D2/D3 poke restores nothing from owned value", S, "            l.minted += uint128(hub.restore(own < owed ? own : owed));", "            own;", "test_D2_recoveredLossRefillsTheHubReserve|test_D3_partialLossClearsWithTheLegOpen|testFuzz_recoveredLossEndsWhole"),
    ("D2/D3 poke restores from a frozen leg", S, "        good = good && _freeze(l) == CLEAR;\n", "", "test_D2_aPokeWhileFrozenRestoresNothing"),
    ("REOPEN while the row owes", S, "            if (_settle() != 0) revert Impaired();", "            _settle();", "test_D2_recoveredLossRefillsTheHubReserve"),
    ("D1 any non-zero word freezes", S, "return v == 0 ? CLEAR : v == 1 ? FROZEN : UNREADABLE;", "return v == 0 ? CLEAR : FROZEN;", "test_D1_aNonFlagAnswerClosesMintingButNeverExits"),
    ("D4 an abandoned adapter may be listed again", S, "adapter.code.length == 0 || strandedOf[adapter] != 0 ||", "adapter.code.length == 0 ||", "test_D4_anAbandonedAdapterIsNeverListedAgain"),
    ("D5 a refusal keeps a pending REOPEN", S, "            _clear(REOPEN | uint8(index)); // a review before wave 6", "            // a review before wave 6", "test_D5_aVaultRefusalDropsAPendingReopen"),
    ("W maxMint counts the held imdUSD the loss takes", S, "        if (held > owed) room += held - owed;", "        room += held; owed;", "testFuzz_W_maxMintNeverOverstates"),
    ("C1 applyPending inside a module call", S, "        if (_entered()) revert ReentrancyGuardReentrantCall();\n", "", "test_applyPendingRefusedInsideAModuleCall"),
    ("abandonVault keeps the pending SET_YIELD", S,
     "        _clear(SET_YIELD | uint8(index));\n        address a = l.adapter;\n        if (a == address(0)) return;",
     "        address a = l.adapter;\n        if (a == address(0)) return;", "test_abandonDropsThePendingSetYield"),
    ("abandonVault does not record the stranded adapter (recover refuses)", S, "strandedOf[a] = index + 1;", "", "test_blindVault_abandonRecoverReopen"),
    ("abandonVault does not report the shortfall it opens", S,
     "_report(index, l, backed < l.minted ? l.minted - backed : 0);", "backed;", "test_stuckVault_firstRefusalHaltsThenAbandon"),
]

def run():
    out = subprocess.run(["forge", "test", "--use", "solar", "--out", "/tmp/solar-d1sm-mut", "--cache-path",
                          "/tmp/solar-d1sm-mut-cache", "--match-path",
                          "{test/unit/StableModule.t.sol,test/unit/AuditD1Stable.t.sol,test/invariant/StableInvariants.t.sol,test/unit/PegHook.t.sol,test/unit/AuditW6Stable.t.sol}",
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
