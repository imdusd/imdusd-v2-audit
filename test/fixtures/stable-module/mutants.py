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
    ("S12 views count a cut vault", S, "        if (!frozen && l.yieldBps == 0 && amountIn / scale > s.idle) s.vaultLiquid = 0;\n", "", "test_viewsMatchRedeemAfterAYieldCut"),
    ("S12 maxRedeem prices a zero exit", S, "_exitState(l, type(uint256).max); // the largest exit", "_exitState(l, 0); // the largest exit", "test_viewsMatchRedeemAfterAYieldCut"),
    ("S12 views drop the vault for a small exit", S, "if (!frozen && l.yieldBps == 0 && amountIn / scale > s.idle) s.vaultLiquid = 0;", "if (!frozen && l.yieldBps == 0) s.vaultLiquid = 0;", "test_smallExitStillQuotedAsRedeemPricesIt"),
    ("FR D1 views drop the vault under an issuer freeze", S, "if (!frozen && l.yieldBps == 0 && amountIn / scale > s.idle) s.vaultLiquid = 0;", "if (l.yieldBps == 0 && amountIn / scale > s.idle) s.vaultLiquid = 0;", "test_frozenYieldCut_viewsMatchRedeem|testFuzz_viewsMatchRedeem_frozenAndNot"),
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
    ("D4 an abandoned adapter may be listed again", S, "adapter.code.length == 0 || strandedOf[adapter] != 0 ||", "adapter.code.length == 0 ||", "test_D4_anAbandonedAdapterIsNeverListedAgain"),
    ("D5 a refusal keeps a pending REOPEN (the halt is _report's since a review before wave 7)", S, "    function _report(uint256 index, Leg storage l, uint256 amount) internal {\n        _clear(REOPEN | uint8(index));", "    function _report(uint256 index, Leg storage l, uint256 amount) internal {", "test_D5_aVaultRefusalDropsAPendingReopen"),
    # "W maxMint counts the held imdUSD the loss takes": maxMint left the module (wave-7 panel-2 size); its formula lives in
    # test/utils/StableKit.sol StableViews.maxMint, which testFuzz_W_maxMintNeverOverstates still checks against real mints.
    ("C1 applyPending inside a module call", S, "        if (_entered()) revert ReentrancyGuardReentrantCall();\n", "", "test_applyPendingRefusedInsideAModuleCall"),
    ("abandonVault keeps the pending SET_YIELD", S,
     "        _clear(SET_YIELD | uint8(index));\n        address a = l.adapter;\n        if (a == address(0) || a != adapter) return;",
     "        address a = l.adapter;\n        if (a == address(0) || a != adapter) return;", "test_abandonDropsThePendingSetYield"),
    ("abandonVault does not record the stranded adapter (recover refuses)", S, "strandedOf[a] = index + 1;", "", "test_blindVault_abandonRecoverReopen"),
    ("abandonVault does not report the shortfall it opens", S,
     "_report(index, l, backed < l.minted ? l.minted - backed : 0);", "backed;", "test_stuckVault_firstRefusalHaltsThenAbandon"),
    # Wave-6 swarm audit, panel 2 judge findings.
    ("J0 a refusal met by an oversized exit reverts (undoing the halt)", S, "        if (amountIn > maxIn) {\n            if (refused) return 0;", "        if (amountIn > maxIn) {", "test_J0_aRefusalMetByAnExitHaltsTheLegForGood|test_J0_maxRedeemExitMakesTheHaltStick"),
    ("J0 a refusal met by a slipped exit reverts", S, "        if (out == 0 || out < minOut) {\n            if (refused) return 0;", "        if (out == 0 || out < minOut) {", "test_J0_slippedExitAfterARefusalKeepsTheHalt"),
    ("J1 rebalance deposits into a short or halted leg", S, "            if (l.halted || !_sound(l, s, scale) || (l.booked - s.vault) * 1e6 > l.booked) revert Impaired();\n", "", "test_J1_rebalanceNeverFeedsAVaultThatReadsShort|test_J1_rebalanceNeverFeedsTheVaultOfAHaltedLeg|test_J1_closedLegNeverFeedsASoundVault"),
    # ^ since SDC-1 (goal audit E) the post-deposit read also refuses a short vault and the halted leg's short vault, so of the
    # three J1 tests only the closed (halted) leg over a SOUND vault still needs this pre-check: it is the binding kill here.
    ("J1 rebalance deposits into a halted leg", S, "            if (l.halted || !_sound(l, s, scale) ||", "            if (!_sound(l, s, scale) ||", "test_J1_rebalanceNeverFeedsTheVaultOfAHaltedLeg|test_J1_closedLegNeverFeedsASoundVault"),
    ("J2 poke's restore ignores the cap", S, "            if (own > c - m) own = c - m;\n", "", "test_J2_pokeRestoreNeverLiftsMintedOverTheCap|test_J2_pokeRestoreStopsAtTheCapRoom"),
    ("J3 the harvest clock moves before the read", S, "        (bool ok, uint256 v) = _view(l.adapter, IYieldAdapter.assets.selector);\n        if (ok && v > b) {\n            l.harvestedAt = uint40(block.timestamp);", "        l.harvestedAt = uint40(block.timestamp);\n        (bool ok, uint256 v) = _view(l.adapter, IYieldAdapter.assets.selector);\n        if (ok && v > b) {", "test_J3_shortGasHarvestNeverResetsTheClock"),
    ("J4 SET_YIELD runs the old vault unlocked", S, "                    _nonReentrantBefore();\n                    if (all != 0) IYieldAdapter(old).withdraw(all, address(this));\n                    _nonReentrantAfter();", "                    if (all != 0) IYieldAdapter(old).withdraw(all, address(this));", "test_J4_noReentryWhileSetYieldEmptiesTheOldVault"),
    ("J5 a relisting starts open", S, "        if (legIndex[c.stable] != 0) l.halted = true;\n", "", "test_J5_relistedStableWaitsForTheRowToBeWhole"),
    ("J6 a replaced index stays governable", S, " || legIndex[legs[i].stable] != i + 1) revert UnknownKind();", ") revert UnknownKind();", "test_J6_aReplacedIndexIsNotGovernable|test_J6_deadIndexCannotListTheLiveAdapter"),
    ("J7 the vault view gets all the gas", S, "ok := staticcall(VIEW_GAS, a, 0, 4, 0, 0x20)", "ok := staticcall(gas(), a, 0, 4, 0, 0x20)", "test_J7_aGasBurningViewDoesNotPriceExitsOutOfABlock"),
    # A review before wave 7 (FixReviewD2StableGas.t.sol): a failed pull halts the leg only when the call carried PULL_GAS.
    ("D2 no gas floor on a failed pull (before the fix)", S, "            if (g < PULL_GAS) revert PullGas();\n", "", "test_D2_noGasLimitFakesARefusal|test_D2_rebalanceCannotBeStarvedIntoAHalt"),
    ("D2 floor too low (1M)", S, "uint256 internal constant PULL_GAS = 5_250_000;", "uint256 internal constant PULL_GAS = 1_000_000;", "test_D2_noGasLimitFakesARefusal|testFuzz_D2_honestHeavyVaultNeverHalts"),
    ("D2 floor so high a real refusal never halts", S, "uint256 internal constant PULL_GAS = 5_250_000;", "uint256 internal constant PULL_GAS = 50_000_000;", "test_D2_realRefusalStillHalts"),
    ("D2 close no longer drops a pending REOPEN (halt dedupe)", S, "        _report(index, _leg(index), 0); // the halt alone (a pending REOPEN dies with it)", "        _leg(index).halted = true;", "test_P12_instantActsStickAgainstAStrangersApply"),
    # A review before wave 7: the constructor case that ran only without dynamic test linking (PegHook.t.sol).
    ("FR2 PegHook built at an address without its hook bits", "src/peg/PegHook.sol", "        if (uint160(address(this)) & Hooks.ALL_HOOK_MASK != FLAGS) revert HookAddressMismatch();\n", "", "test_constructorNeedsItsAddresses"),
    ("J8 a zero round ends the history", S, "            if (at == 0) break;", "            if (a == 0) break;", "test_J8_aZeroRoundInsideTheDelayHoldsMinting"),
    # A review before wave 7, D1 (FramingR1StableExit.t.sol): SET_YIELD's apply never takes a read under booked.
    ("W7 D1 SET_YIELD's apply takes the old vault's read as it comes", S, "                    if (all < l.booked) revert Impaired();\n", "",
     "test_D1_setYieldAtADipIsRefused|testFuzz_D1_oldVaultReadAtApply"),
    # Wave-7 swarm audit, panel 2 judge findings (AuditW7JudgeStable.t.sol).
    # RETIRED (a review of the goal-audit fixes), EQUIVALENT BY REDUNDANCY, not rows: "W7 M1 rebalance deposits
    # into a vault reading under booked" (drop `|| (l.booked - s.vault) * 1e6 > l.booked` from the pre-check) and "W7 M1 rebalance
    # deposits into a vault releasing nothing" (`!_sound(..)` -> `!healthy`). SDC-1's read AFTER the deposit refuses the same
    # vaults (booked then includes the old booking, so a short read fails `(b - s.vault) * 1e6 > b`; a vault releasing nothing
    # fails `dep > s.vaultLiquid + dep / 1e6`), and both M1 tests still pass with either pre-check removed. The property is now
    # pinned by the SDC-1 rows "no read-back of what the vault was given" and "a vault releasing anything counts as releasing
    # the deposit" below. The pre-check stays in the source (cheaper refusal, no transfer out first).
    ("W7 M1 no rounding tolerance (liveness)", S, "(l.booked - s.vault) * 1e6 > l.booked", "l.booked > s.vault", "test_M1_roundingAndTheWithdrawBranchStayOpen"),
    ("W7 M2 abandonVault drops whatever is listed", S, "if (a == address(0) || a != adapter) return;", "if (a == address(0)) return;",
     "test_M2_abandonVaultMeantForTheOldVaultNeverDropsTheSuccessor"),
    ("W7 L3 an issuer pause is written as a refusal", S, "            t.safeTransfer(address(this), 0);\n", "",
     "test_L3_issuerPauseIsNotWrittenAsAVaultRefusal|test_L3_issuerPauseViaRebalanceIsNotWritten"),
    ("W7 L5 PULL_GAS measured one level above the vault", S, "uint256 internal constant PULL_GAS = 5_250_000;", "uint256 internal constant PULL_GAS = 5_000_000;",
     "test_L5_noGasLimitStarvesAWithdrawUnderTheListingRule|test_L5_persistedCounterexample"),
    ("W7 L6 a refusal leaves the vault's share", S, "            l.yieldBps = 0;\n", "", "test_L6_refusedExitCannotBeRepeatedAgainstAShortPayingVault"),
    ("W7 L6 exits pull from a vault with share 0", S, "bool pulled = l.yieldBps != 0 && _pull(", "bool pulled = _pull(",
     "test_L6_refusedExitCannotBeRepeatedAgainstAShortPayingVault"),
    ("W7 L7 SET_YIELD applies without harvesting", S, "            _harvest(i, l);\n            l.harvestedAt = uint40(block.timestamp);\n", "",
     "test_L7_raisedRateIsNotRetroactive"),
    ("W7 L7 SET_YIELD's harvest leaves the clock (a dip at the apply keeps the old stretch for the new rate)", S,
     "            _harvest(i, l);\n            l.harvestedAt = uint40(block.timestamp);\n", "            _harvest(i, l);\n", "test_L7_rateChangeAtADipRestartsTheClock"),
    ("W7 L8 the clock moves on a read at or under booked", S, "        if (ok && v > b) {\n            l.harvestedAt = uint40(block.timestamp);",
     "        if (ok) l.harvestedAt = uint40(block.timestamp);\n        if (ok && v > b) {", "test_L8_harvestAtADipKeepsTheAllowance"),
    ("W7 info a short view answer reads as readable", S, "            ok := and(ok, gt(returndatasize(), 31))", "",
     "test_info_shortViewAnswerIsUnreadableNotARevert"),
    ("FR3 the automatic cut keeps a pending SET_YIELD", S, "            _clear(SET_YIELD | uint8(i));\n            emit YieldSet", "            emit YieldSet",
     "test_FR_L6_pendingSetYieldRestoresTheCutShare|testFuzz_FR_L6_noPendingChangeRestoresTheCut"),
    ("FR3 the automatic cut is not announced", S, "            emit YieldSet(i, l.adapter, 0, l.idleBps, l.idleFloor, l.maxYieldBps);\n", "",
     "test_FR_L6_automaticCutEmitsYieldSet"),
    # Goal audit fixes (GoalEStable.t.sol): SDC-1, SEL-1, SRBG-1.
    ("GoalE SDC-1 no read of the vault after a deposit", S,
     "            if (!s.readable || (b - s.vault) * 1e6 > b || dep > s.vaultLiquid + dep / 1e6) revert Impaired();\n", "",
     "test_SDC1_firstDepositIntoVaultThatCannotPayIsRefused|test_SDC1_successorAppliedThenDepositInSameBlockIsRefused"),
    ("GoalE SDC-1 a vault releasing anything counts as releasing the deposit", S, "|| dep > s.vaultLiquid + dep / 1e6) revert Impaired();",
     "|| s.vaultLiquid == 0) revert Impaired();", "test_SDC1_vaultReleasingOneWeiTakesNoMore"),
    ("GoalE SDC-1 no read-back of what the vault was given", S, "if (!s.readable || (b - s.vault) * 1e6 > b || dep >", "if (!s.readable || dep >",
     "test_SDC1_vaultReadingUnderTheDepositIsRefused"),
    ("GoalE SDC-1 no rounding tolerance (liveness: a share rate != 1 rounds a unit)", S, "dep > s.vaultLiquid + dep / 1e6", "dep > s.vaultLiquid",
     "test_M1_roundingAndTheWithdrawBranchStayOpen|test_P1_lossyPullOnAFeeFreeLegNeverShorts|test_D1_roundingGapIsCuredByDust"),
    # ^ the rounding unit is pinned by these named tests (each rebalances into a vault whose share rate rounds a unit); GoalEStable's
    # setUp fails under this mutant too, so its tests (e.g. test_SEL1_quoteAsMinOutPays) report as `setUp`, never by name.
    ("GoalE SEL-1 the exit priced on the post-pull liquid", S,
     "                if (!pulled) (liquidWad, refused) = (s.idle * scale, true);\n            }\n        }\n",
     "                if (!pulled) (s.vaultLiquid, refused) = (0, true);\n            }\n        }\n        liquidWad = ((frozen ? 0 : s.idle) + s.vaultLiquid) * scale;\n",
     "test_SEL1_quoteAsMinOutPays|test_SEL1_quoteEqRedeemSweep"),
    ("GoalE SRBG-1 a new feed keeps the band open", S, "            if (feed != l.feed) (l.bandClosed, l.goodSince) = (true, 0);\n", "",
     "test_SRBG1_setBandToANewFeedClosesUntilTheNewFeedHeldTheDelay"),
    ("GoalE SRBG-1 any SET_BAND closes the band", S, "            if (feed != l.feed) (l.bandClosed", "            if (true) (l.bandClosed",
     "test_SRBG1_setBandOnTheSameFeedKeepsTheLegOpen"),
    ("G2 SM-M1 a frozen exit's pull is not re-checked", S, "            s = _snap(l);\n            if (!short && (s.idle + s.vault) * scale < l.minted) revert WouldShort();\n", "",
     "test_SMM1_frozenExitNeverOpensAShortfall_zeroFee"),
]

STABLE_MATCH = "{test/unit/StableModule.t.sol,test/unit/AuditD1Stable.t.sol,test/invariant/StableInvariants.t.sol,test/unit/PegHook.t.sol,test/unit/AuditW6Stable.t.sol,test/unit/AuditW6JudgeStable.t.sol,test/unit/FixReviewD2StableGas.t.sol,test/unit/FramingR1StableExit.t.sol,test/unit/AuditW7JudgeStable.t.sol,test/unit/AuditS12StableViews.t.sol,test/unit/FRStableFrozenViews.t.sol,test/unit/GoalEStable.t.sol,test/unit/Goal2FixStableFrozenExit.t.sol}"
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import mutlib  # the shared runner: a harness error is an ERROR (exit 1), never a kill; killed = a named test failed
mutlib.main("stable-module", ROWS, sys.argv[1:], mutlib.solar(STABLE_MATCH, "solar-d1sm-mut"))
