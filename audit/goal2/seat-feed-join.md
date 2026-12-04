# Audit goal 2 sheet `seat-feed-join`

SeatFeed (house seat type price): every live accepted median is a recorded one or at most 20% under it, a rise counts only once `poke` records it (HS-2); the figure (distinct seats sold) rises at most 25% (+1) per attestation time via `figureCeil` (FR-1). SeatJoin: for SALE_CLAIM_WINDOW (2 days) after a forced sale the seat's reward arrivals are the borrower's (HS-3).

Items on this sheet: seat-feed-join-math, seat-feed-join-order, seat-feed-join-econ. Read the goal's objective for the commit, method, threat model and output; your
item's brief gives your lens. This sheet is audited material: a statement here that does not match the code at the
commit is itself a finding (report it refuted, with file:line).

## WHAT CHANGED SINCE ff1c192
src/house/feeds/SeatFeed.sol: `Cap.figureCeil` (:95), `acceptedMedian` (:143-155), `acceptedFigure` (:157-166), `_cappedFigure(raw, base, ceil)` (:175-180), `_figureCeil` (:182-184), `_record` (:204-222); src/house/seats/SeatJoin.sol: `SALE_CLAIM_WINDOW` (:89), `soldFrom` (:134), `_sold` (:688-690) called by `take` (:589) and `takeFloor` (:615), `onRewards` (:714-721).

## FILES
src/house/feeds/SeatFeed.sol, src/house/feeds/SwarmFeed.sol (median leaf), src/house/seats/SeatJoin.sol, src/house/seats/ (SeatAccount), src/house/Pricer.sol

## WRITERS AND READERS
- `cap` (base, raw, at, figureBase, figureRaw, figureCeil) written only by `_record` (:204-222), called by `poke` (:291, anyone). Read by `acceptedMedian`, `acceptedFigure`, `latestValue` (:307), `converged` (:321).
- SeatFeed consumers: the house Pricer (median and spot legs), SeatJoin `takeFloor` (`rawSpotFresh`, `rawSpotUsd`, :606-607) and the auction set-up (`_feed()` reads at src/house/seats/SeatJoin.sol:419, :468-472, :507).
- `soldFrom[tokenId]` written only by `_sold`; read only by `onRewards`. `holderOf`, `lastHolder` written by deposit/withdraw/`_assign`/`_unlist`; `owed` credited by `onRewards`, paid by `collect` (:725-735, stored yieldFee).

## EXISTING TESTS
test/house/unit/GoalESeatFeedCap.t.sol (7, incl. testFuzz_HS2_capHoldsInEveryOrder, test_FR1_equalTimeReplacementsNeverRatchetTheFigureUp), test/house/unit/GoalESeatClaim.t.sol (4), test/house/unit/Seats.t.sol, script/house/mutate-house.py (house-backstop list rows HS-2, FR-1).

## PROPERTIES
P1 Every live accepted median is a recorded accepted value or at most 20% under it, and each recording steps at most 20% down from the recorded accepted value before it, in every order of attestations (strictly newer and equal-time) and pokes, in one block or across blocks.
P2 The accepted figure never rises more than 25% (+1) over the accepted figure before an attestation time, whatever equal-time replacements and pokes follow.
P3 A forced sale never moves to the buyer (or the Treasury) a reward the seat earned under the borrower and that is reported within SALE_CLAIM_WINDOW; outside a forced sale credit follows the holder at report time.
P4 With nothing recorded the type prices at 0.

## CLAIMS TO CHECK
C1 HS-2: fuzz sequences of (attest newer / attest equal-time / poke) with values up and down: show a live accepted median more than 20% under the recorded accepted value, or a recorded step more than 20% down.
C2 Equal-time replacement raises the median base, never past the highest attested value (README:786-790): show a ratchet of the MEDIAN by alternating two equal-time attestations with pokes beyond the highest value attested.
C3 FR-1: show `figureCeil` not reset when `at` moves (:220), or a figure rise above 25% (+1) via a strictly newer attestation whose time equals a replaced one's.
C4 A rise waits for a poke: show a borrower made liquidatable or a forced sale priced lower because a recorded rise was replaced unread by an equal-time fall.
C5 HS-3: show an arrival the borrower earned that is reported after the window and credited to the buyer, or a buyer who re-deposits the seat and claims its own later earnings back from the borrower beyond README:791-792.
C6 `soldFrom` is overwritten by a second forced sale within 2 days: show the first borrower losing a pending reward to the second.

## KNOWN (as written not a finding; worse than written is one)
README:786-790 (SeatFeed bounds), README:791-792 (seat claim window), README:713-714 (collect reads stored yieldFee), README:774-785 (swarm-leaf bounds). Earlier: goal 1 92cb2435-fd3a-425b-a14f-87b2d077932f (HS-1/2/3; item house-seats), the fix review FR-1. README lines are cited by number at this commit; a line written for code that has since moved or changed covers nothing. Every README 'Known issues' line for these files is known too, as written.

## PROOF STANDARD
Through your lens. A finding is a failing Foundry test you ran (source and result). A holds answer needs a fuzz or
invariant test over the property: at least 256 runs, several transactions in one block and across consecutive blocks,
governance applied by any account in front, with reach counts and at least 5 orderings tried; otherwise not-checked. Each
[fork] / [data] claim: say RAN (block, RPC) or NOT RUN.
