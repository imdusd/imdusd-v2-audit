// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StableBase, StableViews} from "../utils/StableKit.sol";
import {StableModule} from "../../src/peg/StableModule.sol";

using StableViews for StableModule;

/// An internal review (the views promised an exit `redeem` returned 0 for, after the vault share was cut to 0).
/// PROPERTY (unchanged): `maxRedeem` and `quoteRedeem` price an exit as `redeem` does. THE STRUCTURE PASS changed what `redeem`
/// does: it takes from the vault whatever the share, so after a cut the views still count the vault's liquid part and an exit
/// past idle sized from them executes for what they quoted. CONVERTED: test_viewsMatchRedeemAfterAYieldCut (it asserted the
/// views counted idle alone after a cut).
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
        assertEq(maxIn, before, "the share does not change what an exit can take");
        assertGt(before, 30_000e18, "the vault counts");
        (uint256 q20,) = mod.quoteRedeem(USDS, 20_000e18);
        uint256 snap = vm.snapshotState();
        assertEq(_redeem(alice, USDS, 20_000e18), q20, "an exit past idle executes as quoted after the cut");
        vm.revertToState(snap);
        (uint256 qOut,) = mod.quoteRedeem(USDS, maxIn + 1);
        assertEq(qOut, 0, "an exit past maxRedeem is quoted 0");
        // an exit sized from the views executes for what they quote (alice holds a little less than maxRedeem: her whole balance)
        maxIn = usd.balanceOf(alice);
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
