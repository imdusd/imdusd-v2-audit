// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SavingsVault} from "../../src/SavingsVault.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {PegHook} from "../../src/peg/PegHook.sol";
import {StableModule} from "../../src/peg/StableModule.sol";
import {IStableModule} from "../../src/peg/IStableModule.sol";
import {ERC4626Adapter} from "../../src/peg/ERC4626Adapter.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IMinterHub} from "../../src/hub/IMinterHub.sol";
import {FeeNotes, ITreasuryNotes} from "../../src/peg/FeeNotes.sol";
import {DeployTypes} from "../DeployConfig.sol";
import {DeployBase} from "./DeployBase.sol";
import {IFeed} from "../../src/interfaces/IFeed.sol";
import {Backstop} from "../../src/backstop/Backstop.sol";
import {IBackstopOracle, ILedgerCover} from "../../src/backstop/IBackstop.sol";
import {PricerOracle} from "../../src/backstop/PricerOracle.sol";

/// @notice Stage 4, the genesis modules and the seal: SavingsVault + its share, FeeNotes (wired both ways, dormant),
/// the PegHook at a mined CREATE2 address with its pool opened at $1 and named the keeper minter,
/// the standing bid (PricerOracle, Backstop sleeves),
/// then `seal()`. After it the deployer can change nothing (Backstop.seal / PricerOracle.seal stay callable as no-ops).
abstract contract StageGenesis is DeployBase {
    function _stageGenesis(DeployTypes.Config memory cfg, Deployed memory d) internal {
        uint256 g;
        // 4. sImdUSD.
        g = gasleft();
        d.savings = new SavingsVault(IERC20(address(d.usd)));
        _rec("SavingsVault", g, type(SavingsVault).creationCode.length + 32);
        g = gasleft();
        d.params.setGenesisSavings(address(d.savings), cfg.savingsShare);
        _rec("params.setGenesisSavings", g, CALL_DATA);

        // 4b. Fee notes: sold for the peg quote to the Treasury; a series opens only through the timelock.
        if (cfg.pegQuote != address(0)) {
            g = gasleft();
            d.notes = new FeeNotes(IERC20(address(d.usd)), IERC20(cfg.pegQuote), ITreasuryNotes(address(d.treasury)), address(d.params));
            _rec("FeeNotes", g, type(FeeNotes).creationCode.length + 128);
            g = gasleft();
            d.treasury.wireNotes(address(d.notes));
            _rec("treasury.wireNotes", g, CALL_DATA);
            g = gasleft();
            d.params.setGenesisNotes(address(d.notes));
            _rec("params.setGenesisNotes", g, CALL_DATA);
        }

        // 4c. The stable module: its launch legs in the constructor. No spoke yet: its hub row arrives by
        // the Safe's 48 h ADD_SPOKE (file H1), so it can mint nothing at genesis.
        if (cfg.stableLegs.length != 0) d.module = _deployModule(cfg, d);

        // 4d. The toll hook: mined CREATE2 address, its pool opened at $1. Fee only: no right anywhere; its
        // toll goes to the stable module. A pool a stranger already opened is the same pool (the hook pins the start price).
        if (cfg.poolManager != address(0)) {
            d.hook = _deployHook(cfg, d);
            (address c0, address c1) =
                d.hook.stableIsToken0() ? (address(d.usd), cfg.pegQuote) : (cfg.pegQuote, address(d.usd));
            d.pegKey = PoolKey(
                Currency.wrap(c0), Currency.wrap(c1), d.hook.BASE_FEE(), d.hook.TICK_SPACING(), IHooks(address(d.hook))
            );
            // Through Multicall3 with allowFailure: a stranger who opened our pool first (at the price the hook
            // pins) cannot make this plan transaction revert; the effect is checked here and by the prefix (initialized()).
            g = gasleft();
            _callAllowingDone(cfg.poolManager, abi.encodeCall(IPoolManager.initialize, (d.pegKey, d.hook.pegSqrtPriceX96())));
            _rec("poolManager.initialize (peg, via Multicall3)", g, CALL_DATA + 200);
            if (!d.hook.initialized()) revert HookNotDeployed();
        }
        // 4e. The standing bid. PricerOracle (genesis tokens mapped, then sealed), the blue Backstop sleeve
        // (wired, genesis types listed, sealed), Parameters pointed at it. All before the seal.
        if (cfg.backstop.enabled) _stageBackstop(cfg, d);

        g = gasleft();
        d.params.seal();
        _rec("params.seal", g, CALL_DATA);
    }

    function _stageBackstop(DeployTypes.Config memory cfg, Deployed memory d) internal {
        uint256 g;
        DeployTypes.BackstopSpec memory b = cfg.backstop;
        g = gasleft();
        d.backstopOracle = new PricerOracle(d.pricer, address(d.params));
        _rec("PricerOracle", g, type(PricerOracle).creationCode.length + 64);
        g = gasleft();
        d.blue = new Backstop(
            IERC20(address(d.usd)), ILedgerCover(address(d.ledger)), IBackstopOracle(address(d.backstopOracle)), "imdUSD Backstop Blue", "bBLUE"
        );
        _rec("Backstop blue", g, type(Backstop).creationCode.length + 256);
        g = gasleft();
        d.blue.wire(address(d.liquidator), address(d.params));
        _rec("backstop.wire", g, CALL_DATA);
        for (uint256 i; i < b.ilks.length; ++i) {
            bytes32 ilk = b.ilks[i].ilk;
            address token = _tokenOf(cfg, ilk);
            g = gasleft();
            d.backstopOracle.setIlk(token, ilk);
            _rec("backstopOracle.setIlk", g, CALL_DATA);
            g = gasleft();
            d.blue.addIlk(ilk, token);
            _rec("backstop.addIlk", g, CALL_DATA + 64);
        }
        g = gasleft();
        d.backstopOracle.seal();
        _rec("backstopOracle.seal", g, CALL_DATA);
        g = gasleft();
        d.blue.seal();
        _rec("blue.seal", g, CALL_DATA);
        g = gasleft();
        d.params.setGenesisBackstops(address(d.blue));
        _rec("params.setGenesisBackstops", g, CALL_DATA);
    }

    /// @dev A sleeve type's token, from the config (a pure plan reads no chain state to decide).
    function _tokenOf(DeployTypes.Config memory cfg, bytes32 ilk) internal pure returns (address) {
        for (uint256 i; i < cfg.ilks.length; ++i) {
            if (cfg.ilks[i].ilk == ilk) return cfg.ilks[i].token;
        }
        revert("backstop: type not in the config");
    }

    /// @dev Where the toll goes: the stable module, or the Treasury on a config without one.
    function _tollSink(Deployed memory d) internal pure returns (address) {
        return address(d.module) != address(0) ? address(d.module) : address(d.treasury);
    }

    /// @dev The spec's starting curve, band and buffer rule (02 section 7) around a config row. Every number is governable.
    function _legConfig(DeployTypes.StableLeg memory s, address adapter) internal pure returns (IStableModule.LegConfig memory c) {
        (c.stable, c.feed, c.maxAge, c.freezeSelector) = (s.stable, s.feed, s.maxAge, s.freezeSelector);
        (c.bandBps, c.reopenDelay) = (100, 6 hours); // mint inside 0.99-1.01; six hours in band to reopen
        (c.cap, c.dailyCap, c.target) = (s.cap, s.dailyCap, s.target);
        (c.feeMin, c.feeMax, c.mintFeeMax) = (0.001e18, 0.005e18, 0.001e18); // exit 0.10% -> 0.50%, mint 0.10% x u
        (c.adapter, c.yieldBps) = (adapter, adapter == address(0) ? 0 : s.yieldBps);
        (c.idleBps, c.idleFloor, c.maxYieldBps) = (2_500, 10_000e18, 2_000); // idle >= max(25%, the first 10,000)
    }

    /// @dev One ERC4626Adapter per leg with a vault, deployed FOR the module's address (this creator's nonce after them),
    /// then the module with every launch leg.
    function _deployModule(DeployTypes.Config memory cfg, Deployed memory d) internal returns (StableModule m) {
        uint256 n = cfg.stableLegs.length;
        uint256 vaults;
        for (uint256 i; i < n; ++i) {
            if (cfg.stableLegs[i].vault != address(0)) ++vaults;
        }
        address next = vm.computeCreateAddress(_creator, vm.getNonce(_creator) + vaults);
        IStableModule.LegConfig[] memory legs = new IStableModule.LegConfig[](n);
        uint256 g;
        for (uint256 i; i < n; ++i) {
            address adapter;
            if (cfg.stableLegs[i].vault != address(0)) {
                g = gasleft();
                adapter = address(new ERC4626Adapter(next, IERC4626(cfg.stableLegs[i].vault)));
                _rec("ERC4626Adapter", g, type(ERC4626Adapter).creationCode.length + 64);
            }
            legs[i] = _legConfig(cfg.stableLegs[i], adapter);
        }
        g = gasleft();
        m = new StableModule(IERC20(address(d.usd)), IMinterHub(address(d.hub)), address(d.timelock), legs);
        _rec("StableModule", g, type(StableModule).creationCode.length + 96 + 576 * n);
        require(address(m) == next, "StableModule: not at the address its adapters were made for");
    }

    function _deployHook(DeployTypes.Config memory cfg, Deployed memory d) internal returns (PegHook) {
        bytes memory init = abi.encodePacked(
            type(PegHook).creationCode, abi.encode(IPoolManager(cfg.poolManager), address(d.usd), cfg.pegQuote, _tollSink(d))
        );
        uint160 flags = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;
        (address a, bytes32 salt) = _create2Mined(init, flags, "PegHook");
        _pegHookSalt = salt;
        return PegHook(a);
    }
}
