// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {FixedBase} from "../utils/FixedBase.sol";
import {FixedLoans} from "../../src/spokes/FixedLoans.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {IMinterHub} from "../../src/hub/IMinterHub.sol";
import {Governed} from "../../src/Governed.sol";
import {MockStakedImd} from "../utils/MockStakedImd.sol";
import {Gov} from "../utils/Gov.sol";
import {Timelock} from "../../src/gov/Timelock.sol";

/// @notice Fixed loans: a named test per property P1-P12, the governance rules, and the two complete lists of the
/// contract's header (what issues debt, what reopens issuance).
contract FixedLoansTest is FixedBase {
    uint256 constant MAX = type(uint256).max;

    // ------------------------------------------------------------------ open

    function test_open_lendsThePriceLessTheFee_andSplitsTheFee() public {
        uint256 s = 100 * ONE;
        uint256 assets = simd.convertToAssets(s);
        uint256 debt = assets * PRICE / 1e18;
        uint256 fee = (debt * 100 + 9_999) / 10_000;
        (uint256 qd, uint256 qf, uint256 qo) = fl.quote(s);
        assertEq(qd, debt);
        assertEq(qf, fee);
        assertEq(qo, debt - fee);
        uint256 a0 = usd.balanceOf(alice);
        uint256 t0 = usd.balanceOf(treasury);
        vm.prank(alice);
        uint256 id = fl.open(s, debt - fee);
        assertEq(id, 1, "ids start at 1");
        assertEq(usd.balanceOf(alice) - a0, debt - fee);
        assertEq(hub.reserve(), fee / 2, "the hub's reserve share of the fee (down)");
        assertEq(hub.paidIn(1), fee / 2);
        assertEq(usd.balanceOf(treasury) - t0, fee - fee / 2);
        assertEq(usd.balanceOf(address(fl)), 0);
        FixedLoans.Loan memory l = fl.loan(id);
        assertEq(l.borrower, alice);
        assertEq(l.debt, debt);
        assertEq(l.shares, s);
        assertEq(l.expiry, block.timestamp + 14 days);
        assertEq(l.state, 1);
        assertEq(fl.assets(), debt);
        _toForfeit(id);
        fl.forfeit(id);
        assertEq(fl.assets(), debt, "a lot in sale: its claim at face value");
        assertEq(fl.saleDebt(), debt);
        _assertBooks();
    }

    function test_open_refusals() public {
        uint256 s = _sharesFor(100e18);
        (, , uint256 out) = fl.quote(s);
        vm.startPrank(alice);
        vm.expectRevert(FixedLoans.MinOut.selector);
        fl.open(s, out + 1);
        vm.expectRevert(FixedLoans.ZeroAmount.selector);
        fl.open(0, 0);
        uint256 small = _sharesFor(49e18);
        vm.expectRevert(FixedLoans.TooSmall.selector);
        fl.open(small, 0);
        vm.expectRevert(FixedLoans.BadConfig.selector);
        fl.open(uint256(type(uint128).max) + 1, 0);
        uint256 big = _sharesFor(1_001e18);
        vm.expectRevert(FixedLoans.OverAllowance.selector);
        fl.open(big, 0);
        vm.stopPrank();
        vm.prank(governor);
        hub.lowerCap(1, 99e18);
        vm.prank(alice);
        vm.expectRevert(FixedLoans.OverCap.selector);
        fl.open(s, 0);
    }

    function test_deploysUnableToLend() public {
        FixedLoans f =
            new FixedLoans(IMinterHub(address(hub)), IERC20(address(simd)), treasury, Gov.tl(governor), PRICE, _terms(), _limits());
        assertEq(f.affirmedAt(), 0);
        assertEq(f.available(), 0, "the bucket starts empty");
        assertEq(f.openRoom(), 0);
        uint256 s = _sharesFor(100e18);
        vm.startPrank(alice);
        simd.approve(address(f), MAX);
        vm.expectRevert(FixedLoans.PriceStale.selector);
        f.open(s, 0);
        vm.stopPrank();
        {
            bytes32 h_ = f.configHash();
            vm.prank(governor);
            f.affirm(h_);
        }
        vm.prank(alice);
        vm.expectRevert(FixedLoans.OverAllowance.selector);
        f.open(s, 0);
        _pass(1 days);
        assertEq(f.available(), DAILY);
        vm.prank(alice);
        vm.expectRevert(FixedLoans.OverCap.selector); // no hub row
        f.open(s, 0);
        assertEq(f.openRoom(), 0);
    }

    function test_constructorRefusesBadConfig() public {
        IMinterHub h = IMinterHub(address(hub));
        IERC20 c = IERC20(address(simd));
        FixedLoans.Terms memory t = _terms();
        FixedLoans.Limits memory x = _limits();
        vm.expectRevert(Governed.ZeroAddress.selector);
        new FixedLoans(IMinterHub(address(0)), c, treasury, Gov.tl(governor), PRICE, t, x);
        vm.expectRevert(Governed.ZeroAddress.selector);
        new FixedLoans(h, c, address(0), Gov.tl(governor), PRICE, t, x);
        vm.expectRevert(Governed.ZeroAddress.selector);
        new FixedLoans(h, c, treasury, address(0), PRICE, t, x); // no Timelock
        vm.expectRevert(FixedLoans.BadConfig.selector);
        new FixedLoans(h, IERC20(address(1234567)), treasury, Gov.tl(governor), PRICE, t, x);
        vm.expectRevert(FixedLoans.BadConfig.selector);
        new FixedLoans(h, c, treasury, Gov.tl(governor), 0, t, x);
        x.minDebt = 0;
        vm.expectRevert(FixedLoans.BadConfig.selector);
        new FixedLoans(h, c, treasury, Gov.tl(governor), PRICE, t, x);
        x = _limits();
        t.term = 91 days;
        vm.expectRevert(FixedLoans.BadConfig.selector);
        new FixedLoans(h, c, treasury, Gov.tl(governor), PRICE, t, x);
    }

    // ------------------------------------------------------------------ P1 repay is always open

    /// Every state governance and the hub can be put in, one at a time and then all together: a stranger's full repay of an
    /// open loan succeeds, mints nothing, and the borrower has all the shares in the same transaction.
    function test_P1_repayInEveryGovernanceAndHubState() public {
        uint256 snap = vm.snapshotState();
        for (uint256 k; k < 15; ++k) {
            uint256 lost = _forfeited(carol, 500e18); // another loan, in sale
            _affirm();
            uint256 id = _open(alice, 400e18);
            if (k == 14) {
                for (uint256 j; j < 14; ++j) _state(j, lost);
            } else {
                _state(k, lost);
            }
            uint256 s = fl.loan(id).shares;
            uint256 before = simd.balanceOf(alice);
            uint256 debt = fl.loan(id).debt;
            uint256 supply = usd.totalSupply();
            vm.prank(stranger);
            assertEq(fl.repay(id, MAX), s);
            assertEq(supply - usd.totalSupply(), debt, "burned, nothing minted");
            assertEq(simd.balanceOf(alice) - before, s, "the borrower has every share");
            assertEq(fl.loan(id).state, 3);
            _assertBooks();
            vm.revertToState(snap);
        }
    }

    function _state(uint256 k, uint256 lost) internal {
        vm.startPrank(governor);
        if (k == 0) fl.pause();
        if (k == 1) fl.lowerLendPrice(0);
        if (k == 2) fl.lowerDailyLimit(0);
        if (k == 3) fl.lowerSurgeLimit(0);
        if (k == 4) hub.freeze(1);
        if (k == 5) hub.lowerCap(1, 0);
        if (k == 6) hub.lowerTotalCap(0);
        if (k == 7) hub.lowerExoticCap(0);
        if (k == 8) hub.markLoss(1, 10_000e18);
        if (k == 9) Gov.tlOf(address(fl)).queue(address(fl), abi.encode(uint8(2), _terms()));
        vm.stopPrank();
        if (k == 10) _pass(15 days); // stale affirm, past expiry and grace, not forfeited
        if (k == 11) {
            _pass(30 days);
            fl.close(lost); // a standing loss at the hub
            assertGt(_row().bad, 0);
        }
        if (k == 12) {
            vm.prank(bob);
            imd.transfer(address(simd), 1_000e18); // a donation moves the rate
        }
        if (k == 13) {
            vm.startPrank(stranger); // the hold stamped on the spoke this block
            simd.deposit(1e18, stranger);
            simd.transfer(address(fl), 1);
            vm.stopPrank();
            vm.prank(address(fl));
            simd.transfer(stranger, 1); // (books: give the dust back, the stamp stays)
            assertEq(simd.lastDepositBlock(address(fl)), vm.getBlockNumber());
        }
    }

    function test_P1_dustRepayInFrontCannotBlockAFullRepay() public {
        uint256 id = _open(alice, 400e18);
        uint256 debt = fl.loan(id).debt;
        vm.prank(stranger);
        vm.expectRevert(FixedLoans.NotBorrower.selector); // wave-6 swarm J1: only the borrower repays in part
        fl.repay(id, 1); // front-runs alice's repay(id, debt)
        vm.prank(alice);
        fl.repay(id, debt);
        assertEq(fl.loan(id).state, 3);
        _assertBooks();
    }

    function test_P1_repayWorksLongAfterExpiry_untilForfeitOnly() public {
        uint256 id = _open(alice, 400e18);
        uint256 id2 = _open(alice, 400e18);
        _pass(400 days);
        vm.prank(bob);
        fl.repay(id, MAX);
        fl.forfeit(id2);
        vm.prank(alice);
        vm.expectRevert(FixedLoans.NotOpen.selector);
        fl.repay(id2, MAX);
        _assertBooks();
    }

    // ------------------------------------------------------------------ P2 no early taking

    function test_P2_nobodyCanTouchAnOpenLoanBeforeExpiryPlusGrace() public {
        uint256 id = _open(alice, 400e18);
        bytes32 h0 = keccak256(abi.encode(fl.loan(id)));
        address[4] memory who = [governor, treasury, stranger, address(hub)];
        _pass(14 days + 24 hours); // expiry + grace exactly: still not
        for (uint256 i; i < 4; ++i) {
            vm.startPrank(who[i]);
            vm.expectRevert(FixedLoans.NotExpired.selector);
            fl.forfeit(id);
            vm.expectRevert(FixedLoans.NotInSale.selector);
            fl.take(id, 1, MAX);
            vm.expectRevert(FixedLoans.NotInSale.selector);
            fl.close(id);
            vm.expectRevert(FixedLoans.PriceStale.selector);
            fl.extend(id, MAX);
            vm.stopPrank();
        }
        assertEq(keccak256(abi.encode(fl.loan(id))), h0);
        vm.warp(vm.getBlockTimestamp() + 1);
        fl.forfeit(id);
        assertEq(fl.loan(id).state, 2);
    }

    // ------------------------------------------------------------------ P3 the cap, and what issues debt (complete list)

    function test_P3_onlyOpenIssuesDebt() public {
        uint256 id = _open(alice, 400e18);
        uint256 id2 = _open(alice, 200e18);
        uint256 id3 = _open(alice, 100e18);
        vm.expectCall(address(hub), abi.encodeWithSelector(MinterHub.mint.selector), 0); // from here to the end
        uint256 used = hub.usedOf(1);
        _toExtend(id);
        vm.startPrank(alice);
        fl.extend(id, MAX);
        fl.repay(id3, 20e18);
        vm.stopPrank();
        vm.startPrank(governor);
        fl.affirm(fl.configHash());
        fl.lowerLendPrice(PRICE - 1);
        fl.lowerDailyLimit(DAILY - 1);
        fl.lowerSurgeLimit(SURGE - 1);
        fl.pause();
        vm.stopPrank();
        _govApply(abi.encode(uint8(4)));
        _govApply(abi.encode(uint8(1), uint128(0.8e18)));
        FixedLoans.Limits memory x = _limits();
        _govApply(abi.encode(uint8(3), x));
        _govApply(abi.encode(uint8(2), _terms()));
        _toForfeit(id2);
        fl.forfeit(id2);
        _pass(20 hours);
        uint256 p = fl.loan(id2).shares / 2;
        vm.prank(bob);
        fl.take(id2, p, MAX);
        _pass(72 hours);
        fl.close(id2);
        assertLe(hub.usedOf(1), used);
        _assertBooks();
    }

    function test_P3_theHubCapBoundsIt() public {
        // raise the speed limits so the hub cap is what binds
        FixedLoans.Limits memory x = _limits();
        (x.dailyLimit, x.surgeLimit) = (100_000e18, 100_000e18);
        _govApply(abi.encode(uint8(3), x));
        _pass(1 days);
        _affirm();
        _open(alice, 9_900e18);
        uint256 s = _sharesFor(101e18);
        vm.prank(alice);
        vm.expectRevert(FixedLoans.OverCap.selector);
        fl.open(s, 0);
        assertEq(fl.openRoom(), CAP - _row().outstanding);
        _open(alice, 99e18);
        assertLe(_row().outstanding, CAP);
        assertEq(fl.openRoom(), 0, "below the minimum loan there is no room");
        _assertBooks();
    }

    // ------------------------------------------------------------------ P4 issuance speed

    function test_P4_bucketIsContinuous_noDoubleIssueAcrossABoundary() public {
        _open(alice, 999e18);
        uint256 s = _sharesFor(60e18);
        _pass(1 hours); // refills ~41.7
        vm.prank(alice);
        vm.expectRevert(FixedLoans.OverAllowance.selector);
        fl.open(s, 0);
        _pass(1 hours);
        vm.prank(alice);
        fl.open(s, 0);
        _pass(10 days);
        _affirm();
        assertEq(fl.available(), DAILY, "never more than one day's limit");
    }

    /// For every pair of opens, what was issued in the closed window between them <= dailyLimit x (1 + T / 1 day); and
    /// between two affirms <= surgeLimit. Random sizes, gaps, affirms and limit changes (bound: the largest limit in force).
    /// forge-config: default.fuzz.runs = 128
    function testFuzz_P4_everyClosedWindow(uint256 seed) public {
        uint256[40] memory at;
        uint256[40] memory amt;
        uint256 maxDaily = DAILY;
        uint256 sinceAffirm;
        uint256 surge = SURGE;
        for (uint256 k; k < 40; ++k) {
            seed = uint256(keccak256(abi.encode(seed)));
            _pass(1 + seed % 30 hours);
            uint256 what = (seed >> 64) % 8;
            if (what == 0 || block.timestamp > uint256(fl.affirmedAt()) + 6 days) {
                _affirm();
                sinceAffirm = 0;
            } else if (what == 1) {
                vm.prank(governor);
                fl.lowerDailyLimit(uint128(200e18 + (seed >> 80) % 800e18));
            } else if (what == 2) {
                FixedLoans.Limits memory x = fl.limits();
                x.dailyLimit = uint128(Math.min(uint256(x.dailyLimit) + (seed >> 80) % 500e18, 2_000e18));
                _govApply(abi.encode(uint8(3), x)); // applies, then the Safe affirms (wave-6 swarm J2)
                sinceAffirm = 0;
                if (x.dailyLimit > maxDaily) maxDaily = x.dailyLimit;
            }
            uint256 want = 50e18 + (seed >> 120) % 1_000e18;
            uint256 room = fl.openRoom();
            if (want > room) want = room;
            if (want >= 51e18) {
                uint256 id = _open(alice, want - 1e18);
                (at[k], amt[k]) = (vm.getBlockTimestamp(), fl.loan(id).debt);
                sinceAffirm += amt[k];
                if ((seed >> 200) % 3 == 0) {
                    vm.prank(bob);
                    fl.repay(id, MAX);
                }
            }
            assertLe(sinceAffirm, surge, "surge");
            assertEq(sinceAffirm, fl.issuedSinceAffirm());
        }
        for (uint256 i; i < 40; ++i) {
            uint256 sum;
            for (uint256 j = i; j < 40; ++j) {
                sum += amt[j];
                if (at[i] != 0 && at[j] != 0) {
                    assertLe(sum, maxDaily + maxDaily * (at[j] - at[i]) / 1 days + 40, "P4 window");
                }
            }
        }
    }

    function test_P4_surgeStopsBetweenAffirms() public {
        for (uint256 k; k < 3; ++k) {
            _open(alice, 990e18);
            _pass(1 days);
        }
        uint256 s = _sharesFor(60e18);
        vm.prank(alice);
        vm.expectRevert(FixedLoans.Surge.selector);
        fl.open(s, 0);
        vm.prank(bob);
        fl.repay(1, MAX); // a repayment frees the cap, not the surge stop
        vm.prank(alice);
        vm.expectRevert(FixedLoans.Surge.selector);
        fl.open(s, 0);
        uint256 before = fl.available();
        _affirm();
        assertEq(fl.available(), before, "affirm refills nothing");
        assertEq(fl.issuedSinceAffirm(), 0);
        vm.prank(alice);
        fl.open(s, 0);
    }

    /// The complete list of what reopens issuance (header): none moves the bucket, only `affirm` resets the surge count.
    function test_P4_noReopeningRefillsTheAllowance() public {
        // an empty bucket and a surge count of 1,000; a short day so time refills little
        _open(alice, 999e18);
        // 0 affirm
        _same(0);
        // 1 SET_LIMITS raise of the daily limit: at its apply the bucket holds what time gave at the OLD limit
        FixedLoans.Limits memory x = _limits();
        (x.dailyLimit, x.surgeLimit) = (5_000e18, 6_000e18);
        _gov(abi.encode(uint8(3), x));
        _pass(48 hours);
        assertEq(fl.available(), DAILY, "two days refill one day's limit");
        uint256 si = fl.issuedSinceAffirm();
        Gov.exec(address(fl), 3);
        assertEq(fl.available(), DAILY, "the raise adds nothing");
        assertEq(fl.issuedSinceAffirm(), si, "nor resets the surge count");
        _affirm(); // wave-6 swarm J2: an applied change lends only after the Safe affirms
        _open(alice, 900e18);
        // 2 SET_LEND_PRICE
        _gov(abi.encode(uint8(1), uint128(0.8e18)));
        _pass(48 hours);
        uint256 a = fl.available();
        si = fl.issuedSinceAffirm();
        Gov.exec(address(fl), 1);
        assertEq(fl.available(), a);
        assertEq(fl.issuedSinceAffirm(), si);
        // 3 SET_TERMS
        _gov(abi.encode(uint8(2), _terms()));
        _pass(48 hours);
        _affirm();
        _open(alice, 2_000e18);
        a = fl.available();
        si = fl.issuedSinceAffirm();
        Gov.exec(address(fl), 2);
        assertEq(fl.available(), a);
        assertEq(fl.issuedSinceAffirm(), si);
        // 4 pause + UNPAUSE
        vm.prank(governor);
        fl.pause();
        assertEq(fl.available(), a, "pause");
        _gov(abi.encode(uint8(4)));
        _pass(48 hours);
        a = fl.available();
        Gov.exec(address(fl), 4);
        assertEq(fl.available(), a, "unpause");
        assertEq(fl.issuedSinceAffirm(), si);
        // 5 hub: SET_CAP, SET_TOTAL_CAP, SET_EXOTIC_CAP, UNFREEZE
        _hubReopen(abi.encode(uint8(0x21), uint128(20_000e18)), 0x21);
        _hubReopen(abi.encode(uint8(0x00), uint128(6_000_000e18)), 0x00);
        vm.prank(governor);
        hub.lowerExoticCap(400_000e18);
        _hubReopen(abi.encode(uint8(0x01), uint128(450_000e18)), 0x01);
        vm.prank(governor);
        hub.freeze(1);
        assertEq(fl.openRoom(), 0);
        _hubReopen(abi.encode(uint8(0x31)), 0x31);
        // 6 a burn (repay) and a cover at the hub
        _affirm();
        uint256 id = _open(alice, 900e18);
        a = fl.available();
        si = fl.issuedSinceAffirm();
        vm.prank(bob);
        fl.repay(id, MAX);
        assertEq(fl.available(), a, "repay");
        assertEq(fl.issuedSinceAffirm(), si);
        _toForfeit(1);
        fl.forfeit(1);
        _pass(72 hours);
        fl.close(1);
        a = fl.available();
        vm.startPrank(bob);
        hub.cover(1, _row().bad);
        vm.stopPrank();
        assertEq(fl.available(), a, "cover");
        _assertBooks();
    }

    function _same(uint256) internal {
        uint256 a = fl.available();
        _affirm();
        assertEq(fl.available(), a);
    }

    function _hubReopen(bytes memory payload, uint8 kind) internal {
        _hubGov(payload);
        _pass(48 hours);
        uint256 a = fl.available();
        uint256 si = fl.issuedSinceAffirm();
        Gov.exec(address(hub), kind);
        assertEq(fl.available(), a);
        assertEq(fl.issuedSinceAffirm(), si);
    }

    function test_P4_lowerDailyClampsTheBucket() public {
        vm.prank(governor);
        fl.lowerDailyLimit(300e18);
        assertEq(fl.available(), 300e18);
        FixedLoans.Limits memory x = _limits();
        _gov(abi.encode(uint8(3), x));
        _pass(48 hours);
        Gov.exec(address(fl), 3);
        assertEq(fl.available(), 300e18, "raised back: still what was there");
        _pass(1 days);
        assertEq(fl.available(), DAILY);
    }

    function test_P4_staleAffirmStopsOpenAndExtend() public {
        uint256 id = _open(alice, 100e18);
        _pass(7 days);
        _open(alice, 100e18); // exactly at affirmedAt + affirmEvery... one second later it is off
        vm.warp(vm.getBlockTimestamp() + 1);
        uint256 s = _sharesFor(100e18);
        vm.startPrank(alice);
        vm.expectRevert(FixedLoans.PriceStale.selector);
        fl.open(s, 0);
        vm.expectRevert(FixedLoans.PriceStale.selector);
        fl.extend(id, MAX);
        vm.stopPrank();
        assertEq(fl.openRoom(), 0);
    }

    // ------------------------------------------------------------------ P5 a loan's terms are fixed at open

    function test_P5_noGovernanceActChangesAnOpenLoan() public {
        uint256 id = _open(alice, 400e18);
        uint256 lot = _forfeitedBefore();
        bytes32 h1 = keccak256(abi.encode(fl.loan(id)));
        bytes32 h2 = keccak256(abi.encode(fl.loan(lot)));
        FixedLoans.Terms memory t = FixedLoans.Terms(1 days, 12 hours, 1_000, 0, 10_000, 1 hours, 5 days, 2_500);
        _govApply(abi.encode(uint8(2), t));
        FixedLoans.Limits memory x = _limits();
        x.minDebt = 300e18;
        _govApply(abi.encode(uint8(3), x));
        vm.startPrank(governor);
        fl.lowerLendPrice(0.1e18);
        fl.lowerDailyLimit(1);
        fl.lowerSurgeLimit(1);
        fl.affirm(fl.configHash());
        fl.pause();
        vm.stopPrank();
        assertEq(keccak256(abi.encode(fl.loan(id))), h1);
        assertEq(keccak256(abi.encode(fl.loan(lot))), h2);
        // and the OLD terms are the ones enforced: partial repayment down to 50, grace 24 h
        vm.prank(alice);
        fl.repay(id, 340e18);
        FixedLoans.Loan memory l = fl.loan(id);
        vm.warp(uint256(l.expiry) + 13 hours);
        vm.expectRevert(FixedLoans.NotExpired.selector);
        fl.forfeit(id);
        vm.warp(uint256(l.expiry) + 24 hours + 1);
        fl.forfeit(id);
        uint256 d = fl.loan(id).lotDebt;
        assertApproxEqAbs(fl.price(id), d * 8, 10, "old start multiple");
        _pass(6 hours);
        assertApproxEqAbs(fl.price(id), d * 4, 10, "old half-life");
        _pass(60 hours);
        assertEq(fl.price(id), (d + 1) / 2, "old floor");
        _pass(6 hours);
        vm.prank(bob);
        vm.expectRevert(FixedLoans.SaleOver.selector); // old length (72 h; now 5 days)
        fl.take(id, MAX, MAX);
    }

    function _forfeitedBefore() internal returns (uint256 id) {
        id = _open(carol, 100e18);
        _toForfeit(id);
        fl.forfeit(id);
        // alice's loan (opened in the same block) is also past its date, still open: fine for P5
    }

    function test_P5_extendTakesTheTermsThenInForce() public {
        uint256 id = _open(alice, 400e18);
        uint40 e0 = fl.loan(id).expiry;
        FixedLoans.Terms memory t = FixedLoans.Terms(7 days, 12 hours, 200, 2, 40_000, 2 hours, 48 hours, 4_000);
        _govApply(abi.encode(uint8(2), t));
        uint256 fee = (uint256(fl.loan(id).debt) * 200 + 9_999) / 10_000;
        _toExtend(id);
        vm.startPrank(alice);
        vm.expectRevert(FixedLoans.MaxPay.selector);
        fl.extend(id, fee - 1);
        uint256 b0 = usd.balanceOf(alice);
        uint256 r0 = hub.reserve();
        fl.extend(id, fee);
        vm.stopPrank();
        assertEq(b0 - usd.balanceOf(alice), fee);
        assertEq(hub.reserve() - r0, fee / 2, "the fee is split like the open fee");
        FixedLoans.Loan memory l = fl.loan(id);
        assertEq(l.expiry, e0 + 7 days);
        assertEq(l.grace, 12 hours);
        assertEq(l.halfLife, 2 hours);
        assertEq(l.saleLength, 48 hours);
        assertEq(l.floorBps, 4_000);
        assertEq(l.startMultipleBps, 40_000);
        assertEq(l.extensions, 1);
        _assertBooks();
    }

    function test_extend_refusals() public {
        uint256 id = _open(alice, 400e18);
        vm.prank(bob);
        vm.expectRevert(FixedLoans.NotBorrower.selector);
        fl.extend(id, MAX);
        vm.prank(alice);
        vm.expectRevert(FixedLoans.NotOpen.selector);
        fl.extend(99, MAX);
        uint256 id2 = _open(alice, 100e18);
        uint256 t0 = vm.getBlockTimestamp();
        for (uint256 k; k < 3; ++k) _extend(alice, id2);
        _toExtend(id2);
        vm.prank(alice);
        vm.expectRevert(FixedLoans.TooManyExtensions.selector);
        fl.extend(id2, MAX);
        assertEq(fl.loan(id2).expiry, t0 + 4 * 14 days);
        uint256 id3 = _open(alice, 100e18);
        vm.warp(fl.loan(id3).expiry);
        _affirm();
        vm.prank(alice);
        vm.expectRevert(FixedLoans.LoanExpired.selector);
        fl.extend(id3, MAX);
        vm.prank(governor);
        fl.pause();
        vm.prank(alice);
        vm.expectRevert(FixedLoans.IsPaused.selector);
        fl.extend(id2, MAX);
    }

    /// After the Safe lowered the price, an extension burns what no longer fits (no collateral leaves), then charges the fee
    /// on the rest: never a way round a lowered price, and always possible for a borrower who pays the difference.
    function test_extend_paysTheLoanDownToALoweredPrice() public {
        uint256 id = _open(alice, 400e18);
        FixedLoans.Loan memory l0 = fl.loan(id);
        vm.prank(governor);
        fl.lowerLendPrice(0.35e18);
        _toExtend(id);
        (uint256 fits,,) = fl.quote(l0.shares);
        uint256 over = l0.debt - fits;
        uint256 fee = (fits * 100 + 9_999) / 10_000;
        vm.startPrank(alice);
        vm.expectRevert(FixedLoans.MaxPay.selector);
        fl.extend(id, over + fee - 1);
        uint256 b0 = usd.balanceOf(alice);
        uint256 supply = usd.totalSupply();
        assertEq(fl.extend(id, over + fee), over + fee);
        vm.stopPrank();
        assertEq(b0 - usd.balanceOf(alice), over + fee);
        assertEq(supply - usd.totalSupply(), over, "burned");
        FixedLoans.Loan memory l = fl.loan(id);
        assertEq(l.debt, fits);
        assertEq(l.shares, l0.shares);
        _assertBooks();
        vm.prank(governor);
        fl.lowerLendPrice(0.08e18);
        _toExtend(id); // fits ~45 < the minimum: repay or let it end
        vm.prank(alice);
        vm.expectRevert(FixedLoans.TooSmall.selector);
        fl.extend(id, MAX);
        vm.prank(alice);
        fl.repay(id, MAX);
        _assertBooks();
    }

    // ------------------------------------------------------------------ P13 one term at a time

    function test_P13_extensionsCannotBeBoughtTogether() public {
        uint256 id = _open(alice, 400e18);
        uint256 w = fl.extendWindow();
        vm.prank(alice);
        vm.expectRevert(FixedLoans.ExtendTooEarly.selector); // day 0
        fl.extend(id, MAX);
        for (uint256 k; k < 3; ++k) {
            uint256 at = fl.loan(id).expiry - w;
            vm.warp(at - 1);
            _affirm();
            vm.prank(alice);
            vm.expectRevert(FixedLoans.ExtendTooEarly.selector); // one second early
            fl.extend(id, MAX);
            vm.warp(at);
            vm.prank(alice);
            fl.extend(id, MAX);
            assertEq(fl.loan(id).expiry, at + w + 14 days, "at most term + the window is left");
            vm.prank(alice);
            vm.expectRevert(FixedLoans.ExtendTooEarly.selector); // not twice in one window
            fl.extend(id, MAX);
        }
    }

    /// A price lowered during a loan reaches it at its next extension: the put cannot be bought ahead at the old price.
    function test_P13_aLoweredPriceReachesTheNextExtension() public {
        uint256 id = _open(alice, 400e18);
        _pass(5 days);
        vm.prank(governor);
        fl.lowerLendPrice(0.35e18);
        _extend(alice, id);
        (uint256 fits,,) = fl.quote(fl.loan(id).shares);
        assertLe(fl.loan(id).debt, fits);
        assertLt(fl.loan(id).debt, 400e18);
    }

    // ------------------------------------------------------------------ P6 the sale price is a function of time only

    function test_P6_priceAtEveryHalfLife_andTheFloor() public {
        uint256 id = _forfeited(alice, 400e18);
        uint256 debt = fl.loan(id).lotDebt;
        uint256 t0 = vm.getBlockTimestamp();
        for (uint256 n; n < 12; ++n) {
            vm.warp(t0 + n * 6 hours);
            uint256 exact = debt * 8 >> n;
            uint256 floor_ = (debt + 1) / 2;
            uint256 p = fl.price(id);
            if (exact < floor_) {
                assertEq(p, floor_, "the floor");
            } else {
                assertGe(p, exact, "never under the formula");
                assertLe(p, exact + exact / 1e18 + 2, "nor over it by more than 1e-18");
            }
        }
        vm.warp(t0 + 18 hours);
        assertApproxEqAbs(fl.price(id), debt, 2, "the debt after three half-lives");
        vm.warp(t0 + 3 hours); // half a half-life: 8 / sqrt(2)
        assertApproxEqRel(fl.price(id), debt * 8 * 1e18 / 1.414213562373095048e18, 1e4, "2^-0.5");
        // one block of decay is 0.039%
        uint256 a = fl.price(id);
        vm.warp(vm.getBlockTimestamp() + 12);
        assertApproxEqRel(a - fl.price(id), a * 385 / 1e6, 0.002e18);
        vm.warp(t0 + 72 hours - 1);
        assertEq(fl.price(id), (debt + 1) / 2);
    }

    /// forge-config: default.fuzz.runs = 512
    function testFuzz_P6_monotoneNeverUnderTheFormulaNorTheFloor(uint256 a, uint256 b, uint32 h, uint32 m, uint16 f) public {
        FixedLoans.Terms memory t = _terms();
        t.halfLife = uint32(bound(h, 1 hours, 2 days));
        t.startMultipleBps = uint32(bound(m, 10_000, 500_000));
        t.floorBps = uint16(bound(f, 2_500, 10_000));
        t.saleLength = 30 days;
        _govApply(abi.encode(uint8(2), t));
        uint256 id = _forfeited(alice, 400e18);
        uint256 debt = fl.loan(id).lotDebt;
        uint256 t0 = vm.getBlockTimestamp();
        a = bound(a, 0, 30 days - 2);
        b = bound(b, a + 1, 30 days - 1);
        vm.warp(t0 + a);
        uint256 pa = fl.price(id);
        vm.warp(t0 + b);
        uint256 pb = fl.price(id);
        assertLe(pb, pa, "monotone");
        assertGe(pb, (debt * t.floorBps + 9_999) / 10_000, "floor");
        uint256 start = debt * t.startMultipleBps / 10_000;
        assertLe(pa, start > debt ? start + start / 1e18 + 2 : debt + 2);
        // consecutive seconds too, across half-life boundaries
        uint256 nb = (a / t.halfLife + 1) * t.halfLife;
        if (nb < 30 days) {
            vm.warp(t0 + nb - 1);
            uint256 p1 = fl.price(id);
            vm.warp(t0 + nb);
            assertLe(fl.price(id), p1, "monotone across a half-life");
            assertGe(fl.price(id), start >> (nb / t.halfLife) > 1 ? (start >> (nb / t.halfLife)) - 1 : 0, "never under 2^-n");
        }
    }

    /// (a) A partial take changes neither the next buyer's price per share nor what a whole lot costs in total.
    function testFuzz_P6_partialTakesDoNotMoveThePricePerShare(uint256 dt, uint256 f1, uint256 f2) public {
        uint256 id = _forfeited(alice, 400e18);
        dt = bound(dt, 18 hours + 1, 72 hours - 1); // under the debt: no take is clamped (P8 is FixedLoansP8.t.sol)
        vm.warp(vm.getBlockTimestamp() + dt);
        uint256 lot = fl.loan(id).lotShares;
        uint256 whole = fl.price(id);
        uint256 s1 = bound(f1, 1, lot * 45 / 100);
        uint256 s2 = bound(f2, 1, lot * 45 / 100);
        vm.prank(bob);
        (, uint256 p1) = fl.take(id, s1, MAX);
        vm.prank(carol);
        (, uint256 p2) = fl.take(id, s2, MAX);
        assertEq(p1, Math.mulDiv(whole, s1, lot, Math.Rounding.Ceil), "first buyer");
        assertEq(p2, Math.mulDiv(whole, s2, lot, Math.Rounding.Ceil), "second buyer pays the same per share");
        vm.prank(stranger);
        (uint256 s3, uint256 p3) = fl.take(id, MAX, MAX);
        assertEq(s1 + s2 + s3, lot);
        assertGe(p1 + p2 + p3, whole);
        assertLe(p1 + p2 + p3, whole + 2, "splitting a lot never costs less, nor more than a wei per part");
        assertEq(fl.loan(id).state, 3);
        _assertBooks();
    }

    function test_P6_nobodyRestartsPausesOrSkipsASale() public {
        uint256 id = _forfeited(alice, 400e18);
        _pass(20 hours); // under the debt
        uint256 p = fl.price(id);
        vm.startPrank(governor);
        fl.pause();
        fl.lowerLendPrice(0);
        fl.affirm(fl.configHash());
        hub.freeze(1);
        vm.stopPrank();
        vm.expectRevert(FixedLoans.NotOpen.selector);
        fl.forfeit(id);
        vm.expectRevert(FixedLoans.SaleNotOver.selector);
        fl.close(id);
        assertEq(fl.price(id), p);
        vm.prank(bob);
        vm.expectRevert(FixedLoans.MaxPay.selector);
        fl.take(id, MAX, p - 1);
        vm.prank(bob);
        fl.take(id, MAX, p);
        vm.expectRevert(FixedLoans.NotInSale.selector);
        fl.price(id);
    }

    function test_P6_noDustIsLeftInALot() public {
        uint256 id = _forfeited(alice, 400e18);
        _pass(20 hours); // under the debt: the rule binds only takes that do not pay it off
        uint256 lot = fl.loan(id).lotShares;
        uint256 keep = lot / 10;
        vm.startPrank(bob);
        vm.expectRevert(FixedLoans.TooSmall.selector);
        fl.take(id, lot - keep + 1, MAX);
        vm.expectRevert(FixedLoans.ZeroAmount.selector);
        fl.take(id, 0, MAX);
        fl.take(id, lot - keep - 1, MAX);
        (uint256 got,) = fl.take(id, MAX, MAX); // what is left can always be taken whole
        vm.stopPrank();
        assertEq(got, keep + 1);
        assertEq(fl.loan(id).state, 3);
        _assertBooks();
    }

    /// A dust take in front of a whole-lot buyer only makes his purchase smaller: no revert, same price per share.
    function test_P6_dustTakeInFrontCannotBlockAWholeLotBuyer() public {
        uint256 id = _forfeited(alice, 400e18);
        _pass(20 hours);
        uint256 lot = fl.loan(id).lotShares;
        uint256 whole = fl.price(id);
        vm.prank(stranger);
        (, uint256 dust) = fl.take(id, 1, MAX);
        assertEq(dust, 1, "a raw share costs a whole wei: rounding is never a discount");
        vm.prank(bob);
        (uint256 got, uint256 paid) = fl.take(id, lot, whole);
        assertEq(got, lot - 1);
        assertLe(paid, whole);
        assertEq(fl.loan(id).state, 3);
    }

    // ------------------------------------------------------------------ P7 loss

    function test_P7_lossReportedWhenTheLotSellsOutBelowItsDebt() public {
        uint256 id = _forfeited(alice, 400e18);
        uint256 debt = fl.loan(id).lotDebt;
        _pass(24 hours + 1);
        uint256 pay = fl.price(id);
        assertEq(pay, (debt + 1) / 2, "floor");
        uint256 r = hub.reserve();
        vm.prank(bob);
        fl.take(id, MAX, MAX);
        MinterHub.Spoke memory s = _row();
        assertEq(s.outstanding, 0);
        assertEq(s.bad, debt - pay - r, "the reserve burned first, in the same transaction");
        assertEq(hub.unbacked(), debt - pay - r);
        _assertBooks();
    }

    function test_P7_lossReportedWhenTheLotEndsUnsold_sharesToTheTreasury() public {
        uint256 id = _forfeited(alice, 400e18);
        FixedLoans.Loan memory l = fl.loan(id);
        _pass(20 hours);
        uint256 half = l.shares / 2;
        vm.prank(bob);
        (, uint256 paid) = fl.take(id, half, MAX);
        _pass(52 hours);
        vm.expectRevert(FixedLoans.SaleOver.selector);
        fl.take(id, 1, MAX);
        uint256 r = hub.reserve();
        vm.expectEmit();
        emit FixedLoans.Closed(id, treasury, l.shares - half, l.debt - paid);
        vm.prank(stranger);
        fl.close(id);
        assertEq(simd.balanceOf(treasury), l.shares - half);
        assertEq(_row().bad, l.debt - paid - r);
        assertEq(_row().outstanding, 0);
        vm.expectRevert(FixedLoans.NotInSale.selector);
        fl.close(id);
        _assertBooks();
    }

    // P8 (a lot brings at most its debt; the rest back to the borrower at once): test/unit/FixedLoansP8.t.sol

    function test_exitsWorkInEveryHubAndGovernanceState() public {
        uint256 a = _open(alice, 400e18);
        uint256 b = _open(alice, 300e18);
        vm.startPrank(governor);
        fl.pause();
        fl.lowerLendPrice(0);
        fl.lowerDailyLimit(0);
        fl.lowerSurgeLimit(0);
        hub.freeze(1);
        hub.lowerCap(1, 0);
        hub.lowerTotalCap(0);
        hub.lowerExoticCap(0);
        hub.markLoss(1, type(uint128).max);
        vm.stopPrank();
        vm.expectCall(address(hub), abi.encodeWithSelector(MinterHub.payReserve.selector), 0);
        vm.expectCall(address(hub), abi.encodeWithSelector(MinterHub.cover.selector), 0);
        vm.expectCall(address(hub), abi.encodeWithSelector(MinterHub.room.selector), 0);
        _toForfeit(a);
        fl.forfeit(a);
        fl.forfeit(b);
        uint256 half = fl.loan(a).lotShares / 2;
        uint256 a0 = simd.balanceOf(alice);
        vm.prank(bob);
        fl.take(a, half, MAX); // at 8x: pays the debt off, the rest back to the borrower in the same call
        assertEq(fl.loan(a).state, 3);
        assertGt(simd.balanceOf(alice), a0);
        _pass(20 hours);
        uint256 halfB = fl.loan(b).lotShares / 2;
        vm.prank(bob);
        fl.take(b, halfB, MAX);
        _pass(52 hours);
        fl.close(b);
        _assertBooks();
    }

    // ------------------------------------------------------------------ P9 rounding

    /// forge-config: default.fuzz.runs = 512
    function testFuzz_P9_debtPerShareNeverRises(uint256 shares, uint256 seed) public {
        shares = bound(shares, 9 * ONE, 178 * ONE);
        vm.prank(alice);
        uint256 id = fl.open(shares, 0);
        FixedLoans.Loan memory l0 = fl.loan(id);
        assertLe(uint256(l0.debt) * 1e18, simd.convertToAssets(shares) * PRICE, "lend amount rounds down");
        for (uint256 k; k < 12; ++k) {
            seed = uint256(keccak256(abi.encode(seed)));
            FixedLoans.Loan memory l = fl.loan(id);
            if (l.debt <= 51e18) break;
            uint256 amt = k % 3 == 0 ? 1 + seed % 1e6 : 1 + seed % (l.debt - 50e18);
            vm.prank(alice); // wave-6 swarm J1: a partial repayment is the borrower's
            fl.repay(id, amt);
            if (k % 4 == 1 && fl.loan(id).extensions < 3) {
                _extend(alice, id);
            }
            FixedLoans.Loan memory m = fl.loan(id);
            assertLe(uint256(m.debt) * l0.shares, uint256(l0.debt) * m.shares, "debt per share");
            assertGt(m.shares, 0);
        }
        _assertBooks();
    }

    function test_P9_partialRepayLeavesTheMinimumOrNothing() public {
        uint256 id = _open(alice, 100e18);
        uint256 debt = fl.loan(id).debt;
        vm.startPrank(alice); // wave-6 swarm J1: a partial repayment is the borrower's
        vm.expectRevert(FixedLoans.TooSmall.selector);
        fl.repay(id, debt - 50e18 + 1);
        vm.expectRevert(FixedLoans.ZeroAmount.selector);
        fl.repay(id, 0);
        fl.repay(id, debt - 50e18);
        fl.repay(id, 50e18);
        vm.stopPrank();
        assertEq(fl.loan(id).state, 3);
        assertEq(fl.loan(id).shares, 0);
        vm.expectRevert(FixedLoans.NotOpen.selector);
        fl.repay(id, 1);
        _assertBooks();
    }

    function test_P9_feeRoundsUp() public {
        vm.prank(alice);
        uint256 id = fl.open(123 * ONE + 7, 0);
        uint256 debt = fl.loan(id).debt;
        assertTrue(debt % 100 != 0, "a case with a remainder");
        assertEq(usd.balanceOf(treasury) + hub.reserve(), debt / 100 + 1);
    }

    // ------------------------------------------------------------------ P10 the sIMD hold

    function test_P10_neverUnwraps_andAStampDelaysOnlyTheReceiverOneBlock() public {
        vm.expectCall(address(simd), abi.encodeWithSelector(simd.redeem.selector, uint256(0)), 0);
        uint256 id = _open(alice, 400e18);
        uint256 id2 = _open(alice, 400e18);
        // a dust sender stamps the spoke in every block that matters
        _stamp();
        vm.prank(bob);
        fl.repay(id, MAX);
        uint256 got = simd.balanceOf(alice);
        vm.prank(alice);
        vm.expectRevert(MockStakedImd.SameBlockRedeem.selector);
        simd.redeem(got, alice, alice);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(alice);
        simd.redeem(1, alice, alice);
        _toForfeit(id2);
        _stamp();
        fl.forfeit(id2);
        _stamp();
        uint256 half = fl.loan(id2).shares / 2;
        vm.prank(carol);
        fl.take(id2, half, MAX);
        vm.prank(carol);
        vm.expectRevert(MockStakedImd.SameBlockRedeem.selector);
        simd.redeem(half, carol, carol);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(carol);
        simd.redeem(half, carol, carol);
        // at 8x half the lot pays the debt off: the borrower got the rest inside that take, with the stamp's hold only
        assertEq(fl.loan(id2).state, 3);
        vm.prank(alice);
        simd.redeem(1, alice, alice);
    }

    function _stamp() internal {
        vm.startPrank(stranger);
        simd.deposit(1e18, stranger);
        simd.transfer(address(fl), 1);
        vm.stopPrank();
        assertEq(simd.lastDepositBlock(address(fl)), vm.getBlockNumber());
    }

    function test_P10_sharesMintedInTheSameBlockCanBePledged() public {
        vm.startPrank(stranger);
        uint256 s = simd.deposit(1_000e18, stranger);
        uint256 id = fl.open(s, 0);
        fl.repay(id, MAX);
        vm.stopPrank();
        _assertBooks();
    }

    // ------------------------------------------------------------------ P11 liveness of the end

    function test_P11_everyLoanEndsWithinTheHorizon_byStrangersAlone() public {
        uint256 id = _open(alice, 400e18);
        uint256 opened = vm.getBlockTimestamp();
        for (uint256 k; k < 3; ++k) _extend(alice, id);
        vm.prank(governor);
        fl.pause();
        vm.warp(opened + 4 * 14 days + 24 hours + 1);
        vm.prank(stranger);
        fl.forfeit(id);
        vm.warp(opened + 4 * 14 days + 24 hours + 1 + 72 hours);
        vm.prank(stranger);
        fl.close(id);
        assertEq(fl.loan(id).state, 3);
    }

    // ------------------------------------------------------------------ governance

    function test_gov_raiseIs48h_atMost25PercentOfThePriceAtApply() public {
        vm.startPrank(governor);
        vm.expectRevert(FixedLoans.BadConfig.selector);
        Gov.tlOf(address(fl)).queue(address(fl), abi.encode(uint8(1), uint128(uint256(PRICE) * 125 / 100 + 1)));
        vm.expectRevert(FixedLoans.BadConfig.selector);
        Gov.tlOf(address(fl)).queue(address(fl), abi.encode(uint8(1), PRICE));
        Gov.tlOf(address(fl)).queue(address(fl), abi.encode(uint8(1), uint128(uint256(PRICE) * 125 / 100)));
        vm.stopPrank();
        vm.prank(stranger);
        vm.expectRevert(Governed.NotGovernor.selector);
        Gov.tlOf(address(fl)).queue(address(fl), abi.encode(uint8(1), uint128(0.71e18)));
        _pass(48 hours - 1);
        vm.expectRevert();
        Gov.exec(address(fl), 1);
        _pass(1);
        Gov.execNotBy(stranger, address(fl), 1);
        assertEq(fl.lendPrice(), 0.875e18);
    }

    function test_gov_aRaiseIsRevalidatedAgainstThePriceInForce() public {
        _gov(abi.encode(uint8(1), uint128(0.875e18)));
        _gov(abi.encode(uint8(2), _terms()));
        Gov.drop(address(fl), 1); // the Safe's batch: [timelock.cancel(the raise), lowerLendPrice]
        vm.prank(governor);
        fl.lowerLendPrice(0.5e18);
        _pass(48 hours);
        vm.expectRevert(Timelock.NothingPending.selector);
        Gov.exec(address(fl), 1);
        assertEq(fl.lendPrice(), 0.5e18);
        Gov.exec(address(fl), 2); // another number's proposal is untouched
    }

    /// (e) A raise that MATURED before an instant act, applied just before it or tried just after it, changes nothing.
    function test_gov_maturedRaiseCannotOutliveALowerOrAPause() public {
        FixedLoans.Limits memory x = _limits();
        (x.dailyLimit, x.surgeLimit) = (2_000e18, 6_000e18);
        uint256 snap = vm.snapshotState();
        for (uint256 k; k < 8; ++k) {
            _gov(abi.encode(uint8(1), uint128(0.8e18)));
            _gov(abi.encode(uint8(2), _terms()));
            _gov(abi.encode(uint8(3), x));
            _pass(48 hours);
            bool front = k >= 4; // a stranger applies in front of the Safe
            if (front) {
                Gov.exec(address(fl), 1);
                Gov.exec(address(fl), 3);
            }
            // the Safe's incident batch: [timelock.cancel(what would undo it) or cancelAll, the instant act]
            uint256 j = k % 4;
            if (j == 0) Gov.drop(address(fl), 1);
            if (j == 1 || j == 2) Gov.drop(address(fl), 3);
            if (j == 3) Gov.clear(address(fl));
            vm.startPrank(governor);
            if (j == 0) fl.lowerLendPrice(0.6e18);
            if (j == 1) fl.lowerDailyLimit(500e18);
            if (j == 2) fl.lowerSurgeLimit(500e18);
            if (j == 3) fl.pause();
            vm.stopPrank();
            if (j == 0) {
                assertEq(fl.lendPrice(), 0.6e18);
                _dead(1);
            }
            if (j == 1) {
                assertEq(fl.limits().dailyLimit, 500e18);
                _dead(3);
            }
            if (j == 2) {
                assertEq(fl.limits().surgeLimit, 500e18);
                _dead(3);
            }
            if (j == 3) {
                assertTrue(fl.paused());
                for (uint8 q = 1; q <= 4; ++q) _dead(q);
                assertEq(Gov.kinds(address(fl)), 0);
            }
            vm.revertToState(snap);
        }
        // a matured UNPAUSE does not outlive a second pause
        Gov.clear(address(fl));
        vm.prank(governor);
        fl.pause();
        _gov(abi.encode(uint8(4)));
        _pass(48 hours);
        Gov.clear(address(fl));
        vm.prank(governor);
        fl.pause();
        _dead(4);
        assertTrue(fl.paused());
    }

    function _dead(uint8 kind) internal {
        vm.expectRevert(Timelock.NothingPending.selector);
        Gov.exec(address(fl), kind);
    }

    function test_gov_instantTighteningNeverReverts_andNeverLoosens() public {
        for (uint256 k; k < 2; ++k) {
            vm.startPrank(governor);
            fl.lowerLendPrice(type(uint128).max);
            fl.lowerDailyLimit(type(uint128).max);
            fl.lowerSurgeLimit(type(uint128).max);
            Gov.cancel(address(fl), 1);
            Gov.cancel(address(fl), 2);
            Gov.cancel(address(fl), 3);
            Gov.cancel(address(fl), 4);
            Gov.cancel(address(fl));
            assertEq(fl.lendPrice(), PRICE);
            assertEq(fl.limits().dailyLimit, DAILY);
            assertEq(fl.limits().surgeLimit, SURGE);
            fl.pause();
            fl.pause();
            vm.stopPrank();
        }
        vm.startPrank(governor);
        fl.lowerLendPrice(0);
        fl.lowerLendPrice(0);
        fl.lowerDailyLimit(0);
        fl.lowerDailyLimit(0);
        fl.lowerSurgeLimit(0);
        fl.lowerSurgeLimit(0);
        vm.expectRevert(FixedLoans.BadConfig.selector); // 0 is final
        Gov.tlOf(address(fl)).queue(address(fl), abi.encode(uint8(1), uint128(1)));
        vm.stopPrank();
    }

    function test_gov_onlyTheSafe() public {
        vm.startPrank(stranger);
        bytes4 e = Governed.NotGovernor.selector;
        vm.expectRevert(e);
        fl.lowerLendPrice(0);
        vm.expectRevert(e);
        fl.lowerDailyLimit(0);
        vm.expectRevert(e);
        fl.lowerSurgeLimit(0);
        vm.expectRevert(e);
        fl.pause();
        {
            bytes32 h_ = fl.configHash();
            vm.expectRevert(e);
            fl.affirm(h_);
        }
        vm.expectRevert(e);
        Gov.cancel(address(fl), 1);
        vm.stopPrank();
    }

    function test_gov_boundsOnTermsAndLimits() public {
        for (uint256 k; k < 17; ++k) {
            FixedLoans.Terms memory t = _terms();
            if (k == 0) t.term = 1 days - 1;
            if (k == 1) t.term = 90 days + 1;
            if (k == 2) t.grace = 12 hours - 1;
            if (k == 3) t.grace = 14 days + 1;
            if (k == 4) t.feeBps = 1_001;
            if (k == 5) t.maxExtensions = 13;
            if (k == 6) t.startMultipleBps = 9_999;
            if (k == 7) t.startMultipleBps = 500_001;
            if (k == 8) t.halfLife = 1 hours - 1;
            if (k == 9) (t.halfLife, t.saleLength) = (7 days + 1, 30 days);
            if (k == 10) t.saleLength = 1 days - 1;
            if (k == 11) t.saleLength = 30 days + 1;
            if (k == 12) t.floorBps = 2_499;
            if (k == 13) t.floorBps = 10_001;
            if (k == 14) t.halfLife = 24 hours; // 8x cannot reach 0.5x in 72 h
            if (k == 15) (t.startMultipleBps, t.saleLength) = (80_000, 24 hours); // reaches it only at the very end
            if (k == 16) (t.halfLife, t.saleLength, t.startMultipleBps, t.floorBps) = (7 days, 3 days, 10_000, 10_000);
            vm.prank(governor);
            vm.expectRevert(FixedLoans.BadConfig.selector);
            Gov.tlOf(address(fl)).queue(address(fl), abi.encode(uint8(2), t));
        }
        for (uint256 k; k < 6; ++k) {
            FixedLoans.Limits memory x = _limits();
            if (k == 0) x.minDebt = 1e18 - 1;
            if (k == 1) x.minDebt = 10_000e18 + 1;
            if (k == 2) x.affirmEvery = 1 days - 1;
            if (k == 3) x.affirmEvery = 14 days + 1;
            if (k == 4) x.dailyLimit = DAILY - 1;
            if (k == 5) x.surgeLimit = SURGE - 1;
            vm.prank(governor);
            vm.expectRevert(FixedLoans.BadConfig.selector);
            Gov.tlOf(address(fl)).queue(address(fl), abi.encode(uint8(3), x));
        }
        vm.startPrank(governor);
        vm.expectRevert(FixedLoans.BadConfig.selector);
        Gov.tlOf(address(fl)).queue(address(fl), abi.encode(uint8(4))); // not paused
        vm.expectRevert(FixedLoans.BadConfig.selector);
        Gov.tlOf(address(fl)).queue(address(fl), abi.encode(uint8(5)));
        vm.stopPrank();
    }

    function test_gov_unpauseIs48h() public {
        vm.prank(governor);
        fl.pause();
        uint256 s = _sharesFor(100e18);
        vm.prank(alice);
        vm.expectRevert(FixedLoans.IsPaused.selector);
        fl.open(s, 0);
        assertEq(fl.openRoom(), 0);
        _govApply(abi.encode(uint8(4)));
        vm.prank(alice);
        fl.open(s, 0);
    }

    function test_affirmChangesNothingElse() public {
        _open(alice, 500e18);
        uint256 a = fl.available();
        bytes32 h = keccak256(abi.encode(fl.lendPrice(), fl.terms(), fl.limits(), a, fl.openDebt()));
        _affirm();
        assertEq(keccak256(abi.encode(fl.lendPrice(), fl.terms(), fl.limits(), fl.available(), fl.openDebt())), h);
        assertEq(fl.issuedSinceAffirm(), 0);
        assertEq(fl.affirmedAt(), block.timestamp);
    }

    function test_views_openRoomIsExact() public {
        assertEq(fl.openRoom(), DAILY);
        _open(alice, 600e18);
        uint256 room = fl.openRoom();
        assertEq(room, fl.available());
        uint256 s = _sharesFor(room + 1e18);
        vm.prank(alice);
        vm.expectRevert(FixedLoans.OverAllowance.selector);
        fl.open(s, 0);
        vm.prank(governor);
        fl.lowerSurgeLimit(700e18);
        assertEq(fl.openRoom(), 700e18 - fl.issuedSinceAffirm());
        vm.prank(governor);
        fl.lowerSurgeLimit(100e18);
        assertEq(fl.openRoom(), 0);
    }
}
