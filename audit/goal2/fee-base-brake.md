# Audit goal 2 sheet `fee-base-brake`

`ImdUSD.feeBase()`: lows stored as supply + 1 so a later zero is a record (BFB-2); the core brake checked before a borrow's own fee and premium mints (brake-exotic-margin F1); the Redeemer's zero fee base = capped fee; the third fee-free route (Morpho allocator, BFB-1, stated).

Items on this sheet: fee-base-brake-math, fee-base-brake-order, fee-base-brake-econ. Read the goal's objective for the commit, method, threat model and output; your
item's brief gives your lens. This sheet is audited material: a statement here that does not match the code at the
commit is itself a finding (report it refuted, with file:line).

## WHAT CHANGED SINCE ff1c192
src/ImdUSD.sol `feeBase` (:225-237) and `_noteStart` (:264-277): `at = rec == 0 && pre == 0 ? 0 : min(pre, LOW_MASK - 1) + 1`; src/Ledger.sol:222-227 `_checkBrake()` before the upfront fee (was after the borrow); src/LedgerSettlement.sol:245 before the premium mint; src/Redeemer.sol:139-145 (`supplyBefore == 0 ? FEE_CAP`), :151-153; NatSpec only in src/morpho/MorphoLender.sol:53-56 (BFB-1).

## FILES
src/ImdUSD.sol, src/LedgerBase.sol (_checkBrake :324-350, unbacked :221), src/Ledger.sol, src/LedgerSettlement.sol, src/Redeemer.sol, src/hub/MinterHub.sol (unbacked, exoticUnbacked), src/house/LedgerBase.sol (house brake :386)

## WRITERS AND READERS
- `_lows` written only by `_noteStart` (src/ImdUSD.sol:264-277), called from `_update` (:241-257) on the first mint or burn of a transaction; `TX_SUPPLY_SLOT` (transient) written there too and read by `circulating()` (:184-190).
- `feeBase()` readers: src/LedgerBase.sol:348 (`_checkBrake`), src/Redeemer.sol:139 (base-rate rise), :151 (`_fee`). `circulating()` readers: `feeBase`, src/LedgerBase.sol:286 (savings uptake).
- `_checkBrake` callers: src/Ledger.sol:227 (borrow), src/LedgerSettlement.sol:245 (charged setRate). Its inputs: `totalBadDebt`, the Treasury's imdUSD (:326), `hub.unbacked()`, `hub.exoticUnbacked()`, `params.exoticMargin()`, `params.unbackedBrake()`.
- Mints to the Treasury before the brake in the same borrow: `_accrue` -> `_mintInterest` at the top of `_adjust` (src/Ledger.sol:198; `_accrue` src/LedgerBase.sol:259, `_mintInterest` :274-300).

## EXISTING TESTS
test/unit/GoalDFeeBase.t.sol (testFuzz_feeBaseMatchesModel, test_C4_zeroRecordRecursAfterLaunch), test/unit/GoalDBrakeExotic.t.sol, test/unit/GoalDRedeemPause.t.sol (test_BFB2_zeroFeeBaseRedeemsAtTheCap), test/unit/GoalDLenderRoundTrip.t.sol (BFB-1 bound), test/unit/AuditW3FeeBase.t.sol, test/unit/AuditW2RedeemFeeBase.t.sol, test/unit/FixReview2D1BrakeRefill.t.sol, test/unit/FixReviewD1BrakeRoundTrip.t.sol.

## PROPERTIES
P1 `feeBase()` <= `circulating()`, and supply minted in a bucket never counts in it before it has stood across a bucket boundary, in any order of mints and burns across transactions and blocks; a supply of 0 at a transaction's start after the chain's first mint or burn is a record like any other low.
P2 Only the chain's first mint or burn ever opens the launch window (no record, `circulating()` read).
P3 A borrow or a charged rate change is refused when the unbacked supply already exceeds unbackedBrake x feeBase before that call's own new-debt mints: no imdUSD minted FOR this call's new debt (its upfront fee, its premium) counts as cover for its own check; interest accrued on existing debt counts as cover whoever's call mints it (it is owed already, and anyone's `accrue(ilk)` one transaction earlier leaves the same Treasury balance), by design.
P4 A redemption never pays less than the capped fee while `feeBase()` reads 0, and the base-rate rise never divides by a supply that includes this block's fresh mints.

## CLAIMS TO CHECK
C1 Encoding: fuzz `_noteStart` / `feeBase` against a reference model over supplies near 0, 1, LOW_MASK - 1 and LOW_MASK, bucket edges and `rec == 0` / `pre == 0` mixes: show a read above the true lowest transaction-start supply of the current and previous bucket, or a reopened launch window after launch.
C2 WRONG-ASSUMPTION: the brake now runs before the upfront fee, but `_accrue` at the top of `_adjust` mints the type's accrued interest to the Treasury first (`_accrue` src/LedgerBase.sol:259 -> `_mintInterest` :274), and `_checkBrake` counts the Treasury's imdUSD as cover (:326): show a borrow, or anyone's `accrue(ilk)` in front of it, that passes the brake only because of interest minted in that transaction, beyond the interest borrowers truly owe.
C3 The setRate premium path checks the brake before `_mintInterest(premium)` (src/LedgerSettlement.sol:245-247): show any other new-debt path (openFor/borrowFor via `execute`, the house borrow at src/house/Ledger.sol:292) where a mint to the Treasury precedes the brake read in the same call.
C4 Redeemer: `supplyBefore == 0 ? FEE_CAP` (src/Redeemer.sol:142-145) and `_fee` (:151-153): show a redemption that pays less than the cap while `feeBase()` reads 0, or one that divides by zero elsewhere.
C5 Fee-free routes lower `feeBase()` for gas only and never raise it (README:728-731): show a minter (hub spokes, bridge, Migrator, Morpho allocator, flash mint) whose two-transaction round trip RAISES `feeBase()` or lowers it outside the stated bounds.
C6 Flash mints are mints (src/ImdUSD.sol:241-257, :282-300): show a flash-minted amount reaching `circulating()` or `feeBase()` within its transaction.

## KNOWN (as written not a finding; worse than written is one)
README:728-731 (third fee-free route), README:732-735 (a later zero is a record), the fee-base NatSpec src/ImdUSD.sol:192-224 (round trip over two transactions). Earlier: goal 1 92cb2435-fd3a-425b-a14f-87b2d077932f (BFB-1, BFB-2, brake-exotic-margin F1; items brake-fee-base, brake-exotic-margin), wave 7 d9aa6add-e480-4950-b01a-ab91f039f97c. README lines are cited by number at this commit; a line written for code that has since moved or changed covers nothing. Every README 'Known issues' line for these files is known too, as written.

## PROOF STANDARD
Through your lens. A finding is a failing Foundry test you ran (source and result). A holds answer needs a fuzz or
invariant test over the property: at least 256 runs, several transactions in one block and across consecutive blocks,
governance applied by any account in front, with reach counts and at least 5 orderings tried; otherwise not-checked. Each
[fork] / [data] claim: say RAN (block, RPC) or NOT RUN.
