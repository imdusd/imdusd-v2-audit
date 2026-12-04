# Audit goal item `stable-gas-starvation`

Area: Stable module gas: PULL_GAS, VIEW_GAS, starved reads.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/peg/StableModule.sol (_pull, _snap, _view, _freeze, _round, _harvest, recover, SET_YIELD apply), src/peg/ERC4626Adapter.sol

## PROPERTIES
P1 No gas limit or call depth makes an honest withdraw costing under ~4.9M gas read as a refusal, on any route; with under PULL_GAS left a failed pull reverts PullGas writing nothing. P2 A vault view that reverts or burns gas costs a _snap at most VIEW_GAS (1M) per read and leaves idle served; harvest's clock moves only on a read that answered above booked.

## CLAIMS TO CHECK
C1 PULL_GAS 5,250,000 covers EIP-150's 1/64 at every call level from the outermost entry (redeem via a router, applyPending, harvest, recover): show a depth where a starved pull is read as a refusal. C2 [fork] An exit pulling from sUSDS costs ~205k gas: re-run at head (ours: 205,172 at mainnet ~26,543,950 on the wave-7 snapshot; not re-run at this commit). C3 Known: a vault burning ALL gas leaves only by abandonVault. C4 An answer under 32 bytes reads unreadable, never 0. C5 SOUNDNESS (this mechanism drew 3 findings (gas-starved reads, waves 6-7)): give ONE invariant that covers every route that catches a vault call's failure and continues, or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
README:645 (PULL_GAS), README:670 (raw views), README:672 (VIEW_GAS). Earlier: 21f26e7b-8e02-4b00-a41f-7fc0f98e4a6e, dcd31c11-b5c5-4adc-b2ab-4faaa50f4e1b. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
