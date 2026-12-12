// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Pulse} from "../../src/Pulse.sol";
import {ImdBridge, IMintableBurnable} from "../../src/bridge/ImdBridge.sol";
import {ILayerZeroEndpointV2} from "layerzero-v2/protocol/interfaces/ILayerZeroEndpointV2.sol";
import {MarketCalendar2} from "../../src/stocks/MarketCalendar2.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";
import {MorphoLender} from "../../src/morpho/MorphoLender.sol";
import {IMorphoLender} from "../../src/morpho/IMorphoLender.sol";
import {StockMarketSeeder} from "../../src/morpho/StockMarketSeeder.sol";
import {StockLiquidator} from "../../src/morpho/StockLiquidator.sol";
import {IMorpho} from "../../src/vendor/morpho/IMorpho.sol";
import {IMinterHub} from "../../src/hub/IMinterHub.sol";
import {DeployTypes, BaseConfig, RobinhoodConfig, StocksConfig} from "../DeployConfig.sol";
import {DeployBase} from "./DeployBase.sol";

/// @notice The chain parts (07): Pulse, ImdBridge (stage 7, every chain), the 4663 stock stage and Base's lender (stage 6). Built only into
/// the plan entries that deploy them (script/launch/Plan.s.sol, script/DeployChain.s.sol), so the mainnet one-run entry
/// never embeds this creation code. A pure plan like every stage (DeployBase): no adoption, no record read.
abstract contract StageChain is DeployBase {
    function _newPulse(uint64 gap, uint64 grace) internal virtual override returns (Pulse) {
        return new Pulse(gap, grace);
    }

    function _newBridge(address endpoint, address token, address governor, address treasury)
        internal
        virtual
        override
        returns (ImdBridge)
    {
        return new ImdBridge(ILayerZeroEndpointV2(endpoint), IMintableBurnable(token), governor, treasury);
    }

    /// @notice Stage 6 on 4663: the calendar (governor = the 4663 Safe, seeded 2026-2028), one
    /// StockOracle per ticker (loan token = this chain's imdUSD, which must exist first: its decimals() is read), the
    /// MorphoLender (a hub spoke with no row: inert until file H3), the seeder and our liquidator. Markets are NOT created
    /// here: creation needs imdUSD on 4663 and a regular session (file ML).
    function _stageStocks(DeployTypes.Config memory cfg, Deployed memory d) internal {
        uint256 g;
        (uint32[] memory closed, uint32[] memory early) = RobinhoodConfig.nyse2026to2028();
        g = gasleft();
        d.calendar = new MarketCalendar2(address(d.timelock), closed, early);
        _rec("MarketCalendar2", g, type(MarketCalendar2).creationCode.length + 32 * (closed.length + early.length + 6));
        StocksConfig.Ticker[] memory t = StocksConfig.tickers();
        d.stockOracles = new StockOracle[](t.length);
        for (uint256 i; i < t.length; ++i) {
            g = gasleft();
            d.stockOracles[i] = new StockOracle(
                StockOracle.Config({
                    token: t[i].token,
                    loanToken: address(d.usd),
                    feed: t[i].feed,
                    calendar: address(d.calendar),
                    morpho: StocksConfig.MORPHO,
                    governor: cfg.governor,
                    sessionRounds: t[i].sessionRounds,
                    jump: t[i].jump,
                    smallStep: StocksConfig.SMALL_STEP,
                    maxAnswer: StocksConfig.MAX_ANSWER,
                    minAnswer: t[i].minAnswer,
                    pulse: address(d.pulse) // the sequencer grace: the chain's sequencer grace (4663 deploys one for the core)
                })
            );
            _rec("StockOracle", g, type(StockOracle).creationCode.length + 384);
        }
        g = gasleft();
        d.lender = new MorphoLender(
            IMorpho(StocksConfig.MORPHO), IMinterHub(address(d.hub)), address(d.treasury), address(d.timelock), StocksConfig.IRM,
            StocksConfig.ALLOCATOR, address(d.calendar), // the chain's calendar: STOCK_ORACLES on
            address(d.pulse) // the chain's Pulse: every approved oracle reads it (goal audit 2 SO-2)
        );
        _rec("MorphoLender", g, type(MorphoLender).creationCode.length + 224);
        g = gasleft();
        d.seeder = new StockMarketSeeder(IMorpho(StocksConfig.MORPHO));
        _rec("StockMarketSeeder", g, type(StockMarketSeeder).creationCode.length + 32);
        g = gasleft();
        d.stockLiquidator = new StockLiquidator(
            IMorpho(StocksConfig.MORPHO), IMorphoLender(address(d.lender)), IERC20(address(d.usd)), StocksConfig.OPERATOR,
            cfg.governor, address(d.treasury)
        );
        _rec("StockLiquidator", g, type(StockLiquidator).creationCode.length + 192);
    }

    /// @notice Stage 6 on Base: the blue-chip MorphoLender (the stock lender's shape: the same contract, STOCK_ORACLES off). No market
    /// is approved and the hub has no row for it, so it can supply nothing until the Safe's 48 h ADD_SPOKE and APPROVE.
    function _stageBlueLender(DeployTypes.Config memory cfg, Deployed memory d) internal {
        uint256 g = gasleft();
        d.lender = new MorphoLender(
            IMorpho(BaseConfig.MORPHO), IMinterHub(address(d.hub)), address(d.treasury), address(d.timelock), BaseConfig.IRM,
            BaseConfig.LENDER_ALLOCATOR, address(0), address(0) // no calendar, no Pulse: a blue-chip lender (STOCK_ORACLES off)
        );
        _rec("MorphoLender", g, type(MorphoLender).creationCode.length + 224);
    }
}
