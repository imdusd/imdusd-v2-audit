# Audit goal item `house-pricer-liquidation`

Area: House Pricer legs, depth sampling and liquidation (sIMD with the NHI-linked mat, seat versions).

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/house/Pricer.sol (quote, _mat, _lull), src/house/Liquidator.sol, src/house/Parameters.sol (mat, maxLull, SET_OTHER_IMD, setGenesisDepthRule), src/house/feeds/DepthSampler.sol, src/house/feeds/ImdDepth.sol, src/house/feeds/LivePoolPrice.sol, script/house/deploy/StageFeeds.sol

## PROPERTIES
P1 Borrowing power and health use the conservative leg in each direction; a pool pusher moving the IMD pool at chosen blocks, at a cost, cannot lift borrowing past min(line, cap) nor force a healthy liquidation. P2 Depth samples cannot be stuffed by one-block liquidity (JIT) to raise lines; otherLines stays bounded as set at genesis and by SET_OTHER_IMD. P3 An unhealthy position at low (sIMD: the NHI-linked mat; seats: the version's mat) can be marked by anyone and seized after the lull; a healthy one cannot; a front-runner or a 1-wei addFor each block cannot block a mark or seizure. P4 A change of NHI moves mat at most one step per epoch, measured from the value held, both directions.

## CLAIMS TO CHECK
C1 Cheapest coalition: a pusher + prover + relayer who is the borrower borrows against a pushed low up to min(line, cap) and walks: bound the loss vs the cap. C2 setGenesisDepthRule bounds otherLines as SET_OTHER_IMD does; SET_OTHER_IMD's apply arithmetic cannot overflow. C3 NHI moves mat per epoch, not per time: show two steps between one consumer's reads. C4 Day 1 caps the lull at 0 (maxLull; grace off in StageHouse): show a non-zero lull at deploy config, or a stranger who resets one after a SET_MAX_LULL. C5 A liquidation's gas limit cannot leave a mark half-applied; the seize price uses low on every leg. C6 SOUNDNESS (this mechanism drew 3 findings (NHI -> mat, waves 3-5)): give ONE invariant that covers every route from the NHI leaf to mat and lull, or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
README:1186 (NHI has no market check), README:1241 (at-mat edge liquidation), README:1338 (liquidation after a real fall waits for a proof). Earlier: ad4f75ab-8d61-4951-bc65-214951e52ac1, 4d56c477-4266-4883-bf12-a7783bc8b0c8. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
