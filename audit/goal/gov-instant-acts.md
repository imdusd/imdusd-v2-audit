# Audit goal item `gov-instant-acts`

Area: Instant acts (lowerCap, freeze, markLoss, revoke, close, lowerYield, pause, tighten, closeDay, cancelForce): never revert on a valid index, never reverted by others.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/hub/MinterHub.sol, src/peg/StableModule.sol, src/spokes/FixedLoans.sol, src/morpho/MorphoLender.sol, src/bridge/ImdBridge.sol, src/Parameters.sol, src/house/Parameters.sol, src/stocks/MarketCalendar2.sol (closeDay), src/stocks/StockOracle.sol (cancelForce), src/GovernedByKind.sol (_clear, cancel)

## PROPERTIES
P1 Every instant act of the Safe lands at once on any valid index, in any state, and no stranger's transaction makes it revert or land looser. P2 An instant act drops its kind's pending loosening; nothing re-opens what it closed except a new 48 h proposal. P3 Instant acts cost bounded gas regardless of state size.

## CLAIMS TO CHECK
C1 List every instant act in src/ and the state it reads (file:line); test the 5 that guard the most money against a stranger's front-run, donation, matured apply and NIL. C2 MorphoLender lowerCap, revokeAllocator, cancel(kind), cancelForce act at once and never revert on a valid index. C3 lowerCaps / close / lowerYield / reportLoss / abandonVault in the stable module drop their kind's pending; the hub's freeze / markLoss drop a pending RELEASE_COVERED of the row; MarketCalendar2.closeDay drops a pending SET_DAYS that re-opens the day and is refused once the day's session started. C4 SOUNDNESS (this mechanism drew 11 findings (instant acts opened or reverted by others, waves 5-7)): give ONE invariant that covers every route (an instant act and the pending slot of the number it lowers), or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
README:773 (re-proposals inside an incident batch), README:860 (the hub's instant acts drop the undo). Earlier: dc9419af-5dd4-4980-9a18-bfda2f6dd093, 439d66ba-4639-4188-a436-0b72d04a1499, dcd31c11-b5c5-4adc-b2ab-4faaa50f4e1b. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
