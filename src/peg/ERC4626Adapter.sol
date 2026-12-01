// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IYieldAdapter} from "./IStableModule.sol";

/// @notice The stable module's adapter for one ERC-4626 vault (day 1: sUSDS for the USDS leg). It holds the shares and
/// moves only on the module's order: in from the stable the module sent it, out to the address the module names.
/// No owner, no upgrade, no other caller. A vault is listed by governance (48 h) by listing its adapter.
contract ERC4626Adapter is IYieldAdapter {
    using SafeERC20 for IERC20;

    /// @notice The vault must hold at least this many times what the module has in it after a deposit (the
    /// module is never a first or dominant depositor, so the share price cannot be set against it).
    uint256 public constant MIN_DEPTH = 100;

    address public immutable module;
    IERC4626 public immutable vault;
    address public immutable asset;

    error NotModule();
    error TooShallow();
    error ZeroAddress();

    constructor(address module_, IERC4626 vault_) {
        if (module_ == address(0) || address(vault_) == address(0)) revert ZeroAddress();
        (module, vault) = (module_, vault_);
        asset = vault_.asset();
    }

    modifier onlyModule() {
        if (msg.sender != module) revert NotModule();
        _;
    }

    /// @inheritdoc IYieldAdapter
    function assets() public view returns (uint256) {
        uint256 shares = vault.balanceOf(address(this));
        return shares == 0 ? 0 : vault.previewRedeem(shares);
    }

    /// @inheritdoc IYieldAdapter
    function liquid() external view returns (uint256) {
        uint256 a = assets();
        uint256 m = vault.maxWithdraw(address(this));
        return m < a ? m : a;
    }

    /// @inheritdoc IYieldAdapter
    function deposit(uint256 amount) external onlyModule {
        if (vault.totalAssets() < MIN_DEPTH * (assets() + amount)) revert TooShallow();
        IERC20(asset).forceApprove(address(vault), amount);
        vault.deposit(amount, address(this));
    }

    /// @inheritdoc IYieldAdapter
    function withdraw(uint256 amount, address to) external onlyModule {
        vault.withdraw(amount, to, address(this));
    }
}
