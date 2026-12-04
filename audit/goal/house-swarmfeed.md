# Audit goal item `house-swarmfeed`

Area: SwarmFeed memory: epoch, clamp, silence, way back, question binding.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/house/feeds/SwarmFeed.sol, src/house/feeds/SwarmFeeds.sol, src/house/feeds/FeedTraits.sol

## PROPERTIES
P1 One attestation moves the feed at most one cap per epoch, measured from the value a consumer HELD (any value in the window), both directions. P2 The honest price can always be accepted again within two epochs after any silence or push sequence. P3 A consumer never reads a value two caps from what it held while every step was within the cap of its reference. P4 Question binding: an attestation for another question never moves the feed.

## CLAIMS TO CHECK
C1 A lock-out of the honest price needs N boundary-timed pushes: give N, or show it at 3. C2 Pushed anchors cannot be re-recorded to walk the feed. C3 Only the deployer's first-value gate is a one-shot, inert on Ethereum. C4 SOUNDNESS (this mechanism drew 10 findings (waves 3-5)): give ONE invariant that covers every route, and say whether the clamp + memory can hold P1-P2 under a compromised attester key plus a pusher at all, or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
README:1138 (equal issuedAt), README:1271 (first swarm-feed value). A compromised attester key within each leaf's per-epoch cap is ACCEPTED. Earlier: ff9ebb9d-f675-492e-84e4-32cf85c0375a, 0cb1541e-5d63-4866-815a-425703d326e1, a25568fd-be59-4392-9008-91c77729bd94, ad4f75ab-8d61-4951-bc65-214951e52ac1. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
