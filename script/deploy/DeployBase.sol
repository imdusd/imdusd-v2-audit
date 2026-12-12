// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Script} from "forge-std/Script.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {ParametersBase} from "../../src/ParametersBase.sol";
import {Parameters} from "../../src/Parameters.sol";
import {Pricer} from "../../src/Pricer.sol";
import {Treasury} from "../../src/Treasury.sol";
import {Ledger} from "../../src/Ledger.sol";
import {Pulse} from "../../src/Pulse.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {Liquidator} from "../../src/Liquidator.sol";
import {Migrator} from "../../src/Migrator.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {Join} from "../../src/Join.sol";
import {SavingsVault} from "../../src/SavingsVault.sol";
import {IFeed} from "../../src/interfaces/IFeed.sol";
import {RateFeed} from "../../src/feeds/RateFeed.sol";
import {ChainlinkFeed} from "../../src/feeds/ChainlinkFeed.sol";
import {ProductFeed} from "../../src/feeds/ProductFeed.sol";
import {Backstop} from "../../src/backstop/Backstop.sol";
import {PricerOracle} from "../../src/backstop/PricerOracle.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {PegHook} from "../../src/peg/PegHook.sol";
import {StableModule} from "../../src/peg/StableModule.sol";
import {FeeNotes} from "../../src/peg/FeeNotes.sol";
import {ImdBridge} from "../../src/bridge/ImdBridge.sol";
import {MarketCalendar2} from "../../src/stocks/MarketCalendar2.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";
import {MorphoLender} from "../../src/morpho/MorphoLender.sol";
import {StockMarketSeeder} from "../../src/morpho/StockMarketSeeder.sol";
import {StockLiquidator} from "../../src/morpho/StockLiquidator.sol";
import {FixedLoans} from "../../src/spokes/FixedLoans.sol";
import {Timelock} from "../../src/gov/Timelock.sol";
import {DeployTypes} from "../DeployConfig.sol";

/// @notice What every deploy stage shares: the `Deployed` record, the per-transaction gas log and the CREATE2 mining.
/// It names contract TYPES only and holds no creation code, so a stage that inherits it embeds nothing it does not deploy.
///
/// PREFIX-OR-ABANDON: every stage is a PURE PLAN. A stage always deploys every piece it names, in order, from
/// the deployer's next nonce; it never reads a record and never adopts an existing contract. So the whole launch is a
/// function of (config, deployer, start nonce) and every address is createAddress(deployer, startNonce + k). Resuming is
/// not done here: deploy/mainnet/launch.sh sends the plan's transactions one by one and continues only from an exact
/// prefix (script/launch/Prefix.s.sol), or stops for good. The one CREATE2 piece (the toll hook) is the exception that
/// a stranger may place first: its init code fixes its address and code, so a present, identical hook is the plan's own.
interface IMulticall3 {
    struct Call3 {
        address target;
        bool allowFailure;
        bytes callData;
    }

    struct Result {
        bool success;
        bytes returnData;
    }

    function aggregate3(Call3[] calldata calls) external payable returns (Result[] memory);
}

