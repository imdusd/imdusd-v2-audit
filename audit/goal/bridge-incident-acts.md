# Audit goal item `bridge-incident-acts`

Area: Bridge incident acts by the Safe vs strangers: pause, tighten, tripBreaker, cancelClaim, re-proposals.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/bridge/ImdBridge.sol (pause, tighten, tripBreaker, cancelClaim, hold, voidPayload, UNCANCEL, UNPAUSE, RESET_BREAKER, ENDPOINT_SKIP / NILIFY / BURN, trips, version), src/Governed.sol (cancel, _cancelPending)

## PROPERTIES
P1 No stranger's transaction makes an incident act or batch revert or land looser than named. P2 No count of instant acts makes tighten or a trip revert. P3 tighten lands the tighter of each field whatever applied first.

## CLAIMS TO CHECK
C1 ALL acts whose outcome a stranger's lzReceive, claim or apply changes: hold (no-op), pause, voidPayload, cancelClaim, tighten, tripBreaker, cancel(), propose(RELEASE 0); propose(RELEASE h != 0) reverts once a stranger ran a never-held nonce. No other. C2 UNVOID / RESET_BREAKER / ENDPOINT_* re-proposals in an incident batch can be reverted by a stranger's apply of the matured original (the operator runbook, not public): show a loss. C3 trips, version uint32, compared correctly. C4 SOUNDNESS (this mechanism drew 11 findings (instant acts opened or reverted by others, waves 5-7)): give ONE invariant that covers every route the Safe acts on, or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
README:773 (re-proposals inside an incident batch), README:776 (counters). Earlier: dc9419af-5dd4-4980-9a18-bfda2f6dd093, 439d66ba-4639-4188-a436-0b72d04a1499. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
