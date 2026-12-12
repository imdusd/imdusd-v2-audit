// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Governed} from "./Governed.sol";
import {TreasuryCommon, ICoverable, INoteBook} from "./common/TreasuryCommon.sol";

/// @dev The Ledger's owed-collateral payout (an internal review).
interface ILedgerOwed {
    function owedToTreasury(address join) external view returns (uint256);
    function payOwed(address join, address to, uint256 amount) external;
}

/// @notice The core Treasury: TreasuryCommon (what it receives, covers and pays) plus the owed-collateral payout.
/// @dev NOTES SLOT. Unlike the house Treasury there is no "refused once the Ledger is wired" guard on `wireNotes`: the core plan
/// wires the Ledger at stage 2 and the notes at genesis (stage 4). Every launch config sets `pegQuote`, so the plan spends this
/// slot on every chain; a config without notes must spend it some
/// other way, or the deployer keeps an untimelocked `payNote` of this balance.
contract Treasury is TreasuryCommon {
    constructor(address timelock_, IERC20 token_, address wirer_) TreasuryCommon(timelock_, token_, wirer_) {}

    /// @dev OWED COLLATERAL (an internal review): when `asset` is a
    /// Join in which the Ledger holds collateral owed here (`ledger.owedToTreasury(asset) != 0`: a Treasury cut, fee or
    /// harvest the token would not send to this address), the payout is `amount` of that collateral from the Join to `to`
    /// (`Ledger.payOwed`), so a Treasury the token's issuer has blocklisted is still paid, where the Safe chose, after the same
    /// 48 h. A Join is never a token this contract holds, so the two readings cannot meet. Anyone may instead push the whole
    /// amount here (`Ledger.payOwed` called by anyone) once the token sends here again.
    function _payout(address asset, address to, uint256 amount) internal override {
        (bool ok, bytes memory owed) =
            address(ledger).staticcall(abi.encodeCall(ILedgerOwed.owedToTreasury, (asset))); // unwired: empty, not owed
        if (ok && owed.length >= 32 && abi.decode(owed, (uint256)) != 0) {
            ILedgerOwed(address(ledger)).payOwed(asset, to, amount);
        } else {
            super._payout(asset, to, amount);
        }
    }
}
