# Audit goal item `stock-oracle-s-session`

Area: StockOracle S: session, staleness, phases, pre-market rounds, gaps, issuer state and the sequencer grace.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/stocks/StockOracle.sol (price, frozen, issuerHold, pulse, Grace, Stale, NotYet), src/stocks/MarketCalendar2.sol (session, openTime), src/Pulse.sol (inGrace), script/deploy/StageChain.sol (the pulse each 4663 oracle gets)

## PROPERTIES
P1 Unpriced outside the REGULAR session (09:30-16:00, 13:00 early); unpriced when stale (> 49 h of open-market time), at a phase's first round (uint64(id) <= 1), or when round id - 1 is unreadable, undated or after t0. P2 Any issuer action (paused, oraclePaused, registry paused or Morpho blocked) or an unreadable flag is unpriced (fails closed). P3 Repay, supply, add collateral, debt-free withdraw never read the oracle. P4 Nothing prices while the chain's Pulse reads a grace (F8), including a pending silence before anyone pokes.

## CLAIMS TO CHECK
F3 With SESSION_ROUNDS off, a LOWER pre-market print within JUMP can set the opening price: bound it. F4 Gaps: liquidations wait for the open; a real move past JUMP in one round stays unpriced until a round within JUMP of it (up to the 24 h heartbeat on a flat tape): show a loss past the loss line. F5 Dead feed / phase change / issuer action / an answer outside [MIN_ANSWER, MAX_ANSWER]: unpriced. F8 After a halt, a late answer reading fresh or the pre-halt answer waits out the grace: show one that prices inside it. C1 The Stale test (block.timestamp - t0 > MAX_AGE && openTime > MAX_AGE) cannot price a feed dead over a long holiday. C2 [data] Each gap past 1 - LLTV x LIF (ours: RAN on about 27,000 Chainlink rounds of 9 feeds over 5 months: worst close-to-open NVDA -13.1% vs ~29.6% at 62.5% LTV).

## KNOWN (as written not a finding; worse than written is one)
README:793 (unpriced = frozen market), README:808 (F3), README:809 (F4), README:811 (F5), README:819 (F8), README:828 (issuer). Earlier: 94f14292-18e2-4c65-8397-abb29b502d09. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
