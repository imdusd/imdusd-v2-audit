# Audit goal item `core-ledger-positions`

Area: Core Ledger positions: borrow, repay, withdraw, accrual, the borrower-set rate (setRate, rateFloor, cooldown premium), dust.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/Ledger.sol (_adjust, open, adjust, execute, addFor, repayFor, setRate, accrue), src/LedgerSettlement.sol (setRate), src/LedgerBase.sol (_accrue, _record, _debtOf, _upfrontFee, _premium, RATE_COOLDOWN, _checkLines), src/PositionNFT.sol, src/Join.sol, src/SortedPositions.sol

## PROPERTIES
P1 Per type at rest: ilk.debt >= the sum of position debts (the aggregate rounds up), weighted == sum debt_i x rate_i, ilk.collateral == sum position collateral; each Join holds sum position collateral + owedToTreasury. P2 At cap 0, frozen, braked, unpriced, loss or not: a borrower repays in full or down to dust and withdraws everything once repaid. P3 setRate (owner, or an operator with SET_RATE) keeps a rate in [rateFloor, MAX_RATE]; a change within RATE_COOLDOWN adds exactly RATE_COOLDOWN of interest at the old rate, only the owner may pay it, and it is then checked as new debt (line, brake, borrowable and agree, health at the market low: not at the borrow-price cap, which measures only a borrow and a ratio-lowering withdrawal); no rate change moves collateral or health except by that premium. P4 Every debt increase pays the upfront fee (RATE_COOLDOWN at the type's average rate) and, inside a charged change's cooldown, the premium at premiumRate. P5 Ledger and LedgerSettlement share one storage layout (delegatecall).

## CLAIMS TO CHECK
C1 ALL writes of a position's recorded debt: _adjust (borrow + upfront fee + cooldown premium, repay), setRate's premium, _harvest's credit, redeemPosition, liquidatePosition; accrual is read lazily (_debtOf) and recorded by _record. No other. C2 Interest accrual rounds toward the protocol on every path (no 1-wei borrow / repay / setRate loop gains). C3 A PositionNFT transfer mid-block cannot move debt without collateral or bypass health; a fresh salt, a reopen at another rate or a dust reopen plus top-up costs at least what README:1249 and LedgerBase's RATE_COOLDOWN note state. C4 Known by design: a raised rateFloor leaves existing core positions below it (the core has no lift; only the house has one): show what that changes in redemption order or accrual beyond 'redeemed first'. C5 An operator with SET_RATE alone can never add debt (NotOwner on a charged change); show otherwise. C6 Layout check (AuditD1Layout) covers every delegatecall pair. C7 Known by design (Pricer and SET_CAP NatSpec): a charged rate change and a de-risking repay-and-withdraw are measured at low, never at Parameters.cap (neither is a borrow; a cap below market must not stop a borrower stepping back in the redemption order); show a cap-sheltered gain or a position left under its line at market. C8 ALL ways someone other than a position's owner changes it: liquidation, redemption, harvest, addFor (adds collateral), repayFor (repays), an operator acting on rights the owner granted, and the owner's signed openFor / borrowFor / permitOperator (token-authorizations P3); show another.

## KNOWN (as written not a finding; worse than written is one)
README:1249 (operator rate + 1 wei), README:1269 (rate floor 0 + borrowFor), README:1317 (gas-driven layout), README:1054 (no instant chain-line lower). Earlier: 5937da4b-ddc9-4719-b73c-de2ead491e25, d9aa6add-e480-4950-b01a-ab91f039f97c. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
