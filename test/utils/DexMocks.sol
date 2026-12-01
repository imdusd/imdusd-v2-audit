// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockERC20} from "./Mocks.sol";

/// @notice sIMD's one-block hold, reproduced from the verified StakedIMD (0x9Efa…7247): WHOLE ADDRESS. A positive
/// mint stamps the receiver; a positive transfer carries the sender's stamp to the receiver (never lowering it);
/// burns and zero moves stamp nothing; withdraw/redeem by a stamped owner reverts SameBlockRedeem, and
/// maxWithdraw/maxRedeem report 0 while stamped. Virtual shares with a 6-decimal offset (24-dec shares).
contract MockSIMD is ERC4626 {
    mapping(address => uint256) public lastDepositBlock;

    error SameBlockRedeem();

    constructor(IERC20 asset_) ERC20("Staked IMD", "sIMD") ERC4626(asset_) {}

    function _decimalsOffset() internal pure override returns (uint8) {
        return 6;
    }

    /// @notice A drip: underlying arrives in the vault, raising the share rate.
    function drip(uint256 assets) external {
        MockERC20(asset()).mint(address(this), assets);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (value != 0 && to != address(0)) {
            if (from == address(0)) lastDepositBlock[to] = block.number;
            else if (lastDepositBlock[from] > lastDepositBlock[to]) lastDepositBlock[to] = lastDepositBlock[from];
        }
        super._update(from, to, value);
    }

    function _withdraw(address by, address to, address owner, uint256 assets, uint256 shares) internal override {
        if (block.number == lastDepositBlock[owner]) revert SameBlockRedeem();
        super._withdraw(by, to, owner, assets, shares);
    }

    function maxWithdraw(address owner) public view override returns (uint256) {
        if (block.number == lastDepositBlock[owner]) return 0;
        return super.maxWithdraw(owner);
    }

    function maxRedeem(address owner) public view override returns (uint256) {
        if (block.number == lastDepositBlock[owner]) return 0;
        return super.maxRedeem(owner);
    }
}
