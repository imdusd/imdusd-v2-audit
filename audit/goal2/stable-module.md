# Audit goal 2 sheet `stable-module`

StableModule (1:1 mint/redeem against approved stablecoins with a yield vault per leg): `rebalance` re-reads the vault after a deposit (SDC-1); `redeem` prices on the pre-pull liquidity (SEL-1); SET_BAND to a new feed closes the band until `poke` after `reopenDelay` (SRBG-1).

Items on this sheet: stable-module-math, stable-module-order, stable-module-econ. Read the goal's objective for the commit, method, threat model and output; your
item's brief gives your lens. This sheet is audited material: a statement here that does not match the code at the
commit is itself a finding (report it refuted, with file:line).

## WHAT CHANGED SINCE ff1c192
src/peg/StableModule.sol `rebalance` (:334-376; the post-deposit read :357-362), `redeem` (:229-295; `liquidWad` before the pull :240-243, refusal :254-255), `_apply` class 4 SET_BAND (:997-1006).

## FILES
src/peg/StableModule.sol, src/peg/ (adapter), src/hub/MinterHub.sol (mint/burn/reportLoss/restore), src/peg/PegHook.sol (sink)

## WRITERS AND READERS
- `l.booked` written in `rebalance` (:356), `_pull` (:779), `_harvest` (:821), `abandonVault` (:435), SET_YIELD apply (:993). `l.bandClosed` / `l.goodSince` written by `poke` (:296-310) and SET_BAND apply (:1003); read by `mintOpen` (:465-468) and `_mintState` (:699-700).
- Exits: `redeem` pays idle then vault liquidity (`_pull` :773); fees `_exitFee` (:514), `_exitOut` (:539); caps `_spendDaily` (:762), `_most` (:749).
- Mints: `mint` (:197-227) -> `hub.mint` (:221); burns `hub.burn` (:285, :846).

## EXISTING TESTS
test/unit/GoalEStable.t.sol (12: SDC-1, SEL-1, SRBG-1), test/unit/StableModule.t.sol, test/invariant/StableInvariants.t.sol, test/unit/AuditW7JudgeStable*.t.sol, test/fork/StableModule.fork.t.sol, test/fixtures/stable-module/mutants.py.

## PROPERTIES
P1 A leg never books a deposit into a vault that cannot read and release it now (within 1 ppm), whether a vault was booked before or not (fresh or successor vault), in any order of SET_YIELD apply, deposit and rebalance in one block.
P2 An exit is priced on the liquidity `quoteRedeem` saw; the vault's rounding unit is the exiter's, never the leg's (R >= minted is never opened by an exit).
P3 After SET_BAND moves a leg to a new feed, minting on that leg stays closed until `poke` has seen the new feed in band for `reopenDelay`, whoever applies the change and whenever.
P4 Conservation: idle + vault (owned) >= minted / scale is never broken by rebalance, redeem, harvest or a governed change.

## CLAIMS TO CHECK
C1 SDC-1 check (:362: `(b - s.vault) * 1e6 > b || dep > s.vaultLiquid + dep / 1e6`): show an underflow, a vault that passes it and still cannot release the deposit in the next block, or an honest high-utilisation vault refused (liveness).
C2 A stranger can make one `rebalance` revert `Impaired` by taking the vault's liquidity out in front (README:770-771): show it halts the leg, moves booked value, or blocks exits.
C3 SEL-1: show an exit where pricing on pre-pull liquidity pays MORE than `quoteRedeem` returned in the same state, or where the post-pull caps let the P1 trim be skipped.
C4 SRBG-1: the class-4 close emits `BandSet`, not `BandClosed` (README:768-769); show a SET_BAND with the SAME feed that should close the band and does not, or a band reopened by `poke` before `reopenDelay` on the new feed.
C5 A toll arrival from `PegHook.sweep` (stable without a mint) changes the leg's owned value: show a sequence where it changes a quote mid-block so an actor gains from sweeping in front of an exit or mint.
C6 COMPLETE LIST: every write of `booked`, `minted`, `idle` and the vault balance is listed above; grep src/peg/StableModule.sol.

## KNOWN (as written not a finding; worse than written is one)
README:768-769 (SRBG-1 BandSet), README:770-771 (SDC-1 liveness), the wave-7 stable module lines in README:887-947. Earlier: goal 1 92cb2435-fd3a-425b-a14f-87b2d077932f (SDC-1, SEL-1, SRBG-1; items stable-*), wave 7 dcd31c11-b5c5-4adc-b2ab-4faaa50f4e1b, wave 6 21f26e7b-8e02-4b00-a41f-7fc0f98e4a6e. README lines are cited by number at this commit; a line written for code that has since moved or changed covers nothing. Every README 'Known issues' line for these files is known too, as written.

## PROOF STANDARD
Through your lens. A finding is a failing Foundry test you ran (source and result). A holds answer needs a fuzz or
invariant test over the property: at least 256 runs, several transactions in one block and across consecutive blocks,
governance applied by any account in front, with reach counts and at least 5 orderings tried; otherwise not-checked. Each
[fork] / [data] claim: say RAN (block, RPC) or NOT RUN.
