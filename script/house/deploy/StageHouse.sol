// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ImdUSD} from "../../../src/ImdUSD.sol";
import {MinterHub} from "../../../src/hub/MinterHub.sol";
import {Parameters} from "../../../src/house/Parameters.sol";
import {ParametersRules} from "../../../src/house/ParametersRules.sol";
import {LedgerSettlement} from "../../../src/house/LedgerSettlement.sol";
import {SortedPositions} from "../../../src/SortedPositions.sol";
import {Pricer} from "../../../src/house/Pricer.sol";
import {Treasury, ICoverable} from "../../../src/house/Treasury.sol";
import {Ledger, IPulse} from "../../../src/house/Ledger.sol";
import {PositionNFT} from "../../../src/PositionNFT.sol";
import {Liquidator} from "../../../src/house/Liquidator.sol";
import {Backstop} from "../../../src/house/backstop/Backstop.sol";
import {IBackstopOracle, ILedgerCover} from "../../../src/house/backstop/IBackstop.sol";
import {PricerOracle} from "../../../src/house/backstop/PricerOracle.sol";
import {DeployTypes, HouseConfig} from "../DeployConfig.sol";
import {Timelock} from "../../../src/gov/Timelock.sol";
import {DeployBase} from "./DeployBase.sol";
import {StageFeeds} from "./StageFeeds.sol";
import {StageTypes} from "./StageTypes.sol";
import {StageDepth} from "./StageDepth.sol";

