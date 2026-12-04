// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

// Goal audit HEFL-2 / CBS-2, on the house Backstop unit rig: what the in-kind first loss may still skip (a token the
// Safe retired, or dust at its last good price) and the house twin of the dust reference refresh. The unpriced-and-held test
// FAILS before the fix (the token was skipped), as does the refresh test (lastHigh moved only when a bucket converted).
import {BackstopBase} from "test/house/unit/Backstop.t.sol";
import {Backstop} from "src/house/backstop/Backstop.sol";

contract GoalDEdgeSkipRulesTest is BackstopBase {
    function _holdSimd(uint256 seized) internal {
        _join(edgeS, alice, 10_000e18);
        _bid(edgeS, SIMD, simd, seized * 5, seized); // bought at 5 (the oracle's low)
        assertEq(edgeS.coll(address(simd)), seized);
    }

    /// HEFL-2: a held, unretired, non-dust token with no price makes the report wait; once retired it is skipped.
    function test_HEFL2_unpricedWaitsUntilRetired() public {
        _holdSimd(1_000e18); // 5,000 imdUSD of sIMD: not dust
        ledger.setBad(SIMD, 20_000e18); // more than the sleeve's imdUSD: the rest is owed in kind
        oracle.set(address(simd), 0, 0); // dead feed: no price at all
        vm.expectRevert(Backstop.FirstLossOwed.selector);
        edgeS.coverBadDebt(SIMD);
        edgeS.retire(address(simd), true); // this rig plays Parameters (RETIRE_SLEEVE_TOKEN, 48 h)
        edgeS.coverBadDebt(SIMD); // skipped: the Treasury and the hub carry it
        assertEq(edgeS.coll(address(simd)), 1_000e18);
    }

    /// HEFL-2: dust at its last good price is still skipped (the conversions' M4 rule), so a dead feed on dust never blocks.
    function test_HEFL2_dustIsSkipped() public {
        _holdSimd(1e18); // 5 imdUSD at the last good price: under DUST_VALUE
        ledger.setBad(SIMD, 20_000e18);
        oracle.set(address(simd), 0, 0);
        edgeS.coverBadDebt(SIMD);
        assertEq(edgeS.coll(address(simd)), 1e18);
    }

    /// CBS-2 (house twin): any conversion step refreshes the dust reference, before any bucket has matured.
    function test_CBS2_depositRefreshesLastHigh() public {
        _holdSimd(1e18);
        oracle.set(address(simd), 50e18, 52e18); // re-priced 10x: no longer dust
        _deposit(edgeS, bob, 1_000e18); // a conversion step with no matured bucket
        assertEq(edgeS.lastHigh(address(simd)), 52e18);
        oracle.set(address(simd), 0, 0);
        (, bool ok) = edgeS.nav();
        assertFalse(ok, "52 imdUSD held and unpriced: conversions wait");
    }
}
