// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {System} from "../utils/System.sol";
import {MockERC20, MockFeed, MockAggregator} from "../utils/Mocks.sol";
import {ParametersBase} from "../../src/ParametersBase.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {_pid} from "../utils/Pid.sol";
import {Gov} from "../utils/Gov.sol";

contract D2YRate {
    uint256 public rate = 1e18;
    uint256 public constant highRate = 0; // no accepted high: marks follow the rate

    function set(uint256 r) external {
        rate = r;
    }
}

/// @notice D2 (a fact-check of goal audit 2's framing, core twin): the harvest reads the position's BOUND quote through a try. The core quote
/// reads the peg aggregator (`_depegged`) only when the legs agree at the GIVEN skew, and an absurd aggregator answer
/// overflows there. With the bound skew above the stored one (a skew lowering postponed behind a pending harsher mat raise)
/// the bound read reverts where the stored `_quote` (try/catch) did not. Repayment, deposits and harvests never need a
/// price: they land and the mark is kept. Each non-control test FAILED at the D1 fix (panic) and passes after.
contract GoalFixD2BoundQuoteTest is System {
    bytes32 constant Y2 = "Y2";
    bytes32 constant E2 = "E2";
    MockERC20 ytok;
    MockERC20 etok;
    MockFeed med;
    MockFeed spot;
    MockFeed efeed;
    MockAggregator peg;
    D2YRate yrate;
    address alice = makeAddr("alice");
    address dave = makeAddr("dave");
    address stranger = makeAddr("stranger");
    uint256 id;

    function setUp() public {
        vm.warp(1_800_000_000);
        ytok = new MockERC20("Y2", 18);
        etok = new MockERC20("E2", 18);
        med = new MockFeed(110e18);
        spot = new MockFeed(110e18);
        efeed = new MockFeed(2000e18);
        med.setMaxAge(3650 days);
        spot.setMaxAge(3650 days);
        efeed.setMaxAge(3650 days);
        peg = new MockAggregator(0, 1); // 1.0 at 0 decimals
        yrate = new D2YRate();
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        ParametersBase.Risk memory r = _risk(1.4e18, 1_000_000e18);
        r.pegFloor = 0.98e18;
        _addIlk(Y2, address(ytok), med, spot, address(yrate), address(peg), true, r);
        _addIlk(E2, address(etok), efeed, efeed, address(0), address(0), true, _risk(1.4e18, 1_000_000e18));
        params.setGenesisChainLine(10_000_000e18);
        params.seal();
        ytok.mint(alice, 1000e18);
        vm.startPrank(alice);
        ytok.approve(address(ledger), type(uint256).max);
        ledger.open(Y2, 0, Adjust(100e18, 6_000e18, 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        vm.stopPrank();
        id = _pid(Y2, alice);
        etok.mint(dave, 1000e18);
        vm.startPrank(dave);
        etok.approve(address(ledger), type(uint256).max);
        ledger.open(E2, 0, Adjust(100e18, 10_000e18, 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        usd.approve(address(ledger), type(uint256).max);
        vm.stopPrank();
    }

    function _set(ParametersBase.Risk memory r) internal {
        bytes memory payload = abi.encode(params.SET_RISK(), Y2, r);
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), payload);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.execNotBy(stranger, address(params), 1);
    }

    /// A mat raise (pending RISK_GRACE), then a skew lowering postponed behind it (the position keeps the higher bound skew);
    /// yield pending; legs 3% apart (disagree at the stored 2%, agree at the bound 5%); the peg answer overflows the read.
    function _scenario(bool lowerSkew) internal {
        ParametersBase.Risk memory r = params.storedRisk(Y2);
        r.mat = 1.45e18;
        _set(r);
        if (lowerSkew) {
            r.skew = 0.02e18;
            _set(r);
            assertEq(params.storedRisk(Y2).skew, 0.02e18);
            assertEq(params.boundRisk(Y2, ledger.position(id).version).skew, 0.05e18, "old skew still bound");
        }
        efeed.set(2000e18);
        yrate.set(1.2e18);
        med.set(100e18);
        spot.set(97e18);
        peg.set(type(int256).max);
    }

    function _repay() internal {
        vm.startPrank(alice);
        usd.approve(address(ledger), type(uint256).max);
        ledger.adjust(id, Adjust(0, -1e18, 0, 0, 0, false, 0, address(0)));
        vm.stopPrank();
    }

    /// Control: bound skew == stored skew: the overflowing read sits only inside the try/catch'd stored quote.
    function test_D2_control_sameSkew_repayLands() public {
        _scenario(false);
        _repay();
    }

    /// Bound skew above stored: the owner's repay lands; no harvest, the mark is kept; it harvests once readable.
    function test_D2_boundSkewAboveStored_repayLands() public {
        _scenario(true);
        uint256 debtBefore = ledger.debtOf(id);
        uint256 markBefore = ledger.position(id).yieldMark;
        _repay();
        assertEq(ledger.debtOf(id), debtBefore - 1e18, "repaid only, no harvest");
        assertEq(ledger.position(id).yieldMark, markBefore, "mark kept");
        peg.set(1);
        _repay();
        assertGt(ledger.position(id).yieldMark, markBefore, "harvested once readable");
    }

    /// Twin: anyone's repayFor lands.
    function test_D2_boundSkewAboveStored_repayForLands() public {
        _scenario(true);
        uint256 debtBefore = ledger.debtOf(id);
        vm.prank(dave);
        ledger.repayFor(id, 1e18);
        assertEq(ledger.debtOf(id), debtBefore - 1e18, "repaid only");
    }

    /// Twin: anyone's addFor (a deposit) lands.
    function test_D2_boundSkewAboveStored_addForLands() public {
        _scenario(true);
        ytok.mint(stranger, 1e18);
        vm.startPrank(stranger);
        ytok.approve(address(ledger), 1e18);
        ledger.addFor(id, 1e18, false);
        vm.stopPrank();
        assertEq(ledger.position(id).collateral, 101e18, "deposited");
    }

    /// Twin: a stranger's harvest lands as a no-op (mark kept), never a revert.
    function test_D2_boundSkewAboveStored_strangerHarvestKeepsMark() public {
        _scenario(true);
        uint256 debtBefore = ledger.debtOf(id);
        uint256 markBefore = ledger.position(id).yieldMark;
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.prank(stranger);
        ledger.harvest(Y2, ids);
        assertEq(ledger.debtOf(id), debtBefore, "no credit");
        assertEq(ledger.position(id).yieldMark, markBefore, "mark kept");
    }

    /// Core mutation survivor "B-harvest unpriced" (goal audit 2 fixes). PROPERTY: a harvest runs only while the type's LIVE
    /// quote (stored skew, the one borrowing, deposits and `_afterHarvest` read) prices it; otherwise the mark is kept and the
    /// yield waits. The bound quote alone is not enough: here a skew RAISE was applied (the position still binds the old,
    /// lower skew), the legs are 7% apart (agree at the stored 10%, so the live quote reads the peg aggregator, whose answer
    /// overflows: unpriced), while the bound 5% read never reaches the aggregator and prices. Every touch (anyone's harvest,
    /// repayFor) keeps the mark; once the live quote prices again the yield is harvested.
    function test_harvestWaitsWhileTheLiveQuoteIsUnpriced() public {
        ParametersBase.Risk memory r = params.storedRisk(Y2);
        r.skew = 0.1e18;
        _set(r);
        assertEq(params.boundRisk(Y2, ledger.position(id).version).skew, 0.05e18, "old skew still bound");
        efeed.set(2000e18);
        yrate.set(1.2e18);
        med.set(100e18);
        spot.set(93e18);
        peg.set(type(int256).max);
        uint256 debtBefore = ledger.debtOf(id);
        uint256 markBefore = ledger.position(id).yieldMark;
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.prank(stranger);
        ledger.harvest(Y2, ids);
        assertEq(ledger.debtOf(id), debtBefore, "no credit while the live quote is unpriced");
        assertEq(ledger.position(id).yieldMark, markBefore, "mark kept");
        vm.prank(dave);
        ledger.repayFor(id, 1e18);
        assertEq(ledger.debtOf(id), debtBefore - 1e18, "a repay lands, no harvest");
        assertEq(ledger.position(id).yieldMark, markBefore, "mark kept");
        peg.set(1);
        vm.prank(stranger);
        ledger.harvest(Y2, ids);
        assertGt(ledger.position(id).yieldMark, markBefore, "harvested once the live quote prices");
    }
}
