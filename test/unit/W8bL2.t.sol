// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Timelock} from "src/gov/Timelock.sol";
import {MarketCalendar2} from "src/stocks/MarketCalendar2.sol";
import {StockOracle} from "src/stocks/StockOracle.sol";

contract Tok_L2 {
    uint8 public constant decimals = 18;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function burn(address from, uint256 a) external {
        balanceOf[from] -= a;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        return true;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }

    function transferFrom(address f, address to, uint256 a) external returns (bool) {
        allowance[f][msg.sender] -= a;
        balanceOf[f] -= a;
        balanceOf[to] += a;
        return true;
    }
}

contract Registry_L2 {
    function paused() external pure returns (bool) {
        return false;
    }

    function isBlocked(address) external pure returns (bool) {
        return false;
    }
}

/// The stock token's issuer surface the oracle reads (immediate multiplier change: both multipliers and effectiveAt = now).
contract StockTok_L2 is Tok_L2 {
    address public immutable ACCESS_CONTROLLED_REGISTRY;
    uint256 public uiMultiplier = 1e18;
    uint256 public newUIMultiplier = 1e18;
    uint256 internal _effectiveAt;
    bool public effectiveAtGone;

    constructor(address r) {
        ACCESS_CONTROLLED_REGISTRY = r;
    }

    /// an implementation change that drops or renames the getter: the call fails
    function dropEffectiveAt() external {
        effectiveAtGone = true;
    }

    function effectiveAt() external view returns (uint256) {
        require(!effectiveAtGone);
        return _effectiveAt;
    }

    function paused() external pure returns (bool) {
        return false;
    }

    function oraclePaused() external pure returns (bool) {
        return false;
    }

    function updateMultiplier(uint256 m) external {
        (uiMultiplier, newUIMultiplier, _effectiveAt) = (m, m, block.timestamp);
    }
}

contract Feed_L2 {
    uint8 public constant decimals = 8;
    int256[] internal _a;
    uint256[] internal _t;

    function push(int256 a) external {
        _a.push(a);
        _t.push(block.timestamp);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        uint256 n = _a.length;
        uint80 id = uint80((1 << 64) | n);
        return (id, _a[n - 1], _t[n - 1], _t[n - 1], id);
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        uint256 n = uint64(id);
        return (id, _a[n - 1], _t[n - 1], _t[n - 1], id);
    }
}

contract QuietPulse_L2 {
    function inGrace() external pure returns (bool) {
        return false;
    }
}

/// Wave 8b L2: an unreadable `effectiveAt()` fails CLOSED (it read as 0, so after an unsynced A -> B -> A a round printed in
/// B units priced). The constructor also refuses a token whose `effectiveAt()` cannot be read.
contract W8bL2Test is Test {
    address safe = makeAddr("safe");
    address keeper = makeAddr("keeper");

    MarketCalendar2 cal;
    StockTok_L2 stock;
    Feed_L2 feed;
    StockOracle o;
    uint256 monOpen;

    function setUp() public {
        Timelock tl = new Timelock(safe);
        cal = new MarketCalendar2(address(tl), new uint32[](0), new uint32[](0));
        uint256 mon = cal.daysFromCivil(2027, 2, 1); // a Monday, EST
        monOpen = mon * 1 days + 5 hours + 9 hours + 30 minutes;
        vm.warp(monOpen + 1 minutes);
        stock = new StockTok_L2(address(new Registry_L2()));
        feed = new Feed_L2();
        o = new StockOracle(
            StockOracle.Config({
                token: address(stock),
                loanToken: address(new Tok_L2()),
                feed: address(feed),
                calendar: address(cal),
                morpho: makeAddr("morpho"),
                governor: safe,
                sessionRounds: false,
                jump: 500,
                smallStep: 0.01e18,
                maxAnswer: 1e13,
                minAnswer: 10e8,
                pulse: address(new QuietPulse_L2())
            })
        );
        vm.warp(monOpen + 5 minutes);
        feed.push(100e8);
        vm.warp(monOpen + 10 minutes);
        feed.push(100e8);
        assertEq(o.price(), 100e8 * 1e28);
    }

    function _scenario() internal returns (bool priced, uint256 v) {
        // the keeper's pass: nothing pending, nothing to record
        vm.warp(monOpen + 20 minutes);
        vm.prank(keeper);
        o.sync();
        // A -> B at once (x2), the feed follows in B units: two rounds at $200
        vm.warp(monOpen + 21 minutes);
        stock.updateMultiplier(2e18);
        vm.warp(monOpen + 22 minutes);
        feed.push(200e8);
        vm.warp(monOpen + 23 minutes);
        feed.push(201e8);
        // B -> A at once (the correction), before the keeper's next pass
        vm.warp(monOpen + 24 minutes);
        stock.updateMultiplier(1e18);
        // the keeper's next pass: settled at A, the multiplier it has always seen: a no-op (and heldAt was never written)
        vm.warp(monOpen + 25 minutes);
        vm.prank(keeper);
        o.sync();
        emit log_named_uint("heldAt after both keeper passes", o.heldAt());
        emit log_named_uint("syncedAt after both keeper passes", o.syncedAt());
        try o.price() returns (uint256 p) {
            return (true, p / 1e28);
        } catch {
            return (false, 0);
        }
    }

    /// the token as measured on 4663: effectiveAt readable, the B-unit rounds are refused (NotYet)
    function test_control_readableEffectiveAtRefusesTheBUnitRound() public {
        (bool priced,) = _scenario();
        assertFalse(priced);
    }

    function test_unreadableEffectiveAtFailsClosed() public {
        stock.dropEffectiveAt();
        assertTrue(o.frozen(), "an unreadable effectiveAt reads frozen");
        (bool priced, uint256 v) = _scenario();
        emit log_named_string("after A -> B -> A with effectiveAt unreadable", priced ? "PRICED" : "unpriced");
        emit log_named_uint("price (feed units; the token is worth 100e8 again)", v);
        assertFalse(priced, "a round printed in B units priced after the return to A");
    }

    function test_constructorRefusesAnUnreadableEffectiveAt() public {
        StockTok_L2 t = new StockTok_L2(address(new Registry_L2()));
        t.dropEffectiveAt();
        address loan = address(new Tok_L2());
        address pulse = address(new QuietPulse_L2());
        address mo = makeAddr("morpho");
        vm.expectRevert(StockOracle.BadConfig.selector);
        new StockOracle(
            StockOracle.Config({
                token: address(t),
                loanToken: loan,
                feed: address(feed),
                calendar: address(cal),
                morpho: mo,
                governor: safe,
                sessionRounds: false,
                jump: 500,
                smallStep: 0.01e18,
                maxAnswer: 1e13,
                minAnswer: 10e8,
                pulse: pulse
            })
        );
    }
}
