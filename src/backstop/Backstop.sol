// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BackstopCommon} from "../common/BackstopCommon.sol";
import {IBackstop, IBackstopOracle, ILedgerCover} from "./IBackstop.sol";

/// @title The core's Backstop sleeve: BackstopCommon with its own type records.
/// @notice One instance per chain: the blue sleeve (ETH, BTC, staked stables).
contract Backstop is BackstopCommon {
    struct Ilk {
        address token; // the collateral a liquidation of this type pays out
        uint64 listedAt;
        bool on;
    }

    ILedgerCover public immutable ledger;

    mapping(bytes32 ilk => Ilk) public ilks;

    event IlkListed(bytes32 indexed ilk, address token);

    constructor(IERC20 imdUSD_, ILedgerCover ledger_, IBackstopOracle oracle_, string memory name_, string memory symbol_)
        BackstopCommon(imdUSD_, oracle_, name_, symbol_)
    {
        ledger = ledger_;
    }

    /// @notice Deployer, once: the Liquidator (bids) and Parameters (listing after seal).
    function wire(address liquidator_, address params_) external {
        _wire(liquidator_, params_);
    }

    /// @notice List a type: the deployer before `seal`, then only Parameters. A type disabled
    /// earlier may be listed again with the same token (disabling is not final); its listing restarts.
    function addIlk(bytes32 ilk, address token) external onlyLister {
        Ilk storage k = ilks[ilk];
        if (k.token != address(0)) {
            if (k.on || k.token != token) revert Exists();
            k.on = true;
            k.listedAt = uint64(block.timestamp);
        } else {
            _register(ilk, token);
            ilks[ilk] = Ilk({token: token, listedAt: uint64(block.timestamp), on: true});
        }
        emit IlkListed(ilk, token);
    }

    function _ilk(bytes32 ilk) internal view override returns (address, bool) {
        Ilk storage k = ilks[ilk];
        return (k.token, k.on);
    }

    function _switchOff(bytes32 ilk) internal override {
        ilks[ilk].on = false;
    }
}
