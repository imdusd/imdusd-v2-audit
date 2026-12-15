// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Timelock} from "src/gov/Timelock.sol";
import {MarketCalendar2} from "src/stocks/MarketCalendar2.sol";
import {StockOracle} from "src/stocks/StockOracle.sol";

contract Tok_L1 {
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

contract Registry_L1 {
    function paused() external pure returns (bool) {
        return false;
    }

    function isBlocked(address) external pure returns (bool) {
        return false;
    }
}

/// The stock token's issuer surface the oracle reads (immediate multiplier change: both multipliers and effectiveAt = now).
contract StockTok_L1 is Tok_L1 {
    address public immutable ACCESS_CONTROLLED_REGISTRY;
    uint256 public uiMultiplier = 1e18;
    uint256 public newUIMultiplier = 1e18;
    uint256 public effectiveAt;

    constructor(address r) {
        ACCESS_CONTROLLED_REGISTRY = r;
    }

    function paused() external pure returns (bool) {
        return false;
    }

    function oraclePaused() external pure returns (bool) {
        return false;
    }

    function updateMultiplier(uint256 m) external {
        (uiMultiplier, newUIMultiplier, effectiveAt) = (m, m, block.timestamp);
    }
}

contract Feed_L1 {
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

contract QuietPulse_L1 {
    function inGrace() external pure returns (bool) {
        return false;
    }
}

/// Wave 8b L1: proposeForce / forceRelease name the freeze the Safe reviewed. A signed call held by its relayer while the
/// multiplier moves again (a newer freeze) is refused, and neither the stranger nor the Safe's id-less intent releases it.
contract W8bL1Test is Test {
    address safe = makeAddr("safe");
    address stranger = makeAddr("stranger");

    MarketCalendar2 cal;
    StockTok_L1 stock;
    Feed_L1 feed;
    StockOracle o;
    uint256 monOpen;

    function setUp() public {
        Timelock tl = new Timelock(safe);
        cal = new MarketCalendar2(address(tl), new uint32[](0), new uint32[](0));
        uint256 mon = cal.daysFromCivil(2027, 2, 1); // a Monday, EST
        monOpen = mon * 1 days + 5 hours + 9 hours + 30 minutes;
        vm.warp(monOpen + 1 minutes);
        stock = new StockTok_L1(address(new Registry_L1()));
        feed = new Feed_L1();
        o = new StockOracle(
            StockOracle.Config({
                token: address(stock),
                loanToken: address(new Tok_L1()),
                feed: address(feed),
                calendar: address(cal),
                morpho: makeAddr("morpho"),
                governor: safe,
                sessionRounds: false,
                jump: 500,
                smallStep: 0.01e18,
                maxAnswer: 1e13,
                minAnswer: 10e8,
                pulse: address(new QuietPulse_L1())
            })
        );
        vm.warp(monOpen + 5 minutes);
        feed.push(100e8);
        vm.warp(monOpen + 10 minutes);
        feed.push(100e8);
        assertEq(o.price(), 100e8 * 1e28);
    }

    function _twoFreezes() internal returns (uint32 signedFor) {
        vm.warp(monOpen + 20 minutes);
        stock.updateMultiplier(2e18);
        o.sync();
        signedFor = o.freezeId();
        assertEq(signedFor, 1);
        vm.warp(monOpen + 50 minutes);
        stock.updateMultiplier(20e18); // never reviewed
        o.sync();
        assertEq(o.freezeId(), 2);
    }

    function test_heldProposeForceDoesNotLandOnTheNextFreeze() public {
        uint32 signedFor = _twoFreezes();
        vm.warp(monOpen + 55 minutes);
        vm.prank(safe);
        vm.expectRevert(StockOracle.NoForce.selector);
        o.proposeForce(signedFor);
        assertEq(o.forceEta(), 0);
    }

    function test_releaseNamesItsFreeze() public {
        vm.warp(monOpen + 20 minutes);
        stock.updateMultiplier(2e18);
        o.sync();
        vm.prank(safe);
        o.proposeForce(1);
        vm.warp(monOpen + 2 days + 21 minutes);
        feed.push(200e8);
        vm.warp(monOpen + 2 days + 22 minutes);
        feed.push(200e8);
        vm.prank(stranger);
        vm.expectRevert(StockOracle.NotGovernor.selector);
        o.forceRelease(1);
        vm.prank(safe);
        vm.expectRevert(StockOracle.NoForce.selector);
        o.forceRelease(2); // a freeze that does not stand
        vm.prank(safe);
        o.forceRelease(1);
        assertFalse(o.pendingRelease());
    }

    function test_safeReleaseSignedForFreezeOneDoesNotReleaseFreezeTwo() public {
        vm.warp(monOpen + 20 minutes);
        stock.updateMultiplier(2e18);
        o.sync();
        vm.prank(safe);
        o.proposeForce(1);
        vm.warp(monOpen + 50 minutes);
        stock.updateMultiplier(20e18);
        o.sync();
        vm.prank(safe);
        o.proposeForce(2); // the Safe reviews freeze 2 and proposes it
        vm.warp(monOpen + 2 days + 56 minutes);
        feed.push(1_000e8);
        vm.warp(monOpen + 2 days + 57 minutes);
        feed.push(1_000e8);
        vm.prank(safe);
        vm.expectRevert(StockOracle.NoForce.selector);
        o.forceRelease(1); // a release signed for freeze 1 never lands on freeze 2
        assertTrue(o.pendingRelease());
    }
}
