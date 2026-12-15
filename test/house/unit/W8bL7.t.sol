// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import {HouseRig} from "../utils/HouseRig.sol";
import {Backstop} from "../../../src/house/backstop/Backstop.sol";

/// Wave 8b L7: the house Treasury writes a type's surplus down by what the Ledger actually took, not by what it offered.
contract W8bL7Test is HouseRig {
    function setUp() public {
        _setUpHouse();
    }

    function _bad() internal view returns (uint256 b) {
        (,,,, uint128 bad) = ledger.ilkState(SIMD);
        b = bad;
    }

    function test_surplusWrittenDownByWhatWasPaid() public {
        uint256 id = _open(dave, SIMD, 1000e18, 1000e18, 1e18);
        uint256 ib = _open(bob, SIMD, 1000e18, 1000e18, 1e18);
        _skip(730 days);
        _fund(dave, 100_000e18);
        vm.startPrank(dave);
        usd.approve(address(ledger), type(uint256).max);
        ledger.repayFor(id, type(uint256).max);
        vm.stopPrank();
        simdFeed.set(0.5e18);
        _fund(eve, 100_000e18);
        vm.prank(eve);
        usd.approve(address(ledger), type(uint256).max);
        _bookBad(ib, 0.5e18, eve);
        uint256 s0 = treasury.surplusOf(SIMD);
        uint256 b0 = usd.balanceOf(address(treasury));
        emit log_named_decimal_uint("bad", _bad(), 18);
        emit log_named_decimal_uint("collectable", ledger.collectable(), 18);
        emit log_named_decimal_uint("treasury bal", b0, 18);
        emit log_named_decimal_uint("surplus", s0, 18);
        ledger.reportLoss(SIMD);
        uint256 paid = b0 - usd.balanceOf(address(treasury));
        uint256 spent = s0 - treasury.surplusOf(SIMD);
        emit log_named_decimal_uint("paid", paid, 18);
        emit log_named_decimal_uint("surplus spent", spent, 18);
        assertEq(spent, paid, "surplus written down by more than the Treasury paid");
    }
}
