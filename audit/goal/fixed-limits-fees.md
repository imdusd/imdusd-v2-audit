# Audit goal item `fixed-limits-fees`

Area: Fixed loans: daily limit (a leaky bucket), surge limit, fees, lend price.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/spokes/FixedLoans.sol (available, openRoom, _allowance, _allowanceAt, issuedSinceAffirm, Limits, _payFee, lendPrice, lowerLendPrice, lowerDailyLimit, lowerSurgeLimit, SET_LIMITS apply), test/unit/FixedLoansReplay.t.sol

## PROPERTIES
P1 In any closed window T new debt <= the largest dailyLimit in force x (1 + T / 1 day) (a leaky bucket) and <= surgeLimit between two affirms; each open pays a fee >= 1 wei. P2 Fees and rounding favour the protocol on open, extend, repay (no loop gains). P3 P1 across any rule-abiding SET_LIMITS / lower applied in front, loans live.

## CLAIMS TO CHECK
C1 Each forced re-affirm resets issuedSinceAffirm: show P1's surge bound still holds over many affirms. C2 No sequence of opens, SET_LIMITS raises or lowers applied in front refills the bucket faster than dailyLimit x t / 1 day (SET_LIMITS carries the level at the old limit). C3 The lend price used is min(now, affirmed) everywhere it should be. C4 [data] FixedLoansReplay (the real contract on recorded hourly IMD prices 2026-08-17..11-21, lend price = f x the trailing 30-day low, a worst-decile borrower who walks away) matches the fixture's loss per loan (ours: RAN at this commit, 4 / 4 pass; average loss 0 and 0 ppm for f04, f05, 21,218 and 79,139 ppm for the adverse f06, f07): show a loss at f04, the launch rule (0.4 x the 30-day low).

## KNOWN (as written not a finding; worse than written is one)
README:1093 (lowerLendPrice(0) is final), README:1094 (opening is not guaranteed). Earlier: 157d860f-dc22-4fa5-9ce4-a1683d3da28c, 4d56c477-4266-4883-bf12-a7783bc8b0c8. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
