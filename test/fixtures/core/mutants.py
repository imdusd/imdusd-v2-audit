"""Mutation check for the CORE money paths (an internal review: there was no list for the core Ledger, LedgerBase,
LedgerSettlement, Liquidator or Backstop). Each row applies ONE textual change to a contract, runs the core suites under Solar,
and is KILLED only when a NAMED expected test fails (the shared runner test/fixtures/mutlib.py: a harness error, a compile
error or a baseline that is not green is an ERROR, exit 1). Restores the file after each row (git checkout), so run it only
on COMMITTED source, in a worktree no other build is using:
    python3 -I test/fixtures/core/mutants.py [label filter]"""
import os, sys

LG = "src/Ledger.sol"
LB = "src/LedgerBase.sol"
LS = "src/LedgerSettlement.sol"
LQ = "src/Liquidator.sol"
BS = "src/backstop/Backstop.sol"
PR = "src/ParametersRules.sol"
PA = "src/Parameters.sol"
PC = "src/Pricer.sol"
TR = "src/Treasury.sol"
RD = "src/Redeemer.sol"
RF = "src/feeds/RateFeed.sol"
PF = "src/feeds/ProductFeed.sol"
PN = "src/PositionNFT.sol"
# The borrow branch from its brake check to its mint, and the same with the check moved after the fee/premium mints.
_LG_SRC = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..", LG)).read()
_A = _LG_SRC.index("            _checkBrake();\n            // F1 (Liquity v2)")
_B = _LG_SRC.index("            token.mint(to, amount);", _A) + len("            token.mint(to, amount);")
_BRAKE_SPAN = _LG_SRC[_A:_B]
_BRAKE_SPAN_AFTER = _BRAKE_SPAN.replace("            _checkBrake();\n            // F1", "            // F1", 1).replace(
    "            token.mint(to, amount);", "            _checkBrake();\n            token.mint(to, amount);")
