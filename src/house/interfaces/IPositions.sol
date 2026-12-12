// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Adjust} from "../../interfaces/IPositions.sol";

/// @notice A custody join whose collateral units follow a HOLDER (seats: units are fungible among one holder's seats, and a
/// holder's units in wallet + in the Ledger equal the seats held for them). The Ledger tells it when a position changes hands
/// so the seats move with the units. Such a join is its own token (`Config.token == Config.join`).
interface IHolderJoin {
    function onPositionTransfer(address from, address to, uint256 units) external;
}

/// @notice An auction join (`Config.auction`): the Liquidator opens a sale of a whole position.
interface IAuctionJoin {
    function open(uint256 id, address marker) external;
}