abstract contract DeployBase is Script {
    struct Deployed {
        ImdUSD usd;
        Parameters params;
        Pricer pricer;
        Treasury treasury;
        Ledger ledger;
        Redeemer redeemer;
        Liquidator liquidator;
        MinterHub hub;
        Migrator migrator;
        SavingsVault savings;
        FeeNotes notes;
        PegHook hook;
        PoolKey pegKey;
        IFeed[] feeds;
        Join[] joins;
        // optional modules (zero when switched off)
        // chain-specific: zero on mainnet
        Pulse pulse;
        ImdBridge bridge;
        // The standing bid (zero when the config has no backstop)
        PricerOracle backstopOracle;
        Backstop blue;
        // the stable module (zero when the config has no launch legs)
        StableModule module;
        // fixed loans, stage 6 on Ethereum (zero elsewhere)
        FixedLoans fixedLoans;
        // the Morpho lender, stage 6 on 4663 (zero / empty elsewhere)
        MarketCalendar2 calendar;
        StockOracle[] stockOracles;
        MorphoLender lender;
        StockMarketSeeder seeder;
        StockLiquidator stockLiquidator;
        // the structure pass: the chain's one Timelock, deployed first (every governed contract is built with it)
        Timelock timelock;
    }

    /// @notice One broadcast transaction's gas, estimated from inside the simulation: the gas the call or create used
    /// in this frame + 21,000 base + 16 per byte of calldata (init code for a create, every byte counted as non-zero).
    /// It is an upper bound for the execution part only when access lists are cold; the fork test adds a margin.
    struct GasRow {
        string label;
        uint256 gas;
    }

    GasRow[] internal _gasLog;

    /// @dev Who creates the contracts of this run (set by stage 1). The stable module's adapters are deployed for the
    /// module's address before the module exists, so that address is computed from this account's nonce.
    address internal _creator;

    /// @notice The CREATE2 salts the mining found (recorded so a verifier can re-derive each hook's address).
    bytes32 internal _pegHookSalt;

    function gasLog() external view returns (GasRow[] memory) {
        return _gasLog;
    }

    function pegHookSalt() external view returns (bytes32) {
        return _pegHookSalt;
    }

    function _rec(string memory label, uint256 g0, uint256 dataLen) internal {
        uint256 used = g0 - gasleft();
        _gasLog.push(GasRow(label, used + 21_000 + 16 * dataLen));
        _afterTx();
    }

    /// @dev A no-op in every deploy (a test hook: the launch-prefix fork test moves the clock between transactions).
    function _afterTx() internal virtual {}

    uint256 internal constant CALL_DATA = 400; // calldata bound for a plain call (wire, register, initialize)

    error WrongChain(uint256 expected, uint256 actual);
    /// @notice A deploy on a real chain whose governor has no code (on an L2: until the Safe is created there, SafeEverywhere).
    error NoSafe(uint256 chainId, address governor);
    /// @notice A real chain's config whose endpoint is not that chain's EndpointV2 (LzChains) or does not answer its eid.
    error BadEndpoint(uint256 chainId, address endpoint);
    error HookNotDeployed();
    error BadNode(uint256 index);
    function _ilkConfig(DeployTypes.IlkSpec memory s, address join, IFeed[] memory feeds)
        internal
        pure
        returns (ParametersBase.Config memory)
    {
        return ParametersBase.Config({
            token: s.token,
            join: join,
            median: feeds[s.median],
            spot: feeds[s.spot],
            yieldRate: s.yieldRate == DeployTypes.NONE ? address(0) : address(feeds[s.yieldRate]),
            pegAggregator: s.pegAggregator,
            redeemable: s.redeemable
        });
    }

    // ---- chain parts. Built only by script/DeployChain.s.sol (DeployRobinhood), so the mainnet entries stay small
    // enough to be deployed in a mainnet-fork test (their runtime embeds every module's creation code).
    error NeedsDeployChain();

    function _newPulse(uint64, uint64) internal virtual returns (Pulse) {
        revert NeedsDeployChain();
    }

    function _newBridge(address, address, address, address) internal virtual returns (ImdBridge) {
        revert NeedsDeployChain();
    }

    /// @notice Stage 7: the ImdBridge. NOT a minter (SET_BRIDGE is the Safe's file B1) and NO path (file B2, created paused).
    function _stageBridge(DeployTypes.Config memory cfg, Deployed memory d) internal {
        if (!cfg.bridge.enabled) return;
        uint256 g = gasleft();
        d.bridge = _newBridge(cfg.bridge.endpoint, address(d.usd), address(d.timelock), address(d.treasury));
        _rec("ImdBridge", g, type(ImdBridge).creationCode.length + 160);
    }

    // ---- CREATE2 through the deterministic deployer (both v4 hooks)

    /// @dev Foundry's deterministic CREATE2 deployer (present on mainnet and on every fork).
    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    /// @dev Multicall3 (the same address on Ethereum, Base and 4663; checked on each chain, R5 table).
    address internal constant MULTICALL3 = 0xcA11bde05977b3631167028862bE2a173976CA11;

    /// @dev A plan call that a stranger may have made first WITH THE SAME EFFECT (the toll hook's CREATE2 from its
    /// public init code; the pool's initialize, whose price the hook pins): sent through Multicall3 with allowFailure, so it
    /// mines with status 1 whether the inner call succeeds or finds the effect already there; the caller then checks the
    /// effect itself. The plan stays the same transaction list whatever a stranger did (and before or after the plan block).
    function _callAllowingDone(address target, bytes memory data) internal {
        IMulticall3.Call3[] memory c = new IMulticall3.Call3[](1);
        c[0] = IMulticall3.Call3(target, true, data);
        IMulticall3(MULTICALL3).aggregate3(c);
    }

    /// @dev Mine the FIRST salt whose CREATE2 address carries exactly `flags` as its permission bits (a pure function of the
    /// init code), then deploy through the deterministic deployer (the address is the same whoever broadcasts), the call
    /// wrapped by _callAllowingDone: if that address already has code it is the same init code at the same salt, so the
    /// same contract (L1's one adoption), and the wrapped call mines as a no-op. Always one planned transaction.
    function _create2Mined(bytes memory init, uint160 flags, string memory label)
        internal
        returns (address a, bytes32 salt_)
    {
        bytes32 initHash = keccak256(init);
        for (uint256 salt;; ++salt) {
            a = _create2Address(bytes32(salt), initHash);
            if (uint160(a) & Hooks.ALL_HOOK_MASK != flags) continue;
            uint256 g = gasleft();
            _callAllowingDone(CREATE2_DEPLOYER, abi.encodePacked(bytes32(salt), init));
            _rec(label, g, init.length + 32 + 200);
            if (a.code.length == 0) revert HookNotDeployed();
            return (a, bytes32(salt));
        }
    }

    /// @dev CREATE2 address through the deterministic deployer, in scratch memory: a mining loop of ~16k tries must
    /// not grow memory per iteration (it ran out of gas on memory expansion when each try allocated).
    function _create2Address(bytes32 salt, bytes32 initHash) internal pure returns (address a) {
        address deployer = CREATE2_DEPLOYER;
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore8(p, 0xff)
            mstore(add(p, 1), shl(96, deployer))
            mstore(add(p, 21), salt)
            mstore(add(p, 53), initHash)
            a := and(keccak256(p, 85), 0xffffffffffffffffffffffffffffffffffffffff)
        }
    }
}
