# Audit goal 2 sheet `x-feeds-consumers`

Shared state: feed values and traits. Side A: core ProductFeed / RateFeed (now answering `converged`), house SwarmFeed leaves (remote window clock), SeatFeed (live-down / recorded-up), StockOracle (NotYet, SESSION_WAIT), house RateFeed. Side B: core Pricer, house Pricer (twin rule, traits), the sleeves' PricerOracle (dust rule, first loss in kind), Ledger harvest (rate), StableModule band, Morpho Blue, SeatJoin auctions.

Items on this sheet: x-feeds-consumers. Read the goal's objective for the commit, method, threat model and output; your
item's brief gives your lens. This sheet is audited material: a statement here that does not match the code at the
commit is itself a finding (report it refuted, with file:line).

## WHAT CHANGED SINCE ff1c192
Every feed change listed in the feed-guards, seat-feed-join and stock-oracle sheets.

## FILES
src/feeds/, src/house/feeds/, src/stocks/StockOracle.sol, src/Pricer.sol, src/house/Pricer.sol, src/house/backstop/PricerOracle.sol, src/backstop/, src/house/backstop/Backstop.sol, src/LedgerBase.sol, src/peg/StableModule.sol, src/house/seats/SeatJoin.sol

## WRITERS AND READERS
- Core Pricer reads `latestValue` / `isStale` (src/Pricer.sol:70-81) and a Chainlink peg aggregator (`_depegged`, :99-109); no trait.
- House Pricer reads traits (src/house/Pricer.sol:129, :151) and `attested` for the twin rule; PricerOracle (src/house/backstop/PricerOracle.sol) prices sleeve holdings at the stored skew (:70).
- Rates: `IRateSource(c.yieldRate).rate()` in core and house `_harvest`, `_afterHarvest`, `_blendMark`.
- StockOracle.price: Morpho Blue; SeatFeed: house Pricer, SeatJoin `takeFloor` (:606-607).

## EXISTING TESTS
test/house/unit/GoalDProvenFeeds.t.sol, test/unit/GoalDProductOverflow.t.sol, test/house/unit/GoalESeatFeedCap.t.sol, test/unit/AuditGoalStocks.t.sol, test/unit/GoalDSleeveDust.t.sol.

## PROPERTIES
P1 Every consumer reads a feed's failure (no value, stale, unpriced, a revert, an unreadable trait) as no price, and fails closed only where it should (borrow, liquidation), never on repay, deposit or redemption.
P2 A value one consumer reads as unpriced is never read as a price by another consumer of the same feed in the same block (no consumer disagreement a third party can arbitrage).

## CLAIMS TO CHECK
C1 Core composites answer `converged` from their inputs (src/feeds/RateFeed.sol:124-126): show a house type over a core composite whose input's `converged()` read reverts with data, so the house quote (and with it a house liquidation or the sleeve's first-loss pricing) reverts instead of reading unpriced.
C2 SeatFeed live-down (src/house/feeds/SeatFeed.sol:143-155) vs `rawSpotUsd` in `takeFloor`: show one transaction where the Pricer and SeatJoin read inconsistent seat values to the Treasury's loss.
C3 StockOracle NotYet / SESSION_WAIT / Closed revert: show a Morpho or StockLiquidator path that a revert blocks for a borrower's repay or collateral withdrawal (not only borrowing and liquidation).
C4 The sleeves' PricerOracle values holdings at the stored skew while liquidations read the bound skew: show a sleeve conversion or exit priced on a value the liquidation path would call unpriced.
C5 A feed value 0 returned by an overflow guard: show any consumer that divides by it or treats it as a price (the dust rule's `lastHigh`, the stable module band, SeatJoin).

## KNOWN (as written not a finding; worse than written is one)
README:747-748, README:774-790, README:820-825. Earlier: goal 1 92cb2435-fd3a-425b-a14f-87b2d077932f (items core-pricer-feeds, house-pricer-liquidation, house-proven-pool-feeds). README lines are cited by number at this commit; a line written for code that has since moved or changed covers nothing. Every README 'Known issues' line for these files is known too, as written.

## PROOF STANDARD
Through your lens. A finding is a failing Foundry test you ran (source and result). A holds answer needs a fuzz or
invariant test over the property: at least 256 runs, several transactions in one block and across consecutive blocks,
governance applied by any account in front, with reach counts and at least 5 orderings tried; otherwise not-checked. Each
[fork] / [data] claim: say RAN (block, RPC) or NOT RUN.
