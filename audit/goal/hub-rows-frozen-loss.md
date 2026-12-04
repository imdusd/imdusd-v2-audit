# Audit goal item `hub-rows-frozen-loss`

Area: Hub rows: caps, losses, freeze, UNFREEZE and the reserve order.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/hub/MinterHub.sol (mint, burn, reportLoss, restore, cover, coverFromReserve, repayReserve, freeze, markLoss, UNFREEZE, RELEASE_COVERED, lossOf, usedOf, unbacked, exoticUnbacked), src/hub/IMinterHub.sol

## PROPERTIES
P1 Every hub mint leaves used_s <= cap_s, sum used <= totalCap, sum exotic used <= exoticCap; only a mint by s raises used_s. P2 A spoke can always burn up to outstanding_s of its own balance (any cap, freeze, loss, mark, proposal). P3 A row whose loss is owed (bad, covered or a mark) cannot be unfrozen by any apply; once cleared, a matured UNFREEZE lands. P4 The reserve burns against bad, non-exotic rows first; spoke s leaves at most used_s unbacked whatever its code does.

## CLAIMS TO CHECK
C1 ALL gates on a row's loss: UNFREEZE (bad, covered, mark), lossOf = bad + covered, RELEASE_RESERVE (totalBad, marks), RELEASE_COVERED (clamped at apply), the cap (_used). No stranger makes covered non-zero where bad did not block. C2 restore of a frozen row mints nothing back. C3 A hostile spoke (reentrancy, false or missing reports, restore) cannot reach another row except through the reserve order. C4 A stranger picking coverFromReserve's row or repaying 1 wei in a release's 48 h cannot block a release forever. C5 freeze(i) and markLoss(i) drop a pending RELEASE_COVERED of the row (and UNFREEZE / LOWER_MARK): show a release a stranger applies after the Safe's freeze or mark.

## KNOWN (as written not a finding; worse than written is one)
README:613 (an exotic spoke's own loss), README:634 (UNFREEZE after a reserve-paid loss), README:860 (the hub's instant acts drop the undo), README:1055 (16 rows for life), README:1059 (restore). Earlier: 5937da4b-ddc9-4719-b73c-de2ead491e25, d9aa6add-e480-4950-b01a-ab91f039f97c. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
