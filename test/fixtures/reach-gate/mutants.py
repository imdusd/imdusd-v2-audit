"""Reach-gate regression (an internal review): every gated campaign must FAIL when its walk never reaches a gated
path. Each row zeroes ONE gated success counter in a campaign's afterInvariant() (what a campaign that never lands that
action reports) and requires the campaign to fail; forge keys a contract's whole campaign under one invariant name, which is
the named test. 14 rows: hub 2, fixed loans 5, seats 2, lender 2, core 3. Logged-only counters (fixed gateWarp, lender
liqBadDebt / bandMoves, core redeem / liquidate / noteWarp) have no row.
Runs through test/fixtures/mutlib.py (a harness error is an ERROR, exit 1, never a kill).

    python3 -I test/fixtures/reach-gate/mutants.py [label filter]      (from the repo root; Solar, about 15 s a row)"""
import os, sys

H = "test/invariant/HubInvariants.t.sol"
F = "test/invariant/FixedInvariants.t.sol"
S = "test/house/invariant/SeatInvariants.t.sol"
L = "test/invariant/LenderInvariants.t.sol"
C = "test/invariant/Invariants.t.sol"
FI = "invariant_I1toI7_noPropertyBrokenByAnyAction"
FIXED = "for (uint256 i; i < 6; ++i) (names[i], counts[i]) = (n[i], h.ok(k[i]));"
ROWS = [
    ("hub releaseCovered never reached", H, '("releaseCovered", h.okReleaseCovered())', '("releaseCovered", 0)', "invariant_I1_rowsAndSums"),
    ("hub report never reached", H, '("report", h.okReport())', '("report", 0)', "invariant_I1_rowsAndSums"),
    ("fixed extend never reached", F, FIXED, FIXED.replace("h.ok(k[i])", "i == 0 ? 0 : h.ok(k[i])"), FI),
    ("fixed forfeit never reached", F, FIXED, FIXED.replace("h.ok(k[i])", "i == 1 ? 0 : h.ok(k[i])"), FI),
    ("fixed takePart never reached", F, FIXED, FIXED.replace("h.ok(k[i])", "i == 2 ? 0 : h.ok(k[i])"), FI),
    ("fixed takeAll never reached", F, FIXED, FIXED.replace("h.ok(k[i])", "i == 3 ? 0 : h.ok(k[i])"), FI),
    ("fixed close never reached", F, FIXED, FIXED.replace("h.ok(k[i])", "i == 4 ? 0 : h.ok(k[i])"), FI),
    ("seat liquidate never reached", S, '("liquidate", handler.ok_open())', '("liquidate", 0)', "invariant_seatCustody"),
    ("seat take never reached", S, '("take", handler.ok_take())', '("take", 0)', "invariant_seatCustody"),
    ("lender liqNoBadDebt never reached", L, '("liqNoBadDebt", h.okLiqNoBad())', '("liqNoBadDebt", 0)', "invariant_I1toI6_noPropertyBrokenByAnyAction"),
    ("lender ourLiquidation never reached", L, '("ourLiquidation", h.okOurLiq())', '("ourLiquidation", 0)', "invariant_I1toI6_noPropertyBrokenByAnyAction"),
    ("core harvestCredit never reached", C, '("harvestCredit", handler.ok_harvestCredit())', '("harvestCredit", 0)', "invariant_custody"),
    ("core harvest never reached", C, '("harvest", handler.ok_harvest())', '("harvest", 0)', "invariant_custody"),
    ("core redeemNote never reached", C, '("redeemNote", handler.ok_redeemNote())', '("redeemNote", 0)', "invariant_custody"),
]

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import mutlib

MATCH = "{" + ",".join([H, F, S, L, C]) + "}"
mutlib.main("reach-gate", ROWS, sys.argv[1:], mutlib.solar(MATCH, "solar-d1reach-mut", ["--match-test", "^invariant"]))