/// @notice Stage 5 on Ethereum: the IMD house, against the CORE token and hub. A PURE PLAN:
/// it starts from an empty `Deployed`, so the house stage helpers it reuses (`_stageFeeds`, `_stageTypes`, `_deploySeats`,
/// `_stageDepth`, written for the pre-strip resumable tooling) always take their "deploy" branch; nothing is adopted.
///   core: house ParametersRules + Parameters, Pricer, Treasury, PositionNFT + LedgerSettlement + Ledger (token = the core
///         imdUSD), nft.bind, Liquidator, ledger.wire(liquidator), params.wire(ledger, usd), treasury.wire(ledger) (approves
///         the Ledger). The house is NOT usd.wire'd and has no hub row: it can mint nothing until file H2 applies.
///   feeds: the sIMD / NHI / seat legs, the proven pool price, their products and rates (HouseConfig's closure).
///   types: SIMD (line 0) + the seat type (SeatJoin, SeatFeed, SeatSpotLeg; line 0), grace off.
///   genesis: ImdDepth + samplers, the depth rule, the edge sleeve (PricerOracle mapped + sealed, Backstop edge wired with no
///         seller, SIMD listed, sealed), setGenesisBackstops(0, edge, premium), the edge type, then the seal.
/// Called by the Ethereum plan (script/launch/Plan.s.sol) with the core's addresses; it broadcasts as `me` itself.
contract StageHouse is DeployBase, StageFeeds, StageTypes, StageDepth {
    function config() public pure returns (DeployTypes.Config memory) {
        return HouseConfig.get();
    }

    /// @notice For each deployed feed node, its index in MainnetConfig's list (the house record's index space).
    function feedOrigin() external pure returns (uint8[] memory from) {
        (, from) = HouseConfig.build();
    }

    /// @notice The house plan as `me` (a broadcast from this contract's frame: every create and call is `me`'s transaction).
    function deploy(address me, ImdUSD usd, MinterHub hub) external returns (Deployed memory d) {
        DeployTypes.Config memory cfg = config();
        vm.startBroadcast(me);
        d.usd = usd;
        d.hub = hub;
        _houseCore(cfg, d, me);
        _stageFeeds(cfg, d);
        _stageTypes(cfg, d, me);
        _houseGenesis(cfg, d);
        vm.stopBroadcast();
    }

    function _houseCore(DeployTypes.Config memory cfg, Deployed memory d, address me) internal {
        // The house is governed through the CHAIN's Timelock: the one the core hub was built with (no transaction).
        d.timelock = Timelock(d.hub.timelock());
        require(d.timelock.governor() == cfg.governor, "house: the hub's Timelock serves another governor");
        uint256 g = gasleft();
        ParametersRules rules_ = new ParametersRules(address(d.timelock));
        _rec("house ParametersRules", g, type(ParametersRules).creationCode.length + 32);
        g = gasleft();
        d.params = new Parameters(address(d.timelock), me, rules_);
        _rec("house Parameters", g, type(Parameters).creationCode.length + 96);
        g = gasleft();
        d.pricer = new Pricer(d.params);
        _rec("house Pricer", g, type(Pricer).creationCode.length + 32);
        g = gasleft();
        d.treasury = new Treasury(address(d.timelock), IERC20(address(d.usd)), me);
        _rec("house Treasury", g, type(Treasury).creationCode.length + 96);
        g = gasleft();
        PositionNFT nft_ = new PositionNFT(me);
        _rec("house PositionNFT", g, type(PositionNFT).creationCode.length + 32);
        address next = vm.computeCreateAddress(me, vm.getNonce(me) + 1);
        g = gasleft();
        LedgerSettlement s_ = new LedgerSettlement(
            d.usd, d.params, d.pricer, address(d.treasury), me, IPulse(address(0)), SortedPositions(vm.computeCreateAddress(next, 1)),
            nft_, next
        );
        _rec("house LedgerSettlement", g, type(LedgerSettlement).creationCode.length + 288);
        g = gasleft();
        d.ledger = new Ledger(d.usd, d.params, d.pricer, address(d.treasury), me, IPulse(address(0)), nft_, s_);
        _rec("house Ledger (+SortedPositions)", g, type(Ledger).creationCode.length + 256);
        require(address(d.ledger) == next, "house Ledger: not at the settlement module's address");
        g = gasleft();
        nft_.bind(address(d.ledger));
        _rec("house positionNFT.bind", g, CALL_DATA);
        g = gasleft();
        d.liquidator = new Liquidator(d.ledger, d.pricer);
        _rec("house Liquidator", g, type(Liquidator).creationCode.length + 64);
        g = gasleft();
        d.ledger.wire(address(d.liquidator));
        _rec("house ledger.wire", g, CALL_DATA);
        g = gasleft();
        d.params.wire(address(d.ledger), address(d.usd));
        _rec("house params.wire", g, CALL_DATA);
        g = gasleft();
        d.treasury.wire(ICoverable(address(d.ledger)));
        _rec("house treasury.wire", g, CALL_DATA);
    }

    function _houseGenesis(DeployTypes.Config memory cfg, Deployed memory d) internal {
        uint256 g;
        if (cfg.depth.enabled) _stageDepth(cfg, d);
        g = gasleft();
        d.params.setGenesisDepthRule(cfg.depthIlk, cfg.depthK, cfg.depthIMD, cfg.otherImdLines, cfg.otherImdChop);
        _rec("house params.setGenesisDepthRule", g, CALL_DATA);
        // The edge sleeve (first loss on SIMD; no Allocator, no blue sleeve in the house).
        g = gasleft();
        d.backstopOracle = new PricerOracle(d.pricer, address(d.params));
        _rec("house PricerOracle", g, type(PricerOracle).creationCode.length + 64);
        g = gasleft();
        d.edge = new Backstop(
            IERC20(address(d.usd)), ILedgerCover(address(d.ledger)), IBackstopOracle(address(d.backstopOracle)), true,
            "imdUSD Backstop Edge", "bEDGE"
        );
        _rec("house Backstop edge", g, type(Backstop).creationCode.length + 256);
        g = gasleft();
        d.edge.wire(address(d.liquidator), address(d.params), address(0));
        _rec("house backstop.wire", g, CALL_DATA);
        DeployTypes.SleeveIlk memory si = cfg.backstop.ilks[0];
        address token = cfg.ilks[0].token;
        require(cfg.ilks[0].ilk == si.ilk, "house: the edge listing is the house type");
        g = gasleft();
        d.backstopOracle.setIlk(token, si.ilk);
        _rec("house backstopOracle.setIlk", g, CALL_DATA);
        g = gasleft();
        d.edge.addIlk(si.ilk, token, si.genesisLine, si.saleMax, si.saleMax / 1 days);
        _rec("house backstop.addIlk", g, CALL_DATA + 64);
        g = gasleft();
        d.backstopOracle.seal();
        _rec("house backstopOracle.seal", g, CALL_DATA);
        g = gasleft();
        d.edge.seal();
        _rec("house edge.seal", g, CALL_DATA);
        g = gasleft();
        d.params.setGenesisBackstops(address(0), address(d.edge), cfg.backstop.edgePremium);
        _rec("house params.setGenesisBackstops", g, CALL_DATA);
        g = gasleft();
        d.params.setGenesisEdgeIlk(si.ilk);
        _rec("house params.setGenesisEdgeIlk", g, CALL_DATA);
        g = gasleft();
        d.params.seal();
        _rec("house params.seal", g, CALL_DATA);
    }
}
