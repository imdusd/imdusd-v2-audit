# Audit goal item `bridge-instant-allowance`

Area: Bridge instant allowance and rule A (mint within D).

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/bridge/ImdBridge.sol (_setDelay, _meter, _instantUsed, availableInstant, claim, _queue), test/unit/LzAggregate.t.sol

## PROPERTIES
P1 Instant mints in any t <= C + C x t / 1 day, and <= C x t / 1 day after a cap raise, a reopening, any SET_PATH on a set path or a path's first settings (UNPAUSE of an unset path too). P2 Within D a path mints at most C(1 + D / 1 day) (15,000; 30,000 into Ethereum).

## CLAIMS TO CHECK
C1 _setDelay restarts the instant allowance empty on any cap raise (first settings too); a lowered cap is not emptied. C2 Rule A: at seed 0 a forged stream caught within D mints that with no module stables behind it: show more within D or a route worth over face value. C3 'Empty' and 'full' mean opposite things for the two meters: find a reading that mixes them.

## KNOWN (as written not a finding; worse than written is one)
README:749, README:752, README:784 (a forged stream at launch), README:1105 (a SET_PATH empties the instant allowance). Earlier: dc9419af-5dd4-4980-9a18-bfda2f6dd093, 439d66ba-4639-4188-a436-0b72d04a1499. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
