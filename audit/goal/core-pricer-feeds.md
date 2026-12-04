# Audit goal item `core-pricer-feeds`

Area: Core prices: Pricer legs, ChainlinkFeed, every RateFeed and ProductFeed leg, PricerOracle on each chain.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/Pricer.sol (quote, _depegged), src/feeds/ChainlinkFeed.sol, src/feeds/RateFeed.sol, src/feeds/ProductFeed.sol, src/backstop/PricerOracle.sol, src/LedgerBase.sol (_quote), script/DeployConfig.sol (feed nodes per chain)

## PROPERTIES
P1 Every core price is a Chainlink answer younger than its maxAge, or the leg reads unpriced (0): no new debt is priced on it, and no new debt, liquidation or redemption acts while the chain's Pulse reads a grace. P2 Every RateFeed leg (wstETH twice on Ethereum: stETH/USD and ETH/USD; sUSDS; the Steakhouse USDC vault; staked USDG on 4663; wstETH's Chainlink rate on Base): a rate rise past the 0.1%/day cap never raises borrowing power, a fall is taken in full. P3 Each action reads the side less favourable to its actor: low for health and liquidation, borrow = min(low, cap) for a borrow and a ratio-lowering withdrawal (a charged rate change's premium and a de-risking repay-and-withdraw at low), payout (the higher leg, or the fresh higher spot) for redemption.

## CLAIMS TO CHECK
C1 Primary Chainlink proxies are configured (0x7104... and 0x64c9... are SVR secondaries, not used): check every feed address in DeployConfig on Ethereum, 4663, Base. C2 ChainlinkFeed.latestValue reads (0, 0) on a revert or short data, an answer <= 0, updatedAt 0 or in the future, a decimals change, an answer above the sanity cap or at the aggregator's min/max clamp: show a case that prices, or a consumer that treats (0, 0) as a price. C3 ProductFeed reads 0 if either leg reads 0, its time is the older leg's and it is stale if either leg is: show a product that prices on a stale or zero leg. C4 [fork] Read each configured feed at head: decimals and heartbeat match DeployConfig. Ours: RAN (heads 2026-12-03 23:44Z: Ethereum 26552986, Base 65755420, Alchemy; 4663 129380547, public RPC): 14 Chainlink proxies, aggregator decimals 8 (Base wstETH/ETH 18), token decimals match where the token is read, none at its min/max clamp, every latest answer younger than its maxAge, largest gap over the last 51-2,158 rounds within maxAge (Ethereum 1 h feeds 62 min of 70; Base fast feeds 20.5 min of 30; 24 h feeds 24.0 h of 25). The rate and product legs were not read. C5 The Base wstETH rate leg reads Chainlink's latestAnswer() through RateFeed (no updatedAt, a negative answer decodes as a huge uint): show a reading that prices above the capped rate x ETH/USD or liquidates a position the market leg holds.

## KNOWN (as written not a finding; worse than written is one)
README:1135 (RateFeed headroom), README:1429 (a decimals change: unpriced until redeploy), README:1553 (RateFeed.isStale reads the underlying only). Earlier: ff9ebb9d-f675-492e-84e4-32cf85c0375a, 5937da4b-ddc9-4719-b73c-de2ead491e25. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
