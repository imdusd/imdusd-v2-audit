# Audit goal 2 sheet `liq-record-house`

IMD house twin of the versioned record: NHI-linked types (mat from the NHI leaf, not versioned), the grace at the mark vs `maxLull` (GLP-6), `lift`, SET_EDGE_PREMIUM settling interest first, the depth bound (GPA-1), the auction `settle` path.

Items on this sheet: liq-record-house-math, liq-record-house-order, liq-record-house-econ. Read the goal's objective for the commit, method, threat model and output; your
item's brief gives your lens. This sheet is audited material: a statement here that does not match the code at the
commit is itself a finding (report it refuted, with file:line).

## WHAT CHANGED SINCE ff1c192
Same versioning as the core with an `nhi` flag (src/house/ParametersRules.sol:172 `_bindAt`, :200 `_harsher` (mat ignored on NHI types), :207 `_version`, :220 `_accrueAll`); `boundRisk` zeroes mat on NHI types (src/house/Parameters.sol:363-376) and `_liqQuote` substitutes the quote's live mat (src/house/LedgerBase.sol:575-583); `Pricer.liqQuote` / `nhiLull` / `quoteAt` (src/house/Pricer.sol:91, :97, :105); bite's grace `min(graces[id].end, m.at + pricer.nhiLull(ilk))` (src/house/Liquidator.sol:154) with `maxLull` applied once at `bark` (:113-127); SET_EDGE_PREMIUM accrues every type first (src/house/ParametersRules.sol:370-374); depth bounded to uint128 at genesis (src/house/Parameters.sol:99-102) and SET_DEPTH (src/house/ParametersRules.sol:69-72); bounds on `bite/liquidate` (src/house/Liquidator.sol:141, :256).

## FILES
src/house/ParametersBase.sol, src/house/ParametersRules.sol, src/house/Parameters.sol, src/house/Pricer.sol, src/house/LedgerBase.sol, src/house/Ledger.sol, src/house/LedgerSettlement.sol, src/house/Liquidator.sol, src/house/seats/SeatJoin.sol

