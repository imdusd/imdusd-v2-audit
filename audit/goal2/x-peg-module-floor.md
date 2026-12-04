# Audit goal 2 sheet `x-peg-module-floor`

Shared state: the imdUSD/USDC pool price, the stable module's reserve (where the toll is swept), and the Redeemer's floor. Side A: PegHook's path-averaged toll (a single dump pays the average, can print below $0.99 for a block). Side B: StableModule mint/exit and the core Redeemer, which README names as the floor.

Items on this sheet: x-peg-module-floor. Read the goal's objective for the commit, method, threat model and output; your
item's brief gives your lens. This sheet is audited material: a statement here that does not match the code at the
commit is itself a finding (report it refuted, with file:line).

## WHAT CHANGED SINCE ff1c192
Path-averaged toll (peg-toll-hook F1), SDC-1 / SEL-1 / SRBG-1 in the module.

## FILES
src/peg/PegHook.sol, src/peg/StableModule.sol, src/Redeemer.sol, src/Ledger.sol (redeemPosition), src/hub/MinterHub.sol

## WRITERS AND READERS
- Toll claims swept by anyone to `sink` = the stable module (src/peg/PegHook.sol:299-311), arriving as stablecoin or imdUSD with no mint.
- Module exits price on its own liquidity and fee curve (src/peg/StableModule.sol:229-295), not on the pool price; mints close when the leg's band closes.
- Redemption pays collateral at the type's payout price less a fee that rises with redeemed share of `feeBase` (src/Redeemer.sol).

## EXISTING TESTS
test/unit/GoalEPegToll.t.sol, test/unit/GoalEStable.t.sol, test/unit/Redemption.t.sol, test/fork/RobinhoodPeg.t.sol, test/utils/PegSystem.sol.

## PROPERTIES
P1 No sequence across the pool, the module and redemption, in one transaction or one block, nets an actor more than the fees and tolls it paid, at deploy config and every price the pool can reach.
P2 Toll proceeds reach the module whole and become reserve it owns; no actor can take them out other than through the module's priced exit.
P3 Below $0.99 the floor (module exit and redemption) holds at the prices README states, whatever single swap printed the pool there.

## CLAIMS TO CHECK
C1 One dump paying the path average prints below $0.99 for a block (README:763-764): show a profitable cycle (dump, redeem or module exit at the floor, buy back, or a liquidation priced off the pool) net of toll, module fee and redemption fee at deploy config.
C2 A sweep in front of an exit or mint changes the module's quote (owned value up, fee curve position): show an actor gaining by ordering `sweep` around its own module trade.
C3 The module's band reads its own feed, not the pool: show a state where the band is open at a pool price below the wall and module mints feed a pool push the toll no longer charges as before.
C4 Exact-output swaps pay the average rate on the input as settled (README:762): show an exact-output route through the pool and the module that pays less toll than the equivalent exact-input route by more than rounding.

## KNOWN (as written not a finding; worse than written is one)
README:757-771, README:742-744. Earlier: goal 1 92cb2435-fd3a-425b-a14f-87b2d077932f (peg-toll-hook F1, SDC-1, SEL-1), wave 7 dcd31c11-b5c5-4adc-b2ab-4faaa50f4e1b. README lines are cited by number at this commit; a line written for code that has since moved or changed covers nothing. Every README 'Known issues' line for these files is known too, as written.

## PROOF STANDARD
Through your lens. A finding is a failing Foundry test you ran (source and result). A holds answer needs a fuzz or
invariant test over the property: at least 256 runs, several transactions in one block and across consecutive blocks,
governance applied by any account in front, with reach counts and at least 5 orderings tried; otherwise not-checked. Each
[fork] / [data] claim: say RAN (block, RPC) or NOT RUN.
