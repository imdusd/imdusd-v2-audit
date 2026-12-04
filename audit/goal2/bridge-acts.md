# Audit goal 2 sheet `bridge-acts`

ImdBridge governance against strangers: ENDPOINT_SKIP / NILIFY / BURN decided by EndpointV2 at apply (a refusal is a no-op, `ENDPOINT_GAS` 400,000 floor; BIA-F1, GTP-1); UNVOID any hash, RESET_BREAKER any trip <= current, a pinned library a no-op, GraceRunning at apply (BIA-F2); DROP closes any held nonce (hold-drop F1); one pending slot (GTP-2); `BridgePathCheck` compares a launch batch to LzPaths (lzpaths F2).

Items on this sheet: bridge-acts-math, bridge-acts-order, bridge-acts-econ. Read the goal's objective for the commit, method, threat model and output; your
item's brief gives your lens. This sheet is audited material: a statement here that does not match the code at the
commit is itself a finding (report it refuted, with file:line).

## WHAT CHANGED SINCE ff1c192
src/bridge/ImdBridge.sol: `_check` (:947-1063; ENDPOINT_SKIP :1004-1008 and NILIFY / BURN :1009-1012 decode only and need a paused path (a NIL-hash BURN excepted); UNVOID any hash :1013-1014; RESET_BREAKER :1025-1035 with `msg.sig != this.propose.selector` at :1032; GraceRunning :1056 likewise; a pinned library accepted :988-999); `_apply` (:1137-1263; libraries :1170-1181, ENDPOINT_* low-level call :1185-1203, UNVOID :1204-1208, RELEASE/DROP :1209-1222, RESET_BREAKER :1232-1240); `ENDPOINT_GAS` (:291); `_setLimit` NatSpec (:1296-1308); new script/launch/BridgePathCheck.sol used by script/launch/BridgeBatch.s.sol; script/house/DeployMainnetBridge.s.sol deleted.

## FILES
src/bridge/ImdBridge.sol, src/Governed.sol (propose :44, cancel :55, applyPending :69), script/launch/BridgePathCheck.sol, script/launch/BridgeBatch.s.sol, script/LzPaths.sol

## WRITERS AND READERS
- Pending slot: written by `propose`, cleared by `cancel`, `_cancelPending` (`pause` :715-722 drops a proposal that is or holds an UNPAUSE of the path), `applyPending` (anyone, eta to eta + 14 days).
- `holds[eid][sender][nonce]` (until, payloadHash; src/bridge/ImdBridge.sol:377) written by `hold` (:724), RELEASE/DROP apply; read by `lzReceive` (:566-616) and `claim`. `voided[h]` written by `voidPayload` (:755), ENDPOINT_NILIFY/BURN apply, UNVOID apply.
- `breakers[eid]` (tripped, trips) written by `_trip` (:900), `tripBreaker` (:651), RESET_BREAKER apply. `paused[eid]` by `pause` and UNPAUSE apply.
- `_check` runs at propose (`msg.sig == propose`) and again at apply (`applyPending`); the two `msg.sig` branches are the only propose/apply differences.

## EXISTING TESTS
test/unit/AuditD1BridgeGoal.t.sol (16, incl. testFuzz_F1_endpointActBatchLands, testFuzz_F1_noForgedMintAfterTheBatch, test_GTP1_duplicateEndpointItemsApply), test/unit/AuditD1BridgeGoalPaths.t.sol, test/unit/BridgeUnblockMeter.t.sol, test/invariant/BridgeInvariants.t.sol, test/fork/AuditW4BridgeEndpoint.t.sol (real EndpointV2), test/unit/AuditW5Bridge*.t.sol, test/fixtures/bridge/mutants.py.

