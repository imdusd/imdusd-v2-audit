// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LiquidatorCommon} from "../../../src/common/LiquidatorCommon.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {System} from "../utils/System.sol";
import {HouseRig} from "../utils/HouseRig.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {ParametersBase} from "../../../src/house/ParametersBase.sol";
import {Liquidator} from "../../../src/house/Liquidator.sol";
import {Adjust} from "../../../src/house/Ledger.sol";
import {Pricer} from "../../../src/house/Pricer.sol";
import {IFeed} from "../../../src/interfaces/IFeed.sol";
import {_pid} from "../utils/Pid.sol";
import {Gov} from "../../utils/Gov.sol";

contract GoalFixAHouseYRate {
    uint256 public rate = 1e18;
    uint256 public constant highRate = 0; // no accepted high: marks follow the rate

    function set(uint256 r) external {
        rate = r;
    }
}

/// @notice Goal audit fixes (the grace rule), HOUSE: the goal proofs of item 0047 (GovLiveHouse.t.sol: GLP-1 skew on the
/// house Pricer, GLP-6 a lowered maxLull voiding a running grace) turned into regressions (FAILED before the fix), plus the
/// house twins of the core's GLP-2 (yieldFee) and GLP-3 (target buffer) fixes.
contract GoalFixAHouseTest is System {
    bytes32 constant ETH = "ETH";
    bytes32 constant SIMD = "SIMD";
    bytes32 constant YLD = "YLD";
    MockERC20 weth;
    MockERC20 simd;
    MockERC20 ytok;
    MockFeed med;
    MockFeed spot;
    MockFeed simdFeed;
    MockFeed nhi;
    MockFeed yfeed;
    GoalFixAHouseYRate yrate;
    address alice = makeAddr("alice");
    address dave = makeAddr("dave");
    address stranger = makeAddr("stranger");
    mapping(uint256 => bool) internal _opened;

    function setUp() public {
        vm.warp(1_800_000_000);
        weth = new MockERC20("WETH", 18);
        simd = new MockERC20("sIMD", 18);
        ytok = new MockERC20("YLD", 18);
        med = new MockFeed(2000e18);
        spot = new MockFeed(2000e18);
        simdFeed = new MockFeed(5e18);
        nhi = new MockFeed(0.98e18);
        yfeed = new MockFeed(100e18);
        yrate = new GoalFixAHouseYRate();
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        _addIlk(ETH, address(weth), med, spot, IFeed(address(0)), address(0), address(0), true, _risk(1.4e18, 1_000_000e18));
        ParametersBase.Risk memory ir = _risk(1.7e18, 1_000_000e18);
        ir.chop = 0.2e18;
        _addIlk(SIMD, address(simd), simdFeed, simdFeed, nhi, address(0), address(0), true, ir);
        _addIlk(YLD, address(ytok), yfeed, yfeed, IFeed(address(0)), address(yrate), address(0), true, _risk(1.4e18, 1_000_000e18));
        params.setGenesisTarget(ETH, 0.2e18);
        params.seal();
        for (uint256 i; i < 2; ++i) {
            address u = [alice, dave][i];
            weth.mint(u, 1000e18);
            simd.mint(u, 1_000_000e18);
            ytok.mint(u, 1000e18);
            vm.startPrank(u);
            weth.approve(address(ledger), type(uint256).max);
            simd.approve(address(ledger), type(uint256).max);
            ytok.approve(address(ledger), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _skip(uint256 dt) internal {
        vm.warp(vm.getBlockTimestamp() + dt);
    }

    function _refresh() internal {
        med.set(med.value());
        spot.set(spot.value());
        simdFeed.set(simdFeed.value());
        nhi.set(nhi.value());
        yfeed.set(yfeed.value());
    }

    function _adjust(address u, bytes32 ilk, int256 coll, int256 debt, uint64 rate) internal {
        Adjust memory a = Adjust(coll, debt, rate, 0, 0, false, type(uint256).max, address(0));
        uint256 id = _pid(ilk, u);
        vm.prank(u);
        if (_opened[id]) ledger.adjust(id, a);
        else ledger.open(ilk, 0, a);
        _opened[id] = ledger.ilkOf(id) != bytes32(0);
    }

    function _propose(bytes memory p) internal {
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), p);
    }

    function _healthy(uint256 id) internal view returns (bool ok) {
        (ok,) = ledger.healthy(id);
    }

    /// GLP-1 house (was testFuzz_F1h_skewRaise_noGrace, failed before the fix): the house Pricer's liquidation quote reads the
    /// position's bound skew; a raise reaches open positions RISK_GRACE after the apply.
    function testFuzz_GLP1h_skewRaiseIsGracedSevenDays(uint64 newSkew, uint256 gap) public {
        newSkew = uint64(bound(newSkew, 0.07e18, 0.25e18));
        gap = bound(gap, 0.065e18, newSkew - 0.002e18);
        _adjust(alice, ETH, 10e18, 13_500e18, 0.05e18);
        ParametersBase.Risk memory r = params.storedRisk(ETH);
        r.skew = newSkew;
        _propose(abi.encode(params.SET_RISK(), ETH, r));
        _skip(48 hours);
        med.set(2000e18);
        spot.set(2000e18 * (1e18 - gap) / 1e18);
        uint256 id = _pid(ETH, alice);
        assertTrue(_healthy(id), "healthy before the apply");
        Gov.execNotBy(stranger, address(params), 1);
        assertTrue(_healthy(id), "P1: not liquidatable in the applying block");
        vm.prank(dave);
        vm.expectRevert(LiquidatorCommon.Healthy.selector);
        liquidator.liquidate(id);
        _skip(params.RISK_GRACE() - 1);
        _refresh();
        assertTrue(_healthy(id), "P1: not liquidatable before RISK_GRACE");
        _skip(1);
        _refresh();
        assertFalse(_healthy(id), "after the week to repair, the new skew binds");
    }

    /// GLP-6 (was test_F7_maxLullLower_voidsRunningGrace: bitten 6 h early, 8,009.87 sIMD seized before the fix): a matured
    /// SET_MAX_LULL lowering applied by anyone never shortens a grace already running; it caps later marks.
    function test_GLP6_maxLullLowerKeepsTheRunningGrace() public {
        _adjust(alice, SIMD, 10_000e18, 20_000e18, 0.05e18);
        _adjust(dave, ETH, 200e18, 50_000e18, 0.05e18);
        bytes memory pl = abi.encode(params.SET_MAX_LULL(), uint64(0));
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), pl);
        _skip(48 hours);
        _refresh();
        simdFeed.set(3e18);
        Pricer.Quote memory q = pricer.quote(SIMD);
        assertEq(q.lull, 6 hours, "the grace promised at the mark");
        uint256 id = _pid(SIMD, alice);
        vm.prank(dave);
        liquidator.bark(id);
        Gov.execNotBy(stranger, address(params), 20);
        vm.prank(dave);
        vm.expectRevert(abi.encodeWithSelector(Liquidator.InGrace.selector, block.timestamp + 6 hours));
        liquidator.bite(id);
        _skip(6 hours);
        _refresh();
        vm.prank(dave);
        (, uint256 seized,) = liquidator.bite(id);
        assertGt(seized, 0, "bitten when the grace given at the mark ends");
        // a later mark gets the lowered cap: no grace
        simdFeed.set(5e18);
        vm.prank(dave);
        uint256 id2 = ledger.open(SIMD, 7, Adjust(int256(5_000e18), int256(10_000e18), 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        simdFeed.set(3e18);
        vm.prank(alice);
        liquidator.bark(id2);
        assertEq(pricer.quote(SIMD).lull, 0);
        vm.prank(alice);
        (, uint256 s2,) = liquidator.bite(id2);
        assertGt(s2, 0, "a mark after the lowering has the new cap");
    }

    /// GLP-6: the NHI schedule (a market signal, not a governance change) still shortens a running grace when NHI falls.
    function test_GLP6_nhiFallStillShortensTheGrace() public {
        _adjust(alice, SIMD, 10_000e18, 20_000e18, 0.05e18);
        _adjust(dave, ETH, 200e18, 50_000e18, 0.05e18);
        simdFeed.set(3e18);
        uint256 id = _pid(SIMD, alice);
        vm.prank(dave);
        liquidator.bark(id); // 6 h at NHI 0.98
        _skip(1 hours);
        _refresh();
        nhi.set(0.6e18); // lull 0 now
        simdFeed.set(3e18);
        vm.prank(dave);
        (, uint256 seized,) = liquidator.bite(id);
        assertGt(seized, 0);
    }

    /// GLP-2 house: a yieldFee raise applied by a stranger does not flip an open position with unharvested yield.
    function testFuzz_GLP2h_yieldFeeRaiseIsGraced(uint256 px) public {
        _adjust(alice, YLD, 100e18, 7_000e18, 0.05e18);
        ParametersBase.Risk memory r = params.storedRisk(YLD);
        r.yieldFee = 0.25e18;
        _propose(abi.encode(params.SET_RISK(), YLD, r));
        _skip(48 hours);
        yrate.set(1.2e18);
        yfeed.set(bound(px, 85e18, 110e18));
        uint256 id = _pid(YLD, alice);
        vm.assume(_healthy(id));
        Gov.execNotBy(stranger, address(params), 1);
        assertTrue(_healthy(id), "P1: the fee raise did not flip the position in the applying block");
        // anyone's harvest inside the grace settles the yield since the mark at the old fee (0)
        uint256 before = ledger.debtOf(id);
        uint256 credit = (uint256(100e18) * 0.2e18 / 1.2e18) * yfeed.value() / 1e18;
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.prank(stranger);
        ledger.harvest(YLD, ids);
        assertApproxEqAbs(before - ledger.debtOf(id), credit, 1e6, "harvest inside the grace charges the old fee");
    }

    /// GLP-3 house: SET_TARGET to 0 applied in front of a liquidation keeps the quoted size for the open position.
    function test_GLP3h_targetDropInFrontKeepsTheQuotedSize() public {
        _adjust(alice, ETH, 10e18, 10_000e18, 0.05e18);
        _adjust(dave, ETH, 200e18, 50_000e18, 0.05e18);
        _propose(abi.encode(params.SET_TARGET(), ETH, uint64(0)));
        _skip(48 hours);
        _refresh();
        med.set(1390e18);
        spot.set(1390e18);
        uint256 id = _pid(ETH, alice);
        uint256 snap = vm.snapshotState();
        vm.prank(dave);
        (uint256 r0,,,) = liquidator.liquidate(id, 0, type(uint256).max);
        vm.revertToState(snap);
        Gov.execNotBy(stranger, address(params), 22);
        snap = vm.snapshotState();
        vm.prank(dave);
        (uint256 r1,,,) = liquidator.liquidate(id, 0, r0);
        assertEq(r1, r0, "P1: the size the keeper quoted");
        vm.revertToState(snap);
        _skip(params.RISK_GRACE());
        _refresh();
        vm.prank(dave);
        vm.expectPartialRevert(LiquidatorCommon.RepaidTooHigh.selector);
        liquidator.liquidate(id, 0, r0); // a full close now: bounded by maxRepaid
        vm.prank(dave);
        (uint256 r2,,,) = liquidator.liquidate(id, 0, type(uint256).max);
        assertGt(r2, r0, "after the grace the type closes in full");
        assertEq(ledger.debtOf(id), 0, "a full close: the bound buffer is now 0");
    }
}

/// @notice Goal audit fixes, house: the edge premium (the split of an edge type's booked interest) changed by a stranger's
/// apply settles the interest since the last accrual at the old premium first; a cut raise in front of a keeper's bounded
/// liquidation reverts it.
contract GoalFixAHouseEdgeTest is HouseRig {
    function setUp() public {
        _setUpHouse();
    }

    function test_edgePremiumApplySettlesInterestAtTheOldPremium() public {
        _open(alice, SIMD, 10_000_000e18, 10_000_000e18, 0.1e18);
        ledger.accrue(SIMD);
        uint256 e0 = ledger.bookedEdge();
        uint256 t0 = ledger.bookedTreasury();
        bytes memory pl = abi.encode(params.SET_EDGE_PREMIUM(), uint64(0.4e18));
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), pl);
        _skip(8 days);
        Gov.execNotBy(stranger, address(params), 23);
        uint256 de = ledger.bookedEdge() - e0;
        uint256 dt = ledger.bookedTreasury() - t0;
        assertGt(de, 0);
        assertApproxEqRel(de * 4, dt, 1e15, "at the old premium (20%), not the new 40%");
    }

    function test_cutRaiseInFrontRevertsOnMinPaid() public {
        _open(bob, ETH, 1_000e18, 100_000e18, 0.05e18);
        uint256 id = _open(alice, ETH, 10e18, 10_000e18, 0.05e18);
        ParametersBase.Risk memory r = params.storedRisk(ETH);
        r.cut = 0.8e18;
        bytes memory pl = abi.encode(params.SET_RISK(), ETH, r);
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), pl);
        _skip(48 hours);
        ethFeed.set(1300e18);
        uint256 snap = vm.snapshotState();
        vm.prank(bob);
        (uint256 r0,,, uint256 paid0) = liquidator.liquidate(id, 0, type(uint256).max);
        vm.revertToState(snap);
        Gov.execNotBy(stranger, address(params), 1);
        vm.prank(bob);
        vm.expectPartialRevert(LiquidatorCommon.PaidTooLow.selector);
        liquidator.liquidate(id, paid0, r0);
    }
}
