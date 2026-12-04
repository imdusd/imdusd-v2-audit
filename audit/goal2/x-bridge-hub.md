# Audit goal 2 sheet `x-bridge-hub`

Shared state: imdUSD supply on each chain. Side A: ImdBridge mints and burns (limits per path, breaker, delayed claims, endpoint acts). Side B: what supply feeds: the hub (caps count hub mints only), the core brake (feeBase), the Redeemer's fee, chain lines (Ledger debt only), the supply identity.

Items on this sheet: x-bridge-hub. Read the goal's objective for the commit, method, threat model and output; your
item's brief gives your lens. This sheet is audited material: a statement here that does not match the code at the
commit is itself a finding (report it refuted, with file:line).

## WHAT CHANGED SINCE ff1c192
Bridge acts decided at apply, DROP closing any held nonce, re-proposals in every order, the corrected `_setLimit` bound.

## FILES
src/bridge/ImdBridge.sol, src/ImdUSD.sol (isMinter, checkBridge, setBridge), src/hub/MinterHub.sol, src/LedgerBase.sol (_checkBrake, _checkLines), src/Redeemer.sol, src/ParametersRules.sol (SET_BRIDGE, SET_CHAIN_LINE), script/LzPaths.sol

## WRITERS AND READERS
- Bridge mints: lzReceive (src/bridge/ImdBridge.sol:610), claim (:631), send fee (:542); burns: send (:539). Counters `received` / `sent` (`netMinted` :708).
- `ImdUSD.bridge` set once through Parameters SET_BRIDGE (src/ParametersRules.sol:197-199) via `setBridge` (src/ImdUSD.sol:129); `checkBridge` (:119).
- Hub caps count only hub mints (src/hub/MinterHub.sol:174-193); `Parameters.chainLine` counts Ledger debt only (`_checkLines`, src/LedgerBase.sol:484).

## EXISTING TESTS
test/invariant/BridgeInvariants.t.sol, test/unit/BridgeUnblockMeter.t.sol, test/unit/AuditW7JudgeBridgeFeeBase.t.sol, test/unit/AuditD1BridgeLimit.t.sol, test/fork/BasePaths.fork.t.sol.

## PROPERTIES
P1 What a compromised DVN set can mint on one path within any 4-UTC-day window is bounded by that path's limits and breaker across every governed change applied by anyone, and that bound is what every supply reader (brake, Redeemer, hub reserve, savings uptake) is sized against.
P2 Bridge mints never move hub counters, and the supply identity holds with the bridge's counters.

## CLAIMS TO CHECK
C1 An inbound flood within limits (forged, before the Safe's hold): show its effect on the core brake (`feeBase`, unbacked), the Redeemer's fee and base rate, savings uptake (`circulating`) and the hub's reserve or exotic ceiling, and whether any of them lets more value out than the flood itself.
C2 `_setLimit` across a rate-raising lower (README:812-815): show an order where traffic from both sides lands in one breaker window (BATCH, re-proposal, a stranger's apply).
C3 A voided hash (NILIFY / BURN at apply, src/bridge/ImdBridge.sol:1196-1198) blocks every later payload with that hash until UNVOID (48 h): show an honest transfer locked longer than stated, or an UNVOID a stranger turns into a release of a forged one.
C4 Supply identity: the send fee mint and claims of queued transfers (`queued`) keep `received - sent` equal to the bridge's net supply: show drift.

## KNOWN (as written not a finding; worse than written is one)
README:795-817, the wave-7 bridge lines README:1000-1046. Earlier: goal 1 92cb2435-fd3a-425b-a14f-87b2d077932f (items bridge-*, x-supply-identity), wave 7 439d66ba-4639-4188-a436-0b72d04a1499. README lines are cited by number at this commit; a line written for code that has since moved or changed covers nothing. Every README 'Known issues' line for these files is known too, as written.

## PROOF STANDARD
Through your lens. A finding is a failing Foundry test you ran (source and result). A holds answer needs a fuzz or
invariant test over the property: at least 256 runs, several transactions in one block and across consecutive blocks,
governance applied by any account in front, with reach counts and at least 5 orderings tried; otherwise not-checked. Each
[fork] / [data] claim: say RAN (block, RPC) or NOT RUN.
