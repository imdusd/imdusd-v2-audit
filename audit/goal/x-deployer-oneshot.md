# Audit goal item `x-deployer-oneshot`

Area: Cross-cutting: deployer one-shot powers and the deploy stages (the launch tooling that drives them is not in this repository).

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
script/deploy/*.sol (DeployBase: PREFIX-OR-ABANDON, _callAllowingDone, _create2Mined), script/house/deploy/*.sol (StageHouse), script/Deploy*.s.sol, script/DeployConfig.sol, script/house/DeployConfig.sol, src/ImdUSD.sol (wire), src/Treasury.sol + src/house/Treasury.sol (wire, wireNotes), src/house/backstop/Backstop.sol, src/house/feeds/SwarmFeed.sol

## PROPERTIES
P1 After deployment the deployer key has no power over any contract or Treasury imdUSD on any chain. P2 Every stage is a pure plan: the whole launch is a function of (config, deployer, start nonce); the house stage's resumable helpers take only their deploy branch from StageHouse. P3 Every one-shot setter is bounded as the governed kind it stands for.

## CLAIMS TO CHECK
C1 Spent or sealed after deploy: ImdUSD.wire, Treasury.wire / wireNotes (house: refused once the Ledger is wired; core: no such guard, the day-1 configs spend it at genesis: stated), Ledger.wire, Parameters.wire, Join / SeatJoin / Backstop.wire; until seal: Parameters genesis setters, Backstop.addIlk / disableIlk, PricerOracle.setIlk; PositionNFT.bind; SwarmFeed's first-value gate (inert on Ethereum). No other: grep every deployer / wirer / wired / sealed guard. C2 A stranger who places the PegHook at its CREATE2 address first (same init code), or initialises its pool before the plan does, gains nothing: show a pool opened off $1 or a hook with other constructor args at that address. C3 setGenesisDepthRule bounds otherLines as SET_OTHER_IMD does: find another genesis setter looser than its kind. C4 Parked with its own claim (deploy resume adoption drew 6 findings in waves 1-5; the resume lives in launch tooling not in this repository): no stage under script/deploy or script/house/deploy reads a record or adopts an existing contract except the toll hook's CREATE2 and the pool's initialize (both through _callAllowingDone): show another.

## KNOWN (as written not a finding; worse than written is one)
README:741 (deployer one-shot power), README:857 (core wireNotes). Launch tooling, rehearsals and PLACEHOLDER sizes are out of scope (README). README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
