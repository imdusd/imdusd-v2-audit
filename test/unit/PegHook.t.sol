// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "v4-core/src/PoolManager.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {BalanceDelta as BalanceDeltaT, BalanceDeltaLibrary} from "v4-core/src/types/BalanceDelta.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {PegSystem, ReentryRouter} from "../utils/PegSystem.sol";
import {MockLiveAggregator} from "../utils/Mocks.sol";
import {PegHook} from "../../src/peg/PegHook.sol";
import {StableModule} from "../../src/peg/StableModule.sol";
import {IStableModule} from "../../src/peg/IStableModule.sol";
import {IMinterHub} from "../../src/hub/IMinterHub.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {StableViews} from "../utils/StableKit.sol";
import {Gov} from "../utils/Gov.sol";

using StableViews for StableModule;

/// @notice The fee-only toll hook (P11) against a local v4 PoolManager, its toll going to a real stable
/// module. Run for both token orders (see the two contracts at the end).
abstract contract PegHookTest is PegSystem {
    using StateLibrary for IPoolManager;

    StableModule mod;
    address trader = makeAddr("trader");

    function _quoteAddr() internal pure virtual returns (address);

    function setUp() public {
        vm.warp(1_800_000_000);
        deployCodeTo("test/utils/Mocks.sol:MockERC20", abi.encode("USDC", uint8(6)), _quoteAddr());
        _deployPeg(IPoolManager(address(new PoolManager(address(this)))), IERC20(_quoteAddr()), 0);
        _moveTo(0); // the pool opens 0.03 tick from the nearest tick: settle on it
        _addSpoke(address(mod), 1_000_000e18, false);
        deal(address(usdc), trader, 1_000_000e6);
        vm.startPrank(trader);
        usdc.approve(address(mod), type(uint256).max);
        usd.approve(address(mod), type(uint256).max);
        vm.stopPrank();
    }

    /// @dev The toll's sink is a real stable module with one leg in the pool's quote token.
    function _tollSink() internal override returns (address) {
        IStableModule.LegConfig[] memory legs = new IStableModule.LegConfig[](1);
        IStableModule.LegConfig memory c;
        c.stable = address(usdc);
        c.feed = address(new MockLiveAggregator(8, 1e8));
        (c.maxAge, c.bandBps, c.reopenDelay) = (25 hours, 100, 6 hours);
        (c.cap, c.dailyCap, c.target) = (1_000_000e18, 1_000_000e18, 25_000e18);
        (c.feeMin, c.feeMax, c.mintFeeMax) = (0.001e18, 0.005e18, 0.001e18);
        legs[0] = c;
        mod = new StableModule(IERC20(address(usd)), IMinterHub(address(hub)), Gov.tl(governor), legs);
        return address(mod);
    }

    function _claims(Currency c) internal view returns (uint256) {
        return pm.balanceOf(address(hook), c.toId());
    }

    function _quoteCur() internal view returns (Currency) {
        return hook.stableIsToken0() ? key.currency1 : key.currency0;
    }

    function _stableCur() internal view returns (Currency) {
        return hook.stableIsToken0() ? key.currency0 : key.currency1;
    }

    function test_order() public view {
        assertEq(hook.stableIsToken0(), address(usd) < address(usdc));
        assertEq(hook.spotTicks(), 0);
        assertEq(hook.sink(), address(mod));
    }

    function test_constructorNeedsItsAddresses() public {
        // try/catch, not vm.expectRevert + `new`: under dynamic test linking (Solar, forge 1.9's default) a reverting `new`
        // ended the test there as a pass, so the later cases never ran (a review before wave 7).
        try new PegHook(pm, address(usd), address(usdc), address(0)) returns (PegHook) {
            revert("built without a module");
        } catch (bytes memory e) {
            assertEq(bytes4(e), PegHook.ZeroAddress.selector);
        }
        try new PegHook(pm, address(usd), address(usdc), address(mod)) returns (PegHook) {
            revert("built at an address without its hook bits");
        } catch (bytes memory e) {
            assertEq(bytes4(e), PegHook.HookAddressMismatch.selector);
        }
    }

    // ------------------------------------------------------------ P11

    /// P11: the hook has no mint right, no pause, no owner, no parameter and none of the keeper's old entry points; it
    /// never holds a token, only its own toll claims between sweeps.
    function test_P11_hookHasNoRightsAndHoldsNoFunds() public {
        assertFalse(usd.isMinter(address(hook)));
        vm.prank(address(hook));
        vm.expectRevert(ImdUSD.Unauthorized.selector);
        usd.mint(address(hook), 1);
        string[11] memory gone = [
            "provide()", "withdraw()", "fundBuffer(uint256)", "pullBuffer(uint256)", "buffer()", "outstanding()",
            "principal()", "surplus()", "twapTicks()", "quoteSound()", "bufferRoom()"
        ];
        for (uint256 i; i < gone.length; ++i) {
            (bool ok,) = address(hook).call(abi.encodeWithSignature(gone[i], uint256(1)));
            assertFalse(ok, gone[i]);
        }
        uint256 supply = usd.totalSupply();
        _moveTo(120);
        _moveTo(-180);
        _moveTo(0);
        _assertKeeperSolvent();
        assertEq(usd.totalSupply(), supply, "excursions on both sides mint and burn nothing");
        assertEq(hub.room(address(hook)), 0, "not a spoke of the hub either");
    }

    /// P11: never charged on a swap toward $1, never inside ±0.25%.
    function test_P11_noTollTowardThePegNorInsideTheBand() public {
        (Currency q, Currency s) = (_quoteCur(), _stableCur());
        _moveTo(-20);
        _moveTo(20);
        _moveTo(-24);
        assertEq(_claims(q) + _claims(s), 0, "a toll inside the band");
        _moveTo(-150);
        (uint256 cq, uint256 cs) = (_claims(q), _claims(s));
        assertGt(cq + cs, 0, "pushing away pays");
        _moveTo(-30); // back toward $1, still outside the band
        _moveTo(0);
        assertEq(_claims(q), cq, "a swap toward $1 paid a toll");
        assertEq(_claims(s), cs, "a swap toward $1 paid a toll");
        _moveTo(150);
        uint256 up = _claims(q) + _claims(s);
        assertGt(up, cq + cs);
        _moveTo(10);
        assertEq(_claims(q) + _claims(s), up, "a swap toward $1 from above paid a toll");
    }

    /// P11: the toll is at most 20% of one swap leg, whatever the swap.
    function testFuzz_P11_tollIsAtMostTheCapOfOneLeg(int16 start, uint256 amount, bool sell, bool exactIn) public {
        _moveTo(int24(start % 250));
        amount = bound(amount, 1e6, 400_000e6);
        (Currency q, Currency s) = (_quoteCur(), _stableCur());
        (uint256 cq, uint256 cs) = (_claims(q), _claims(s));
        bool zeroForOne = _sells(sell);
        // The specified side: exact-in names what is sold, exact-out what is bought.
        bool specifiedIsStable = exactIn == sell;
        uint256 spec = specifiedIsStable ? amount * 1e12 : amount;
        BalanceDeltaT d = router.swap(
            key,
            SwapParams(zeroForOne, exactIn ? -int256(spec) : int256(spec), zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1)
        );
        (int128 a0, int128 a1) = (BalanceDeltaLibrary.amount0(d), BalanceDeltaLibrary.amount1(d));
        (int128 ds, int128 dq) = hook.stableIsToken0() ? (a0, a1) : (a1, a0);
        uint256 tollQ = _claims(q) - cq;
        uint256 tollS = _claims(s) - cs;
        assertTrue(tollQ == 0 || tollS == 0, "the toll is taken from one leg");
        // The unspecified leg as the swapper saw it (toll included); before the toll it was larger (out) or smaller (in).
        uint256 legQ = uint256(int256(dq < 0 ? -dq : dq));
        uint256 legS = uint256(int256(ds < 0 ? -ds : ds));
        assertLe(tollQ * 1_000_000, (legQ + tollQ) * hook.MAX_SURCHARGE(), "toll over 20% of the quote leg");
        assertLe(tollS * 1_000_000, (legS + tollS) * hook.MAX_SURCHARGE(), "toll over 20% of the stable leg");
        _assertKeeperSolvent();
    }

    /// P11 / T9: a user of the module (mint, exit) never pays the toll, wherever the pool stands.
    function test_P11_moduleUsersNeverPayTheToll() public {
        _moveTo(-150);
        (Currency q, Currency s) = (_quoteCur(), _stableCur());
        (uint256 cq, uint256 cs) = (_claims(q), _claims(s));
        (uint160 price,,,) = pm.getSlot0(key.toId());
        vm.startPrank(trader);
        uint256 got = mod.mint(address(usdc), 10_000e6, 0, trader);
        uint256 out = mod.redeem(address(usdc), got, 0, trader);
        vm.stopPrank();
        assertGt(out, 10_000e6 * 990 / 1000, "the module's own fees only");
        assertEq(_claims(q), cq);
        assertEq(_claims(s), cs);
        (uint160 after_,,,) = pm.getSlot0(key.toId());
        assertEq(after_, price, "the module does not pass through the pool");
    }

    /// The toll goes, whole, to the stable module: the stablecoin becomes reserve the module owns, the imdUSD becomes
    /// imdUSD it holds (served to the next mint). Anyone sweeps.
    function test_tollGoesToTheModule() public {
        _moveTo(-150); // an exact-in sale past the wall: the toll is in the quote token
        Currency q = _quoteCur();
        uint256 claims = _claims(q);
        assertGt(claims, 0);
        uint256 owned = mod.owned(address(usdc));
        vm.prank(trader);
        assertEq(hook.sweep(q), claims);
        assertEq(mod.owned(address(usdc)), owned + claims * 1e12, "the toll is reserve the module owns");
        assertEq(_claims(q), 0);
        assertEq(hook.sweep(q), 0, "nothing to sweep is not an error");
        // An exact-OUT purchase of the quote token away from the peg: the toll is on the imdUSD paid in.
        Currency s = _stableCur();
        router.swap(key, SwapParams(_sells(true), int256(50_000e6), _sells(true) ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1));
        uint256 claimsS = _claims(s);
        assertGt(claimsS, 0);
        hook.sweep(s);
        assertEq(usd.balanceOf(address(mod)), claimsS, "the imdUSD side is imdUSD the module holds");
        _assertKeeperSolvent();
        // The next mint is served from it.
        vm.prank(trader);
        mod.mint(address(usdc), 1e6, 0, trader);
        assertLt(usd.balanceOf(address(mod)), claimsS);
        assertEq(mod.mintedOf(address(usdc)), 0);
    }

    // ------------------------------------------------------------ reentrancy and callbacks

    function test_callbacksOnlyFromPoolManager() public {
        vm.expectRevert(PegHook.NotPoolManager.selector);
        hook.unlockCallback(abi.encode(key.currency0, uint256(1e18)));
        vm.expectRevert(PegHook.NotPoolManager.selector);
        hook.afterSwap(address(this), key, SwapParams(true, 1, 0), BalanceDeltaZero.zero(), "");
        uint160 peg = hook.pegSqrtPriceX96();
        vm.expectRevert(PegHook.NotPoolManager.selector);
        hook.beforeInitialize(address(this), key, peg);
    }

    /// A sweep from inside a swap's unlock is refused by the PoolManager (it is already unlocked).
    function test_sweepFromInsideASwapReverts() public {
        _moveTo(-150);
        ReentryRouter r = new ReentryRouter(pm, hook);
        _fund(address(r), 1_000_000e18, 1_000_000e6);
        r.setMode(3);
        vm.expectRevert();
        r.swap(key, SwapParams(true, -int256(1e6), TickMath.MIN_SQRT_PRICE + 1));
    }

    // ------------------------------------------------------------ toll curve (unchanged)

    function _sqrtAt(int24 stableTicks) internal view returns (uint160) {
        int24 t = hook.pegTick();
        return TickMath.getSqrtPriceAtTick(hook.stableIsToken0() ? t + stableTicks : t - stableTicks);
    }

    /// @dev zeroForOne for a sale of the stable (pushes it down), or a purchase (pushes it up).
    function _sells(bool sellStable) internal view returns (bool) {
        return sellStable == hook.stableIsToken0();
    }

    function test_tollCurve() public view {
        // Inside ±0.25% (25 ticks ~ 0.25%): free.
        assertEq(hook.surchargeFor(_sqrtAt(-20), _sells(true)), 0);
        assertEq(hook.surchargeFor(_sqrtAt(20), _sells(false)), 0);
        // The soft leg: ~0.62% sits about halfway to 1.5%.
        uint256 mid = hook.surchargeFor(_sqrtAt(-62), _sells(true));
        assertGt(mid, 5_000);
        assertLt(mid, 10_000);
        // Just inside ±1%: under the soft cap. Just past it: the wall, 5% or more.
        assertLe(hook.surchargeFor(_sqrtAt(-99), _sells(true)), hook.SOFT_CAP());
        assertGe(hook.surchargeFor(_sqrtAt(-99), _sells(true)), 14_000);
        assertGe(hook.surchargeFor(_sqrtAt(-101), _sells(true)), hook.WALL_SURCHARGE());
        assertLt(hook.surchargeFor(_sqrtAt(-101), _sells(true)), 55_000);
        // ±2% and beyond: capped at 20%.
        assertEq(hook.surchargeFor(_sqrtAt(-205), _sells(true)), hook.MAX_SURCHARGE());
        assertEq(hook.surchargeFor(_sqrtAt(-900), _sells(true)), hook.MAX_SURCHARGE());
        // ABOVE $1: the same soft leg, then flat at 1.5%: no wall, no 5-20% step.
        uint256 midUp = hook.surchargeFor(_sqrtAt(62), _sells(false));
        assertGt(midUp, 5_000);
        assertLt(midUp, 10_000);
        assertLe(hook.surchargeFor(_sqrtAt(99), _sells(false)), hook.SOFT_CAP());
        assertGe(hook.surchargeFor(_sqrtAt(99), _sells(false)), 14_000);
        assertEq(hook.surchargeFor(_sqrtAt(101), _sells(false)), hook.SOFT_CAP(), "+1%: flat, no wall");
        assertEq(hook.surchargeFor(_sqrtAt(150), _sells(false)), hook.SOFT_CAP());
        assertEq(hook.surchargeFor(_sqrtAt(205), _sells(false)), hook.SOFT_CAP(), "+2%: still 1.5%");
        assertEq(hook.surchargeFor(_sqrtAt(900), _sells(false)), hook.SOFT_CAP(), "+9%: still 1.5%");
        // Toward $1 pays nothing extra, however far out.
        assertEq(hook.surchargeFor(_sqrtAt(-150), _sells(false)), 0);
        assertEq(hook.surchargeFor(_sqrtAt(150), _sells(true)), 0);
        // The pool fee the router sees: the 0.01% base plus the surcharge.
        assertEq(hook.feeFor(_sqrtAt(-150), _sells(true)), hook.BASE_FEE() + hook.surchargeFor(_sqrtAt(-150), _sells(true)));
    }

    function test_tollIsMonotoneAway() public view {
        uint256 last;
        for (int24 t = 0; t <= 250; t += 5) {
            uint256 f = hook.surchargeFor(_sqrtAt(-t), _sells(true));
            assertGe(f, last, "the further from $1, the higher the toll");
            last = f;
        }
        last = 0;
        for (int24 t = 0; t <= 250; t += 5) {
            uint256 f = hook.surchargeFor(_sqrtAt(t), _sells(false));
            assertGe(f, last, "above $1: never falls going away");
            assertLe(f, hook.SOFT_CAP(), "above $1: never past 1.5%");
            last = f;
        }
    }

    /// forge-config: default.fuzz.runs = 64
    function testFuzz_randomExcursions(int16[8] memory moves) public {
        uint256 supply = usd.totalSupply();
        for (uint256 i; i < moves.length; ++i) {
            _moveTo(int24(moves[i] % 200));
            if (i % 3 == 0) hook.sweep(_quoteCur());
            if (i % 3 == 1) hook.sweep(_stableCur());
            _assertKeeperSolvent();
            assertEq(usd.totalSupply(), supply, "the hook neither mints nor burns");
        }
    }
}

library BalanceDeltaZero {
    function zero() internal pure returns (BalanceDeltaT) {
        return BalanceDeltaT.wrap(0);
    }
}

contract PegHookStable0Test is PegHookTest {
    function _quoteAddr() internal pure override returns (address) {
        return address(0xFFfFfFffFFfffFFfFFfFFFFFffFFFffffFfFFFfF); // USDC sorts after imdUSD
    }
}

contract PegHookStable1Test is PegHookTest {
    function _quoteAddr() internal pure override returns (address) {
        return address(0x0000000000000000000000000000000000001001); // USDC sorts before imdUSD
    }
}
