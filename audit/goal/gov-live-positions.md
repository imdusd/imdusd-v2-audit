# Audit goal item `gov-live-positions`

Area: Governed change under live positions, applied by anyone in front, for the contracts no area item covers with such a claim: core and house Parameters, MorphoLender, MarketCalendar2.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/Parameters.sol + src/ParametersRules.sol + src/ParametersBase.sol (SET_RISK incl. mat, chop, dust, rateFloor, line; SET_CAP, SET_TARGET, SET_CHAIN_LINE, SET_UNBACKED_BRAKE, SET_SAVINGS_SHARE), src/house/Parameters*.sol (the same kinds, SET_OTHER_IMD, SET_MAX_LULL), src/morpho/MorphoLender.sol (APPROVE, caps), src/stocks/MarketCalendar2.sol (SET_DAYS, SET_OFFSETS)

## PROPERTIES
P1 For every governed number of these contracts, each property of its contract holds across every rule-abiding change (old, new) applied by anyone at any moment in front of any borrower, liquidator or Safe act, with positions, losses and traffic live.

## CLAIMS TO CHECK
C1 Fuzz (kind, old, new, moment, open positions) for these contracts and report the first property broken (the sites fixed so far elsewhere: named adapter, lowerAndAffirm, hash-bound open / extend, closeDay drops its undo, shortening only on a paused path); find the next. C2 A matured change applied in the same block as the Safe's tightening of a DIFFERENT field. C3 SOUNDNESS (this mechanism drew 14 findings (governed change under live positions, waves 6-7; 9 new in wave 7)): give ONE invariant that covers every route: one invariant per contract that covers every kind; say which contract lacks one, or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
Per-site fixes listed; the class is not exhausted (9 new in wave 7). README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
