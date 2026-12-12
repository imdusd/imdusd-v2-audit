// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IBackstop as ICoreBackstop, IBackstopOracle, ILedgerCover as ICoreLedgerCover} from "../../backstop/IBackstop.sol";

/// @notice The core sleeve's surface (src/backstop/IBackstop.sol) plus the edge sleeve's.
interface IBackstop is ICoreBackstop {
    /// @notice Edge sleeve only, permissionless: burn this sleeve's imdUSD against `ilk`'s bad debt (first loss).
    function coverBadDebt(bytes32 ilk) external returns (uint256 covered);

    /// @notice Edge sleeve: the most `ilk`'s line may be given the sleeve standing behind it, less `inAuction` (debt of
    /// `ilk` positions currently in a Dutch auction).
    function edgeCapacity(bytes32 ilk, uint256 inAuction) external view returns (uint256);
}

/// @notice The Ledger's permissionless bad-debt burn and per-type state (the core's), plus what the house's first loss reads.
interface ILedgerCover is ICoreLedgerCover {
    /// @notice The house Treasury: where the edge sleeve pays first loss in kind.
    function treasury() external view returns (address);
    /// @notice True only inside Ledger.reportLoss's cover: the in-kind first loss is paid only then (a review before wave 6).
    function reporting() external view returns (bool);
    /// @notice What a cover can collect now (the house's hub outstanding): the in-kind first loss is capped by it (wave-7 L5).
    function collectable() external view returns (uint256);
}

/// @notice The allowlisted seller (the future allocator): receives collateral, must pay imdUSD back in the same call.
interface IBackstopSeller {
    function onBackstopSell(address token, uint256 amount, bytes calldata data) external;
}
