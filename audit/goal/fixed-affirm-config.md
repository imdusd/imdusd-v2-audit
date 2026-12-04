# Audit goal item `fixed-affirm-config`

Area: Fixed loans: affirm(configHash), the snapshot, the FL file.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/spokes/FixedLoans.sol (affirm, _affirm, configHash, extendHash, lowerAndAffirm, _live, open), script/launch/FlGate.sol, script/launch/SafeBatch.s.sol (fl)

## PROPERTIES
P1 open lends only at numbers some affirm(configHash) was signed for (or tightened since by an instant lower); every applied change closes it until the next affirm; no apply gets numbers affirmed unread. P2 An affirm built for the numbers after every pending change lands whoever applies; exits read neither. P3 The Safe's FL file (lowerAndAffirm) lands whatever matured change a stranger applies in front.

## CLAIMS TO CHECK
C1 affirmedAt written only by _affirm and _apply (= 0); configHash binds lendPrice, all 8 Terms, all 4 Limits. C2 FlGate refuses FL while SET_TERMS or SET_LIMITS is pending; no pending kind can move the hash after the lower. C3 Known: a 2nd matured apply reverts an earlier-built affirm once per proposal; a signed FL file runs while its Safe nonce is unused: show worse. C4 The 2-argument open / extend forms leave a borrower unprotected vs the 3-argument hash-bound forms: show a loss beyond maxPay / minOut.

## KNOWN (as written not a finding; worse than written is one)
README:700 (every applied change closes new loans), README:713 (a second matured change), README:717 (FL file). The site must call the 3-argument forms. Earlier: 157d860f-dc22-4fa5-9ce4-a1683d3da28c, 4d56c477-4266-4883-bf12-a7783bc8b0c8. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
