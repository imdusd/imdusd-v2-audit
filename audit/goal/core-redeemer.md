# Audit goal item `core-redeemer`

Area: Core redemption: lowest-rate order, fee, payout, Pulse grace.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/Redeemer.sol (redeem, _fee, decayedBaseRate), src/LedgerSettlement.sol (redeemPosition, setRate), src/LedgerBase.sol (_relist, _harvest), src/Ledger.sol (burnFrom, _adjust's relist, harvest), src/SortedPositions.sol, src/Pricer.sol (payout), src/Pulse.sol (inGrace)

## PROPERTIES
P1 A redemption pays at most $1 of the type's collateral per imdUSD burned, at the quote's payout (max of the legs, or the fresh higher spot) less the fee. It takes positions in ascending order of recorded rate (the newest first within equal rates), never out of that order, and only from redeemable types. P2 The fee is never below one charged on a supply that stood across a transaction boundary (feeBase). P3 Redemption is refused while the chain's Pulse reads a grace and while the type is unpriced or its payout is 0; for a caller whose maxFee and minCollateralOut fit it reverts otherwise only when no visited position can pay (NothingRedeemed) or the type is not redeemable (NotRedeemable). P4 No redemption leaves a position with debt below dust, or with debt and no collateral; the borrower stays whole on the principal ($1 of collateral leaves per imdUSD of debt).

## CLAIMS TO CHECK
C1 [data] Mint, wait 1-2 h, redeem core collateral while its feed lags: gain <= lag - 0.5% - fees, on recorded Chainlink rounds. Ours: RAN (Ethereum block 26552986, Alchemy archive; every round of the legs, payout = the higher leg; step up at a leg update = what a redeemer in front of it got over market): peg-stress window 2026-10-16 15:00Z..10-19 00:00Z largest step 0.64% ETH, 0.68% wstETH, 0.53% cbBTC, 0.54% WBTC, so after the 0.5% floor and 0.1% sale at most 0.08%; 30 days to the head 2.15% ETH, 2.20% wstETH, 2.76% cbBTC, 2.47% WBTC, 61-166 steps per type past 0.6% (up to 2.16% gross per imdUSD); known as README:874 states it. Bound what one actor takes over a volatile day once the base rate rises with each redemption (size/feeBase/4), and find anything worse than README:874 (a larger take per volatile day than the base rate allows, a route that avoids the fee or the base-rate rise). C2 No sequence of setRate, adjust, harvest, partial redemption, partial liquidation or accrual in one block leaves the list out of rate order, or lets a redemption take from a position while a lower-rate one before it that could pay (worth at least its debt, above dust) was not visited; setRate's and adjust's hints only cost the caller gas (redeem takes none). C3 The fee and the base-rate rise divide by feeBase() only (no other supply read). C4 redeemPosition skips a position worth less than its debt or at or under dust, and maxPositions ends the walk: these are the ONLY reasons a lower-rate position is passed over; show another. C5 The fee's collateral goes to the Treasury (or owedToTreasury), never stays in the position: show a self-redemption that pins the fee or redeems free.

## KNOWN (as written not a finding; worse than written is one)
README:874 (redemption in front of a Chainlink update: the gain, who pays, the base-rate bound), README:620 (fee base), README:1132 (fee sized on the requested amount, base rate on the filled), README:1275 (redemptions and the Pulse). Earlier: 5937da4b-ddc9-4719-b73c-de2ead491e25, d9aa6add-e480-4950-b01a-ab91f039f97c. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
