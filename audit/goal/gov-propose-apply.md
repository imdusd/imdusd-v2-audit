# Audit goal item `gov-propose-apply`

Area: Governance decode, family 1: core and house Parameters (+ ParametersRules), MinterHub, core and house Treasury: every kind's propose vs apply, BATCH, retired kinds.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/GovernedByKind.sol, src/Governed.sol, src/Parameters.sol, src/ParametersBase.sol, src/ParametersRules.sol, src/house/Parameters.sol, src/house/ParametersBase.sol, src/house/ParametersRules.sol, src/hub/MinterHub.sol (_check, _apply), src/Treasury.sol + src/house/Treasury.sol (_validate, _apply)

## PROPERTIES
P1 A payload passing propose decodes in _apply, alone and in a BATCH, for every kind of these contracts. P2 Retired kinds are refused at propose, alone and in a BATCH: core 3, 6, 7, 9, 10, 12-16, 18, 20, 23-25; house 3, 6, 7 (retired) and 4, 14, 19 (refused as not-house). P3 No arithmetic over payload fields in any _apply of these contracts overflows or underflows for a value _validate accepts.

## CLAIMS TO CHECK
C1 Enumerate every kind of these contracts and fuzz propose -> apply with random payloads accepted by _validate (only the 2 RETIRE_SLEEVE_TOKEN rows and house SET_OTHER_IMD were found short so far): find another. C2 A BATCH containing the same kind twice, or a retired kind nested, is refused. C3 Ledger / LedgerSettlement and Parameters / ParametersRules share one layout (core and house). C4 SOUNDNESS (this mechanism drew 11 findings + 2 infos (propose vs apply / BATCH items, waves 3-7)): give ONE invariant that covers every route (one decode-at-apply invariant per contract), or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
README:1256 (a 3-word RETIRE_SLEEVE_TOKEN payload). Earlier: 5937da4b-ddc9-4719-b73c-de2ead491e25, d9aa6add-e480-4950-b01a-ab91f039f97c. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
