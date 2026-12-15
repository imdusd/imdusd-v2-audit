// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {BackstopBase} from "./Backstop.t.sol";
import {Backstop} from "../../../src/house/backstop/Backstop.sol";

/// Wave 8b L5: a held token that is PRICED but refused is judged dust at max(live high, lastHigh), not at a stale lastHigh.
contract W8bL5Test is BackstopBase {
    function _go(uint256 dt) internal {
        vm.warp(vm.getBlockTimestamp() + dt);
    }

    function _holdSimd(uint256 seized) internal {
        _join(edgeS, alice, 10_000e18);
        _bid(edgeS, SIMD, simd, seized * 5, seized);
        assertEq(edgeS.coll(address(simd)), seized);
    }

    function test_control_refusedMaterialWaits() public {
        _holdSimd(1_000e18);
        ledger.setBad(SIMD, 20_000e18);
        ledger.setReporting(true);
        oracle.setBad(address(simd), true);
        (uint256 low,, bool ok) = oracle.priceOf(address(simd));
        assertTrue(low != 0 && !ok, "premise");
        vm.expectRevert(Backstop.FirstLossOwed.selector);
        edgeS.coverBadDebt(SIMD);
    }

    function test_refusedPricedHoldingJudgedAtLivePriceWaits() public {
        _holdSimd(1.9e18);
        assertEq(edgeS.lastHigh(address(simd)), 5.2e18);
        oracle.set(address(simd), 500e18, 520e18);
        oracle.setBad(address(simd), true);
        (uint256 low,, bool ok) = oracle.priceOf(address(simd));
        assertTrue(low == 500e18 && !ok, "premise: priced at 500, refused");
        ledger.setBad(SIMD, 20_000e18);
        ledger.setReporting(true);
        vm.expectRevert(Backstop.FirstLossOwed.selector);
        edgeS.coverBadDebt(SIMD);
    }

    /// still skipped: dust at the LIVE price too (a remainder worth under DUST_VALUE never holds the report)
    function test_refusedDustAtLivePriceIsSkipped() public {
        _holdSimd(1.9e18);
        oracle.set(address(simd), 5e18, 5.2e18);
        oracle.setBad(address(simd), true);
        ledger.setBad(SIMD, 20_000e18);
        ledger.setReporting(true);
        edgeS.coverBadDebt(SIMD);
        assertEq(edgeS.coll(address(simd)), 1.9e18);
    }
}
