// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IFeed} from "src/interfaces/IFeed.sol";
import {Adjust} from "src/interfaces/IPositions.sol";
import {ImdUSD} from "src/ImdUSD.sol";
import {SavingsVault} from "src/SavingsVault.sol";
import {ParametersCommon} from "src/common/ParametersCommon.sol";
import {ParametersActions} from "src/common/ParametersActions.sol";
import {LedgerCommon, ILedgerRisks} from "src/common/LedgerCommon.sol";
import {LedgerActions} from "src/common/LedgerActions.sol";
import {SettlementCommon} from "src/common/SettlementCommon.sol";
import {LiquidatorCommon} from "src/common/LiquidatorCommon.sol";
import {ParametersBase as CoreParametersBase} from "src/ParametersBase.sol";
import {ParametersBase as HouseParametersBase} from "src/house/ParametersBase.sol";
import {Backstop as HouseBackstop} from "src/house/backstop/Backstop.sol";
import {ILedgerCover, IBackstopOracle} from "src/house/backstop/IBackstop.sol";
import {PricerOracle as HousePricerOracle} from "src/house/backstop/PricerOracle.sol";
import {System as CoreSystem} from "../utils/System.sol";
import {System as HouseSystem} from "../house/utils/System.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {Gov} from "../utils/Gov.sol";

contract OneRate {
    uint256 public rate = 1e18;
    uint256 public constant highRate = 0; // no accepted high: marks follow the rate

    function set(uint256 r) external {
        rate = r;
    }
}

