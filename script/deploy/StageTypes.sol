// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {ParametersBase} from "../../src/ParametersBase.sol";
import {Parameters} from "../../src/Parameters.sol";
import {Join} from "../../src/Join.sol";
import {IFeed} from "../../src/interfaces/IFeed.sol";
import {DeployTypes} from "../DeployConfig.sol";
import {DeployBase} from "./DeployBase.sol";

/// @notice Stage 3, the collateral types: one join per type, wired, registered at genesis
/// where a config turns them on; and the chain's debt cap where capped. (Day 1: no migrator line here; the Migrator's
/// cap is its row in the minter hub, added by the hub's own 48 h proposal.)
abstract contract StageTypes is DeployBase {

    function _stageTypes(DeployTypes.Config memory cfg, Deployed memory d, address me) internal {
        uint256 g;
        // 3. Collateral types: one join each, wired, then registered at genesis (every line 0 at genesis on the
        // launch configs; the Safe's file C1 raises them once the stable module holds its seed).
        d.joins = new Join[](cfg.ilks.length);
        for (uint256 i; i < cfg.ilks.length; ++i) {
            DeployTypes.IlkSpec memory s = cfg.ilks[i];
            g = gasleft();
            Join join = new Join(s.token, me);
            _rec("Join", g, type(Join).creationCode.length + 64);
            g = gasleft();
            join.wire(address(d.ledger));
            _rec("join.wire", g, CALL_DATA);
            d.joins[i] = join;
            g = gasleft();
            d.params.addGenesisIlk(s.ilk, _ilkConfig(s, address(join), d.feeds), s.risk);
            _rec("params.addGenesisIlk", g, 1_000);
        }
        // 3c. The chain's global debt cap, where the chain is capped. Never uncapped afterwards.
        if (cfg.chain.capped) {
            g = gasleft();
            d.params.setGenesisChainLine(cfg.chain.chainLine);
            _rec("params.setGenesisChainLine", g, CALL_DATA);
        }
        // 3d. The exotic margin of the core brake, where the config sets one.
        if (cfg.chain.exoticMargin != 0) {
            g = gasleft();
            d.params.setGenesisExoticMargin(cfg.chain.exoticMargin);
            _rec("params.setGenesisExoticMargin", g, CALL_DATA);
        }
    }
}
