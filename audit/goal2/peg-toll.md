# Audit goal 2 sheet `peg-toll`

The imdUSD/USDC v4 hook charges a toll on a move away from $1: 0 inside +-0.25%, linear to 1.5% at +-1%, below $1 a wall at 5% rising to 20% at -2%. Since the goal audit each slice of a swap pays the rate where it traded: the amount-weighted average over the swap's own path, walked tick by tick from the previous swap's end (peg-toll-hook F1, kept by design).

Items on this sheet: peg-toll-math, peg-toll-order, peg-toll-econ. Read the goal's objective for the commit, method, threat model and output; your
item's brief gives your lens. This sheet is audited material: a statement here that does not match the code at the
commit is itself a finding (report it refuted, with file:line).

## WHAT CHANGED SINCE ff1c192
src/peg/PegHook.sol: breakpoints B0-B4 (:84-88, set :118-127), `lastSqrtPriceX96` (:80; set in `beforeInitialize` :157 and `afterSwap` :169), `afterSwap` (:161-183), `_path` (:191-237), `_segment` (:243-255), `_piece` (:258-271), `_q` (:273), `_nextUp` / `_nextDown` (:278-297), `_rate` in FINE-th pips (:345-362), `surchargeFor` (:339).

## FILES
src/peg/PegHook.sol, src/peg/StableModule.sol (sink), lib v4-core (TickMath, SqrtPriceMath, StateLibrary)

## WRITERS AND READERS
- `lastSqrtPriceX96` written only at :157 and :169; read at :168. The pool price moves only by swaps (every swap of this pool runs `afterSwap`) and `initialize` (once, at peg, :153).
- Toll claims (ERC-6909) minted at :181; moved out only by `sweep` (:299-304, anyone) -> `unlockCallback` (:306-311) to `sink`.
- The walk reads `getLiquidity`, `getTickBitmap`, `getTickLiquidity` of the pool after the swap.

## EXISTING TESTS
test/unit/GoalEPegToll.t.sol (split vs single, crossing the peg, path average, FR-3 first swap after initialize), test/unit/PegHook.t.sol, test/fork/PegHook.fork.t.sol, test/fixtures/peg-hook/mutants.py.

## PROPERTIES
P1 Path additivity: a push split into any number of swaps, in one transaction or across blocks, pays what one swap over the same path pays, within one unit of rounding per swap, as long as nothing moves the price back between the pieces.
P2 The toll of a swap equals the integral of the stated rate over the amount the pool traded at each price on its path (exact output: on the input as settled), for both token orders, both directions and exact-in / exact-out.
P3 A move toward $1, and any slice inside +-0.25% or on the far side of $1, pays nothing; the toll never exceeds MAX_SURCHARGE of the unspecified amount.
P4 `afterSwap` never reverts for a swap the pool accepts (gas, overflow, a start at initialize, ticks at word edges), and the hook never blocks a swap toward $1.

## CLAIMS TO CHECK
C1 The walk (`_path` :191-237) crosses exactly the initialized ticks the swap crossed: differential-fuzz its `d` against the pool's own settled amount over random LP layouts (one-tick positions, word boundaries at multiples of 256, ending exactly on an initialized tick, start exactly at sqrt(k), both token orders); show a gap above 1 wei per crossing.
C2 `_piece`'s closed forms (:265: (qa^2 + qa qb + qb^2)/3 for a quote amount, qa qb for a stable amount) are the exact amount-weighted average price on a piece: show a piece where the rate applied differs from the integral by more than rounding, including pieces outside B0..B4 (the midpoint read at :267).
C3 The start is the previous swap's end: show any way the pool's price moves without `afterSwap` updating `lastSqrtPriceX96` (a swap reentering via the pool's unlock, `noSelfCall`, a donate, a liquidity change at the current tick), so a later swap is tolled over a path it did not trade.
C4 Gas: about 7.3-7.5k per initialized tick crossed (README:765-767): show a layout an actor with no key can place that makes a toll-paying sell revert out of gas below EIP-7825's per-transaction cap while a plain swap of the same size would not, or that blocks a swap toward $1.
C5 Rounding: `mulDiv` down, `FINE` 1e12 (:63): show a split into many small swaps that pays measurably less than one swap (dust-splitting), at deploy liquidity.
C6 Above $1 there is no wall (:356): show a buy past +1% whose toll is not min(path average, 1.5%).

## KNOWN (as written not a finding; worse than written is one)
README:757-767 (path-averaged toll: a single large sell pays less than the old end-price rule, one dump can print below $0.99 for a block; the toll is not the floor; gas per tick). Earlier: goal 1 92cb2435-fd3a-425b-a14f-87b2d077932f (peg-toll-hook F1; item peg-toll-hook), wave 7 dcd31c11-b5c5-4adc-b2ab-4faaa50f4e1b. README lines are cited by number at this commit; a line written for code that has since moved or changed covers nothing. Every README 'Known issues' line for these files is known too, as written.

## PROOF STANDARD
Through your lens. A finding is a failing Foundry test you ran (source and result). A holds answer needs a fuzz or
invariant test over the property: at least 256 runs, several transactions in one block and across consecutive blocks,
governance applied by any account in front, with reach counts and at least 5 orderings tried; otherwise not-checked. Each
[fork] / [data] claim: say RAN (block, RPC) or NOT RUN.
