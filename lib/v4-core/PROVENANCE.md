Uniswap v4-core `src/` at commit 46c6834698c48bc4a463a86d8420f4eb1d7f3b75, copied verbatim from the IdentityMD plane's
vendored copy (Identity-md/protocol packages/contracts/lib/v4-core): the version v1's PegFeeHook
was built and audited against. src/ imports only interfaces, types and libraries; the unit tests also deploy
PoolManager locally (it needs lib/solmate's Owned), and the fork tests use the real mainnet PoolManager.

One local change (2026-11-30, compiler move to solc 0.8.38): `src/PoolManager.sol` pins `pragma solidity 0.8.26;` upstream,
which solc 0.8.38 refuses. It now reads `pragma solidity ^0.8.26;` (the same lower bound). No other byte differs. PoolManager
is deployed only by unit/invariant tests; the fork tests and every launch use the chains' real PoolManager.
