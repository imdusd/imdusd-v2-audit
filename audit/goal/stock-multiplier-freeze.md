# Audit goal item `stock-multiplier-freeze`

Area: Stock multiplier (split / dividend) freeze, step base, forced release.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/stocks/StockOracle.sol (sync, frozen, _settled, proposeForce, cancelForce, forceRelease, STEP_SETTLE, SMALL_STEP)

## PROPERTIES
P1 Frozen from the block a multiplier change is scheduled until sync records it; a change <= SMALL_STEP from the step base is released by sync; a larger one stays frozen until the Safe's forced release (48 h, expires 14 d, same freeze only). P2 No step chain, re-checkpoint, stale leg or sync order misprices past SMALL_STEP from the base. P3 sync never reverts in a way that leaves the market frozen with no exit.

## CLAIMS TO CHECK
C1 Carried (W5, never worked): the first print after sync() is trusted: with S, can a split-sized step price before the feed prints under the new multiplier? C2 Quick small steps add up against the base; a large total still freezes. C3 forceRelease applies only to the freeze it was proposed for (freezeId). C4 A multiplier read that fails reads frozen. C5 SOUNDNESS (this mechanism drew 2 findings + 1 defect caught before sending (waves 4-7)): give ONE invariant that covers every route that moves the step base or releases a freeze, or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
README:821 (multiplier step). Earlier: 549dae1c-abf5-4fad-9d13-d4571492dd9b, ec9fe0d5-bd7a-4f65-8810-7b6cdf3223cc, 94f14292-18e2-4c65-8397-abb29b502d09. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
