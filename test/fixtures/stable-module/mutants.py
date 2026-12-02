"""Mutation check for the stable module's tests (the build's mutation rows as a runnable list,
with the later behaviours added). Each row applies ONE textual change to
src/peg/StableModule.sol, runs the module suites under Solar, and requires a named test to fail. Restores the file after each
row (git checkout); last run before wave 7 (rows of a review before wave 7 added): 32/32 killed. Run from the repo root, in a worktree no other build is using: python3 -I test/fixtures/stable-module/mutants.py"""
import json, subprocess, sys

S = "src/peg/StableModule.sol"
ROWS = [
    ("M2a no band check in mint", S, "if (!inBand) revert OutOfBand();", "inBand;", "test_P2_mintOnlyInBandFreshAndUnderTheCap|test_T3_depegTo88AndBack"),
    ("M2b no reopen delay in poke", S, "if (block.timestamp - since >= l.reopenDelay) {", "if (true) {", "test_T3_depegTo88AndBack"),
    ("mint ignores the round history inside reopenDelay", S, "if (!inBand || !held) return (p, inBand);", "return (p, inBand);", "test_depegBetweenPokesHoldsMintingForTheDelay"),
    ("M3c mint allowed onto an unsound leg", S, "if (!_sound(l, s, scale)) revert Impaired();", "s;", "test_P10_T5_vaultLoss"),
    ("M6 MAX_EXIT_FEE 2%", S, "MAX_EXIT_FEE = 0.01e18;", "MAX_EXIT_FEE = 0.02e18;", "test_P12_governanceBounds"),
    ("_settle burns nothing (settleLoss() now = poke)", S, "            uint256 paid = hub.restore(held < owed ? held : owed);\n            hub.burn(paid);", "            uint256 paid = 0;", "test_recoveredFreezeIsUnbookedAndTheBrakeClears"),
    ("D2/D3 poke restores nothing from owned value", S, "            l.minted += uint128(hub.restore(own));", "            own;", "test_D2_recoveredLossRefillsTheHubReserve|test_D3_partialLossClearsWithTheLegOpen|testFuzz_recoveredLossEndsWhole"),
    ("D2/D3 poke restores from a frozen leg", S, "        good = good && _freeze(l) == CLEAR;\n", "", "test_D2_aPokeWhileFrozenRestoresNothing"),
    ("REOPEN while the row owes", S, "            if (_settle() != 0) revert Impaired();", "            _settle();", "test_D2_recoveredLossRefillsTheHubReserve"),
    ("D1 any non-zero word freezes", S, "return v == 0 ? CLEAR : v == 1 ? FROZEN : UNREADABLE;", "return v == 0 ? CLEAR : FROZEN;", "test_D1_aNonFlagAnswerClosesMintingButNeverExits"),
    ("D4 an abandoned adapter may be listed again", S, "adapter.code.length == 0 || strandedOf[adapter] != 0 ||", "adapter.code.length == 0 ||", "test_D4_anAbandonedAdapterIsNeverListedAgain"),
    ("D5 a refusal keeps a pending REOPEN (the halt is _report's since a review before wave 7)", S, "    function _report(uint256 index, Leg storage l, uint256 amount) internal {\n        _clear(REOPEN | uint8(index));", "    function _report(uint256 index, Leg storage l, uint256 amount) internal {", "test_D5_aVaultRefusalDropsAPendingReopen"),
    ("W maxMint counts the held imdUSD the loss takes", S, "        if (held > owed) room += held - owed;", "        room += held; owed;", "testFuzz_W_maxMintNeverOverstates"),
    ("C1 applyPending inside a module call", S, "        if (_entered()) revert ReentrancyGuardReentrantCall();\n", "", "test_applyPendingRefusedInsideAModuleCall"),
    ("abandonVault keeps the pending SET_YIELD", S,
     "        _clear(SET_YIELD | uint8(index));\n        address a = l.adapter;\n        if (a == address(0)) return;",
     "        address a = l.adapter;\n        if (a == address(0)) return;", "test_abandonDropsThePendingSetYield"),
    ("abandonVault does not record the stranded adapter (recover refuses)", S, "strandedOf[a] = index + 1;", "", "test_blindVault_abandonRecoverReopen"),
    ("abandonVault does not report the shortfall it opens", S,
     "_report(index, l, backed < l.minted ? l.minted - backed : 0);", "backed;", "test_stuckVault_firstRefusalHaltsThenAbandon"),
    # Wave-6 swarm audit, panel 2 judge findings.
    ("J0 a refusal met by an oversized exit reverts (undoing the halt)", S, "        if (amountIn > maxIn) {\n            if (refused) return 0;", "        if (amountIn > maxIn) {", "test_J0_aRefusalMetByAnExitHaltsTheLegForGood|test_J0_maxRedeemExitMakesTheHaltStick"),
    ("J0 a refusal met by a slipped exit reverts", S, "        if (out == 0 || out < minOut) {\n            if (refused) return 0;", "        if (out == 0 || out < minOut) {", "test_J0_slippedExitAfterARefusalKeepsTheHalt"),
    ("J1 rebalance deposits into a short or halted leg", S, "            if (l.halted || !healthy) revert Impaired();\n", "", "test_J1_rebalanceNeverFeedsAVaultThatReadsShort|test_J1_rebalanceNeverFeedsTheVaultOfAHaltedLeg"),
    ("J1 rebalance deposits into a halted leg", S, "            if (l.halted || !healthy) revert Impaired();", "            if (!healthy) revert Impaired();", "test_J1_rebalanceNeverFeedsTheVaultOfAHaltedLeg"),
    ("J2 poke's restore ignores the cap", S, "            if (own > c - m) own = c - m;\n", "", "test_J2_pokeRestoreNeverLiftsMintedOverTheCap|test_J2_pokeRestoreStopsAtTheCapRoom"),
    ("J3 the harvest clock moves before the read", S, "        try IYieldAdapter(l.adapter).assets() returns (uint256 v) {\n            l.harvestedAt = uint40(block.timestamp);", "        l.harvestedAt = uint40(block.timestamp);\n        try IYieldAdapter(l.adapter).assets() returns (uint256 v) {", "test_J3_shortGasHarvestNeverResetsTheClock"),
    ("J4 SET_YIELD runs the old vault unlocked", S, "                    _nonReentrantBefore();\n                    if (all != 0) IYieldAdapter(old).withdraw(all, address(this));\n                    _nonReentrantAfter();", "                    if (all != 0) IYieldAdapter(old).withdraw(all, address(this));", "test_J4_noReentryWhileSetYieldEmptiesTheOldVault"),
    ("J5 a relisting starts open", S, "        if (legIndex[c.stable] != 0) l.halted = true;\n", "", "test_J5_relistedStableWaitsForTheRowToBeWhole"),
    ("J6 a replaced index stays governable", S, " || legIndex[legs[i].stable] != i + 1) revert UnknownKind();", ") revert UnknownKind();", "test_J6_aReplacedIndexIsNotGovernable|test_J6_deadIndexCannotListTheLiveAdapter"),
    ("J7 the vault view gets all the gas", S, "IYieldAdapter(a).assets{gas: VIEW_GAS}()", "IYieldAdapter(a).assets()", "test_J7_aGasBurningViewDoesNotPriceExitsOutOfABlock"),
    # A review before wave 7 (FixReviewD2StableGas.t.sol): a failed pull halts the leg only when the call carried PULL_GAS.
    ("D2 no gas floor on a failed pull (before the fix)", S, "            if (g < PULL_GAS) revert PullGas();\n", "", "test_D2_noGasLimitFakesARefusal|test_D2_rebalanceCannotBeStarvedIntoAHalt"),
    ("D2 floor too low (1M)", S, "uint256 internal constant PULL_GAS = 5_000_000;", "uint256 internal constant PULL_GAS = 1_000_000;", "test_D2_noGasLimitFakesARefusal|testFuzz_D2_honestHeavyVaultNeverHalts"),
    ("D2 floor so high a real refusal never halts", S, "uint256 internal constant PULL_GAS = 5_000_000;", "uint256 internal constant PULL_GAS = 50_000_000;", "test_D2_realRefusalStillHalts"),
    ("D2 close no longer drops a pending REOPEN (halt dedupe)", S, "        _report(index, _leg(index), 0); // the halt alone (a pending REOPEN dies with it)", "        _leg(index).halted = true;", None),
    # A review before wave 7: the constructor case that ran only without dynamic test linking (PegHook.t.sol).
    ("FR2 PegHook built at an address without its hook bits", "src/peg/PegHook.sol", "        if (uint160(address(this)) & Hooks.ALL_HOOK_MASK != FLAGS) revert HookAddressMismatch();\n", "", "test_constructorNeedsItsAddresses"),
    ("J8 a zero round ends the history", S, "            if (at == 0) break;", "            if (a == 0) break;", "test_J8_aZeroRoundInsideTheDelayHoldsMinting"),
]

def run():
    out = subprocess.run(["forge", "test", "--use", "solar", "--no-dynamic-test-linking", "--out", "/tmp/solar-d1sm-mut", "--cache-path",
                          "/tmp/solar-d1sm-mut-cache", "--match-path",
                          "{test/unit/StableModule.t.sol,test/unit/AuditD1Stable.t.sol,test/invariant/StableInvariants.t.sol,test/unit/PegHook.t.sol,test/unit/AuditW6Stable.t.sol,test/unit/AuditW6JudgeStable.t.sol,test/unit/FixReviewD2StableGas.t.sol}",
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