## WRITERS AND READERS
- `boundRisk` readers: src/house/LedgerBase.sol:448 (`_harvest`: fee and skew, `quoteAt` in a try :450-455), :580 (`_liqQuote`), src/house/Pricer.sol:92 (`liqQuote`), src/house/Parameters.sol:355 (`liqRisk`). `liqRisk` readers: src/house/seats/SeatJoin.sol:660 (chop); src/house/stocks/StockJoin.sol:190 (not deployed on day 1).
- `liqQuote` reader: src/house/Liquidator.sol:322 (`_requireUnhealthy`, used by `bark`, `bite`, `settle`). `_liqQuote` readers: src/house/LedgerSettlement.sol:93, src/house/Ledger.sol:565.
- Stored-quote readers: `_quote` (src/house/LedgerBase.sol:286 -> src/house/Pricer.sol:84) in `adjust` (src/house/Ledger.sol:215), `harvest` (:175) and `setRate` (`priced` only inside `_harvest`, as in the core); src/house/Liquidator.sol:269, :298 (`tick`, `priced` only); src/house/backstop/PricerOracle.sol:54, :85 (a sleeve's valuation of its tokens). Stored-Risk readers: src/house/Pricer.sol:107; src/house/LedgerSettlement.sol:59 (`lift`, rateFloor), :87, :244; src/house/Ledger.sol:212; src/house/backstop/PricerOracle.sol:70 (stored skew); src/house/seats/SeatJoin.sol:731 (`collect`, stored yieldFee).
- `graces[id]` written by `bark` (src/house/Liquidator.sol:119-123); read by `bite` (:154). `maxLull` written by SET_MAX_LULL (src/house/ParametersRules.sol:330-333) and `setGenesisMaxLull` (src/house/Parameters.sol:73).
- `edgePremium` written by SET_EDGE_PREMIUM (:370-374, accrues first) and `lowerEdgePremium` (src/house/Parameters.sol:168, instant, no accrue); read by `_mintInterest` (src/house/LedgerBase.sol:325). The house `savingsShare` (src/house/ParametersRules.sol:326-329) is read by no money path (house interest is booked, src/house/LedgerBase.sol:321-329).

## EXISTING TESTS
test/house/unit/GoalFixAHouse.t.sol (7 tests: GLP-1h/2h/3h, GLP-6, edge premium), test/house/unit/GoalFixD1HarvestHouse.t.sol (4 tests: a stranger's harvest, addFor, repayFor after a skew raise), test/house/unit/GoalFixD2BoundQuoteHouse.t.sol (5 tests: the owner's repay, repayFor, addFor and a stranger's harvest with a trait read failing at the bound skew, each failed before the try), test/house/invariant/HouseGovGraceInvariants.t.sol (I1-I4, as the core's), test/house/unit/GoalDHouseSameRate.t.sol, test/house/unit/GoalDDepth.t.sol (GPA-1), script/house/mutate-house.py (rows A-*).

## PROPERTIES
P1 A matured governed change applied by any account at any moment never makes an open house position liquidatable, nor liquidated for more, before RISK_GRACE, except through the NHI leaf's own value on an NHI-linked type (README:774-780).
P2 A grace set at `bark` is never shortened by a governed change (SET_MAX_LULL) whoever applies it; only the NHI schedule falling shortens it; a re-mark never extends a grace past `maxLull` at its own mark.
P3 On `bite/liquidate(id, minPaid, maxRepaid)` the payer's receipt and repayment are bounded or the call reverts; the auction path (`settle`, src/house/Liquidator.sol:236-249) is callable only by the type's join.
P4 SET_EDGE_PREMIUM never re-prices interest accrued before its apply; the edge sleeve and the Treasury split each accrual at the premium in force when it accrued.
P5 depthK x depth never overflows in `depthRule` / `depthLine` for any accepted value.
P6 Liveness: a repay, a deposit, `addFor` / `repayFor` or a harvest never reverts because a price read (stored or bound) reverts or is unpriced, and the harvest inside any other touch (a rate change, a borrow) adds no revert of its own; the harvest then keeps its mark and runs at a later touch.

## CLAIMS TO CHECK
C1 On an NHI-linked type `_harsher` ignores mat and `boundRisk` returns mat 0, replaced by the quote's live mat (src/house/LedgerBase.sol:582): show a SET_RISK on an NHI type, applied by anyone, that liquidates a position inside RISK_GRACE beyond what the NHI leaf alone allows.
C2 GLP-6 (src/house/Liquidator.sol:154): show an order of [bark at a high NHI, NHI falls, SET_MAX_LULL applied, mark expires, re-bark inheriting the grace end (:121-122)] where a running grace ends earlier than its stored end other than through the NHI schedule, or a re-bark that outlives `maxLull`.
C3 `nhiLull` (src/house/Pricer.sol:97-102) ignores staleness; a stale NHI makes the quote unpriced: show a stale, non-zero NHI that lets `bite` pass the grace check and settle at a price.
C4 `lift` (src/house/LedgerSettlement.sol:57-66) is permissionless and moves a position under the stored floor at once (README:715-717): show it changes health in the applying block, or that a stranger can `lift` a position inside its RISK_GRACE so that faster interest makes it liquidatable before the grace a matching core change would give.
C5 `lowerEdgePremium` (src/house/Parameters.sol:168) does not accrue first (README:718): show that the instant lower moves more than the edge sleeve's share of interest accrued since the last accrual (bound it).
C6 SeatJoin reads `liqRisk` chop (bound) at :660 but `collect` reads the stored yieldFee at :731 (README:713-714): show any SeatJoin money path that reads a stored liquidation field and moves a borrower's collateral or credit before RISK_GRACE.
C7 GPA-1: every route that writes `depth` or `depthK` (genesis :93-100, SET_DEPTH :69-72 and :341-346, SET_DEPTH_K, `lowerDepthK`, `postLowerDepth`, SET_DEPTH_LEG via ImdDepth) is bounded so `depthRule` cannot overflow: show one that is not.
C8 COMPLETE LIST: the readers under WRITERS AND READERS are every house read of a liquidation field; grep `storedRisk`, `params.risk(`, `targetBuffer` in src/house/ (deployed parts only).
C9 FIXED BEHAVIOUR (the house twin of the core's stranger harvest): the house `_harvest` (src/house/LedgerBase.sol:419-466) prices the yield at the position's bound skew and fee (:448-456), as `_afterHarvest` (:485) does for `healthy` (`_liqView`, src/house/Ledger.sol:557-567): show a touch by any account other than the owner (`harvest` src/house/Ledger.sol:172, `addFor`, `repayFor`, a relayed signature, `lift` combined with one) after which a position the bound view called healthy is unhealthy at unchanged prices inside RISK_GRACE. FIXED BEHAVIOUR (D2): the bound `quoteAt` can revert while the stored quote was priced (the house `quoteAt` reads `FeedTraits.converged` only when the legs agree at the given skew, src/house/Pricer.sol:128-129, :151, and `proven` / `attested` only when they disagree, :132-139; a skew lowering postponed behind a pending harsher change leaves the bound skew above the stored one, src/house/ParametersRules.sol:172), so `_harvest` reads it through a try (src/house/LedgerBase.sol:450-455) and keeps the mark, as `_quote` (:286-291) does for the stored quote: show a repay, deposit, `addFor` / `repayFor`, harvest or `setRate` that reverts because of the bound read. Liquidation reads the bound quote directly (`_liqQuote` :575-583) and refuses in that state (stated).

## KNOWN (as written not a finding; worse than written is one)
README:697-705, README:706-709, README:713-714 (SeatJoin stored yieldFee), README:715-717 (house lift instant), README:718 (lowerEdgePremium), README:719-720 (GLP-6), README:774-780 (swarm-leaf two-cap bounds, NHI). Earlier: goal 1 92cb2435-fd3a-425b-a14f-87b2d077932f (GLP-1h/2h/3h, GLP-6, HPL-F2/GPA-1), wave 7 4d56c477-4266-4883-bf12-a7783bc8b0c8. README lines are cited by number at this commit; a line written for code that has since moved or changed covers nothing. Every README 'Known issues' line for these files is known too, as written.

## PROOF STANDARD
Through your lens. A finding is a failing Foundry test you ran (source and result). A holds answer needs a fuzz or
invariant test over the property: at least 256 runs, several transactions in one block and across consecutive blocks,
governance applied by any account in front, with reach counts and at least 5 orderings tried; otherwise not-checked. Each
[fork] / [data] claim: say RAN (block, RPC) or NOT RUN.
