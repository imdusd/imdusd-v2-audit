# Audit goal item `house-ledger-spoke`

Area: IMD house (Ethereum) as a hub spoke: sIMD and seat loans, non-redeemable; lift.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/house/Ledger.sol (cover, retire, reportLoss, _report, collectable, _burnAgainst, lift), src/house/LedgerBase.sol (_mintInterest, bookedEdge, bookedTreasury, _collect, _checkBrake), src/house/LedgerSettlement.sol (lift), src/house/Join.sol, src/house/Treasury.sol, src/house/PositionNFT.sol, src/house/ParametersBase.sol + src/house/ParametersRules.sol (kinds)

## PROPERTIES
P1 The house mints only by a borrow through hub.mint and books interest (never minted); at rest sum debt + sum badDebt + reserveBacked == the house's hub outstanding (usedOf(row) - lossOf(house).bad) + bookedEdge + bookedTreasury; no burn it attempts exceeds outstanding. P2 At cap 0, frozen, braked: a borrower repays and withdraws; a liquidation settles; anyone covers; none needs hub.mint. P3 Non-redeemable: collateral leaves only by its owner or by liquidating an unhealthy position. Kinds 3, 6 and 7 are retired and 4, 14 and 19 refused as not-house, alone and in a BATCH. P4 The house lends nothing new while it owes the hub anything or holds unreported bad debt. P5 lift(id) (anyone) raises a position's rate to its type's floor: it adds no debt and changes no health.

## CLAIMS TO CHECK
C1 ALL house entry points that call hub.mint / hub.burn; no other. C2 The house is no token minter or bridge setter; it moves core state only through hub.unbacked(), exoticUnbacked(), the reserve it pays and spends, and total supply. C3 House Ledger and LedgerSettlement share one layout. C4 sIMD's one-block hold travels with payouts: show a liquidation or repay that reverts because of it. C5 A cover or retire above collectable() cancels booked interest (never taken from the payer): show a payer charged for it or the identity off after it.

## KNOWN (as written not a finding; worse than written is one)
README:739 (sIMD's hold travels), README:741 (deployer one-shot power), README:1076 (1 wei of sIMD), README:1082 (house liquidation pay vs gas). Earlier: ad4f75ab-8d61-4951-bc65-214951e52ac1, 4d56c477-4266-4883-bf12-a7783bc8b0c8. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
