// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StableBase, StableViews} from "../utils/StableKit.sol";
import {StableModule} from "../../src/peg/StableModule.sol";

using StableViews for StableModule;

/// An internal review, the regression of the review's proof inverted.
/// PROPERTY: after the leg's vault share is cut to 0, `maxRedeem` and `quoteRedeem` price an exit as `redeem` does: an exit
/// larger than idle on idle alone. An exit sized from the views executes for what they quoted; one past `maxRedeem` is quoted
/// 0. On the code before the fix the views counted the 26k in the vault and `redeem(20k)` returned 0 with nothing moved.
contract AuditS12StableViewsTest is StableBase {
    address USDS;

    function setUp() public {
        _setUpStable();
        USDS = address(usds);
        _mint(alice, USDS, 12_000e18);
        _pass(1 days);
        _mint(alice, USDS, 12_000e18);
        _pass(1 days);
        _mint(alice, USDS, 12_000e18);
        mod.rebalance(USDS);
        assertEq(adapter.assets(), 26_000e18, "26k in the vault, 10k idle");
    }

    function test_viewsMatchRedeemAfterAYieldCut() public {
        uint256 before = mod.maxRedeem(USDS);
        vm.prank(governor);
        mod.lowerYield(1, 0);
        uint256 maxIn = mod.maxRedeem(USDS);
        assertLt(maxIn, 11_000e18, "maxRedeem: idle (10k) and its fee only");
        assertGt(before, 30_000e18, "the vault counted while its share stood");
        (uint256 qOut,) = mod.quoteRedeem(USDS, 20_000e18);
        assertEq(qOut, 0, "an exit past maxRedeem is quoted 0");
        // an exit sized from the views executes for what they quote
        (uint256 q,) = mod.quoteRedeem(USDS, maxIn);
        assertGt(q, 0);
        uint256 bal = usds.balanceOf(alice);
        vm.prank(alice);
        uint256 out = mod.redeem(USDS, maxIn, q, alice);
        assertEq(out, q, "executed as quoted");
        assertEq(usds.balanceOf(alice) - bal, q);
    }

    /// An exit idle covers is still priced with the vault's liquid part, as `redeem` prices it.
    function test_smallExitStillQuotedAsRedeemPricesIt() public {
        vm.prank(governor);
        mod.lowerYield(1, 0);
        (uint256 q,) = mod.quoteRedeem(USDS, 5_000e18);
        vm.prank(alice);
        uint256 out = mod.redeem(USDS, 5_000e18, 1, alice);
        assertEq(out, q);
    }
}