## PROPERTIES
P1 No stranger, DVN set or builder can make a Safe incident batch ([hold / pause / cancel, propose(X)]) revert at propose or at apply, in either order against a stranger's apply of the matured proposal, for X in every act the batch carries.
P2 After the Safe's hold + DROP on a nonce, no payload other than one a later RELEASE names runs at that nonce, whatever the DVNs stored there before or after the hold.
P3 An ENDPOINT_* act the endpoint refuses at apply is a no-op that never reopens a voided payload; NILIFY / BURN void the named hash whatever the endpoint did; a stranger cannot starve the endpoint call into a refusal.
P4 RESET_BREAKER never releases a trip made after its proposal (including one made by an earlier item of the same BATCH).
P5 Within any 4-UTC-day window a path mints at most what its limits and breaker allow, across every SET_PATH, UNPAUSE and RESET_BREAKER applied by anyone.

## CLAIMS TO CHECK
C1 BIA-F1: the endpoint call at apply (:1194-1203) gets at least 63/64 of ENDPOINT_GAS: show an endpoint act (skip, nilify, burn on a real EndpointV2 incl. a large stored payload) that needs more, so a stranger's gas choice turns it into a silent no-op.
C2 SKIP is decoded with the full tuple at propose (:1004-1006): show a malformed ENDPOINT_* payload that passes propose and reverts the whole BATCH at apply after 48 h.
C3 WRONG-ASSUMPTION: the propose/apply split rests on `msg.sig` (:1032, :1056): show any entry that reaches `_check` with `msg.sig == propose` at apply time or the reverse (a BATCH item, a delegate path, a Safe module call).
C4 DROP (:1209-1222): enumerate (until in {0, 1, 2, ts}) x (payloadHash in {0, 1, NIL, h, junk}) x (live, ended, dropped, closed, released) and show a state where a DROP leaves a non-named payload runnable at a held nonce, or where a DROP on a never-held nonce (0, 2) later blocks an honest hold the Safe needs.
C5 RESET_BREAKER (:1025-1035, :1232-1240): show a reset proposed before a re-trip that releases the newer trip, or a stale reset a stranger can use to revert a Safe batch at propose.
C6 Same library re-pin is a no-op and leaves the receive grace untouched (:1170-1181): show a re-pin that clears or extends `receiveGraceUntil` or leaves a stranger-applied grace in force against the Safe's intent.
C7 GTP-2: `pause(eid)` drops the whole pending proposal (README:810-811): show an incident order where this drops a pending tightening the Safe needed and a stranger can re-trigger the drop.
C8 BridgePathCheck (script/launch/BridgePathCheck.sol) compares every value a launch BATCH writes to LzPaths: show a value the batch writes that it does not compare (the SET_DELAY cutoff, the receive-library grace) that can differ from the plan.
C9 `_setLimit` (README:812-815): show an order of SET_PATH lower and UNPAUSE (BATCH, re-proposal, stranger applies) where traffic from both sides of a rate-raising lower lands in one 4-day breaker window.

## KNOWN (as written not a finding; worse than written is one)
README:795-800, README:801-805, README:806-809, README:810-811, README:812-815, README:816-817; the wave-7 bridge lines README:1000-1046. Earlier: goal 1 92cb2435-fd3a-425b-a14f-87b2d077932f (BIA-F1/F2, hold-drop F1, GTP-1/2, lzpaths F1/F2; items bridge-*), wave 7 439d66ba-4639-4188-a436-0b72d04a1499, wave 6 dc9419af-5dd4-4980-9a18-bfda2f6dd093. README lines are cited by number at this commit; a line written for code that has since moved or changed covers nothing. Every README 'Known issues' line for these files is known too, as written.

## PROOF STANDARD
Through your lens. A finding is a failing Foundry test you ran (source and result). A holds answer needs a fuzz or
invariant test over the property: at least 256 runs, several transactions in one block and across consecutive blocks,
governance applied by any account in front, with reach counts and at least 5 orderings tried; otherwise not-checked. Each
[fork] / [data] claim: say RAN (block, RPC) or NOT RUN.
