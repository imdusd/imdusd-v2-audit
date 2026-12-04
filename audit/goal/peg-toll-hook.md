# Audit goal item `peg-toll-hook`

Area: Peg: the imdUSD/USDC (4663: imdUSD/USDG) Uniswap v4 toll hook (fee only), and FeeNotes (the Treasury's fee notes).

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/peg/PegHook.sol (constructor, beforeInitialize, afterSwap, surchargeFor, feeFor, stablePrice, sweep, unlockCallback, FLAGS), src/peg/FeeNotes.sol (open, buy, redeem, capacity), src/Treasury.sol (noteRevenue, trailingRevenue, payNote)

## PROPERTIES
P1 The toll charges a swap whose END price is beyond 0.25% from $1 on the side it pushed toward, on the whole unspecified amount at the curve from where it ends (to 1.5% at 1%; below $1 a step to 5% rising to 20% at -2%; above $1 flat 1.5%); a swap ending inside the band, or ending on the side it moved away from, pays nothing extra; the hook never touches liquidity, a mint, an exit or a redemption. P2 Every toll claim reaches only `sink` (the stable module), whole, by anyone's sweep; the hook holds nothing else. P3 The hook attaches to exactly one pool (imdUSD, quote, BASE_FEE, TICK_SPACING, opening at exactly $1) and its address bits equal FLAGS (beforeInitialize, afterSwap, afterSwapReturnDelta). P4 FeeNotes never mint imdUSD; no purchase leaves outstanding face above COVERAGE x the Treasury's trailing revenue at that moment; one id, one maturity.

## CLAIMS TO CHECK
C1 surchargeFor / feeFor match the curve in PegHook's NatSpec at the band edges, the wall, -2% and exactly $1, both directions. C2 Known (README:1064): a push split into pieces pays about a third of the toll, a swap ending past $1 is tolled on its whole amount, exact-output pays about 4% less at the cap. Show a split, an order or an exactIn / exactOut choice that pays less than that (under a third, or more than 4% less), or a swap toward $1 that ends inside the band and pays. C3 The surcharge is minted as ERC-6909 claims in the unspecified currency and sweep sends the hook's whole balance of a currency to sink: show a claim left behind or reaching another address. C4 A last-minute FeeNotes buy cannot shorten a tenor; note rounding cannot be looped for profit. C5 A second pool with this hook, or one not opening at $1, cannot be initialised.

## KNOWN (as written not a finding; worse than written is one)
README:1064 (the three toll lows), README:1265 (peg toll pricing). Fee-only on day 1 (no keeper mint, buffer or TWAP). Earlier: 561e7d5b-d64f-4233-9443-9761bd51546c. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
