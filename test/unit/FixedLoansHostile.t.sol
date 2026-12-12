// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FixedLoans} from "../../src/spokes/FixedLoans.sol";
import {IMinterHub} from "../../src/hub/IMinterHub.sol";
import {TransientReentrancyGuard} from "../../src/TransientReentrancyGuard.sol";
import {CoarseShare, HookedToken, StubHub} from "../utils/FixedMocks.sol";
import {Gov} from "../utils/Gov.sol";

/// @notice Reentrancy from a hostile token on every external call, and exits against a hub that refuses
/// everything but `burn` and `reportLoss`.
contract FixedLoansHostileTest is Test {
    HookedToken usd;
    HookedToken coll;
    StubHub hub;
    FixedLoans fl;
    address governor = makeAddr("safe");
    address treasury = makeAddr("treasury");
    uint256 constant MAX = type(uint256).max;

    function setUp() public {
        vm.warp(1_800_000_000);
        usd = new HookedToken("USD");
        coll = new HookedToken("COLL");
        hub = new StubHub(usd);
        fl = new FixedLoans(
            IMinterHub(address(hub)), IERC20(address(coll)), treasury, Gov.tl(governor), 0.7e18,
            FixedLoans.Terms(14 days, 24 hours, 100, 3, 80_000, 6 hours, 72 hours, 5_000),
            FixedLoans.Limits(1_000_000e18, 1_000_000e18, 50e18, 7 days)
        );
        coll.mint(address(this), 1_000_000e24);
        usd.mint(address(this), 1_000_000e18);
        coll.approve(address(fl), MAX);
        usd.approve(address(fl), MAX);
        vm.warp(block.timestamp + 1 days);
        {
            bytes32 h_ = fl.configHash();
            vm.prank(governor);
            fl.affirm(h_);
        }
    }

    function _outer(uint256 k) internal {
        if (k == 0) fl.open(100e24, 0);
        if (k == 1) fl.repay(1, 100e18);
        if (k == 2) fl.repay(1, MAX);
        if (k == 3) fl.extend(1, MAX);
        if (k == 4) fl.take(2, 10e24, MAX);
        if (k == 5) fl.take(2, MAX, MAX);
        if (k == 6) fl.close(3);
        if (k == 7) fl.take(2, 20e24, MAX); // pays the debt off: the rest goes back to the borrower (this) in the call
    }

    /// Every money function, re-entered from every token movement it makes, with every money function: all refused.
    function test_reentrancy_everyFunctionFromEveryTokenMovement() public {
        // loan 1 open (extendable), loan 2 in sale at 8x (a take pays it off and returns the rest), loan 3's sale over
        fl.open(100e24, 0); // 1
        fl.open(100e24, 0); // 2
        fl.open(100e24, 0); // 3
        vm.startPrank(governor);
        fl.affirm(fl.configHash());
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 11 days);
        {
            bytes32 h_ = fl.configHash();
            vm.prank(governor);
            fl.affirm(h_);
        }
        fl.extend(1, MAX);
        vm.warp(vm.getBlockTimestamp() + 4 days + 1);
        fl.forfeit(3);
        vm.warp(vm.getBlockTimestamp() + 72 hours);
        fl.forfeit(2);
        {
            bytes32 h_ = fl.configHash();
            vm.prank(governor);
            fl.affirm(h_);
        }
        bytes[8] memory inner = [
            abi.encodeWithSignature("open(uint256,uint256)", uint256(1e24), uint256(0)), // overloaded since wave 7 (L3)
            abi.encodeCall(fl.repay, (1, MAX)),
            abi.encodeWithSignature("extend(uint256,uint256)", uint256(1), MAX),
            abi.encodeCall(fl.forfeit, (1)),
            abi.encodeCall(fl.take, (2, 1, MAX)),
            abi.encodeCall(fl.close, (3)),
            abi.encodeCall(fl.take, (2, MAX, MAX)),
            abi.encodeCall(fl.repay, (2, 1))
        ];
        uint256 snap = vm.snapshotState();
        uint256 seen;
        for (uint256 o; o < 8; ++o) {
            if (o == 3) continue; // extend needs a live, unexpired loan: below
            for (uint256 i; i < 8; ++i) {
                seen += _try(o, inner[i]);
                vm.revertToState(snap);
            }
        }
        for (uint256 i; i < 8; ++i) {
            fl.open(100e24, 0); // 4
            vm.warp(fl.loan(4).expiry - fl.extendWindow());
            {
                bytes32 h_ = fl.configHash();
                vm.prank(governor);
                fl.affirm(h_);
            }
            usd.arm(address(fl), inner[i]);
            fl.extend(4, MAX);
            assertEq(usd.entered(), 0, "re-entered");
            assertEq(usd.lastErr(), TransientReentrancyGuard.ReentrancyGuardReentrantCall.selector);
            seen += usd.calls();
            vm.revertToState(snap);
        }
        assertGt(seen, 150, "callbacks really ran");
    }

    function _try(uint256 o, bytes memory inner) internal returns (uint256 calls) {
        usd.arm(address(fl), inner);
        coll.arm(address(fl), inner);
        _outer(o);
        assertEq(usd.entered() + coll.entered(), 0, "re-entered");
        calls = usd.calls() + coll.calls();
        assertGt(calls, 0);
        bytes4 g = TransientReentrancyGuard.ReentrancyGuardReentrantCall.selector;
        if (usd.calls() != 0) assertEq(usd.lastErr(), g);
        if (coll.calls() != 0) assertEq(coll.lastErr(), g);
    }

    /// Exits need nothing of the hub but `burn` and `reportLoss`: with everything else refusing, opening is refused and every
    /// exit works.
    function test_exitsAgainstAHubThatRefusesEverythingElse() public {
        fl.open(100e24, 0);
        fl.open(100e24, 0);
        fl.open(100e24, 0);
        hub.setRefuse(true);
        vm.expectRevert();
        fl.open(100e24, 0);
        vm.warp(fl.loan(1).expiry - fl.extendWindow());
        {
            bytes32 h_ = fl.configHash();
            vm.prank(governor);
            fl.affirm(h_);
        }
        vm.expectRevert();
        fl.extend(1, MAX);
        fl.repay(1, 100e18);
        fl.repay(1, MAX);
        vm.warp(vm.getBlockTimestamp() + 15 days + 1);
        fl.forfeit(2);
        fl.forfeit(3);
        uint256 c0 = coll.balanceOf(address(this));
        (uint256 got,) = fl.take(2, 20e24, MAX); // at 8x: pays the debt off with a fifth of the lot
        assertEq(fl.loan(2).state, 3);
        assertEq(coll.balanceOf(address(this)) - c0, 100e24, "bought + the rest back: every share (this is both)");
        assertLt(got, 20e24);
        vm.warp(block.timestamp + 72 hours);
        fl.close(3);
        assertEq(hub.outstanding(), 0);
        assertEq(hub.bad(), 560e18);
    }

    /// Shares, debts and balances at their extremes: no overflow, no free share.
    /// forge-config: default.fuzz.runs = 512
    function testFuzz_extremeSizes(uint256 shares, uint256 dt, uint256 t1) public {
        shares = bound(shares, 9e24, 170_000e24); // 50 to ~952,000 imdUSD
        uint256 id = fl.open(shares, 0);
        vm.warp(block.timestamp + 15 days + 1);
        fl.forfeit(id);
        vm.warp(block.timestamp + bound(dt, 0, 72 hours - 1));
        usd.mint(address(this), 10_000_000e18);
        uint256 whole = fl.price(id);
        uint256 debt = fl.loan(id).debt;
        t1 = bound(t1, 1, shares * 9 / 10);
        (uint256 qt, uint256 qp, bool off) = fl.quoteTake(id, t1);
        (uint256 got, uint256 paid) = fl.take(id, t1, MAX);
        assertEq(got, qt, "quoteTake says what take does");
        assertEq(paid, qp);
        assertGe(paid, 1);
        assertGe(got, 1);
        assertLe(paid, debt, "P8: never more than the debt");
        if (off) {
            assertEq(paid, debt);
            assertLe(got, t1);
            assertEq(fl.loan(id).state, 3);
        } else {
            assertEq(got, t1);
        }
        assertGe(paid * shares, whole * got, "never under the price per share");
        if (!off) fl.take(id, MAX, MAX);
        assertEq(fl.loan(id).state, 3);
        assertEq(hub.outstanding(), 0);
    }

    /// P8's last rule, where it can bind: with a coarse collateral a debt of less than ONE raw share's price can be left by a
    /// partial take; the next take then gets exactly one share (never zero) for that dust, the rest goes back, the loan ends.
    /// (With sIMD's 24 decimals a raw share is worth ~1e-5 wei, so the debt always buys at least one share.)
    function test_P8_dustDebtBelowOneSharesPriceGetsOneShare() public {
        CoarseShare c = new CoarseShare();
        FixedLoans g = new FixedLoans(
            IMinterHub(address(hub)), IERC20(address(c)), treasury, Gov.tl(governor), 0.7e18,
            FixedLoans.Terms(14 days, 24 hours, 100, 3, 80_000, 6 hours, 72 hours, 5_000),
            FixedLoans.Limits(1_000_000e18, 1_000_000e18, 50e18, 7 days)
        );
        address borrower = makeAddr("borrower");
        c.mint(borrower, 100);
        usd.mint(address(this), 1_000e18);
        usd.approve(address(g), MAX);
        vm.warp(block.timestamp + 1 days);
        {
            bytes32 h_ = g.configHash();
            vm.prank(governor);
            g.affirm(h_);
        }
        vm.startPrank(borrower);
        c.approve(address(g), MAX);
        uint256 id = g.open(100, 0); // 70 imdUSD against 100 whole shares
        vm.stopPrank();
        vm.warp(block.timestamp + 15 days + 1);
        g.forfeit(id);
        vm.warp(block.timestamp + 12 hours + 1234); // a price per share that does not divide the debt
        FixedLoans.Loan memory l = g.loan(id);
        uint256 per = g.price(id) / 100;
        uint256 k = l.debt / (per + 1); // under the debt, leaving less than one share's price
        (, uint256 p1) = g.take(id, k, MAX);
        uint256 dust = g.loan(id).debt;
        assertGt(dust, 0);
        assertLt(dust, g.price(id) / g.loan(id).shares, "the debt left is below one share's price");
        (uint256 t2, uint256 p2,) = g.quoteTake(id, MAX);
        assertEq(t2, 1, "quote: one share, never zero");
        assertEq(p2, dust);
        (t2, p2) = g.take(id, MAX, MAX);
        assertEq(t2, 1);
        assertEq(p2, dust);
        assertEq(p1 + p2, l.lotDebt, "the lot brought exactly its debt");
        assertEq(c.balanceOf(borrower), 100 - k - 1, "the rest back to the borrower");
        assertEq(g.loan(id).state, 3);
    }
}
