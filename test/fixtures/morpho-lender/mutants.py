"""Mutation check for the lender's property tests: each row applies ONE textual change to a contract, runs the lender
suites under Solar, and requires the named test to fail. Restores the file after each row (git checkout). An internal review: runs through test/fixtures/mutlib.py (a harness error is an ERROR, exit 1,
never a kill; every row names the test that must fail).
Run from the repo root: python3 -I test/fixtures/morpho-lender/mutants.py"""
import os, sys

L = "src/morpho/MorphoLender.sol"
M = "src/morpho/MorphoMath.sol"
Q = "src/morpho/StockLiquidator.sol"
S = "src/morpho/StockMarketSeeder.sol"
ROWS = [
    ("L1 no cap check", L, "if (p > r.cap) revert OverCap(); // L1", "", "test_L1_capBoundsEverySupply"),
    ("L1 cap check off by 1e18", L, "if (p > r.cap) revert OverCap(); // L1", "if (p > uint256(r.cap) + 1e18) revert OverCap();", "testFuzz_L1_principalNeverAboveCap"),
    ("L1 lowerCap can raise", L, "if (cap < r.cap) {\n            r.cap = cap;", "if (cap != r.cap) {\n            r.cap = cap;", "test_gov_raiseNeeds48h_lowerIsInstant_andAStrangerCannotUndoIt"),
    ("L1 lower leaves the pending raise", L, "_clear(uint8(RAISE_CAP + index));", "", "test_gov_raiseNeeds48h_lowerIsInstant_andAStrangerCannotUndoIt"),
    ("L2 any loan token", L, "if (p.loanToken != address(token) || p.irm", "if (p.irm", "test_L2_approveRefusesEveryBadMarket"),
    ("L2 no dead legs check", L, "morpho.position(id, DEAD).supplyShares < MIN_DEAD_SHARES || m.totalBorrowAssets < MIN_DEAD_BORROW", "false", "test_L2_approveRefusesEveryBadMarket"),
    ("L2 any oracle", L, "o.VERSION() != 2 || o.token() != p.collateralToken ||", "o.VERSION() != 2 ||", "test_L2_approveRefusesEveryBadMarket"),
    ("L2 standing allowance", L, "token.approve(address(morpho), amount);", "token.approve(address(morpho), type(uint256).max);", "test_L2_suppliesOnlyStoredParams_holdsNothing_allowancesSpent"),
    ("L2 anyone supplies", L, "function supply(uint256 index, uint256 amount) external onlyOps nonReentrant", "function supply(uint256 index, uint256 amount) external nonReentrant", "test_L2_onlyAllocatorOrSafeMovesMoney"),
    ("L2 revoke leaves the pending allocator", L, "_clear(SET_ALLOCATOR);", "", "test_gov_allocatorChangeIs48h"),
    ("L3 pull takes nothing", L, "return p > r.cap ? _exit(index, r, p - r.cap) : 0;", "return 0;", "test_L3_pullByAnyone_inEveryHubAndOracleState"),
    ("L3 exit ignores idle", L, "if (t > idle) t = idle;", "", "test_L3_pullByAnyone_inEveryHubAndOracleState"),
    ("L3 exit keeps principal", L, "r.principal = uint128(pr - t);", "", "test_L3_withdrawToZeroByAllocator_andPullNeedsAnExcess"),
    ("L4 settle does not report", L, "        if (v < pr) {\n            _report(index, r, pr - v);\n        } else if (v > pr) {", "        if (v < pr) {} else if (v > pr) {", "test_L4_thirdPartyBadDebtReportedAtTheNextSettle"),
    ("L4 no true-up after own calls", L, "        (,, uint256 v) = _read(r.params);\n        uint256 pr = r.principal;\n        if (v < pr) _report(index, r, pr - v);", "", "test_L4_roundingDustIsReportedThenHealedByInterest"),
    ("L4 harvest keeps too few shares", L, "uint256 keep = pr.toSharesUp(", "uint256 keep = pr.toSharesDown(", "testFuzz_I1toI6_everyActorAnyOrder"),
    ("L4 our liquidator does not settle", Q, "try lender.settle(n - 1) {", "try lender.claimOf(n - 1) {", "test_L4_ourLiquidatorReportsInTheSameTransaction"),
    ("L4 assets() without accrual", L, "Market memory m = MorphoMath.accrued(r.params, morpho.market(id));", "Market memory m = morpho.market(id);", "testFuzz_L4_assetsExactBeforeAccrual"),
    ("L4 accrual math loses the third term", M, "return first + second + third;", "return first + second;", "testFuzz_L4_assetsExactBeforeAccrual"),
    ("L4 accrual ignores the fee", M, "if (m.fee != 0) {", "if (false) {", "testFuzz_L4_assetsExactBeforeAccrual"),
    ("L5/L6 interest minted to the Treasury", L, "if (rest != 0) token.transfer(treasury, rest);", "if (rest != 0) hub.mint(treasury, rest);", "test_L6_interestNeverMints"),
    ("L6 harvest does not cover the spoke's loss", L, "        if (owed != 0) {\n            covered = hub.restore", "        if (false) {\n            covered = hub.restore", "test_L4_roundingDustIsReportedThenHealedByInterest"),
    ("P6 assets() counts a donation", L, "            a += claimOf(i);\n        }\n    }", "            a += claimOf(i);\n        }\n        a += token.balanceOf(address(this));\n    }", "test_P6_aDonationDoesNotHideAnUnreportedLoss"),
    ("D1 covered never restored by interest", L, "covered = hub.restore(owed < got ? owed : got);", "covered = 0;", "test_L4_reserveCoveredLoss_restoredByInterest_coveredBackToZero"),
    ("D1 restored but not burned", L, "            hub.burn(covered);\n", "", "test_L4_reserveCoveredLoss_restoredByInterest_coveredBackToZero"),
    ("D8 bootstrap share 20%", L, "uint256 public constant BOOTSTRAP_SHARE = 5_000;", "uint256 public constant BOOTSTRAP_SHARE = 2_000;", "test_D8_reserveShare"),
    ("D8 hub floor ignored", L, "if (h > bps) bps = h;", "", "test_D8_reserveShare"),
    ("seeder dead deposit to the caller", S, "morpho.supply(p, deadSupply, 0, DEAD, \"\");", "morpho.supply(p, deadSupply, 0, msg.sender, \"\");", "test_seeder_deadDepositAndDeadBorrow|test_seederDeadDepositIsOwnedByDeadNotTheCaller"),
    ("liquidator: anyone liquidates", Q, "if (msg.sender != operator) revert NotOperator();\n        if (repaidShares", "if (repaidShares", "test_liquidator_onlyOperator_outputsOnlyOperatorAndTreasury"),
    ("liquidator: standing allowance", Q, "imdUSD.forceApprove(address(morpho), 0);", "", "test_L4_ourLiquidatorReportsInTheSameTransaction"),
    # Wave-7 panel 4 judge (AuditW7JudgeLender.t.sol, AuditW7JudgeLenderNew.t.sol).
    ("W7 M1 repaidShares mode forwarded", Q, "if (repaidShares != 0) revert SharesMode();",
     "if (repaidShares != 0) { imdUSD.forceApprove(address(morpho), maxRepaid); (seized, repaid) = morpho.liquidate(p, borrower, 0, repaidShares, \"\"); imdUSD.forceApprove(address(morpho), 0); return (seized, repaid); }",
     "test_M1_repaidSharesModeNeverPaysAboveTheOperatorsPrice|test_M1_sharesModeIsRefused"),
    ("W7 L7 the seize is the calldata amount", Q, "uint256 seize = seizedAssets < have ? seizedAssets : have;", "uint256 seize = seizedAssets; have;", "test_L7_dustLiquidationInFrontDoesNotBlockTheFullSeize"),
    ("W7 L7 the allowance is not cut with the seize", Q, "uint256 allowed = seize == seizedAssets ? maxRepaid : Math.mulDiv(maxRepaid, seize, seizedAssets);", "uint256 allowed = maxRepaid;", "test_L7_partialFrontRunAtAHigherPriceIsRefused|testFuzz_M1L7_priceBoundHoldsAfterAnyFrontRun"),
    ("W7 L7 nothing left still calls Morpho", Q, "if (seize == 0) revert NothingToSeize();", "", "test_L7_nothingLeftIsRefused"),
    ("W7 D a starved settle is skipped", Q, "if (gasleft() < g / 32) revert SettleGasShort();", "", "test_D_everySuccessfulLiquidationRanTheSettle"),
    ("W7 L3 the harvest takes the idle exits are owed", L, "            idle = idle > owed ? idle - owed : 0;\n", "", "test_L3_pullTakesPrincipalBeforeInterest|test_L3_withdrawTakesPrincipalBeforeInterest"),
    ("W7 L3 a bare settle owes nothing to pull", L, "uint256 owed = pr > r.cap ? pr - r.cap : 0;", "uint256 owed = 0;", "test_L3_strangerSettleInFrontOfPull|test_L3_pullTakesPrincipalBeforeInterest"),
    ("W7 L3 withdraw owes nothing to its own exit", L, "        _settle(index, r, amount);", "        _settle(index, r, 0);", "test_L3_withdrawTakesPrincipalBeforeInterest"),
    # An internal review (AuditS12LenderOperatorKey.t.sol, AuditS12LenderApprove.t.sol).
    ("S12 liquidate on any market", Q, "if (n == 0) revert NotOurMarket();", "", "test_stolenOperatorKeyCannotSpendTheFloatOnAForeignMarket"),
    ("S12 take any token", Q, " || !_collateral(address(t))", "", "test_stolenOperatorKeyCannotTakeTheFloat"),
    ("S12 take imdUSD as a collateral", Q, "address(t) == address(imdUSD) || ", "", "test_takeRefusesImdUSDEvenAsAnApprovedCollateral"),
    # goal audit 2 SO-2: APPROVE binds the oracle's Pulse; the constructor pairs a stock lender with a Pulse
    ("SO-2 any oracle Pulse", L, " || o.pulse() != pulse", "", "test_SO2_approveRefusesAStockOracleWithoutThePulse"),
    ("SO-2 any oracle Pulse (propose + apply fuzz)", L, " || o.pulse() != pulse", "", "testFuzz_SO2_listedOnlyWithTheLendersPulse"),
    ("SO-2 a stock lender without a Pulse", L, "\n                || (calendar_ == address(0)) != (pulse_ == address(0))", "", "testFuzz_SO2_constructorPairsCalendarAndPulse"),
    ("S12 any oracle governor", L, "o.governor() != governor || ", "", "test_approveBindsGovernorCalendarAndTheJumpRule"),
    ("S12 any calendar", L, " || o.calendar() != calendar", "", "test_approveBindsGovernorCalendarAndTheJumpRule"),
    ("S12 no JUMP rule", L, "if (p.lltv * lif / 1e18 * 1e4 >= (1e4 - o.JUMP()) * 1e18) revert BadMarket();", "", "test_approveBindsGovernorCalendarAndTheJumpRule|testFuzz_jumpRuleIsTheExactBound"),
    ("GLP-4 refuse leaves a pending APPROVE", L, "            if (Id.unwrap(_id(p)) == Id.unwrap(id)) _clear(APPROVE);", "            if (Id.unwrap(_id(p)) == Id.unwrap(id)) {}", "testFuzz_GLP4_refuseIsOrderIndependent"),
    ("GLP-4 refuse leaves a listed row's cap", L, "                _rows[i - 1].cap = 0;\n", "", "testFuzz_GLP4_refuseIsOrderIndependent"),
    ("GLP-4 refuse leaves the pending raise", L, "            _clear(uint8(RAISE_CAP + i - 1));\n", "", "test_GLP4_refuseDropsTheRaiseAndIgnoresUnknownIds"),
    ("GLP-4 refuse by anyone", L, "    function refuse(Id id) external onlyGovernor {", "    function refuse(Id id) external {", "test_GLP4_refuseDropsTheRaiseAndIgnoresUnknownIds"),
    ("W7 L3 interest is never harvested (liveness)", L, "            idle = idle > owed ? idle - owed : 0;", "            idle = 0; owed;", "test_L3_interestBeyondTheOwedIdleIsStillHarvested"),
]

LENDER_MATCH = "test/*/*Lender*"
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import mutlib  # the shared runner: a harness error is an ERROR (exit 1), never a kill; killed = a named test failed
mutlib.main("morpho-lender", ROWS, sys.argv[1:], mutlib.solar(LENDER_MATCH, "solar-d1lend-mut"))
