# Audit goal item `fixed-forfeit-take`

Area: Fixed loans: forfeiture, take, close, the collateral lot sale (only to the debt).

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/spokes/FixedLoans.sol (forfeit, take, _quoteTake, quoteTake, close, _end, _lotPrice, MIN_REST_BPS), src/hub/MinterHub.sol (burn, reportLoss)

## PROPERTIES
P1 A lot brings at most its debt: a take whose price reaches the debt left pays exactly that debt, every share not needed returns to the borrower in that transaction, and the loan is DONE. P2 forfeit only after expiry + grace; no take before forfeit, no close before the sale ends; close (anyone) sends the unsold shares to the Treasury and reports the WHOLE unpaid debt as the hub loss, in that transaction, once. P3 A lot's price per share is a function of time only (fixed at forfeit): a partial take never changes what the next buyer pays per share. P4 Sum of open-loan and lot debts == this spoke's hub outstanding at all times; quoteTake equals what take charges (the 10% rest rule aside).

## CLAIMS TO CHECK
C1 close reports the whole unpaid debt as the hub loss while the Treasury keeps the unsold shares (operator duty, README:1095: the Safe sells them and repays the reserve): bound what the hub reserve pays above the lot's value, and show any path where the reserve's payment is not repaid by those shares. C2 MIN_REST_BPS 10%: a 1-share take in front reverts a partial take sized to the 10% rest (TooSmall; take-all always runs): show worse than gas grief. C3 A stranger's full repay in the forfeit block vs a take: exactly one lands, no double count. C4 forfeit, take and close read neither affirmedAt nor any hub state except burn and reportLoss: no cap, freeze, loss or mark blocks them.

## KNOWN (as written not a finding; worse than written is one)
README:725 (1-share take; lot price precision), README:1092 (the borrower may buy her own lot), README:1095 (operator duty). Earlier: 157d860f-dc22-4fa5-9ce4-a1683d3da28c, 4d56c477-4266-4883-bf12-a7783bc8b0c8. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
