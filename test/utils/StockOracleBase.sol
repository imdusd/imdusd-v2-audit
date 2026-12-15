// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {MarketCalendar2} from "../../src/stocks/MarketCalendar2.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";
import {RobinhoodConfig} from "../../script/DeployConfig.sol";
import {MockStockRegistry, MockStockToken} from "./StockMocks.sol";
import {MockPhasedFeed, MockDecimals} from "./StockOracleMocks.sol";
import {Gov} from "./Gov.sol";

/// @notice One mock stock token, feed and calendar with two design-S oracles on them, `o` (SESSION_ROUNDS off) and `oS`
/// (SESSION_ROUNDS on), JUMP 5%, and the week of Fri 2026-10-16 to Wed 2026-10-21 (EDT, no holiday) as named instants.
abstract contract StockOracleBase is Test {
    uint32 internal _fz; // wave 8b L1: the freeze id the force calls name (read before any prank)
    uint256 internal constant SCALE = 1e28;
    uint256 internal constant JUMP = 500;
    uint256 internal constant MAX_ANSWER = 1e13; // $100,000
    int256 internal constant P = 100e8; // $100
    uint256 internal constant MIN_ANSWER = 10e8; // a tenth of P (the answer floor: a tenth of the level at deploy)

    address internal governor = makeAddr("safe");
    address internal morpho = makeAddr("morpho");
    address internal stranger = makeAddr("stranger");

    MarketCalendar2 internal cal;
    MockPhasedFeed internal feed;
    MockStockRegistry internal reg;
    MockStockToken internal token;
    MockDecimals internal loan;
    StockOracle internal o; // SESSION_ROUNDS off
    StockOracle internal oS; // SESSION_ROUNDS on

    // Fri 2026-10-16 .. Wed 2026-10-21, New York = UTC-4
    uint256 internal FRI; // day number
    uint256 internal friOpen;
    uint256 internal friClose;
    uint256 internal friEnd; // Fri 20:00
    uint256 internal monStart; // Sun 20:00
    uint256 internal monOpen;
    uint256 internal monClose;
    uint256 internal tueStart; // Mon 20:00
    uint256 internal tueOpen;
    uint256 internal tueClose;
    uint256 internal wedStart; // Tue 20:00

    function _deploy() internal {
        (uint32[] memory closed, uint32[] memory early) = RobinhoodConfig.nyse2026to2028();
        cal = new MarketCalendar2(Gov.tl(governor), closed, early);
        FRI = cal.daysFromCivil(2026, 10, 16);
        friOpen = FRI * 1 days + 13 hours + 30 minutes;
        friClose = FRI * 1 days + 20 hours;
        friEnd = (FRI + 1) * 1 days;
        monStart = (FRI + 3) * 1 days;
        monOpen = monStart + 13 hours + 30 minutes;
        monClose = monStart + 20 hours;
        tueStart = (FRI + 4) * 1 days;
        tueOpen = tueStart + 13 hours + 30 minutes;
        tueClose = tueStart + 20 hours;
        wedStart = (FRI + 5) * 1 days;
        vm.warp(friOpen - 1 hours);
        feed = new MockPhasedFeed(8);
        reg = new MockStockRegistry();
        token = new MockStockToken("STK", reg);
        loan = new MockDecimals(18);
        o = new StockOracle(_cfg(false));
        oS = new StockOracle(_cfg(true));
    }

    function _cfg(bool sessionRounds) internal view returns (StockOracle.Config memory c) {
        c = StockOracle.Config({
            token: address(token),
            loanToken: address(loan),
            feed: address(feed),
            calendar: address(cal),
            morpho: morpho,
            governor: governor,
            sessionRounds: sessionRounds,
            jump: JUMP,
            smallStep: 0.01e18,
            maxAnswer: MAX_ANSWER,
            minAnswer: MIN_ANSWER,
            pulse: address(0)
        });
    }

    /// @dev The feed prints `answer` at `at` (warping forward to it if needed).
    function _print(uint256 at, int256 answer) internal {
        if (vm.getBlockTimestamp() < at) vm.warp(at);
        feed.pushAt(answer, at);
    }

    function _at(uint256 ts) internal {
        vm.warp(ts);
    }

    /// @dev price() of `o`: (true, value in feed units) or (false, the revert selector).
    function _try(StockOracle x) internal view returns (bool ok, uint256 v, bytes4 why) {
        try x.price() returns (uint256 p) {
            require(p % SCALE == 0, "scale");
            return (true, p / SCALE, bytes4(0));
        } catch (bytes memory err) {
            return (false, 0, bytes4(err));
        }
    }

    function _priced(StockOracle x) internal view returns (uint256 v) {
        bool ok;
        bytes4 why;
        (ok, v, why) = _try(x);
        if (!ok) revert(string.concat("unpriced: ", vm.toString(why)));
    }

    function _unpriced(StockOracle x, bytes4 selector) internal view {
        (bool ok, uint256 v, bytes4 why) = _try(x);
        if (ok) revert(string.concat("priced: ", vm.toString(v)));
        assertEq(why, selector, "revert reason");
    }
}
