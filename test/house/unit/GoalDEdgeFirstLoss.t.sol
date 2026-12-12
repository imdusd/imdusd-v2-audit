// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {BackstopCommon} from "src/common/BackstopCommon.sol";
import {PricerOracleCommon} from "src/common/PricerOracleCommon.sol";
import "forge-std/Test.sol";
import {HouseRig} from "test/house/utils/HouseRig.sol";
import {Backstop} from "src/house/backstop/Backstop.sol";
import {PricerOracle} from "src/house/backstop/PricerOracle.sol";
// Goal audit HEFL-1 / HEFL-2 regressions: the item's HEFL-1 test and the verifier's HEFL-2 test, both FAIL before the fix.
contract ScratchHouseEdgeFL is HouseRig {
    function setUp() public { _setUpHouse(); }
    /// No FirstLossOwed wait ever happens: the liquidation reports its own bad debt in the same tx (Liquidator._cover),
    /// yet owedEndedAt moves and a request that LAPSED weeks ago (any delay, fuzzed) becomes claimable at once.
    function testFuzz_HEFL1_lapsedRequestNotRevivedBySameTxReport(uint256 lapse) public {
        _fund(dave, 20_000e18); _fund(eve, 20_000e18); _fund(carol, 6_000e18);
        vm.prank(carol); edge.deposit(6_000e18, carol);
        _skip(3 days); edge.realize(carol);
        simdFeed.set(5e18);
        uint256 ib = _open(bob, SIMD, 3_000e18, 6_000e18, 0.05e18);
        uint256 sh = edge.balanceOf(carol);
        vm.prank(carol); edge.requestWithdraw(sh);
        _skip(7 days + 2 days + bound(lapse, 1, 60 days)); // lapsed, no wait at any time
        vm.prank(carol); vm.expectRevert(BackstopCommon.Expired.selector); edge.withdraw(carol);
        simdFeed.set(1.5e18);
        vm.prank(eve); liquidator.liquidate(ib); // books bad debt AND reports it in the same tx
        assertEq(ledger.totalBadDebt(), 0, "report landed in the liquidation");
        vm.prank(carol);
        (bool ok,) = address(edge).call(abi.encodeCall(BackstopCommon.withdraw, (carol)));
        assertFalse(ok, "a lapsed request was revived by a report that ended no wait");
    }
    // ---------------- verifier's version of HEFL-2: the item's test never reached its premise (the sleeve held no sIMD, so
    // the in-kind loop had nothing to refuse and the report landed at once). Here the sleeve first buys sIMD by a standing
    // bid (FixReviewW7House._seed), so a refused price really makes the report wait (FirstLossOwed), then the leg goes stale.
    function _seedV(uint256 sleeve, uint256 coll, uint256 debt) internal {
        _fund(dave, 20_000e18);
        _fund(eve, 20_000e18);
        _fund(carol, sleeve);
        vm.prank(carol);
        edge.deposit(sleeve, carol);
        _skip(3 days);
        edge.realize(carol);
        uint256 ia = _open(alice, SIMD, coll, debt, 0.05e18);
        simdFeed.set(4e18);
        vm.prank(dave);
        liquidator.liquidate(ia);
    }

    /// HEFL-1: a liquidation that books and reports its own bad debt in one transaction ended no wait, so it does not
    /// extend a matured request's window that is still open (it used to move it to the report + CLAIM_WINDOW).
    function test_HEFL1_sameTxReportDoesNotExtendALiveWindow() public {
        _fund(dave, 20_000e18); _fund(eve, 20_000e18); _fund(carol, 6_000e18);
        vm.prank(carol); edge.deposit(6_000e18, carol);
        _skip(3 days); edge.realize(carol);
        simdFeed.set(5e18);
        uint256 ib = _open(bob, SIMD, 3_000e18, 6_000e18, 0.05e18);
        uint256 sh = edge.balanceOf(carol);
        vm.prank(carol); edge.requestWithdraw(sh);
        _skip(7 days + 1 days); // matured, one day of window left
        simdFeed.set(1.5e18);
        vm.prank(eve); liquidator.liquidate(ib); // books bad debt AND reports it in the same tx
        assertEq(ledger.totalBadDebt(), 0, "report landed in the liquidation");
        _skip(1 days + 12 hours); // past the request's own window, inside report + CLAIM_WINDOW
        vm.prank(carol);
        vm.expectRevert(BackstopCommon.Expired.selector);
        edge.withdraw(carol);
    }

    /// HEFL-2 regression (the verifier's test, FAILS before the fix: the held sIMD was skipped for good once the leg went stale):
    /// the wait keeps the obligation; a stale leg is one more reason to wait, and the in-kind first loss is paid once priced.
    function testFuzz_HEFL2_waitSurvivesAStaleLeg(uint256 waitLen) public {
        _seedV(6_000e18, 2_000e18, 5_000e18);
        uint256 held = edge.coll(address(simd));
        assertGt(held, 0, "premise: the sleeve holds sIMD");
        simdFeed.set(5e18);
        uint256 ib = _open(bob, SIMD, 3_000e18, 6_000e18, 0.05e18);
        simdFeed.set(1.5e18);
        vm.mockCall(address(oracle), abi.encodeWithSelector(PricerOracleCommon.priceOf.selector, address(simd)),
            abi.encode(uint256(1.5e18), uint256(1.9e18), false)); // priced, refused (one leg above skew)
        vm.prank(eve); liquidator.liquidate(ib);
        assertGt(ledger.totalBadDebt(), 0, "premise: the report waits (FirstLossOwed)");
        _skip(bound(waitLen, 1 hours, 30 days));
        vm.mockCall(address(oracle), abi.encodeWithSelector(PricerOracleCommon.priceOf.selector, address(simd)),
            abi.encode(uint256(0), uint256(0), false)); // the median leg went stale: unpriced, low 0
        held = edge.coll(address(simd));
        vm.expectRevert(); // still waits: not retired, not dust
        ledger.reportLoss(SIMD);
        assertGt(ledger.totalBadDebt(), 0, "the loss is still the sleeve's to pay first");
        vm.clearMockedCalls(); // the leg is back
        ledger.reportLoss(SIMD);
        assertEq(ledger.totalBadDebt(), 0, "loss left the books");
        assertLt(edge.coll(address(simd)), held, "held sIMD paid its first loss in kind");
    }

    /// HEFL-1: a request that LAPSED before a real wait began is not revived by the report that ends it, while one the wait
    /// held (claimable when it began) keeps a whole claim window after the report (wave-7 judge L6, kept).
    function test_HEFL1_onlyRequestsTheWaitHeldGetTheWindow() public {
        _seedV(6_000e18, 2_000e18, 5_000e18);
        // carol (from _seedV) requests now; frank deposits, converts and requests later
        address frank = makeAddr("frank");
        _fund(frank, 100e18);
        vm.prank(frank); usd.approve(address(edge), type(uint256).max);
        vm.prank(frank); edge.deposit(100e18, frank);
        uint256 cs = edge.balanceOf(carol);
        vm.prank(carol); edge.requestWithdraw(cs);
        _skip(3 days); edge.realize(frank);
        uint256 fs = edge.balanceOf(frank);
        vm.prank(frank); edge.requestWithdraw(fs);
        _skip(7 days); // carol: matured 3 days ago, 1 day of window left... let it lapse
        _skip(1 days + 1);
        // a real wait begins: bad debt booked, its report refused (one leg above skew)
        simdFeed.set(5e18);
        uint256 ib = _open(bob, SIMD, 3_000e18, 6_000e18, 0.05e18);
        simdFeed.set(1.5e18);
        vm.mockCall(address(oracle), abi.encodeWithSelector(PricerOracleCommon.priceOf.selector, address(simd)),
            abi.encode(uint256(1.5e18), uint256(1.9e18), false));
        vm.prank(eve); liquidator.liquidate(ib);
        assertGt(ledger.totalBadDebt(), 0, "premise: a wait");
        _skip(5 days); // frank matures and his window would lapse during the wait
        vm.clearMockedCalls();
        ledger.reportLoss(SIMD); // the wait ends
        assertEq(ledger.totalBadDebt(), 0);
        vm.prank(carol);
        vm.expectRevert(BackstopCommon.Expired.selector); // lapsed before the wait began: not revived
        edge.withdraw(carol);
        vm.prank(frank);
        edge.withdraw(frank); // the wait held it: a window after the report
    }
}
