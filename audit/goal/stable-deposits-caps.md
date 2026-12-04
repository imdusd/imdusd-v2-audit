# Audit goal item `stable-deposits-caps`

Area: Stable module deposits and caps (rebalance, minted cap, poke's restore) and the launch peg rule.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/peg/StableModule.sol (mint, rebalance, poke, _settle, lowerCaps, _vaultTarget), src/hub/MinterHub.sol (restore, room), script/DeployConfig.sol (LaunchPegRule and borrowedCaps, lines 419-438; the launch caps per chain)

## PROPERTIES
P1 No call moves reserve into a halted leg's vault or one reading short. P2 No call raises minted_i past cap_i (mint, poke's restore); a cap lowered under it stops both at once. P3 poke's restore pays a row's loss from owned value only, never minting past the hub room. P4 The launch peg rule (no contract enforces it): borrowed <= 2.3 x module stables + 50,000, with the launch borrowedCaps totalling 50,000 over the three chains (Ethereum 36,000 = core lines 26,000 + house 5,000 + fixed loans 3,000 + Migrator 2,000; 4663 9,000; Base 5,000).

## CLAIMS TO CHECK
C1 mint and poke's restore are ALL writes raising minted; by design restore runs on a halted leg. C2 rebalance guards the vault, not only the leg: find a deposit into a vault that cannot pay. C3 abandonVault(index, adapter) names the vault it drops and never calls it. C4 Known (latent, a listing rule): anyone's poke at a one-block dip of a listed vault books a hub loss and halts the leg for 48 h or more; the value comes back by the next poke's restore: show a loss that sticks, or a day-1 vault (sUSDS) that can dip. C5 The 50,000 total is pinned only by test/unit/LaunchConfigs.t.sol, which is not in this snapshot (it imports launch tooling): compute borrowedCaps from DeployConfig for the three launch configs; and bound how far the keeper's 'module stables' (min(minted, liquid) per leg) can read above the stables an exit can be paid from (an unpoked fall, an unreadable vault, a freeze, a deposit parked over a Safe raise).

## KNOWN (as written not a finding; worse than written is one)
README:660 (rebalance guards the vault), README:676 (restore on a halted leg), README:678 (seed 0 and the launch peg rule), README:695 (the rule's module stables), README:867 (a one-block dip). Earlier: 21f26e7b-8e02-4b00-a41f-7fc0f98e4a6e, dcd31c11-b5c5-4adc-b2ab-4faaa50f4e1b. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
