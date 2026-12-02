"""Mutation check for the lender's property tests: each row applies ONE textual change to a contract, runs the lender
suites under Solar, and requires the named test to fail. Restores the file after each row (git checkout).
Run from the repo root: python3 -I test/fixtures/morpho-lender/mutants.py"""
import json, subprocess, sys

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
    ("L2 any oracle", L, "o.VERSION() != 1 || o.token() != p.collateralToken ||", "o.VERSION() != 1 ||", "test_L2_approveRefusesEveryBadMarket"),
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
    ("seeder dead deposit to the caller", S, "morpho.supply(p, deadSupply, 0, DEAD, \"\");", "morpho.supply(p, deadSupply, 0, msg.sender, \"\");", "test_seeder_deadDepositAndDeadBorrow"),
    ("liquidator: anyone liquidates", Q, "if (msg.sender != operator) revert NotOperator();\n        if (checkpointRound", "if (checkpointRound", "test_liquidator_onlyOperator_outputsOnlyOperatorAndTreasury"),
    ("liquidator: standing allowance", Q, "imdUSD.forceApprove(address(morpho), 0);", "", "test_L4_ourLiquidatorReportsInTheSameTransaction"),
]

def run():
    out = subprocess.run(["forge", "test", "--use", "solar", "--no-dynamic-test-linking", "--out", "/tmp/solar-d1lend-mut", "--cache-path",
                          "/tmp/solar-d1lend-mut-cache", "--match-path", "test/*/*Lender*", "--json"],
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
    hit = [w for w in want.split("|") if w in failed] or (["setUp"] if "setUp" in failed else [])
    status = "KILLED" if hit else "SURVIVED"
    killed += bool(hit)
    print(f"{status}: {label} -> named: {want}; failing: {sorted(failed)}")
print(f"{killed}/{len(ROWS)} killed")
sys.exit(0 if killed == len(ROWS) else 1)
