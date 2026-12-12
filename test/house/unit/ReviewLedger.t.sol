// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LiquidatorCommon} from "../../../src/common/LiquidatorCommon.sol";
import {LedgerCommon} from "../../../src/common/LedgerCommon.sol";
import {ParametersCommon} from "../../../src/common/ParametersCommon.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Treasury} from "../../../src/house/Treasury.sol";
import {IERC3156FlashBorrower} from "@openzeppelin/contracts/interfaces/IERC3156FlashBorrower.sol";
import {ERC20FlashMint} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20FlashMint.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {CoreTest, RateDropper} from "./Core.t.sol";
import {System} from "../utils/System.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {ParametersBase} from "../../../src/house/ParametersBase.sol";
import {Parameters} from "../../../src/house/Parameters.sol";
import {Governed} from "../../../src/Governed.sol";
import {Ledger} from "../../../src/house/Ledger.sol";
import {LedgerBase} from "../../../src/house/LedgerBase.sol";
import {Liquidator} from "../../../src/house/Liquidator.sol";
import {ImdUSD} from "../../../src/ImdUSD.sol";
import {Pricer} from "../../../src/house/Pricer.sol";
import {SavingsVault} from "../../../src/SavingsVault.sol";
import {IFeed} from "../../../src/interfaces/IFeed.sol";
import {Adjust} from "../../../src/house/interfaces/IPositions.sol";
import {_pid} from "../utils/Pid.sol";
import {Gov} from "../../utils/Gov.sol";
import {Timelock} from "../../../src/gov/Timelock.sol";

