// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {DeployTypes, MainnetConfig} from "./DeployConfig.sol";
import {DeployBase} from "./deploy/DeployBase.sol";
import {StageCore} from "./deploy/StageCore.sol";
import {StageFeeds} from "./deploy/StageFeeds.sol";
import {StageTypes} from "./deploy/StageTypes.sol";
import {StageGenesis} from "./deploy/StageGenesis.sol";

/// @notice Deploys and seals imdUSD v2 from a `DeployTypes.Config`, in test/utils/System.sol's order, in ONE run: the
/// four stages of script/deploy/ back to back. The mainnet launch runs the same stage functions one script per stage
/// (launch tooling not included in this snapshot), resuming from the deployment record; this single run is what every
/// fork and offline test deploys.
///
///   1 core      ImdUSD, Parameters, Pricer, Treasury, Ledger, Redeemer, Liquidator, Migrator + the four wire calls
///   2 feeds     every feed node
///   3 types     joins + wire + addGenesisIlk (+ chain line where on) + the migrator line
///   4 genesis   SavingsVault, FeeNotes, PegHook + peg pool at $1,
///               PricerOracle + Backstop sleeves, the genesis setters, `seal()`
///   (4b bridge  chain configs only: ImdBridge, after the seal)
///
/// The numbers in the stage functions' comments (0-7, 5b, 6a, ...) count steps across the whole run, not stages.
///
/// AUTHORITY. The governance Safe is the `governor` of Parameters and Treasury from construction; the
/// deploying EOA is a `wirer`, and the `deployer` of PricerOracle and both Backstop sleeves until each one's own
/// `seal()`. Every such power is single-use: `wire` once per contract, genesis types/lines/savings until `seal`.
/// Stage 4 ends with `seal()`, after which the EOA can change nothing (test/fork/Deploy.t.sol proves each
/// wirer call reverts; PricerOracle.seal and Backstop.seal stay callable by it as no-ops). No contract has an owner.
///
///   forge script script/Deploy.s.sol --rpc-url $MAINNET_RPC_URL --sender <deployer> --broadcast --verify
contract Deploy is DeployBase, StageCore, StageFeeds, StageTypes, StageGenesis {
    function run() external virtual returns (Deployed memory d) {
        DeployTypes.Config memory cfg = config();
        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        d = _deploy(cfg, deployer);
        vm.stopBroadcast();
    }

    /// @notice What `run()` deploys: the full mainnet config. script/DeployBeta.s.sol overrides it with BetaConfig;
    /// the selection is the script entry named on the command line, never an environment variable.
    function config() public pure virtual returns (DeployTypes.Config memory) {
        return MainnetConfig.get();
    }

    /// @notice For the fork rehearsal: the same deployment, broadcast as `deployer`.
    function deployAs(DeployTypes.Config memory cfg, address deployer) external returns (Deployed memory d) {
        vm.startBroadcast(deployer);
        d = _deploy(cfg, deployer);
        vm.stopBroadcast();
    }

    function _deploy(DeployTypes.Config memory cfg, address me) internal returns (Deployed memory d) {
        delete _gasLog;
        _stageCore(cfg, d, me);
        _stageFeeds(cfg, d);
        _stageTypes(cfg, d, me);
        _stageGenesis(cfg, d);
        _stageSpokes(cfg, d);
        _stageBridge(cfg, d); // stage 7 (reverts NeedsDeployChain in an entry built without StageChain)
    }
}