ROWS = [
    # ---- Ledger: the borrow path (F1 upfront fee, F3 line + brake, dust, health)
    ("L-borrow no type line", LG, "            if (uint256(s.debt) + s.badDebt > r.line) revert CeilingExceeded();\n            _checkLines(ilk);", "            _checkLines(ilk);", 'test_ceilingDustAndRateFloor|test_review_F3_badDebtKeepsItsLineRoom'),
    ("L-borrow bad debt frees line room", LG, "            if (uint256(s.debt) + s.badDebt > r.line) revert CeilingExceeded();\n            _checkLines(ilk);", "            if (uint256(s.debt) > r.line) revert CeilingExceeded();\n            _checkLines(ilk);", 'test_review_F3_badDebtKeepsItsLineRoom'),
    ("L-borrow no brake", LG, "            _checkBrake();\n            // F1 (Liquity v2)", "            // F1 (Liquity v2)", 'test_P9_lossIsSeenByTheCoreBrake|testFuzz_F1_feeMintedBeforeBrakeLiftsIt'),
    ("L-borrow no chain line", LG, "            _checkLines(ilk);\n            token.mint(to, amount);", "            token.mint(to, amount);", 'invariant_chainLineHeld|test_chainLineCapsTheSumOfTypes'),
    # goal audit brake-exotic-margin-F1: the brake judged AFTER the fee and premium mints (the pre-fix order), as one row
    ("L-borrow brake after the fee mints (goal brake-exotic F1)", LG, _BRAKE_SPAN, _BRAKE_SPAN_AFTER, 'testFuzz_F1_feeMintedBeforeBrakeLiftsIt'),
    ("L-borrow no upfront fee", LG, "                if (fee != 0) {\n                    debt += fee;", "                if (false) {\n                    debt += fee;", 'test_borrowAndRepay|testFuzz_priceFormula'),
    ("L-borrow fee cap ignored", LG, "if (fee > a.maxUpfrontFee) revert UpfrontFeeTooHigh(fee);", "", 'test_maxUpfrontFeeReverts'),
    ("L-borrow C2 premium skipped", LG, "                premium = _premium(amount, p.premiumRate);", "                premium = 0;", 'test_review_C2_topUpInsideCooldownPaysTheOldRate|test_flashRepayAndReopenLowerPaysPremium'),
    ("L-borrow rate floor ignored", LG, "if (a.rate < r.rateFloor || a.rate > MAX_RATE) revert RateOutOfRange();", "if (a.rate > MAX_RATE) revert RateOutOfRange();", 'test_ceilingDustAndRateFloor'),
    ("L-dust debt allowed", LG, "if (a.dDebt != 0 && debt != 0 && debt < r.dust) revert DustDebt();", "", 'test_ceilingDustAndRateFloor'),
    ("L-health not checked", LG, "if (!_healthy(p.collateral, debt, _adjustPrice(a, p.collateral, debt, q), q.mat)) revert Unhealthy();", "", 'test_unhealthyBorrowReverts'),
    ("L-unpriced borrow allowed", LG, "            if (!q.borrowable) revert NotPriced();\n            if (!_healthy(p.collateral, debt, _adjustPrice", "            if (!_healthy(p.collateral, debt, _adjustPrice", 'test_depegBlocksBorrowing|test_firstBlockAfterAnOutageRefusesABorrow'),
    ("L-repay burns nothing", LG, "            s.debt -= amount.toUint128();\n            token.burn(actor, amount);", "            s.debt -= amount.toUint128();", 'invariant_supplyEquation|test_borrowAndRepay'),
    ("L-withdraw past collateral", LG, "if (amount > p.collateral) revert InsufficientCollateral();", "", 'test_withdrawPastTheCollateralIsRefusedByName'),
    ("L-borrow measured at the uncapped low (M9)", LG, "        return _deRisking(a, collateral, debt) ? q.low : q.borrow;", "        return _deRisking(a, collateral, debt) || true ? q.low : q.borrow;", 'test_panelM9_deRiskingWithdrawNotMeasuredAtCap'),
    ("L-de-risking withdraw measured at the cap (M9)", LG, "        return _deRisking(a, collateral, debt) ? q.low : q.borrow;", "        return _deRisking(a, collateral, debt) && false ? q.low : q.borrow;", 'test_panelM9_deRiskingWithdrawNotMeasuredAtCap'),
    ("L-cover burns nothing", LG, "        totalBadDebt -= amount;\n        token.burn(msg.sender, amount);", "        totalBadDebt -= amount;", 'test_liquidationBadDebtThenCover|invariant_supplyEquation'),
    # ---- LedgerBase: accrual, interest, brake, harvest, the Treasury exit
    ("B-accrue mints no interest", LB, "        s.debt += interest.toUint128();\n        _mintInterest(ilk, interest);", "        s.debt += interest.toUint128();", 'invariant_supplyEquation|invariant_I3_supplyIdentity'),
    ("B-interest rounds down", LB, "uint256 interest = Math.mulDiv(s.weighted, dt, YEAR * 1e18, Math.Rounding.Ceil);", "uint256 interest = Math.mulDiv(s.weighted, dt, YEAR * 1e18);", 'invariant_typeDebtCoversPositions|test_review_C1_upfrontFeeSurvivesTheLastClose'),
    ("B-savers get the whole share", LB, "            if (uptake < share) share = uptake;\n", "", 'test_shareScalesWithUptake|test_tinyVaultGetsTheFloor'),
    ("B-brake ignores the Treasury's cover", LB, "        uint256 cover_ = token.balanceOf(treasury);\n        uint256 u = bad > cover_ ? bad - cover_ : 0;", "        uint256 u = bad;", 'test_brakeCountsTheTreasurysImdUSDAgainstBadDebt'),
    ("B-brake ignores the hub", LB, "            u += h;\n", "", 'test_P9_lossIsSeenByTheCoreBrake|test_exoticLossBrakesOnlyPastReservePlusMargin'),
    ("B-brake exotic margin unbounded by the exotic loss", LB, "                if (e < m) m = e;\n", "", 'test_nonExoticLossIgnoresTheMargin|test_strangerCannotFlipTheBrakeByChoosingTheRow'),
    ("B-brake reads circulating, not feeBase", LB, "uint256 allowed = Math.mulDiv(token.feeBase(), params.unbackedBrake(), 1e18);", "uint256 allowed = Math.mulDiv(token.circulating(), params.unbackedBrake(), 1e18);", 'test_J3_hubMintOneTransactionEarlierDoesNotLiftTheBrake|test_FR2D1_J3MintBorrowBurnStaysBraked'),
    ("B-harvest a loss", LB, "        if (rateNow <= mark) return debt; // a loss", "        // a loss", 'test_lossIsNotHarvested'),
    ("B-harvest unpriced", LB, "        if (!q.priced) return debt; // keep the mark", "        // keep the mark", "test_harvestWaitsWhileTheLiveQuoteIsUnpriced"),
    ("B-harvest backs nothing", LB, "        reserveBacked += credit;\n", "", 'test_yieldRepaysDebtWithFee|invariant_supplyEquation'),
    ("B-harvest fee ignored", LB, "uint256 net = Math.mulDiv(Math.mulDiv(yieldShares, price, 1e18), 1e18 - fee, 1e18);", "uint256 net = Math.mulDiv(yieldShares, price, 1e18);", 'test_yieldRepaysDebtWithFee'),
    ("B-blend mark skipped", LB, "        p.yieldMark = uint192(h - Math.mulDiv(old, h - mark, old + added));", "        old; added;", 'test_depositWhileUnpricedEarnsNoPastYield'),
    ("B-Treasury exit not held", LB, "        try join.exit(treasury, amount) {}\n        catch {\n            owedToTreasury[address(join)] += amount;\n            emit OwedToTreasury(address(join), amount);\n        }", "        join.exit(treasury, amount);", 'test_callerPath_liquidatesAndHoldsTheCut|test_sleevePath_liquidatesAndHoldsTheCut'),
    ("B-harvest sends the Treasury share directly (a review)", LB, "        _toTreasury(Join(c.join), taken);\n        emit Harvested", "        Join(c.join).exit(treasury, taken);\n        emit Harvested", 'test_harvestIntoARefusingTreasuryIsHeldAsOwedAndPaidByPayOwed'),
    ("B-Treasury exit held but not owed", LB, "            owedToTreasury[address(join)] += amount;\n", "", 'test_anyonePushesOwedToTheTreasuryOnly|test_treasuryTimelockPaysOwedWhereTheSafeChose'),
    ("B-health rounds the debt side down", LB, ">= Math.mulDiv(debt, mat, 1e18, Math.Rounding.Ceil);", ">= Math.mulDiv(debt, mat, 1e18);", 'test_healthRoundsTheDebtSideUp'),
    ("B-partial need ignores the dust rule", LB, "        if (need >= debt || debt - need < dust) return debt;", "        if (need >= debt) return debt;", 'test_partialThatWouldLeaveDustClosesInFull'),
    # ---- LedgerSettlement: redemption, liquidation, payOwed, setRate
    ("S-redeem past the collateral's worth", LS, "bool skip = debt == 0 || Math.mulDiv(p.collateral, price, 1e18) < debt;", "bool skip = debt == 0;", 'test_redemptionSkipsUnderwater'),
    ("S-redeem leaves dust", LS, "                if (debt <= r.dust) skip = true;\n                else taken = debt - r.dust;", "                if (debt <= r.dust) skip = true;", 'test_redemptionNeverLeavesDust'),
    ("S-redeem fee not taken", LS, "collateralOut = Math.mulDiv(gross, 1e18 - fee, 1e18);", "collateralOut = gross;", 'test_review_F1_feeLeavesThePosition|test_redemptionHitsLowestRateFirst'),
    ("S-redeem fee kept in the Join", LS, "        if (gross > collateralOut) _toTreasury(Join(c.join), gross - collateralOut);\n", "", 'invariant_custody|test_review_F1_feeLeavesThePosition'),
    ("S-liquidate penalty before solvency (L1)", LS, "                repaid = Math.min(debt, Math.mulDiv(seized, price, 1e18));", "                repaid = Math.min(debt, Math.mulDiv(Math.mulDiv(seized, price, 1e18), 1e18, 1e18 + r.chop));", 'test_review_L1_shortfallBandBooksNoBadDebt'),
    ("S-liquidate books no bad debt", LS, "        s.badDebt += bad.toUint128();\n        totalBadDebt += bad;", "", 'test_M4_badDebtCoveredInTheLiquidation|invariant_supplyEquation'),
    # EQUIVALENT, not a row: paying the Treasury its cut on a bad-debt liquidation (`bad == 0 ? cut : 0` -> cut). With bad
    # debt the collateral is all seized and repaid = its worth, so the penalty bonus is 0 (or a rounding wei) and the cut is 0
    # either way; test_badDebtLiquidationPaysTheTreasuryNoCut pins the property.
    ("S-liquidate burns nothing from the payer", LS, "        token.burn(payer, repaid);\n", "", 'invariant_supplyEquation|test_liquidationBadDebtThenCover'),
    ("S-liquidate marker chip stays in the Join", LS, "        if (toMarker != 0) _exitMarker(join, marker, toMarker);\n", "", 'invariant_custody|test_review_L1_shortfallBandBooksNoBadDebt'),
    ("S-liquidate a refusing marker freezes it (R03 L-2)", LS, "        try join.exit(marker, amount) {}\n        catch {\n            _toTreasury(join, amount);\n        }", "        join.exit(marker, amount);", 'test_L2_blockedMarkerDoesNotFreezeLiquidation'),
    # EQUIVALENT, not a row: dropping `need == 0 -> NotUnhealthyAtTarget`. need is 0 only for a position healthy at its bound
    # target (mat + buffer) at the same price, which the Liquidator's own health check (Ledger.healthy: the same bound mat,
    # the harvested state, q.low) has already refused as Healthy.
    ("S-liquidate a partial forgets the rest", LS, "            _record(s, p, oldDebt, p.rate, left, p.rate);", "            _record(s, p, oldDebt, p.rate, 0, p.rate);", 'test_partialLiquidationRestoresTheTarget'),
    ("S-payOwed a stranger picks the recipient", LS, "        if (msg.sender != treasury) (to, amount) = (treasury, owed);\n", "", 'test_anyonePushesOwedToTheTreasuryOnly'),
    ("S-payOwed owed never falls", LS, "        owedToTreasury[join] = owed - amount;\n", "", 'test_anyonePushesOwedToTheTreasuryOnly|test_treasuryTimelockPaysOwedWhereTheSafeChose'),
    ("S-setRate no cooldown premium", LS, "            premium = _premium(debt, oldRate);", "            premium = 0;", 'test_rateCooldownPremium'),
    ("S-setRate an operator pays a premium", LS, "            if (msg.sender != nft.ownerOf(id)) revert NotOwner(); // re-read", "            // re-read", 'test_P02_operatorCannotPayCooldownPremiums'),
    ("S-setRate premium skips the brake", LS, "            if (uint256(s.debt) + s.badDebt > r.line) revert CeilingExceeded();\n            _checkBrake();", "            if (uint256(s.debt) + s.badDebt > r.line) revert CeilingExceeded();", 'test_chargedRateChangeStopsAtTheUnbackedBrake'),
    ("S-setRate charged change measured at the cap (M9: not a borrow)", LS, "            if (!_healthy(p.collateral, debt, q.low, q.mat)) revert Unhealthy();", "            if (!_healthy(p.collateral, debt, q.borrow, q.mat)) revert Unhealthy();", 'test_cap_chargedRateChangeMeasuredAtLowNotCap'),
    ("S-setRate charged change skips health (M9)", LS, "            if (!_healthy(p.collateral, debt, q.low, q.mat)) revert Unhealthy();", "", 'test_cap_chargedRateChangeMeasuredAtLowNotCap'),
    # ---- Liquidator: mark, bite, standing bid, cover
    ("Q-bark a healthy position", LQ, "        if (ok) revert Healthy();", "", 'test_healthyCannotBeLiquidated'),
    ("Q-a mark never expires", LQ, "        return block.timestamp > at + MARK_TTL + (_pausedNow(ilk) - graces[id].pausedAtMark);", "        return false; ilk; id; at;", 'test_review_I8_markClockPausesWhileUnpriced'),
    ("Q-a mark is stolen by a re-bark", LQ, "        if (m.at != 0 && !_expired(ilk, id, m.at)) revert AlreadyMarked();\n", "", 'test_aLiveMarkCannotBeTaken'),
    ("Q-the sequencer grace does not hold a bite", LQ, "        if (_poke()) {\n            emit HeldByGrace(id, ilk);", "        if (false) {\n            emit HeldByGrace(id, ilk);", 'test_liquidationAfterSequencerGapWaitsOutTheGrace|invariant_noSeizureDuringGrace'),
    ("Q-standing bid while the legs disagree (M1)", LQ, "if (sleeve != address(0) && q.agree) {", "if (sleeve != address(0)) {", 'test_M1_noStandingBidWhileLegsDisagree'),
    # EQUIVALENT, not a row: a standing bid past the sleeve's room (`bidRoom >= need` -> true). The bid then either cannot
    # burn the sleeve's imdUSD or fails closeBid's own `spent > room` (OverRoom); either reverts the self-call and the caller
    # pays, as with the check (the "K-closeBid past the room" row is the binding line).
    # EQUIVALENT in practice, not a row: dropping the BidGasShort guard. A bite swept over every gas limit from 150k to 2.5M
    # (2k steps, a funded blue sleeve) gave 1,063 sleeve bids, 112 reverts and 0 caller-path fallbacks with AND without the
    # guard: EIP-150 leaves the caller's path 1/64 of the gas after a starved self-call, too little to run.
    ("Q-a starved cover (CoverGasShort)", LQ, "        if (gasleft() < COVER_MIN_GAS) revert CoverGasShort();\n", "", 'test_starvedCoverCannotLeaveTheLossUncovered'),
    ("Q-bad debt never covered", LQ, "        try ITreasuryCover(ledger.treasury()).coverBadDebt(ilk) {} catch {}", "        ilk;", 'test_M4_badDebtCoveredInTheLiquidation'),
    ("Q-standingBid callable by anyone", LQ, "        if (msg.sender != address(this)) revert NotSelf();\n", "", 'test_standingBidIsSelfOnly'),
    ("Q-minPaid ignored (goal GLP-3)", LQ, "        if (paid < minPaid) revert PaidTooLow(paid, minPaid);\n", "", 'test_minPaidIsTheCallersFloor|testFuzz_GLP3_cutRaiseInFrontRevertsOnMinPaid'),
    ("Q-maxRepaid ignored (goal GLP-3)", LQ, "        if (repaid > maxRepaid) revert RepaidTooHigh(repaid, maxRepaid);\n", "", 'test_minPaidIsTheCallersFloor|test_GLP3_targetDropInFrontKeepsTheQuotedSize'),
    ("Q-the chip goes to the biter", LQ, "ledger.liquidatePosition(id, q.low, msg.sender, m.marker);", "ledger.liquidatePosition(id, q.low, msg.sender, msg.sender);", 'test_theChipGoesToTheMarkerNotTheBiter'),
    ("Q-unpriced time does not extend a mark", LQ, "            c.paused += uint64(block.timestamp - c.unpricedSince);\n", "", 'test_review_I8_markClockPausesWhileUnpriced'),
    ("Q-clear an unhealthy mark", LQ, "        if (!ok) revert StillUnhealthy();", "", 'test_clearRefusesAnUnhealthyMark'),
    # ---- Goal audit fixes (the grace rule): every number a liquidation reads is versioned (RISK_GRACE for a harsher one),
    # the apply settles interest first, the liquidator bounds what it pays and receives, a top-up takes the rate floor
    ("A-skew raise not harsher (GLP-1)", PR, "n.mat > v.mat || n.chop > v.chop || n.skew > v.skew || n.yieldFee", "n.mat > v.mat || n.chop > v.chop || n.yieldFee", 'testFuzz_GLP1_skewRaiseIsGracedSevenDays|test_GLP1_applyThenLiquidateInTheSameBlockReverts|invariant_I1_noGracedLiquidation|invariant_I2_applyNeverFlipsHealth'),
    ("A-liquidation health at the stored skew (GLP-1)", LB, "        q = pricer.quoteAt(ilk, lr.skew);", "        q = pricer.quote(ilk);", 'testFuzz_GLP1_skewRaiseIsGracedSevenDays|test_GLP1_applyThenLiquidateInTheSameBlockReverts|invariant_I1_noGracedLiquidation|invariant_I2_applyNeverFlipsHealth'),
    ("A-bite priced at the stored skew (GLP-1)", PC, "        return quoteAt(ilk, params.boundRisk(ilk, version).skew);", "        version;\n        return quoteAt(ilk, params.storedRisk(ilk).skew);", 'test_GLP1_liquidationPricedAtTheBoundSkew'),
    ("A-mixed change binds its kinder field at once (GLP-1)", PR, "        if (!harsher) return block.timestamp;", "        if (!harsher || n.mat < _versions[ilk][_versions[ilk].length - 1].mat) return block.timestamp;", 'test_GLP1_mixedChangeWaitsTheGraceAsAWhole'),
    ("A-yieldFee raise not harsher (GLP-2)", PR, "n.skew > v.skew || n.yieldFee > v.yieldFee || n.dust > v.dust", "n.skew > v.skew || n.dust > v.dust", 'testFuzz_GLP2_yieldFeeRaiseIsGraced'),
    ("A-harvest at the stored fee (GLP-2)", LB, "rateNow, price, lr.yieldFee, debt);", "rateNow, price, params.storedRisk(ilk).yieldFee, debt);", 'testFuzz_GLP2_yieldFeeRaiseIsGraced'),
    # a harvest the owner did not choose (anyone's harvest, a redemption's, addFor/repayFor) at the STORED skew's low (the
    # code before the D1 fix): it lands below the bound view liquidation health simulated
    ("A-harvest at the stored skew (D1)", LB, "rateNow, price, lr.yieldFee, debt);", "rateNow, q.low, lr.yieldFee, debt);", 'test_D1_strangerHarvestAfterSkewRaise_keepsHealthInsideGrace|test_D1_redemptionHarvestAfterSkewRaise_keepsHealth|test_D1_strangerRepayForAfterSkewRaise_keepsHealth|test_D1_strangerAddForAfterSkewRaise_keepsHealth|test_D1_harvestEqualsTheBoundView|invariant_I4_strangerHarvestLandsOnTheBoundView'),
    # D2 (a fact-check of goal audit 2's framing): the bound quote read directly (no try): a skew-gated feed/trait read that reverts at the bound skew
    # blocks a repay, a deposit, a repayFor/addFor and a harvest that never need a price
    ("A-harvest bound quote read without a try (D2)", LB, "        try pricer.quoteAt(ilk, lr.skew) returns (Pricer.Quote memory b) {\n            if (!b.priced) return debt;\n            price = b.low;\n        } catch {\n            return debt;\n        }\n", "        price = pricer.quoteAt(ilk, lr.skew).low;\n", 'test_D2_boundSkewAboveStored_repayLands|test_D2_boundSkewAboveStored_repayForLands|test_D2_boundSkewAboveStored_addForLands|test_D2_boundSkewAboveStored_strangerHarvestKeepsMark'),
    ("A-health after a harvest at the stored fee (GLP-2)", LG, "        (collateral, debt) = _afterHarvest(params.config(ilk), lr.yieldFee, q, p);", "        (collateral, debt) = _afterHarvest(params.config(ilk), params.storedRisk(ilk).yieldFee, q, p);", 'testFuzz_GLP2_yieldFeeRaiseIsGraced'),
    ("A-liquidation size at the stored buffer (GLP-3)", LS, "need = _liquidationNeed(p.collateral, debt, price, lr.mat, r.chop, lr.buffer, lr.dust);", "need = _liquidationNeed(p.collateral, debt, price, lr.mat, r.chop, params.targetBuffer(ilk), lr.dust);\n                if (params.targetBuffer(ilk) == 0) need = debt;", 'test_GLP3_targetDropInFrontKeepsTheQuotedSize'),
    ("A-SET_TARGET not versioned (GLP-3)", PR, "            _version(ilk, _liqOf(ilk, _risk[ilk], 0)); // GLP-3", "            // GLP-3", 'test_GLP3_targetAndDustVersioning|test_GLP3_targetDropInFrontKeepsTheQuotedSize'),
    ("A-buffer to 0 not harsher (GLP-3)", PR, "|| (vb != 0 && (n.buffer == 0 || n.buffer > vb));", "|| (vb != 0 && n.buffer > vb);", 'test_GLP3_targetDropInFrontKeepsTheQuotedSize'),
    ("A-dust raise not harsher (GLP-3)", PR, "n.yieldFee > v.yieldFee || n.dust > v.dust", "n.yieldFee > v.yieldFee", 'test_GLP3_targetAndDustVersioning'),
    ("A-genesis target not in the record (GLP-3)", PA, "        _versions[ilk][_versions[ilk].length - 1].buffer = buffer; // genesis", "        // genesis", 'test_GLP3_targetAndDustVersioning'),
    ("A-top-up under the floor keeps its rate (GLP-7)", LG, "                if (p.rate < r.rateFloor) {", "                if (false) {", 'test_GLP7_topUpMovesTheRateToTheFloor'),
    ("A-savings share applied without accruing first", PR, "            _accrueAll();\n", "", 'test_savingsShareApplySettlesInterestAtTheOldShareFirst'),
    # ---- Goal audit fixes: core money guards
    ("D-same-rate setRate restarts the cooldown (CLP-1)", LS, "        } else if (!inCooldown) {\n            p.premiumRate = 0;\n        }", "        } else {\n            if (!inCooldown) p.premiumRate = 0;\n            p.lastRateChange = uint40(block.timestamp);\n        }", 'test_CLP1_operatorSameRateKeepsNoPremium'),
    ("D-Treasury payout spends the cover (CBS-1)", TR, "    function _spendable(uint256 amount) private view {\n        if (ledger.totalBadDebt() != 0) revert BadDebtOutstanding();\n", "    function _spendable(uint256 amount) private view {\n", 'testFuzz_C5_payoutSpendsCoverWhileBadDebtBooked'),
    ("D-Treasury payout past the notes' face (CBS-1)", TR, "        if (token.balanceOf(address(this)) < amount + keep) revert NotesShort();\n", "", 'testFuzz_CBS1_payoutKeepsTheNotesFace'),
    ("D-Treasury payout of imdUSD unguarded (CBS-1)", TR, "                _spendable(amount);\n", "", 'testFuzz_C5_payoutSpendsCoverWhileBadDebtBooked|testFuzz_CBS1_payoutKeepsTheNotesFace'),
    ("G2 TGE-1 a stranger applies the imdUSD payout", TR, "                if (msg.sender != governor) revert NotGovernor();\n", "", 'test_TGE1_strangerCannotApplyThePayoutAheadOfALiquidation|testFuzz_TGE1_onlyTheGovernorSpendsTheCover'),
    ("G2 TGE-1 every asset governor-applied", TR, "            if (asset == address(token)) {\n                if (msg.sender != governor)", "            if (true) {\n                if (msg.sender != governor)", 'testFuzz_TGE1_onlyTheGovernorSpendsTheCover|test_treasuryTimelockPaysOwedWhereTheSafeChose'),
    ("D-redemption divides by a zero fee base (BFB-2)", RD, "        uint256 next = supplyBefore == 0", "        uint256 next = false", 'test_BFB2_zeroFeeBaseRedeemsAtTheCap'),
    ("D-negative rate answer read as a rate (yield F1)", RF, "        if (rate > uint256(type(int256).max)) return (0, false);\n", "", 'testFuzz_F1_negativeAnswerIsUnpriced'),
    ("D-product overflow panics (pricer F1)", PF, " || va > type(uint256).max / vb) return (0, 0);", ") return (0, 0);", 'test_F1_productOverflowReadsUnpriced'),
    ("D-lowerCap guard reads the live price (GIA-1)", PA, "        if (cap_ == 0 || cap_ < ref / 100) revert OutOfBounds();", "        if (cap_ == 0 || cap_ < _liveLow(ilk) / 100) revert OutOfBounds();", 'testFuzz_GIA1_lowerCapLandsUnderASpike|testFuzz_P1_lowerCapLandsInAnyState'),
    ("D-lowerCap keeps the pending raise (GIA-1)", PA, "        _cancelPending(SET_CAP, ilk);\n        if (cur == 0 || cap_ < cur) _setCap(ilk, cap_);", "        if (cur == 0 || cap_ < cur) _setCap(ilk, cap_);", 'testFuzz_GIA1_lowerCapLandsUnderASpike|testFuzz_P1_lowerCapLandsInAnyState'),
    ("D-lowerCap unit guard dropped (M9)", PA, "        if (cap_ == 0 || cap_ < ref / 100) revert OutOfBounds();", "        if (cap_ == 0) revert OutOfBounds();", 'test_panelM9_lowerCapRefusesAUnitError|test_argumentErrorsStillRevert'),
    ("G2 M1 lowerCap guard against the post-apply cap", PA, "        if (ref == 0 || cur < ref) ref = cur;", "        ref = cur;", 'test_M1_strangerFirst_lowerCapLands|testFuzz_M1_lowerCapLandsInEveryOrder'),
    ("G2 M1 the pre-raise cap is never recorded", PR, "            capBeforeRaise[ilk] = cap[ilk]; // goal-2 M1", "            // goal-2 M1", 'test_M1_strangerFirst_lowerCapLands|testFuzz_M1_lowerCapLandsInEveryOrder'),
    # (a running-minimum record is an EQUIVALENT mutant since FR2-1: every apply follows its own proposal, which clears the record;
    #  the stale-record route is the proposal-keeps-the-record row below)
    ("FR2-1 the apply records the raised cap, not the one before it", PR, "            capBeforeRaise[ilk] = cap[ilk]; // goal-2 M1", "            capBeforeRaise[ilk] = cap_; // goal-2 M1", 'test_FR21_guardReadsTheCapBeforeTheLastRaise|testFuzz_FR21_guardReadsTheCapTheSafeCouldSee'),
    ("FR2-1 a new SET_CAP proposal keeps the old record", PR, "            delete capBeforeRaise[ilk];\n        } else if (kind == BATCH) {", "        } else if (kind == BATCH) {", 'test_FR21_newRaiseProposedClearsTheRecord|testFuzz_FR21_guardReadsTheCapTheSafeCouldSee'),
    ("FR2-D2 a yield source without highRate() listed", "src/ParametersBase.sol", "            if (!ok || ret.length < 32) revert BadConfig();", "            ok; ret;", 'test_D2_addIlkRefusesAYieldSourceWithoutHighRate|test_D2_genesisAddIlkRefusesAYieldSourceWithoutHighRate'),
    ("G2 M1 the pre-raise record outlives the Safe's lower", PA, "        delete capBeforeRaise[ilk];\n", "", 'testFuzz_M1_lowerCapLandsInEveryOrder'),
    ("G2 LRC-1 genesis target rewritten with debt", PA, "        _noDebt(ilk);\n        targetBuffer[ilk] = buffer;", "        targetBuffer[ilk] = buffer;", 'test_LRC1_genesisTargetRefusedOnceTheTypeHasDebt|testFuzz_LRC1_genesisTargetLandsOnlyWithNoDebt'),
    ("D-dust reference refreshed only when a bucket converts (CBS-2)", BS, "            if (good && high != 0) lastHigh[tokens[i]] = high;\n        }\n        uint256 h = openHead;", "            if (good && high != 0 && openHead != openDays.length && openDays[openHead] + 2 <= today) lastHigh[tokens[i]] = high;\n        }\n        uint256 h = openHead;", 'test_dustRuleStaleLastHigh'),
    # ---- Backstop (blue sleeve): the standing bid, exits, deposits
    ("K-closeBid past the room", BS, "        if (spent > room) revert OverRoom();", "", 'test_bidOverRoomReverts'),
    ("K-closeBid at any price", BS, "if (!ok || Math.mulDiv(received, low, 1e18, Math.Rounding.Ceil) < spent) revert BadPrice();", "if (!ok) revert BadPrice();", 'test_bidAtALossReverts'),
    ("K-closeBid misses an imdUSD outflow", BS, "if (collAfter < collBefore || usdAfter + repaid < usdBefore) revert OverRoom();", "if (collAfter < collBefore) revert OverRoom();", 'test_closeRejectsUnderReportedBurn'),
    ("K-closeBid spends nothing from the books", BS, "        tracked -= spent;\n        coll[token] += received;", "        coll[token] += received;", 'invariant_claimsEqualAssets|test_multiCollateralProRataExit'),
    ("K-openBid by anyone", BS, "        if (msg.sender != liquidator) revert Unauthorized();\n        if (!ilks[ilk].on || ilk == bytes32(0)) revert UnknownIlk();", "        if (!ilks[ilk].on || ilk == bytes32(0)) revert UnknownIlk();", 'test_onlyLiquidatorBids'),
    ("K-room ignores the floor", BS, "        uint256 a = vested();\n        uint256 f = floor();\n        return a > f ? a - f : 0;", "        return vested();", 'test_bidOverRoomReverts'),
    ("K-withdraw without the queue", BS, "if (r.shares == 0 || block.timestamp < uint256(r.at) + QUEUE) revert NotReady();", "if (r.shares == 0) revert NotReady();", 'test_withdrawBeforeQueueReverts'),
    ("K-withdraw never expires", BS, "        if (block.timestamp >= uint256(r.at) + QUEUE + CLAIM_WINDOW) revert Expired();\n", "", 'test_M2_maturedRequestExpires'),
    ("K-withdraw pays unvested imdUSD", BS, "usdOut = Math.mulDiv(vested(), shares, supply);", "usdOut = Math.mulDiv(tracked, shares, supply);", 'test_withdrawPaysOnlyWhatHasVested'),
    ("K-withdraw keeps the books' collateral", BS, "            coll[tokens[i]] -= collOut[i];\n", "", 'test_multiCollateralProRataExit'),
    ("K-an unsent exit is lost", BS, "            unsent[msg.sender][tokens[i]] += collOut[i]; // a paused", "            // a paused", 'test_M3_blockedTokenNeverBlocksTheRest'),
    ("K-requested shares move freely", BS, "if (balanceOf(from) - requests[from].shares < value) revert Locked();", "", 'test_queuedSharesCannotMove'),
    ("K-arrivals vest at once", BS, "        uint256 duration = (u * remaining + received * STREAM) / total;", "        uint256 duration = 1; total; remaining;", 'test_premiumStreamsOverSevenDays|test_inflationAttackFails'),
    ("K-convert prices new money at any share price (H2)", BS, "                if (supply / (value + 1) >= MAX_RATE) break;", "", 'test_conversionWaitsUnderTheMinimumSharePrice'),
    ("K-nav counts an unpriced token as zero", BS, "                return (value, false);", "                continue;", 'test_convertWaitsWhileCollateralUnpriced'),
    # EQUIVALENT, not a row: cancelDeposit skipping a converted bucket (`if (b.converted) continue`). It first runs
    # _realize(msg.sender), which deletes every pending slot whose bucket converted, so none is left to skip.
    # Goal audit fixes, TA-1 (GoalETokenAuth.t.sol): a signature binds the position's transfer epoch (core PositionNFT).
    # ---- Goal audit 2 fixes: FG-3, the first mark and a deposit's blend at max(rate, highRate)
    ("G2 FG-3 first mark at the rate", LB, "        uint256 high = IRateSource(rateSource).highRate();\n        return high > rateNow ? high : rateNow;",
     "        return rateNow; rateSource;", 'test_FG3_openDuringDipReturnIsNotYield|test_FG3_debtFreeDuringDipThenBorrowReturnIsNotYield|test_FG3_depositDuringDipBlendsAtTheHigh'),
    ("G2 FG-3 debt-free mark not refreshed below it", LB, "            if (h > mark) p.yieldMark = uint192(h);\n            return debt;\n        }\n        if (rateNow <= mark) return debt;",
     "            if (rateNow > mark) p.yieldMark = uint192(h);\n            return debt;\n        }\n        if (rateNow <= mark) return debt;", 'test_FG3_debtFreeRiseThenDipBelowMarkThenBorrow'),
    ("G2 FG-3 blend new shares at the rate", LB, "        uint256 h = _freshMark(rateSource, rateNow);\n        if (h <= mark) return;",
     "        uint256 h = rateNow;\n        if (h <= mark) return;", 'test_FG3_depositDuringDipBlendsAtTheHigh'),
    ("GoalE TA-1 permit binds no epoch", PN, "keccak256(abi.encode(PERMIT_TYPEHASH, owner, id, operator, mask, _useNonce(owner), deadline, epochOf[id]));",
     "keccak256(abi.encode(PERMIT_TYPEHASH, owner, id, operator, mask, _useNonce(owner), deadline, 0));", "test_TA1_preSalePermitDoesNotRevive"),
    ("GoalE TA-1 BorrowFor binds no epoch", PN, "_useNonce(owner), deadline, epochOf[id])\n", "_useNonce(owner), deadline, 0)\n",
     "test_TA1_preSaleBorrowForDoesNotRevive"),
    ("GoalE TA-1 OpenFor binds no epoch", PN, "                epochOf[IPositionLedger(ledger).positionId(owner, ilk, salt)]\n", "                0\n",
     "test_TA1_preSaleOpenForDoesNotRevive"),
]

CORE_MATCH = "{test/unit/*,test/invariant/*}"
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import mutlib  # the shared runner: a harness error is an ERROR (exit 1), never a kill; killed = a named test failed
mutlib.main("core", ROWS, sys.argv[1:], mutlib.solar(CORE_MATCH, "solar-d1core-mut"))
