# Audit goal item `hub-reserve-low-water`

Area: Hub reserve low-water mark: loosenings that read the reserve (SET_EXOTIC_CAP, RELEASE_RESERVE) judged at apply.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/hub/MinterHub.sol (reserveLow, _proposed, _fell, _validateAtApply, _check, _coverFromReserve, payReserve, repayReserve, restore, _exoticCeiling), src/GovernedByKind.sol (_proposed, _validateAtApply)

## PROPERTIES
P1 A loosening that reads the reserve is judged at apply on the lowest reserve since it was proposed: imdUSD there only around the apply backs nothing, in any order of proposals, cancels, applies, covers. P2 The reserve rises only by payReserve, repayReserve, restore's mint-back (<= covered_s, never on a frozen row) or a transfer in; reserve + totalCovered rises only by payReserve or a transfer in.

## CLAIMS TO CHECK
C1 reserveLow is written ONLY by _proposed (when the first of the two kinds becomes pending) and _fell (by each outflow), read ONLY by _validateAtApply; the cover's burn (_coverFromReserve) and RELEASE_RESERVE's transfer are ALL the reserve's outflows. Find a stale-high mark. C2 A spoke's own mint parked in the reserve from before the propose lifts the exotic ceiling by at most its room. C3 hub.mint never names the hub (BadConfig); a Ledger borrow or bridge claim to the hub is a paid transfer in. C4 SOUNDNESS (this mechanism drew 7 findings (hub reserve / row room, waves 6-7) + 4 defects caught before sending): give ONE invariant that covers every route (reserveLow, reserve, covered_s, the two reserve kinds' applies), or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
README:607 (Reserve low-water mark), README:1058 (the mark quirk), README:1059 (restore is the spoke's word). Earlier: 5937da4b-ddc9-4719-b73c-de2ead491e25, d9aa6add-e480-4950-b01a-ab91f039f97c. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