/// @notice Regressions from an earlier internal review (ledger): L1, L2, I8, F3, M1, C1, C2, C4, liq L3, peg F2.
/// Each test FAILS before the fixes and PASSES after them.
contract ReviewLedgerTest is CoreTest {
    // ------------------------------------------------------------ L1: solvency before penalty

    /// In the band 100% <= CR < 1 + chop the collateral covers the debt: no bad debt, the bonus is what is left.
    function test_review_L1_shortfallBandBooksNoBadDebt() public {
        _open(alice, ETH, 10e18, 14_000e18, 0.05e18);
        _open(dave, ETH, 200e18, 50_000e18, 0.05e18);
        uint256 debt = ledger.debtOf(_pid(ETH, alice));
        ethMedian.set(1470e18);
        ethSpot.set(1470e18); // 10 ETH = $14,700 > debt (CR ~104.9%) but < debt x 1.1
        uint256 worth = Math.mulDiv(10e18, 1470e18, 1e18);
        assertGt(worth, debt);
        uint256 dBefore = weth.balanceOf(dave);
        vm.prank(dave);
        (uint256 repaid, uint256 seized, uint256 bad) = liquidator.liquidate(_pid(ETH, alice));
        assertEq(seized, 10e18, "whole position seized");
        assertEq(repaid, debt, "the collateral's worth repays the debt first");
        assertEq(bad, 0, "no bad debt while collateral >= debt");
        (,,,, uint128 badDebt) = ledger.ilkState(ETH);
        assertEq(badDebt, 0);
        assertEq(ledger.totalBadDebt(), 0);
        // The bonus is only what is left over the debt: seized - debt/price, split cut/chip/payer as usual.
        uint256 bonus = seized - Math.mulDiv(debt, 1e18, 1470e18);
        uint256 cut = weth.balanceOf(address(treasury));
        assertApproxEqAbs(cut, bonus / 2, 2, "Treasury takes its cut of the LEFTOVER only");
        assertEq(weth.balanceOf(dave) - dBefore, seized - cut, "payer + marker get the rest");
        // The liquidator still gains: worth - debt - cut, well above zero.
        assertGt(Math.mulDiv(seized - cut, 1470e18, 1e18), repaid);
        _assertSupply();
    }

    /// Below 100% the Treasury is paid nothing: its cut would be collateral it cannot burn against the hole.
    function test_review_L1_underwaterPaysNoTreasuryCut() public {
        uint256 fee = _uf(ETH, 14_000e18, 0.05e18);
        _open(alice, ETH, 10e18, 14_000e18, 0.05e18);
        _open(dave, ETH, 200e18, 50_000e18, 0.05e18);
        ethMedian.set(1200e18);
        ethSpot.set(1200e18);
        uint256 dBefore = weth.balanceOf(dave);
        vm.prank(dave);
        (uint256 repaid, uint256 seized, uint256 bad) = liquidator.liquidate(_pid(ETH, alice));
        assertEq(repaid, 12_000e18, "min(debt, collateral x price)");
        assertEq(bad, 14_000e18 + fee - 12_000e18);
        assertEq(seized, 10e18);
        assertEq(weth.balanceOf(address(treasury)), 0, "no cut");
        assertEq(weth.balanceOf(dave) - dBefore, 10e18, "payer takes everything for the $12,000 he burned");
        assertLe(ledger.totalBadDebt(), bad, "booked, then covered in the same tx as far as the Treasury could");
        _assertSupply();
    }

    // ------------------------------------------------------------ M1: seal() is one-shot

    function test_review_M1_sealTwiceReverts() public {
        assertTrue(params.sealed_());
        uint256 at = params.sealedAt();
        vm.warp(block.timestamp + 3 days);
        vm.expectRevert(ParametersCommon.Sealed.selector);
        params.seal();
        assertEq(params.sealedAt(), at, "listedAt (and every type's base-rate start) unchanged");
    }

    // ------------------------------------------------------------ L2: clear does not renew the grace

    function test_review_L2_clearDoesNotRenewTheGrace() public {
        _open(alice, SIMD, 1_000e18, 2_900e18, 0.05e18); // $5,000 vs 2,900: CR 172%
        _open(dave, ETH, 100e18, 50_000e18, 0.05e18);
        simdFeed.set(4e18); // CR 138% < 170%
        vm.prank(dave);
        liquidator.bark(_pid(SIMD, alice));
        uint256 t0 = vm.getBlockTimestamp();
        (, uint64 end,) = liquidator.graces(_pid(SIMD, alice));
        assertEq(end, t0 + 6 hours);
        vm.warp(t0 + 6 hours - 1);
        _refresh();
        // Alice tops up to exactly healthy and clears the mark.
        vm.prank(alice);
        ledger.open(SIMD, 0, Adjust(240e18, 0, 0, 0, 0, false, type(uint256).max, address(0)));
        liquidator.clear(_pid(SIMD, alice));
        (uint64 at,) = liquidator.marks(_pid(SIMD, alice));
        assertEq(at, 0, "mark gone");
        // A hair lower and she is unhealthy again; the new mark inherits the OLD grace end (t0 + 6h).
        simdFeed.set(3.9e18);
        vm.warp(t0 + 6 hours);
        _refresh();
        vm.prank(dave);
        liquidator.bark(_pid(SIMD, alice));
        (, end,) = liquidator.graces(_pid(SIMD, alice));
        assertEq(end, t0 + 6 hours, "inherited: the grace already ran");
        vm.prank(dave);
        (uint256 repaid,,) = liquidator.bite(_pid(SIMD, alice));
        assertGt(repaid, 0, "bitten at once, no second 6h");
    }

    /// The memory lasts a mark's lifetime: a position unmarked for 24h gets a fresh grace.
    function test_review_L2_graceMemoryExpiresWithTheMark() public {
        _open(alice, SIMD, 1_000e18, 2_900e18, 0.05e18);
        _open(dave, ETH, 100e18, 50_000e18, 0.05e18);
        simdFeed.set(4e18);
        vm.prank(dave);
        liquidator.bark(_pid(SIMD, alice));
        uint256 t0 = vm.getBlockTimestamp();
        vm.prank(alice);
        ledger.open(SIMD, 0, Adjust(240e18, 0, 0, 0, 0, false, type(uint256).max, address(0)));
        liquidator.clear(_pid(SIMD, alice));
        vm.warp(t0 + 24 hours + 1);
        _refresh();
        simdFeed.set(3.9e18);
        vm.prank(dave);
        liquidator.bark(_pid(SIMD, alice));
        uint256 t1 = vm.getBlockTimestamp();
        vm.prank(dave);
        vm.expectRevert(abi.encodeWithSelector(Liquidator.InGrace.selector, t1 + 6 hours));
        liquidator.bite(_pid(SIMD, alice));
    }

    // ------------------------------------------------------------ I8: the mark's 24h count priced time only

    function test_review_I8_markClockPausesWhileUnpriced() public {
        _open(alice, SIMD, 1_000e18, 2_900e18, 0.05e18);
        _open(dave, ETH, 100e18, 50_000e18, 0.05e18);
        simdFeed.set(4e18);
        vm.prank(dave);
        liquidator.bark(_pid(SIMD, alice));
        uint256 t0 = vm.getBlockTimestamp();
        assertEq(liquidator.markExpiresAt(_pid(SIMD, alice)), t0 + 24 hours);
        uint256 snap = vm.snapshotState();

        // Feeds stale from t0+1h to t0+23h, recorded by `tick`: the mark lives 22h longer.
        vm.warp(t0 + 1 hours);
        simdFeed.setStale(true);
        liquidator.tick(SIMD);
        (uint64 since,) = liquidator.clocks(SIMD);
        assertEq(since, t0 + 1 hours);
        vm.warp(t0 + 23 hours);
        _refresh();
        liquidator.tick(SIMD);
        (since, ) = liquidator.clocks(SIMD);
        assertEq(since, 0);
        assertEq(liquidator.markExpiresAt(_pid(SIMD, alice)), t0 + 24 hours + 22 hours);
        vm.warp(t0 + 25 hours);
        _refresh();
        vm.prank(dave);
        (uint256 repaid,,) = liquidator.bite(_pid(SIMD, alice));
        assertGt(repaid, 0, "25h of wall clock, 3h of priced time: the mark is live");

        // Control: with nobody ticking, the same wall clock expires the mark.
        vm.revertToState(snap);
        vm.warp(t0 + 25 hours);
        _refresh();
        vm.prank(dave);
        vm.expectRevert(LiquidatorCommon.MarkExpired.selector);
        liquidator.bite(_pid(SIMD, alice));
    }

    // ------------------------------------------------------------ F3: bad debt keeps its line room, unbacked() + brake

    /// a review before wave 6: the house brake is "any loss" (`LedgerBase._checkBrake`); the 1% unbacked-brake knob
    /// has no reader here, so its kind is refused at propose (as kinds 4 and 14) and its instant lower is gone.
    function test_review_F3_unreadBrakeKnobIsRefused() public {
        uint8 k = params.SET_UNBACKED_BRAKE();
        uint8 batch = params.BATCH();
        vm.prank(governor);
        vm.expectRevert(ParametersCommon.UnknownKind.selector);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, uint64(0.02e18)));
        bytes[] memory items = new bytes[](1);
        items[0] = abi.encode(k, uint64(0.02e18));
        vm.prank(governor);
        vm.expectRevert(ParametersCommon.UnknownKind.selector);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(batch, items));
    }

    function test_review_F3_lowerLineInstantForEveryType() public {
        uint128 before = params.risk(SIMD).line;
        vm.expectRevert(Governed.NotGovernor.selector);
        params.lowerLine(SIMD, before - 1);
        vm.prank(governor);
        // not a lowering = a no-op, never a revert (the value stands; checked below)
        params.lowerLine(SIMD, before);
        vm.prank(governor);
        vm.expectRevert(ParametersCommon.UnknownIlk.selector);
        params.lowerLine("NOPE", 0);
        vm.prank(governor);
        params.lowerLine(SIMD, 0);
        assertEq(params.risk(SIMD).line, 0);
        vm.prank(bob);
        vm.expectRevert(LedgerCommon.CeilingExceeded.selector);
        ledger.open(SIMD, 0, Adjust(1_000e18, 1_000e18, 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        assertEq(params.risk(ETH).line, 1_000_000e18, "other types untouched");
    }

    // ------------------------------------------------------------ gov L2: a stale proposal cannot be applied

    function test_review_govL2_staleProposalExpires() public {
        uint256 lull0 = params.maxLull();
        bytes memory raise = abi.encode(params.SET_MAX_LULL(), uint64(2 hours)); // (the unbacked brake until wave 6)
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), raise);
        uint256 eta = Gov.eta(address(params));
        assertEq(eta, block.timestamp + 48 hours);
        // Applicable through the whole 7 days past the ETA...
        vm.warp(eta + 7 days);
        uint256 snap = vm.snapshotState();
        Gov.exec(address(params));
        assertEq(params.maxLull(), 2 hours);
        // ...and not one second later.
        vm.revertToState(snap);
        vm.warp(eta + 7 days + 1);
        vm.expectRevert(abi.encodeWithSelector(Timelock.Expired.selector, eta));
        Gov.exec(address(params));
        assertEq(params.maxLull(), lull0, "unchanged");
        assertEq(Gov.eta(address(params)), eta, "still occupies the slot: the governor must cancel it");
        vm.prank(governor);
        Gov.cancel(address(params));
        assertEq(Gov.eta(address(params)), 0);
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), raise);
        vm.warp(vm.getBlockTimestamp() + 48 hours); // (via_ir caches block.timestamp across the warps above)
        Gov.exec(address(params));
        assertEq(params.maxLull(), 2 hours, "a fresh proposal runs its own 48h and applies");
    }

    // ------------------------------------------------------------ peg F2: keeper cap lowers at once

    // ------------------------------------------------------------ C1: upfront fee after the last borrower closes

    function test_review_C1_upfrontFeeSurvivesTheLastClose() public {
        _open(bob, ETH, 10e18, 10_000e18, 0.10e18);
        vm.warp(block.timestamp + 1 days);
        _refresh();
        uint256 owed = ledger.debtOf(_pid(ETH, bob));
        deal(address(usd), bob, owed, true);
        vm.prank(bob);
        ledger.open(ETH, 0, Adjust(0, -int256(owed), 0, 0, 0, false, type(uint256).max, address(0)));
        (uint128 d,, uint256 w,,) = ledger.ilkState(ETH);
        assertEq(w, 0, "no borrower left");
        assertGt(d, 0, "the aggregate keeps its rounding residue");
        // The fee must read the opener's own rate, not residue-average zero.
        assertEq(ledger.upfrontFeeFor(ETH, 10_000e18, 0.05e18), _premium(10_000e18, 0.05e18));
        uint256 t0 = _treasuryEarned();
        _open(carol, ETH, 10e18, 10_000e18, 0.05e18);
        assertEq(_treasuryEarned() - t0, _premium(10_000e18, 0.05e18));
    }

    // ------------------------------------------------------------ C4: a raise inside the cooldown is charged

    function test_review_C4_raiseInsideCooldownPaysPremium() public {
        _open(bob, ETH, 100e18, 100_000e18, 0.01e18); // the market sits at 1%
        _open(alice, ETH, 10e18, 10_000e18, 0.01e18);
        uint256 d0 = ledger.debtOf(_pid(ETH, alice));
        uint256 avg0 = _avgRate(ETH);
        vm.prank(alice);
        ledger.setRate(_pid(ETH, alice), 1e18, 0, 0); // to 100%: on main free, and the type's average jumps 10x
        assertEq(ledger.debtOf(_pid(ETH, alice)), d0 + _premium(d0, 0.01e18), "7 days at the old rate on the debt");
        assertGt(_avgRate(ETH), avg0 * 9, "the average still moves: the raise is priced, not refused");
        // After the cooldown a raise is free (as before).
        _open(carol, ETH, 10e18, 1_000e18, 0.02e18);
        vm.warp(block.timestamp + 7 days);
        _refresh();
        uint256 c0 = ledger.debtOf(_pid(ETH, carol));
        vm.prank(carol);
        ledger.setRate(_pid(ETH, carol), 0.5e18, 0, 0);
        assertEq(ledger.debtOf(_pid(ETH, carol)), c0, "no cooldown running: free");
    }

    // ------------------------------------------------------------ C2: the premium follows top-ups through the cooldown

    function test_review_C2_topUpInsideCooldownPaysTheOldRate() public {
        _open(bob, ETH, 100e18, 100_000e18, 0.01e18); // market at 1%
        _open(alice, ETH, 20e18, 10_000e18, 0.10e18);
        uint256 d0 = ledger.debtOf(_pid(ETH, alice));
        vm.prank(alice);
        ledger.setRate(_pid(ETH, alice), 0.01e18, 0, 0); // charged: 7 days at 10%
        uint256 d1 = ledger.debtOf(_pid(ETH, alice));
        assertEq(d1, d0 + _premium(d0, 0.10e18));
        assertEq(ledger.position(_pid(ETH, alice)).premiumRate, 0.10e18);
        // Topping up inside the cooldown pays the upfront fee AND 7 days at the OLD 10% on the addition.
        uint256 fee = _uf(ETH, 5_000e18, 0);
        vm.prank(alice);
        ledger.open(ETH, 0, Adjust(0, 5_000e18, 0, 0, 0, false, type(uint256).max, address(0)));
        assertEq(ledger.debtOf(_pid(ETH, alice)), d1 + 5_000e18 + fee + _premium(5_000e18, 0.10e18));
        // Past the cooldown the memory is spent.
        vm.warp(block.timestamp + 7 days);
        _refresh();
        ledger.accrue(ETH); // the fee view reads the average at the last accrual, as adjust will
        uint256 d2 = ledger.debtOf(_pid(ETH, alice));
        uint256 fee2 = _uf(ETH, 1_000e18, 0);
        vm.prank(alice);
        ledger.open(ETH, 0, Adjust(0, 1_000e18, 0, 0, 0, false, type(uint256).max, address(0)));
        assertEq(ledger.debtOf(_pid(ETH, alice)), d2 + 1_000e18 + fee2, "only the upfront fee");
        _assertSupply();
    }

    /// The PoC's shape: a dust reopen at the lower rate, then a top-up, costs what one reopen of the whole amount does.
    function test_review_C2_dustReopenThenTopUpPaysTheWholePremium() public {
        RateDropper x = _dropper(0.10e18);
        uint256 d0 = ledger.debtOf(_pid(ETH, address(x)));
        // The dropper needs its upfront fee's worth of imdUSD to repay in full: from another borrower at 1% (the market).
        _open(dave, ETH, 10e18, 1_000e18, 0.01e18);
        uint256 short = d0 - usd.balanceOf(address(x));
        vm.prank(dave);
        usd.transfer(address(x), short);
        uint256 t0 = _treasuryEarned();
        // Repay to zero and reopen 100 (dust) at 1%, then top up the rest, all inside the cooldown.
        vm.startPrank(address(x));
        usd.approve(address(ledger), type(uint256).max); // HOUSE: the Ledger collects the repayment
        ledger.open(ETH, 0, Adjust(0, -int256(d0), 0, 0, 0, false, type(uint256).max, address(0)));
        ledger.open(ETH, 0, Adjust(0, 100e18, 0.01e18, 0, 0, false, type(uint256).max, address(0)));
        ledger.open(ETH, 0, Adjust(0, int256(d0 - 100e18), 0, 0, 0, false, type(uint256).max, address(0)));
        vm.stopPrank();
        uint256 premium = _premium(100e18, 0.10e18) + _premium(d0 - 100e18, 0.10e18);
        assertApproxEqAbs(premium, _premium(d0, 0.10e18), 2, "~ the premium on the whole amount");
        uint256 upfront = _premium(100e18, 0.01e18); // both the reopen and the top-up pay the type's average (~1%)
        uint256 minted = _treasuryEarned() - t0;
        assertGe(minted, premium, "at least the whole premium was minted");
        assertLt(minted, premium + _premium(d0, 0.01e18) + upfront + 2, "plus the upfront fees at ~1%, nothing more");
        _assertSupply();
    }

    // ------------------------------------------------------------ liq L3: payout on a type without a live leg

    // ------------------------------------------------------------ cross-stream (integration of the earlier review's fix streams)

}
