// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import {HouseRig} from "../utils/HouseRig.sol";
import {Backstop} from "../../../src/house/backstop/Backstop.sol";

/// Wave 8b L6: netVested nets only what a cover would burn (min(owed, collectable())), so a bucket converting during an
/// open wait does not take the cancelled interest from existing holders.
contract W8bL6Test is HouseRig {
    function setUp() public {
        _setUpHouse();
    }

    function _bad() internal view returns (uint256 b) {
        (,,,, uint128 bad) = ledger.ilkState(SIMD);
        b = bad;
    }

    function test_netVestedNetsWhatACoverBurns() public {
        _fund(carol, 20_000e18);
        vm.prank(carol);
        edge.deposit(20_000e18, carol);
        _skip(3 days);
        edge.realize(carol);
        uint256 ib = _open(bob, SIMD, 1000e18, 1000e18, 1e18);
        _skip(727 days);
        _fund(dave, 10_000e18);
        vm.prank(dave);
        edge.deposit(10_000e18, dave);
        _skip(3 days);
        simdFeed.set(0.5e18);
        _fund(eve, 100_000e18);
        vm.prank(eve);
        usd.approve(address(ledger), type(uint256).max);
        _bookBad(ib, 0.5e18, eve);
        uint256 bad = _bad();
        uint256 c = ledger.collectable();
        emit log_named_decimal_uint("bad", bad, 18);
        emit log_named_decimal_uint("collectable", c, 18);
        emit log_named_decimal_uint("vested", edge.vested(), 18);
        emit log_named_decimal_uint("netVested", edge.netVested(), 18);
        uint256 netted = edge.vested() - edge.netVested();
        edge.realize(dave); // converts at the over-netted nav
        emit log_named_decimal_uint("dave shares", edge.balanceOf(dave), 18);
        emit log_named_decimal_uint("carol shares", edge.balanceOf(carol), 18);
        uint256 burnedBefore = usd.balanceOf(address(edge));
        ledger.reportLoss(SIMD);
        uint256 burned = burnedBefore - usd.balanceOf(address(edge));
        emit log_named_decimal_uint("sleeve burned by the report", burned, 18);
        emit log_named_decimal_uint("dave worth after report", edge.balanceOf(dave) * edge.vested() / edge.totalSupply(), 18);
        assertEq(netted, burned, "netVested netted more than the cover burned");
    }
}
