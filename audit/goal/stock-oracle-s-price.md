# Audit goal item `stock-oracle-s-price`

Area: StockOracle design S: price() = min of the last two rounds within JUMP, regular session only, both answers inside [MIN_ANSWER, MAX_ANSWER].

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/stocks/StockOracle.sol (price, _latest, _round, constructor; the RULE and CLAIMS F1-F8 NatSpec), script/DeployConfig.sol (library StocksConfig: per-ticker jump, sessionRounds, minAnswer, lltv; MAX_ANSWER), src/morpho/MorphoLender.sol (APPROVE: VERSION 2 and the JUMP rule), test/unit/StocksConfigRules.t.sol, test/unit/StockOracle.t.sol, test/unit/AuditS12StockFloor.t.sol

## PROPERTIES
P1 price() is min(a0, a1) x SCALE or reverts; never 0; never above the latest answer nor the round before it; never outside [MIN_ANSWER, MAX_ANSWER] x SCALE. P2 Config rule, checked by StocksConfigRules and by MorphoLender's APPROVE: LLTV x LIF / (1 - JUMP) < 1 for every market, so a liquidation at ONE wrong-low round leaves no bad debt. P3 SCALE = 10^(36 + loan - collateral - feed decimals) for each configured token and feed.

## CLAIMS TO CHECK
F1 One wrong LOW round within JUMP prices until the round after the corrective one (up to about a trading day on SPY, AAPL, SGOV); one past JUMP can still price as the previous round (100, 94, 98 -> 94); never below the adjacent honest round x (1 - JUMP); the lender loses nothing: show a lender loss. F2 One wrong HIGH round never prices; raising the price needs 2 consecutive wrong rounds within JUMP: show otherwise. F6 Up to one round of under-pricing at fast opens. F7 No bound against an older level: two consecutive rounds within JUMP price any level from MIN_ANSWER to MAX_ANSWER; MIN_ANSWER (a tenth of the level at deploy) fails a deeper fall closed; between MIN_ANSWER and a wrong low the lender can book bad debt bounded by the market cap and the lender row: show a loss past that bound. C1 |a0 - a1| > a1 x JUMP has no rounding or overflow edge at MIN_ANSWER or MAX_ANSWER. C2 The constructor refuses minAnswer 0, minAnswer >= maxAnswer, JUMP > MAX_JUMP and a pulse without code. C3 SOUNDNESS (session pricing drew 9 judged findings in waves 4-7 and 9 consecutive review rounds; S is the simplification that replaced those rules): write S's rule as a reference model and differential-fuzz price() against it over every round sequence, phase change and session edge.

## KNOWN (as written not a finding; worse than written is one)
README:796 (the rule), README:800 (F1), README:806 (F2), README:813 (F6), README:814 (F7). Earlier stock jobs: 549dae1c-abf5-4fad-9d13-d4571492dd9b, ec9fe0d5-bd7a-4f65-8810-7b6cdf3223cc, 94f14292-18e2-4c65-8397-abb29b502d09. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
