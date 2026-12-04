# Audit goal item `core-liquidation`

Area: Core liquidation: Liquidator bark / bite / liquidate (= bark + bite in one call), standing bid, gas, the Treasury cut, Pulse grace on 4663 and Base.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/Liquidator.sol (bark, bite, liquidate, standingBid, _cover, tick, clear, MARK_TTL, BidGasShort, CoverGasShort, COVER_MIN_GAS), src/LedgerSettlement.sol (liquidatePosition, _exitMarker), src/LedgerBase.sol (_liquidationNeed, _toTreasury, owedToTreasury), src/Pulse.sol, src/backstop/Backstop.sol (openBid, closeBid), src/Pricer.sol

## PROPERTIES
P1 Anyone liquidates an unhealthy core position in one call while priced (4663, Base: outside the Pulse grace); no token, call depth or gas choice forces the caller path while the sleeve can pay. P2 The standing bid settles whole or leaves no trace; a healthy position is never seized. P3 Pulse: only a poke ending a gap > gap opens a grace; nothing ends a grace early; a quiet chain errs toward borrowers. P4 No liquidation waits on the Treasury's standing with the collateral's issuer: a Treasury cut or a marker's fallback the token refuses is held in the Join as owedToTreasury, never a revert.

## CLAIMS TO CHECK
C1 Carried: BidGasShort (gasleft < g/32) holds only while the caller path costs more than the 4.6-9% a starved self-call leaves: show a token, a proxied feed or a 10-token sleeve where it fails. C2 Each waiting day-bucket adds ~40k gas to a bid: bound buckets per openBid. C3 A liquidator choosing gas so the self-call fails cannot seize at a worse price or leave the bid open. C4 A builder can delay a grace-ending poke to seize earlier than intended. C5 cbBTC (Ethereum, Base) with the Treasury blocklisted: sleeve path, caller path (marker refused too) and redemption settle; the Join holds sum position collateral + owed after each: show a path that still reverts or a share lost. C6 A caller that starves the Treasury exit of gas only moves the cut into owedToTreasury: show it moves it anywhere else. C7 SOUNDNESS (this mechanism drew 3 findings (gas-starved reads, waves 6-7) + the BidGasShort info): give ONE invariant that covers every route that catches a callee's failure and continues, or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
README:636 (standing bid gas), README:844 (Treasury blocklist), README:1056 (sleeve-path pay), README:1180 (the guard), README:1198 (cover gas). Earlier: 5937da4b-ddc9-4719-b73c-de2ead491e25, d9aa6add-e480-4950-b01a-ab91f039f97c. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
