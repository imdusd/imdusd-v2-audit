# Audit goal item `core-savings-migrator`

Area: Savings uptake and SavingsVault (deployed at genesis on every chain), and the v1 -> v2 Migrator on Ethereum (an exotic hub row).

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/SavingsVault.sol (settledAssets, sync, _deposit, _withdraw), src/LedgerBase.sol (_mintInterest, SAVINGS_FLOOR), src/Migrator.sol (toV2, toV1, assets), src/ImdUSD.sol (circulating), script/deploy/StageGenesis.sol (new SavingsVault, setGenesisSavings), script/deploy/StageCore.sol (_stageSpokes: the Migrator)

## PROPERTIES
P1 Savers receive only their share of interest actually paid, pro rata to time and stake; no flash deposit, round trip or donation skims it. P2 The Migrator swaps v1 <-> v2 1:1: toV2 mints only through hub.mint inside its row's room, never without v1 taken in; toV1 is bounded by outstanding (never by a cap, freeze or donated v1); the v1 minter is permanent. P3 Vault shares cannot be inflated by a first depositor or a donation (virtual shares + the 7-day stream). P4 The Migrator never reports a loss: a v1 depeg reaches the hub only by the Safe's markLoss on its exotic row, never as core bad debt.

## CLAIMS TO CHECK
C1 Fee-free Migrator round trip toV1 -> toV2 (<= outstanding) lowers feeBase for 1-2 h (stated): show a profit beyond that. C2 The savings share divides by circulating() = supply at the tx start: a mint and burn in one tx cannot move it. C3 SavingsVault is deployed at genesis (StageGenesis) with its share set by setGenesisSavings: settledAssets() excludes this block's deposits; show a deposit, accrual and withdrawal (one block or consecutive blocks) that lifts uptake or takes un-vested interest. C4 The Migrator's count (outstanding) and its hub row move together: a donation of v1 or imdUSD creates no mint or burn room. C5 Ethereum's Migrator row arrives by ADD_SPOKE (file H4, exotic); until then toV2 reverts: show a mint before it.

## KNOWN (as written not a finding; worse than written is one)
README:632 (savings uptake), README:620 (Migrator round trip), README:854 (the Migrator as an exotic row). Earlier: d9aa6add-e480-4950-b01a-ab91f039f97c. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
