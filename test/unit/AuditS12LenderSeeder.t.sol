// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {StockMarketSeeder} from "../../src/morpho/StockMarketSeeder.sol";
import {IMorpho, MarketParams, Id} from "../../src/vendor/morpho/IMorpho.sol";
import {MockERC20} from "../utils/Mocks.sol";
import {MockMorpho, MockIrm, MockStockOracle} from "../utils/MockMorpho.sol";

/// An internal review (the lender list's "seeder dead deposit to the caller" row, a kill only through every lender
/// suite's setUp before the named-test rule): the seeder on its own, outside LenderBase (whose setUp refuses such a market).
/// PROPERTY: the market's first supply is owned by 0x...dEaD, never by whoever seeds it, so nobody can withdraw it later
/// and reopen the empty-market share-inflation window.
contract AuditS12LenderSeederTest is Test {
    function test_seederDeadDepositIsOwnedByDeadNotTheCaller() public {
        MockIrm irm = new MockIrm();
        MockMorpho mm = new MockMorpho(address(irm), makeAddr("fee"));
        MockERC20 loan = new MockERC20("imdUSD", 18);
        MockERC20 stock = new MockERC20("STK", 18);
        MockStockOracle o = new MockStockOracle(address(stock), address(loan), address(mm), 100e36);
        MarketParams memory p = MarketParams(address(loan), address(stock), address(o), address(irm), 0.77e18);
        StockMarketSeeder seeder = new StockMarketSeeder(IMorpho(address(mm)));
        loan.mint(address(this), 1e18);
        stock.mint(address(this), 10e18);
        loan.approve(address(seeder), 1e18);
        stock.approve(address(seeder), 10e18);
        seeder.create(p, 1e18, 10e18, 1e18);
        Id id = Id.wrap(keccak256(abi.encode(p)));
        assertGt(mm.position(id, seeder.DEAD()).supplyShares, 0, "the dead deposit is 0x...dEaD's");
        assertEq(mm.position(id, address(this)).supplyShares, 0, "not the seeder's caller's");
        assertEq(mm.position(id, address(seeder)).supplyShares, 0, "nor the seeder's");
    }
}
