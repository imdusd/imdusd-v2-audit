// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {BackstopCommon} from "../../../src/common/BackstopCommon.sol";
import {PricerOracleCommon} from "../../../src/common/PricerOracleCommon.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BackstopBase, BToken} from "./Backstop.t.sol";
import {HouseRig} from "../utils/HouseRig.sol";
import {Backstop} from "../../../src/house/backstop/Backstop.sol";
import {PricerOracle} from "../../../src/house/backstop/PricerOracle.sol";
import {Gov} from "../../utils/Gov.sol";

/// Goal-2 M05-1/2/3: the edge sleeve's first-loss wait, at sleeve level.
/// PROPERTY (P2, house-first-loss): a withdrawal request is payable at t iff no edge bad debt is booked at t, t >= its
/// maturity m, and t < E, where E folds every wait IN ORDER: E starts at m + CLAIM_WINDOW, and each wait [s, f) (a maximal
/// interval with `owedBadDebt() != 0`, of non-zero length) with f >= m and s < E (the request was still claimable when the
/// wait began, or matured during it) sets E = max(E, f + CLAIM_WINDOW). However the wait ended.
/// SIBLING ROUTES (every writer of what `owedBadDebt` reads, every way a wait opens or ends):
///   opens:  LedgerSettlement.liquidatePosition (bad != 0), LedgerSettlement.writeOff, Backstop.addIlk (re-listing a type
///           with booked bad debt: ADD_SLEEVE_ILK, applied by anyone)
///   ends:   Ledger._report (inside reportLoss, anyone), Ledger.cover (anyone, the sleeve's coverBadDebt in or outside a
///           report, the Treasury's coverBadDebt), Backstop.disableIlk (the Safe's disableSleeveIlk, instant)
///   reads:  Backstop.withdraw (the window), owedBadDebt/netVested/nav/_lossOverRoom (amounts, not the window)
/// The unit model below drives every route on the sleeve's side with two edge types; the house rig runs them on the real
/// Ledger, Liquidator, Treasury and PricerOracle. Every test here was run on the code before the fix: the M05 proofs and
/// the model FAIL there.
contract Goal2EdgeWaitUnit is BackstopBase {
    Backstop e2;
    BToken s2;
    bytes32 constant B = "B";

    function setUp() public override {
        super.setUp();
        s2 = new BToken("s2");
        oracle.set(address(s2), 5e18, 5.2e18);
        e2 = new Backstop(IERC20(address(usd)), ledger, oracle, true, "e2", "e2");
        ledger.addSleeve(address(e2));
        e2.wire(address(liq), address(this), address(seller));
        e2.addIlk(SIMD, address(simd), 30_000e18, 10_000e18, uint128(10_000e18) / 1 days);
        e2.addIlk(B, address(s2), 30_000e18, 10_000e18, uint128(10_000e18) / 1 days);
        e2.seal();
        address[3] memory us = [alice, bob, eve];
        for (uint256 i; i < 3; ++i) {
            vm.prank(us[i]);
            usd.approve(address(e2), type(uint256).max);
            _deposit(e2, us[i], 100_000e18);
        }
        _go(3 days);
        for (uint256 i; i < 3; ++i) e2.realize(us[i]);
        usd.mint(address(this), 10_000_000e18);
    }

    /// @dev Time moves through vm.getBlockTimestamp(): under solc via-IR a function's `block.timestamp` is read once, so
    /// forge-std's skip() loops reuse it.
    function _go(uint256 dt) internal {
        vm.warp(vm.getBlockTimestamp() + dt);
    }

    // ------------------------------------------------------------------ M05 proofs (regressions)

    /// M05-1 (math item shape a): a later, disjoint, 12-second wait inside the window the first report granted keeps it.
    function test_M05_1_disjointShortWaitKeepsTheEarlierWindow() public {
        _deposit(edgeS, alice, 10_000e18);
        _deposit(edgeS, bob, 10_000e18);
        _go(3 days);
        edgeS.realize(alice);
        edgeS.realize(bob);
        uint256 sh = edgeS.balanceOf(alice);
        vm.prank(alice);
        edgeS.requestWithdraw(sh);
        uint256 m = vm.getBlockTimestamp() + 7 days;
        _go(6 days);
        ledger.setBad(SIMD, 100e18); // wait 1
        _go(2 days + 12 hours); // m + 1.5d
        edgeS.coverBadDebt(SIMD); // report ends wait 1
        assertEq(edgeS.owedEndedAt(), m + 1.5 days);
        _go(1 days); // m + 2.5d: past her own end, inside wait 1's window
        ledger.setBad(SIMD, 1e18); // wait 2 holds her
        vm.prank(alice);
        vm.expectRevert(Backstop.FirstLossOwed.selector);
        edgeS.withdraw(alice);
        _go(12);
        edgeS.coverBadDebt(SIMD); // ends wait 2
        _go(12);
        vm.prank(alice);
        edgeS.withdraw(alice);
    }

    /// M05-2: two types; A reported mid-wait, re-booked and reported while B bridges: the unbroken wait keeps its start.
    function test_M05_2_twoTypeChainKeepsItsStart() public {
        uint256 sh = e2.balanceOf(alice);
        vm.prank(alice);
        e2.requestWithdraw(sh);
        uint256 mm = vm.getBlockTimestamp() + 7 days;
        _go(8 days); // mm + 1d: claimable
        ledger.setBad(SIMD, 1e18); // the wait begins
        _go(2 days);
        ledger.setBad(B, 1e18);
        _go(1 hours);
        e2.coverBadDebt(SIMD);
        _go(1 hours);
        ledger.setBad(SIMD, 1e18);
        _go(1 hours);
        e2.coverBadDebt(SIMD);
        _go(1 hours);
        e2.coverBadDebt(B); // the wait (mm + 1d .. now) ends
        assertEq(e2.owedStartedAt(), mm + 1 days, "chain start kept");
        _go(12);
        vm.prank(alice);
        e2.withdraw(alice);
    }

    // ------------------------------------------------------------------ the model, every route

    uint256[3] mat;
    uint256[3] curEnd;
    bool blocked;
    uint256 blkStart;
    uint256 probes;
    uint256 wrong;
    uint256 reachHeld; // probes inside a window only a wait gave
    uint256[4] endedBy; // waits ended per route: 0 report, 1 stranger cover, 2 sleeve cover outside a report, 3 disable

    function _users() internal view returns (address[3] memory) {
        return [alice, bob, eve];
    }

    /// After every act: fold the sleeve-level wait into each request's window, exactly as the PROPERTY states.
    function _observe() internal {
        bool owed = e2.owedBadDebt() != 0;
        if (owed && !blocked) {
            blocked = true;
            blkStart = vm.getBlockTimestamp();
        } else if (!owed && blocked) {
            blocked = false;
            if (blkStart < vm.getBlockTimestamp()) {
                for (uint256 u; u < 3; ++u) {
                    if (mat[u] == 0) continue;
                    if (blkStart < curEnd[u] && vm.getBlockTimestamp() >= mat[u] && vm.getBlockTimestamp() + 2 days > curEnd[u]) {
                        curEnd[u] = vm.getBlockTimestamp() + 2 days;
                    }
                }
            }
        }
    }

    function _probe() internal {
        address[3] memory us = _users();
        for (uint256 u; u < 3; ++u) {
            if (mat[u] == 0) continue;
            bool expect = !blocked && vm.getBlockTimestamp() >= mat[u] && vm.getBlockTimestamp() < curEnd[u];
            uint256 snap = vm.snapshotState();
            vm.prank(us[u]);
            (bool ok,) = address(e2).call(abi.encodeCall(BackstopCommon.withdraw, (us[u])));
            vm.revertToState(snap);
            ++probes;
            if (expect && vm.getBlockTimestamp() >= mat[u] + 2 days) ++reachHeld;
            if (ok != expect) ++wrong;
        }
    }

    function _act(uint256 r) internal {
        uint256 act = r % 9;
        bytes32 ilk = (r >> 4) & 1 == 0 ? SIMD : B;
        (,,,, uint128 bad) = ledger.ilkState(ilk);
        bool before = e2.owedBadDebt() != 0;
        (,,, bool listed) = e2.ilks(ilk);
        uint256 route = 4;
        if (act < 3) {
            ledger.setBad(ilk, bad + 1e18); // a liquidation / write-off books bad debt
        } else if (act == 3 && bad != 0) {
            if (listed) e2.coverBadDebt(ilk); // (a disabled type: the Treasury's catch of UnknownIlk) // reportLoss: the sleeve's cover inside the report, then _report clears the rest
            ledger.setBad(ilk, 0);
            route = 0;
        } else if (act == 4 && bad != 0) {
            ledger.cover(ilk, bad); // anyone burns their own imdUSD (Ledger.cover, no access control)
            route = 1;
        } else if (act == 5 && bad != 0 && listed) {
            ledger.setReporting(false);
            e2.coverBadDebt(ilk); // the sleeve's permissionless cover outside a report
            ledger.setReporting(true);
            route = 2;
        } else if (act == 6) {
            if (listed) {
                e2.disableIlk(ilk); // the Safe's instant disableSleeveIlk (Parameters = this)
                route = 3;
            } else {
                e2.addIlk(ilk, ilk == SIMD ? address(simd) : address(s2), 30_000e18, 0, 0); // ADD_SLEEVE_ILK re-list
            }
        } else if (act == 7) {
            // a liquidation's own report in the same transaction: a zero-length wait that held nobody
            ledger.setBad(ilk, bad + 1e18);
            _observe();
            if (listed) e2.coverBadDebt(ilk);
            ledger.setBad(ilk, bad);
        } else if (act == 8) {
            // a new or renewed request (re-queue restarts the 7 days and the window)
            uint256 u = (r >> 8) % 3;
            address who = _users()[u];
            uint256 sh = e2.balanceOf(who);
            if (sh != 0) {
                vm.prank(who);
                e2.requestWithdraw(mat[u] == 0 ? sh : 0);
                mat[u] = vm.getBlockTimestamp() + 7 days;
                curEnd[u] = mat[u] + 2 days;
            }
        }
        if (route < 4 && before && e2.owedBadDebt() == 0) ++endedBy[route];
        _observe();
    }

    function _run(uint256 seed) internal {
        uint256 ash = e2.balanceOf(alice);
        vm.prank(alice);
        e2.requestWithdraw(ash);
        mat[0] = vm.getBlockTimestamp() + 7 days;
        curEnd[0] = mat[0] + 2 days;
        _go(uint256(keccak256(abi.encode(seed, "s"))) % 8 days);
        for (uint256 i; i < 18; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            _go((r >> 128) % 3 == 0 ? 12 : 12 + (r >> 8) % 2 days);
            _act(r);
            _probe();
        }
    }

    function _reset() internal {
        delete mat;
        delete curEnd;
        blocked = false;
        blkStart = 0;
    }

    function test_modelSeeds() public {
        for (uint256 s; s < 150; ++s) {
            uint256 snap = vm.snapshotState();
            _run(s);
            (uint256 p, uint256 w, uint256 h) = (probes, wrong, reachHeld);
            uint256[4] memory e = endedBy;
            vm.revertToState(snap);
            (probes, wrong, reachHeld) = (p, w, h);
            endedBy = e;
            _reset();
        }
        assertGt(reachHeld, 50, "reach: windows only a wait gave");
        for (uint256 i; i < 4; ++i) assertGt(endedBy[i], 10, "reach: every route that ends a wait");
        assertEq(wrong, 0, "withdraw disagrees with the model (P2)");
    }

    function testFuzz_model(uint256 seed) public {
        _run(seed);
        assertEq(wrong, 0, "withdraw disagrees with the model (P2)");
    }
}

