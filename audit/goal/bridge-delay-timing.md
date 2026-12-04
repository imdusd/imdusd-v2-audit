# Audit goal item `bridge-delay-timing`

Area: Bridge loosening timing: SET_DELAY, UNPAUSE, cutoffs applied at anyone's moment.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/bridge/ImdBridge.sol (SET_DELAY, _setDelay, UNPAUSE, claim, queuedAt, cancelFrom cutoff, tighten), src/Governed.sol (one pending slot)

## PROPERTIES
P1 A matured claim on an open, untripped path stays claimable unless D is lengthened, cut or cancelled. P2 A Safe that pauses BEFORE queuedAt + D (D: shortest in force or matured since it queued) loses at most C x (1 + D / 1 day) per path. P3 P1-P2 across every rule-abiding SET_PATH, SET_DELAY, UNPAUSE, RESET_BREAKER anyone applies in front, traffic live.

## CLAIMS TO CHECK
C1 A shortening applies only on a paused path: find another loosening a stranger times at a forger's moment. C2 A lifted cutoff frees every claim queued under it: bound it. C3 Carried: one pending slot per bridge (a tighten fails a multi-path SET_DELAY); RELEASE needs the slot free within 24 h of its hold. C4 The reopening file checks the void sweep when written; UNPAUSE applies eta..eta + 14 d: packets forged till then run at it (queued): bound it. C5 SOUNDNESS (this mechanism drew 2 findings + 3 wrong assumptions caught before sending (waves 6-7)): give ONE invariant that covers every route a matured loosening can be applied by, or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
README:755 (a matured delay shortening), README:782 (void sweep timing), README:787 (a lifted cutoff), README:1102 (before SET_BRIDGE), README:1104 (one pending slot). Keeper pages any matured, unapplied loosening. Earlier: dc9419af-5dd4-4980-9a18-bfda2f6dd093, 439d66ba-4639-4188-a436-0b72d04a1499. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
