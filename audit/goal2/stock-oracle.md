# Audit goal 2 sheet `stock-oracle`

StockOracle (design S) for Morpho markets on 4663: no price until a round printed after the last recorded multiplier change (SMF-1, NotYet), SESSION_ROUNDS only in the first SESSION_WAIT (30 min) of a session (SOS-1), `sync` saturates instead of overflowing (SMF-2); MarketCalendar2 counts overlapping windows once (calendar F1), SET_OFFSETS carries `kept` (GLP-5), `closeDay` drops a pending SET_DAYS whole (GTP-2). The StockLiquidator float's keeper gate (SL-1) is a keeper rule, stated.

Items on this sheet: stock-oracle-math, stock-oracle-order, stock-oracle-econ. Read the goal's objective for the commit, method, threat model and output; your
item's brief gives your lens. This sheet is audited material: a statement here that does not match the code at the
commit is itself a finding (report it refuted, with file:line).

## WHAT CHANGED SINCE ff1c192
src/stocks/StockOracle.sol `price` (:226-243; NotYet at :240), `SESSION_WAIT` (:107), `sync` step saturation (:263-286), NatSpec rules 5 and the multiplier section (:30-90); src/stocks/MarketCalendar2.sol `openTime` running floor (:138-158), `closeDay` (:236-257), SET_OFFSETS `kept` (:276-280 propose, :296-300 apply), `keptOffsets` (:309); src/morpho/StockLiquidator.sol NatSpec (:17-25).

## FILES
src/stocks/StockOracle.sol, src/stocks/MarketCalendar2.sol, src/morpho/StockLiquidator.sol, src/morpho/MorphoLender.sol (APPROVE checks :297-325), src/Pulse.sol

## WRITERS AND READERS
- `syncedAt`, `seenMultiplier`, `baseMultiplier`, `pendingRelease`, `freezeId` written by `sync` (:263-286, anyone); `forceRelease` (:305-317, anyone after 48 h) writes `pendingRelease`, `baseMultiplier`; `proposeForce` / `cancelForce` (governor).
- `price` reads `frozen()` (:246), `pulse.inGrace`, `_latest`, `calendar.openTime` (Stale), `calendar.session` (Closed, `open`), `_round(id - 1)`, `syncedAt`, `SESSION_ROUNDS`, `JUMP`, `MIN_ANSWER` / `MAX_ANSWER`.
- Calendar state written by `closeDay` (governor, instant), SET_DAYS / SET_OFFSETS (48 h, anyone applies); read by `session`, `openTime`, `lastClose`, `nextOpen`.
- `price` consumers: Morpho Blue (borrow, liquidate), StockLiquidator via Morpho, MorphoLender's APPROVE check reads VERSION / JUMP / governor / calendar.

## EXISTING TESTS
test/unit/AuditGoalStocks.t.sol (11: SMF-1, SOS-1, SMF-2), test/unit/GoalDCalendarOffsets.t.sol, test/unit/MarketCalendar2.t.sol, test/unit/StockOracle*.t.sol (Replay on AAPL/SGOV fixtures), test/fork/StockOracle.fork.t.sol, test/fixtures/stock-oracle/mutants.py.

## PROPERTIES
P1 The price is never above the token's value at the latest round printed under the current multiplier, and never uses a round older than the last recorded change as its latest, in any order of sync, forceRelease and feed rounds.
P2 `sync` and `forceRelease` never revert on a readable settled multiplier; no stranger keeps a market unpriced other than by the stated feed-round wait.
P3 `openTime(from, to) <= to - from` for every span and offset table; a SET_OFFSETS applies the table its proposal named or reverts, whatever UTC day anyone applies it.
P4 A liquidation on a stock market prices only inside a REGULAR session, with both rounds within JUMP, outside the sequencer grace.

## CLAIMS TO CHECK
C1 SMF-1: show a round sequence (DON lag, an old-unit round printed after `sync`, a forced release with rounds printed during the freeze) where `price` returns above the token's value under the current multiplier, beyond README:820-823's stated residual.
C2 SOS-1 (:240): on a SESSION_ROUNDS market after SESSION_WAIT a pre-market or older round prices: show a price above the latest answer or outside JUMP, or a session where the rule prices on rounds from different sessions across an early close.
C3 SMF-2 (:275-278): show a (current, base) pair where the step computes wrong (rounding at the saturation edge), or a step under SMALL_STEP that should freeze.
C4 Calendar F1: fuzz offset tables (4 h, 5 h, 0 steps, EARLY_CLOSE days, CLOSED_DAY) and spans up to MAX_SPAN: show `openTime` above `to - from`, a second counted twice, or `Stale` decided differently from the true open-market time.
C5 GLP-5: a SET_OFFSETS proposed while a stored future entry's day falls inside its timelock can never apply (README:835-837): show a stranger who keeps the Safe from ever applying a needed offset (DST) change, or a table that still depends on the apply day.
C6 `closeDay` (:236-257) drops a pending SET_DAYS whole: show an order where a stranger's apply in front re-opens the closed day, or the drop removes a closure the market needed.
C7 SL-1 is a keeper rule only (README:826-832): show an on-chain path where the StockLiquidator float pays above min(latest answer, reference) without the operator key choosing it.

## KNOWN (as written not a finding; worse than written is one)
README:820-823, README:824-825, README:826-832, README:835-837, README:838-839, README:810-811 (closeDay drop); the design-S lines README:1047-1100. Earlier: goal 1 92cb2435-fd3a-425b-a14f-87b2d077932f (SMF-1, SOS-1, SMF-2, SL-1, stock-calendar F1/F2, GLP-5; items stock-*), wave 7 94f14292-18e2-4c65-8397-abb29b502d09. README lines are cited by number at this commit; a line written for code that has since moved or changed covers nothing. Every README 'Known issues' line for these files is known too, as written.

## PROOF STANDARD
Through your lens. A finding is a failing Foundry test you ran (source and result). A holds answer needs a fuzz or
invariant test over the property: at least 256 runs, several transactions in one block and across consecutive blocks,
governance applied by any account in front, with reach counts and at least 5 orderings tried; otherwise not-checked. Each
[fork] / [data] claim: say RAN (block, RPC) or NOT RUN.
