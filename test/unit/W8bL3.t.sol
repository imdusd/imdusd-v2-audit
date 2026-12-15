// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LenderBase} from "../utils/LenderBase.sol";
import {Market, Position} from "../../src/vendor/morpho/IMorpho.sol";

/// Wave 8b L3 (documented, keeper rule): the StockLiquidator caps the seize by the collateral only, not by the debt, so a
/// dust repay in front of a seize sized to close the whole debt reverts inside Morpho (nothing spent). The keeper sizes a
/// debt-closing seize under the debt by a margin (>= 0.1%), and that seize lands through the same dust repay.
contract W8bL3Test is LenderBase {
    uint256 constant LIF = 1126760563380281690; // Morpho's incentive at LLTV 62.5%
    uint256 constant LOW = 60e36; // $60: alice (1,000 tokens, 40,000 debt) is past LLTV and fully covered

    function _open() internal returns (uint256 full) {
        _supply(0, 50_000e18);
        _borrow(0, 1_000e18, 40_000e18);
        oracle[0].set(LOW);
        Market memory m = morpho.market(_id(mp[0]));
        Position memory p = morpho.position(_id(mp[0]), alice);
        uint256 debt = (uint256(p.borrowShares) * (uint256(m.totalBorrowAssets) + 1) + uint256(m.totalBorrowShares) + 1e6 - 1)
            / (uint256(m.totalBorrowShares) + 1e6);
        full = debt * LIF / 1e18 * 1e36 / LOW - 1e6; // the collateral that repays the whole debt
    }

    function test_control_fullDebtSeizeLands() public {
        uint256 seize = _open();
        vm.prank(operator);
        (uint256 seized,) = liq.liquidate(mp[0], alice, seize, 0, seize * 60);
        assertEq(seized, seize);
    }

    function test_dustRepayInFront_fullDebtSeizeReverts_documented() public {
        uint256 seize = _open();
        vm.prank(bob);
        morpho.repay(mp[0], 1e12, 0, alice, "");
        vm.prank(operator);
        vm.expectRevert(); // panic 0x11 inside Morpho.liquidate: the documented debt-side limit
        liq.liquidate(mp[0], alice, seize, 0, seize * 60);
    }

    function test_dustRepayInFront_keeperMarginSeizeLands() public {
        uint256 seize = _open() * 999 / 1000; // the keeper's 0.1% margin under the debt
        vm.prank(bob);
        morpho.repay(mp[0], 1e12, 0, alice, "");
        vm.prank(operator);
        (uint256 seized,) = liq.liquidate(mp[0], alice, seize, 0, seize * 60);
        assertEq(seized, seize);
    }
}
