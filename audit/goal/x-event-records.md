# Audit goal item `x-event-records`

Area: Cross-cutting class: a write that records an event reachable by another event (halt = 'vault refused', clock = 'harvest answered', window = 'loss reported').

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/peg/StableModule.sol (_pull, _report, _harvest), src/house/backstop/Backstop.sol (owedEndedAt, claim windows), src/backstop/Backstop.sol (claim windows), src/morpho/MorphoLender.sol (_settle, _report), src/bridge/ImdBridge.sol (trips, holds), src/stocks/StockOracle.sol (frozen, sync), src/LedgerBase.sol (_toTreasury, owedToTreasury), src/Pulse.sol (poke)

## PROPERTIES
P1 Every halt, clock move, window or flag written as 'X happened' is reachable only by X: not by an issuer pause, a caller's lock, a one-block dip, a zero-amount or zero-loss call, NIL, a gas-starved call, or a stranger's frame.

## CLAIMS TO CHECK
C1 List every such write in src/ (halts, timestamps, windows, flags set in a branch) with its file:line; then, for the 5 sites that move the most money, the complete list of other ways its condition can be true, each with a test. C2 The fixed sites (issuer probe, harvest clock only above booked, owedEndedAt only with bad != 0, vault refusal probe, the Treasury cut held as owed) hold under each other's events. C3 Find a site the class grep misses. C4 SOUNDNESS (this mechanism drew 4 findings (waves 7 + the fix review FR1)): give ONE invariant that covers every route that writes an event record, or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
README:651 (a stranger's outer frame), README:656 (the issuer's pause), README:667 (the harvest clock). Earlier: dcd31c11-b5c5-4adc-b2ab-4faaa50f4e1b, 4d56c477-4266-4883-bf12-a7783bc8b0c8. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
