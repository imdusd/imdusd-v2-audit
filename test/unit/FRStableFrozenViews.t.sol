// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StableBase, FreezableStable, TroubleVault} from "../utils/StableKit.sol";
import {IStableModule} from "../../src/peg/IStableModule.sol";
import {ERC4626Adapter} from "../../src/peg/ERC4626Adapter.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

/// A review, the regression of the review's proof inverted.
/// PROPERTY: `maxRedeem` and `quoteRedeem` price an exit as `redeem` pays it, frozen or not. Under an issuer freeze `redeem`
/// pays straight out of the vault (no share check), so after a yield cut the views must still count the vault there. On
/// Before the fix `_exitState` dropped the vault on every yieldBps-0 exit past idle: maxRedeem 0 and quote 0 while `redeem` paid.
contract FRStableFrozenViewsTest is StableBase {
    FreezableStable fz;

    function setUp() public {
        _setUpStable();
        // a third leg: a freezable stable WITH a vault (ADD_LEG, or SET_YIELD on a USDC-style leg, reaches this shape)
        fz = new FreezableStable("FZ", 18);
        TroubleVault v = new TroubleVault(IERC20(address(fz)));
        fz.mint(address(this), 100_000_000e18);
        fz.approve(address(v), type(uint256).max);
        v.deposit(100_000_000e18, address(0xbeef));
        ERC4626Adapter ad = new ERC4626Adapter(address(mod), IERC4626(address(v)));
        IStableModule.LegConfig memory c = _legUsds(address(ad));
        c.stable = address(fz);
        c.freezeSelector = bytes4(keccak256("isBlacklisted(address)"));
        _govern(abi.encode(uint8(0x00), c));
        fz.mint(alice, 10_000_000e18);
        vm.prank(alice);
        fz.approve(address(mod), type(uint256).max);
        for (uint256 k; k < 3; ++k) {
            _mint(alice, address(fz), 12_000e18);
            _pass(1 days);
        }
        mod.rebalance(address(fz));
    }

    /// The proof's case: yield cut, issuer freeze, an exit larger than the frozen idle. The views now quote what `redeem` pays.
    function test_frozenYieldCut_viewsMatchRedeem() public {
        uint256 i = mod.legIndex(address(fz)) - 1;
        vm.prank(governor);
        mod.lowerYield(i, 0);
        fz.setFrozen(address(mod), true);
        uint256 maxIn = mod.maxRedeem(address(fz));
        assertGt(maxIn, 0, "the vault is the exit under the freeze");
        uint256 amt = fz.balanceOf(address(mod)) + 5_000e18;
        assertLe(amt, maxIn);
        (uint256 q,) = mod.quoteRedeem(address(fz), amt);
        assertGt(q, 0, "the exit is quoted");
        uint256 bal = fz.balanceOf(alice);
        vm.prank(alice);
        uint256 out = mod.redeem(address(fz), amt, q, alice);
        assertEq(out, q, "executed as quoted");
        assertEq(fz.balanceOf(alice) - bal, out);
    }

    /// Frozen or not, cut or not, any size: `redeem` pays exactly the quote (0 included); an exit `redeem` refuses is quoted 0;
    /// one past `maxRedeem` is quoted 0, and a paid one is within it.
    function testFuzz_viewsMatchRedeem_frozenAndNot(bool frozen, bool cut, uint256 amt) public {
        uint256 i = mod.legIndex(address(fz)) - 1;
        if (cut) {
            vm.prank(governor);
            mod.lowerYield(i, 0);
        }
        if (frozen) fz.setFrozen(address(mod), true);
        amt = bound(amt, 1e18, usd.balanceOf(alice));
        uint256 maxIn = mod.maxRedeem(address(fz));
        (uint256 q,) = mod.quoteRedeem(address(fz), amt);
        if (amt > maxIn) assertEq(q, 0, "past maxRedeem: quoted 0");
        uint256 bal = fz.balanceOf(alice);
        vm.prank(alice);
        try mod.redeem(address(fz), amt, 1, alice) returns (uint256 out) {
            assertEq(out, q, "redeem pays the quote");
            assertEq(fz.balanceOf(alice) - bal, out);
            // a leg whose vault share is 0 answers an exit past idle with 0 and nothing moved (wave-6 J0): quoted 0 too
            if (out != 0) assertLe(amt, maxIn, "a paid exit is within maxRedeem");
        } catch {
            assertEq(q, 0, "an exit redeem refuses is quoted 0");
        }
    }

    /// An exit of exactly `maxRedeem` (when alice holds it) executes as quoted, frozen or not.
    function testFuzz_maxRedeemExecutes(bool frozen, bool cut) public {
        uint256 i = mod.legIndex(address(fz)) - 1;
        if (cut) {
            vm.prank(governor);
            mod.lowerYield(i, 0);
        }
        if (frozen) fz.setFrozen(address(mod), true);
        uint256 maxIn = mod.maxRedeem(address(fz));
        if (maxIn == 0 || maxIn > usd.balanceOf(alice)) return;
        (uint256 q,) = mod.quoteRedeem(address(fz), maxIn);
        assertGt(q, 0);
        vm.prank(alice);
        assertEq(mod.redeem(address(fz), maxIn, q, alice), q);
    }
}
