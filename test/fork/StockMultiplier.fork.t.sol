// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ForkGuard} from "../utils/ForkGuard.sol";
import {Test} from "forge-std/Test.sol";
import {MarketCalendar2} from "../../src/stocks/MarketCalendar2.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";
import {RobinhoodConfig, StocksConfig} from "../../script/DeployConfig.sol";
import {MockDecimals, MockPhasedFeed} from "../utils/StockOracleMocks.sol";
import {Gov} from "../utils/Gov.sol";

interface IMultToken {
    function uiMultiplier() external view returns (uint256);
    function newUIMultiplier() external view returns (uint256);
    function effectiveAt() external view returns (uint256);
    function updateMultiplier(uint256) external;
    function updateMultiplier(uint256, uint256) external;
}

/// @notice Goal audit 2 SO-1 on Robinhood Chain (ROBINHOOD_RPC_URL, the public RPC; skipped without it): how the issuer's
/// multiplier role really schedules a change on the live stock token (SGOV; the role holder from the registry's RoleGranted
/// log, block 8,675), which is what StockOracle's rule reads, and the rule on the real token:
///  M1 updateMultiplier(m, at) needs at >= now (`Effective time must not be in the past`), leaves uiMultiplier until `at`,
///     then reads m; effectiveAt = at;
///  M2 a second schedule while one is pending overwrites it (the first never takes effect); effectiveAt moves to the new at;
///  M3 a schedule while a change is LIVE keeps it live until the new at (the token is unsettled: two multipliers);
///  M4 updateMultiplier(m) sets both at once and effectiveAt = now; m = 0 is refused;
///  M5 a same-value schedule reads settled with effectiveAt still to come;
///  so effectiveAt never moves back and, once passed, is the time of the latest change;
///  S1 the SO-1 shape (2x live, the return scheduled) on the real token: the 2x-unit rounds never price after the return.
contract StockMultiplierForkTest is Test {
    IMultToken internal constant T = IMultToken(RobinhoodConfig.SGOV);
    address internal constant MULTIPLIER_ROLE = 0x92905e8d0e2301BA143215B8D86D63fFD4188143;
    bool internal forked;

    function setUp() public {
        string memory rpc = vm.envOr("ROBINHOOD_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc);
        forked = true;
    }

    modifier onFork() {
        if (!forked) {
            vm.skip(ForkGuard.skipOk());
            return;
        }
        _;
    }

    function _now() internal view returns (uint256) {
        return vm.getBlockTimestamp();
    }

    function _upd(uint256 m, uint256 at) internal {
        vm.prank(MULTIPLIER_ROLE);
        T.updateMultiplier(m, at);
    }

    function test_fork_M_issuerSchedulingSemantics() public onFork {
        uint256 a = T.uiMultiplier();
        assertEq(T.newUIMultiplier(), a, "settled at the head");
        assertLe(T.effectiveAt(), _now());
        vm.prank(MULTIPLIER_ROLE);
        vm.expectRevert(bytes("Effective time must not be in the past"));
        T.updateMultiplier(2 * a, _now() - 1); // M1
        _upd(2 * a, _now() + 100);
        assertEq(T.uiMultiplier(), a);
        assertEq(T.effectiveAt(), _now() + 100);
        _upd(3 * a, _now() + 50); // M2: overwrite while pending, earlier at
        assertEq(T.effectiveAt(), _now() + 50);
        vm.warp(_now() + 50);
        assertEq(T.uiMultiplier(), 3 * a, "the overwritten 2x never took effect");
        _upd(a, _now() + 100); // M3
        assertEq(T.uiMultiplier(), 3 * a);
        assertEq(T.newUIMultiplier(), a);
        vm.warp(_now() + 100);
        assertEq(T.uiMultiplier(), a);
        assertEq(T.effectiveAt(), _now());
        vm.warp(_now() + 10);
        vm.prank(MULTIPLIER_ROLE);
        T.updateMultiplier(2 * a); // M4
        assertEq(T.uiMultiplier(), 2 * a);
        assertEq(T.newUIMultiplier(), 2 * a);
        assertEq(T.effectiveAt(), _now());
        vm.prank(MULTIPLIER_ROLE);
        vm.expectRevert();
        T.updateMultiplier(0, _now() + 10);
        _upd(2 * a, _now() + 10); // M5
        assertEq(T.uiMultiplier(), T.newUIMultiplier());
        assertEq(T.effectiveAt(), _now() + 10);
    }

    function test_fork_S1_unrecordedReturnNeverPricesTheOtherUnit() public onFork {
        (uint32[] memory closed, uint32[] memory early) = RobinhoodConfig.nyse2026to2028();
        MarketCalendar2 cal = new MarketCalendar2(Gov.tl(makeAddr("safe")), closed, early);
        // the next regular session, 15:00 UTC on a trading day
        uint256 d = _now() / 1 days + 1;
        for (;; ++d) {
            (uint8 kind,,,) = cal.session(d * 1 days + 15 hours);
            if (kind == 1) break;
        }
        vm.warp(d * 1 days + 15 hours);
        MockPhasedFeed feed = new MockPhasedFeed(8);
        StockOracle o = new StockOracle(
            StockOracle.Config({
                token: address(T), loanToken: address(new MockDecimals(18)), feed: address(feed), calendar: address(cal),
                morpho: StocksConfig.MORPHO, governor: makeAddr("safe"), sessionRounds: false, jump: 200, smallStep: 0.01e18,
                maxAnswer: 1e13, minAnswer: 1e8, pulse: address(0)
            })
        );
        uint256 a = T.uiMultiplier();
        int256 p = 100e8;
        feed.pushAt(p, _now() - 2 minutes);
        feed.pushAt(p, _now() - 1 minutes);
        assertEq(o.price(), uint256(p) * 1e28);
        _upd(2 * a, _now()); // 2x live now
        _upd(a, _now() + 20 minutes); // the return scheduled while 2x is live: no sync can settle 2x
        o.sync();
        assertEq(o.heldAt(), _now());
        vm.warp(_now() + 2 minutes);
        feed.pushAt(2 * p, _now());
        vm.warp(_now() + 2 minutes);
        feed.pushAt(2 * p, _now());
        vm.warp(_now() + 17 minutes); // the return has landed
        assertEq(T.uiMultiplier(), a);
        assertFalse(o.frozen());
        vm.expectRevert(StockOracle.NotYet.selector);
        o.price();
    }
}
