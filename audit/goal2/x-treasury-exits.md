# Audit goal 2 sheet `x-treasury-exits`

Shared state: each Treasury's imdUSD balance and the collateral owed to it in Joins. Side A: the Treasury's exits (cover, retire, payNote, the timelocked payout, payOwed). Side B: every payer into the Treasury (interest, fees, Treasury cuts, harvest takes, bridge fees, first loss in kind) and every reader of its balance (brake, unbacked, FeeNotes, cover).

Items on this sheet: x-treasury-exits. Read the goal's objective for the commit, method, threat model and output; your
item's brief gives your lens. This sheet is audited material: a statement here that does not match the code at the
commit is itself a finding (report it refuted, with file:line).

## WHAT CHANGED SINCE ff1c192
CBS-1 payout guard (core and house Treasury), owed collateral (`_toTreasury`, `payOwed`) from the internal review before the goal audit.

## FILES
src/Treasury.sol, src/house/Treasury.sol, src/peg/FeeNotes.sol, src/LedgerBase.sol, src/LedgerSettlement.sol, src/house/LedgerBase.sol, src/house/backstop/Backstop.sol (in kind to the Treasury), src/bridge/ImdBridge.sol (:542 fee), src/Liquidator.sol (_cover)

## WRITERS AND READERS
- Into the core Treasury: `_mintInterest` (src/LedgerBase.sol:298), upfront fees and premiums (same), Treasury cuts, redemption fees and harvest takes in collateral via `_toTreasury` (src/LedgerSettlement.sol:98, :179, :192; src/LedgerBase.sol:432; held as `owedToTreasury` on refusal), bridge send fees (src/bridge/ImdBridge.sol:542); note sales pay the quote stablecoin (src/peg/FeeNotes.sol:136).
- Out: see the treasury-guard sheet; `payOwed` (src/LedgerSettlement.sol:201-210) by anyone to the Treasury or by the Safe's payout to `to`.
- House: booked interest paid by `_collect` (src/house/LedgerBase.sol:340-350); the edge sleeve's in-kind first loss (src/house/backstop/Backstop.sol:662-697) to the house Treasury.

## EXISTING TESTS
test/unit/GoalDTreasurySpend.t.sol, test/house/unit/GoalDHouseTreasurySpend.t.sol, test/unit/AuditS12TreasuryOwed.t.sol, test/unit/FeeNotes.t.sol, test/unit/AuditW1NoteAfterCover.t.sol.

## PROPERTIES
P1 In every order of [a liquidation booking bad debt, anyone's cover, a matured payout applied by anyone, a note redemption, a retire] within one block, cover keeps first call on Treasury imdUSD and the notes' face stays.
P2 Every amount owed to a Treasury reaches it or the Safe's chosen address, never a third party, whatever the issuer does (pause, blocklist).

## CLAIMS TO CHECK
C1 Same-block order: fuzz bundles of the five acts above and show a state where Treasury imdUSD left before a cover it should have paid.
C2 A Treasury blocklisted by a collateral issuer: show owed collateral (`owedToTreasury`) that `payOwed` can move to an address the Safe did not choose, or that blocks liquidation or redemption.
C3 House Treasury's `forceApprove(ledger, max)` (src/house/Treasury.sol:103): show a house Ledger path that pulls Treasury imdUSD outside cover and retire.
C4 Interest minted to the Treasury counts as brake cover and as payout balance at once: show a payout that removes cover the brake relied on in the same block, letting new debt through that the brake would refuse after.

## KNOWN (as written not a finding; worse than written is one)
README:723-727, README:742-744. Earlier: goal 1 92cb2435-fd3a-425b-a14f-87b2d077932f (CBS-1; items core-loss-settlement, core-backstop-sleeve). README lines are cited by number at this commit; a line written for code that has since moved or changed covers nothing. Every README 'Known issues' line for these files is known too, as written.

## PROOF STANDARD
Through your lens. A finding is a failing Foundry test you ran (source and result). A holds answer needs a fuzz or
invariant test over the property: at least 256 runs, several transactions in one block and across consecutive blocks,
governance applied by any account in front, with reach counts and at least 5 orderings tried; otherwise not-checked. Each
[fork] / [data] claim: say RAN (block, RPC) or NOT RUN.
