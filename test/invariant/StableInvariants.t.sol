// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "v4-core/src/PoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {StableBase, StableViews} from "../utils/StableKit.sol";
import {StableHandler, FlashCycler} from "../utils/StableHandler.sol";
import {PegRouter} from "../utils/PegSystem.sol";
import {PegHook} from "../../src/peg/PegHook.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {StableModule} from "../../src/peg/StableModule.sol";

using StableViews for StableModule;

/// @notice The stable module's properties over random orders of every actor's actions (test/utils/StableHandler.sol): the module with
/// both legs, the fee-only hook and its pool on a local v4 PoolManager, the core's redemption, a flash-loan actor cycling
/// module <-> pool <-> redemption, the issuer, the vault, Chainlink and the Safe.
contract StableInvariantsTest is StableBase {
    StableHandler h;
    PegHook hook;
    PegRouter router;
    PoolKey key;
    address[] users;

    function setUp() public {
        _setUpStable();
        IPoolManager pm = IPoolManager(address(new PoolManager(address(this))));
        hook = _mineHook(pm);
        router = new PegRouter(pm);
        (address c0, address c1) = hook.stableIsToken0() ? (address(usd), address(usdc)) : (address(usdc), address(usd));
        key = PoolKey(Currency.wrap(c0), Currency.wrap(c1), 100, 1, IHooks(address(hook)));
        pm.initialize(key, hook.pegSqrtPriceX96());
        // The pool's liquidity: imdUSD borrowed against ETH + USDC, ±10% around $1.
        weth.mint(address(this), 10_000e18);
        weth.approve(address(ledger), type(uint256).max);
        (uint256 p, uint256 n) = ledger.sorted().findInsertPosition(ETH, 0.05e18);
        ledger.open(ETH, 0, Adjust(int256(2_000e18), int256(1_600_000e18), 0.05e18, p, n, false, type(uint256).max, address(0)));
        usd.transfer(address(router), 1_500_000e18);
        usdc.mint(address(router), 1_500_000e6);
        int24 t = hook.pegTick();
        router.addLiquidity(key, ModifyLiquidityParams(t - 1000, t + 1000, 2e19, 0));

        users = new address[](3);
        (users[0], users[1], users[2]) = (alice, bob, carol);
        h = new StableHandler(
            mod, hub, ledger, redeemer, hook, router, key,
            [address(usdc), address(usds), address(weth), address(vault)],
            [address(usdcFeed), address(usdsFeed), address(ethFeed)],
            users, modRow
        );
        FlashCycler cy = h.cycler();
        usdc.mint(address(cy), 200_000e6);
        usds.mint(address(cy), 200_000e18);
        usd.transfer(address(cy), 100_000e18); // a float: every cycle loses the module's fees
        targetContract(address(h));
    }

    function _mineHook(IPoolManager pm) internal returns (PegHook hk) {
        bytes memory args = abi.encode(pm, address(usd), address(usdc), address(mod));
        bytes32 initHash = keccak256(abi.encodePacked(type(PegHook).creationCode, args));
        uint160 flags = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;
        for (uint256 salt;; ++salt) {
            address a = vm.computeCreate2Address(bytes32(salt), initHash, address(this));
            if (uint160(a) & Hooks.ALL_HOOK_MASK == flags && a.code.length == 0) {
                return new PegHook{salt: bytes32(salt)}(pm, address(usd), address(usdc), address(mod));
            }
        }
    }

    /// Every property checked after every action (P1, P2, P3, P4, P5, P8, P9, P11, P12, P13, T11).
    function invariant_noPropertyBrokenByAnyAction() public view {
        assertEq(h.broken(), "", h.broken());
    }

    /// P1 / P13: reserve x 10^(18 - dec) >= outstanding, short only of an external loss not yet reported.
    function invariant_P1_backedShortOfAnExternalLoss() public view {
        assertGe(mod.reserve(address(usdc)) * 1e12 + 2e12, mod.mintedOf(address(usdc)), "USDC leg");
        uint256 open = h.lost(1) > h.reported(1) ? h.lost(1) - h.reported(1) : 0;
        assertGe(mod.reserve(address(usds)) + open + 2, mod.mintedOf(address(usds)), "USDS leg");
    }

    /// P3: no account, the flash-loan actor included, has taken more out of the module than it put in.
    function invariant_P3_noAccountTookMoreThanItPutIn() public view {
        for (uint256 i; i < users.length; ++i) {
            assertLe(h.gotOut(users[i]), h.paidIn(users[i]), "a user is ahead of the module");
        }
        assertLe(h.cycler().gotOut(), h.cycler().paidIn(), "the flash-loan actor is ahead of the module");
    }

    /// The legs' counters are the hub's row; neither the hook nor the module is a minter; the hook holds no token.
    function invariant_countersAndRights() public view {
        assertEq(mod.mintedOf(address(usdc)) + mod.mintedOf(address(usds)), _hubOutstanding());
        assertFalse(usd.isMinter(address(hook)));
        assertFalse(usd.isMinter(address(mod)));
        assertEq(usdc.balanceOf(address(hook)) + usd.balanceOf(address(hook)), 0);
    }

    /// The walk is not hollow: a fixed sequence reaches every kind of action and each succeeds.
    function test_handlerActionsSucceed() public {
        h.mint(0, 0, 20_000e6);
        h.mint(1, 1, 20_000e18);
        h.rebalance();
        h.borrow(2, 20_000e18);
        h.redeem(0, 0, 5_000e18);
        h.redeem(2, 1, 15_000e18);
        h.poolSwap(2, true, 3_000e6);
        h.poolSwap(0, false, 50_000e6);
        h.poolSwap(1, true, 10_000e6);
        h.sweep();
        h.flashCycle(5_000e18, 0, 0);
        h.flashCycle(5_000e18, 0, 1);
        h.flashCycle(5_000e18, 1, 2);
        h.redeemCore(2, 1_000e18);
        h.mint(1, 1, 25_000e18);
        h.rebalance();
        h.vaultGain(20);
        h.pass(1 days);
        h.harvest();
        h.vaultLoss(2_000);
        h.poke(1); // reports nothing from the vault's read (the structure pass)
        assertEq(h.reports(), 0, "poke reported a vault loss");
        h.safeTighten(4, 1, 0); // the Safe reports it
        h.feed(0, 5); // USDC at $0.88
        h.mint(0, 0, 1_000e6);
        h.poke(0);
        h.feed(0, 0);
        h.issuerFreeze(true);
        h.safeTighten(3, 0, 1_000e18);
        h.issuerFreeze(false);
        h.safeTighten(1, 1, 5_000e18);
        h.safeLoosen(0, 1, 0);
        h.safeLoosen(1, 1, 0);
        h.pass(2 days);
        h.pass(1);
        h.applyAny(1);
        assertGt(h.mints(), 1, "mints");
        assertGt(h.redeems(), 1, "redeems");
        assertEq(h.cycles(), 3, "flash cycles");
        assertEq(h.swaps(), 3, "pool swaps");
        assertEq(h.coreRedeems(), 1, "core redemption");
        assertEq(h.reports(), 1, "a shortfall reported");
        assertEq(h.closedMintAttempts(), 1, "a mint refused at $0.88");
        assertEq(h.applied(), 1, "a proposal applied by a stranger");
        assertGt(h.cycler().paidIn(), 0);
        invariant_noPropertyBrokenByAnyAction();
        invariant_P1_backedShortOfAnExternalLoss();
        invariant_P3_noAccountTookMoreThanItPutIn();
        invariant_countersAndRights();
    }

    /// The same walk as a fuzz test (more seeds than the invariant runner's, shorter): any order of any actions.
    function testFuzz_anyOrderOfAnyActions(uint256 seed) public {
        for (uint256 i; i < 40; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            uint256 a = seed % 19;
            uint256 x = seed >> 16;
            if (a < 3) h.mint(x, x >> 8, x >> 16);
            else if (a < 6) h.redeem(x, x >> 8, x >> 16);
            else if (a == 6) h.borrow(x, x >> 8);
            else if (a == 7) h.redeemCore(x, x >> 8);
            else if (a == 8) h.poolSwap(x, x % 2 == 0, x >> 8);
            else if (a == 9) h.flashCycle(x, x >> 8, uint8(x >> 16));
            else if (a == 10) h.poke(x);
            else if (a == 11) h.rebalance();
            else if (a == 12) h.harvest();
            else if (a == 13) h.pass(x);
            else if (a == 14) h.feed(x, x >> 8);
            else if (a == 15) x % 3 == 0 ? h.vaultLoss(x >> 8) : h.vaultGain(x >> 8);
            else if (a == 16) x % 2 == 0 ? h.vaultQueue(x >> 8, x % 4 == 0) : h.issuerFreeze(x % 4 == 1);
            else if (a == 17) h.safeTighten(x, x >> 8, x >> 16);
            else {
                h.safeLoosen(x, x >> 8, x >> 16);
                h.applyAny(uint8(x >> 4));
                h.sweep();
            }
        }
        invariant_noPropertyBrokenByAnyAction();
        invariant_P1_backedShortOfAnExternalLoss();
        invariant_P3_noAccountTookMoreThanItPutIn();
        invariant_countersAndRights();
    }
}
