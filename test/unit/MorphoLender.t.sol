// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {LenderBase} from "../utils/LenderBase.sol";
import {MorphoLender} from "../../src/morpho/MorphoLender.sol";
import {StockLiquidator} from "../../src/morpho/StockLiquidator.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {Governed} from "../../src/Governed.sol";
import {MarketParams, Market, Position, Id} from "../../src/vendor/morpho/IMorpho.sol";
import {MockERC20} from "../utils/Mocks.sol";
import {MockStockOracle} from "../utils/MockMorpho.sol";
import {Gov} from "../utils/Gov.sol";
import {Timelock} from "../../src/gov/Timelock.sol";

/// @notice The lender spoke's properties L1-L6, one named test per property, plus governance, the seeder
/// and our liquidator. Morpho is MockMorpho (Morpho Blue's accounting); the fork file runs the same against live Morpho.
contract MorphoLenderTest is LenderBase {
    // ------------------------------------------------------------------ L1 cap

    function test_L1_capBoundsEverySupply() public {
        _supply(0, 60_000e18);
        _supply(0, 40_000e18);
        assertApproxEqAbs(_principal(0), 100_000e18, 2, "100k less Morpho's rounding (reported)");
        uint256 over = 100_000e18 - _principal(0) + 1;
        vm.prank(allocator);
        vm.expectRevert(MorphoLender.OverCap.selector);
        lender.supply(0, over);
        vm.prank(governor);
        lender.lowerCap(1, 10_000e18);
        _supply(1, 10_000e18);
        over = 10_000e18 - _principal(1) + 1;
        vm.prank(allocator);
        vm.expectRevert(MorphoLender.OverCap.selector);
        lender.supply(1, over);
        // the hub's own caps hold on top: a hub cap under the lender's cap refuses the supply
        vm.prank(governor);
        hub.lowerCap(1, 110_000e18);
        vm.prank(allocator);
        vm.expectRevert(MinterHub.OverCap.selector);
        lender.supply(2, 1);
    }

    function testFuzz_L1_principalNeverAboveCap(uint256 a, uint256 b, uint128 lowered) public {
        a = bound(a, 1, 200_000e18);
        b = bound(b, 1, 200_000e18);
        vm.prank(allocator);
        try lender.supply(0, a) {} catch {}
        assertLe(_principal(0), _cap(0));
        vm.prank(governor);
        lender.lowerCap(0, lowered);
        uint256 before = _principal(0);
        vm.prank(allocator);
        try lender.supply(0, b) {
            assertLe(_principal(0), _cap(0), "a supply leaves principal <= cap");
        } catch {
            assertEq(_principal(0), before);
        }
    }

    /// Interest, donations on the lender's behalf, settle and pull never raise principal.
    function test_L1_onlyASupplyRaisesPrincipal() public {
        _supply(0, 50_000e18);
        _borrow(0, 1_000e18, 30_000e18);
        vm.prank(bob);
        morpho.supply(mp[0], 5_000e18, 0, address(lender), ""); // a donation into our position
        _pass(30 days);
        lender.settle(0);
        assertEq(_principal(0), 50_000e18 - _dust(), "settle never raises principal");
        vm.prank(stranger);
        lender.pull(0);
        assertLe(_principal(0), 50_000e18);
    }

    // ------------------------------------------------------------------ L2 approved markets only

    function test_L2_approveRefusesEveryBadMarket() public {
        MockERC20 other = new MockERC20("X", 18);
        MockERC20 tok = new MockERC20("T", 18);
        MockStockOracle o = _mockOracle(address(tok), address(usd));
        // not created in Morpho
        _refuse(MarketParams(address(usd), address(tok), address(o), address(irm), LLTV));
        // created, but no dead deposit / dead borrow
        MarketParams memory bare = MarketParams(address(usd), address(tok), address(o), address(irm), 0.77e18);
        morpho.createMarket(bare);
        _refuse(bare);
        // wrong loan token
        MockStockOracle o2 = _mockOracle(address(tok), address(other));
        MarketParams memory wrongLoan = MarketParams(address(other), address(tok), address(o2), address(irm), LLTV);
        morpho.createMarket(wrongLoan);
        _refuse(wrongLoan);
        // wrong loan token behind an oracle that claims ours, with the dead legs in place
        MockStockOracle liar = _mockOracle(address(tok), address(usd));
        // (LLTV 0.915: inside the JUMP rule APPROVE also checks, so only the loan token refuses it; an internal review)
        MarketParams memory otherLoan = MarketParams(address(other), address(tok), address(liar), address(irm), 0.915e18);
        other.mint(address(this), 1e18);
        tok.mint(address(this), 10e18);
        other.approve(address(seeder), 1e18);
        tok.approve(address(seeder), 10e18);
        seeder.create(otherLoan, 1e18, 10e18, 1e18);
        _refuse(otherLoan);
        // wrong rate model (none)
        MarketParams memory noIrm = MarketParams(address(usd), address(tok), address(o), address(0), LLTV);
        morpho.createMarket(noIrm);
        _refuse(noIrm);
        // an oracle that is not this market's StockOracle (another token), with the dead legs in place
        MockStockOracle o3 = _mockOracle(address(other), address(usd));
        MarketParams memory wrongOracle = MarketParams(address(usd), address(tok), address(o3), address(irm), 0.86e18);
        tok.mint(address(this), 10e18);
        _seedWith(wrongOracle);
        _refuse(wrongOracle);
        // already approved
        _refuse(mp[0]);
        // and a good one passes
        MarketParams memory good = MarketParams(address(usd), address(tok), address(o), address(irm), 0.915e18);
        _seedWith(good);
        _approve(good, 1_000e18);
        assertEq(lender.indexOf(_id(good)), 4);
    }

    /// The lender supplies only with the stored params; it holds no imdUSD and no allowance at rest; a stranger's supply
    /// on its behalf into an unapproved market gives nobody any lever over the lender.
    function test_L2_suppliesOnlyStoredParams_holdsNothing_allowancesSpent() public {
        vm.prank(allocator);
        vm.expectRevert(MorphoLender.OutOfBounds.selector);
        lender.supply(N, 1e18);
        vm.expectCall(address(morpho), abi.encodeCall(mm.supply, (mp[1], 7e18, 0, address(lender), "")));
        _supply(1, 7e18);
        assertEq(usd.balanceOf(address(lender)), 0);
        assertEq(usd.allowance(address(lender), address(morpho)), 0);
        assertEq(usd.allowance(address(lender), address(hub)), 0);
        // nothing outside Morpho, the hub, the Treasury gains from the lender: interest harvest goes to hub + Treasury
        _borrow(1, 1_000e18, 5e18);
        _pass(365 days);
        uint256 t0 = usd.balanceOf(treasury);
        uint256 r0 = hub.reserve();
        uint256 s0 = usd.balanceOf(stranger);
        vm.prank(stranger);
        lender.settle(1);
        assertGt(usd.balanceOf(treasury), t0);
        assertGt(hub.reserve(), r0);
        assertEq(usd.balanceOf(stranger), s0, "the caller gets nothing");
        assertEq(usd.balanceOf(address(lender)), 0);
        assertEq(usd.allowance(address(lender), address(hub)), 0);
    }

    function test_L2_onlyAllocatorOrSafeMovesMoney() public {
        vm.prank(stranger);
        vm.expectRevert(MorphoLender.NotOps.selector);
        lender.supply(0, 1e18);
        vm.prank(stranger);
        vm.expectRevert(MorphoLender.NotOps.selector);
        lender.withdraw(0, 1e18);
        vm.prank(governor);
        lender.supply(0, 1e18);
        vm.prank(governor);
        lender.revokeAllocator();
        vm.prank(allocator);
        vm.expectRevert(MorphoLender.NotOps.selector);
        lender.supply(0, 1e18);
    }

    // ------------------------------------------------------------------ L3 exit

    /// After the Safe lowers a cap to 0, anyone pulls what Morpho holds idle, in every bad hub and oracle state: hub row
    /// frozen, hub caps at 0, oracle unpriced. The rest waits for repayments; nothing mints.
    function test_L3_pullByAnyone_inEveryHubAndOracleState() public {
        _supply(0, 100_000e18);
        _borrow(0, 2_000e18, 70_000e18);
        vm.startPrank(governor);
        hub.freeze(1);
        hub.lowerCap(1, 0);
        hub.lowerExoticCap(0);
        hub.lowerTotalCap(0);
        lender.lowerCap(0, 0);
        vm.stopPrank();
        oracle[0].setUnpriced(true);
        vm.expectCall(address(hub), abi.encodeWithSelector(MinterHub.mint.selector), 0);
        vm.prank(stranger);
        uint256 burned = lender.pull(0);
        Market memory m = morpho.market(_id(mp[0]));
        assertEq(m.totalSupplyAssets, m.totalBorrowAssets, "all idle liquidity taken");
        assertApproxEqAbs(burned, 30_001e18, 1e18);
        assertEq(_row().outstanding, _principal(0) + _principal(1) + _principal(2), "hub outstanding == Sum principal");
        // alice repays; the next pull takes the rest
        uint256 owed = morpho.position(_id(mp[0]), alice).borrowShares;
        vm.prank(alice);
        morpho.repay(mp[0], 0, owed, alice, "");
        vm.prank(stranger);
        lender.pull(0);
        assertEq(_principal(0), 0);
        assertEq(_shares(0), 0, "a full exit leaves no shares behind");
        assertEq(_row().outstanding, 0);
    }

    function test_L3_withdrawToZeroByAllocator_andPullNeedsAnExcess() public {
        _supply(2, 40_000e18);
        vm.prank(stranger);
        assertEq(lender.pull(2), 0, "nothing above the cap: pull takes nothing");
        vm.prank(allocator);
        assertEq(lender.withdraw(2, 15_000e18), 15_000e18);
        vm.prank(allocator);
        lender.withdraw(2, type(uint256).max);
        assertEq(_principal(2), 0);
        assertEq(_row().outstanding, 0);
    }

    function testFuzz_L3_pullNeverRevertsWhenIdleAndExcessExist(uint256 x, uint256 debt, uint128 lowered, uint256 dt) public {
        x = bound(x, 1e18, 100_000e18);
        debt = bound(debt, 0, x / 2);
        dt = bound(dt, 0, 400 days);
        _supply(0, x);
        if (debt > 0) _borrow(0, 10_000e18, debt);
        _pass(dt);
        vm.prank(governor);
        lender.lowerCap(0, lowered);
        if (lowered % 2 == 0) {
            vm.prank(governor);
            hub.freeze(1);
        }
        vm.prank(stranger);
        lender.pull(0); // must not revert
        assertLe(_principal(0), _claimStored(0));
        if (_principal(0) > _cap(0)) {
            Market memory m = morpho.market(_id(mp[0]));
            assertEq(m.totalSupplyAssets, m.totalBorrowAssets, "an excess stays only while no liquidity is idle");
        }
    }

    // ------------------------------------------------------------------ L4 loss is seen

    /// A third party's liquidation realises bad debt in Morpho; `assets()` sees it at once; the next settle (anyone's)
    /// reports exactly the shortfall to the hub, and the core brake (`hub.unbacked`) reads it less the reserve.
    function test_L4_thirdPartyBadDebtReportedAtTheNextSettle() public {
        _supply(0, 100_000e18);
        _borrow(0, 100e18, 6_000e18); // limit 6,250 at $100
        uint256 before = lender.assets();
        (uint256 bad0,) = hub.lossOf(address(lender)); // Morpho's rounding at the supply (0 or 1 wei)
        _badDebtByOutsider(0, 40e36);
        uint256 lost = before - lender.assets();
        assertGt(lost, 2_000e18, "bad debt in Morpho lowers the lender's claim");
        (uint256 bad,) = hub.lossOf(address(lender));
        assertEq(bad, bad0, "not yet reported: Morpho has no hook");
        vm.prank(stranger);
        lender.settle(0);
        (bad,) = hub.lossOf(address(lender));
        assertEq(bad - bad0, lost, "reported at the next settle, exactly what assets() showed");
        assertLe(_principal(0), _claimStored(0));
        assertEq(hub.reserve(), 0);
        assertEq(hub.unbacked(), bad, "the core brake reads it");
        assertEq(_row().outstanding + _row().bad, 100_000e18, "used unchanged: a loss frees no room");
    }

    /// Our liquidator realises the loss and reports it in the same transaction.
    function test_L4_ourLiquidatorReportsInTheSameTransaction() public {
        _supply(0, 100_000e18);
        _borrow(0, 100e18, 6_000e18);
        oracle[0].set(40e36);
        uint256 floatBefore = usd.balanceOf(address(liq));
        vm.prank(operator);
        (uint256 seized, uint256 repaid) = liq.liquidate(mp[0], alice, 100e18, 0, 10_000e18);
        assertEq(seized, 100e18);
        assertEq(floatBefore - usd.balanceOf(address(liq)), repaid, "paid from the float");
        assertEq(stock[0].balanceOf(address(liq)), 100e18, "seized stock stays with the liquidator");
        (uint256 bad,) = hub.lossOf(address(lender));
        assertGt(bad, 2_000e18, "reported in the liquidation's own transaction");
        assertLe(_principal(0), _claimStored(0));
        assertEq(usd.allowance(address(liq), address(morpho)), 0);
    }

    /// `assets()` is exact at all times: before any accrual it equals the claim Morpho shows right after accruing.
    function testFuzz_L4_assetsExactBeforeAccrual(uint256 x, uint256 debt, uint256 dt, uint256 fee) public {
        x = bound(x, 4e18, 100_000e18);
        debt = bound(debt, 1e18, x / 2);
        dt = bound(dt, 1, 3 * 365 days);
        fee = bound(fee, 0, 0.25e18);
        _supply(0, x);
        _borrow(0, 10_000e18, debt);
        mm.setFee(mp[0], fee);
        _pass(dt);
        uint256 seen = lender.assets();
        uint256 c1 = _claimStored(1);
        uint256 c2 = _claimStored(2);
        morpho.accrueInterest(mp[0]);
        assertEq(seen, _claimStored(0) + c1 + c2);
    }

    /// Morpho rounds a supply or withdraw against the supplier: the lender reports that wei at once (principal <= claim
    /// after every call), and the next interest harvest covers it at the hub.
    function test_L4_roundingDustIsReportedThenHealedByInterest() public {
        vm.recordLogs();
        for (uint256 k; k < 20; ++k) {
            _supply(0, 1e18 + k * 7_777_777);
            assertLe(_principal(0), _claimStored(0));
            vm.prank(allocator);
            lender.withdraw(0, 333_333_333 + k);
            assertLe(_principal(0), _claimStored(0));
            _pass(1);
        }
        uint256 reports;
        uint256 dust;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 j; j < logs.length; ++j) {
            if (logs[j].emitter == address(lender) && logs[j].topics[0] == MorphoLender.LossReported.selector) {
                ++reports;
                dust += abi.decode(logs[j].data, (uint256));
            }
        }
        assertGt(reports, 0, "Morpho's rounding was reported");
        assertLt(dust, 100, "a few wei in all");
        _borrow(0, 1_000e18, 10e18);
        _pass(30 days);
        lender.settle(0);
        (uint256 bad,) = hub.lossOf(address(lender));
        assertEq(bad, 0, "interest covered the dust");
        assertEq(_row().outstanding, _principal(0) + _principal(1) + _principal(2));
    }

    /// P6 (a review before wave 7): a plain transfer to the lender is not an asset. Before the fix assets() counted
    /// the balance, so a donation of the loss hid an unreported shortfall from the keeper's assets() >= outstanding check.
    function test_P6_aDonationDoesNotHideAnUnreportedLoss() public {
        _supply(0, 100_000e18);
        _borrow(0, 100e18, 6_000e18);
        _badDebtByOutsider(0, 40e36);
        uint256 shortfall = _row().outstanding - lender.assets();
        assertGt(shortfall, 2_000e18, "the unreported loss shows");
        vm.prank(bob);
        usd.transfer(address(lender), shortfall); // a donation of exactly the loss
        assertEq(usd.balanceOf(address(lender)), shortfall);
        assertEq(_row().outstanding - lender.assets(), shortfall, "still shows: the balance is not counted");
        // settle reports it (the donation neither hides nor pays it), and the balance stays where it is
        lender.settle(0);
        (uint256 bad,) = hub.lossOf(address(lender));
        assertGe(bad, shortfall);
        assertEq(usd.balanceOf(address(lender)), shortfall, "no sweep: stuck, backs nothing");
    }

    /// The reserve-covered path through the lender (the covered-row rule): a Morpho loss is reported, the pooled reserve pays
    /// it (covered_s, still counted in used_s, out of unbacked()), later interest restores it (hub.restore re-mints into the
    /// reserve what it burned) and the lender burns as much; covered_s goes back to 0 and Σ principal == outstanding.
    function test_L4_reserveCoveredLoss_restoredByInterest_coveredBackToZero() public {
        _supply(0, 100_000e18);
        _borrow(0, 100e18, 6_000e18);
        faucet.mint(address(faucet), 5_000e18);
        faucet.pay(5_000e18); // a reserve (paid in earlier)
        uint256 used0 = _row().outstanding + _row().bad + _row().covered;
        _badDebtByOutsider(0, 40e36);
        uint256 lost = _row().outstanding - lender.assets();
        lender.settle(0);
        MinterHub.Spoke memory r = _row();
        assertApproxEqAbs(r.covered, lost, 1, "the reserve paid the reported loss");
        assertEq(r.bad, 0);
        assertEq(hub.unbacked(), 0, "a covered loss is out of unbacked()");
        assertEq(r.outstanding + r.bad + r.covered, used0, "used_s unchanged: it frees no room");
        (uint256 owed,) = hub.lossOf(address(lender));
        assertEq(owed, r.covered, "the spoke's own brake still sees it");
        uint256 reserve1 = hub.reserve();
        // interest: a borrower pays 10% a year on 60,000 for a year; settles harvest it
        oracle[0].set(PX);
        vm.startPrank(bob);
        morpho.supplyCollateral(mp[0], 1_000e18, bob, "");
        morpho.borrow(mp[0], 60_000e18, 0, bob, bob);
        vm.stopPrank();
        _pass(365 days);
        lender.settle(0);
        r = _row();
        assertEq(r.covered, 0, "covered_s back to 0");
        assertEq(hub.totalCovered(), 0);
        (owed,) = hub.lossOf(address(lender));
        assertEq(owed, 0);
        assertGe(hub.reserve(), reserve1 + lost - 1, "the reserve got back what it burned (plus its share of the rest)");
        assertEq(r.outstanding, _principal(0) + _principal(1) + _principal(2), "Sum principal == outstanding");
        assertLe(_principal(0), _claimStored(0));
    }

    // ------------------------------------------------------------------ L5 loss bound

    /// Every market loses everything it lent: what the lender leaves unbacked is at most Sum principal, at most Sum caps.
    function testFuzz_L5_lossBound(uint256 x0, uint256 x1, uint256 x2, uint256 crash) public {
        uint256[3] memory x = [bound(x0, 1e18, 100_000e18), bound(x1, 1e18, 100_000e18), bound(x2, 1e18, 100_000e18)];
        crash = bound(crash, 1, 50e36);
        uint256 supplied;
        for (uint256 i; i < N; ++i) {
            _supply(i, x[i]);
            supplied += x[i];
            uint256 coll = 100_000e18;
            uint256 debt = x[i] * 9 / 10;
            if (debt > coll * 100 * LLTV / 1e18 - 1e18) debt = coll * 100 * LLTV / 1e18 - 1e18;
            _borrow(i, coll, debt);
        }
        for (uint256 i; i < N; ++i) {
            oracle[i].set(crash);
            uint256 coll = morpho.position(_id(mp[i]), alice).collateral;
            vm.prank(outsider);
            try mm.liquidate(mp[i], alice, coll, 0, "") {} catch {}
            lender.settle(i);
        }
        (uint256 bad,) = hub.lossOf(address(lender));
        assertLe(bad, supplied, "lost <= what was supplied");
        assertLe(bad + _row().outstanding, 300_000e18, "<= Sum caps at the supplies");
        assertEq(bad + _row().outstanding, supplied, "the hub's used for the lender is exactly what it minted");
    }

    // ------------------------------------------------------------------ L6 interest never mints

    function test_L6_interestNeverMints() public {
        _supply(0, 50_000e18);
        _borrow(0, 1_000e18, 40_000e18);
        _pass(365 days);
        uint256 supply0 = usd.totalSupply();
        vm.expectCall(address(hub), abi.encodeWithSelector(MinterHub.mint.selector), 0);
        lender.settle(0);
        assertLe(usd.totalSupply(), supply0, "a harvest moves imdUSD, it never mints");
        uint256 got = usd.balanceOf(treasury) + hub.reserve();
        assertGt(got, 0);
        // the hub refusing every mint changes nothing for settle, withdraw, pull
        vm.prank(governor);
        hub.freeze(1);
        _pass(30 days);
        lender.settle(0);
        vm.prank(alice);
        morpho.repay(mp[0], 20_000e18, 0, alice, "");
        vm.prank(allocator);
        lender.withdraw(0, 10_000e18);
    }

    /// 50% to the reserve while it is under the largest cap, then 20% (the hub's number is the floor).
    function test_D8_reserveShare() public {
        assertEq(lender.reserveShareNow(), 5_000, "reserve 0 < largest cap");
        _supply(0, 50_000e18);
        _borrow(0, 1_000e18, 40_000e18);
        _pass(365 days);
        uint256 t0 = usd.balanceOf(treasury);
        lender.settle(0);
        uint256 toT = usd.balanceOf(treasury) - t0;
        assertApproxEqAbs(hub.reserve(), toT, 1, "half and half");
        vm.startPrank(governor);
        for (uint256 i; i < N; ++i) {
            lender.lowerCap(i, uint128(hub.reserve()));
        }
        vm.stopPrank();
        assertEq(lender.reserveShareNow(), 2_000, "reserve >= the largest cap: 20%");
        vm.prank(governor);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x41), uint16(3_000))); // SET_RESERVE_SHARE row 1
        _pass(48 hours);
        Gov.exec(address(hub), 0x41);
        assertEq(lender.reserveShareNow(), 3_000, "never under the hub's number");
    }

    // ------------------------------------------------------------------ governance

    function test_gov_raiseNeeds48h_lowerIsInstant_andAStrangerCannotUndoIt() public {
        uint8 k = RAISE_CAP;
        vm.prank(stranger);
        vm.expectRevert(Governed.NotGovernor.selector);
        Gov.tlOf(address(lender)).queue(address(lender), abi.encode(k, uint128(200_000e18)));
        vm.prank(governor);
        Gov.tlOf(address(lender)).queue(address(lender), abi.encode(k, uint128(200_000e18)));
        vm.expectRevert();
        Gov.exec(address(lender), k);
        _pass(48 hours);
        // the Safe lowers in the same block a stranger could apply the raise: the lower drops it first
        Gov.clear(address(lender));
        vm.prank(governor);
        lender.lowerCap(0, 5_000e18);
        vm.expectRevert(Timelock.NothingPending.selector);
        Gov.exec(address(lender), k);
        assertEq(_cap(0), 5_000e18);
        // lowerCap never reverts: a no-op raise-attempt, twice, at 0
        vm.startPrank(governor);
        Gov.clear(address(lender));
        lender.lowerCap(0, 9_000e18);
        assertEq(_cap(0), 5_000e18, "a lower never raises");
        Gov.clear(address(lender));
        lender.lowerCap(0, 0);
        Gov.clear(address(lender));
        lender.lowerCap(0, 0);
        Gov.clear(address(lender));
        lender.revokeAllocator();
        Gov.clear(address(lender));
        lender.revokeAllocator();
        Gov.cancel(address(lender), 0x05);
        vm.stopPrank();
        assertEq(_cap(0), 0);
        // a raise is a raise; a matured one applies by anyone
        vm.prank(governor);
        vm.expectRevert(MorphoLender.BadConfig.selector);
        Gov.tlOf(address(lender)).queue(address(lender), abi.encode(k + 1, uint128(1)));
        vm.prank(governor);
        Gov.tlOf(address(lender)).queue(address(lender), abi.encode(k + 1, uint128(150_000e18)));
        _pass(48 hours);
        Gov.execNotBy(stranger, address(lender), k + 1);
        assertEq(_cap(1), 150_000e18);
    }

    /// P9: `cancel(kind)` never reverts; the no-argument `cancel()` reverts SeveralPending while two kinds are pending (an
    /// incident batch uses `cancel(kind)`; documented in MorphoLender and GovernedByKind).
    function test_gov_cancelKindNeverReverts_cancelReverts_whileSeveralPending() public {
        vm.startPrank(governor);
        Gov.tlOf(address(lender)).queue(address(lender), abi.encode(RAISE_CAP, uint128(200_000e18)));
        Gov.tlOf(address(lender)).queue(address(lender), abi.encode(SET_ALLOCATOR, stranger));
        Gov.cancel(address(lender), RAISE_CAP);
        Gov.cancel(address(lender), RAISE_CAP); // nothing pending there: a no-op
        Gov.cancel(address(lender)); // one pending: cancels it
        Gov.cancel(address(lender)); // none: a no-op
        vm.stopPrank();
        assertEq(Gov.kinds(address(lender)), 0);
    }

    function test_gov_allocatorChangeIs48h() public {
        address next = makeAddr("next allocator");
        vm.prank(governor);
        Gov.tlOf(address(lender)).queue(address(lender), abi.encode(SET_ALLOCATOR, next));
        _pass(48 hours);
        Gov.exec(address(lender), SET_ALLOCATOR);
        assertEq(lender.allocator(), next);
        vm.prank(next);
        lender.supply(0, 1e18);
        // a revoke drops a matured SET_ALLOCATOR first: no stranger can apply it after the revoke
        vm.prank(governor);
        Gov.tlOf(address(lender)).queue(address(lender), abi.encode(SET_ALLOCATOR, stranger));
        _pass(48 hours);
        Gov.clear(address(lender));
        vm.prank(governor);
        lender.revokeAllocator();
        vm.expectRevert(Timelock.NothingPending.selector);
        Gov.exec(address(lender), SET_ALLOCATOR);
        assertEq(lender.allocator(), address(0));
    }

    // ------------------------------------------------------------------ seeder and liquidator

    function test_seeder_deadDepositAndDeadBorrow() public {
        Id id = _id(mp[0]);
        assertEq(morpho.position(id, lender.DEAD()).supplyShares, 1e24, "1 imdUSD on behalf of 0x...dEaD");
        Market memory m = morpho.market(id);
        assertGe(m.totalBorrowAssets, 1e18, "a permanent borrow above Morpho's 1e4 floor");
        address b = seeder.predict(mp[0], address(this), 1e18);
        assertEq(morpho.position(id, b).collateral, 10e18);
        (bool ok,) = b.call(abi.encodeWithSignature("anything()"));
        assertFalse(ok, "the dead borrower has no functions");
        vm.expectRevert(); // one per market (CREATE2 salt = id)
        this.seedAgain(mp[0]);
    }

    function seedAgain(MarketParams memory p) external {
        _seed(p);
    }

    function test_liquidator_onlyOperator_outputsOnlyOperatorAndTreasury() public {
        vm.prank(stranger);
        vm.expectRevert(StockLiquidator.NotOperator.selector);
        liq.liquidate(mp[0], alice, 1, 0, 1);
        vm.prank(stranger);
        vm.expectRevert(StockLiquidator.NotOperator.selector);
        liq.take(usd, 1);
        vm.prank(stranger);
        vm.expectRevert(StockLiquidator.NotGovernor.selector);
        liq.recover(usd, 1);
        // the operator takes seized stock only, never the float (an internal review, the operator-key bound)
        vm.prank(operator);
        vm.expectRevert(StockLiquidator.NotCollateral.selector);
        liq.take(usd, 1e18);
        stock[0].mint(address(liq), 1e18);
        vm.prank(operator);
        liq.take(stock[0], 1e18);
        assertEq(stock[0].balanceOf(operator), 1e18);
        vm.prank(governor);
        liq.recover(usd, 1e18);
        assertEq(usd.balanceOf(treasury), 1e18);
    }

    /// The liquidation goes through even if the market is not ours (the settle is only tried).
    function test_liquidator_settleCannotBlock() public {
        _supply(1, 10_000e18);
        _borrow(1, 100e18, 6_000e18);
        oracle[1].set(60e36);
        vm.prank(operator);
        liq.liquidate(mp[1], alice, 10e18, 0, 10_000e18);
        assertEq(stock[1].balanceOf(address(liq)), 10e18);
    }

    // ------------------------------------------------------------------ helpers

    function _refuse(MarketParams memory p) internal {
        vm.prank(governor);
        vm.expectRevert();
        Gov.tlOf(address(lender)).queue(address(lender), abi.encode(APPROVE, p, uint128(1_000e18)));
    }

    function _seedWith(MarketParams memory p) internal {
        _seed(p);
    }

    /// @dev Morpho's rounding against the lender at a supply (reported at once; 0 or 1 wei).
    function _dust() internal view returns (uint256) {
        return 50_000e18 - _principal(0) > 1 ? 0 : 50_000e18 - _principal(0);
    }
}
