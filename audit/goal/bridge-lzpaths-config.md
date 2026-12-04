# Audit goal item `bridge-lzpaths-config`

Area: Bridge configuration: LzPaths, BridgeBatch, ULN / DVN config, confirmations, pins.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
script/LzPaths.sol, script/launch/BridgeBatch.s.sol (_checkPath), script/DeployMainnetBridge.s.sol, script/house/DeployMainnetBridge.s.sol, script/DeployConfig.sol, src/bridge/ImdBridge.sol (_checkUln, _pinned, MIN_REQUIRED_DVNS)

## PROPERTIES
P1 Topology: every chain peers with Ethereum only; each path's send / receive libraries, DVN set (3 required), confirmations and executor are pinned as specified: Base 9,000 conf, 4663 18,000, Ethereum 15. P2 BridgeBatch writes exactly the path it checks; a batch cannot leave a path open with default (unpinned) libraries. P3 LZ_RECEIVE_GAS and the enforced options match lzReceive's need.

## CLAIMS TO CHECK
C1 BridgeBatch._checkPath checks limits only != 0 (carried): show a batch that opens a path with a limit or delay above the launch values. C2 [fork] Base EndpointV2 0x1a44...728c eid 30184 and the DVNs named exist on each chain at head (ours: BasePaths.fork 9 / 9 at heads on the wave-7 snapshot; an internal review found code at all 20 pinned LayerZero addresses; not re-run at this commit). C3 Golden bytes for 4663 match the encoded config. C4 DelaySet carries pre-floor values; every reader floors (x 1e12). C5 SOUNDNESS (this mechanism drew 4 findings (bridge pin / ULN config, waves 4-5)): give ONE invariant that covers every route that writes a library, DVN set or confirmation count, or the smallest replacement design.

## KNOWN (as written not a finding; worse than written is one)
README:781 (DelaySet pre-floor), README:1107 (the confirmation floor), README:1109 (a path opened at one end), README:1401 (20 confirmations from 4663). Earlier: 74838ad4-d315-4e51-a299-0a67060f493e, dc9419af-5dd4-4980-9a18-bfda2f6dd093. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
