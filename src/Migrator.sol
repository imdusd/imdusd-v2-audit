// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {TransientReentrancyGuard} from "./TransientReentrancyGuard.sol";
import {ImdUSD} from "./ImdUSD.sol";
import {IMinterHub} from "./hub/IMinterHub.sol";

/// @notice imdUSD v1 <-> imdUSD, 1:1, no fee. An ordinary SPOKE of the minter hub (day 1).
/// @dev v1's token has a permanent minter (its own vault), so v2 cannot mint v1; this is how one unit
/// circulates instead of two. It is not a minter of imdUSD: `toV2` mints through the hub, so it is bounded by this
/// spoke's cap there (and the hub's total and exotic caps), which the Safe lowers at once and raises in 48 h; until the
/// hub has a row for this contract it can mint nothing. Every v1 it holds is v1's own vault's risk carried into v2.
/// `toV1` is bounded by `outstanding` (the v1 taken in through `toV2`), never by a cap, a freeze or donated v1: the
/// hub's burn is always open (hub P6). It pulls the caller's imdUSD with an allowance first, because the hub burns only
/// its caller's own balance (hub P7). The count is kept here as well as in the hub's row, so a donation of v1 creates
/// no mint or burn room.
/// KNOWN (wave-7 panel 1 judge L3, stated): `toV1` then `toV2` in two transactions (any holder of imdUSD up to `outstanding`)
/// is a fee-free burn-then-mint: it lowers `ImdUSD.feeBase()` (the core brake's base, the Redeemer's divisor) by the amount
/// for 1-2 h, for gas only, bounded by `outstanding` (at most this row's hub cap). See ImdUSD.feeBase.
contract Migrator is TransientReentrancyGuard {
    using SafeERC20 for IERC20;

    IERC20 public immutable v1;
    ImdUSD public immutable v2;
    IMinterHub public immutable hub;

    /// @notice v1 held = v2 minted through here and not yet converted back.
    uint256 public outstanding;

    error OverLine();

    event ToV2(address indexed account, uint256 amount);
    event ToV1(address indexed account, uint256 amount);

    constructor(IERC20 v1_, ImdUSD v2_, IMinterHub hub_) {
        v1 = v1_;
        v2 = v2_;
        hub = hub_;
    }

    /// @notice What backs this spoke's use at the hub, in imdUSD at v1's face value (hub obligation d; the keeper reads it).
    function assets() external view returns (uint256) {
        return v1.balanceOf(address(this));
    }

    function toV2(uint256 amount) external nonReentrant {
        if (amount > hub.room(address(this))) revert OverLine();
        outstanding += amount;
        v1.safeTransferFrom(msg.sender, address(this), amount);
        hub.mint(msg.sender, amount);
        emit ToV2(msg.sender, amount);
    }

    function toV1(uint256 amount) external nonReentrant {
        outstanding -= amount;
        IERC20(address(v2)).safeTransferFrom(msg.sender, address(this), amount);
        hub.burn(amount);
        v1.safeTransfer(msg.sender, amount);
        emit ToV1(msg.sender, amount);
    }
}
