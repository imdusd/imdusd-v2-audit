// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {Parameters} from "../../src/Parameters.sol";
import {ParametersRules} from "../../src/ParametersRules.sol";
import {LedgerSettlement} from "../../src/LedgerSettlement.sol";
import {SortedPositions} from "../../src/SortedPositions.sol";
import {Pricer} from "../../src/Pricer.sol";
import {Pulse} from "../../src/Pulse.sol";
import {Treasury, ICoverable} from "../../src/Treasury.sol";
import {Ledger, IPulse} from "../../src/Ledger.sol";
import {PositionNFT} from "../../src/PositionNFT.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {Liquidator} from "../../src/Liquidator.sol";
import {Migrator} from "../../src/Migrator.sol";
import {FixedLoans} from "../../src/spokes/FixedLoans.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {IMinterHub} from "../../src/hub/IMinterHub.sol";
import {ILayerZeroEndpointV2} from "layerzero-v2/protocol/interfaces/ILayerZeroEndpointV2.sol";
import {Timelock} from "../../src/gov/Timelock.sol";
import {DeployTypes} from "../DeployConfig.sol";
import {LzChains} from "../LzPaths.sol";
import {DeployBase} from "./DeployBase.sol";

/// @notice Stage 1, the core: (Pulse where the chain needs one,) ImdUSD, ParametersRules + Parameters, Pricer,
/// Treasury, PositionNFT + LedgerSettlement + Ledger (+ its SortedPositions), `nft.bind`, Redeemer, Liquidator, the MinterHub
/// (constructor numbers, no rows: it can mint nothing), `ledger.wire`, `usd.wire(ledger, hub, params)`, `params.wire`,
/// `treasury.wire`. The token's minters are the Ledger and the hub. A pure plan (DeployBase): no adoption, no record read.
/// The Migrator is a spoke and is deployed in stage 6 (`_stageSpokes`).
abstract contract StageCore is DeployBase {
    function _stageCore(DeployTypes.Config memory cfg, Deployed memory d, address me) internal {
        _creator = me;
        if (cfg.chain.chainId != 0 && block.chainid != cfg.chain.chainId) revert WrongChain(cfg.chain.chainId, block.chainid);
        // A config for a real chain (chainId 0 = offline systems only): the governor must be a contract there (the Safe, L5: an
        // EOA can never be the governor), and the token is built with that chain's LayerZero endpoint, read from the one
        // description (LzChains) and answering its eid: a launch plan can never reach ImdUSD's zero endpoint.
        if (cfg.chain.chainId != 0) {
            if (cfg.governor.code.length == 0) revert NoSafe(block.chainid, cfg.governor);
            LzChains.Chain memory lz = LzChains.byId(cfg.chain.chainId);
            if (cfg.bridge.endpoint != lz.endpoint || lz.endpoint.code.length == 0 || ILayerZeroEndpointV2(lz.endpoint).eid() != lz.eid) {
                revert BadEndpoint(block.chainid, cfg.bridge.endpoint);
            }
        }
        // The chain's Timelock first: governor = the chain's Safe; every governed contract below takes it.
        uint256 g = gasleft();
        d.timelock = new Timelock(cfg.governor);
        _rec("Timelock", g, type(Timelock).creationCode.length + 32);
        // 0. The sequencer-outage grace, where the chain needs one: the Ledger pokes it on every accrual.
        if (cfg.chain.pulse) {
            g = gasleft();
            d.pulse = _newPulse(cfg.chain.pulseGap, cfg.chain.pulseGrace);
            _rec("Pulse", g, type(Pulse).creationCode.length + 64);
        }
        g = gasleft();
        d.usd = new ImdUSD(me, cfg.flashCap, cfg.bridge.endpoint);
        _rec("ImdUSD", g, type(ImdUSD).creationCode.length + 64);
        // The rules module first (audit wave 3): Parameters takes its address.
        g = gasleft();
        ParametersRules rules_ = new ParametersRules(address(d.timelock));
        _rec("ParametersRules", g, type(ParametersRules).creationCode.length + 32);
        g = gasleft();
        d.params = new Parameters(address(d.timelock), me, rules_);
        _rec("Parameters", g, type(Parameters).creationCode.length + 96);
        g = gasleft();
        d.pricer = new Pricer(d.params);
        _rec("Pricer", g, type(Pricer).creationCode.length + 32);
        g = gasleft();
        d.treasury = new Treasury(address(d.timelock), IERC20(address(d.usd)), me);
        _rec("Treasury", g, type(Treasury).creationCode.length + 96);
        g = gasleft();
        PositionNFT nft_ = new PositionNFT(me); // first, so the Ledger's creation code stays under EIP-3860
        _rec("PositionNFT", g, type(PositionNFT).creationCode.length + 32);
        // The settlement module next, for the Ledger this deployer creates right after it and that Ledger's SortedPositions
        // (its first creation); both addresses are fixed by the deployer's nonce (the plan's addresses are all known).
        address next = vm.computeCreateAddress(me, vm.getNonce(me) + 1);
        g = gasleft();
        LedgerSettlement s_ = new LedgerSettlement(
            d.usd, d.params, d.pricer, address(d.treasury), me, IPulse(address(d.pulse)),
            SortedPositions(vm.computeCreateAddress(next, 1)), nft_, next
        );
        _rec("LedgerSettlement", g, type(LedgerSettlement).creationCode.length + 288);
        g = gasleft();
        d.ledger = new Ledger(d.usd, d.params, d.pricer, address(d.treasury), me, IPulse(address(d.pulse)), nft_, s_);
        _rec("Ledger (+SortedPositions)", g, type(Ledger).creationCode.length + 256);
        require(address(d.ledger) == next, "Ledger: not at the settlement module's address");
        g = gasleft();
        nft_.bind(address(d.ledger));
        _rec("positionNFT.bind", g, CALL_DATA);
        g = gasleft();
        d.redeemer = new Redeemer(d.ledger);
        _rec("Redeemer", g, type(Redeemer).creationCode.length + 32);
        g = gasleft();
        d.liquidator = new Liquidator(d.ledger, d.pricer);
        _rec("Liquidator", g, type(Liquidator).creationCode.length + 64);
        // The minter hub: numbers only, no wirer, no seal, no rows. Spokes arrive by its own 48 h ADD_SPOKE.
        g = gasleft();
        d.hub = new MinterHub(
            d.usd, address(d.timelock), address(d.treasury), cfg.hub.totalCap, cfg.hub.exoticCap, cfg.hub.exoticFloor, cfg.hub.reserveMultiple
        );
        _rec("MinterHub", g, type(MinterHub).creationCode.length + 224);
        g = gasleft();
        d.ledger.wire(address(d.redeemer), address(d.liquidator));
        _rec("ledger.wire", g, CALL_DATA);
        g = gasleft();
        d.usd.wire(address(d.ledger), address(d.hub), address(d.params));
        _rec("usd.wire", g, CALL_DATA);
        g = gasleft();
        d.params.wire(address(d.ledger), address(d.usd));
        _rec("params.wire", g, CALL_DATA);
        g = gasleft();
        d.treasury.wire(ICoverable(address(d.ledger)));
        _rec("treasury.wire", g, CALL_DATA);
    }

    /// @notice Stage 6 on the core's side, Ethereum only: the Migrator (v1 -> v2 1:1) and FixedLoans, both exotic hub
    /// spokes with no row: inert until the Safe's ADD_SPOKE (H4 last and small, H2 for fixed loans, which also need the
    /// Safe's `affirm` in file FL). Skipped on a chain with no v1 / no fixed-loan config (4663).
    function _stageSpokes(DeployTypes.Config memory cfg, Deployed memory d) internal {
        if (cfg.v1 == address(0)) return;
        uint256 g = gasleft();
        d.migrator = new Migrator(IERC20(cfg.v1), d.usd, IMinterHub(address(d.hub)));
        _rec("Migrator", g, type(Migrator).creationCode.length + 96);
        if (cfg.fixedLoans.collateral == address(0)) return;
        g = gasleft();
        d.fixedLoans = new FixedLoans(
            IMinterHub(address(d.hub)), IERC20(cfg.fixedLoans.collateral), address(d.treasury), address(d.timelock),
            cfg.fixedLoans.lendPrice, cfg.fixedLoans.terms, cfg.fixedLoans.limits
        );
        _rec("FixedLoans", g, type(FixedLoans).creationCode.length + 544);
    }
}
