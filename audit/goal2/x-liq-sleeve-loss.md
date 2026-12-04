# Audit goal 2 sheet `x-liq-sleeve-loss`

Shared state: a liquidation's bad debt, the sleeves' imdUSD and collateral, `badSince`, the edge sleeve's claim windows, the Treasury's cover. Side A: core and house Liquidators (standing bid gated by `q.agree` at the bound skew, caller path with bounds, `_cover`). Side B: Backstop sleeves (openBid, closeBid, lastHigh, dust rule) and the house edge first loss (report, in kind, waits).

Items on this sheet: x-liq-sleeve-loss. Read the goal's objective for the commit, method, threat model and output; your
item's brief gives your lens. This sheet is audited material: a statement here that does not match the code at the
commit is itself a finding (report it refuted, with file:line).

## WHAT CHANGED SINCE ff1c192
Bound skew in the standing-bid gate, `paid`, HEFL-1 / HEFL-2, CBS-2.

## FILES
src/Liquidator.sol, src/house/Liquidator.sol, src/backstop/Backstop.sol, src/house/backstop/Backstop.sol, src/house/LedgerSettlement.sol, src/house/Ledger.sol, src/Treasury.sol, src/house/Treasury.sol

## WRITERS AND READERS
- Standing bid: `bite` -> `this.standingBid` in try (gate src/Liquidator.sol:137, try :147-155; house gate src/house/Liquidator.sol:175, try :185-193) when the type has a sleeve and `q.agree` (bound skew).
- House loss path: `liquidatePosition` books bad debt and `badSince` (src/house/LedgerSettlement.sol:145-146) -> Liquidator `_cover` -> `try ledger.reportLoss` -> Treasury.coverBadDebt -> edge Backstop.coverBadDebt (imdUSD, then in kind inside `reporting`).
- `lastHigh` written at `closeBid` (src/house/backstop/Backstop.sol:603) and every conversion step (:827).

## EXISTING TESTS
test/unit/StandingBid.t.sol, test/unit/AuditD1BidFallback.t.sol, test/house/unit/GoalDEdgeFirstLoss.t.sol, test/house/unit/GoalDEdgeSkipRules.t.sol, test/unit/GoalDSleeveDust.t.sol, test/unit/BackstopPanel.t.sol.

## PROPERTIES
P1 For every liquidation, standing bid payment + caller payment + sleeve first loss + Treasury cover + hub share equals the loss, in every order of the acts that follow it in one block or across blocks.
P2 No depositor exits a sleeve between a loss and its cover with value that should have paid it.
P3 A kinder governed change (lower skew) never moves a liquidation from the standing bid to a worse outcome for the sleeve's depositors or the borrower.

## CLAIMS TO CHECK
C1 The standing bid runs only while `q.agree` at the BOUND skew (gate src/Liquidator.sol:137; the self-call :147-155): show a skew change (inside RISK_GRACE) that switches a liquidation between the bid and the caller path to the sleeve's or the borrower's loss.
C2 `badSince` (house) and a standing bid by the edge sleeve in the same transaction: show a report in the same block that extends or revives a claim window (HEFL-1) or a sleeve exit between the loss and the report.
C3 CBS-2 residual vs a bid: show a `closeBid` priced on a stale `lastHigh` that lets a depositor exit at a dust-zeroed value.
C4 `_cover`'s gas floor (COVER_MIN_GAS) and the try around the Treasury: show a caller-chosen gas that leaves a covered-able loss booked and a sleeve withdrawal possible before anyone's cover.

## KNOWN (as written not a finding; worse than written is one)
README:706-709, README:723-727, house first-loss lines (see the house-first-loss sheet). Earlier: goal 1 92cb2435-fd3a-425b-a14f-87b2d077932f (HEFL-1/2, CBS-2; items core-liquidation, house-edge-first-loss, house-backstop-sleeve). README lines are cited by number at this commit; a line written for code that has since moved or changed covers nothing. Every README 'Known issues' line for these files is known too, as written.

## PROOF STANDARD
Through your lens. A finding is a failing Foundry test you ran (source and result). A holds answer needs a fuzz or
invariant test over the property: at least 256 runs, several transactions in one block and across consecutive blocks,
governance applied by any account in front, with reach counts and at least 5 orderings tried; otherwise not-checked. Each
[fork] / [data] claim: say RAN (block, RPC) or NOT RUN.
