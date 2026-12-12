// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LiquidatorCommon} from "../../src/common/LiquidatorCommon.sol";
import {LedgerCommon} from "../../src/common/LedgerCommon.sol";
import {ParametersCommon} from "../../src/common/ParametersCommon.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {System} from "../utils/System.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {ParametersBase} from "../../src/ParametersBase.sol";
import {Liquidator} from "../../src/Liquidator.sol";
import {LedgerBase} from "../../src/LedgerBase.sol";
import {SavingsVault} from "../../src/SavingsVault.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {_pid} from "../utils/Pid.sol";
import {Gov} from "../utils/Gov.sol";
import {Timelock} from "../../src/gov/Timelock.sol";

contract GoalFixAYRate {
    uint256 public rate = 1e18;
    uint256 public constant highRate = 0; // no accepted high: marks follow the rate

    function set(uint256 r) external {
        rate = r;
    }
}

/// @notice Goal audit fixes (the grace rule), core: governed changes reaching live positions. The goal proofs of item
/// 0047 (gov-live-positions, GovLiveCore.t.sol: GLP-1 skew, GLP-2 yieldFee, GLP-3 cut/chip + SET_TARGET, GLP-7 rateFloor)
/// turned into regressions: each FAILED before the fix and passes on the fix.
/// PROPERTY: a matured governed change applied by ANY account at ANY moment never makes an open position liquidatable in the
/// applying block or before RISK_GRACE (every number a liquidation reads is in the versioned record, `Parameters.boundRisk`);
/// a liquidator's call executes as quoted or reverts (`liquidate(id, minPaid, maxRepaid)`).
contract GoalFixATest is System {
    bytes32 constant ETH = "ETH";
    bytes32 constant YLD = "YLD";
    bytes32 constant TGT = "TGT";
    MockERC20 weth;
    MockERC20 ytok;
    MockERC20 ttok;
    MockFeed med;
    MockFeed spot;
    MockFeed yfeed;
    MockFeed tfeed;
    GoalFixAYRate yrate;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address dave = makeAddr("dave");
    address stranger = makeAddr("stranger");
    mapping(uint256 => bool) internal _opened;

    function setUp() public {
        vm.warp(1_800_000_000);
        weth = new MockERC20("WETH", 18);
        ytok = new MockERC20("YLD", 18);
        ttok = new MockERC20("TGT", 18);
        med = new MockFeed(2000e18);
        spot = new MockFeed(2000e18);
        yfeed = new MockFeed(100e18);
        tfeed = new MockFeed(2000e18);
        yrate = new GoalFixAYRate();
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        _addIlk(ETH, address(weth), med, spot, address(0), address(0), true, _risk(1.4e18, 1_000_000e18));
        _addIlk(YLD, address(ytok), yfeed, yfeed, address(yrate), address(0), true, _risk(1.4e18, 1_000_000e18));
        _addIlk(TGT, address(ttok), tfeed, tfeed, address(0), address(0), true, _risk(1.4e18, 1_000_000e18));
        params.setGenesisTarget(TGT, 0.2e18);
        params.setGenesisChainLine(10_000_000e18);
        params.seal();
        for (uint256 i; i < 3; ++i) {
            address u = [alice, bob, dave][i];
            weth.mint(u, 1000e18);
            ytok.mint(u, 1000e18);
            ttok.mint(u, 1000e18);
            vm.startPrank(u);
            weth.approve(address(ledger), type(uint256).max);
            ytok.approve(address(ledger), type(uint256).max);
            ttok.approve(address(ledger), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _skip(uint256 dt) internal {
        vm.warp(vm.getBlockTimestamp() + dt);
    }

    function _refresh() internal {
        med.set(med.value());
        spot.set(spot.value());
        yfeed.set(yfeed.value());
        tfeed.set(tfeed.value());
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

    function _proposeSkew(bytes32 ilk, uint64 skew) internal {
        ParametersBase.Risk memory r = params.storedRisk(ilk);
        r.skew = skew;
        _propose(abi.encode(params.SET_RISK(), ilk, r));
    }

    function _healthy(uint256 id) internal view returns (bool ok) {
        (ok,) = ledger.healthy(id);
    }

    // ------------------------------------------------------------------ GLP-1: skew

    /// GLP-1 (was testFuzz_F1_skewRaise_noGrace, failed before the fix): a skew raise applied by a stranger while the legs stand
    /// apart past the old skew leaves every open position's health unchanged; it reaches them RISK_GRACE later, as mat does.
    function testFuzz_GLP1_skewRaiseIsGracedSevenDays(uint64 newSkew, uint256 gap) public {
        newSkew = uint64(bound(newSkew, 0.07e18, 0.25e18));
        gap = bound(gap, 0.065e18, newSkew - 0.002e18);
        _adjust(alice, ETH, 10e18, 13_500e18, 0.05e18); // 148% at mat 140%
        _proposeSkew(ETH, newSkew);
        _skip(48 hours);
        med.set(2000e18);
        spot.set(2000e18 * (1e18 - gap) / 1e18); // apart past the old skew: low = median
        uint256 id = _pid(ETH, alice);
        assertTrue(_healthy(id), "healthy before the apply");
        uint256 v = params.riskVersion(ETH);
        Gov.execNotBy(stranger, address(params), 1);
        assertEq(params.riskVersion(ETH), v + 1, "a skew change is a new risk version");
        assertEq(params.boundRisk(ETH, v).skew, 0.05e18, "the open position stays on the old skew");
        assertTrue(_healthy(id), "P1: not liquidatable in the applying block");
        assertTrue(pricer.quote(ETH).borrowable, "the borrow side takes the raise at once");
        _skip(params.RISK_GRACE() - 1);
        _refresh();
        assertTrue(_healthy(id), "P1: not liquidatable before RISK_GRACE");
        _skip(1);
        _refresh();
        assertEq(params.boundRisk(ETH, v).skew, newSkew, "bound once its bindAt passes");
        assertFalse(_healthy(id), "after the week to repair, the new skew binds");
    }

    /// GLP-1 (was test_F1_skewRaise_applyThenLiquidate_sameBlock: repaid 13,516.65 / seized 8.746 ETH before the fix): the keeper's
    /// applyPending + liquidate in one transaction reverts Healthy.
    function test_GLP1_applyThenLiquidateInTheSameBlockReverts() public {
        _adjust(alice, ETH, 10e18, 13_500e18, 0.05e18);
        _adjust(dave, ETH, 200e18, 50_000e18, 0.05e18);
        _proposeSkew(ETH, 0.25e18);
        _skip(48 hours);
        med.set(2000e18);
        spot.set(1700e18); // 15% apart
        uint256 id = _pid(ETH, alice);
        Gov.execNotBy(dave, address(params), 1);
        vm.startPrank(dave);
        vm.expectRevert(LiquidatorCommon.Healthy.selector);
        liquidator.liquidate(id);
        vm.stopPrank();
    }

    /// GLP-1: a position that takes on risk after the apply binds the raised skew (its own choice), at once.
    function test_GLP1_aBorrowAfterTheApplyBindsTheRaisedSkew() public {
        _adjust(alice, ETH, 10e18, 13_000e18, 0.05e18);
        _proposeSkew(ETH, 0.25e18);
        _skip(48 hours);
        _refresh();
        Gov.exec(address(params), 1);
        _adjust(alice, ETH, 0, 400e18, 0.05e18); // 13,400+: still healthy at 2000 / 2000
        uint256 id = _pid(ETH, alice);
        assertEq(ledger.position(id).version, params.riskVersion(ETH), "rebound to the newest");
        spot.set(1800e18); // 10% apart: agree under 25%, low = 1800
        assertFalse(_healthy(id), "the raised skew binds the position that borrowed under it");
    }

    /// GLP-1: a position liquidated inside the grace is priced at its BOUND skew too (the bite's price, not only its health):
    /// legs 5.6% apart, past the bound 5%, so the price is the median, not the spot the raised skew would let through.
    function test_GLP1_liquidationPricedAtTheBoundSkew() public {
        _adjust(alice, ETH, 10e18, 13_500e18, 0.05e18);
        _adjust(dave, ETH, 200e18, 50_000e18, 0.05e18);
        _proposeSkew(ETH, 0.25e18);
        _skip(48 hours);
        _refresh();
        Gov.exec(address(params), 1);
        med.set(1800e18);
        spot.set(1700e18);
        uint256 id = _pid(ETH, alice);
        uint256 debt = ledger.debtOf(id);
        vm.prank(dave);
        (uint256 repaid, uint256 seized,,) = liquidator.liquidate(id, 0, type(uint256).max);
        assertEq(repaid, debt);
        assertEq(seized, Math.mulDiv(Math.mulDiv(debt, 1e18, 1800e18), 1.1e18, 1e18, Math.Rounding.Ceil), "priced at the median");
    }

    /// GLP-1: a skew LOWER is kinder to every open position (low stays the median further) and binds at once.
    function test_GLP1_skewLowerBindsAtOnce() public {
        _adjust(alice, ETH, 10e18, 13_000e18, 0.05e18);
        uint256 v = params.riskVersion(ETH);
        _proposeSkew(ETH, 0.01e18);
        _skip(48 hours);
        _refresh();
        Gov.exec(address(params), 1);
        assertEq(params.boundRisk(ETH, v).skew, 0.01e18, "a kinder change binds old positions at once");
        spot.set(1880e18); // 6% apart: past both skews, low = median either way
        assertTrue(_healthy(_pid(ETH, alice)));
        spot.set(1960e18); // 2% apart: past the new skew (median), inside the old one (would read 1960)
        assertEq(pricer.liqQuote(ETH, v).low, 2000e18, "the kinder skew prices the liquidation at the median");
    }

    /// GLP-1 with a change that is kinder in one field and harsher in another (mat down, skew up): the whole record waits the
    /// grace (harsher in ANY field), so the skew raise is never pulled forward by the mat cut.
    function test_GLP1_mixedChangeWaitsTheGraceAsAWhole() public {
        _adjust(alice, ETH, 10e18, 13_500e18, 0.05e18);
        uint256 v = params.riskVersion(ETH);
        ParametersBase.Risk memory r = params.storedRisk(ETH);
        r.mat = 1.35e18;
        r.skew = 0.25e18;
        _propose(abi.encode(params.SET_RISK(), ETH, r));
        _skip(48 hours);
        med.set(2000e18);
        spot.set(1700e18);
        Gov.exec(address(params), 1);
        ParametersCommon.LiqRisk memory b = params.boundRisk(ETH, v);
        assertEq(b.skew, 0.05e18);
        assertEq(b.mat, 1.4e18);
        assertEq(params.boundRisk(ETH, v + 1).bindAt, block.timestamp + params.RISK_GRACE());
        assertTrue(_healthy(_pid(ETH, alice)));
    }

    // ------------------------------------------------------------------ GLP-2: yieldFee

    /// GLP-2 (was testFuzz_F3_yieldFee_retroactive, first counterexample price 92.946 before the fix): a yieldFee raise applied by
    /// a stranger does not flip an open position with unharvested yield; anyone's harvest inside the grace settles the yield
    /// earned before at the old fee.
    function testFuzz_GLP2_yieldFeeRaiseIsGraced(uint256 px) public {
        _adjust(alice, YLD, 100e18, 7_000e18, 0.05e18);
        ParametersBase.Risk memory r = params.storedRisk(YLD);
        r.yieldFee = 0.25e18;
        _propose(abi.encode(params.SET_RISK(), YLD, r));
        _skip(48 hours);
        yrate.set(1.2e18);
        yfeed.set(bound(px, 85e18, 110e18));
        uint256 id = _pid(YLD, alice);
        bool ok = _healthy(id);
        vm.assume(ok);
        Gov.execNotBy(stranger, address(params), 1);
        assertTrue(_healthy(id), "P1: the fee raise did not flip the position in the applying block");
        // the yield since the mark, at the old fee (0): the whole worth of the yield shares pays the debt
        uint256 before = ledger.debtOf(id);
        uint256 yieldShares = uint256(100e18) * 0.2e18 / 1.2e18;
        uint256 credit = yieldShares * yfeed.value() / 1e18;
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.prank(stranger);
        ledger.harvest(YLD, ids);
        assertApproxEqAbs(before - ledger.debtOf(id), credit, 1e6, "harvest inside the grace charges the old fee");
    }

    /// GLP-2: once the version binds (RISK_GRACE after the apply), the new fee charges the yield harvested from then on.
    function test_GLP2_newFeeAfterTheGrace() public {
        _adjust(alice, YLD, 100e18, 5_000e18, 0.05e18);
        ParametersBase.Risk memory r = params.storedRisk(YLD);
        r.yieldFee = 0.25e18;
        _propose(abi.encode(params.SET_RISK(), YLD, r));
        _skip(48 hours);
        _refresh();
        Gov.exec(address(params), 1);
        _skip(params.RISK_GRACE());
        _refresh();
        yrate.set(1.2e18);
        uint256 id = _pid(YLD, alice);
        uint256 before = ledger.debtOf(id);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        ledger.harvest(YLD, ids);
        uint256 yieldShares = uint256(100e18) * 0.2e18 / 1.2e18;
        assertApproxEqAbs(before - ledger.debtOf(id), yieldShares * 100 * 0.75e18 / 1e18, 1e6, "75% credited");
    }

    // ------------------------------------------------------------------ GLP-3: the liquidator's bounds, versioned size

    /// GLP-3a (was testFuzz_F2_cutRaise_guardPasses: quoted 8.0869 ETH, paid 7.9328 with minSeized passing before the fix): a cut
    /// raise applied in front of a keeper that bounds what it receives (`minPaid`) makes its call revert, never pay it less.
    function testFuzz_GLP3_cutRaiseInFrontRevertsOnMinPaid(uint64 newCut) public {
        newCut = uint64(bound(newCut, 0.55e18, 0.9e18));
        _adjust(alice, ETH, 10e18, 10_000e18, 0.05e18);
        _adjust(dave, ETH, 200e18, 50_000e18, 0.05e18);
        ParametersBase.Risk memory r = params.storedRisk(ETH);
        r.cut = newCut;
        _propose(abi.encode(params.SET_RISK(), ETH, r));
        _skip(48 hours);
        med.set(1300e18);
        spot.set(1300e18);
        uint256 id = _pid(ETH, alice);
        uint256 snap = vm.snapshotState();
        vm.prank(dave);
        (uint256 r0, uint256 s0,, uint256 paid0) = liquidator.liquidate(id, 0, type(uint256).max);
        vm.revertToState(snap);
        assertGt(paid0, 0);
        Gov.execNotBy(stranger, address(params), 1);
        uint256 snap2 = vm.snapshotState();
        vm.prank(dave);
        (, uint256 s1,, uint256 paid1) = liquidator.liquidate(id, 0, type(uint256).max);
        assertEq(s1, s0, "the borrower gives up the same collateral (chop is versioned)");
        assertLt(paid1, paid0, "unguarded, the payer is charged the change");
        vm.revertToState(snap2);
        vm.prank(dave);
        vm.expectPartialRevert(LiquidatorCommon.PaidTooLow.selector);
        liquidator.liquidate(id, paid0, r0);
    }

    /// GLP-3b (was test_F2_targetDrop_fullClose: quoted repay 4,239 / actual 10,012 before the fix): SET_TARGET to 0 applied in
    /// front of a liquidation leaves its size as quoted (the buffer is versioned); the full close reaches the position only
    /// after RISK_GRACE, and `maxRepaid` bounds the payer either way.
    function test_GLP3_targetDropInFrontKeepsTheQuotedSize() public {
        _adjust(alice, TGT, 10e18, 10_000e18, 0.05e18);
        _adjust(dave, ETH, 200e18, 50_000e18, 0.05e18);
        _propose(abi.encode(params.SET_TARGET(), TGT, uint64(0)));
        _skip(48 hours);
        _refresh();
        tfeed.set(1390e18);
        uint256 id = _pid(TGT, alice);
        uint256 snap = vm.snapshotState();
        vm.prank(dave);
        (uint256 r0, uint256 s0,,) = liquidator.liquidate(id, 0, type(uint256).max);
        vm.revertToState(snap);
        assertLt(r0, ledger.debtOf(id), "quoted: a partial");
        Gov.execNotBy(stranger, address(params), 22);
        snap = vm.snapshotState();
        vm.prank(dave);
        (uint256 r1, uint256 s1,,) = liquidator.liquidate(id, 0, r0);
        assertEq(r1, r0, "P1: the size the keeper quoted");
        assertEq(s1, s0);
        vm.revertToState(snap);
        _skip(params.RISK_GRACE());
        _refresh();
        tfeed.set(1390e18);
        vm.prank(dave);
        vm.expectPartialRevert(LiquidatorCommon.RepaidTooHigh.selector);
        liquidator.liquidate(id, 0, r0); // a full close now: bounded by maxRepaid
        vm.prank(dave);
        (uint256 r2,,,) = liquidator.liquidate(id, 0, type(uint256).max);
        assertGt(r2, r0, "after the grace the type closes in full");
        assertEq(ledger.debtOf(id), 0, "a full close: the bound buffer is now 0");
    }

    /// GLP-3: a target change that takes LESS (0 -> a buffer, or a smaller one) is kinder and binds at once; a dust raise is
    /// versioned (it decides partial vs full) and waits the grace.
    function test_GLP3_targetAndDustVersioning() public {
        uint256 v = params.riskVersion(TGT);
        assertEq(params.boundRisk(TGT, v).buffer, 0.2e18, "genesis buffer in the record");
        _propose(abi.encode(params.SET_TARGET(), TGT, uint64(0.1e18)));
        _skip(48 hours);
        Gov.exec(address(params), 22);
        assertEq(params.boundRisk(TGT, v).buffer, 0.1e18, "a smaller buffer takes less: at once");
        ParametersBase.Risk memory r = params.storedRisk(TGT);
        r.dust = 200e18;
        _propose(abi.encode(params.SET_RISK(), TGT, r));
        _skip(48 hours);
        Gov.exec(address(params), 1);
        assertEq(params.boundRisk(TGT, v).dust, 100e18, "a dust raise waits the grace");
        assertEq(params.boundRisk(TGT, v).buffer, 0.1e18);
        _skip(params.RISK_GRACE());
        assertEq(params.boundRisk(TGT, v).dust, 200e18);
    }

    // ------------------------------------------------------------------ GLP-7: rateFloor

    /// GLP-7 (was test_F4_rateFloor_topUpBelowFloor: 400,000 drawn at 1% under a 20% floor before the fix): new debt is never
    /// issued below the floor in force. A sub-floor position is moved to the floor when it borrows more; an untouched one keeps
    /// its rate (the floor reaches it only through its own next borrow).
    function test_GLP7_topUpMovesTheRateToTheFloor() public {
        _adjust(alice, ETH, 500e18, 10_000e18, 0.01e18);
        _adjust(bob, ETH, 500e18, 10_000e18, 0.01e18);
        ParametersBase.Risk memory r = params.storedRisk(ETH);
        r.rateFloor = 0.2e18;
        _propose(abi.encode(params.SET_RISK(), ETH, r));
        _skip(48 hours);
        _refresh();
        Gov.execNotBy(stranger, address(params), 1);
        assertEq(ledger.position(_pid(ETH, alice)).rate, 0.01e18, "the apply touches no position");
        Adjust memory a = Adjust(100e18, 10_000e18, 0.01e18, 0, 0, false, type(uint256).max, address(0));
        vm.prank(dave);
        vm.expectRevert(LedgerCommon.RateOutOfRange.selector);
        ledger.open(ETH, 0, a); // a newcomer under the floor is refused
        _adjust(alice, ETH, 0, 400_000e18, 0.01e18);
        assertEq(ledger.position(_pid(ETH, alice)).rate, 0.2e18, "P: the new debt is at the floor in force");
        assertEq(ledger.position(_pid(ETH, bob)).rate, 0.01e18, "untouched: keeps its rate");
        _adjust(bob, ETH, 0, -1_000e18, 0.01e18); // a repay is no borrow
        assertEq(ledger.position(_pid(ETH, bob)).rate, 0.01e18);
    }
}

/// @notice Goal audit fixes: a SET_SAVINGS_SHARE applied by anyone settles every type's interest at the share in force first,
/// so the applier cannot pick which side of the change the interest since the last accrual falls on.
contract GoalFixASavingsTest is System {
    bytes32 constant ETH = "ETH";
    MockERC20 weth;
    MockFeed feed;
    SavingsVault savings;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        vm.warp(1_800_000_000);
        weth = new MockERC20("WETH", 18);
        feed = new MockFeed(2000e18);
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        _addIlk(ETH, address(weth), feed, feed, address(0), address(0), true, _risk(1.4e18, 10_000_000e18));
        savings = new SavingsVault(IERC20(address(usd)));
        params.setGenesisSavings(address(savings), 0.1e18);
        params.seal();
        weth.mint(alice, 10_000e18);
        vm.prank(alice);
        weth.approve(address(ledger), type(uint256).max);
        vm.prank(alice);
        ledger.open(ETH, 0, Adjust(int256(5_000e18), int256(1_000_000e18), 0.1e18, 0, 0, false, type(uint256).max, address(0)));
        vm.prank(alice);
        usd.transfer(bob, 600_000e18);
        vm.startPrank(bob);
        usd.approve(address(savings), type(uint256).max);
        savings.deposit(600_000e18, bob); // uptake well above the share: savers get the full share
        vm.stopPrank();
    }

    function test_savingsShareApplySettlesInterestAtTheOldShareFirst() public {
        _skip(1 days);
        ledger.accrue(ETH);
        bytes memory pl = abi.encode(params.SET_SAVINGS_SHARE(), uint64(0.2e18));
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), pl);
        _skip(8 days); // interest accrues at 10% to savers for these 8 days (the Timelock window is 7 days past the ETA)
        uint256 s0 = usd.balanceOf(address(savings));
        uint256 t0 = usd.balanceOf(address(treasury));
        Gov.exec(address(params), 5);
        uint256 toSavers = usd.balanceOf(address(savings)) - s0;
        uint256 toTreasury = usd.balanceOf(address(treasury)) - t0;
        assertGt(toTreasury, 0, "the apply accrued first");
        assertApproxEqRel(toSavers * 9, toTreasury, 1e15, "at the old share (10%), not the new 20%");
        (,,, uint64 last,) = ledger.ilkState(ETH);
        assertEq(last, block.timestamp);
    }

    function _skip(uint256 dt) internal {
        vm.warp(vm.getBlockTimestamp() + dt);
        feed.set(feed.value());
    }
}
