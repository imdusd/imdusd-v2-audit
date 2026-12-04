# Audit goal item `stock-liquidator`

Area: StockLiquidator: our backstop liquidation from the imdUSD float, and a stolen operator key.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/morpho/StockLiquidator.sol (liquidate, take, _collateral, recover; SharesMode, NothingToSeize, SettleGasShort, NotOurMarket, NotCollateral), src/morpho/MorphoLender.sol (indexOf, marketCount, marketOf, settle), src/stocks/StockOracle.sol

## PROPERTIES
P1 Our backstop never spends the float above market: maxRepaid / seizedAssets caps the price at the latest answer the operator read, not at inclusion; SharesMode refused; seize = min(seizedAssets, collateral) with a proportional allowance. P2 Allowance to Morpho is exact and reset; the float leaves only by Morpho's pull inside liquidate and the Safe's recover to the Treasury. P3 Only the immutable operator calls liquidate and take: liquidate only on a market the lender approved (NotOurMarket), take only an approved market's collateral token, never imdUSD (NotCollateral).

## CLAIMS TO CHECK
C1 A 1-wei front-run of the borrower's position cannot make our liquidation pay more per unit. C2 With S there is no checkpoint call: no path still calls it. C3 Under F1 (wrong-low round) or F7 the operator can be made to liquidate at a loss to the float: bound it. C4 Operator is a PLACEHOLDER until set: show any power it has before set. C5 A stolen operator key can turn the float only into seized stock of positions really liquidatable on our markets, and take that stock (stated): show it moves imdUSD out, or pays above the oracle's latest answer. C6 SOUNDNESS (this mechanism drew 2 findings (the backstop's price bound at inclusion, wave 7)): give ONE invariant that covers every route that spends the float, or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
README:835 (StockLiquidator). The float is sized well under the largest market cap (operator rule). Earlier: 94f14292-18e2-4c65-8397-abb29b502d09. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
