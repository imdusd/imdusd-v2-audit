"""Mutation check for the fixed-loan property tests: each row applies ONE textual change to the contract, runs the fixed-loan
suites under Solar, and requires the named test to fail. Restores the file after each row (git checkout).
Run from the repo root: python3 -I test/fixtures/fixed-loans/mutants.py"""
import json, subprocess, sys

F = "src/spokes/FixedLoans.sol"
I = "invariant_I1toI7_noPropertyBrokenByAnyAction|testFuzz_I1toI8_everyActorAnyOrder"
ROWS = [
    ("P1 repay reads the pause", "        if (l.state != OPEN) revert NotOpen();\n        (uint256 shares, uint256 debt)", "        if (paused) revert IsPaused();\n        if (l.state != OPEN) revert NotOpen();\n        (uint256 shares, uint256 debt)", "test_P1_repayInEveryGovernanceAndHubState"),
    ("P1 repay reads the hub's room", "        if (amount == 0) revert ZeroAmount();\n        uint256 rest", "        if (hub.room(address(this)) == 0) revert OverCap();\n        uint256 rest", "test_P1_repayInEveryGovernanceAndHubState"),
    ("P1 repay needs a live price", "        if (amount == 0) revert ZeroAmount();\n        uint256 rest", "        _live();\n        uint256 rest", "test_P1_repayInEveryGovernanceAndHubState"),
    ("P1 amount over the debt reverts", "if (amount > debt) amount = debt;", "if (amount > debt) revert TooSmall();", "test_P1_dustRepayInFrontCannotBlockAFullRepay|test_J1_anyoneStillRepaysInFull"),
    ("P1 repay shut after expiry", "        if (l.state != OPEN) revert NotOpen();\n        (uint256 shares, uint256 debt)", "        if (l.state != OPEN || block.timestamp > l.expiry) revert NotOpen();\n        (uint256 shares, uint256 debt)", "test_P1_repayWorksLongAfterExpiry_untilForfeitOnly"),
    ("P1 shares to the payer", "if (sharesOut != 0) collateral.safeTransfer(l.borrower, sharesOut);", "if (sharesOut != 0) collateral.safeTransfer(msg.sender, sharesOut);", "test_P1_repayInEveryGovernanceAndHubState"),
    ("P1 full repay keeps the loan open", "(sharesOut, l.state) = (shares, DONE);", "(sharesOut, l.state) = (shares, OPEN);", "test_P1_repayInEveryGovernanceAndHubState"),
    ("P2 forfeit ignores the grace", "if (block.timestamp <= uint256(l.expiry) + l.grace) revert NotExpired();", "if (block.timestamp <= uint256(l.expiry)) revert NotExpired();", "test_P2_nobodyCanTouchAnOpenLoanBeforeExpiryPlusGrace"),
    ("P2 forfeit one second early", "if (block.timestamp <= uint256(l.expiry) + l.grace)", "if (block.timestamp < uint256(l.expiry) + l.grace)", "test_P2_nobodyCanTouchAnOpenLoanBeforeExpiryPlusGrace"),
    ("P2 close without a sale", "if (l.state != SALE) revert NotInSale();\n        if (block.timestamp < uint256(l.saleStart)", "if (block.timestamp < uint256(l.saleStart)", "test_P2_nobodyCanTouchAnOpenLoanBeforeExpiryPlusGrace"),
    ("P3 extend mints the fee", "        if (over != 0) hub.burn(over);\n", "        if (over != 0) hub.burn(over);\n        hub.mint(treasury, fee);\n", "test_P3_onlyOpenIssuesDebt"),
    ("P3 books: forfeit forgets the sale debt", "        saleDebt += debt;\n", "", "test_P7_lossReportedWhenTheLotSellsOutBelowItsDebt"),
    ("P4 no bucket", "if (debt > a) revert OverAllowance();", "", "test_open_refusals"),
    ("P4 bucket not drawn", "(_allowance, _allowanceAt) = (uint128(a - debt), uint40(block.timestamp)); // debt", "(_allowance, _allowanceAt) = (uint128(a), uint40(block.timestamp)); // debt", "test_P4_bucketIsContinuous_noDoubleIssueAcrossABoundary"),
    ("P4 bucket not capped", "        if (a > day) a = day;\n", "", "test_P4_bucketIsContinuous_noDoubleIssueAcrossABoundary"),
    ("P4 refill twice as fast", "a = _allowance + day * (block.timestamp - _allowanceAt) / 1 days;", "a = _allowance + 2 * day * (block.timestamp - _allowanceAt) / 1 days;", "testFuzz_P4_everyClosedWindow"),
    ("P4 calendar-day bucket", "a = _allowance + day * (block.timestamp - _allowanceAt) / 1 days;", "a = block.timestamp / 1 days > uint256(_allowanceAt) / 1 days ? day : _allowance;", "testFuzz_P4_everyClosedWindow"),
    ("P4 no surge stop", "if (issued > _limits.surgeLimit) revert Surge();", "", "test_P4_surgeStopsBetweenAffirms"),
    ("P4 surge not counted", "        issuedSinceAffirm = uint128(issued);\n", "", "test_P4_surgeStopsBetweenAffirms"),
    ("P4 affirm refills", "(affirmedAt, issuedSinceAffirm) = (uint40(block.timestamp), 0);", "(affirmedAt, issuedSinceAffirm) = (uint40(block.timestamp), 0);\n        _allowance = _limits.dailyLimit;", "test_P4_noReopeningRefillsTheAllowance"),
    ("P4 affirm does not start a period", "(affirmedAt, issuedSinceAffirm) = (uint40(block.timestamp), 0);", "affirmedAt = uint40(block.timestamp);", "test_affirmChangesNothingElse"),
    ("P4 SET_LIMITS settles at the new limit", "            (_allowance, _allowanceAt) = (uint128(available()), uint40(block.timestamp)); // at the old limit: no top-up\n", "", "test_P4_noReopeningRefillsTheAllowance"),
    ("P4 SET_LIMITS tops up", "            emit LimitsSet(_limits);\n        } else {\n            paused", "            _allowance = _limits.dailyLimit;\n            emit LimitsSet(_limits);\n        } else {\n            paused", "test_P4_noReopeningRefillsTheAllowance"),
    ("P4 UNPAUSE refills", "            paused = false;\n", "            paused = false;\n            (_allowance, issuedSinceAffirm) = (_limits.dailyLimit, 0);\n", "test_P4_noReopeningRefillsTheAllowance"),
    ("P4 a raise resets the surge count", "            (, lendPrice) = abi.decode(payload, (uint8, uint128));", "            (, lendPrice) = abi.decode(payload, (uint8, uint128));\n            issuedSinceAffirm = 0;", "test_P4_noReopeningRefillsTheAllowance"),
    ("P4 SET_TERMS resets the surge count", "            emit TermsSet(_terms);\n        } else if (kind == SET_LIMITS) {\n            (_allow", "            issuedSinceAffirm = 0;\n            emit TermsSet(_terms);\n        } else if (kind == SET_LIMITS) {\n            (_allow", "test_P4_noReopeningRefillsTheAllowance"),
    ("P4 repay gives the bucket back", "        openDebt -= uint128(amount);\n        emit Repaid", "        openDebt -= uint128(amount);\n        _allowance += uint128(amount);\n        emit Repaid", "test_P4_noReopeningRefillsTheAllowance"),
    ("P4 never stale", "if (lendPrice == 0 || block.timestamp > uint256(affirmedAt) + _limits.affirmEvery) revert PriceStale();", "", "test_P4_staleAffirmStopsOpenAndExtend"),
    ("P4 the bucket starts full", "        _allowanceAt = uint40(block.timestamp); // the bucket starts empty", "", "test_deploysUnableToLend"),
    ("P5 floor reads the terms in force", "debt * l.floorBps, 10_000", "debt * _terms.floorBps, 10_000", "test_P5_noGovernanceActChangesAnOpenLoan"),
    ("P5 sale length reads the terms in force", "if (block.timestamp >= uint256(l.saleStart) + l.saleLength) revert SaleOver();", "if (block.timestamp >= uint256(l.saleStart) + _terms.saleLength) revert SaleOver();", "test_P5_noGovernanceActChangesAnOpenLoan"),
    ("P5 sale reads the terms in force", "uint256 h = l.halfLife;", "uint256 h = _terms.halfLife;", "test_P5_noGovernanceActChangesAnOpenLoan|test_P5_extendTakesTheTermsThenInForce|testFuzz_P6_monotoneNeverUnderTheFormulaNorTheFloor"),
    ("P5 grace reads the terms in force", "uint256(l.expiry) + l.grace) revert NotExpired", "uint256(l.expiry) + _terms.grace) revert NotExpired", "test_P5_noGovernanceActChangesAnOpenLoan"),
    ("P5 minimum reads the limits in force", "if (rest < l.minDebt) revert TooSmall();", "if (rest < _limits.minDebt) revert TooSmall();", "test_P5_noGovernanceActChangesAnOpenLoan"),
    ("P5 start multiple reads the terms in force", "debt * l.startMultipleBps * s", "debt * _terms.startMultipleBps * s", "test_P5_noGovernanceActChangesAnOpenLoan"),
    ("extend keeps the old terms", "        l.expiry += t.term;\n        _copyTerms(l, t, minDebt);", "        l.expiry += t.term;", "test_P5_extendTakesTheTermsThenInForce"),
    ("extend by anyone", "        if (msg.sender != l.borrower) revert NotBorrower();\n        if (block.timestamp >= l.expiry) revert LoanExpired();", "        if (block.timestamp >= l.expiry) revert LoanExpired();", "test_extend_refusals"),
    ("P13 no extend window", "if (l.expiry - block.timestamp > _window(t.term)) revert ExtendTooEarly();", "", "test_P13_extensionsCannotBeBoughtTogether|test_P13_aLoweredPriceReachesTheNextExtension"),
    ("W4 the window does not scale with the term", "        w = term / 4;\n        if (w > EXTEND_WINDOW) w = EXTEND_WINDOW;", "        w = EXTEND_WINDOW; term;", "testFuzz_W4_extensionsCannotBeBoughtTogether|test_W4_aOneDayTermBuysNothingAtOpen"),
    ("W5 the minimum is checked only when paid down", "        if (debt < minDebt) revert TooSmall();\n        uint256 fee", "        uint256 fee", "test_W5_aLoanUnderARaisedMinimumCannotExtend"),
    ("P13 window is a term", "uint256 public constant EXTEND_WINDOW = 3 days;", "uint256 public constant EXTEND_WINDOW = 14 days;", "test_P13_extensionsCannotBeBoughtTogether|test_W4_windowIsAQuarterOfTheTermAtMostThreeDays"),
    ("extend after expiry", "if (block.timestamp >= l.expiry) revert LoanExpired();", "", "test_extend_refusals"),
    ("extend without end", "if (l.extensions >= t.maxExtensions) revert TooManyExtensions();", "", "test_extend_refusals"),
    ("extend over a lowered price", "uint256 over = debt > fits ? debt - fits : 0;", "uint256 over = 0;", "test_extend_paysTheLoanDownToALoweredPrice"),
    ("extend burns nothing", "        if (over != 0) hub.burn(over);\n", "", "test_extend_paysTheLoanDownToALoweredPrice"),
    ("extend free", "        paid = over + fee;", "        fee = 0;\n        paid = over + fee;", "test_P5_extendTakesTheTermsThenInForce"),
    ("P6 price per share of what is left", "paid = Math.mulDiv(p, taken, l.lotShares, Math.Rounding.Ceil);", "paid = Math.mulDiv(p, taken, l.shares, Math.Rounding.Ceil);", "testFuzz_P6_partialTakesDoNotMoveThePricePerShare"),
    ("P6 price from the debt left", "        uint256 debt = l.lotDebt;\n", "        uint256 debt = l.debt;\n", "testFuzz_P6_partialTakesDoNotMoveThePricePerShare"),
    ("P6 take rounds down", "paid = Math.mulDiv(p, taken, l.lotShares, Math.Rounding.Ceil);", "paid = Math.mulDiv(p, taken, l.lotShares, Math.Rounding.Floor);", "test_P6_dustTakeInFrontCannotBlockAWholeLotBuyer"),
    ("P6 a take restarts the sale", "        saleDebt -= uint128(paysOff ? debt : paid + loss);\n", "        saleDebt -= uint128(paysOff ? debt : paid + loss);\n        l.saleStart = uint40(block.timestamp);\n", "testFuzz_P6_partialTakesDoNotMoveThePricePerShare|" + I),
    ("P6 no floor", "        if (q > p) p = q;", "        p = q;", "test_P6_priceAtEveryHalfLife_andTheFloor"),
    ("P6 under the formula", "uint256 s = RAY + 32;", "uint256 s = RAY - 1e12;", "test_P6_priceAtEveryHalfLife_andTheFloor"),
    ("P6 linear inside a half-life", "        for (uint256 k = 1; term != 0; ++k) {\n            term = term * y / (k * RAY);\n            s += term;\n        }", "        s += term * y / LN2_UP;", "test_P6_priceAtEveryHalfLife_andTheFloor"),
    ("P6 halving not applied", "(2 * RAY * 10_000) << n", "(2 * RAY * 10_000)", "test_P6_priceAtEveryHalfLife_andTheFloor"),
    ("P6 dust may be left", "        } else if (rest * 10_000 < uint256(l.lotShares) * MIN_REST_BPS) {\n            revert TooSmall();\n        }", "        }", "test_P6_noDustIsLeftInALot"),
    ("P6 a larger take reverts", "taken = shares < l.shares ? shares : l.shares;", "if (shares > l.shares) revert TooSmall();\n        taken = shares;", "test_P6_dustTakeInFrontCannotBlockAWholeLotBuyer"),
    ("P6 sale without end", "if (block.timestamp >= uint256(l.saleStart) + l.saleLength) revert SaleOver();", "", "test_P7_lossReportedWhenTheLotEndsUnsold_sharesToTheTreasury"),
    ("P6 close at any time", "if (block.timestamp < uint256(l.saleStart) + l.saleLength) revert SaleNotOver();", "", "test_P6_nobodyRestartsPausesOrSkipsASale"),
    ("P6 no maxPay", "        if (paid > maxPay) revert MaxPay();\n        uint256 rest", "        uint256 rest", "test_P6_nobodyRestartsPausesOrSkipsASale"),
    ("P7 loss not reported", "if (loss != 0) hub.reportLoss(loss);", "", "test_P7_lossReportedWhenTheLotSellsOutBelowItsDebt"),
    ("P7 sold-out loss stays as debt", "(loss, l.state) = (debt - paid, DONE);", "l.state = DONE;", "test_P7_lossReportedWhenTheLotSellsOutBelowItsDebt"),
    ("P8 no clamp: a lot sells past its debt", "        if (paid >= debt) {\n", "        if (false) {\n", "test_P8_wholeLotAtEightTimesPaysTheDebtAndTheRestGoesBack"),
    ("P8 the rest stays in the spoke", "            if (rest != 0) collateral.safeTransfer(l.borrower, rest);\n", "", "test_P8_wholeLotAtEightTimesPaysTheDebtAndTheRestGoesBack|" + I),
    ("P8 the rest to the Treasury", "if (rest != 0) collateral.safeTransfer(l.borrower, rest);", "if (rest != 0) collateral.safeTransfer(treasury, rest);", "test_P8_wholeLotAtEightTimesPaysTheDebtAndTheRestGoesBack"),
    ("P8 the buyer's shares round up", "uint256 k = Math.mulDiv(debt, l.lotShares, p);", "uint256 k = Math.mulDiv(debt, l.lotShares, p, Math.Rounding.Ceil);", "test_P8_wholeLotAtEightTimesPaysTheDebtAndTheRestGoesBack"),
    ("P8 a dust debt sells zero shares", "if (k < taken) taken = k == 0 ? 1 : k;", "if (k < taken) taken = k;", "test_P8_dustDebtBelowOneSharesPriceGetsOneShare"),
    ("P8 a paid lot stays in sale", "        if (paysOff) {\n            l.state = DONE;", "        if (paysOff) {\n            l.state = SALE;", "test_P8_aPaidLotIsNotLeftForClose"),
    ("P9 lend amount rounds up", "convertToAssets(shares), lendPrice, 1e18);", "convertToAssets(shares), lendPrice, 1e18, Math.Rounding.Ceil);", "testFuzz_P9_debtPerShareNeverRises"),
    ("P9 release rounds up", "sharesOut = Math.mulDiv(shares, amount, debt); // down", "sharesOut = Math.mulDiv(shares, amount, debt, Math.Rounding.Ceil); // down", "testFuzz_P9_debtPerShareNeverRises|" + I),
    ("P9 fee rounds down", "uint256 fee = Math.mulDiv(debt, t.feeBps, 10_000, Math.Rounding.Ceil);\n        if (debt - fee < minOut)", "uint256 fee = Math.mulDiv(debt, t.feeBps, 10_000);\n        if (debt - fee < minOut)", "test_P9_feeRoundsUp"),
    ("P9 dust loans", "            if (rest < l.minDebt) revert TooSmall();\n", "", "test_P9_partialRepayLeavesTheMinimumOrNothing"),
    ("no minimum loan", "if (debt < _limits.minDebt) revert TooSmall();\n        // P4", "// P4", "test_open_refusals"),
    ("no minOut", "if (debt - fee < minOut) revert MinOut();", "", "test_open_refusals"),
    ("(e) the reserve share not paid", "        if (res != 0) {\n", "        if (res != 0 && false) {\n", "test_open_lendsThePriceLessTheFee_andSplitsTheFee"),
    ("gov lowering can raise the price", "        if (p < lendPrice) {\n", "        if (p != lendPrice) {\n", "test_gov_instantTighteningNeverReverts_andNeverLoosens"),
    ("gov lowering leaves the pending raise", "        _clear(SET_LEND_PRICE);\n        if (p < lendPrice)", "        if (p < lendPrice)", "test_gov_aRaiseIsRevalidatedAgainstThePriceInForce"),
    ("gov daily lower leaves SET_LIMITS", "        _clear(SET_LIMITS);\n        if (x < _limits.dailyLimit)", "        if (x < _limits.dailyLimit)", "test_gov_maturedRaiseCannotOutliveALowerOrAPause"),
    ("gov surge lower leaves SET_LIMITS", "        _clear(SET_LIMITS);\n        if (x < _limits.surgeLimit)", "        if (x < _limits.surgeLimit)", "test_gov_maturedRaiseCannotOutliveALowerOrAPause"),
    ("gov pause leaves UNPAUSE", "        _clear(UNPAUSE);\n", "", "test_gov_maturedRaiseCannotOutliveALowerOrAPause"),
    ("gov pause leaves the price raise", "        _clear(UNPAUSE);\n        _clear(SET_LEND_PRICE);\n", "        _clear(UNPAUSE);\n", "test_gov_maturedRaiseCannotOutliveALowerOrAPause"),
    ("gov pause leaves SET_TERMS", "        _clear(SET_TERMS);\n", "", "test_gov_maturedRaiseCannotOutliveALowerOrAPause"),
    ("gov raise without bound", " || uint256(p) * 10_000 > uint256(lendPrice) * MAX_RAISE_BPS) revert", ") revert", "test_gov_raiseIs48h_atMost25PercentOfThePriceAtApply"),
    ("gov SET_LIMITS may lower", "            if (x.dailyLimit < _limits.dailyLimit || x.surgeLimit < _limits.surgeLimit) revert BadConfig();\n", "", "test_gov_boundsOnTermsAndLimits"),
    ("gov UNPAUSE while open", "            if (!paused) revert BadConfig();\n", "", "test_gov_boundsOnTermsAndLimits"),
    ("gov the floor need not be reached", "        if (n == 0 || (uint256(t.startMultipleBps) >> (n > 33 ? 32 : n - 1)) > t.floorBps) revert BadConfig();\n", "", "test_gov_boundsOnTermsAndLimits"),
    ("affirm by anyone", "function affirm(bytes32 h) external onlyGovernor", "function affirm(bytes32 h) external", "test_gov_onlyTheSafe"),
    ("open not guarded", "function open(uint256 shares, uint256 minOut) external nonReentrant", "function open(uint256 shares, uint256 minOut) external", "test_reentrancy_everyFunctionFromEveryTokenMovement"),
    ("repay not guarded", "function repay(uint256 id, uint256 amount) external nonReentrant", "function repay(uint256 id, uint256 amount) external", "test_reentrancy_everyFunctionFromEveryTokenMovement"),
    ("extend not guarded", "function extend(uint256 id, uint256 maxPay) external nonReentrant", "function extend(uint256 id, uint256 maxPay) external", "test_reentrancy_everyFunctionFromEveryTokenMovement"),
    ("take not guarded", "uint256 maxPay) external nonReentrant returns (uint256 taken", "uint256 maxPay) external returns (uint256 taken", "test_reentrancy_everyFunctionFromEveryTokenMovement"),
    ("close not guarded", "function close(uint256 id) external nonReentrant", "function close(uint256 id) external", "test_reentrancy_everyFunctionFromEveryTokenMovement"),
    ("forfeit not guarded", "function forfeit(uint256 id) external nonReentrant", "function forfeit(uint256 id) external", "test_reentrancy_everyFunctionFromEveryTokenMovement"),
    ("close depends on payReserve", "        _end(id, treasury, shares, debt);\n", "        hub.payReserve(0);\n        _end(id, treasury, shares, debt);\n", "test_exitsAgainstAHubThatRefusesEverythingElse"),
    ("take depends on cover", "        hub.burn(paid); // paid >= 1: a lot's debt is never 0 while it is in sale\n", "        hub.burn(paid); // paid >= 1: a lot's debt is never 0 while it is in sale\n        hub.cover(0, 0);\n", "test_exitsAgainstAHubThatRefusesEverythingElse"),
    # Wave-6 swarm audit, panel 4 judge findings.
    ("J0 an extension may bring the forfeit date earlier", "        if (uint256(l.expiry) + l.grace < was) l.grace = uint32(was - l.expiry);\n", "", "test_J0_extendNeverBringsTheForfeitDateEarlier"),
    ("J1 anyone repays in part", "            if (msg.sender != l.borrower) revert NotBorrower();\n            if (rest < l.minDebt) revert TooSmall();", "            if (rest < l.minDebt) revert TooSmall();", "test_J1_strangerCannotRepayInPart_soCannotTakeTheExtensionAway|test_P1_dustRepayInFrontCannotBlockAFullRepay"),
    ("J2 an applied change keeps the affirm", "        affirmedAt = 0;\n", "", "test_J2_aRaiseAppliedAfterTheAffirmLendsNothingUntilReaffirmed|test_J3_aTermsApplyInFrontRevertsTheOpen|test_J4_noSecondExtensionAcrossASetTermsApply"),
    # A review before wave 7 (FixReviewD3FixedAffirm.t.sol): affirm binds the numbers the Safe read.
    ("D3 affirm binds no numbers (before the fix)", "        if (h != configHash()) revert ConfigChanged();\n", "", "test_D3_affirmBindsTheNumbers|testFuzz_D3_lendingOpenOnlyOnAffirmedNumbers"),
    ("D3 the hash leaves out the limits", "keccak256(abi.encode(lendPrice, _terms, _limits))", "keccak256(abi.encode(lendPrice, _terms))", "test_D3_configHashCoversPriceTermsLimits|testFuzz_D3_lendingOpenOnlyOnAffirmedNumbers"),
    ("D3 the hash leaves out the terms", "keccak256(abi.encode(lendPrice, _terms, _limits))", "keccak256(abi.encode(lendPrice, _limits))", "test_D3_configHashCoversPriceTermsLimits|testFuzz_D3_lendingOpenOnlyOnAffirmedNumbers"),
    ("D3 the hash leaves out the lend price (review w7 r1)", "keccak256(abi.encode(lendPrice, _terms, _limits))", "keccak256(abi.encode(_terms, _limits))", "test_D3_configHashCoversPriceTermsLimits|testFuzz_D3_lendingOpenOnlyOnAffirmedNumbers"),
    # the extension rule (FixedLoansDecision14.t.sol): extensions stay open across applies, on the conservative of affirmed / current.
    ("D14 an apply closes extend (before the fix: extend reads affirmedAt)", "        if (lend == 0 || block.timestamp > liveUntil) revert PriceStale();\n", "        if (lend == 0 || block.timestamp > liveUntil) revert PriceStale();\n        _live();\n", "test_R1A_strangerApplyInHerLastWindowNoLongerCostsTheExtension|testFuzz_D14_noApplyClosesAnExtension"),
    ("D14 an apply forgets the last affirm", "        affirmedAt = 0;\n", "        (affirmedAt, _affirmedLast) = (0, 0);\n", "test_R1A_strangerApplyInHerLastWindowNoLongerCostsTheExtension|testFuzz_D14_noApplyClosesAnExtension"),
    ("D14 extensions never go stale", "if (lend == 0 || block.timestamp > liveUntil) revert PriceStale();", "if (lend == 0) revert PriceStale();", "test_P4_staleAffirmStopsOpenAndExtend|test_D14_liveUntilTheLastAffirmPlusItsAffirmEvery"),
    ("D14 liveness reads the current affirmEvery", "liveUntil = uint256(_affirmedLast) + _affirmedEvery;", "liveUntil = uint256(_affirmedLast) + _limits.affirmEvery;", "test_D14_liveUntilTheLastAffirmPlusItsAffirmEvery"),
    ("D14 extension at the current price (an applied raise)", "lend = lendPrice < _affirmedPrice ? lendPrice : _affirmedPrice;", "lend = lendPrice;", "test_D14_priceIsTheLowerOfAffirmedAndCurrent"),
    ("D14 extension at the affirmed price (an instant lower missed)", "lend = lendPrice < _affirmedPrice ? lendPrice : _affirmedPrice;", "lend = _affirmedPrice;", "test_D14_anInstantLowerReachesTheNextExtensionWithoutAnAffirm|test_D14_aPriceOfZeroIsFinalForExtensionsToo"),
    ("D14 the fee is the affirmed one only", "        if (_terms.feeBps > t.feeBps) t.feeBps = _terms.feeBps;\n", "", "test_D14_termsAppliedButNotAffirmed|testFuzz_D14_noApplyClosesAnExtension"),
    ("D14 the fee is the current one", "if (_terms.feeBps > t.feeBps) t.feeBps = _terms.feeBps;", "t.feeBps = _terms.feeBps;", "test_D14_aLowerFeeAppliedIsNotTaken|testFuzz_D14_noApplyClosesAnExtension"),
    ("D14 maxExtensions the affirmed one only", "        if (_terms.maxExtensions < t.maxExtensions) t.maxExtensions = _terms.maxExtensions;\n", "", "test_D14_maxExtensionsIsTheLower|testFuzz_D14_noApplyClosesAnExtension"),
    ("D14 minimum the affirmed one only", "minDebt = _limits.minDebt > _affirmedMinDebt ? _limits.minDebt : _affirmedMinDebt;", "minDebt = _affirmedMinDebt;", "test_D14_minDebtIsTheHigher"),
    ("D14 minimum the current one", "minDebt = _limits.minDebt > _affirmedMinDebt ? _limits.minDebt : _affirmedMinDebt;", "minDebt = _limits.minDebt;", "test_D14_aLowerMinimumAppliedIsNotTaken"),
    ("D14 term, grace and curve from the current terms", "        t = _affirmedTerms;\n", "        t = _terms;\n", "test_D14_termsAppliedButNotAffirmed|test_J4_noSecondExtensionAcrossAnyApply|testFuzz_D14_noApplyClosesAnExtension"),
    ("D14 the window reads the current term", "return _window(_affirmedTerms.term);", "return _window(_terms.term);", "test_J4_noSecondExtensionAcrossAnyApply"),
    ("D14 affirm keeps the old terms", "        _affirmedTerms = _terms;\n", "", "test_P5_extendTakesTheTermsThenInForce|test_R1A_strangerApplyInHerLastWindowNoLongerCostsTheExtension"),
    ("D14 affirm keeps the old price (none at first)", "(_affirmedPrice, _affirmedMinDebt, _affirmedEvery) = (lendPrice, _limits.minDebt, _limits.affirmEvery);", "(_affirmedMinDebt, _affirmedEvery) = (_limits.minDebt, _limits.affirmEvery);", "test_R1A_strangerApplyInHerLastWindowNoLongerCostsTheExtension|test_P5_extendTakesTheTermsThenInForce"),
    ("D14 affirm keeps the old minimum", "(_affirmedPrice, _affirmedMinDebt, _affirmedEvery) = (lendPrice, _limits.minDebt, _limits.affirmEvery);", "(_affirmedPrice, _affirmedEvery) = (lendPrice, _limits.affirmEvery);", "test_D14_aLowerMinimumAppliedIsNotTaken"),
    ("D14 extend ignores the pause", "        if (paused) revert IsPaused();\n        (uint256 liveUntil", "        (uint256 liveUntil", "test_D14_pauseStopsExtensions_anUnpauseAppliedReopensThemOnTheAffirmedNumbers"),
    ("J6 a zero fee is allowed", "t.feeBps == 0 || t.feeBps > 1_000", "t.feeBps > 1_000", "test_J6_zeroFeeTermsAreRefused"),
    # A review before wave 7 (FixReview2FixedFlBatch.t.sol): the FL Safe file is never built across a pending SET_TERMS / SET_LIMITS.
    ("FR2 D3 the FL gate passes everything (before the fix: only SET_LEND_PRICE was checked)", "        return pendingKinds & ((uint256(1) << SET_TERMS) | (uint256(1) << SET_LIMITS));", "        return 0;", "test_FR2D3_matureSetTermsBlocksTheBuild|testFuzz_FR2D3_whatTheGatePassesNoApplyCanRevert", "script/launch/FlGate.sol"),
    ("FR2 D3 the FL gate forgets SET_LIMITS", "(uint256(1) << SET_TERMS) | (uint256(1) << SET_LIMITS)", "(uint256(1) << SET_TERMS)", "test_FR2D3_setLimitsBlocksTheBuild", "script/launch/FlGate.sol"),
]

