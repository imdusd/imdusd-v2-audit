// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Script} from "forge-std/Script.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {Parameters} from "../../src/Parameters.sol";
import {Ledger} from "../../src/Ledger.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {StableModule} from "../../src/peg/StableModule.sol";
import {ImdBridge} from "../../src/bridge/ImdBridge.sol";
import {Migrator} from "../../src/Migrator.sol";
import {Treasury} from "../../src/Treasury.sol";
import {MorphoLender} from "../../src/morpho/MorphoLender.sol";
import {DeployTypes, BaseConfig, EthConfig, RobinhoodConfig} from "../DeployConfig.sol";

/// @notice What the post-deploy scripts share (Safe files, bridge files): the config entry and THE PLAN's addresses
/// (<LAUNCH_OUT>/plan-meta.json, written by script/launch/Plan.s.sol). Addresses come from the plan, never from a record
/// (the record is a log). A file is written only on a chain where every planned piece has code; launch.sh
/// writes Safe files only after `close` (the strict prefix check at k = n) passed.
abstract contract LaunchBase is Script {
    function configName() public pure virtual returns (string memory);

    function config() public pure virtual returns (DeployTypes.Config memory);

    function _out() internal view returns (string memory) {
        return vm.envOr("LAUNCH_OUT", string.concat("deploy/mainnet/out/", configName()));
    }

    function _meta() internal view returns (string memory) {
        return vm.readFile(string.concat(_out(), "/plan-meta.json"));
    }

    /// @notice The address of the `nth` (0-based) piece named `name` in the plan.
    function _piece(string memory name, uint256 nth) internal view virtual returns (address) {
        string memory j = _meta();
        string[] memory names = vm.parseJsonStringArray(j, ".pieceNames");
        address[] memory addrs = vm.parseJsonAddressArray(j, ".pieceAddrs");
        for (uint256 i; i < names.length; ++i) {
            if (keccak256(bytes(names[i])) == keccak256(bytes(name))) {
                if (nth == 0) return addrs[i];
                --nth;
            }
        }
        return address(0);
    }

    function _piece(string memory name) internal view returns (address) {
        return _piece(name, 0);
    }

    /// @notice Every planned piece has code on this chain (the full prefix check is launch.sh's `close`).
    function _landed() internal view virtual {
        string memory j = _meta();
        require(vm.parseJsonUint(j, ".chainId") == block.chainid, "plan-meta.json is for another chain");
        address[] memory addrs = vm.parseJsonAddressArray(j, ".pieceAddrs");
        for (uint256 i; i < addrs.length; ++i) require(addrs[i].code.length != 0, "a planned piece has no code: the launch has not closed");
    }

    function _usd() internal view returns (ImdUSD) {
        return ImdUSD(_piece("ImdUSD"));
    }

    function _params() internal view returns (Parameters) {
        return Parameters(_piece("Parameters"));
    }

    function _hub() internal view returns (MinterHub) {
        return MinterHub(_piece("MinterHub"));
    }

    function _module() internal view returns (StableModule) {
        return StableModule(_piece("StableModule"));
    }

    function _bridge() internal view returns (ImdBridge) {
        return ImdBridge(_piece("ImdBridge"));
    }
}

abstract contract EthEntry is LaunchBase {
    function configName() public pure override returns (string memory) {
        return "eth";
    }

    function config() public pure override returns (DeployTypes.Config memory) {
        return EthConfig.get();
    }
}

abstract contract RobinhoodEntry is LaunchBase {
    function configName() public pure override returns (string memory) {
        return "robinhood";
    }

    function config() public pure override returns (DeployTypes.Config memory) {
        return RobinhoodConfig.launch();
    }
}

abstract contract BaseChainEntry is LaunchBase {
    function configName() public pure override returns (string memory) {
        return "base";
    }

    function config() public pure override returns (DeployTypes.Config memory) {
        return BaseConfig.launch();
    }
}
