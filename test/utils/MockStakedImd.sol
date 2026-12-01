// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {MockERC20} from "./Mocks.sol";

/// @notice StakedIMD's rules (src/StakedIMD.sol, Sourcify exact match): 24 decimals
/// (offset 6), and the one-block hold: a mint stamps the receiver with this block, a positive transfer carries the sender's
/// newer stamp to the receiver, and only `withdraw` / `redeem` of a stamped owner revert in that block. Transfers never do.
contract MockStakedImd is ERC4626 {
    mapping(address => uint256) public lastDepositBlock;

    error SameBlockRedeem();

    constructor(MockERC20 imd) ERC4626(IERC20(address(imd))) ERC20("Staked IMD", "sIMD") {}

    function _decimalsOffset() internal pure override returns (uint8) {
        return 6;
    }

    function _withdraw(address caller, address receiver, address owner, uint256 assets, uint256 shares) internal override {
        if (block.number == lastDepositBlock[owner]) revert SameBlockRedeem();
        super._withdraw(caller, receiver, owner, assets, shares);
    }

    function _update(address from, address to, uint256 amount) internal override {
        if (amount != 0 && to != address(0)) {
            if (from == address(0)) lastDepositBlock[to] = block.number;
            else if (lastDepositBlock[from] > lastDepositBlock[to]) lastDepositBlock[to] = lastDepositBlock[from];
        }
        super._update(from, to, amount);
    }
}
