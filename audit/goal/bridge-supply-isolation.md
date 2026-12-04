# Audit goal item `bridge-supply-isolation`

Area: Bridge supply, path isolation, the no-action bound, lzReceive gas; the bridge minter slot.

Read the goal's objective for the commit, method, threat model and output; this sheet scopes the item.

## FILES
src/bridge/ImdBridge.sol (send, lzReceive, claim, fee, netMinted), src/ImdUSD.sol (minters, lzEndpoint, checkBridge, setBridge, wire)

## PROPERTIES
P1 Per chain, bridge received - sent equals the bridge's net mint; a path's loss never exceeds its own limits (paths isolated, losses ADD across paths). P2 An honest transfer either mints on the destination or is claimable / refundable; none is lost. P3 Minters are exactly the Ledger, the hub (fixed at wire) and one bridge (set once by SET_BRIDGE, 48 h).

## CLAIMS TO CHECK
C1 No action for 72 h: <= 4C + B = 140,000 a path, 280,000 into Ethereum (tighter at launch values: L x (1 + 72 h / W) = 87,500). C2 [fork] 250,000 gas covers lzReceive; Glamsterdam needs ~653k (SET_PATH first) (ours: AuditW4BridgeEndpoint 24 / 24 at mainnet 26,418,627 on the wave-7 snapshot; an internal review measured the worst lzReceive at 198,721 gas on the real EndpointV2 and ImdUSD; not re-run at this commit). C3 ImdBridge has no one-shot power; the token's bridgeSetter comes from the deployer's one-shot ImdUSD.wire. C4 checkBridge accepts exactly the configured endpoint per chain (1, 4663, 8453).

## KNOWN (as written not a finding; worse than written is one)
README:778 (the no-action bound), README:783 (Glamsterdam), README:1052 (checkBridge trusts the candidate's views). Earlier: dc9419af-5dd4-4980-9a18-bfda2f6dd093, 439d66ba-4639-4188-a436-0b72d04a1499. README lines are cited by line number at this commit; a line written for code that has since moved or
changed covers nothing.

## PROOF STANDARD
A finding or a holds answer comes with a property test: fuzz or invariant over orderings, several transactions in one block,
consecutive blocks and timings, governance applied by anyone in front, not only one sequence. Each [fork] / [data] claim:
say RAN (block, RPC) or NOT RUN.
