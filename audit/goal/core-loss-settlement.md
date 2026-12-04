# Audit goal item `core-loss-settlement`

Area: Core loss path and Treasury custody: bad debt booking, Treasury cover, held Treasury collateral (owedToTreasury, payOwed), fee notes.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/LedgerSettlement.sol (payOwed, liquidatePosition shortfall), src/LedgerBase.sol (_toTreasury, owedToTreasury, _harvest), src/Ledger.sol (cover, payOwed entry), src/Treasury.sol (coverBadDebt, retireReserve, payNote, _apply: the 48 h payout, wireNotes), src/Liquidator.sol (_cover), src/peg/FeeNotes.sol (redeem)

## PROPERTIES
P1 A liquidation books as bad debt only the debt its collateral cannot cover, the same on the sleeve and caller paths (the sleeve is a buyer, not a loss absorber); the Treasury's imdUSD covers it in the same transaction (best effort, _cover), the rest stays as core bad debt read by the brake; whoever acts first, no loss is paid twice nor skipped. P2 Anyone covers bad debt with imdUSD; covering never mints. P3 Treasury assets leave only by cover, retireReserve (governor), payNote (FeeNotes, never while bad debt is booked) and the 48 h payout; no stranger reaches them. P4 Collateral owed to the Treasury (a cut, fee or harvest share the token would not send there) stays in its Join: each Join holds sum position collateral + owedToTreasury; owed falls only by payOwed: by anyone, ALL of it to the immutable Treasury; by the Treasury's 48 h payout (asset = the Join), amount to the address the Safe named.

## CLAIMS TO CHECK
C1 ALL writes of core badDebt: liquidatePosition's shortfall (+), Ledger.cover (-); no other. C2 The brake's 'core bad debt - Treasury imdUSD' reads the same Treasury balance cover spends: show a donation or withdrawal that lifts the brake while debt stands. C3 A liquidation whose sleeve leg fails mid-way books exactly the shortfall. C4 ALL writes of owedToTreasury: _toTreasury (redemption fee, liquidation cut, marker fallback, harvest) and payOwed; no other. Show payOwed paying to a stranger, paying more than owed (ExcessRepayment), or a Treasury _apply that reads a token as a Join or a Join as a token. C5 The payout reads owedToTreasury by a raw staticcall: an unwired Treasury or a stand-in Ledger reads 'not owed'; show a payload that both transfers and pays owed. C6 Known: the core Treasury.wireNotes has no 'refused once the Ledger is wired' guard (the core wires the Ledger before the notes); show a reachable use of it after genesis on a day-1 config.

## KNOWN (as written not a finding; worse than written is one)
README:844 (Treasury blocklist), README:857 (core wireNotes). Earlier: 5937da4b-ddc9-4719-b73c-de2ead491e25, d9aa6add-e480-4950-b01a-ab91f039f97c. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
