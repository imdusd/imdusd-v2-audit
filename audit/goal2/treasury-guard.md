# Audit goal 2 sheet `treasury-guard`

Treasury imdUSD spends (core and house): `retireReserve`, `payNote` and the timelocked payout revert while bad debt is booked and past the notes' face (CBS-1); `coverBadDebt` is the only unguarded spend. Backstop `lastHigh` refreshed on every conversion step (CBS-2).

Items on this sheet: treasury-guard-math, treasury-guard-order, treasury-guard-econ. Read the goal's objective for the commit, method, threat model and output; your
item's brief gives your lens. This sheet is audited material: a statement here that does not match the code at the
commit is itself a finding (report it refuted, with file:line).

## WHAT CHANGED SINCE ff1c192
src/Treasury.sol: `_apply` imdUSD branch calls `_spendable` (:197-215: `BadDebtOutstanding`, `NotesShort`); src/house/Treasury.sol `_apply` (:221-230) the same inline; `retireReserve` and `payNote` already refused while bad debt was booked (src/Treasury.sol:126-133, :177-182; house :156-163, :207-212). src/backstop/Backstop.sol and src/house/backstop/Backstop.sol `_convert` (house :815-830): `lastHigh` refreshed before the matured-bucket return.

## FILES
src/Treasury.sol, src/house/Treasury.sol, src/peg/FeeNotes.sol, src/LedgerBase.sol (unbacked, _toTreasury, owedToTreasury), src/LedgerSettlement.sol (payOwed :201), src/backstop/Backstop.sol, src/house/backstop/Backstop.sol, src/house/Ledger.sol (cover :380, retire :390)

## WRITERS AND READERS
- Treasury imdUSD leaves by: `coverBadDebt` (src/Treasury.sol:110 -> `ledger.cover`; house :121, edge types only inside `reporting()`), `retireReserve` (:126, governor), `payNote` (:177, FeeNotes only), the payout `_apply` (:197, anyone after 48 h, 14-day expiry); house: the Ledger's allowance set at wire (src/house/Treasury.sol:103 `forceApprove(ledger, max)`) used by cover and retire.
- Readers of the Treasury's imdUSD balance: `LedgerBase.unbacked` (src/LedgerBase.sol:223) and `_checkBrake` (:326, as cover), src/house/LedgerBase.sol:273, src/peg/FeeNotes.sol:148 (`redeem`), `_spendable` (src/Treasury.sol:211-215).
- `ledger.totalBadDebt()` is the guard's only loss read; hub losses (`MinterHub.unbacked`, src/hub/MinterHub.sol:283) are not read by it.
- `lastHigh[token]` written in `_convert` (house src/house/backstop/Backstop.sol:827), `closeBid` (:603), `sell` (:741); read by `nav` (:386), `coverBadDebt`'s skip rule (:683) and the conversions' dust rule.

## EXISTING TESTS
test/unit/GoalDTreasurySpend.t.sol, test/house/unit/GoalDHouseTreasurySpend.t.sol, test/unit/GoalDSleeveDust.t.sol, test/house/unit/GoalDEdgeSkipRules.t.sol (test_CBS2_depositRefreshesLastHigh), test/unit/AuditW1RetireKeepsNotes.t.sol, test/unit/AuditW1NoteVsBadDebt.t.sol, test/unit/AuditS12TreasuryOwed.t.sol.

## PROPERTIES
P1 While any bad debt is booked on a Treasury's ledger, no imdUSD leaves that Treasury other than as cover (burned against that bad debt), in every order of a liquidation, anyone's cover, a matured payout applied by anyone and a note redemption, in one block or across blocks.
P2 No imdUSD spend leaves the Treasury holding less than the fee notes' outstanding face (a retire is cut to the free balance; a payout reverts).
P3 A matured payout of a non-imdUSD asset, or of collateral owed in a Join (`owedToTreasury`, via `payOwed`), is unaffected by the guard and goes only to the Safe's chosen `to`.
P4 The sleeve's dust rule never values a holding at a price older than the last conversion step that could read a fresh one.

## CLAIMS TO CHECK
C1 COMPLETE LIST: the exits under WRITERS AND READERS are every way imdUSD leaves either Treasury; grep `safeTransfer`, `approve`, `ledger.cover`, `ledger.retire` in both Treasury files and every contract holding the house Treasury's allowance.
C2 Core `coverBadDebt` covers min(bad, balance) at once and anyone may call it (README:723-727): show a state where booked bad debt persists while the core Treasury holds imdUSD, so the payout stays refused for longer than the loss.
C3 House: an edge type's bad debt stays booked during an in-kind first-loss wait and house `coverBadDebt` returns early outside `reporting()` (src/house/Treasury.sol:139-143): show house Treasury payouts held for longer than that wait, or released while edge bad debt is booked.
C4 The guard reads only `ledger.totalBadDebt()`: show that a payout while a spoke's reported loss sits uncovered at the hub (`MinterHub.unbacked`) moves the core brake, the hub's cover order or a spoke's exit.
C5 FeeNotes `redeem` (src/peg/FeeNotes.sol:142-150) reverts while the Treasury holds less than the face, and `payNote` while bad debt is booked: show a note holder locked out after the loss is covered, or paid ahead of cover.
C6 CBS-2 residual (the Backstop NatSpec at src/house/backstop/Backstop.sol:817-823): a re-price with no conversion step before a feed's death reads the older price; show more than DUST_VALUE x (price at death / lastHigh) moving between buckets.
C7 Owed collateral: a payout whose `asset` is a Join with `owedToTreasury != 0` calls `payOwed` (src/Treasury.sol:200-202): show a Join that is also a token the Treasury holds, or an `amount` above what is owed that the call accepts.

## KNOWN (as written not a finding; worse than written is one)
README:723-727 (payout guard), README:742-744 (redemption under an issuer pause), Backstop NatSpec CBS-2 residual (src/backstop/Backstop.sol `_convert`). Earlier: goal 1 92cb2435-fd3a-425b-a14f-87b2d077932f (CBS-1, CBS-2; items core-loss-settlement, house-backstop-sleeve, core-backstop-sleeve). README lines are cited by number at this commit; a line written for code that has since moved or changed covers nothing. Every README 'Known issues' line for these files is known too, as written.

## PROOF STANDARD
Through your lens. A finding is a failing Foundry test you ran (source and result). A holds answer needs a fuzz or
invariant test over the property: at least 256 runs, several transactions in one block and across consecutive blocks,
governance applied by any account in front, with reach counts and at least 5 orderings tried; otherwise not-checked. Each
[fork] / [data] claim: say RAN (block, RPC) or NOT RUN.
