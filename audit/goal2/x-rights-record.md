# Audit goal 2 sheet `x-rights-record`

Shared state: a position's bound risk version (`p.version`), its rate and premium, its owner's rights. Side A: PositionNFT operators and signatures (epoch-bound). Side B: Ledger acts that rebind the version (risk-increasing adjust, charged setRate), GLP-7's floor move on a borrow, CLP-1's same-rate setRate, house `lift`.

Items on this sheet: x-rights-record. Read the goal's objective for the commit, method, threat model and output; your
item's brief gives your lens. This sheet is audited material: a statement here that does not match the code at the
commit is itself a finding (report it refuted, with file:line).

## WHAT CHANGED SINCE ff1c192
TA-1 epoch binding, GLP-1/2/3 versioning, GLP-7, CLP-1.

## FILES
src/PositionNFT.sol, src/house/PositionNFT.sol, src/Ledger.sol, src/LedgerSettlement.sol, src/house/Ledger.sol, src/house/LedgerSettlement.sol

## WRITERS AND READERS
- `p.version` written by src/Ledger.sol:311 and src/LedgerSettlement.sol:250 (house: src/house/Ledger.sol:322, src/house/LedgerSettlement.sol:272), reached by the owner, an operator with RIGHT_BORROW / RIGHT_WITHDRAW / SET_RATE, or a signed `borrowFor` / `openFor`.
- Rights: `_rightsFor` (src/Ledger.sol:337-343) maps an adjust to the rights it needs; `checkRights` (src/PositionNFT.sol:209).

## EXISTING TESTS
test/unit/GoalETokenAuth.t.sol, test/unit/GoalFixA.t.sol (test_GLP1_aBorrowAfterTheApplyBindsTheRaisedSkew), test/unit/GoalDLedgerPositions.t.sol, test/unit/AuditW1DeRiskNoRebind.t.sol.

## PROPERTIES
P1 A party the owner granted only a right to borrow, withdraw or set the rate cannot use it to give up the owner's RISK_GRACE on a pending harsher record beyond what that act itself requires.
P2 No right or signature acts after a change of hands; a transfer never carries a pending premium or cooldown to the new owner's cost beyond the stated rules.

## CLAIMS TO CHECK
C1 A 1-wei borrow by an operator (RIGHT_BORROW) or by a `borrowFor` signature rebinds the owner's position to a pending harsher version and, under the floor, moves its rate to the floor (GLP-7): show the owner made liquidatable inside the grace the untouched position would have had, and whether README:700-701 covers it.
C2 An operator holding SET_RATE: show a sequence (charged change by the owner, same-rate calls, borrows) that rebinds the version or keeps a premium alive against CLP-1.
C3 A position transferred while a pending harsher version is inside its grace: show the new owner's first act binding them to it without notice beyond README, or a pre-transfer signature reviving.
C4 House `lift` (anyone) on a position under the floor: show it combined with an operator's act to rebind or to make the position liquidatable sooner than the core twin allows.

## KNOWN (as written not a finding; worse than written is one)
README:697-705, README:715-717, README:842-843. Earlier: goal 1 92cb2435-fd3a-425b-a14f-87b2d077932f (TA-1, GLP-7, CLP-1; items token-authorizations, core-ledger-positions). README lines are cited by number at this commit; a line written for code that has since moved or changed covers nothing. Every README 'Known issues' line for these files is known too, as written.

## PROOF STANDARD
Through your lens. A finding is a failing Foundry test you ran (source and result). A holds answer needs a fuzz or
invariant test over the property: at least 256 runs, several transactions in one block and across consecutive blocks,
governance applied by any account in front, with reach counts and at least 5 orderings tried; otherwise not-checked. Each
[fork] / [data] claim: say RAN (block, RPC) or NOT RUN.
