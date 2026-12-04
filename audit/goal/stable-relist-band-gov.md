# Audit goal item `stable-relist-band-gov`

Area: Stable module governance and feeds: ADD_LEG relisting, SET_YIELD, SET_BAND, the reopen walk, freshness on L2s.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/peg/StableModule.sol (_validate, _apply, _addLeg, ADD_LEG, SET_YIELD, SET_BAND, SET_CURVE, REOPEN, poke band walk, _price, _round)

## PROPERTIES
P1 A relisted stable starts halted, mints again only by REOPEN applied while the row owes nothing; no index mixes a replaced leg with its successor, also for a proposal queued before. P2 Nothing re-enters the module while SET_YIELD's apply (anyone) withdraws from the old vault. P3 A round answer <= 0 inside the reopen delay keeps minting closed. P4 P1-P3 hold across every kind anyone applies in front of any call, from an empty leg.

## CLAIMS TO CHECK
C1 ALL routes opening minting: REOPEN (row owes nothing), poke (bandClosed, after the delay). C2 SET_YIELD's apply reverts Impaired if the old vault reads below booked: find another single vault read that halts, loses or mints. C3 SET_BAND keeps bandClosed / goodSince of the old feed; mint walks the NEW feed's rounds. C4 [data] The reopen rule (1 print / 23-24 h, <= 24 rounds per 6 h delay) on all 4 stable feeds. Ours: RAN (every round 2026-10-10..12-03; Ethereum block 26552986 and Base 65755420 via Alchemy archive, 4663 129380547 via the public RPC): USDC/USD and USDS/USD on Ethereum, USDC/USD on Base, USDG/USD on 4663: at most 1 round in any 6 h (closes at 25), 0 answers outside 0.99-1.01 (range 0.99953-1.00020), largest gap 23.01 / 23.03 / 24.01 / 24.01 h vs maxAge 25 h (under 1 h of slack: a heartbeat late by an hour reads stale). Show a round history that closes minting while the stable holds its peg, or reopens it early. C5 The walk stops only at a round that failed or has no time. C6 Known: the module reads no Pulse: after a Base or 4663 sequencer halt a pre-halt answer reads fresh; bound what minting at it can take beyond the stable's real depeg.

## KNOWN (as written not a finding; worse than written is one)
README:664 (abandonVault names the vault), README:686 (SET_YIELD at a dip), README:861 (no Pulse), README:1067 (an unreadable round), README:1072 (two legs halted). Earlier: 21f26e7b-8e02-4b00-a41f-7fc0f98e4a6e, dcd31c11-b5c5-4adc-b2ab-4faaa50f4e1b. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