/// @notice ONE LEDGER (the structure pass): the properties every Ledger holds, written ONCE and run against a
/// core deployment and a house deployment (the two contracts at the end of this file). Two goal audits found fixes that landed in
/// one copy and not the other (XRR-1: new debt under a raised floor; LRH-1: interest split at a share it was not earned under).
/// The copies are gone; this suite is what a future override has to keep. A property here may only speak of what both sides do:
/// where they differ (who pays a loss, how interest is accounted for) the side's hook answers.
abstract contract OneLedgerProps is Test {
    bytes32 internal constant ETH = "ETH"; // plain, partial liquidations (a target buffer)
    bytes32 internal constant YLD = "YLD"; // harvested yield, two price legs
    bytes32 internal constant SPL = "SPL"; // the type whose interest is split (core: savers; house: the edge sleeve)

    MockERC20 internal eth;
    MockERC20 internal yld;
    MockERC20 internal spl;
    MockFeed internal ethFeed;
    MockFeed internal median;
    MockFeed internal spot;
    MockFeed internal splFeed;
    OneRate internal yRate;

    LedgerActions internal led;
    LiquidatorCommon internal liq;
    ParametersActions internal par;
    ImdUSD internal coin;

    address internal ann = makeAddr("one.ann");
    address internal ben = makeAddr("one.ben");
    address internal rich = makeAddr("one.rich"); // a huge position: where payers' imdUSD comes from
    address internal nobody = makeAddr("one.nobody");

    // ---------------------------------------------------------------- what each side answers

    /// Deploy the system with the three types, the split, ETH's target buffer and a capped chain; sealed.
    function _deploySide() internal virtual;
    /// Queue a SET_RISK that changes only the shared fields.
    function _queueRisk(bytes32 ilk, ParametersCommon.RiskCore memory r) internal virtual;
    /// Queue a change of SPL's interest split. The share it moves is `_splitShare`.
    function _queueSplit() internal virtual returns (uint256 kind);
    function _splitShare() internal view virtual returns (uint256);
    /// Both sides of the books, after accruing every type (supply on the core, hub outstanding on the house).
    function _books() internal view virtual returns (uint256 ledgerSide, uint256 supplySide);
    /// Pay a loss the side still holds, from `rich`.
    function _payLoss() internal virtual;
    /// The stored Risk of a type, ABI-encoded as the side's own record.
    function _riskWords(bytes32 ilk) internal view virtual returns (bytes memory);

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        eth = new MockERC20("ETH", 18);
        yld = new MockERC20("YLD", 18);
        spl = new MockERC20("SPL", 18);
        ethFeed = new MockFeed(2000e18);
        median = new MockFeed(110e18);
        spot = new MockFeed(110e18);
        splFeed = new MockFeed(10e18);
        MockFeed[4] memory fs = [ethFeed, median, spot, splFeed];
        for (uint256 i; i < 4; ++i) fs[i].setMaxAge(3650 days);
        yRate = new OneRate();
        _deploySide();
        address[4] memory us = [ann, ben, rich, nobody];
        for (uint256 i; i < 4; ++i) {
            eth.mint(us[i], 1_000_000e18);
            yld.mint(us[i], 1_000_000e18);
            spl.mint(us[i], 10_000_000e18);
            vm.startPrank(us[i]);
            eth.approve(address(led), type(uint256).max);
            yld.approve(address(led), type(uint256).max);
            spl.approve(address(led), type(uint256).max);
            coin.approve(address(led), type(uint256).max);
            vm.stopPrank();
        }
        _open(rich, ETH, 200_000e18, 5_000_000e18, 0.05e18);
        _open(rich, SPL, 2_000_000e18, 5_000_000e18, 0.05e18);
        _wait(3 hours); // the supply stands (the core's brake reads it two hour buckets back)
    }

    // ---------------------------------------------------------------- helpers

    function _side() internal pure returns (ParametersCommon.RiskCore memory) {
        return ParametersCommon.RiskCore({
            mat: 1.4e18, chop: 0.1e18, cut: 0.5e18, chip: 0.1e18, rateFloor: 0.01e18, yieldFee: 0, skew: 0.05e18, pegFloor: 0,
            line: 30_000_000e18, dust: 100e18, redeemFloor: 0.005e18, redeemDivisor: 2
        });
    }

    function _wait(uint256 dt) internal {
        vm.warp(vm.getBlockTimestamp() + dt);
        ethFeed.set(ethFeed.value());
        median.set(median.value());
        spot.set(spot.value());
        splFeed.set(splFeed.value());
    }

    function _a(int256 dc, int256 dd, uint64 rate) internal pure returns (Adjust memory) {
        return Adjust(dc, dd, rate, 0, 0, false, type(uint256).max, address(0));
    }

    function _open(address u, bytes32 ilk, uint256 c, uint256 d, uint64 rate) internal returns (uint256) {
        vm.prank(u);
        return led.open(ilk, 0, _a(int256(c), int256(d), rate));
    }

    /// A call as `u`: whether it landed, and the error it reverted with.
    function _try(address u, bytes memory data) internal returns (bool ok, bytes4 err) {
        bytes memory ret;
        vm.prank(u);
        (ok, ret) = address(led).call(data);
        if (!ok && ret.length >= 4) err = bytes4(ret);
    }

    function _borrow(uint256 id, uint256 amount) internal pure returns (bytes memory) {
        return abi.encodeCall(LedgerActions.adjust, (id, _a(0, int256(amount), 0)));
    }

    function _risk(bytes32 ilk) internal view returns (ParametersCommon.RiskCore memory) {
        return ILedgerRisks(address(par)).storedRisk(ilk);
    }

    function _land(uint256 kind) internal {
        _wait(48 hours);
        Gov.execNotBy(nobody, address(par), kind); // nobody but the Safe lands it
    }

    function _badDebt() internal view returns (uint256 sum) {
        bytes32[3] memory t = [ETH, YLD, SPL];
        for (uint256 i; i < 3; ++i) {
            (,,,, uint128 b) = led.ilkState(t[i]);
            sum += b;
        }
    }

    function _checkBooks() internal {
        bytes32[3] memory t = [ETH, YLD, SPL];
        for (uint256 i; i < 3; ++i) led.accrue(t[i]);
        (uint256 a, uint256 b) = _books();
        assertEq(a, b, "the books: debt + bad debt + reserve-backed on one side, what was issued on the other");
        assertEq(led.totalBadDebt(), _badDebt(), "total bad debt is the types' sum");
    }

    // ================================================================ XRR-1: the floor

    /// PROPERTY: no route issues debt at a rate below the floor in force; a position nobody touches keeps its own.
    function testFuzz_newDebtIsNeverUnderTheFloor(uint64 rate0, uint64 floor, uint256 amount, uint256 late) public {
        rate0 = uint64(bound(rate0, 0.01e18, 0.4e18));
        floor = uint64(bound(floor, 0.01e18, 0.4e18));
        amount = bound(amount, 1e18, 100_000e18);
        uint256 id = _open(ann, ETH, 500e18, 10_000e18, rate0);
        uint256 cold = _open(ben, ETH, 500e18, 10_000e18, rate0);
        ParametersCommon.RiskCore memory r = _risk(ETH);
        r.rateFloor = floor;
        _queueRisk(ETH, r);
        _land(1);
        _wait(bound(late, 0, 30 days));
        (bool ok,) = _try(ann, _borrow(id, amount));
        assertTrue(ok, "the borrow lands");
        assertEq(led.position(id).rate, rate0 > floor ? rate0 : floor, "moved exactly to the floor, never above it");
        assertEq(led.position(cold).rate, rate0, "an untouched position keeps its rate");
        if (floor > 0.01e18) {
            // the routes that CHOOSE a rate refuse one below the floor: a rate change, a first open, a reopen
            (bool r1, bytes4 e1) = _try(ben, abi.encodeCall(LedgerActions.setRate, (cold, floor - 1, 0, 0)));
            (bool r2, bytes4 e2) =
                _try(nobody, abi.encodeCall(LedgerActions.open, (ETH, 7, _a(int256(100e18), int256(1_000e18), floor - 1))));
            assertTrue(!r1 && !r2, "a rate under the floor landed");
            assertEq(e1, LedgerCommon.RateOutOfRange.selector);
            assertEq(e2, LedgerCommon.RateOutOfRange.selector);
            coinTo(ben, 20_000e18);
            vm.prank(ben);
            led.adjust(cold, _a(0, -type(int256).max, 0));
            (bool r3, bytes4 e3) =
                _try(ben, abi.encodeCall(LedgerActions.adjust, (cold, _a(0, int256(1_000e18), floor - 1))));
            assertTrue(!r3, "a reopen under the floor landed");
            assertEq(e3, LedgerCommon.RateOutOfRange.selector);
        }
        _checkBooks();
    }

    function coinTo(address to, uint256 amount) internal {
        vm.prank(rich);
        coin.transfer(to, amount);
    }

    // ================================================================ LRH-1: the split

    /// PROPERTY: a governed change of an interest split moves only interest accrued after it: whoever accrues first, or if nobody
    /// does, the split of what was already earned is the same.
    function testFuzz_aSplitChangeMovesOnlyLaterInterest(uint256 dt, uint256 after_) public {
        dt = bound(dt, 1, 7 days - 1); // the Timelock drops a change 7 days after its ETA
        after_ = bound(after_, 0, 30 days);
        led.accrue(SPL);
        uint256 kind = _queueSplit();
        _wait(48 hours + dt);
        uint256 snap = vm.snapshotState();
        led.accrue(SPL); // somebody settles it first
        Gov.execNotBy(nobody, address(par), kind);
        _wait(after_);
        led.accrue(SPL);
        uint256 settled = _splitShare();
        vm.revertToState(snap);
        uint256 before = _splitShare();
        Gov.execNotBy(nobody, address(par), kind); // nobody does
        _wait(after_);
        led.accrue(SPL);
        assertEq(_splitShare(), settled, "the change repriced interest already earned");
        assertGt(settled, before, "the share earned something (reach)");
        _checkBooks();
    }

    // ================================================================ GLP-1/2 + D1: governed changes and open positions

    /// PROPERTY: between a governed risk change landing and the end of its grace, nobody's act on an UNTOUCHED healthy position
    /// makes it liquidatable: not the change alone, not a stranger's harvest, top-up or repayment after it.
    function testFuzz_noStrangerFlipsAHealthyPositionInTheGrace(
        uint64 skew, uint64 mat, uint64 fee, uint256 gap, uint256 grown, uint256 debt, uint8 route
    ) public {
        debt = bound(debt, 5_000e18, 7_800e18);
        uint256 id = _open(ann, YLD, 100e18, debt, 0.05e18);
        ParametersCommon.RiskCore memory r = _risk(YLD);
        r.skew = uint64(bound(skew, 0.005e18, 0.25e18));
        r.mat = uint64(bound(mat, 1.2e18, 2.5e18));
        r.yieldFee = uint64(bound(fee, 0, 0.25e18));
        _queueRisk(YLD, r);
        _wait(48 hours);
        yRate.set(bound(grown, 1e18, 1.3e18));
        median.set(100e18);
        spot.set(100e18 - bound(gap, 0, 24e18));
        (bool before,) = led.healthy(id);
        uint256 snap = vm.snapshotState();
        _strangerActs(id, route);
        (bool quiet,) = led.healthy(id); // the same act without the change
        vm.revertToState(snap);
        Gov.execNotBy(nobody, address(par), 1);
        _strangerActs(id, route);
        (bool after_,) = led.healthy(id);
        if (before && quiet) assertTrue(after_, "a governed change reached an open position inside its grace");
        _checkBooks();
    }

    function _strangerActs(uint256 id, uint8 route) internal {
        route = route % 4;
        if (route == 1) {
            uint256[] memory ids = new uint256[](1);
            ids[0] = id;
            vm.prank(nobody);
            led.harvest(YLD, ids);
        } else if (route == 2) {
            vm.prank(nobody);
            led.addFor(id, 1, false);
        } else if (route == 3) {
            coinTo(nobody, 1e18);
            vm.prank(nobody);
            led.repayFor(id, 1);
        }
    }

    /// PROPERTY (harvest): what a harvest pays the debt with is never more than the yield is worth at the price it is taken at, the
    /// collateral keeps at least its worth before the yield, and liquidation health reads the same with it pending or landed.
    function testFuzz_aHarvestLandsWhereLiquidationReadIt(uint256 grown, uint256 debt) public {
        debt = bound(debt, 1_000e18, 7_800e18);
        uint256 id = _open(ann, YLD, 100e18, debt, 0.05e18);
        yRate.set(bound(grown, 1e18, 1.5e18));
        uint256 g = yRate.rate();
        uint256 need = led.liquidationNeed(id, 60e18);
        (bool ok,) = led.healthy(id);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        LedgerCommon.Position memory p0 = led.position(id);
        vm.prank(nobody);
        led.harvest(YLD, ids);
        LedgerCommon.Position memory p1 = led.position(id);
        (bool ok2,) = led.healthy(id);
        assertEq(ok2, ok, "health moved by the harvest it already counted");
        assertEq(led.liquidationNeed(id, 60e18), need, "the liquidation it already counted");
        assertGe(uint256(p1.collateral) * g + 1e18, uint256(p0.collateral) * 1e18, "took more than the yield");
        assertLe(p0.debt - p1.debt, (uint256(p0.collateral - p1.collateral) * 110e18) / 1e18 + 1, "paid more than it took");
        _checkBooks();
    }

    // ================================================================ liquidation

    /// PROPERTY: a liquidation closes exactly the debt it quoted, at most the collateral, moves the books together and honours the
    /// payer's bounds; a healthy position is never liquidated; what it could not repay is bad debt or already paid for.
    function testFuzz_aLiquidationClosesWhatItQuoted(uint256 debt, uint256 price) public {
        debt = bound(debt, 1_000e18, 400_000e18);
        price = bound(price, 500e18, 2_000e18);
        uint256 id = _open(ann, ETH, 300e18, debt, 0.05e18);
        coinTo(ben, 1_000_000e18);
        ethFeed.set(price);
        (bool healthy,) = led.healthy(id);
        uint256 owed = led.debtOf(id);
        if (healthy) {
            vm.prank(ben);
            vm.expectRevert(LiquidatorCommon.Healthy.selector);
            liq.liquidate(id, 0, type(uint256).max);
            return;
        }
        uint256 need = led.liquidationNeed(id, price);
        uint256 snap = vm.snapshotState();
        vm.prank(ben);
        (uint256 repaid, uint256 seized, uint256 bad, uint256 paid) = liq.liquidate(id, 0, type(uint256).max);
        assertEq(repaid + bad, need, "closed another debt than it quoted");
        assertEq(owed - led.debtOf(id), need, "the position owes what was not closed");
        assertLe(seized, 300e18);
        assertEq(led.position(id).collateral, 300e18 - seized);
        if (bad != 0) assertEq(seized, 300e18, "bad debt with collateral left");
        uint256 got = eth.balanceOf(ben) - 1_000_000e18; // ben marked it too: his chip on top of `paid`
        assertTrue(got >= paid && got <= seized, "the caller received what it was told, out of what was seized");
        _checkBooks();
        vm.revertToState(snap);
        // the caller's bounds (GLP-3)
        vm.startPrank(ben);
        vm.expectRevert(abi.encodeWithSelector(LiquidatorCommon.PaidTooLow.selector, paid, paid + 1));
        liq.liquidate(id, paid + 1, type(uint256).max);
        if (repaid != 0) {
            vm.expectRevert(abi.encodeWithSelector(LiquidatorCommon.RepaidTooHigh.selector, repaid, repaid - 1));
            liq.liquidate(id, 0, repaid - 1);
        }
        liq.liquidate(id, paid, repaid);
        vm.stopPrank();
    }

    /// PROPERTY: a loss nothing has paid for stops new debt on every route that adds it (a borrow on any type, a charged rate
    /// change), and stops nothing else; paying for it lets new debt through again.
    function testFuzz_anUnpaidLossStopsNewDebtUntilItIsPaid(uint256 price) public {
        price = bound(price, 600e18, 900e18);
        uint256 id = _open(ann, ETH, 300e18, 400_000e18, 0.05e18);
        uint256 other = _open(ben, YLD, 1_000e18, 10_000e18, 0.05e18);
        vm.prank(ben);
        led.setRate(other, 0.06e18, 0, 0); // starts ben's cooldown: the next change is charged
        _wait(3 hours);
        ethFeed.set(price);
        vm.prank(rich);
        liq.liquidate(id, 0, type(uint256).max);
        bytes memory change = abi.encodeCall(LedgerActions.setRate, (other, 0.07e18, 0, 0));
        (bool a, bytes4 e) = _try(ben, _borrow(other, 100e18));
        (bool b, bytes4 f) = _try(ben, change);
        assertTrue(!a && !b, "new debt over an unpaid loss");
        assertEq(e, LedgerCommon.Braked.selector);
        assertEq(f, LedgerCommon.Braked.selector);
        // everything else lands
        vm.startPrank(ben);
        led.adjust(other, _a(int256(1e18), 0, 0));
        led.adjust(other, _a(0, -int256(100e18), 0));
        led.adjust(other, _a(-int256(1e18), 0, 0));
        vm.stopPrank();
        _checkBooks();
        _payLoss();
        (a,) = _try(ben, _borrow(other, 100e18));
        (b,) = _try(ben, change);
        assertTrue(a && b, "still braked after the loss was paid");
        _checkBooks();
    }

    // ================================================================ rate changes

    /// PROPERTY: a rate change inside the cooldown adds exactly 7 days of interest at the OLD rate, only the owner may pay it, and
    /// a same-rate call restarts nothing; after the cooldown it is free.
    function testFuzz_aRateChangeCostsTheSameOnBothSides(uint64 r1, uint64 r2, uint256 dt) public {
        r1 = uint64(bound(r1, 0.011e18, 0.5e18));
        r2 = uint64(bound(r2, 0.01e18, 0.5e18));
        uint256 id = _open(ann, ETH, 500e18, 50_000e18, 0.05e18);
        vm.assume(r1 != 0.05e18 && r2 != r1);
        _wait(8 days); // the open's own cooldown is over: the first change is free
        uint256 d0 = led.debtOf(id);
        vm.prank(ann);
        led.setRate(id, r1, 0, 0);
        assertEq(led.debtOf(id), d0, "a change outside the cooldown is free");
        uint40 since = led.position(id).lastRateChange;
        dt = bound(dt, 1, 14 days);
        _wait(dt);
        vm.prank(ann);
        led.setRate(id, r1, 0, 0); // the same rate
        assertEq(led.position(id).lastRateChange, since, "a same-rate call restarted the cooldown");
        uint256 d1 = led.debtOf(id);
        vm.prank(nobody);
        (bool ok,) = address(led).call(abi.encodeCall(LedgerActions.setRate, (id, r2, 0, 0)));
        assertFalse(ok, "a stranger changed the rate");
        vm.prank(ann);
        led.setRate(id, r2, 0, 0);
        uint256 premium = dt < 7 days ? _ceil(d1 * (uint256(r1) * 7 days), 365 days * 1e18) : 0;
        assertEq(led.debtOf(id), d1 + premium, "the premium is 7 days at the old rate");
        _checkBooks();
    }

    function _ceil(uint256 x, uint256 y) internal pure returns (uint256) {
        return x == 0 ? 0 : (x - 1) / y + 1;
    }

    // ================================================================ the lines

    /// PROPERTY: the chain's line bounds the sum of every type's debt on every route that adds debt.
    function test_theChainLineBoundsEveryRoute() public {
        uint256 id = _open(ann, ETH, 500e18, 100_000e18, 0.05e18);
        vm.prank(ann);
        led.setRate(id, 0.06e18, 0, 0);
        Gov.q(address(par), abi.encode(par.SET_CHAIN_LINE(), uint256(10_000_000e18)));
        _wait(47 hours);
        _wait(1 hours);
        Gov.exec(address(par));
        (bool a, bytes4 e) = _try(ann, _borrow(id, 1e18));
        (bool b, bytes4 f) = _try(ann, abi.encodeCall(LedgerActions.setRate, (id, 0.07e18, 0, 0)));
        assertTrue(!a && !b, "debt past the chain's line");
        assertEq(e, LedgerCommon.ChainLineExceeded.selector);
        assertEq(f, LedgerCommon.ChainLineExceeded.selector);
        vm.prank(ann);
        led.adjust(id, _a(0, -int256(1_000e18), 0)); // a repayment is never held
    }

    /// PROPERTY: the settlement module serves its Ledger only.
    function test_theModuleRefusesADirectCall() public {
        SettlementCommon m = SettlementCommon(led.settlement());
        vm.expectRevert(SettlementCommon.DirectCall.selector);
        m.setRate(1, 0.05e18, 0, 0);
    }

    /// PROPERTY: the side's Risk record starts with the fields the shared rules read (`RiskCore`), in their order.
    function test_theRiskRecordStartsWithTheSharedFields() public view {
        bytes memory words = _riskWords(ETH);
        ParametersCommon.RiskCore memory r = abi.decode(words, (ParametersCommon.RiskCore));
        assertEq(keccak256(abi.encode(r)), keccak256(abi.encode(_side())), "decoded");
        assertEq(keccak256(abi.encode(_risk(ETH))), keccak256(abi.encode(_side())), "read by the Ledger");
    }

    // ================================================================ any order

    /// PROPERTY: after any run of acts the books balance on both sides.
    function testFuzz_theBooksBalanceAfterAnyRun(uint256[10] memory seeds) public {
        uint256 a = _open(ann, ETH, 500e18, 100_000e18, 0.05e18);
        uint256 b = _open(ben, YLD, 500e18, 10_000e18, 0.08e18);
        coinTo(ann, 100_000e18);
        coinTo(ben, 100_000e18);
        coinTo(nobody, 1_000_000e18);
        uint256 landed;
        for (uint256 i; i < seeds.length; ++i) {
            uint256 s = seeds[i];
            uint256 x = (s >> 16) % 20_000e18 + 1;
            (address u, uint256 id) = s & 256 == 0 ? (ann, a) : (ben, b);
            uint256 act = s % 9;
            bool ok;
            if (act == 0) (ok,) = _try(u, _borrow(id, x));
            else if (act == 1) (ok,) = _try(u, abi.encodeCall(LedgerActions.adjust, (id, _a(0, -int256(x), 0))));
            else if (act == 2) (ok,) = _try(u, abi.encodeCall(LedgerActions.adjust, (id, _a(int256(x % 10e18), 0, 0))));
            else if (act == 3) (ok,) = _try(u, abi.encodeCall(LedgerActions.adjust, (id, _a(-int256(x % 50e18), 0, 0))));
            else if (act == 4) (ok,) = _try(u, abi.encodeCall(LedgerActions.setRate, (id, uint64(0.01e18 + x % 0.4e18), 0, 0)));
            else if (act == 5) {
                yRate.set(yRate.rate() + x % 0.01e18);
                _strangerActs(b, 1);
            } else if (act == 6) {
                _wait(x % 20 days);
            } else if (act == 7) {
                ethFeed.set(400e18 + x % 1_600e18);
                median.set(20e18 + x % 90e18);
                spot.set(median.value());
            } else {
                vm.prank(nobody);
                (ok,) = address(liq).call(abi.encodeWithSignature("liquidate(uint256)", id));
            }
            if (ok) ++landed;
        }
        _checkBooks();
    }
}

