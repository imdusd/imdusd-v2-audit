# Audit goal item `gov-timelock-pending`

Area: Governance decode and timelock, family 2: StableModule, FixedLoans, ImdBridge, MorphoLender, MarketCalendar2 and StockOracle's forced release.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/GovernedByKind.sol (propose, _proposed, cancel, _clear, applyPending, _kindsOf), src/Governed.sol (one slot: ImdBridge, MarketCalendar2, the Treasuries), src/peg/StableModule.sol, src/spokes/FixedLoans.sol, src/bridge/ImdBridge.sol, src/morpho/MorphoLender.sol, src/stocks/MarketCalendar2.sol (each _validate / _apply), src/stocks/StockOracle.sol (proposeForce, cancelForce, forceRelease)

## PROPERTIES
P1 A payload passing propose decodes in _apply, alone and in a BATCH, for every kind of these contracts. P2 Every loosening waits 48 h and is re-validated at apply; every tightening lands in its own tx, no looser than the value named or the value that stood, and drops the pending loosening of that number. P3 A proposal expires (14 d past its ETA) and cannot be applied after expiry or after cancel.

## CLAIMS TO CHECK
C1 Enumerate every kind of these contracts and fuzz propose -> apply with random payloads accepted by _validate: find one that fails at apply or overflows. C2 Every kind is classified loosening vs tightening as what it changes (a 'tightening' that loosens another field). C3 Governed contracts (ImdBridge, MarketCalendar2, the Treasuries) have one pending slot, GovernedByKind contracts one per kind: a tighten failing a queued multi-path change is the only liveness loss. C4 A cancel in the same block as a stranger's apply: exactly one wins, deterministically. C5 Genesis setters (setGenesis*) are bounded as their governed kinds are.

## KNOWN (as written not a finding; worse than written is one)
README:1104 (one pending slot on the bridge). Earlier: 5937da4b-ddc9-4719-b73c-de2ead491e25, d9aa6add-e480-4950-b01a-ab91f039f97c. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
