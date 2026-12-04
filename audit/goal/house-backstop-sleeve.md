# Audit goal item `house-backstop-sleeve`

Area: House Backstop sleeve operations (deposits, withdrawals, retire, nav, conversions, closeBid) and the house Treasury's retireReserve.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/house/backstop/Backstop.sol, src/house/backstop/PricerOracle.sol, src/house/Treasury.sol (retireReserve, coverBadDebt), src/house/Ledger.sol (retire, cover), src/house/Pricer.sol, script/house/deploy/StageHouse.sol + StageGenesis.sol (the edge sleeve's wiring)

## PROPERTIES
P1 A depositor withdraws at nav; no deposit, withdraw or conversion moves nav in its own favour (first depositor, donation, rounding, flash). P2 Every oracle read fails closed; an unpriced token is valued 0 and never sold below its low. P3 A liquidation's bid settles whole or leaves no trace.

## CLAIMS TO CHECK
C1 ALL oracle reads in the house Backstop: retire, nav, closeBid, coverBadDebt, sell, _clearRetired, _convert, _stillRetired. No other. C2 Listing rule: the edge sleeve lists only tokens whose transfer calls nobody (sIMD): show reentrancy without one. C3 house Treasury.retireReserve (governor only, src/house/Treasury.sol:155) burns at most min(amount, Treasury imdUSD - notes outstanding) against reserveBacked, never while house bad debt is booked; Backstop.retire(token, on) refuses while the token has any price: show a stranger's call that makes either burn cover a same-block liquidation needs. C4 A depositor timing flows around a liquidation takes no more than its share. C5 Backstop.sell is unreachable on day 1 (the edge sleeve is wired with no seller: the Allocator is not deployed): show a call that reaches it.

## KNOWN (as written not a finding; worse than written is one)
README:746 (edge listing rule), README:1085 (listing rule), README:1153 (value in an empty sleeve), README:1201 (booked loss above the room), README:1205 (retire residual). Earlier: ad4f75ab-8d61-4951-bc65-214951e52ac1, 4d56c477-4266-4883-bf12-a7783bc8b0c8. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
