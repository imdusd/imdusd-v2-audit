# Audit goal 2 sheet `house-first-loss`

The edge sleeve pays a type's bad debt first (imdUSD, then collateral in kind inside `Ledger.reportLoss`); a report that ended a real wait extends matured withdraw requests' claim window (HEFL-1: `badSince`, `owedStartedAt`); a held token with no price makes the report wait unless retired or dust (HEFL-2).

Items on this sheet: house-first-loss-math, house-first-loss-order, house-first-loss-econ. Read the goal's objective for the commit, method, threat model and output; your
item's brief gives your lens. This sheet is audited material: a statement here that does not match the code at the
commit is itself a finding (report it refuted, with file:line).

## WHAT CHANGED SINCE ff1c192
src/house/LedgerBase.sol:184-186 `badSince`; written at src/house/LedgerSettlement.sol:145 (liquidation, on the rise from 0) and :223 (writeOff); src/house/backstop/Backstop.sol: `owedStartedAt` (:171), the window rule in `withdraw` (:519-526), the report block in `coverBadDebt` (:645-654), the skip rule (:681-685); src/house/backstop/IBackstop.sol `badSince` in ILedgerCover.

## FILES
src/house/backstop/Backstop.sol, src/house/backstop/IBackstop.sol, src/house/backstop/PricerOracle.sol, src/house/LedgerBase.sol, src/house/LedgerSettlement.sol, src/house/Ledger.sol (reportLoss :401, reporting :420, _report :426, collectable :444, cover :380), src/house/Treasury.sol (coverBadDebt :121), src/house/Liquidator.sol (_cover)

## WRITERS AND READERS
- `badSince[ilk]` written: src/house/LedgerSettlement.sol:145, :223; read only by src/house/backstop/Backstop.sol:648.
- `owedEndedAt` / `owedStartedAt` written only in `coverBadDebt` (:648-653); read in `withdraw` (:522-525).
- `ilkState.badDebt` (house) written: :146 (liquidation), :224 (writeOff), src/house/Ledger.sol:383 (`cover`, by Treasury or sleeve).
- `coll[t]` (sleeve collateral) moved by `closeBid`, conversions, `claim`, the in-kind loop (:662-697).
- `_stillRetired` (:788) / `retire` (:296) / RETIRE_SLEEVE_TOKEN (governed, 48 h).

## EXISTING TESTS
test/house/unit/GoalDEdgeFirstLoss.t.sol (HEFL-1, testFuzz_HEFL2_waitSurvivesAStaleLeg), test/house/unit/GoalDEdgeSkipRules.t.sol (HEFL-2, dust, CBS-2), test/house/unit/AuditW7JudgeHouse.t.sol, test/house/unit/AuditW6JudgeHouse.t.sol, test/house/unit/Backstop.t.sol, script/house/mutate-house.py (house-backstop rows).

## PROPERTIES
P1 The edge sleeve's depositors never exit with collateral or imdUSD that owes a booked first loss on its live types (`owedBadDebt`), in any order of liquidation, report, cover, conversion and withdraw, in one block or across blocks.
P2 A request's claim window is extended only by a report that ended a wait that request actually sat through (booked in an earlier block, request claimable when it began); a same-transaction report, a zero-loss report or a stranger's report never extends or revives a window.
P3 The first loss passes to the Treasury and the hub only for a token the Safe retired or one that is dust at its last good price; no actor can make a material holding skip by holding its price unreadable.
P4 In-kind payment never exceeds what a cover would collect (`collectable`), priced at the oracle's low, rounded against the sleeve.

## CLAIMS TO CHECK
C1 `badSince` is written only when the type's bad debt rises from 0: show a sequence (cover partly, more loss, cover to 0, new loss in a later block) where `owedStartedAt` precedes every wait a request truly sat through, reviving a lapsed request.
C2 `owedStartedAt` merge rule (src/house/backstop/Backstop.sol:648-651): fuzz overlapping, disjoint and multi-type waits (two edge types with different `badSince`) against a model of "the request was claimable when its wait began": show a request granted a window it should not get, or denied one it should.
C3 HEFL-2 skip (:681-685): show a holding above DUST_VALUE at `lastHigh` that skips (e.g. `lastHigh` stale-low, CBS-2 residual), or a token whose price a pool mover with no key keeps unreadable across the Safe's 48 h RETIRE so the report never runs and edge withdrawals stay locked beyond README:978-990.
C4 A priced-but-refused token (`!ok && low != 0`) that is dust or retired is now skipped (it used to wait): show a material loss passing to the Treasury through that branch.
C5 The liquidation's own report runs inside `try ledger.reportLoss` (src/house/Liquidator.sol `_cover`): show a liquidation blocked, or bad debt left unreported with no later route, by a revert in the in-kind loop.
C6 WRONG-ASSUMPTION: `withdraw` checks `owedBadDebt() != 0` (:518) over live types only; a disabled type's losses are the Treasury's (:334): no proposal kind disables a sleeve listing, so the only actors are the Safe's instant `disableSleeveIlk` (src/house/Parameters.sol:180-186, which ends that type's first-loss cover by design, NatSpec :175-179) and the deployer's `disableIlk` before seal (src/house/backstop/Backstop.sol:278): show either, in front of a report, letting depositors exit with collateral owed to a loss of a type still listed, or a loss moving to the Treasury and the hub beyond what that NatSpec states.

## KNOWN (as written not a finding; worse than written is one)
README:978-987 (in-kind first loss can wait; HEFL-1 window), README:988-990 (a held token with no price waits unless retired or dust; HEFL-2), README:726-727 (house payouts wait with it), src/house/backstop/Backstop.sol:672-678 (a genuine rally past skew holds the report); README:1213-1219 are older lines that README:693-694 supersedes. Earlier: goal 1 92cb2435-fd3a-425b-a14f-87b2d077932f (HEFL-1, HEFL-2, CBS-2; item house-edge-first-loss), wave 7 4d56c477-4266-4883-bf12-a7783bc8b0c8, wave 6 ad4f75ab-8d61-4951-bc65-214951e52ac1. README lines are cited by number at this commit; a line written for code that has since moved or changed covers nothing. Every README 'Known issues' line for these files is known too, as written.

## PROOF STANDARD
Through your lens. A finding is a failing Foundry test you ran (source and result). A holds answer needs a fuzz or
invariant test over the property: at least 256 runs, several transactions in one block and across consecutive blocks,
governance applied by any account in front, with reach counts and at least 5 orderings tried; otherwise not-checked. Each
[fork] / [data] claim: say RAN (block, RPC) or NOT RUN.
