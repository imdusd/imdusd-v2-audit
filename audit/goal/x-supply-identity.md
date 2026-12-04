# Audit goal item `x-supply-identity`

Area: Cross-cutting: supply identity and minters on each chain (Ethereum, 4663, Base).

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/ImdUSD.sol (mint, burn, flashLoan), src/hub/MinterHub.sol, src/Ledger.sol (supply invariant, lines 36-38), src/LedgerBase.sol, src/bridge/ImdBridge.sol, src/Migrator.sol, src/peg/StableModule.sol, src/spokes/FixedLoans.sol, src/morpho/MorphoLender.sol, src/house/Ledger.sol

## PROPERTIES
P1 Per chain at rest (src/Ledger.sol:37-38): totalSupply == sum ilk.debt + sum ilk.badDebt + reserveBacked + hub.totalUsed - hub.totalCovered + bridge.received - bridge.sent. P2 Flash mints move no hub counter and leave totalSupply unchanged at tx end. P3 Every mint is one of: Ledger borrow and interest (to the Treasury and SavingsVault), MinterHub.mint (every spoke, the Migrator included) and its restore mint-back (<= covered_s), the bridge's claim / lzReceive / fee mints, a flash mint (repaid in the tx).

## CLAIMS TO CHECK
C1 grep every _mint / mint( call site in src/: these are ALL; no other. C2 An invariant test of P1 over the core Ledger, the hub with one spoke (the stable module or fixed loans) and the bridge against mocks; every other route (Migrator, house, Morpho lender, cover from the reserve, restore) by case: no rounding drift. C3 The hub's cover from the reserve (burns reserve, covered rises) and restore (mint-back, covered falls) keep sum (used - covered) equal to what the hub leaves in supply. C4 A spoke's own rounding can make sum(used) differ from supply by more than dust.

## KNOWN (as written not a finding; worse than written is one)
Seed 0 on every chain. The whole-system invariant over every route is still open (the team's own campaign is not in this snapshot): C2 is the bounded part. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
