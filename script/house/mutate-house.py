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
PR, PC = "src/house/ParametersRules.sol", "src/house/Pricer.sol"
# shared with the core (the structure pass: one Ledger)
LA = "src/common/LedgerActions.sol"
LC = "src/common/LedgerCommon.sol"
PAC = "src/common/ParametersActions.sol"
PCC = "src/common/ParametersCommon.sol"
PRC = "src/common/ParametersRulesCommon.sol"
QC = "src/common/LiquidatorCommon.sol"
SC = "src/common/SettlementCommon.sol"
TC = "src/common/TreasuryCommon.sol"
ROWS = [
    # ---- ONE LEDGER (the structure pass): the house half of the sibling-route suite (test/unit/OneLedger.t.sol) is run by the core list
    ("B1/B2 interest minted through the hub", LB, "        bookedTreasury += amount - toEdge;\n    }", "        bookedTreasury += amount - toEdge;\n        _hub().mint(treasury, amount - toEdge);\n    }", 'invariant_B2_onlyABorrowMints|test_B2_onlyABorrowMints'),
    ("B2 the upfront fee minted with the borrow", L, '        _hub().mint(to, amount);', '        _hub().mint(to, amount + 1);', 'invariant_B2_onlyABorrowMints|test_B2_onlyABorrowMints'),
    ("B3 an exit path calls hub.mint(..., 0)", LB, "        if (amount == 0) return;\n        IERC20(address(token)).safeTransferFrom(from, address(this), amount);", "        if (amount == 0) return;\n        _hub().mint(address(this), 0);\n        IERC20(address(token)).safeTransferFrom(from, address(this), amount);", 'invariant_B3_exitsNeverWaitForAMint|testFuzz_B3_exitsNeverNeedAHubMint'),
    ("B3/B6 repay burns in full (no interest first)", LB, "        uint256 e = Math.min(amount, bookedEdge);\n        uint256 t = Math.min(amount - e, bookedTreasury);", "        uint256 e = 0;\n        uint256 t = 0;", 'test_B6_identityAfterEveryPath|testFuzz_B3_exitsNeverNeedAHubMint'),
    ("B3/B7 cover burns past the hub's outstanding", L, "        uint256 b = Math.min(amount, collectable());", "        uint256 b = amount;", 'testFuzz_B7_reportLossWaterfall|test_D1_theReviewersCase'),
    ("B6/L5 collectable ignores the reported loss", L, "IHubRows(address(hub)).indexOf(address(this)) - 1) - bad;", "IHubRows(address(hub)).indexOf(address(this)) - 1); bad;", 'test_coverCollectsOnlyTheOutstandingAfterAReportedLoss'),
    ("B6 a report cancels nothing above outstanding", LS, '        _cancel(gone);\n', '', 'testFuzz_B7_reportLossWaterfall|testFuzz_B1_lossBoundedByUsedAndPrincipal'),
    ("B7 report skips the sleeve and the Treasury", LS, '        IHouseTreasury(treasury).coverBadDebt(ilk);\n', '', 'testFuzz_B7_reportLossWaterfall|test_B7_liquidationReportsInItsOwnTransaction'),
    ("B7 the in-kind leg never opens (reporting flag unset)", LS, '            tstore(T_REPORTING, 1)', '            tstore(T_REPORTING, 0)', 'test_edgePaysFirstLossInFull|testFuzz_B7_reportLossWaterfall'),
    ("C-r4 a nested report clears the outer flag", LS, '            tstore(T_REPORTING, was)', '            tstore(T_REPORTING, 0)', 'test_nestedReportKeepsTheOuterFlag'),
    ("B7 the Liquidator does not report", Q, "        try ledger.reportLoss(ilk) {} catch {}", "        ilk;", 'test_B7_liquidationReportsInItsOwnTransaction|test_M4_badDebtCoveredInTheLiquidation'),
    ("B7 a starved report (CoverGasShort)", QC, "        if (gasleft() < COVER_MIN_GAS) revert CoverGasShort();\n", "", 'test_starvedCoverCannotLeaveTheLossUncovered'),
    ("B7 the edge type bids from the blue sleeve", Q, "params.edgeIlk(ilk) ? params.edgeBackstop() : params.blueBackstop();", "params.blueBackstop();", 'test_D1_theReviewersCase|testFuzz_D1_inKindOnlyForBadDebtLeftAfterTheCover'),
    ("B7 standing bid while the legs disagree (M1)", QC, "if (sleeve != address(0) && q.agree) {", "if (sleeve != address(0)) {", 'test_M1_noStandingBidWhileLegsDisagree'),
    ("B7 standing bid past the sleeve's room", QC, "if (IBackstop(sleeve).bidRoom(ilk) >= need) {", "if (true) {", 'test_cashFirst'),
    ("B7 standingBid callable by anyone", QC, "        if (msg.sender != address(this)) revert NotSelf();\n", "", 'test_standingBidIsTheLiquidatorsOwnCallOnly'),
    ("B8 no house brake", LB, "if (bad != 0) revert Braked(bad, 0);", "if (false) revert Braked(bad, 0);", 'test_B8_noNewDebtWhileTheHubHoldsAHouseLoss|test_unreportedBookedLossBrakes'),
    ("B8 the brake ignores the Safe's mark", LB, "        if (mark > bad) bad = mark;\n", "", 'test_B8_noNewDebtWhileTheHubHoldsAHouseLoss'),
    ("B8 the brake ignores booked, unreported bad debt", LB, "        if (totalBadDebt > bad) bad = totalBadDebt;\n", "", 'test_unreportedBookedLossBrakes'),
    ("B10 lift lowers a rate above the floor", LS, "        if (oldRate >= floor || p.debt == 0) return;", "        if (p.debt == 0) return;", 'testFuzz_B10_liftToTheFloor'),
    ("B10 lift drops the accrued interest", LS, "        _record(s, p, p.debt, oldRate, _debtOf(p), floor);", "        _record(s, p, p.debt, oldRate, p.debt, floor);", 'testFuzz_B10_liftToTheFloor'),
    ("wire: the flag that never sets", L, "        if (liquidator != address(0) || liquidator_ == address(0)) revert AlreadyWired();", "        if (liquidator_ == address(0)) revert AlreadyWired();", 'test_wireOnceGuardedOnTheLiquidator'),
    ("B4 a redeemable type is listed", P, "        if (c.redeemable) revert BadConfig(); // HOUSE (B4): never a redeemable type\n", "", 'test_B4_noRedeemPathAndNoRedeemableType'),
    # ---- Goal audit fixes (the grace rule): governed changes reaching live positions
    ("A-skew raise not harsher (GLP-1h)", PRC, "|| n.chop > v.chop || n.skew > v.skew || n.yieldFee", "|| n.chop > v.chop || n.yieldFee", 'testFuzz_GLP1h_skewRaiseIsGracedSevenDays|invariant_I1_noGracedLiquidation|invariant_I2_applyNeverFlipsHealth'),
    ("A-liquidation health at the stored skew (GLP-1h)", LC, '        q = _quoteAt(ilk, lr.skew);', '        q = _tryQuote(ilk);', 'testFuzz_GLP1h_skewRaiseIsGracedSevenDays|invariant_I1_noGracedLiquidation|invariant_I2_applyNeverFlipsHealth'),
    ("A-harvest at the stored fee (GLP-2h)", LC, 'rateNow, b.low, lr.yieldFee, debt);', 'rateNow, b.low, _risks.storedRisk(ilk).yieldFee, debt);', 'testFuzz_GLP2h_yieldFeeRaiseIsGraced'),
    ("A-harvest at the stored skew (D1h)", LC, 'rateNow, b.low, lr.yieldFee, debt);', 'rateNow, q.low, lr.yieldFee, debt);', 'test_D1h_strangerHarvestAfterSkewRaise_keepsHealthInsideGrace|test_D1h_strangerRepayForAfterSkewRaise_keepsHealth|test_D1h_strangerAddForAfterSkewRaise_keepsHealth|invariant_I4_strangerHarvestLandsOnTheBoundView'),
    # D2 (a fact-check of goal audit 2's framing): the bound quote read directly (no try): a skew-gated feed/trait read that reverts at the bound skew
    # blocks a repay, a deposit, a repayFor/addFor and a harvest that never need a price
    ("A-harvest bound quote read without a try (D2h)", LC, 'Px memory b = _tryQuoteAt(ilk, lr.skew);', 'Px memory b = _quoteAt(ilk, lr.skew);', 'test_D2h_boundSkewAboveStored_repayLands|test_D2h_boundSkewAboveStored_repayForLands|test_D2h_boundSkewAboveStored_addForLands|test_D2h_boundSkewAboveStored_strangerHarvestKeepsMark'),
    ("A-SET_TARGET not versioned (GLP-3h)", PRC, '            _version(ilk, _liqOf(ilk, _stored(ilk), 0)); // GLP-3', '            // GLP-3', 'test_GLP3h_targetDropInFrontKeepsTheQuotedSize|test_partialLiquidationRestoresTheTarget'),
    ("A-minPaid ignored (GLP-3h)", QC, "        if (paid < minPaid) revert PaidTooLow(paid, minPaid);\n", "", 'test_cutRaiseInFrontRevertsOnMinPaid|test_guardRefusesAPriceMovedAhead'),
    ("A-a lowered maxLull cuts a running grace (GLP-6)", Q, '        uint256 until = Math.min(graces[id].end, markedAt + pricer.nhiLull(ilk));', '        uint256 until = Math.min(graces[id].end, markedAt + pricer.quote(ilk).lull);', 'test_GLP6_maxLullLowerKeepsTheRunningGrace'),
    ("A-an NHI fall no longer shortens a grace (GLP-6)", Q, '        uint256 until = Math.min(graces[id].end, markedAt + pricer.nhiLull(ilk));', '        uint256 until = graces[id].end; ilk; markedAt;', 'test_GLP6_nhiFallStillShortensTheGrace'),
    ("A-edge premium applied without accruing first", PR, "            _accrueAll();\n            edgePremium = premium;", "            edgePremium = premium;", 'test_edgePremiumApplySettlesInterestAtTheOldPremium'),
    ("D-core composite answers no trait (proven-pool F3)", "src/feeds/ProductFeed.sol", '    function converged() external view returns (bool) {\n        return FeedTraits.converged(a) && FeedTraits.converged(b);\n    }', '', 'test_P1_coreCompositeHidesAttester'),
    # ---- Goal audit fixes: house money guards and the edge first loss
    ("D-house same-rate setRate restarts the cooldown (CLP-1)", SC, "        } else if (!inCooldown) {\n            p.premiumRate = 0;\n        }", "        } else {\n            if (!inCooldown) p.premiumRate = 0;\n            p.lastRateChange = uint40(block.timestamp);\n        }", 'test_CLP1_houseOperatorSameRateKeepsNoPremium'),
    ("D-house Treasury payout spends the cover (CBS-1)", TC, '        if (ledger.totalBadDebt() != 0) revert BadDebtOutstanding();\n        uint256 keep = notes == address(0) ? 0 : INoteBook(notes).outstanding();\n        if (token', '        uint256 keep = notes == address(0) ? 0 : INoteBook(notes).outstanding();\n        if (token', 'testFuzz_CBS1_housePayoutRefusedWhileBadDebtBooked'),
    ("D-house SET_DEPTH unbounded (GPA-1)", PR, "            if (depth > type(uint128).max) revert OutOfBounds();\n", "", 'test_GPA1_setDepthPastUint128RefusedAtPropose|test_GPA1_depthK0ThenHugeDepthRefused'),
    ("D-house genesis depth unbounded (GPA-1 / HPL-F2)", "src/house/Parameters.sol", " || depth > type(uint128).max) {", ") {", 'test_GPA1_genesisDepthBounded'),
    ("D-house lowerCap guard reads the live price (GIA-1)", PAC, "        if (cap_ == 0 || cap_ < cur / 100) revert OutOfBounds();", "        if (cap_ == 0 || cap_ < _liveLow(ilk) / 100) revert OutOfBounds();", 'testFuzz_P1_houseLowerCapLandsInAnyState'),
    # (D-house badSince row retired: goal-2 M05 replaced Ledger.badSince by the edge sleeve's own wait record, Backstop.noteOwed)
    ("D-remote leaf orders windows by the raw toBlock (proven-pool F1)", "src/house/feeds/SwarmFeed.sol", "            if (a.toBlock > clockBlock) order = clockBlock;\n", "", 'testFuzz_P3_remoteFutureWindowLocksOut|test_P3_age365'),
    # ---- Goal audit 2 fixes: the edge wait hooks, XRR-1, LRH-1, LRC-1, M1, LRH-3, TGE-1
    ("G2 M05 a liquidation's bad debt opens no wait", SC, '        if (bad != 0) _badDebtMoved();', '        if (false) _badDebtMoved();', 'test_M05_1_FA1_secondWaitKeepsTheExtendedWindow|test_M05_3_FB_waitEndedBySleeveCover|test_M05_3_FB2_waitEndedByAnyonesCover'),
    ("G2 M05 a write-off opens no wait", LS, '        totalBadDebt += debt;\n        _badDebtMoved(); // goal-2 M05\n', '        totalBadDebt += debt;\n', 'test_waitOpenedByAWriteOff'),
    ("G2 M05-3 a cover ends no wait", LA, '        _burnAgainst(msg.sender, amount);\n        _badDebtMoved();', '        _burnAgainst(msg.sender, amount);\n        if (false) _badDebtMoved();', 'test_M05_3_FB_waitEndedBySleeveCover|test_M05_3_FB2_waitEndedByAnyonesCover'),
    ("G2 M05 a report ends no wait", LS, '        _cancel(gone);\n        _badDebtMoved(); // goal-2 M05', '        _cancel(gone);', 'test_M05_1_FA1_secondWaitKeepsTheExtendedWindow|testFuzz_C5_liquidationSettles_reportLandsLater'),
    ("G2 M05 the Ledger never tells the sleeve", LB, "        if (edge != address(0)) IEdgeSleeve(edge).noteOwed();", "        edge;", 'test_M05_1_FA1_secondWaitKeepsTheExtendedWindow|test_waitOpenedByAWriteOff'),
    ("G2 XRR-1 a house borrow keeps a sub-floor rate", LA, "                if (p.rate < r.rateFloor) {\n                    p.rate = r.rateFloor;", "                if (false) {\n                    p.rate = r.rateFloor;", 'test_XRR1_houseBorrowUnderARaisedFloorMovesToIt|testFuzz_XRR1_noDebtIssuedBelowTheFloor'),
    ("G2 XRR-1 a house borrow moves above the floor", LA, "                if (p.rate < r.rateFloor) {\n                    p.rate = r.rateFloor;", "                if (p.rate <= r.rateFloor) {\n                    p.rate = r.rateFloor + 1;", 'testFuzz_XRR1_noDebtIssuedBelowTheFloor'),
    ("G2 LRH-1 ADD_SLEEVE_ILK flips the split unaccrued", PR, "                ILedgerAccrue(ledger).accrue(ilk);\n                edgeIlk[ilk] = true;", "                edgeIlk[ilk] = true;", 'testFuzz_LRH1_splitIsOrderIndependent'),
    ("G2 LRH-1 setGenesisEdgeIlk flips the split unaccrued", "src/house/Parameters.sol", "        if (ledger != address(0)) ILedgerAccrue(ledger).accrue(ilk); // goal-2 LRH-1", "        // goal-2 LRH-1", 'test_LRH1_genesisEdgeIlkSettlesFirst'),
    ("G2 LRH-1 lowerEdgePremium moves the split back", "src/house/Parameters.sol", "        for (uint256 i; i < edgeIlks.length; ++i) ILedgerAccrue(ledger).accrue(edgeIlks[i]);\n", "", 'testFuzz_LRH1_splitIsOrderIndependent'),
    ("G2 LRC-1 house genesis target rewritten with debt", PAC, "        _noDebt(ilk);\n        targetBuffer[ilk] = buffer;", "        targetBuffer[ilk] = buffer;", 'testFuzz_LRC1_house_genesisTargetOnlyWithNoDebt'),
    ("D2 house a yield source without highRate() listed", PCC, "            if (!ok || ret.length < 32) revert BadConfig();", "            ok; ret;", 'test_D2_house_addIlkRefusesAYieldSourceWithoutHighRate'),
    ("G2 LRH-3 postLowerDepth unbounded", "src/house/Parameters.sol", " || depth == 0 || depth > type(uint128).max) revert OutOfBounds();", " || depth == 0) revert OutOfBounds();", 'testFuzz_LRH3_postedDepthStaysWithinUint128'),
    # (G2 TGE-1 house row retired with the structure pass: no contract applies its own pending payout; the Timelock's list owns the property)
    ("G2 FG-3h first mark at the rate", LC, "        uint256 high = IRateSource(rateSource).highRate();\n        return high > rateNow ? high : rateNow;",
     "        return rateNow; rateSource;", 'test_FG3h_openDuringDipReturnIsNotYield|test_FG3h_depositDuringDipBlendsAtTheHigh'),
    ("G2 FG-3h debt-free mark not refreshed below it", LC, "            if (h > mark) p.yieldMark = uint192(h);\n            return debt;\n        }\n        if (rateNow <= mark) return debt;",
     "            if (rateNow > mark) p.yieldMark = uint192(h);\n            return debt;\n        }\n        if (rateNow <= mark) return debt;", 'test_FG3h_debtFreeRiseThenDipBelowMarkThenBorrow'),
    ("G2 FG-3h blend new shares at the rate", LC, "        uint256 h = _freshMark(rateSource, rateNow);\n        if (h <= mark) return;",
     "        uint256 h = rateNow;\n        if (h <= mark) return;", 'test_FG3h_depositDuringDipBlendsAtTheHigh'),
    ("G2 LRH-4 releaseEdgeMark reads the quote with no try", Q, "            tick(ilk); // goal audit 2 LRH-4", "            pricer.quote(ilk); tick(ilk); // goal audit 2 LRH-4",
     'test_LRH4_revertingFeedReleases'),
    ("B4 addFor moves collateral out", LA, "        a.dCollateral = amount.toInt256();\n        a.viaAsset = viaAsset;", "        a.dCollateral = -amount.toInt256();\n        a.viaAsset = viaAsset;", 'testFuzz_B4_noEntryPointMovesHealthyCollateral|test_anyoneMayAddAndRepay'),
]

HOUSE_MATCH = "{test/house/unit/*,test/house/invariant/*,test/house/unit/panel/*}"
sys.path.insert(0, os.path.join(ROOT, "test", "fixtures"))
import mutlib  # the shared runner: a harness error is an ERROR (exit 1), never a kill; killed = a named test failed
mutlib.main("house", ROWS, sys.argv[1:], mutlib.solar(HOUSE_MATCH, "solar-d1house-mut"))
