// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {BackstopCommon} from "../../../src/common/BackstopCommon.sol";
import {PricerOracleCommon} from "../../../src/common/PricerOracleCommon.sol";
import "forge-std/Test.sol";
import {HouseRig} from "../utils/HouseRig.sol";
import {Backstop} from "../../../src/house/backstop/Backstop.sol";
import {PricerOracle} from "../../../src/house/backstop/PricerOracle.sol";
import {IMinterHub} from "../../../src/hub/IMinterHub.sol";

/// A review of the wave-7 fixes (3-L6), FR1 regressions: `owedEndedAt` was written by ANY Ledger.reportLoss of an edge type (anyone, no
/// loss needed), so the leaver himself extended a matured request's claim window at will: a standing instant exit. Fixed:
/// only a report of a type with bad debt booked on entry moves it. The 3-L6 property (a request does not lapse during a real
/// FirstLossOwed wait) stays in AuditW7JudgeHouse.
contract FixReviewW7HouseTest is HouseRig {
    function setUp() public {
        _setUpHouse();
    }

    function _seed(uint256 sleeve, uint256 coll, uint256 debt) internal {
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

    /// No loss is booked at any point. Carol's request matured 60 days ago; she keeps it alive by calling reportLoss every
    /// 47 hours (gas only), then exits at once whenever she likes.
    function test_FR_L6_standingExitByZeroLossReports() public {
        _seed(6_000e18, 2_000e18, 5_000e18);
        assertEq(ledger.totalBadDebt(), 0, "no loss booked");
        uint256 shares = edge.balanceOf(carol);
        vm.prank(carol);
        edge.requestWithdraw(shares);
        _skip(7 days);
        for (uint256 i; i < 30; ++i) {
            vm.prank(carol);
            ledger.reportLoss(SIMD); // no bad debt, no wait: still moves owedEndedAt
            _skip(47 hours);
        }
        emit log_named_uint("owedEndedAt", edge.owedEndedAt());
        vm.prank(carol);
        (bool ok, bytes memory err) = address(edge).call(abi.encodeCall(BackstopCommon.withdraw, (carol)));
        assertFalse(ok, string.concat("a request matured ~60 days ago is still claimable (standing exit) ", vm.toString(err)));
    }

    /// A request that LAPSED (no wait ever) is revived by one zero-loss report from anyone.
    function test_FR_L6_lapsedRequestRevivedByAZeroLossReport() public {
        _seed(6_000e18, 2_000e18, 5_000e18);
        uint256 shares = edge.balanceOf(carol);
        vm.prank(carol);
        edge.requestWithdraw(shares);
        _skip(7 days + 2 days + 1); // lapsed
        vm.prank(carol);
        vm.expectRevert(BackstopCommon.Expired.selector);
        edge.withdraw(carol);
        vm.prank(eve);
        ledger.reportLoss(SIMD);
        vm.prank(carol);
        (bool ok,) = address(edge).call(abi.encodeCall(BackstopCommon.withdraw, (carol)));
        assertFalse(ok, "a lapsed request was revived by a stranger's zero-loss reportLoss");
    }

    /// Fuzz : any number of zero-loss reports, by anyone, at any spacing, before or after the request matures or
    /// lapses, never move `owedEndedAt` and never change when the request may be claimed: [at + QUEUE, at + QUEUE + CLAIM_WINDOW).
    function testFuzz_FR_L6_zeroLossReportsNeverExtendOrRevive(uint8 n, uint256 gapSeed, uint256 reporterSeed, uint256 tryAt) public {
        _seed(6_000e18, 2_000e18, 5_000e18);
        uint256 shares = edge.balanceOf(carol);
        vm.prank(carol);
        edge.requestWithdraw(shares);
        uint256 t0 = vm.getBlockTimestamp();
        n = uint8(bound(n, 1, 20));
        address[3] memory who = [carol, eve, dave];
        for (uint256 i; i < n; ++i) {
            _skip(bound(uint256(keccak256(abi.encode(gapSeed, i))), 1, 3 days));
            vm.prank(who[uint256(keccak256(abi.encode(reporterSeed, i))) % 3]);
            ledger.reportLoss(SIMD);
            assertEq(edge.owedEndedAt(), 0, "a zero-loss report moved owedEndedAt");
        }
        uint256 open_ = t0 + edge.QUEUE();
        uint256 close_ = open_ + edge.CLAIM_WINDOW();
        uint256 now_ = vm.getBlockTimestamp();
        uint256 at = bound(tryAt, now_, now_ + 70 days);
        _skip(at - now_);
        vm.prank(carol);
        (bool ok,) = address(edge).call(abi.encodeCall(BackstopCommon.withdraw, (carol)));
        assertEq(ok, at >= open_ && at < close_, "the claim window moved without a loss");
    }

    /// Fuzz: the 3-L6 property still holds after FR1. A real FirstLossOwed wait of any length, ending at any point after the
    /// request matured, leaves the request claimable for a whole CLAIM_WINDOW from the report, and not after.
    function testFuzz_FR_L6_realWaitStillKeepsTheRequest(uint256 matureBy, uint256 waitLen, uint256 claimAfter) public {
        _seed(6_000e18, 2_000e18, 5_000e18);
        simdFeed.set(5e18);
        uint256 ib = _open(bob, SIMD, 3_000e18, 6_000e18, 0.05e18);
        uint256 sh = edge.balanceOf(carol);
        vm.prank(carol);
        edge.requestWithdraw(sh);
        _skip(7 days + bound(matureBy, 0, 2 days - 1)); // matured, inside its own window
        simdFeed.set(1.5e18);
        vm.mockCallRevert(address(hub), abi.encodeWithSelector(IMinterHub.reportLoss.selector), "down");
        vm.prank(eve);
        liquidator.liquidate(ib);
        vm.clearMockedCalls();
        assertGt(ledger.totalBadDebt(), 0);
        _skip(bound(waitLen, 1 hours, 30 days));
        vm.mockCall(
            address(oracle),
            abi.encodeWithSelector(PricerOracleCommon.priceOf.selector, address(simd)),
            abi.encode(uint256(1.5e18), uint256(1.9e18), false)
        );
        vm.prank(carol);
        vm.expectRevert(Backstop.FirstLossOwed.selector);
        edge.withdraw(carol);
        vm.clearMockedCalls();
        ledger.reportLoss(SIMD);
        assertEq(edge.owedEndedAt(), vm.getBlockTimestamp(), "a real report ends the wait");
        uint256 dt = bound(claimAfter, 0, 4 days);
        _skip(dt);
        vm.prank(carol);
        (bool ok,) = address(edge).call(abi.encodeCall(BackstopCommon.withdraw, (carol)));
        assertEq(ok, dt < edge.CLAIM_WINDOW(), "claimable for exactly a CLAIM_WINDOW after a real wait");
    }
}
