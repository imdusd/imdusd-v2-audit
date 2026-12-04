# Audit goal item `morpho-lender`

Area: MorphoLender: a hub spoke supplying imdUSD to Morpho stock markets on 4663 (Base: a lender with no market and no hub row).

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/morpho/MorphoLender.sol (APPROVE, supply, withdraw, pull, settle, _settle, _exit, _report, _trueUp, _distribute, assets, indexOf, lowerCap, revokeAllocator, calendar), src/morpho/MorphoMath.sol, src/morpho/IMorphoLender.sol, src/morpho/StockMarketSeeder.sol, src/vendor/morpho/IMorpho.sol, script/DeployConfig.sol (BaseConfig: lenderCap 0)

## PROPERTIES
P1 principal_m <= cap_m after every supply; only supply calls hub.mint; sum principal == hub outstanding; assets() counts claims only. P2 Anyone pulls principal over the cap; the allocator / Safe withdraws to 0 as far as Morpho's idle, in any state; no exit calls hub.mint or reads the oracle. P3 Every entry settles first; interest pays the row's bad, then covered, before the reserve share; settle pays principal before interest. P4 APPROVE admits only a created market with our loan token and IRM and a StockOracle of VERSION 2 for its token whose governor is the lender's governor, whose calendar is the lender's calendar and whose JUMP keeps LLTV x LIF / (1 - JUMP) < 1.

## CLAIMS TO CHECK
C1 ALL changing principal: supply, _exit, _report; ALL imdUSD outflows: Morpho.supply, hub.burn, payReserve, restore + burn, Treasury. C2 Morpho's liquidate, settle are anyone's; none blocks our gated float. C3 A third party's bad debt is reported at the next settle; show a settle that misses or double-counts it. C4 SettleGasShort holds. C5 24 market rows for life; dead supply / borrow checked at propose only. C6 Show an oracle that passes APPROVE's checks at propose and fails them at apply (or the reverse), or an approved market a different governor can force-release. C7 On Base the lender has no market and no hub row (BaseConfig lenderCap 0; the hub row file is refused): show any path that supplies to Morpho or mints. C8 The allocator (onlyOps, beside the Safe) can only supply up to a row's cap into an approved market (minting through the hub) and withdraw principal back to the hub's burn: show it moving imdUSD anywhere else, or past the row cap.

## KNOWN (as written not a finding; worse than written is one)
README:828 (issuer: adminBurn), README:830 (lender). The Pulse is not bound by APPROVE. Earlier: 94f14292-18e2-4c65-8397-abb29b502d09. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
