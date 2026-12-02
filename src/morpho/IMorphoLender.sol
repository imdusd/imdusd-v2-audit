// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {MarketParams, Id} from "../vendor/morpho/IMorpho.sol";

/// @notice What the keeper, the site, the Safe and the stock liquidator use of the Morpho lender spoke.
interface IMorphoLender {
    /// @notice Supply `amount` imdUSD, minted by the hub, into approved market `index`, inside its cap. Allocator or Safe.
    function supply(uint256 index, uint256 amount) external;
    /// @notice Take up to `amount` of principal out of market `index` (as far as Morpho has it idle) and burn it at the
    /// hub. Allocator or Safe. Returns what was burned.
    function withdraw(uint256 index, uint256 amount) external returns (uint256 burned);
    /// @notice Anyone: take principal above the cap out of market `index` (as far as idle) and burn it.
    function pull(uint256 index) external returns (uint256 burned);
    /// @notice Anyone: accrue market `index`; report a shortfall to the hub; harvest the liquid surplus (interest).
    function settle(uint256 index) external;
    /// @notice Σ the lender's claims in Morpho with interest accrued to now (a balance held, e.g. a donation, is not counted:
    /// it backs nothing the hub can reach). Keeper only.
    function assets() external view returns (uint256);
    /// @notice The lender's claim in market `index` with interest accrued to now.
    function claimOf(uint256 index) external view returns (uint256);
    /// @notice Market `index`'s row: its params, cap and principal (imdUSD minted for it and not burned or reported).
    function marketOf(uint256 index) external view returns (MarketParams memory params, uint256 cap, uint256 principal);
    /// @notice The row index + 1 of a Morpho market id (0 = not approved).
    function indexOf(Id id) external view returns (uint256);
    function marketCount() external view returns (uint256);
}
