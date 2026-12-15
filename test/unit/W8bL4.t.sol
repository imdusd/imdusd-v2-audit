// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Timelock} from "src/gov/Timelock.sol";
import {MarketCalendar2} from "src/stocks/MarketCalendar2.sol";
import {StockOracle} from "src/stocks/StockOracle.sol";
import {Pulse} from "src/Pulse.sol";

contract Dec18_L4 {
    uint8 public constant decimals = 18;
}

contract Registry_L4 {
    function paused() external pure returns (bool) {
        return false;
    }

    function isBlocked(address) external pure returns (bool) {
        return false;
    }
}

/// The issuer's scheduling as read on 4663: `at >= now`, a new call overwrites a pending change, effectiveAt never moves back.
contract SchedTok_L4 {
    uint8 public constant decimals = 18;
    address public immutable ACCESS_CONTROLLED_REGISTRY;
    uint256 internal _old = 1e18;
    uint256 public newUIMultiplier = 1e18;
    uint256 public effectiveAt;
    bool public paused;
    bool public constant oraclePaused = false;

    constructor(address r) {
        ACCESS_CONTROLLED_REGISTRY = r;
    }

    function uiMultiplier() public view returns (uint256) {
        return block.timestamp >= effectiveAt ? newUIMultiplier : _old;
    }

    function schedule(uint256 m, uint256 at) external {
        require(at >= block.timestamp, "past");
        _old = uiMultiplier();
        newUIMultiplier = m;
        effectiveAt = at;
    }

    function setPaused(bool p) external {
        paused = p;
    }
}

contract Feed_L4 {
    uint8 public constant decimals = 8;
    int256[] internal _a;
    uint256[] internal _t;
    uint256[] public tag; // ghost: the multiplier in force when the round was printed (its unit)
    uint256 public phase = 1;
    uint256 public start; // index of the phase's first round

    function push(int256 a, uint256 unit) external {
        _a.push(a);
        _t.push(block.timestamp);
        tag.push(unit);
    }

    function bump() external {
        ++phase;
        start = _a.length;
    }

    function inPhase() public view returns (uint256) {
        return _a.length - start;
    }

    function ghost(uint256 back) external view returns (int256, uint256, uint256) {
        uint256 i = _a.length - 1 - back;
        return (_a[i], _t[i], tag[i]);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        uint256 n = _a.length;
        require(n > start, "no data");
        uint80 id = uint80((phase << 64) | (n - start));
        return (id, _a[n - 1], _t[n - 1], _t[n - 1], id);
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        uint256 r = uint64(id);
        if (uint256(id >> 64) != phase || r == 0 || r > _a.length - start) return (id, 0, 0, 0, id);
        uint256 i = start + r - 1;
        return (id, _a[i], _t[i], _t[i], id);
    }
}

abstract contract Rig_L4 is Test {
    address safe = makeAddr("safe");
    address stranger = makeAddr("stranger");
    MarketCalendar2 cal;
    SchedTok_L4 tok;
    Feed_L4 feed;
    Pulse pulse;
    StockOracle o;
    uint256 monOpen;
    uint256 constant JUMP = 500;
    uint256 constant MINA = 1e8;
    uint256 constant MAXA = 1e13;

    function _rig(bool sessionRounds) internal {
        _rigAt(sessionRounds, 2027, 2, 1, 5 hours);
    }

    function _rigAt(bool sessionRounds, uint256 y, uint256 mo, uint256 d, uint256 off) internal {
        Timelock tl = new Timelock(safe);
        cal = new MarketCalendar2(address(tl), new uint32[](0), new uint32[](0));
        monOpen = cal.daysFromCivil(y, mo, d) * 1 days + off + 9 hours + 30 minutes; // a Monday
        vm.warp(monOpen + 1 minutes);
        tok = new SchedTok_L4(address(new Registry_L4()));
        feed = new Feed_L4();
        pulse = new Pulse(15 minutes, 1 hours);
        o = new StockOracle(
            StockOracle.Config({
                token: address(tok),
                loanToken: address(new Dec18_L4()),
                feed: address(feed),
                calendar: address(cal),
                morpho: makeAddr("morpho"),
                governor: safe,
                sessionRounds: sessionRounds,
                jump: JUMP,
                smallStep: 0.01e18,
                maxAnswer: MAXA,
                minAnswer: MINA,
                pulse: address(pulse)
            })
        );
    }
}

/// C3 (STEP_SETTLE): two small changes one hour apart, synced on time and synced 24 h late.
contract W8bL4Test is Rig_L4 {
    function setUp() public {
        _rig(false);
        vm.warp(monOpen + 30 minutes);
        tok.schedule(1.009e18, vm.getBlockTimestamp());
        o.sync();
        assertFalse(o.pendingRelease());
        vm.warp(monOpen + 90 minutes);
        tok.schedule(1.018e18, vm.getBlockTimestamp());
    }

    function test_syncedOnTime_freezes() public {
        vm.prank(stranger);
        o.sync();
        assertTrue(o.pendingRelease());
    }

    function test_syncedLate_stillFreezes() public {
        vm.warp(monOpen + 30 minutes + 1 days);
        vm.prank(stranger);
        o.sync();
        emit log_named_uint("base after the late sync", o.baseMultiplier());
        emit log_named_string("1.8% in one hour, synced 24 h late", o.pendingRelease() ? "frozen" : "RELEASED, no proposal");
        assertTrue(o.pendingRelease(), "two changes one hour apart (1.8% in total) released by a late sync");
    }
}