# Audit goal 2 sheet `x-gov-apply-readers`

Shared state: every governed number (48 h timelock, applied by ANY account within 14 days of its ETA) that a liquidation, a health check or a stock price reads. Side A: Parameters (core and house), MarketCalendar2, StockOracle's forced release, MorphoLender, MinterHub. Side B: core and house Liquidators and Ledgers, Morpho Blue via StockOracle, the sleeves' standing bids.

Items on this sheet: x-gov-apply-readers. Read the goal's objective for the commit, method, threat model and output; your
item's brief gives your lens. This sheet is audited material: a statement here that does not match the code at the
commit is itself a finding (report it refuted, with file:line).

## WHAT CHANGED SINCE ff1c192
The versioned record (core and house), GLP-6, GLP-4/5, SMF-1 after a forced release, SET_SAVINGS_SHARE / SET_EDGE_PREMIUM accrual.

## FILES
src/ParametersRules.sol, src/house/ParametersRules.sol, src/Governed.sol, src/GovernedByKind.sol, src/stocks/MarketCalendar2.sol, src/stocks/StockOracle.sol, src/morpho/MorphoLender.sol, src/hub/MinterHub.sol, src/Liquidator.sol, src/house/Liquidator.sol, src/LedgerSettlement.sol, src/house/LedgerSettlement.sol

## WRITERS AND READERS
Governed numbers that reach a liquidation, and how (from the code at the commit):
- Versioned (bind after RISK_GRACE if harsher): mat, chop, skew, yieldFee, targetBuffer, dust (core and house; mat not on NHI types).
- Not versioned, read at once: `cut`, `chip` (penalty split), `rateFloor` (borrow; house `lift`; GLP-7 on borrow), `cap`, `line`, `pegFloor`, `unbackedBrake`, `exoticMargin`, `savingsShare` (accrued first), house `edgePremium` (accrued first), `maxLull` (at the mark), house depth rule (lines), calendar days and offsets (stock sessions), StockOracle `forceRelease` (anyone after 48 h), MorphoLender APPROVE / RAISE_CAP, hub caps and RELEASE_RESERVE.

## EXISTING TESTS
test/invariant/GovGraceInvariants.t.sol, test/house/invariant/HouseGovGraceInvariants.t.sol, test/unit/GoalFixA.t.sol, test/house/unit/GoalFixAHouse.t.sol, test/unit/GoalDLenderRefuse.t.sol, test/unit/GoalDCalendarOffsets.t.sol, test/unit/AuditGoalStocks.t.sol.

## PROPERTIES
P1 No governed change, applied by any account at any moment of its 14-day window, makes a healthy position (core, house or a Morpho stock market) liquidatable in the applying block or before its stated grace.
P2 Every governed number a liquidation reads is either versioned with RISK_GRACE or listed in README as read at once, with its effect bounded as written.

## CLAIMS TO CHECK
C1 COMPLETE LIST: the list under WRITERS AND READERS is every governed number on a liquidation path; grep every `_apply` in src/ (deployed parts) and show one more.
C2 A `cut` or `chip` raise applied in front of a STANDING-BID liquidation (paid 0, no `minPaid`; gate src/Liquidator.sol:137, self-call :147-155): show the sleeve's depositors lose more than README:702-705 states.
C3 A matured SET_DAYS / SET_OFFSETS applied by anyone moves a Morpho stock market from Closed to REGULAR or changes `openTime` for the Stale test (src/stocks/StockOracle.sol:230-232): show a liquidation at a price the old calendar would refuse.
C4 `forceRelease` by anyone after 48 h (src/stocks/StockOracle.sol:305): show a liquidation in the release block at a price SMF-1 means to refuse.
C5 A MorphoLender APPROVE or RAISE_CAP applied by anyone in front of the allocator's `supply`: show lender principal placed in a market the Safe meant to refuse, beyond `refuse`'s cure.
C6 Bundles: the applier also liquidates in the same transaction (the GLP-1 shape) for every kind in the list: show one where P1 fails.
C7 WRONG-ASSUMPTION: between a governed apply and a liquidation, only the position's bound record reaches its liquidation health. Any account can settle a position in between (`harvest`, a redemption's harvest, `addFor` / `repayFor`, `accrue`, house `lift`, Pulse pokes, `Liquidator.tick`) and some of those read the STORED Risk or quote (see the liq-record-core and liq-record-house reader lists): show any non-owner settle that uses stored numbers and moves a position across its bound-record line inside RISK_GRACE (the harvest price was one, now fixed: liq-record-core C3, liq-record-house C9).
C8 WRONG-ASSUMPTION, now a FIXED-BEHAVIOUR claim: "moving a read from the stored record to the position's bound record changes only the number it returns, never whether it reverts; every path that read the stored quote through a try (`_quote`, src/LedgerBase.sol:236, src/house/LedgerBase.sol:286) keeps its liveness when it reads the bound quote" (the harvest's bound read is now in a try: src/LedgerBase.sol:410-415, src/house/LedgerBase.sol:450-455). Show a feed, trait or aggregator read inside `quoteAt` gated by the skew (house `FeedTraits.converged` under `agree`, src/house/Pricer.sol:128-129, :151, `proven` / `attested` when the legs disagree, :132-139; core `_depegged` under `agree`, src/Pricer.sol:90) that reverts at the bound skew while the stored quote was priced, and a repay, deposit, `repayFor`, `addFor`, harvest or `setRate` it blocks. Paths that need a price (liquidation, `healthy` / `liquidationNeed`, Liquidator `clear`, SeatJoin / StockJoin `cancel` and `reopen`) refuse in that state, as they refuse unpriced (stated).

## KNOWN (as written not a finding; worse than written is one)
README:697-720, README:833-837, README:820-823. Earlier: goal 1 92cb2435-fd3a-425b-a14f-87b2d077932f (GLP-1..7; item gov-live-positions). README lines are cited by number at this commit; a line written for code that has since moved or changed covers nothing. Every README 'Known issues' line for these files is known too, as written.

## PROOF STANDARD
Through your lens. A finding is a failing Foundry test you ran (source and result). A holds answer needs a fuzz or
invariant test over the property: at least 256 runs, several transactions in one block and across consecutive blocks,
governance applied by any account in front, with reach counts and at least 5 orderings tried; otherwise not-checked. Each
[fork] / [data] claim: say RAN (block, RPC) or NOT RUN.
