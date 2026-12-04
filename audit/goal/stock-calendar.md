# Audit goal item `stock-calendar`

Area: MarketCalendar2: sessions, holidays, early closes, DST, closeDay, SET_DAYS / SET_OFFSETS.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/stocks/MarketCalendar2.sol (session, openTime, closeDay, FAST_CLOSE_DAYS, SET_DAYS, SET_OFFSETS, _validate, _apply), script/DeployConfig.sol (calendar seed)

## PROPERTIES
P1 session() and openTime() match NYSE regular hours for every day seeded (DST both ways, early closes 13:00, holidays). P2 Governance moves time, never a price: closeDay (instant) closes only a day from today to FAST_CLOSE_DAYS (3) ahead whose regular session has NOT STARTED, and drops a pending SET_DAYS that lists the day as open; SET_DAYS / SET_OFFSETS wait 48 h. P3 openTime(a, b) is monotone and never exceeds b - a.

## CLAIMS TO CHECK
C1 The calendar fails open after 2028 (seed end): show what prices then. C2 closeDay is refused at and after the day's regular open (one second before is allowed): show a closeDay or a matured SET_DAYS / SET_OFFSETS that cuts a session under way short. C3 Known: repeated closeDay before each open holds liquidations off (accepted Safe power); a closed day unprices every stock market at once under S. C4 [data] Check the seeded 2026-2028 days against the NYSE calendar. Ours: RAN (offline, NYSE Rule 7.2 holidays and 13:00 early closes from the rules, not the exchange's PDF): the seed (2026-11-26..2028-12-25) matches 21 of 21 closed days and 5 of 5 early closes, no weekend day; show a session it gets wrong (DST, a substitute day). C5 SOUNDNESS (this mechanism drew 3 findings (closed days / propose / resume, waves 4-7)): give ONE invariant that covers every route that marks a day open or closed, or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
README:824 (calendar). Earlier: 549dae1c-abf5-4fad-9d13-d4571492dd9b, ec9fe0d5-bd7a-4f65-8810-7b6cdf3223cc, 94f14292-18e2-4c65-8397-abb29b502d09. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
