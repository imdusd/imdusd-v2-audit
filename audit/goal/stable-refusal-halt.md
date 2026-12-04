# Audit goal item `stable-refusal-halt`

Area: Stable module vault refusal path: _pull, _report, halts, the share cut.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/peg/StableModule.sol (redeem, _pull, _report, rebalance, close, poke, reportLoss, abandonVault, lowerYield), src/peg/IStableModule.sol, src/peg/ERC4626Adapter.sol

## PROPERTIES
P1 A vault refusal a _pull meets halts the leg, cuts its vault share to 0, drops a pending REOPEN and SET_YIELD, and stands unless that call reverts; anyone makes it stand; an exit idle cannot serve as asked returns 0 with nothing moved, never reverting for size or price. P2 A halt is written iff a vault broke its word: never by an issuer pause, a stranger's lock or same-block hold, a dip, a 0-amount call.

## CLAIMS TO CHECK
C1 These 3 are ALL _pull's callers: redeem's pre-pricing pull, the FROZEN exit's payout (VaultStuck undoes its halt), rebalance's withdraw (returns 0). Every halt but a relisting's goes through _report. C2 A refused exit returning 0 moves nothing; no contract here treats it as a fill. C3 After a refusal the share is cut to 0 and a pending SET_YIELD of the leg dropped. C4 Listing claim: the day-1 listed vault (sUSDS via ERC4626Adapter) has no lock or same-block hold a stranger's outer frame can trigger, and USDC, USDS and USDG accept 0-amount self-transfers while not paused: show one that does not. C5 SOUNDNESS (this mechanism drew 12 findings + FR3 (waves 6-7)): give ONE invariant that covers every route that writes or clears a halt, or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
README:640 (a refused exit returns 0), README:651 (a stranger's outer frame), README:656 (the issuer's pause), README:674 (the frozen exit path), README:1071 (a false Safe reportLoss). Earlier: 21f26e7b-8e02-4b00-a41f-7fc0f98e4a6e, dcd31c11-b5c5-4adc-b2ab-4faaa50f4e1b. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
