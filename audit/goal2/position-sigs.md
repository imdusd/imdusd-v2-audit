# Audit goal 2 sheet `position-sigs`

PositionNFT (core and house, identical): `PermitOperator`, `BorrowFor` and `OpenFor` signatures carry `epochOf[id]` at verify time (last field); a transfer increments the epoch so a signed grant, borrow or open dies with a change of hands and never revives (TA-1); the all-positions grant (id 0) signs epoch 0.

Items on this sheet: position-sigs-math, position-sigs-order, position-sigs-econ. Read the goal's objective for the commit, method, threat model and output; your
item's brief gives your lens. This sheet is audited material: a statement here that does not match the code at the
commit is itself a finding (report it refuted, with file:line).

## WHAT CHANGED SINCE ff1c192
src/PositionNFT.sol and src/house/PositionNFT.sol (identical): typehashes (:55-63), `openFor` (:120-144, epoch of `positionId(owner, ilk, salt)`), `borrowFor` (:149-160), `permitOperator` (:174-181); `epochOf` (:74) incremented in `_update` on a real transfer (:243-250).

## FILES
src/PositionNFT.sol, src/house/PositionNFT.sol, src/Ledger.sol (execute :120-130, positionId :101; house positionId src/house/Ledger.sol:116; _adjust rights), src/house/Ledger.sol, src/interfaces/IPositions.sol

## WRITERS AND READERS
- `epochOf[id]` written only in `_update` (:247) on transfers (not mint, not burn); read by `idRights`, `rightsOf`, `_setRights`, and the three signed actions.
- Nonces: `_useNonce(owner)` per owner (:230), `bumpNonce` (:186). Rights: `_idRights[id][epoch][owner][operator]`, `allRights[owner][operator]` (all positions, follows the owner).
- Ledger entry points reached by a signature: `execute(owner, ilk, salt, id, a, actor)` (core and house Ledger) with `authorized` true.

## EXISTING TESTS
test/unit/GoalETokenAuth.t.sol, test/house/unit/GoalETokenAuth.t.sol (TA-1 x4 each incl. testFuzz_TA1_signatureBoundToItsEpoch), test/unit/Positions.t.sol, test/house/unit/Positions.t.sol.

## PROPERTIES
P1 No signature or operator right granted for a position by its owner acts on that position after it has changed hands, nor after it returns to the same owner, unless granted again.
P2 Every signed action does exactly what its signed fields say (amounts, rate, `to`, fee bound, deadline) and nothing else, once (per-owner nonce), on the position the owner meant.
P3 Core and house NFTs enforce the same rules.

## CLAIMS TO CHECK
C1 `openFor` signs the epoch of `positionId(owner, ilk, salt)` (:138): show a position whose id was transferred away and back, or opened, closed and reopened, where a pre-transfer OpenFor still verifies.
C2 The all-positions grant (`id == 0`, epoch 0) follows its owner (README:842-843): show it acting on a position the owner received after the grant in a way a per-id grant could not, beyond what `approveOperator(0, ...)` states.
C3 A signed BorrowFor / OpenFor runs through `execute` with `authorized` true: show a field the Ledger reads that the signature does not bind (hints, the rate on an existing position, `viaAsset` on borrowFor) and that moves the owner's money.
C4 A borrow by signature or operator rebinds the position to the newest risk version (src/Ledger.sol:311): show a signer or operator who uses it to bind the owner to a pending harsher record (see the cross sheet x-rights-record).
C5 ERC-1271 owners (`SignatureChecker.isValidSignatureNow`, :238): show a contract owner whose signature stays valid after it transfers the position, or a signature replayable across the core and house NFTs (domain separators).

## KNOWN (as written not a finding; worse than written is one)
README:842-843 (signatures bind the transfer epoch). Earlier: goal 1 92cb2435-fd3a-425b-a14f-87b2d077932f (TA-1; item token-authorizations). README lines are cited by number at this commit; a line written for code that has since moved or changed covers nothing. Every README 'Known issues' line for these files is known too, as written.

## PROOF STANDARD
Through your lens. A finding is a failing Foundry test you ran (source and result). A holds answer needs a fuzz or
invariant test over the property: at least 256 runs, several transactions in one block and across consecutive blocks,
governance applied by any account in front, with reach counts and at least 5 orderings tried; otherwise not-checked. Each
[fork] / [data] claim: say RAN (block, RPC) or NOT RUN.
