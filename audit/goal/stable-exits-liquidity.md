# Audit goal item `stable-exits-liquidity`

Area: Stable module exits: 1:1 minus fee, idle vs vault, quotes and views, first depositor.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/peg/StableModule.sol (redeem, quoteRedeem, maxRedeem, _exitState, _exitOut, _exitFee, mint, _snap, lowerYield), src/peg/IStableModule.sol

## PROPERTIES
P1 While a leg has liquid reserve anyone exits into it at 1 - f; an exit idle can serve is served; a refusing vault never blocks idle; no exit pays more than liquid. P2 No sequence of mint/redeem across legs, blocks or a vault's share-rate move extracts more than fees allow (both directions). P3 Rounding favours the module on every path. P4 quoteRedeem and maxRedeem promise exactly what redeem pays in the same state: after a yield cut to 0 the vault's part counts only for an exit idle covers, and under an issuer freeze the vault counts.

## CLAIMS TO CHECK
C1 Never a vault's first depositor (seed 0, empty legs): show an inflation or donation attack on the module's shares. C2 Short pay prices the fee as if the leg were sound (economics, unchecked): bound the loss. C3 Show a state (cut, freeze, halt, refusal, dip) where quoteRedeem or maxRedeem differs from redeem's out, or where maxRedeem prices an exit redeem refuses. C4 [fork] USDG and Base USDC legs behave as mocks do (ours: 17 / 17 fork tests RAN on the wave-7 snapshot, 1 on USDG at 4663 ~128,334,220 and 11 on Base ~65,212,173; not re-run at this commit).

## KNOWN (as written not a finding; worse than written is one)
README:640 (a refused exit returns 0), README:865 (the views after a cut), README:1068 (an unreadable vault), README:1069 (a listed adapter is trusted), README:1070 (an exit reads no feed). Earlier: 21f26e7b-8e02-4b00-a41f-7fc0f98e4a6e, dcd31c11-b5c5-4adc-b2ab-4faaa50f4e1b. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
