# Audit goal item `brake-exotic-margin`

Area: Brake formula across core bad debt, hub unbacked and the exotic margin (kind 28).

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/LedgerBase.sol (_checkBrake, unbacked), src/ImdUSD.sol (feeBase), src/Parameters.sol + src/ParametersRules.sol + src/ParametersBase.sol (exoticMargin, SET_EXOTIC_MARGIN, unbackedBrake), src/hub/MinterHub.sol (unbacked, exoticUnbacked, _coverFromReserve, markLoss), src/Migrator.sol, script/DeployConfig.sol (exoticMargin per chain)

## PROPERTIES
P1 New core debt and charged rate changes revert while max(0, core bad debt - Treasury imdUSD) + max(0, hub.unbacked() - min(m, hub.exoticUnbacked())) > unbackedBrake x feeBase() (the code divides by feeBase(); README:21 says circulating()). P2 m never offsets core bad debt; the core lends with at most min(m, exotic loss) more unbacked than at m = 0. P3 P1-P2 across any rule-abiding SET of unbackedBrake, exoticMargin, caps, applied by anyone with losses and positions live.

## CLAIMS TO CHECK
C1 Known (spoke trust model): an exotic spoke's own mint, paid in and reported as its loss, covers a non-exotic loss and leaves an exotic one the margin forgives: the brake reads min(exoticMargin, its room) less. Find it spoke-free or past that bound. C2 hub.unbacked() = sum max(bad_s, min(mark_s, outstanding_s + bad_s)) less the reserve; show a mark, cover or restore order where it under-reads. C3 PLACEHOLDER exoticMargin: Ethereum 1,000 (10% of its exotic rows in force: house 5,000 + fixed loans 3,000 + Migrator 2,000), 4663 3,000 (60% of its 5,000 lender row), Base 0: show a value governance may set that breaks P2. C4 The Migrator is an exotic row (ADD_SPOKE with exotic = true) and never calls hub.reportLoss: a v1 depeg reaches the hub only by the Safe's markLoss on that row, read in exoticUnbacked() inside the margin, never as core bad debt; show another way. C5 Known: the brake can depend on which spoke reported first; it only over-brakes: show an order that under-brakes.

## KNOWN (as written not a finding; worse than written is one)
README:613 (an exotic spoke's own loss), README:851 (report order), README:854 (exotic margin). Earlier: 5937da4b-ddc9-4719-b73c-de2ead491e25, d9aa6add-e480-4950-b01a-ab91f039f97c. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
