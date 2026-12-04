# Audit goal item `bridge-hold-drop`

Area: Bridge forgery stopping: hold, RELEASE, DROP (RELEASE with hash 0), voidPayload, replays.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/bridge/ImdBridge.sol (hold, RELEASE, voidPayload, UNVOID, lzReceive, HoldRecord, holds)

## PROPERTIES
P1 A replay at a held or dropped nonce never mints at once (over a DROP it queues till a DROP over it lands) and voids no honest hash; the twin runs. P2 Holds are written only by hold and RELEASE's apply; a hold binds the hash it names, NIL included.

## CLAIMS TO CHECK
C1 Build the explicit table hold state {until 0, 1, 2, ts} x hash {0, 1, NIL, h} x act {lzReceive, claim, hold, RELEASE, DROP, void} and test every cell. C2 RELEASE hash 0 on a never-held nonce: find a forged payload it lets mint at once. C3 A DROP over a DROP binds hash 1 until a RELEASE names the honest one. C4 A DROP over a NIL-bound hold closes the nonce and composes with every other wave-7 fix. C5 SOUNDNESS (this mechanism drew 12 findings + FR2 (the hold record, waves 4-7; four rounds on one sentinel-encoded record)): give ONE invariant that covers every route; C1's table run against a reference model is that invariant, or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
README:765 (DROP on a never-held nonce), README:770 (hold binds NIL). Earlier: 74838ad4-d315-4e51-a299-0a67060f493e, dc9419af-5dd4-4980-9a18-bfda2f6dd093, 439d66ba-4639-4188-a436-0b72d04a1499. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