def run():
    out = subprocess.run(["forge", "test", "--use", "solar", "--no-dynamic-test-linking", "--out", "/tmp/solar-d1fixed-mut", "--cache-path",
                          "/tmp/solar-d1fixed-mut-cache", "--match-path", "{test/*/Fixed*,test/unit/AuditW6Fixed*,test/unit/AuditW6JudgeFixed*,test/unit/FixReviewD3*,test/unit/FixReview2FixedFlBatch*}", "--no-match-path", "test/fork/*", "--json"],
                         capture_output=True, text=True)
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
only = sys.argv[1] if len(sys.argv) > 1 else ""
ROWS = [r for r in ROWS if only in r[0]]
for row in ROWS:
    (label, old, new, want), path = row[:4], (row[4] if len(row) > 4 else F)
    src = open(path).read()
    if src.count(old) != 1:
        print(f"SKIP (pattern count {src.count(old)}): {label}", flush=True)
        continue
    open(path, "w").write(src.replace(old, new))
    try:
        failed = run()
    finally:
        subprocess.run(["git", "checkout", "-q", "--", path])
    if failed is None:
        print(f"DOES NOT COMPILE: {label}", flush=True)
        continue
    hit = [w for w in want.split("|") if w in failed]
    killed += bool(hit)
    print(f"{'KILLED' if hit else 'SURVIVED'}: {label} -> named: {want}; failing: {len(failed)} {sorted(failed)[:6]}", flush=True)
print(f"{killed}/{len(ROWS)} killed")
sys.exit(0 if killed == len(ROWS) else 1)
