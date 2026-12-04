# Audit goal item `core-yield-harvest`

Area: Core yield harvest: _harvest / _yieldTake into reserveBacked at the capped share rate (wstETH, sUSDS, Steakhouse USDC on Ethereum; staked USDG on 4663; wstETH on Base).

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/LedgerBase.sol (_harvest, _yieldTake, _afterHarvest, _blendMark, _toTreasury, reserveBacked, yieldMark), src/Ledger.sol (harvest, retire, _adjust), src/LedgerSettlement.sol (redeemPosition, liquidatePosition, setRate: each harvests first), src/feeds/RateFeed.sol (rate, poke, highRate), src/Treasury.sol (retireReserve), script/DeployConfig.sol (RATE nodes, CAP 0.1%/day, yieldRate, yieldFee)

## PROPERTIES
P1 A harvest takes only shares that are yield since the position's mark, measured at the CAPPED rate (RateFeed.rate()); its credit = (1 - yieldFee) x their value at the quote's low, at most the debt; reserveBacked rises by exactly the credit; the shares reach the Treasury or owedToTreasury. P2 A position without debt keeps its yield (the mark follows the rate); a loss is never harvested (the mark holds); a deposit while the mark lags is never harvested for yield it did not earn (_blendMark). P3 Liquidation, redemption, setRate and the health view all act on the harvested state, so whether anyone harvests first changes no outcome. P4 reserveBacked falls only by Ledger.retire (the caller's own imdUSD; Treasury.retireReserve is the governor's, never while bad debt is booked, never below the fee notes' face).

## CLAIMS TO CHECK
C1 ALL writes of yieldMark (_harvest, _blendMark) and of reserveBacked (_harvest +, retire -); no other. C2 A donation to the vault, or a rate rise under the 0.1%/day cap, cannot make a harvest take principal (shares beyond the yield since the mark). C3 Every yield RateFeed leg is capped at 0.1%/day and takes a fall in full; a return to highRate is uncapped: show a dip-and-return, a poke timing or the Base leg (Chainlink latestAnswer() decoded as uint256, no staleness check of its own) that harvests yield twice or above the real rate. C4 Anyone's harvest(ilk, ids) at a block of their choosing values the yield at that block's low (a dipped spot leg): bound what the borrower loses against a harvest at the median. C5 A harvest skipped while unpriced keeps the mark: show a later priced harvest that takes yield from a period the position had no debt. C6 The core campaign test/invariant/Invariants.t.sol now reaches the harvest (ours, Solar, 8 seeds: 343-408 harvests per 128 x 64 campaign, 115-140 that paid debt; 0 before its reach gate): show an assertion of P1 or P2 it lacks, and the sequence that breaks it.

## KNOWN (as written not a finding; worse than written is one)
README:1135 (RateFeed headroom accrues while nobody pokes), README:844 (a Treasury the issuer blocklists: the harvest share is held). Earlier: 5937da4b-ddc9-4719-b73c-de2ead491e25, d9aa6add-e480-4950-b01a-ab91f039f97c. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