/// The same property on the real Ledger, Liquidator, Treasury and PricerOracle (the M05 proofs + the governance routes).
contract Goal2EdgeWaitHouse is HouseRig {
    address frank = makeAddr("frank");
    uint256 ic;

    function setUp() public {
        _setUpHouse();
    }

    function _refuse() internal {
        vm.mockCall(
            address(oracle),
            abi.encodeWithSelector(PricerOracleCommon.priceOf.selector, address(simd)),
            abi.encode(uint256(1.5e18), uint256(1.9e18), false)
        );
    }

    function _heldRequest() internal {
        _fund(dave, 40_000e18);
        _fund(eve, 40_000e18);
        _fund(carol, 6_000e18);
        _fund(frank, 100e18);
        vm.prank(carol);
        edge.deposit(6_000e18, carol);
        vm.prank(frank);
        usd.approve(address(edge), type(uint256).max);
        vm.prank(frank);
        edge.deposit(100e18, frank);
        _skip(3 days);
        edge.realize(carol);
        edge.realize(frank);
        uint256 ia = _open(alice, SIMD, 2_000e18, 5_000e18, 0.05e18);
        simdFeed.set(4e18);
        vm.prank(dave);
        liquidator.liquidate(ia);
        assertGt(edge.coll(address(simd)), 0, "premise: the sleeve holds sIMD");
        uint256 fs = edge.balanceOf(frank);
        vm.prank(frank);
        edge.requestWithdraw(fs);
        _skip(7 days + 1 days);
        simdFeed.set(5e18);
        uint256 ib = _open(bob, SIMD, 3_000e18, 6_000e18, 0.05e18);
        ic = _open(alice, SIMD, 3_000e18, 6_000e18, 0.05e18);
        simdFeed.set(1.5e18);
        _liq(ib);
        vm.prank(frank);
        vm.expectRevert(Backstop.FirstLossOwed.selector);
        edge.withdraw(frank);
    }

    function _liq(uint256 id) internal {
        _refuse();
        vm.prank(eve);
        liquidator.liquidate(id);
        assertGt(ledger.totalBadDebt(), 0, "premise: bad debt booked, the report waits");
        assertGt(edge.owedBadDebt(), 0);
    }

    function _frankExits(string memory what) internal {
        vm.prank(frank);
        (bool ok, bytes memory err) = address(edge).call(abi.encodeCall(BackstopCommon.withdraw, (frank)));
        assertTrue(ok, string.concat(what, err.length >= 4 && bytes4(err) == BackstopCommon.Expired.selector ? ": Expired" : ": other"));
    }

    /// M05-1 (order/econ shape) / FA1: a second wait inside the first wait's window keeps the request claimable.
    function test_M05_1_FA1_secondWaitKeepsTheExtendedWindow() public {
        _heldRequest();
        _skip(5 days); // frank's own window lapses during the wait
        vm.clearMockedCalls();
        ledger.reportLoss(SIMD);
        uint256 ended1 = edge.owedEndedAt();
        _skip(1 hours);
        _liq(ic);
        vm.prank(frank);
        vm.expectRevert(Backstop.FirstLossOwed.selector);
        edge.withdraw(frank);
        _skip(12);
        vm.clearMockedCalls();
        ledger.reportLoss(SIMD);
        assertLt(vm.getBlockTimestamp(), ended1 + 2 days);
        _frankExits("held by both waits");
    }

    /// M05-3 FB: a wait ended by the sleeve's permissionless cover (outside a report) gives the window.
    function test_M05_3_FB_waitEndedBySleeveCover() public {
        _heldRequest();
        vm.prank(dave);
        usd.transfer(address(edge), 20_000e18);
        edge.sync();
        _skip(8 days);
        vm.prank(stranger);
        edge.coverBadDebt(SIMD);
        assertEq(edge.owedBadDebt(), 0, "premise: the wait ended, no report");
        _skip(12);
        _frankExits("held by the wait, ended by the sleeve's cover");
    }

    /// M05-3 FB2: a wait ended by anyone's Ledger.cover gives the window.
    function test_M05_3_FB2_waitEndedByAnyonesCover() public {
        _heldRequest();
        _skip(5 days);
        uint256 bad = ledger.totalBadDebt();
        vm.startPrank(dave);
        usd.approve(address(ledger), bad);
        ledger.cover(SIMD, bad);
        vm.stopPrank();
        assertEq(edge.owedBadDebt(), 0);
        _frankExits("held by the wait, ended by a stranger's cover");
    }

    /// Sibling route: the Safe's instant disableSleeveIlk ends the wait (the type's bad debt is no longer the sleeve's).
    function test_waitEndedByTheSafesDisable() public {
        _heldRequest();
        _skip(5 days);
        vm.prank(governor);
        params.disableSleeveIlk(SIMD, true);
        assertEq(edge.owedBadDebt(), 0);
        _skip(12);
        _frankExits("held by the wait, ended by the Safe's disable");
    }

    /// Sibling route: a stranger applies ADD_SLEEVE_ILK re-listing a type with booked bad debt: a wait opens then, and a
    /// request that wait held keeps its window after the report (and one that had lapsed before is not revived).
    function test_waitOpenedByAStrangersRelisting() public {
        _heldRequest();
        vm.prank(governor);
        params.disableSleeveIlk(SIMD, true); // the wait ends at once, frank's window runs from here
        _skip(1 days);
        bytes memory p = abi.encode(params.ADD_SLEEVE_ILK(), SIMD, true, uint128(50_000_000e18), type(uint128).max, uint128(0));
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), p);
        _skip(48 hours); // frank lapses 2 days after the disable: the re-listing lands after
        // carol queues during the gap and is held by the re-listed wait
        uint256 cs = edge.balanceOf(carol);
        vm.prank(carol);
        edge.requestWithdraw(cs);
        _skip(6 days);
        Gov.execNotBy(stranger, address(params), params.ADD_SLEEVE_ILK());
        assertGt(edge.owedBadDebt(), 0, "premise: the re-listing opens a wait");
        _skip(2 days); // carol matures inside it
        vm.prank(carol);
        vm.expectRevert(Backstop.FirstLossOwed.selector);
        edge.withdraw(carol);
        _skip(3 days); // her own window lapses during the wait
        vm.clearMockedCalls();
        ledger.reportLoss(SIMD);
        _skip(12);
        vm.prank(frank);
        vm.expectRevert(BackstopCommon.Expired.selector);
        edge.withdraw(frank); // lapsed before the wait began: not revived
        vm.prank(carol);
        edge.withdraw(carol); // held by the wait: claimable
    }

    /// Sibling route: a write-off (the issuer destroyed the custody's stock) books the whole debt as bad debt: it opens a wait
    /// like a liquidation, and the request it held keeps its window after the report.
    function test_waitOpenedByAWriteOff() public {
        _heldRequest();
        _skip(1 hours);
        vm.clearMockedCalls();
        ledger.reportLoss(SIMD); // wait 1 ends: frank's window runs 2 days from here
        _skip(1 days);
        vm.mockCall(address(simd), abi.encodeWithSignature("worthless()"), abi.encode(true));
        ledger.writeOff(ic); // arms
        for (uint256 i; i < 5; ++i) {
            _skip(14 minutes);
            ledger.writeOff(ic); // readings no more than WRITEOFF_STEP apart; the 5th is past WRITEOFF_DELAY: seizes
        }
        assertGt(edge.owedBadDebt(), 0, "premise: the write-off booked bad debt");
        _skip(3 days); // frank's window would have lapsed during the wait
        vm.clearMockedCalls();
        ledger.reportLoss(SIMD);
        assertEq(edge.owedBadDebt(), 0);
        _skip(12);
        _frankExits("held by a write-off's wait");
    }

    /// C5 from the econ item: the liquidation always settles and a request the wait held is claimable after the report.
    function testFuzz_C5_liquidationSettles_reportLandsLater(uint8 mode, uint256 waitLen, uint256 price) public {
        _fund(dave, 40_000e18);
        _fund(eve, 40_000e18);
        _fund(carol, 6_000e18);
        vm.prank(carol);
        edge.deposit(6_000e18, carol);
        _skip(3 days);
        edge.realize(carol);
        uint256 ia = _open(alice, SIMD, 2_000e18, 5_000e18, 0.05e18);
        simdFeed.set(4e18);
        vm.prank(dave);
        liquidator.liquidate(ia);
        uint256 sh = edge.balanceOf(carol);
        vm.prank(carol);
        edge.requestWithdraw(sh);
        _skip(7 days + 1);
        simdFeed.set(5e18);
        uint256 ib = _open(bob, SIMD, 3_000e18, 6_000e18, 0.05e18);
        price = bound(price, 0.2e18, 1.5e18);
        simdFeed.set(price);
        mode = mode % 3;
        if (mode == 0) {
            vm.mockCall(
                address(oracle), abi.encodeWithSelector(PricerOracleCommon.priceOf.selector, address(simd)), abi.encode(price, price * 2, false)
            );
        }
        if (mode == 1) {
            vm.mockCall(
                address(oracle),
                abi.encodeWithSelector(PricerOracleCommon.priceOf.selector, address(simd)),
                abi.encode(uint256(0), uint256(0), false)
            );
        }
        vm.prank(eve);
        liquidator.liquidate(ib);
        if (mode != 2) {
            assertGt(ledger.totalBadDebt(), 0, "reach: the report waits");
            _skip(bound(waitLen, 12, 20 days));
            vm.prank(carol);
            vm.expectRevert(Backstop.FirstLossOwed.selector);
            edge.withdraw(carol);
            vm.clearMockedCalls();
            ledger.reportLoss(SIMD);
        }
        assertEq(ledger.totalBadDebt(), 0, "reported");
        _skip(12);
        vm.prank(carol);
        edge.withdraw(carol);
    }
}
