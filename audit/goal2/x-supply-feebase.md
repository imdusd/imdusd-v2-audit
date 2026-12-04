# Audit goal 2 sheet `x-supply-feebase`

Shared state: `ImdUSD.totalSupply`, the transaction-start record (`circulating`) and `_lows` (`feeBase`), read by the core brake and the Redeemer. Side A: the fee base and its readers. Side B: every minter and burner on each chain.

Items on this sheet: x-supply-feebase. Read the goal's objective for the commit, method, threat model and output; your
item's brief gives your lens. This sheet is audited material: a statement here that does not match the code at the
commit is itself a finding (report it refuted, with file:line).

## WHAT CHANGED SINCE ff1c192
BFB-2 encoding (src/ImdUSD.sol:225-277), brake before the borrow's own mints (src/Ledger.sol:227), Redeemer zero base (src/Redeemer.sol:139-153), BFB-1 stated (MorphoLender NatSpec).

## FILES
src/ImdUSD.sol, src/LedgerBase.sol, src/Ledger.sol, src/LedgerSettlement.sol, src/Redeemer.sol, src/hub/MinterHub.sol, src/peg/StableModule.sol, src/spokes/FixedLoans.sol, src/morpho/MorphoLender.sol, src/Migrator.sol, src/bridge/ImdBridge.sol, src/house/Ledger.sol, src/house/LedgerBase.sol

## WRITERS AND READERS
Every mint and burn call site in src/ (deployed parts; grep `.mint(`, `.burn(`, `_mint(`):
- Ledger: src/Ledger.sol:282 (borrow), :288, :369, :377, :423 (burns); src/LedgerSettlement.sol:177 (liquidation); src/LedgerBase.sol:292, :298 (interest to savings / Treasury).
- MinterHub: src/hub/MinterHub.sol:189 (mint), :201 (burn), :242 (restore mint-back), :261 (cover), :654 (reserve burn).
- Via the hub: src/peg/StableModule.sol:221, :285, :846; src/spokes/FixedLoans.sol:268, :297, :350, :403; src/morpho/MorphoLender.sol:163 (`supply`), :435, :441, :454 (`_exit`, `_distribute`); src/Migrator.sol:52, :59; src/house/Ledger.sol:293, :455; src/house/LedgerBase.sol:346.
- Bridge (a direct minter): src/bridge/ImdBridge.sol:539 (send burn), :542 (fee mint to the Treasury), :610 (lzReceive), :631 (claim).
- Flash mint: src/ImdUSD.sol:282-300.
Readers of the shared state: `feeBase` (src/LedgerBase.sol:348, src/Redeemer.sol:139, :151), `circulating` (src/LedgerBase.sol:286), `unbacked` (:221-225).

## EXISTING TESTS
test/unit/GoalDFeeBase.t.sol, test/unit/GoalDLenderRoundTrip.t.sol, test/unit/AuditW7JudgeBridgeFeeBase.t.sol, test/unit/AuditW3FeeBase.t.sol, test/invariant/HubInvariants.t.sol, test/invariant/Invariants.t.sol.

## PROPERTIES
P1 Supply identity at rest on each chain (src/Ledger.sol:36-38): totalSupply == Σ ilk.debt + Σ ilk.badDebt + reserveBacked + hub.totalUsed - hub.totalCovered + bridge.received - bridge.sent.
P2 No sequence of minters and burners across transactions and blocks raises `feeBase()` above the lowest transaction-start supply of the current and previous bucket; every two-transaction round trip only lowers it, within the stated routes and bounds.
P3 A mint counts in `feeBase()` only after a bucket boundary; no call's own fee or premium lifts its own brake. (Backed imdUSD any minter gives the Treasury, and interest already owed, count as cover by design: src/LedgerBase.sol:320.)

## CLAIMS TO CHECK
C1 COMPLETE LIST: the call sites above are every mint and burn of imdUSD in the deployed src/; show another.
C2 An invariant over the core Ledger, the hub with two spokes (stable module and Morpho lender), the bridge and flash mints: P1 at rest after random sequences (no rounding drift), with reach counts per route.
C3 WRONG-ASSUMPTION: the Morpho allocator is the only fee-free route with no external cost besides gas (README:728-731): show a spoke route (FixedLoans sale, StableModule exit with zero fee at some state, hub restore after reportLoss) that cycles supply for gas only and lowers `feeBase()` beyond the stated bound, or raises it.
C4 Interest minted to the Treasury by `_accrue` before the brake (any account can call `accrue(ilk)` in front): show it lifts the brake for a borrow beyond interest truly owed.
C5 The bridge's send fee mint (src/bridge/ImdBridge.sol:542) and its claim/lzReceive mints keep P1 through `received` / `sent`: show a fee or a queued claim counted on neither side or twice.

## KNOWN (as written not a finding; worse than written is one)
README:728-731, README:732-735, the fee-base NatSpec src/ImdUSD.sol:192-224, README:595-598 (supply equation; the src/Ledger.sol:36-38 form is the day-1 one). Earlier: goal 1 92cb2435-fd3a-425b-a14f-87b2d077932f (BFB-1/2; items x-supply-identity, brake-fee-base). README lines are cited by number at this commit; a line written for code that has since moved or changed covers nothing. Every README 'Known issues' line for these files is known too, as written.

## PROOF STANDARD
Through your lens. A finding is a failing Foundry test you ran (source and result). A holds answer needs a fuzz or
invariant test over the property: at least 256 runs, several transactions in one block and across consecutive blocks,
governance applied by any account in front, with reach counts and at least 5 orderings tried; otherwise not-checked. Each
[fork] / [data] claim: say RAN (block, RPC) or NOT RUN.
