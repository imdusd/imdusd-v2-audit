"""Mutation check for the HOUSE Ledger / Liquidator / Parameters money paths. An internal review:
re-anchored (the brake became `if (bad != 0) revert Braked(bad, 0)`, the cover's cap moved into `collectable()`, reportLoss
wraps the Treasury's cover in the transient reporting flag), every row now names the test that must fail, and the run exits 1
unless every row is killed by a named test (the shared runner test/fixtures/mutlib.py: a harness error, a compile error or a
baseline that is not green is an ERROR). The house Backstop has its own list: test/fixtures/house-backstop/mutants.py.
Restores the file after each row (git checkout), so run it only on COMMITTED source, in a worktree no other build is using:
    python3 -I script/house/mutate-house.py [label filter]"""
import os, sys

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
os.chdir(ROOT)  # the rows' paths and git checkout are relative to the repo root
L, LB, LS, Q, P = "src/house/Ledger.sol", "src/house/LedgerBase.sol", "src/house/LedgerSettlement.sol", "src/house/Liquidator.sol", "src/house/ParametersBase.sol"
ROWS = [
    ("B1/B2 interest minted through the hub", LB, "        bookedTreasury += amount - toEdge;\n    }", "        bookedTreasury += amount - toEdge;\n        _hub().mint(treasury, amount - toEdge);\n    }", 'invariant_B2_onlyABorrowMints|test_B2_onlyABorrowMints'),
    ("B2 the upfront fee minted with the borrow", L, "_hub().mint(to, amount); //", "_hub().mint(to, amount + 1); //", 'invariant_B2_onlyABorrowMints|test_B2_onlyABorrowMints'),
    ("B3 an exit path calls hub.mint(..., 0)", LB, "        if (amount == 0) return;\n        IERC20(address(token)).safeTransferFrom(from, address(this), amount);", "        if (amount == 0) return;\n        _hub().mint(address(this), 0);\n        IERC20(address(token)).safeTransferFrom(from, address(this), amount);", 'invariant_B3_exitsNeverWaitForAMint|testFuzz_B3_exitsNeverNeedAHubMint'),
    ("B3/B6 repay burns in full (no interest first)", LB, "        uint256 e = Math.min(amount, bookedEdge);\n        uint256 t = Math.min(amount - e, bookedTreasury);", "        uint256 e = 0;\n        uint256 t = 0;", 'test_B6_identityAfterEveryPath|testFuzz_B3_exitsNeverNeedAHubMint'),
    ("B3/B7 cover burns past the hub's outstanding", L, "        uint256 b = Math.min(amount, collectable());", "        uint256 b = amount;", 'testFuzz_B7_reportLossWaterfall|test_D1_theReviewersCase'),
    ("B6/L5 collectable ignores the reported loss", L, "IHubRows(address(hub)).indexOf(address(this)) - 1) - bad;", "IHubRows(address(hub)).indexOf(address(this)) - 1); bad;", 'test_coverCollectsOnlyTheOutstandingAfterAReportedLoss'),
    ("B6 a report cancels nothing above outstanding", L, "        _cancel(gone);\n        emit LossReported", "        emit LossReported", 'testFuzz_B7_reportLossWaterfall|testFuzz_B1_lossBoundedByUsedAndPrincipal'),
    ("B7 report skips the sleeve and the Treasury", L, "        IHouseTreasury(treasury).coverBadDebt(ilk);\n", "", 'testFuzz_B7_reportLossWaterfall|test_B7_liquidationReportsInItsOwnTransaction'),
    ("B7 the in-kind leg never opens (reporting flag unset)", L, "            tstore(T_REPORTING, 1)", "            tstore(T_REPORTING, 0)", 'test_edgePaysFirstLossInFull|testFuzz_B7_reportLossWaterfall'),
    ("C-r4 a nested report clears the outer flag", L, "            tstore(T_REPORTING, was)", "            tstore(T_REPORTING, 0)", 'test_nestedReportKeepsTheOuterFlag'),
    ("B7 the Liquidator does not report", Q, "        try ledger.reportLoss(ilk) {} catch {}", "        ilk;", 'test_B7_liquidationReportsInItsOwnTransaction|test_M4_badDebtCoveredInTheLiquidation'),
    ("B7 a starved report (CoverGasShort)", Q, "        if (gasleft() < COVER_MIN_GAS) revert CoverGasShort();\n", "", 'test_starvedCoverCannotLeaveTheLossUncovered'),
    ("B7 the edge type bids from the blue sleeve", Q, "params.edgeIlk(ilk) ? params.edgeBackstop() : params.blueBackstop();", "params.blueBackstop();", 'test_D1_theReviewersCase|testFuzz_D1_inKindOnlyForBadDebtLeftAfterTheCover'),
    ("B7 standing bid while the legs disagree (M1)", Q, "if (sleeve != address(0) && q.agree) {", "if (sleeve != address(0)) {", 'test_M1_noStandingBidWhileLegsDisagree'),
    ("B7 standing bid past the sleeve's room", Q, "if (IBackstop(sleeve).bidRoom(ilk) >= need) {", "if (true) {", 'test_cashFirst'),
    ("B7 standingBid callable by anyone", Q, "        if (msg.sender != address(this)) revert NotSelf();\n", "", 'test_standingBidIsTheLiquidatorsOwnCallOnly'),
    ("B8 no house brake", LB, "if (bad != 0) revert Braked(bad, 0);", "if (false) revert Braked(bad, 0);", 'test_B8_noNewDebtWhileTheHubHoldsAHouseLoss|test_unreportedBookedLossBrakes'),
    ("B8 the brake ignores the Safe's mark", LB, "        if (mark > bad) bad = mark;\n", "", 'test_B8_noNewDebtWhileTheHubHoldsAHouseLoss'),
    ("B8 the brake ignores booked, unreported bad debt", LB, "        if (totalBadDebt > bad) bad = totalBadDebt;\n", "", 'test_unreportedBookedLossBrakes'),
    ("B10 lift lowers a rate above the floor", LS, "        if (oldRate >= floor || p.debt == 0) return;", "        if (p.debt == 0) return;", 'testFuzz_B10_liftToTheFloor'),
    ("B10 lift drops the accrued interest", LS, "        _record(s, p, p.debt, oldRate, _debtOf(p), floor);", "        _record(s, p, p.debt, oldRate, p.debt, floor);", 'testFuzz_B10_liftToTheFloor'),
    ("wire: the flag that never sets", L, "        if (liquidator != address(0) || liquidator_ == address(0)) revert AlreadyWired();", "        if (liquidator_ == address(0)) revert AlreadyWired();", 'test_wireOnceGuardedOnTheLiquidator'),
    ("B4 a redeemable type is listed", P, "        if (c.redeemable) revert BadConfig(); // HOUSE (B4): never a redeemable type\n", "", 'test_B4_noRedeemPathAndNoRedeemableType'),
    ("B4 addFor moves collateral out", L, "        a.dCollateral = amount.toInt256();\n        a.viaAsset = viaAsset;", "        a.dCollateral = -amount.toInt256();\n        a.viaAsset = viaAsset;", 'testFuzz_B4_noEntryPointMovesHealthyCollateral|test_anyoneMayAddAndRepay'),
]

HOUSE_MATCH = "{test/house/unit/*,test/house/invariant/*,test/house/unit/panel/*}"
sys.path.insert(0, os.path.join(ROOT, "test", "fixtures"))
import mutlib  # the shared runner: a harness error is an ERROR (exit 1), never a kill; killed = a named test failed
mutlib.main("house", ROWS, sys.argv[1:], mutlib.solar(HOUSE_MATCH, "solar-d1house-mut"))
