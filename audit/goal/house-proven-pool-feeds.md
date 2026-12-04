# Audit goal item `house-proven-pool-feeds`

Area: Proven / twin / composite price traits: ProvenPoolPrice, LivePoolPrice, ProductFeed, RateFeed, SeatSpotLeg, and SwarmFeed's remote (time) clock.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/house/feeds/ProvenPoolPrice.sol, src/house/feeds/LivePoolPrice.sol, src/house/feeds/ProductFeed.sol, src/house/feeds/RateFeed.sol, src/house/feeds/FeedTraits.sol, src/house/feeds/SeatFeed.sol (SeatSpotLeg), src/house/feeds/ChainlinkFeed.sol, src/house/feeds/SwarmFeed.sol (_tickClock, projectedHead), src/house/vendor/optimism/*

## PROPERTIES
P1 A composite reports proven only with an attester-free other input, on every implementation. P2 A wrong median cannot push low below the market by more than skew, by any coalition of honest-attested pushed reads + one pushed proof, no key. P3 A storage proof is accepted only for the pinned block range and pool; a remote clock never outruns the head nor accepts an unchecked first origin.

## CLAIMS TO CHECK
C1 ALL implementations of proven / twin traits (grep FeedTraits users): list them; each meets P1. C2 The W5 high class (twin follows the attested median) is closed on every leg. C3 Carried, unverified: SeatSpotLeg.converged() reads feed.converged() directly. C4 The time clock (_tickClock) runs only for a feed whose attestation chain is not this chain: show a day-1 house leaf (HouseConfig) that reaches it; if none, re-check the remote-clock fix only as code (fixed in wave 3, never re-audited). C5 SOUNDNESS (this mechanism drew 10 findings (twin / proven / composite traits) and the remote clock 3): give ONE invariant that covers every route that sets proven / converged, or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
README:1355 (remote clock), README:1414 (conservative traits). Earlier: 0cb1541e-5d63-4866-815a-425703d326e1, a25568fd-be59-4392-9008-91c77729bd94, ad4f75ab-8d61-4951-bc65-214951e52ac1. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
