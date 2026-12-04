# Audit goal item `house-edge-first-loss`

Area: House edge sleeve first loss in kind; report gates.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/house/backstop/Backstop.sol (coverBadDebt, owedBadDebt, netVested, owedEndedAt, claim window), src/house/Treasury.sol (coverBadDebt), src/house/Ledger.sol (reportLoss, reporting, _report), src/house/Liquidator.sol

## PROPERTIES
P1 The in-kind first loss is never skipped while a HELD token's type is priced: a refusal (a pushed proof or a rally past skew) makes the report wait (FirstLossOwed); the liquidation always settles. P2 Once per loss, whoever acts first: edge bad debt leaves only by Ledger.cover and reportLoss; in kind only while reporting(); no bad debt booked while reporting(). P3 No depositor withdraws while edge bad debt is booked.

## CLAIMS TO CHECK
C1 A held token with no price or unsendable (a send starved by the caller's gas) is skipped, never owed again: show pusher + prover (or a report held until a leg is stale) reach it. C2 One waiting token blocks in-kind pay from all other held tokens; re-pushes prolong it: bound it. C3 A zero-loss report no longer extends a claim window: find another call that does. C4 netVested / owedBadDebt net the FULL booked bad debt: a conversion during an unreported loss prices nav low by at most the interest the report cancels. C5 Report flag written only by reportLoss; nested reports keep the outer flag. C6 SOUNDNESS (4 findings + FR1; asked twice, answered 'no' twice): give the smallest replacement design of the in-kind leg that holds P1-P3, with one invariant for it.

## KNOWN (as written not a finding; worse than written is one)
README:729 (in-kind first loss can wait), README:738 (unpriced or unsendable tokens), README:1078 (skipped tokens). Earlier: ad4f75ab-8d61-4951-bc65-214951e52ac1, 4d56c477-4266-4883-bf12-a7783bc8b0c8. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
