# Audit goal item `bridge-limiter`

Area: Bridge limiter: per-path Limit in/out, window, breaker.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/bridge/ImdBridge.sol (_setLimit, _available, _consume, SET_PATH, _window, _trip, lzReceive), script/LzPaths.sol (LIMIT, LIMIT_WINDOW, QUEUE_BREAKER)

## PROPERTIES
Per path: C 10,000/day, D 12 h, B 100,000 per 4 UTC days, L 50,000 per 4-day window W each way. P1 No traffic inside the limit trips a path, also across any SET_PATH whose old and new (L, W) both keep L x (1 + 4 days / W) <= B, applied by anyone at any moment: at most L_old + max(L_old / W_old, L_new / W_new) x 4 days queues. P2 Holds on TWO live paths at once.

## CLAIMS TO CHECK
C1 These 2 are ALL writes of a Limit: SET_PATH (_setLimit, out and in) and _consume. A lower scales; a raise (from 0 too) restarts the window FULL; the same limit with a new window keeps the amount; a close keeps it unscaled; a first set has all room; one SET_PATH per eid per BATCH (DuplicateInBatch); an inbound limit is lowered only on a paused path (PathOpen). C2 Known: a raise is a temporary cut till it refills. C3 Lowers and two live paths were never fuzzed (W7 judge: one path, 400 runs): fuzz them. C4 SOUNDNESS (this mechanism drew 12 findings (limiter / instant allowance / breaker, waves 4-7)): give ONE invariant that covers every route that meters or queues a transfer, or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
README:749 (a raise is a temporary cut), README:752 (empty and full), README:778 (the no-action bound), README:1100 (the in-limit rule lives in LzPaths). Earlier: 74838ad4-d315-4e51-a299-0a67060f493e, dc9419af-5dd4-4980-9a18-bfda2f6dd093, 439d66ba-4639-4188-a436-0b72d04a1499. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
