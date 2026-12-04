# Audit goal item `core-backstop-sleeve`

Area: Core Backstop sleeve (deposits, withdrawals, nav, conversions, the standing bid, Backstop.retire) and the Treasury's retireReserve.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/backstop/Backstop.sol, src/backstop/PricerOracle.sol, src/Treasury.sol (retireReserve, coverBadDebt, payNote), src/Ledger.sol (retire, cover), src/Liquidator.sol (standingBid)

## PROPERTIES
P1 A depositor withdraws at nav; no deposit, withdraw or conversion moves nav measurably in its own favour (first depositor, donation, rounding). P2 Treasury.retireReserve (governor only) burns at most min(amount, Treasury imdUSD - notes outstanding, reserveBacked) against reserveBacked (through Ledger.retire) and never while core bad debt is booked. P3 Every oracle read in the sleeve fails closed: an unpriced token is never valued above 0 nor bought below its low. P4 A bid closes whole or leaves no trace.

## CLAIMS TO CHECK
C1 ALL oracle reads in the core Backstop: retire, nav, closeBid, _clearRetired, _convert, _stillRetired. No other. C2 No stranger's call between governor acts can make retireReserve burn the cover a same-block liquidation needs, or burn a note holder's face; Backstop.retire(token, on) (RETIRE_SLEEVE_TOKEN) refuses while the token has any price (high != 0). C3 A sleeve depositor timing flows around a liquidation cannot take more than its share of the discount. C4 An issuer blocklisting the sleeve blocks only that token's leg (unsent, claim), never liquidation. C5 SOUNDNESS (this mechanism drew 3 findings (retireReserve, waves 1-3)): give ONE invariant that covers every route that spends the Treasury's imdUSD (coverBadDebt, retireReserve, payNote), or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
README:1153 (value in an empty sleeve), README:1195 (MAX_RATE stop), README:1205 (retire residual), README:1256 (a 3-word RETIRE_SLEEVE_TOKEN payload), README:1267 (conversion moment), README:1322 (10 tokens). Earlier: 5937da4b-ddc9-4719-b73c-de2ead491e25, d9aa6add-e480-4950-b01a-ab91f039f97c. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
