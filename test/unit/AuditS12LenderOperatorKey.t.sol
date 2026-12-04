// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LenderBase} from "../utils/LenderBase.sol";
import {MockERC20} from "../utils/Mocks.sol";
import {MockStockOracle} from "../utils/MockMorpho.sol";
import {MarketParams, Id} from "../../src/vendor/morpho/IMorpho.sol";
import {StockLiquidator} from "../../src/morpho/StockLiquidator.sol";

/// An internal review (the operator-key bound), the regression of the review's proof inverted.
/// PROPERTY: a stolen operator (hot keeper) key cannot move the imdUSD float out of the StockLiquidator: `take` refuses imdUSD
/// and any token that is not an approved market's collateral; `liquidate` refuses a market the lender did not approve. The
/// float leaves only by the Safe's `recover`, to the Treasury. On the code before the fix both attacks moved the float.
contract AuditS12OperatorKeyTest is LenderBase {
    function test_stolenOperatorKeyCannotTakeTheFloat() public {
        uint256 f = usd.balanceOf(address(liq));
        assertEq(f, 50_000e18);
        vm.prank(operator);
        vm.expectRevert(StockLiquidator.NotCollateral.selector);
        liq.take(usd, f);
        MockERC20 junk = new MockERC20("JUNK", 18);
        junk.mint(address(liq), 1e18);
        vm.prank(operator);
        vm.expectRevert(StockLiquidator.NotCollateral.selector);
        liq.take(IERC20(address(junk)), 1e18);
        assertEq(usd.balanceOf(address(liq)), f, "the float stays");
        // the Safe's recover still moves it, to the Treasury only
        vm.prank(governor);
        liq.recover(usd, f);
        assertEq(usd.balanceOf(treasury), f);
    }

    function test_stolenOperatorKeyCannotSpendTheFloatOnAForeignMarket() public {
        MockERC20 junk = new MockERC20("JUNK", 18);
        MockStockOracle o = new MockStockOracle(address(junk), address(usd), address(morpho), PX);
        MarketParams memory p = MarketParams(address(usd), address(junk), address(o), address(irm), LLTV);
        mm.createMarket(p);
        address sup = makeAddr("attacker supplier");
        address bor = makeAddr("attacker borrower");
        faucet.mint(sup, 40_000e18);
        vm.startPrank(sup);
        usd.approve(address(morpho), type(uint256).max);
        morpho.supply(p, 40_000e18, 0, sup, "");
        vm.stopPrank();
        junk.mint(bor, 1_000e18);
        vm.startPrank(bor);
        junk.approve(address(morpho), type(uint256).max);
        morpho.supplyCollateral(p, 1_000e18, bor, "");
        morpho.borrow(p, 40_000e18, 0, bor, bor);
        vm.stopPrank();
        o.set(PX / 1000);
        assertEq(lender.indexOf(Id.wrap(keccak256(abi.encode(p)))), 0, "not one of the lender's markets");
        uint256 before = usd.balanceOf(address(liq));
        vm.prank(operator);
        vm.expectRevert(StockLiquidator.NotOurMarket.selector);
        liq.liquidate(p, bor, 1_000e18, 0, 50_000e18);
        assertEq(usd.balanceOf(address(liq)), before, "the float stays");
    }

    /// The operator's job still works: liquidate on an approved market, then take the seized stock to sell.
    function test_operatorStillLiquidatesOurMarketAndTakesTheSeizedStock() public {
        _supply(0, 10_000e18);
        _borrow(0, 100e18, 6_000e18);
        oracle[0].set(PX * 70 / 100); // 60% LTV at PX -> 85.7% at 0.7 PX: over LLTV 62.5%
        vm.prank(operator);
        (uint256 seized,) = liq.liquidate(mp[0], alice, 10e18, 0, 1_000e18);
        assertGt(seized, 0);
        vm.prank(operator);
        liq.take(IERC20(address(stock[0])), seized);
        assertEq(stock[0].balanceOf(operator), seized);
    }

    /// Even if the Safe approved a market whose collateral is imdUSD itself, `take` never hands out imdUSD.
    function test_takeRefusesImdUSDEvenAsAnApprovedCollateral() public {
        MockStockOracle o = _mockOracle(address(usd), address(usd));
        MarketParams memory p = MarketParams(address(usd), address(usd), address(o), address(irm), LLTV);
        faucet.mint(address(this), 11e18);
        usd.approve(address(seeder), 11e18);
        seeder.create(p, 1e18, 10e18, 1e18);
        _approve(p, 1_000e18);
        assertGt(lender.indexOf(Id.wrap(keccak256(abi.encode(p)))), 0, "approved");
        vm.prank(operator);
        vm.expectRevert(StockLiquidator.NotCollateral.selector);
        liq.take(usd, 1e18);
    }
}
