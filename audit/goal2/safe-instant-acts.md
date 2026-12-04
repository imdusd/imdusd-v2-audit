# Audit goal 2 sheet `safe-instant-acts`

The governor's instant acts must land with the same effect whichever side of a stranger's `applyPending` they fall: `lowerCap` reads no price (GIA-1, core and house), `MorphoLender.refuse(id)` (GLP-4), SET_OFFSETS names `kept` (GLP-5), `closeDay` and bridge `pause` drop one pending slot (GTP-2), hub `freeze`; before seal the wirer's genesis setters can undo a lower (GIA-2, stated).

Items on this sheet: safe-instant-acts-math, safe-instant-acts-order, safe-instant-acts-econ. Read the goal's objective for the commit, method, threat model and output; your
item's brief gives your lens. This sheet is audited material: a statement here that does not match the code at the
commit is itself a finding (report it refuted, with file:line).

## WHAT CHANGED SINCE ff1c192
src/Parameters.sol `lowerCap` (:141-152; `cap_ == 0 || cap_ < cur / 100`), src/house/Parameters.sol `lowerCap` (:202-212); src/morpho/MorphoLender.sol `refuse` (:260-275); src/stocks/MarketCalendar2.sol SET_OFFSETS `kept`; seal NatSpec (src/Parameters.sol:212-219).

## FILES
src/Parameters.sol, src/house/Parameters.sol, src/GovernedByKind.sol, src/Governed.sol, src/morpho/MorphoLender.sol, src/stocks/MarketCalendar2.sol, src/hub/MinterHub.sol (freeze :397, lowerCap :369, markLoss :409), src/bridge/ImdBridge.sol (pause :715, tighten :674)

## WRITERS AND READERS
- Core `cap[ilk]` written by `_setCap` from `lowerCap`, SET_CAP apply (src/ParametersRules.sol:208-210), `setGenesisCap` (:94, wirer, before seal); read by `Pricer.quoteAt` (`q.borrow`, src/Pricer.sol:90-92).
- MorphoLender: `_slots[APPROVE]`, `_slots[RAISE_CAP + i]` written by propose / `_clear` / apply; rows' `cap` by APPROVE / RAISE_CAP apply, `lowerCap` (:246), `refuse` (:260); `pull` (:178, anyone) exits principal above cap.
- Genesis setters (wirer until `seal`): core `setGenesisCap`, `setGenesisExoticMargin`, `setGenesisChainLine`, `setGenesisTarget`; house also `setGenesisDepthRule`, `setGenesisMaxLull`, `setGenesisEdgeIlk`, `setGenesisBackstops`.

## EXISTING TESTS
test/unit/GoalDInstantActs.t.sol (GIA-1), test/house/unit/GoalDInstantActsHouse.t.sol, test/unit/GoalDLenderRefuse.t.sol (GLP-4), test/unit/GoalDCalendarOffsets.t.sol (GLP-5), test/unit/GoalDGenesisSetters.t.sol (GIA-2 known), test/unit/AuditD1InstantLowers.t.sol, test/unit/GovernedByKindCancel.t.sol.

## PROPERTIES
P1 Each instant act (lowerCap, lowerLine, lowerExoticMargin, lowerUnbackedBrake, refuse, freeze, closeDay, pause, tighten, cancel) lands, never reverts on a valid input, and leaves the same state whether a stranger applied a matured proposal of the same kind in the same block before it or not.
P2 An instant tightening drops the pending proposal that would undo it and no other (or, where one slot holds several items, states so).
P3 After `seal`, no wirer power remains (every genesis setter refuses).

## CLAIMS TO CHECK
C1 `lowerCap` with no cap standing accepts any non-zero figure (README:749-751): show a figure that does more than tighten (a borrow or withdraw it lets through, a liquidation or redemption it changes).
C2 `refuse(id)` (src/morpho/MorphoLender.sol:260-275): in both orders against a stranger's apply of the matured APPROVE, show a state where the market keeps a non-zero cap, a pending RAISE_CAP survives, or principal cannot be pulled out.
C3 `refuse` drops a pending APPROVE only when its id matches (:263-266): show a pending APPROVE for a different id with the same oracle or collateral that the Safe's incident needs dropped and cannot drop without `cancel(kind)`.
C4 COMPLETE LIST: grep every `onlyGovernor` function in src/ (deployed parts): show one that reverts (or silently does nothing the Safe relies on) when a stranger applied a matured proposal in front of it.
C5 GIA-2 before seal (README:752-754): show a wirer act after the Safe's pre-seal lower that survives the seal undetected by the launch check the README names, or a genesis setter callable after seal.
C6 Hub `freeze(row)` is the stated cure for the low-water round trip (README:736-741): show a spoke that keeps zeroing the mark after a freeze, or a freeze a stranger's apply can undo.

## KNOWN (as written not a finding; worse than written is one)
README:749-751 (lowerCap), README:752-754 (deployer before seal), README:833-834 (refuse), README:835-837 (SET_OFFSETS), README:810-811 (one slot), README:736-741 (hub low-water). Earlier: goal 1 92cb2435-fd3a-425b-a14f-87b2d077932f (GIA-1/2, GLP-4/5, GTP-2; items gov-instant-acts, gov-timelock-pending). README lines are cited by number at this commit; a line written for code that has since moved or changed covers nothing. Every README 'Known issues' line for these files is known too, as written.

## PROOF STANDARD
Through your lens. A finding is a failing Foundry test you ran (source and result). A holds answer needs a fuzz or
invariant test over the property: at least 256 runs, several transactions in one block and across consecutive blocks,
governance applied by any account in front, with reach counts and at least 5 orderings tried; otherwise not-checked. Each
[fork] / [data] claim: say RAN (block, RPC) or NOT RUN.
