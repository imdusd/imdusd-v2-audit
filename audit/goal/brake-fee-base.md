# Audit goal item `brake-fee-base`

Area: Core brake and redemption fee base: feeBase, _noteStart, _checkBrake.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/ImdUSD.sol (_update, _noteStart, feeBase, circulating, FEE_BASE_WINDOW), src/LedgerBase.sol (_checkBrake, _mintInterest), src/Redeemer.sol (_fee, redeem), src/Migrator.sol (toV1, toV2), src/bridge/ImdBridge.sol (send / claim / lzReceive as burns and mints)

## PROPERTIES
feeBase = min(circulating(), lowest supply at the START of a minting or burning tx in the current or previous 1 h bucket, supply at the bucket's start). P1 Down: outside the record-0 window, supply minted in the current bucket never counts in feeBase before it stood across a bucket boundary, by any mint route, with a fall in the bucket (a refill included). P2 Up: a burn and re-mint in ONE tx leaves no trace. P3 Liveness: repay, deposit, liquidation, redemption never brake; a borrow is refused only while the brake's reading (_checkBrake: core bad debt less Treasury imdUSD, plus hub.unbacked() less min(exoticMargin, exoticUnbacked())) exceeds unbackedBrake x feeBase(); Ledger.unbacked() applies no margin.

## CLAIMS TO CHECK
C1 _lows is written only by _noteStart (once per tx, at its first mint or burn), read only by feeBase. C2 Known: a round trip split over TWO txs lowers feeBase for 1-2 h (cost: one upfront fee, or the module's fees); find a cheaper grief. C3 Fee-free round trips: Migrator toV1 -> toV2 (<= outstanding), bridge send -> claim at feeBps 0 (<= outbound room): bound the fee / brake effect beyond README:620. C4 A record of 0 reads as none: the first 1-2 h of each chain (seed 0). C5 The savers' share divides by circulating(): a flash mint or round trip cannot skim it. C6 SOUNDNESS (this mechanism drew 6 judged findings + 2 fix-review defects (waves 3-7)): give ONE invariant that covers every route that moves supply (mint, burn, flash, bridge, Migrator), or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
README:620 (Brake and fee base), README:632 (Savings uptake). Earlier: f3a96d58-3fc2-418b-b2e9-cd72c50fd656, 5937da4b-ddc9-4719-b73c-de2ead491e25, d9aa6add-e480-4950-b01a-ab91f039f97c. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
