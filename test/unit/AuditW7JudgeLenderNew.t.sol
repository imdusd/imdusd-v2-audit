// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LenderBase} from "../utils/LenderBase.sol";
import {StockLiquidator} from "../../src/morpho/StockLiquidator.sol";

/// WAVE 7, panel 4: the new surface the StockLiquidator fixes add : M1 SharesMode, L7 NothingToSeize and the
/// proportional allowance. The regressions themselves live in AuditW7JudgeLender (they compile on the audited code and fail
/// there).
contract AuditW7LiquidatorNewTest is LenderBase {
    /// L7: a partial front-run at a price above the operator's: the cut allowance still refuses it (no float above $40/token).
    function test_L7_partialFrontRunAtAHigherPriceIsRefused() public {
        _supply(0, 100_000e18);
        _borrow(0, 100e18, 6_000e18);
        oracle[0].set(50e36); // Morpho repays 50 / LIF = $44.4 per token seized: over the operator's $40
        vm.prank(outsider);
        morpho.liquidate(mp[0], alice, 60e18, 0, "");
        uint256 f = usd.balanceOf(address(liq));
        vm.prank(operator);
        try liq.liquidate(mp[0], alice, 100e18, 0, 100e18 * 40) returns (uint256 seized, uint256 repaid) {
            assertLe(repaid, seized * 40, "paid above the operator's price after a partial front-run");
        } catch {
            assertEq(usd.balanceOf(address(liq)), f);
        }
    }

    function test_M1_sharesModeIsRefused() public {
        _supply(0, 100_000e18);
        _borrow(0, 100e18, 6_000e18);
        oracle[0].set(40e36);
        uint256 f = usd.balanceOf(address(liq));
        vm.prank(operator);
        vm.expectRevert(StockLiquidator.SharesMode.selector);
        liq.liquidate(mp[0], alice, 0, 1e24, 1_000e18);
        assertEq(usd.balanceOf(address(liq)), f);
    }

    function test_L7_nothingLeftIsRefused() public {
        _supply(0, 100_000e18);
        _borrow(0, 100e18, 6_000e18);
        oracle[0].set(40e36);
        vm.prank(outsider);
        morpho.liquidate(mp[0], alice, 100e18, 0, "");
        vm.prank(operator);
        vm.expectRevert(StockLiquidator.NothingToSeize.selector);
        liq.liquidate(mp[0], alice, 100e18, 0, 100e18 * 40);
    }

    /// L7: a partial front-run shrinks the seize and the allowance in proportion: same maximum price.
    function test_L7_partialFrontRunKeepsTheMaximumPrice() public {
        _supply(0, 100_000e18);
        _borrow(0, 100e18, 6_000e18);
        oracle[0].set(40e36);
        vm.prank(outsider);
        morpho.liquidate(mp[0], alice, 60e18, 0, "");
        vm.prank(operator);
        (uint256 seized, uint256 repaid) = liq.liquidate(mp[0], alice, 100e18, 0, 100e18 * 40);
        assertEq(seized, 40e18);
        assertLe(repaid, 40e18 * 40);
        assertEq(morpho.position(_id(mp[0]), alice).collateral, 0);
    }
}
