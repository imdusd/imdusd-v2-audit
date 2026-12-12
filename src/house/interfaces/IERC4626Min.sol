// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC4626Min} from "../../interfaces/IERC4626Min.sol";

/// @notice A stock type's custody (StockVault): whether what its shares claim is gone (Ledger.writeOff, audit wave 5).
interface IStockCustody {
    function worthless() external view returns (bool);
}