/// @notice The core.
contract OneLedgerCoreTest is OneLedgerProps, CoreSystem {
    SavingsVault internal vault;

    function _rec(ParametersCommon.RiskCore memory r) internal pure returns (CoreParametersBase.Risk memory) {
        return CoreParametersBase.Risk(
            r.mat, r.chop, r.cut, r.chip, r.rateFloor, r.yieldFee, r.skew, r.pegFloor, r.line, r.dust, r.redeemFloor, r.redeemDivisor
        );
    }

    function _deploySide() internal override {
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        (led, liq, par, coin) = (ledger, liquidator, params, usd);
        ParametersCommon.RiskCore memory y = _side();
        y.yieldFee = 0.1e18;
        _addIlk(ETH, address(eth), ethFeed, ethFeed, address(0), address(0), true, _rec(_side()));
        _addIlk(YLD, address(yld), median, spot, address(yRate), address(0), true, _rec(y));
        _addIlk(SPL, address(spl), splFeed, splFeed, address(0), address(0), true, _rec(_side()));
        params.setGenesisTarget(ETH, 0.2e18);
        params.setGenesisChainLine(50_000_000e18);
        vault = new SavingsVault(IERC20(address(usd)));
        params.setGenesisSavings(address(vault), 0.3e18);
        params.seal();
    }

    function setUp() public override {
        super.setUp();
        vm.startPrank(rich);
        usd.approve(address(vault), type(uint256).max);
        vault.deposit(6_000_000e18, rich); // over half of the supply is saved: the share itself binds
        vm.stopPrank();
        _wait(3 hours);
    }

    function _queueRisk(bytes32 ilk, ParametersCommon.RiskCore memory r) internal override {
        Gov.q(address(params), abi.encode(params.SET_RISK(), ilk, _rec(r)));
    }

    function _queueSplit() internal override returns (uint256) {
        Gov.q(address(params), abi.encode(params.SET_SAVINGS_SHARE(), uint64(0.2e18)));
        return params.SET_SAVINGS_SHARE();
    }

    function _splitShare() internal view override returns (uint256) {
        return usd.balanceOf(address(vault));
    }

    function _books() internal view override returns (uint256, uint256) {
        bytes32[3] memory t = [ETH, YLD, SPL];
        uint256 sum = ledger.reserveBacked() + _hubUsed();
        for (uint256 i; i < 3; ++i) {
            (uint128 d,,,, uint128 b) = ledger.ilkState(t[i]);
            sum += uint256(d) + b;
        }
        return (sum, usd.totalSupply());
    }

    function _payLoss() internal override {
        uint256 bad = ledger.totalBadDebt();
        vm.prank(rich);
        ledger.cover(ETH, bad);
    }

    function _riskWords(bytes32 ilk) internal view override returns (bytes memory) {
        return abi.encode(params.storedRisk(ilk));
    }
}

