# Audit goal 2 sheet `feed-guards`

Price and rate feeds after the goal audit: core ProductFeed / RateFeed read an overflowing product as no value (core-pricer F1); a RateFeed over an oracle answer refuses a negative answer (core-yield-harvest F1); core composites answer `converged()` from their inputs (proven-pool F3); SwarmFeed stores a remote window ahead of its clock as ending at the clock (proven-pool F1); swarm-leaf bounds restated (HPL-F1, swarmfeed F2).

Items on this sheet: feed-guards-math, feed-guards-order, feed-guards-econ. Read the goal's objective for the commit, method, threat model and output; your
item's brief gives your lens. This sheet is audited material: a statement here that does not match the code at the
commit is itself a finding (report it refuted, with file:line).

## WHAT CHANGED SINCE ff1c192
src/feeds/ProductFeed.sol (:27 overflow -> (0, 0); :41 `converged`), src/feeds/RateFeed.sol (:67-76 negative -> unpriced; :108 overflow; :124 `converged`), src/house/feeds/RateFeed.sol (:66-75 negative), src/house/feeds/SwarmFeed.sol `_requireQuestion` (:444-475; `order = min(a.toBlock, clockBlock)` on a remote leaf), SwarmFeed / SwarmFeeds NatSpec (restated bounds).

## FILES
src/feeds/ProductFeed.sol, src/feeds/RateFeed.sol, src/house/feeds/RateFeed.sol, src/house/feeds/ProductFeed.sol, src/house/feeds/FeedTraits.sol, src/house/feeds/SwarmFeed.sol, src/house/feeds/SwarmFeeds.sol, src/Pricer.sol, src/house/Pricer.sol, script/DeployConfig.sol, script/house/DeployConfig.sol, script/deploy/StageFeeds.sol, script/house/deploy/StageFeeds.sol

## WRITERS AND READERS
- `FeedTraits.converged` / `attesterFree` / `proven` (src/house/feeds/FeedTraits.sol:38-62) are read by the house Pricer (src/house/Pricer.sol:129, :151), house composites (ProductFeed :38, :47; RateFeed :120, :127), SeatFeed (:322, :353), and now by the core composites' own `converged` (src/feeds/ProductFeed.sol:42, src/feeds/RateFeed.sol:125). The core Pricer reads no trait.
- `RateFeed.rate()` read by `LedgerBase._harvest` (src/LedgerBase.sol:389, `IRateSource(c.yieldRate).rate()`), `_afterHarvest`, `_blendMark`; `latestValue` by the Pricers.
- SwarmFeed `lastToBlock` written only at :474; read at :450 (`WindowNotAdvancing`). `clockBlock` written by `_tickClock` (:492-512).

## EXISTING TESTS
test/unit/GoalDProductOverflow.t.sol, test/unit/GoalDYieldHarvest.t.sol (7: negative answer, spike bound), test/house/unit/GoalDProvenFeeds.t.sol (remote future window, test_P1_coreCompositeHidesAttester), test/unit/RateFeed.t.sol, test/unit/BaseWsteth.t.sol, test/unit/AuditW1RateFeedDip.t.sol.

## PROPERTIES
P1 A feed value too large to compute, a negative or out-of-range answer, or an unreadable input reads as no price (unpriced), never as a price, a ceiling or a revert that a borrower's repay or deposit path cannot catch.
P2 A composite over a swarm leaf never reads as attester-free or proven to the house twin rule, whatever sits between them.
P3 A remote leaf's window order never lets one validly signed future-dated window hold honest windows back by more than PARENT_SLACK blocks of honest progress, and never lets a window be accepted twice or out of order to move the value further than the restated two-cap bound.
P4 A harvest never takes collateral beyond yieldFee x the yield since the last harvest at the rate the feed allows (cap x time since the last poke).

## CLAIMS TO CHECK
C1 WRONG-ASSUMPTION: the core composites now call `FeedTraits.converged` on their inputs (src/feeds/RateFeed.sol:125, ProductFeed.sol:42); `_read` reverts `TraitUnreadable` on a call that reverts WITH data (FeedTraits.sol:71). Show a deployed input (Chainlink proxy, wstETH or another token getter, a proxy with a fallback; script/DeployConfig.sol, script/house/DeployConfig.sol, Base) that answers `converged()` with revert data or a non-word, so a house read of a core composite reverts instead of reading unpriced.
C2 Every core reader of `quote` / `liqQuote` handles a reverting feed: `_quote` in LedgerBase uses try/catch, and so does `_harvest`'s bound read (src/LedgerBase.sol:410-415), but `Liquidator._requireUnhealthy` calls `pricer.liqQuote` directly (src/Liquidator.sol:243): show a feed revert that blocks repay, deposit or redemption, or one that a liquidation needs caught.
C3 Overflow guards (ProductFeed :27, RateFeed :108): show a consumer that treats value 0 as a price (the sleeve's PricerOracle, Backstop `lastHigh`, SeatJoin `takeFloor`, the stable module band).
C4 Negative answer (src/feeds/RateFeed.sol:72-75): show a word above int256.max reaching `rate()` by another path, or a rate of 0 that resets a position's `yieldMark` so later yield is lost or double-counted.
C5 SwarmFeed (:451-474): storing `min(toBlock, clockBlock)` admits a second window whose `toBlock` is not above the first window's (both above the stored clock): show two attestations accepted out of window order, or the same window twice, moving the value beyond (1 + c)^2 / (1 - c)^2 (README:774-780).
C6 RateFeed spike inside the growth cap (README:747-748): measure the headroom a day without a poke leaves on Base wstETH at deploy config and show a harvest that takes more than yieldFee of it.

## KNOWN (as written not a finding; worse than written is one)
README:747-748 (oracle-sourced RateFeed), README:774-780 (swarm-leaf two-cap bounds), README:781-785 (first-relayer reversal), README:996 and README:1224 (SwarmFeed's first-value gate), README:1591 (the last relayer's allowance per epoch). Earlier: goal 1 92cb2435-fd3a-425b-a14f-87b2d077932f (core-pricer F1, core-yield-harvest F1, proven-pool F1/F3, HPL-F1, swarmfeed F1/F2; items core-pricer-feeds, house-proven-pool-feeds, house-swarmfeed). README lines are cited by number at this commit; a line written for code that has since moved or changed covers nothing. Every README 'Known issues' line for these files is known too, as written.

## PROOF STANDARD
Through your lens. A finding is a failing Foundry test you ran (source and result). A holds answer needs a fuzz or
invariant test over the property: at least 256 runs, several transactions in one block and across consecutive blocks,
governance applied by any account in front, with reach counts and at least 5 orderings tried; otherwise not-checked. Each
[fork] / [data] claim: say RAN (block, RPC) or NOT RUN.
