# Audit goal item `fixed-extensions`

Area: Fixed loans: expiry, grace, extensions, repayment.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/spokes/FixedLoans.sol (extend, extendTerms, extendWindow, _window, repay, open, _apply, _copyTerms)

## PROPERTIES
P1 No extension brings a loan's forfeit date (expiry + grace) earlier, across any SET_TERMS anyone applies at any moment. P2 Anyone repays a loan in full until forfeit; only its borrower repays in part; no stranger's payment takes her extension, no apply closes it, none reverts her repayment. P3 At most one extension per window per set of affirmed numbers, only in the last min(3 days, term / 4) before expiry; across an affirm of a widened term, see C3.

## CLAIMS TO CHECK
C1 expiry, grace written only by open and extend; kept grace never above the old. C2 ALL that move a loan's debt or shares: repay (full: anyone; part: borrower), extend, take, close. C3 After a widened term is affirmed, a loan in the new window may extend once more, both in ONE tx via the signed affirm: bound it. C4 extend reads ONLY paused, the loan, the vault rate, hub.reserveShare, extendTerms (never affirmedAt); no rule-abiding apply closes an extension or loosens it past both sets. C5 SOUNDNESS (this mechanism drew 4 findings (affirm / extension numbers, waves 6-7)): give ONE invariant that covers every route that opens or extends a loan, or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
README:706 (extensions while an affirm is pending), README:720 (one more extension after a widened term), README:724 (partial repayment). Earlier: 157d860f-dc22-4fa5-9ce4-a1683d3da28c, 4d56c477-4266-4883-bf12-a7783bc8b0c8. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