/// @notice The IMD house.
contract OneLedgerHouseTest is OneLedgerProps, HouseSystem {
    HouseBackstop internal sleeve;

    function _rec(ParametersCommon.RiskCore memory r) internal pure returns (HouseParametersBase.Risk memory) {
        return HouseParametersBase.Risk(
            r.mat, r.chop, r.cut, r.chip, r.rateFloor, r.yieldFee, r.skew, r.pegFloor, r.line, r.dust, r.redeemFloor, r.redeemDivisor, 0
        );
    }

    function _deploySide() internal override {
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        (led, liq, par, coin) = (ledger, liquidator, params, usd);
        ParametersCommon.RiskCore memory y = _side();
        y.yieldFee = 0.1e18;
        IFeed none = IFeed(address(0));
        _addIlk(ETH, address(eth), ethFeed, ethFeed, none, address(0), address(0), false, _rec(_side()));
        _addIlk(YLD, address(yld), median, spot, none, address(yRate), address(0), false, _rec(y));
        _addIlk(SPL, address(spl), splFeed, splFeed, none, address(0), address(0), false, _rec(_side()));
        params.setGenesisTarget(ETH, 0.2e18);
        params.setGenesisChainLine(50_000_000e18);
        HousePricerOracle oracle = new HousePricerOracle(pricer, address(params));
        oracle.setIlk(address(spl), SPL);
        oracle.seal();
        sleeve = new HouseBackstop(
            IERC20(address(usd)), ILedgerCover(address(ledger)), IBackstopOracle(address(oracle)), true, "edge", "eBACK"
        );
        sleeve.wire(address(liquidator), address(params), address(0));
        sleeve.addIlk(SPL, address(spl), 50_000_000e18, type(uint128).max, 0);
        sleeve.seal();
        params.setGenesisBackstops(address(0), address(sleeve), 0.2e18);
        params.setGenesisEdgeIlk(SPL);
        params.seal();
    }

    function _queueRisk(bytes32 ilk, ParametersCommon.RiskCore memory r) internal override {
        Gov.q(address(params), abi.encode(params.SET_RISK(), ilk, _rec(r)));
    }

    function _queueSplit() internal override returns (uint256) {
        Gov.q(address(params), abi.encode(params.SET_EDGE_PREMIUM(), uint64(0.1e18)));
        return params.SET_EDGE_PREMIUM();
    }

    function _splitShare() internal view override returns (uint256) {
        return ledger.bookedEdge();
    }

    function _books() internal view override returns (uint256, uint256) {
        bytes32[3] memory t = [ETH, YLD, SPL];
        uint256 sum = ledger.reserveBacked();
        for (uint256 i; i < 3; ++i) {
            (uint128 d,,,, uint128 b) = ledger.ilkState(t[i]);
            sum += uint256(d) + b;
        }
        return (sum, _houseOutstanding() + ledger.bookedEdge() + ledger.bookedTreasury());
    }

    function _payLoss() internal override {
        (uint256 bad,) = hub.lossOf(address(ledger));
        vm.startPrank(rich);
        usd.approve(address(hub), bad);
        hub.cover(houseRow, bad);
        vm.stopPrank();
    }

    function _riskWords(bytes32 ilk) internal view override returns (bytes memory) {
        return abi.encode(params.storedRisk(ilk));
    }
}
