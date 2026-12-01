Vendored from github.com/morpho-org/morpho-blue @ 339a885801972740eb27f51da110a4675b839d42 (main, read 2026-11-21),
unmodified, licence headers as upstream (MIT):

- `IOracle.sol`  = `src/interfaces/IOracle.sol`
- `IMorpho.sol`  = `src/interfaces/IMorpho.sol`

Scale: upstream `src/libraries/ConstantsLib.sol` has `uint256 constant ORACLE_PRICE_SCALE = 1e36;` and `Morpho.sol`
uses it as `collateral.mulDivDown(collateralPrice, ORACLE_PRICE_SCALE)` (`_isHealthy`) and
`seizedAssets.mulDivUp(collateralPrice, ORACLE_PRICE_SCALE)` (`liquidate`). `StockOracle` mirrors the constant and
`test/fork/StockOracle.fork.t.sol` proves the scale against live Morpho on 4663.

Added for the lender:

- `IIrm.sol` = `src/interfaces/IIrm.sol` (the two signatures `borrowRate` / `borrowRateView`), declared with the
  upstream licence header. The lender calls only `borrowRateView`, for `assets()` (a view of the claim with the interest
  accrued). The share and interest arithmetic Morpho uses (virtual shares 1e6 / virtual assets 1, `wTaylorCompounded`)
  is re-implemented in `src/morpho/MorphoMath.sol`, not copied; the fork test checks it against live Morpho.
