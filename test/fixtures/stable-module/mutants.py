"""Mutation check for the stable module's tests (the build's mutation rows as a runnable list,
with the later behaviours added). Each row applies ONE textual change to
src/peg/StableModule.sol, runs the module suites under Solar, and requires a named test to fail. Restores the file after each
row (git checkout). An internal review: runs through test/fixtures/mutlib.py (a harness error is an ERROR, exit 1,
never a kill; every row names the test that must fail; earlier "N/N killed" lines from this list could not be told from a run
where forge never ran). Run from the repo root, in a worktree no other build is using: python3 -I test/fixtures/stable-module/mutants.py
A review before wave 7 (test rot): forge runs a contract's invariants as ONE campaign and its --json keys the campaign under the
first invariant's name (invariant_P1_backedShortOfAnExternalLoss), whichever invariant broke. The failing set therefore
names the invariants that actually broke (invariant_failures), and each row gets fresh fuzz / invariant failure dirs, so a
counterexample persisted by an earlier row is never replayed into a later one."""
import os, sys

S = "src/peg/StableModule.sol"
ROWS = [
    # The structure pass: the rows "an instant act leaves the pending loosening" are GONE with the code they mutated (no
    # contract holds or drops a pending change any more). Their property (nothing queued lands unless the Safe executes it; the
    # Safe's batch [timelock.cancelAll(target), act] withdraws it) is the Timelock's: test/fixtures/timelock/mutants.py.
    ("FR D1 views count frozen idle", S, "        liquidWad = ((frozen ? 0 : s.idle) + s.vaultLiquid) * scale;", "        liquidWad = (s.idle + s.vaultLiquid) * scale;", "testFuzz_viewsMatchRedeem_frozenAndNot"),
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
    # "W maxMint counts the held imdUSD the loss takes": maxMint left the module (wave-7 panel-2 size); its formula lives in
    # test/utils/StableKit.sol StableViews.maxMint, which testFuzz_W_maxMintNeverOverstates still checks against real mints.
    ("C1 a change executed inside a module call (the Safe re-entered mid-exit)", S, "        if (_entered()) revert ReentrancyGuardReentrantCall();\n", "", "test_applyPendingRefusedInsideAModuleCall"),
    # Wave-6 swarm audit, panel 2 judge findings.
    ("J1 rebalance deposits into a short or halted leg", S, "            if (l.halted || !_sound(l, s, scale) || (l.booked - s.vault) * 1e6 > l.booked) revert Impaired();\n", "", "test_J1_rebalanceNeverFeedsAVaultThatReadsShort|test_J1_rebalanceNeverFeedsTheVaultOfAHaltedLeg|test_J1_closedLegNeverFeedsASoundVault"),
    # ^ since SDC-1 (goal audit E) the post-deposit read also refuses a short vault and the halted leg's short vault, so of the
    # three J1 tests only the closed (halted) leg over a SOUND vault still needs this pre-check: it is the binding kill here.
    ("J1 rebalance deposits into a halted leg", S, "            if (l.halted || !_sound(l, s, scale) ||", "            if (!_sound(l, s, scale) ||", "test_J1_rebalanceNeverFeedsTheVaultOfAHaltedLeg|test_J1_closedLegNeverFeedsASoundVault"),
    ("J2 poke's restore ignores the cap", S, "            if (own > c - m) own = c - m;\n", "", "test_J2_pokeRestoreNeverLiftsMintedOverTheCap|test_J2_pokeRestoreStopsAtTheCapRoom"),
    ("J3 the harvest clock moves before the read", S, "        (bool ok, uint256 v) = _view(l.adapter, IYieldAdapter.assets.selector);\n        if (ok && v > b) {\n            l.harvestedAt = uint40(block.timestamp);", "        l.harvestedAt = uint40(block.timestamp);\n        (bool ok, uint256 v) = _view(l.adapter, IYieldAdapter.assets.selector);\n        if (ok && v > b) {", "test_J3_shortGasHarvestNeverResetsTheClock"),
    ("J5 a relisting starts open", S, "        if (legIndex[c.stable] != 0) l.halted = true;\n", "", "test_J5_relistedStableWaitsForTheRowToBeWhole"),
    ("J6 a replaced index stays governable", S, " || legIndex[legs[i].stable] != i + 1) revert UnknownKind();", ") revert UnknownKind();", "test_J6_aReplacedIndexIsNotGovernable|test_J6_deadIndexCannotListTheLiveAdapter"),
    ("J7 the vault view gets all the gas", S, "ok := staticcall(VIEW_GAS, a, 0, 4, 0, 0x20)", "ok := staticcall(gas(), a, 0, 4, 0, 0x20)", "test_J7_aGasBurningViewDoesNotPriceExitsOutOfABlock"),
    # A review before wave 7: the constructor case that ran only without dynamic test linking (PegHook.t.sol).
    ("FR2 PegHook built at an address without its hook bits", "src/peg/PegHook.sol", "        if (uint160(address(this)) & Hooks.ALL_HOOK_MASK != FLAGS) revert HookAddressMismatch();\n", "", "test_constructorNeedsItsAddresses"),
    ("J8 a zero round ends the history", S, "            if (at == 0) break;", "            if (a == 0) break;", "test_J8_aZeroRoundInsideTheDelayHoldsMinting"),
    # Wave-7 swarm audit, panel 2 judge findings (AuditW7JudgeStable.t.sol).
    # RETIRED (a review of the goal-audit fixes), EQUIVALENT BY REDUNDANCY, not rows: "W7 M1 rebalance deposits
    # into a vault reading under booked" (drop `|| (l.booked - s.vault) * 1e6 > l.booked` from the pre-check) and "W7 M1 rebalance
    # deposits into a vault releasing nothing" (`!_sound(..)` -> `!healthy`). SDC-1's read AFTER the deposit refuses the same
    # vaults (booked then includes the old booking, so a short read fails `(b - s.vault) * 1e6 > b`; a vault releasing nothing
    # fails `dep > s.vaultLiquid + dep / 1e6`), and both M1 tests still pass with either pre-check removed. The property is now
    # pinned by the SDC-1 rows "no read-back of what the vault was given" and "a vault releasing anything counts as releasing
    # the deposit" below. The pre-check stays in the source (cheaper refusal, no transfer out first).
    ("W7 M1 no rounding tolerance (liveness)", S, "(l.booked - s.vault) * 1e6 > l.booked", "l.booked > s.vault", "test_M1_roundingAndTheWithdrawBranchStayOpen"),
    ("W7 L7 SET_YIELD applies without harvesting", S, "            if (a == old) _harvest(i, l);\n            l.harvestedAt = uint40(block.timestamp);\n", "            l.harvestedAt = uint40(block.timestamp);\n",
     "test_L7_raisedRateIsNotRetroactive"),
    ("W7 L7 SET_YIELD's harvest leaves the clock (a dip at the apply keeps the old stretch for the new rate)", S,
     "            if (a == old) _harvest(i, l);\n            l.harvestedAt = uint40(block.timestamp);\n", "            if (a == old) _harvest(i, l);\n", "test_L7_rateChangeAtADipRestartsTheClock"),
    ("W7 L8 the clock moves on a read at or under booked", S, "        if (ok && v > b) {\n            l.harvestedAt = uint40(block.timestamp);",
     "        if (ok) l.harvestedAt = uint40(block.timestamp);\n        if (ok && v > b) {", "test_L8_harvestAtADipKeepsTheAllowance"),
    ("W7 info a short view answer reads as readable", S, "            ok := and(ok, gt(returndatasize(), 31))", "",
     "test_info_shortViewAnswerIsUnreadableNotARevert"),
    # Goal audit fixes (GoalEStable.t.sol): SDC-1, SEL-1, SRBG-1.
    ("GoalE SDC-1 no read of the vault after a deposit", S,
     "            if (!s.readable || (b - s.vault) * 1e6 > b || dep > s.vaultLiquid + dep / 1e6) revert Impaired();\n", "",
     "test_SDC1_firstDepositIntoVaultThatCannotPayIsRefused|test_SDC1_successorAppliedThenDepositInSameBlockIsRefused"),
    ("GoalE SDC-1 a vault releasing anything counts as releasing the deposit", S, "|| dep > s.vaultLiquid + dep / 1e6) revert Impaired();",
     "|| s.vaultLiquid == 0) revert Impaired();", "test_SDC1_vaultReleasingOneWeiTakesNoMore"),
    ("GoalE SDC-1 no read-back of what the vault was given", S, "if (!s.readable || (b - s.vault) * 1e6 > b || dep >", "if (!s.readable || dep >",
     "test_SDC1_vaultReadingUnderTheDepositIsRefused"),
    ("GoalE SDC-1 no rounding tolerance (liveness: a share rate != 1 rounds a unit)", S, "dep > s.vaultLiquid + dep / 1e6", "dep > s.vaultLiquid",
     "test_M1_roundingAndTheWithdrawBranchStayOpen|test_P1_lossyPullOnAFeeFreeLegNeverShorts|test_D1_roundingDustDoesNotHoldTheSwitch"),
    # ^ the rounding unit is pinned by these named tests (each rebalances into a vault whose share rate rounds a unit); GoalEStable's
    # setUp fails under this mutant too, so its tests (e.g. test_SEL1_quoteAsMinOutPays) report as `setUp`, never by name.
    ("GoalE SRBG-1 a new feed keeps the band open", S, "            if (feed != l.feed) (l.bandClosed, l.goodSince) = (true, 0);\n", "",
     "test_SRBG1_setBandToANewFeedClosesUntilTheNewFeedHeldTheDelay"),
    ("GoalE SRBG-1 any SET_BAND closes the band", S, "            if (feed != l.feed) (l.bandClosed", "            if (true) (l.bandClosed",
     "test_SRBG1_setBandOnTheSameFeedKeepsTheLegOpen"),
    ("G2 SM-M1 a frozen exit's pull is not re-checked", S, "            s = _snap(l);\n            if (!short && (s.idle + s.vault) * scale < l.minted) revert WouldShort();\n", "",
     "test_SMM1_frozenExitNeverOpensAShortfall_zeroFee"),
    # ---- THE STRUCTURE PASS: the vault path is stateless. The rows of the removed diagnosis (the halt on a
    # refusal and its J0 "return 0", PULL_GAS, the automatic share cut, abandonVault / recover / strandedOf, SET_YIELD emptying
    # the old vault and its dip rule, the 0-transfer probe, the views' cut-share case) are GONE with the code they mutated.
    # P1: nothing is written about a vault call that failed.
    ("S P1 a short payment from the vault is accepted", S, "        if (t.balanceOf(to) - before < amount) revert VaultStuck();\n", "",
     "test_shortPayingVault_revertsNothingRecorded|testFuzz_P1_aFailingVaultCallRevertsOrWasNeverMade"),
    ("S P1 a failed pull is caught and the exit pays the idle part", S, "        IYieldAdapter(l.adapter).withdraw(amount, to);\n        if (t.balanceOf(to) - before < amount) revert VaultStuck();",
     "        try IYieldAdapter(l.adapter).withdraw(amount, to) {} catch { return; }\n        if (t.balanceOf(to) - before < amount) revert VaultStuck();",
     "testFuzz_P1_aFailingVaultCallRevertsOrWasNeverMade|test_J0_anExitTheVaultRefusesRevertsWholeInEveryShape"),
    ("S P1 the books do not follow a pull", S, "        l.booked = uint128(b > amount ? b - amount : 0);\n", "        b;\n",
     "test_stuckVault_callsRevertNothingRecorded|testFuzz_P3_sequencesUnderAFlippingVault"),
    ("S P1 poke reports a loss from the vault's read", S, "        uint256 sure = (s.idle + l.booked) * 10 ** l.exp;", "        uint256 sure = (s.idle + s.vault) * 10 ** l.exp;",
     "test_underReportingVault_failsClosedAndComesBack|testFuzz_P1_nothingIsRecordedAboutAVaultThatDoesNotAnswer"),
    ("S P1 poke reports no own-books shortfall", S, "        if (sure < l.minted) _report(n - 1, l, l.minted - sure);\n", "        sure;\n",
     "test_deadVault_dropReportRelist|test_D1_realLossLeavesByTheDrop"),
    ("S a vault that cannot be read closes mints although idle covers the outstanding", S, "        return (s.idle + s.vault) * scale >= l.minted && (s.vault == 0 || s.vaultLiquid != 0);",
     "        return s.readable && (s.idle + s.vault) * scale >= l.minted && (s.vault == 0 || s.vaultLiquid != 0);", "test_blindVaultWithIdleCoveringStaysOpen"),
    # P2: idle-only exits never touch the vault.
    ("S P2 an exit idle covers calls the vault", S, "        if (!frozen && out > s.idle) {", "        if (!frozen && s.vaultLiquid != 0) {", "testFuzz_P2_idleExitsAlwaysLand"),
    # P3: the exiter never pays for a vault's flip; SEL-1 kept (priced before the pull).
    ("S P3 a vault reading lower after the pull is charged to the exiter", S, "                if (out - most > out / 1e6 + 2) revert WouldShort();\n", "",
     "testFuzz_flipInsideAnExitIsNeverChargedToTheExiter|testFuzz_P3_sequencesUnderAFlippingVault"),
    ("GoalE SEL-1 the exit priced again on the post-pull liquid", S, "            s = _snap(l);\n            if (out > s.idle) out = s.idle;\n",
     "            s = _snap(l);\n            out = _exitOut((s.idle + s.vaultLiquid) * scale, amountIn, target, f0, f1) / scale;\n            if (out > s.idle) out = s.idle;\n",
     "test_SEL1_quoteAsMinOutPays|test_SEL1_quoteEqRedeemSweep"),
    # SET_YIELD never calls the old vault: the switch and the drop read the module's own books only.
    ("S the switch to another adapter lands with a position booked (strands it)", S, "(a != address(0) || l.yieldBps != 0)) revert Impaired();", "(a == address(0) && l.yieldBps != 0)) revert Impaired();",
     "testFuzz_D1_theOldVaultCannotShapeTheSwitch|test_switchingVaultsNeedsNothingBooked_neverCallsTheOldOne"),
    ("S the drop lands while the share is above 0", S, "(a != address(0) || l.yieldBps != 0)) revert Impaired();", "(a != address(0))) revert Impaired();",
     "testFuzz_D1_theDropNeverCallsTheVault|test_M2_aDropMeantForTheOldVaultNeverDropsTheSuccessor"),
    ("S the drop keeps the record of the position", S, "                    l.booked = 0;\n", "", "test_deadVault_dropReportRelist|testFuzz_D1_theDropNeverCallsTheVault"),
    ("S rounding dust holds the switch", S, "if (b * 10 ** l.exp >= WAD && (a != address(0)", "if ((a != address(0)", "test_D1_roundingDustDoesNotHoldTheSwitch"),
    ("S leaving the vault leaves a gain not yet recognised behind", S, "                if (q > wd) wd = q;\n", "", "test_T13_adapterSwapBringsEverythingHome"),
    # Reentrancy: every entry point is closed to the vault mid-call.
    ("S poke open to the vault mid-call", S, "    function poke(address stable) external nonReentrant {", "    function poke(address stable) external {", "test_everyEntryPointIsClosedToTheVaultMidCall"),
    ("S harvest open to the vault mid-call", S, "    function harvest(address stable) external nonReentrant returns (uint256 recognised) {", "    function harvest(address stable) external returns (uint256 recognised) {", "test_everyEntryPointIsClosedToTheVaultMidCall"),
]

STABLE_MATCH = "{test/unit/StableModule.t.sol,test/unit/AuditD1Stable.t.sol,test/invariant/StableInvariants.t.sol,test/unit/PegHook.t.sol,test/unit/AuditW6Stable.t.sol,test/unit/AuditW6JudgeStable.t.sol,test/unit/FixReviewD2StableGas.t.sol,test/unit/StableStateless.t.sol,test/unit/FramingR1StableExit.t.sol,test/unit/AuditW7JudgeStable.t.sol,test/unit/AuditS12StableViews.t.sol,test/unit/FRStableFrozenViews.t.sol,test/unit/GoalEStable.t.sol,test/unit/Goal2FixStableFrozenExit.t.sol}"
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import mutlib  # the shared runner: a harness error is an ERROR (exit 1), never a kill; killed = a named test failed
mutlib.main("stable-module", ROWS, sys.argv[1:], mutlib.solar(STABLE_MATCH, "solar-d1sm-mut"))
