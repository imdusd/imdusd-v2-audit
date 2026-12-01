// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/// @notice What a spoke (and the core Ledger's brake) uses of the MinterHub. A spoke is a contract with a row in the hub.
/// Obligations on every spoke: (a) no repay, withdraw or liquidation path may depend on `mint` succeeding;
/// (b) pull imdUSD into the spoke with an allowance before `burn` (the hub burns only the caller's own balance);
/// (c) `reportLoss` in the transaction that realises a loss (a loss from a third party's liquidation: at the next settle);
/// (d) expose `assets()` (its own estimate, in imdUSD, of what backs its `used`) for the keeper, never read on chain;
/// (e) send `reserveShare` of collected interest with `payReserve` as it is collected.
interface IMinterHub {
    /// @notice Mint `amount` imdUSD to `to`, by a spoke, inside its cap, the total cap and (exotic spokes) the exotic cap.
    function mint(address to, uint256 amount) external returns (bool);
    /// @notice Burn `amount` of the calling spoke's OWN imdUSD against its outstanding. Never blocked by governance state.
    function burn(uint256 amount) external returns (bool);
    /// @notice Declare up to `amount` of the calling spoke's outstanding lost (clamped to it). Returns what was moved.
    function reportLoss(uint256 amount) external returns (uint256 moved);
    /// @notice Pull `amount` imdUSD from the calling spoke into the first-loss reserve (needs the spoke's allowance).
    function payReserve(uint256 amount) external;
    /// @notice Burn up to `amount` of the CALLER's imdUSD against row `index`'s uncovered loss. Anyone. Returns what burned.
    function cover(uint256 index, uint256 amount) external returns (uint256 paid);
    /// @notice Burn the hub's own imdUSD against row `index`'s uncovered loss. Anyone.
    function coverFromReserve(uint256 index) external returns (uint256 paid);
    /// @notice What `spoke` may mint now: the least of its three headrooms; 0 if frozen or not a spoke.
    function room(address spoke) external view returns (uint256);
    /// @notice The share (bps) of collected interest `spoke` must send with `payReserve`.
    function reserveShare(address spoke) external view returns (uint256);
    /// @notice `spoke`'s uncovered reported loss and the Safe's mark on it (0, 0 if not a spoke).
    function lossOf(address spoke) external view returns (uint256 bad, uint256 mark);
    /// @notice imdUSD minted through the hub that nothing backs, less the reserve. `Ledger.unbacked()` adds it.
    function unbacked() external view returns (uint256);
}
