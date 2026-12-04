# Audit goal item `house-seats`

Area: Seats: SeatJoin auction, SeatAccount, SeatFeed, claim allowlist (the denylist fix).

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/house/seats/SeatJoin.sol (auction, take, claimAllowed), src/house/seats/SeatAccount.sol (SEND_GAS, claims), src/house/feeds/SeatFeed.sol

## PROPERTIES
P1 A seat leaves its account only by its owner or the join's auction of an unhealthy loan. P2 The auction clock runs only while a take can settle (legs fresh, price > 0). P3 Claims routed through a seat cannot be redirected by a denylisted or hostile caller. P4 SeatAccount.SEND_GAS covers the send under Glamsterdam pricing; a starved send cannot lose the claim.

## CLAIMS TO CHECK
C1 The claim rule fix (SET_SEAT_CLAIM, claimAllowed; W3) was never re-audited: read it line by line. C2 Known: a borrower can swap the pledged seat for another in the auction block and take delivers whichever seats remain (median price, no trait premium): show a swap that makes take deliver fewer seats or none. C3 SeatFeed prices from the sale median + spot as frozen: a wash sale cannot move the median past its cap. C4 A seat with a pending claim cannot be auctioned so the claim reaches the buyer. C5 SOUNDNESS (this mechanism drew 5 findings (seat / auction clock) and the claim denylist 2): give ONE invariant that covers every route that starts, stops or settles an auction, or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
README:1260 (seat swap during an auction), README:1313 (the seat auction clock). Earlier: ff9ebb9d-f675-492e-84e4-32cf85c0375a, ad4f75ab-8d61-4951-bc65-214951e52ac1. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
