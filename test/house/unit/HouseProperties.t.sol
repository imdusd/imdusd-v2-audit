// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LedgerActions} from "../../../src/common/LedgerActions.sol";
import {LedgerCommon} from "../../../src/common/LedgerCommon.sol";
import {ParametersCommon} from "../../../src/common/ParametersCommon.sol";
import {HouseRig} from "../utils/HouseRig.sol";
import {Modules} from "../utils/Modules.sol";
import {ParametersBase} from "../../../src/house/ParametersBase.sol";
import {LedgerBase} from "../../../src/house/LedgerBase.sol";
import {Ledger} from "../../../src/house/Ledger.sol";
import {Treasury} from "../../../src/house/Treasury.sol";
import {PositionNFT} from "../../../src/PositionNFT.sol";
import {IPulse} from "../../../src/house/LedgerBase.sol";
import {MinterHub} from "../../../src/hub/MinterHub.sol";
import {IFeed} from "../../../src/interfaces/IFeed.sol";
import {Join} from "../../../src/Join.sol";
import {Adjust} from "../../../src/house/interfaces/IPositions.sol";
import {Gov} from "../../utils/Gov.sol";

/// @notice The house: one named test per house property (B1-B10), plus the wiring guard, the booked interest and the
/// permit front-run. Each is checked against a deliberately broken variant of the source (script/house/mutate-house.py).
contract HousePropertiesTest is HouseRig {
    function setUp() public {
        _setUpHouse();
    }

    // ------------------------------------------------------------------ B1 loss bound

    /// B1: whatever the price does, the imdUSD the house leaves unbacked is at most its hub `used`, and `used` is at most the
    /// principal it lent: interest (a year at up to 100%) is booked, never minted.
    function testFuzz_B1_lossBoundedByUsedAndPrincipal(uint256 a, uint256 b, uint64 rate, uint256 crash) public {
        a = bound(a, 1_000e18, 500_000e18);
        b = bound(b, 1_000e18, 500_000e18);
        rate = uint64(bound(rate, 0.01e18, 1e18));
        crash = bound(crash, 1e15, 4e18);
        uint256 ia = _open(alice, SIMD, a / 2, a / 10, rate); // $5 x a/2 at mat 170%
        uint256 ib = _open(bob, ETH, b / 1000, b / 2, rate); // $2,000 x b/1000
        uint256 principal = a / 10 + b / 2;
        assertEq(_houseUsed(), principal, "used == principal lent");
        _skip(365 days);
        ledger.accrue(SIMD);
        ledger.accrue(ETH);
        assertEq(_houseUsed(), principal, "a year of interest is booked, not minted");
        simdFeed.set(crash);
        ethFeed.set(crash * 400);
        // anyone liquidates; the liquidation reports whatever the sleeve and the Treasury could not pay
        _fund(carol, 10_000_000e18);
        vm.startPrank(carol);
        try liquidator.liquidate(ia) {} catch {}
        try liquidator.liquidate(ib) {} catch {}
        vm.stopPrank();
        assertLe(_houseUsed(), principal, "used never above the principal");
        assertLe(_houseBad(), _houseUsed(), "the loss is inside used");
        assertLe(hub.unbacked(), _houseUsed(), "hub unbacked inside the house's used");
        _checkB6();
    }

    // ------------------------------------------------------------------ B2 only a borrow mints, inside the cap

    /// B2: across every non-borrow path (accrual, repay, withdraw, deposit, rate change, lift, liquidation, cover, retire,
    /// report) the hub mints nothing; a borrow mints exactly the amount borrowed, once.
    function test_B2_onlyABorrowMints() public {
        uint256 id = _open(alice, ETH, 100e18, 50_000e18, 0.05e18);
        uint256 ib = _open(bob, ETH, 10e18, 13_000e18, 0.05e18);
        uint256 idd = _open(dave, ETH, 10e18, 13_000e18, 0.05e18);
        uint256 ie = _open(eve, ETH, 10e18, 5_000e18, 0.05e18);
        _fund(carol, 1_000_000e18);
        vm.recordLogs();
        _open(carol, ETH, 10e18, 7_000e18, 0.05e18);
        (uint256 n, uint256 amt) = _mintedLogs();
        assertEq(n, 1);
        assertEq(amt, 7_000e18, "exactly the principal, not its upfront fee");
        uint256 supply0 = usd.totalSupply();
        vm.recordLogs();
        _skip(30 days);
        ledger.accrue(ETH);
        _adjust(alice, id, 1e18, -1_000e18);
        _adjust(alice, id, -1e18, 0);
        vm.prank(alice);
        ledger.setRate(id, 0.06e18, 0, 0); // charged: premium booked
        ledger.lift(id);
        ethFeed.set(1500e18);
        vm.prank(carol);
        liquidator.liquidate(ib);
        _bookBad(idd, 500e18, carol);
        vm.prank(carol);
        ledger.cover(ETH, 1_000e18);
        vm.prank(stranger);
        ledger.reportLoss(ETH);
        vm.prank(address(liquidator));
        ledger.liquidatePosition(ie, 1500e18, carol, carol, true); // reserve-backed
        uint256 rb = ledger.reserveBacked();
        vm.prank(carol);
        ledger.retire(rb);
        (n,) = _mintedLogs();
        assertEq(n, 0, "no hub mint outside a borrow");
        assertLe(usd.totalSupply(), supply0, "supply never rose");
        _checkB6();
    }

    /// B2: the cap is the hub's counter, not the house's books: with the house's line far above it and the position's own
    /// recorded debt zeroed in storage (wrong accounting), a borrow still cannot take the house's used past its cap.
    function testFuzz_B2_capHoldsEvenWithWrongAccounting(uint256 headroom, uint256 want) public {
        uint256 id = _open(alice, ETH, 1_000e18, 100_000e18, 0.05e18);
        headroom = bound(headroom, 0, 50_000e18);
        want = bound(want, 100e18, 500_000e18);
        uint128 cap = uint128(_houseUsed() + headroom);
        vm.prank(governor);
        hub.lowerCap(houseRow, cap);
        // corrupt the house's own accounting: the position's recorded debt reads 0 (slot 1 = _positions; debt = high 128 bits)
        bytes32 slot = keccak256(abi.encode(id, uint256(1)));
        uint256 word = uint256(vm.load(address(ledger), slot));
        vm.store(address(ledger), slot, bytes32(word & type(uint128).max));
        assertEq(ledger.debtOf(id), 0, "the house believes it is owed nothing");
        uint256 used0 = _houseUsed();
        vm.prank(alice);
        try ledger.adjust(id, Adjust(0, int256(want), 0.05e18, 0, 0, false, type(uint256).max, address(0))) {
            assertLe(want, headroom, "only inside the cap");
        } catch (bytes memory err) {
            assertGt(want, headroom, "an in-cap borrow went through");
            assertEq(bytes4(err), MinterHub.OverCap.selector);
        }
        assertLe(_houseUsed(), used0 + headroom, "used <= cap");
    }

    // ------------------------------------------------------------------ B3 exits never need a mint

    /// B3: at every hub state (cap 0, frozen, a mark, total cap 0, every other cap full, a reported loss), on debt that is
    /// mostly booked interest, repay, withdraw to mat, liquidation, cover, retire and a repay of the whole type to zero
    /// all succeed, and none of them mints.
    function testFuzz_B3_exitsNeverNeedAHubMint(uint8 state, bool loss) public {
        uint256 ia = _open(alice, ETH, 1_000e18, 10_000e18, 1e18); // 100% a year: after 3 years 75% of it is interest
        uint256 ib = _open(bob, ETH, 100e18, 50_000e18, 0.05e18);
        uint256 idd = _open(dave, ETH, 100e18, 50_000e18, 0.05e18);
        uint256 ie = _open(eve, ETH, 100e18, 50_000e18, 0.05e18);
        uint256 ic = _open(carol, ETH, 10_000e18, 100_000e18, 0.01e18);
        _skip(3 * 365 days);
        _fund(alice, 100_000e18);
        _fund(carol, 2_000_000e18);
        _fund(bob, 100_000e18);
        if (loss) {
            ethFeed.set(100e18); // dave: 100 ETH = 10k against ~57k (the payment goes to booked interest first)
            vm.prank(carol);
            liquidator.liquidate(idd);
            assertGt(_houseBad(), 0, "a reported loss stands at the hub");
            ethFeed.set(2000e18);
        }
        _hubState(state);
        vm.recordLogs();
        // repay part, then withdraw what keeps the position at mat
        _adjust(alice, ia, 0, -int256(ledger.debtOf(ia) / 2));
        _adjust(alice, ia, -100e18, 0);
        // liquidation (the caller pays)
        ethFeed.set(700e18);
        vm.prank(carol);
        liquidator.liquidate(ib);
        ethFeed.set(2000e18);
        // cover and report: bad debt booked on a position, half covered by a stranger, the rest reported
        if (!loss) {
            uint256 bad = _bookBad(idd, 100e18, carol);
            vm.prank(carol);
            ledger.cover(ETH, bad / 2);
            vm.prank(stranger);
            ledger.reportLoss(ETH);
        }
        // retire
        vm.prank(address(liquidator));
        ledger.liquidatePosition(ie, 2000e18, carol, carol, true);
        uint256 rb = ledger.reserveBacked();
        vm.prank(carol);
        ledger.retire(rb);
        // repay the whole type to zero
        int256 all = -int256(uint256(ledger.position(ia).collateral));
        _adjust(alice, ia, all, -type(int256).max);
        _adjust(carol, ic, 0, -type(int256).max);
        assertEq(ledger.debtOf(ia) + ledger.debtOf(ic), 0);
        (uint128 d,,,,) = ledger.ilkState(ETH);
        assertLe(d, 100, "the type's debt is down to rounding (the aggregate rounds up per accrual)");
        (uint256 n,) = _mintedLogs();
        assertEq(n, 0);
        _checkB6();
    }

    // ------------------------------------------------------------------ B4 non-redeemable

    /// B4: no redeem entry point exists, and the house refuses a redeemable type at genesis and by proposal.
    function test_B4_noRedeemPathAndNoRedeemableType() public {
        uint256 id = _open(alice, ETH, 10e18, 5_000e18, 0.05e18);
        (bool ok,) = address(ledger).call(
            abi.encodeWithSignature("redeemPosition(uint256,uint256,uint256,uint256,address)", id, 1e18, 1, 0, stranger)
        );
        assertFalse(ok, "no redeemPosition");
        (ok,) = address(ledger).call(abi.encodeWithSignature("burnFrom(address,uint256)", alice, 1));
        assertFalse(ok, "no burnFrom");
        (ok,) = address(ledger).call(abi.encodeWithSignature("redeemer()"));
        assertFalse(ok, "no redeemer slot");
        Join j = new Join(address(weth), address(this));
        j.wire(address(ledger));
        ParametersBase.Config memory c = ParametersBase.Config({
            token: address(weth), join: address(j), median: ethFeed, spot: ethFeed, nhi: IFeed(address(0)),
            yieldRate: address(0), pegAggregator: address(0), liveSpot: IFeed(address(0)), redeemable: true, auction: false
        });
        uint8 kind = params.ADD_ILK();
        vm.prank(governor);
        vm.expectRevert(ParametersCommon.BadConfig.selector);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(kind, bytes32("ETH2"), c, _risk(1.4e18, 1_000e18)));
        c.redeemable = false;
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(kind, bytes32("ETH2"), c, _risk(1.4e18, 1_000e18))); // the same type, not redeemable
    }

    /// B4: a healthy position's collateral leaves it only by its owner: a stranger calling any Ledger or Liquidator entry
    /// point with any arguments on it moves none.
    /// forge-config: default.fuzz.runs = 4096
    function testFuzz_B4_noEntryPointMovesHealthyCollateral(uint256 which, uint256 x, uint256 y, uint256 z, address w)
        public
    {
        uint256 id = _open(alice, SIMD, 10_000e18, 10_000e18, 0.05e18);
        bytes4[17] memory sels = [
            LedgerActions.adjust.selector, LedgerActions.addFor.selector, LedgerActions.repayFor.selector, LedgerActions.setRate.selector,
            LedgerActions.harvest.selector, LedgerActions.onTransfer.selector, LedgerActions.cover.selector, LedgerActions.retire.selector,
            Ledger.reportLoss.selector, LedgerActions.accrue.selector, Ledger.lift.selector, Ledger.liquidatePosition.selector,
            Ledger.writeOff.selector, liquidator.bark.selector, bytes4(keccak256("liquidate(uint256)")),
            bytes4(keccak256("bite(uint256)")), liquidator.settle.selector
        ];
        bytes4 sel = sels[which % sels.length];
        if (y % 2 == 0) x %= 20_000e18; // amounts the position could actually give up
        uint256 c0 = ledger.position(id).collateral;
        uint256 bal0 = simd.balanceOf(alice);
        vm.prank(stranger);
        (bool ok,) = (which % sels.length) >= 13 ? address(liquidator).call(abi.encodeWithSelector(sel, id, x, w, y, z))
            : address(ledger).call(abi.encodeWithSelector(sel, id, x, y, z, w, x, y, z, w));
        ok;
        assertGe(ledger.position(id).collateral, c0, "collateral never left a healthy position");
        assertEq(simd.balanceOf(alice), bal0);
        assertEq(ledger.nft().ownerOf(id), alice);
    }

    // ------------------------------------------------------------------ B6 identity

    /// B6 after every path, with an edge type paying its premium and a reserve share set at the hub.
    function test_B6_identityAfterEveryPath() public {
        uint8 kind = hub.SET_RESERVE_SHARE() | uint8(houseRow);
        vm.prank(governor);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(kind, uint16(2_000)));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(hub), kind);
        uint256 ia = _open(alice, SIMD, 100_000e18, 50_000e18, 0.2e18);
        uint256 ib = _open(bob, SIMD, 2_000e18, 5_000e18, 0.2e18); // inside the sleeve's 60-day bootstrap allowance
        _checkB6();
        _skip(200 days);
        _checkB6();
        _fund(alice, 20_000e18);
        _adjust(alice, ia, 0, -20_000e18);
        assertGt(hub.reserve(), 0, "the reserve share was paid from collected interest");
        _checkB6();
        ledger.lift(ia);
        _skip(30 days);
        _checkB6();
        simdFeed.set(1e18);
        _fund(carol, 100_000e18);
        vm.prank(carol);
        liquidator.liquidate(ib);
        _checkB6();
    }

    // ------------------------------------------------------------------ B7 waterfall

    /// B7: a stranger's report pays the edge sleeve first, then the Treasury's imdUSD, and only then the hub; the hub never
    /// receives a loss while either could still pay.
    function testFuzz_B7_reportLossWaterfall(uint256 sleeve, uint256 treas, uint256 price) public {
        sleeve = bound(sleeve, 0, 20_000e18);
        treas = bound(treas, 0, 20_000e18);
        price = bound(price, 1, 2e18);
        if (sleeve != 0) {
            _fund(carol, sleeve);
            vm.prank(carol);
            edge.deposit(sleeve, carol);
            _skip(3 days);
            edge.realize(carol);
        }
        uint256 id = _open(alice, SIMD, 2_000e18, 5_000e18, 0.05e18);
        _fund(address(treasury), treas);
        _fund(dave, 10_000e18);
        uint256 bad = _bookBad(id, price, dave);
        vm.assume(bad > 0);
        uint256 room = edge.vested() > edge.floor() ? edge.vested() - edge.floor() : 0;
        uint256 out = _houseOutstanding();
        uint256 e0 = usd.balanceOf(address(edge));
        uint256 t0 = usd.balanceOf(address(treasury));
        uint256 h0 = _houseBad();
        vm.prank(stranger);
        ledger.reportLoss(SIMD);
        uint256 edgePaid = e0 - usd.balanceOf(address(edge));
        uint256 treasPaid = t0 - usd.balanceOf(address(treasury));
        uint256 toHub = _houseBad() - h0;
        // Each step takes what it can of what is left, and burns it up to the hub's outstanding (a part above is booked
        // interest that was never supply: cancelled, nobody pays it).
        uint256 eCover = _min(bad, room);
        assertEq(edgePaid, _min(eCover, out), "the sleeve first, up to its room");
        out -= edgePaid;
        uint256 tCover = _min(bad - eCover, t0);
        assertEq(treasPaid, _min(tCover, out), "then the Treasury's imdUSD");
        out -= treasPaid;
        assertEq(toHub, _min(bad - eCover - tCover, out), "then the hub");
        if (toHub != 0) {
            uint256 roomAfter = edge.vested() > edge.floor() ? edge.vested() - edge.floor() : 0;
            assertEq(roomAfter, 0, "the hub got a loss the sleeve could still pay");
            assertEq(usd.balanceOf(address(treasury)), 0, "the hub got a loss the Treasury could still pay");
        }
        (,,,, uint128 left) = ledger.ilkState(SIMD);
        assertEq(left, 0, "off the house's books");
        _checkB6();
    }

    /// B7: while the sleeve has a standing bid open (inside a liquidation's transaction), a report cannot run (it would
    /// jump the sleeve), and nothing moves. The bid lives in transient storage, so the Liquidator's address runs a stand-in
    /// that opens the bid and reports in one call.
    function test_B7_reportRevertsWhileTheSleeveBids() public {
        uint256 id = _open(alice, SIMD, 2_000e18, 5_000e18, 0.05e18);
        _fund(dave, 10_000e18);
        _bookBad(id, 1e18, dave);
        uint256 h0 = _houseBad();
        vm.etch(address(liquidator), address(new BidThenReport()).code);
        bytes4 err = BidThenReport(address(liquidator)).go(address(edge), ledger, SIMD);
        assertEq(err, Treasury.EdgeBidOpen.selector);
        assertEq(_houseBad(), h0);
        (,,,, uint128 bad) = ledger.ilkState(SIMD);
        assertGt(bad, 0, "still on the house's books for a later report");
    }

    /// B7: a liquidation reports in its own transaction.
    function test_B7_liquidationReportsInItsOwnTransaction() public {
        uint256 id = _open(alice, SIMD, 2_000e18, 5_000e18, 0.05e18);
        simdFeed.set(1e18);
        _fund(carol, 10_000e18);
        vm.prank(carol);
        (,, uint256 bad) = liquidator.liquidate(id);
        assertGt(bad, 0);
        assertEq(ledger.totalBadDebt(), 0, "reported in the liquidation");
        assertGt(_houseBad(), 0, "an empty sleeve: what the Treasury could not pay is at the hub");
        assertLe(_houseBad(), bad);
        assertEq(usd.balanceOf(address(treasury)), 0, "the Treasury paid what it held first");
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }

    // ------------------------------------------------------------------ B8 brake

    /// B8: while the hub holds an uncovered house loss (reported, or the Safe's mark), the house lends nothing new on any
    /// type, a charged rate change adds nothing; repaying is open; cover at the hub (or LOWER_MARK) releases it.
    function test_B8_noNewDebtWhileTheHubHoldsAHouseLoss() public {
        uint256 ia = _open(alice, ETH, 100e18, 10_000e18, 0.05e18);
        uint256 ib = _open(bob, SIMD, 2_000e18, 5_000e18, 0.05e18);
        simdFeed.set(1e18);
        _fund(carol, 100_000e18);
        vm.prank(carol);
        liquidator.liquidate(ib);
        simdFeed.set(5e18);
        uint256 bad = _houseBad();
        assertGt(bad, 0);
        vm.prank(alice);
        vm.expectPartialRevert(LedgerCommon.Braked.selector);
        ledger.adjust(ia, Adjust(0, 100e18, 0, 0, 0, false, type(uint256).max, address(0)));
        vm.prank(dave);
        vm.expectPartialRevert(LedgerCommon.Braked.selector);
        ledger.open(SIMD, 0, Adjust(2_000e18, 1_000e18, 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        vm.prank(alice);
        vm.expectPartialRevert(LedgerCommon.Braked.selector);
        ledger.setRate(ia, 0.06e18, 0, 0); // inside the cooldown: a premium would be new debt
        _adjust(alice, ia, 0, -1_000e18); // repaying is never braked
        vm.prank(carol);
        hub.cover(houseRow, bad); // anyone, at the hub
        _adjust(alice, ia, 0, 100e18);
        // the Safe's mark brakes too, until LOWER_MARK (48 h)
        vm.prank(governor);
        hub.markLoss(houseRow, 1e18);
        vm.prank(alice);
        vm.expectPartialRevert(LedgerCommon.Braked.selector);
        ledger.adjust(ia, Adjust(0, 100e18, 0, 0, 0, false, type(uint256).max, address(0)));
        uint8 kind = hub.LOWER_MARK() | uint8(houseRow);
        vm.prank(governor);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(kind, uint128(0)));
        _skip(48 hours);
        Gov.exec(address(hub), kind);
        _adjust(alice, ia, 0, 100e18);
        _checkB6();
    }

    // ------------------------------------------------------------------ B9 nothing flows back

    /// B9: the house Ledger is not a token minter, cannot burn anyone's imdUSD without an allowance, and its Parameters is
    /// not the token's bridge setter.
    function test_B9_noRightOverTheCore() public {
        assertFalse(usd.isMinter(address(ledger)));
        assertFalse(usd.isMinter(address(treasury)) || usd.isMinter(address(edge)));
        _open(alice, ETH, 10e18, 5_000e18, 0.05e18);
        vm.prank(address(ledger));
        vm.expectRevert();
        usd.burn(alice, 1);
        vm.prank(address(ledger));
        vm.expectRevert();
        usd.mint(alice, 1);
    }

    // ------------------------------------------------------------------ B10 rates

    /// B10: after a floor raise, anyone's `lift` puts a position below the floor at the floor, and only those; no debt is
    /// added, health is unchanged, no premium and no cooldown change; a lift never goes above MAX_RATE.
    function testFuzz_B10_liftToTheFloor(uint64 low, uint64 high, uint64 floor) public {
        low = uint64(bound(low, 0.01e18, 0.2e18));
        floor = uint64(bound(floor, low + 1, 0.5e18));
        high = uint64(bound(high, floor, 1e18));
        uint256 ia = _open(alice, ETH, 100e18, 10_000e18, low);
        uint256 ib = _open(bob, ETH, 100e18, 10_000e18, high);
        ParametersBase.Risk memory r = params.storedRisk(ETH);
        r.rateFloor = floor;
        uint8 kind = params.SET_RISK();
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(kind, ETH, r));
        _skip(48 hours);
        Gov.exec(address(params));
        uint256 da = ledger.debtOf(ia);
        uint256 db = ledger.debtOf(ib);
        LedgerCommon.Position memory pa = ledger.position(ia);
        (bool hA,) = ledger.healthy(ia);
        vm.prank(stranger);
        ledger.lift(ia);
        vm.prank(stranger);
        ledger.lift(ib);
        assertEq(ledger.rateOf(ia), floor, "lifted to the floor");
        assertEq(ledger.rateOf(ib), high, "at or above the floor: untouched");
        assertLe(ledger.rateOf(ia), ledger.MAX_RATE());
        assertEq(ledger.debtOf(ia), da, "no debt added");
        assertEq(ledger.debtOf(ib), db);
        (bool hA2,) = ledger.healthy(ia);
        assertEq(hA, hA2, "health unchanged");
        LedgerCommon.Position memory qa = ledger.position(ia);
        assertEq(qa.lastRateChange, pa.lastRateChange, "no cooldown change");
        assertEq(qa.premiumRate, pa.premiumRate, "no premium");
        _checkB6();
    }

    // ------------------------------------------------------------------ wiring, booked interest, permit

    /// The wiring trap: `wire` is guarded on the Liquidator (there is no Redeemer whose zero would leave it
    /// open), so the wirer cannot replace the Liquidator, and a zero Liquidator is refused.
    function test_wireOnceGuardedOnTheLiquidator() public {
        vm.expectRevert(LedgerCommon.AlreadyWired.selector);
        ledger.wire(address(0xdead));
        assertEq(ledger.liquidator(), address(liquidator));
        PositionNFT nft2 = new PositionNFT(address(this));
        Ledger l2 = Modules.newLedger(usd, params, pricer, address(treasury), address(this), IPulse(address(0)), nft2);
        nft2.bind(address(l2));
        vm.expectRevert(LedgerCommon.AlreadyWired.selector);
        l2.wire(address(0));
        l2.wire(address(liquidator));
        vm.expectRevert(LedgerCommon.AlreadyWired.selector);
        l2.wire(address(0xbeef));
    }

    /// Interest is booked, never minted: accrual, the upfront fee and a cooldown premium raise debt and the booked figures
    /// by the same amount; supply and the hub's used do not move.
    function test_interestIsBookedNeverMinted() public {
        uint256 id = _open(alice, SIMD, 100_000e18, 10_000e18, 0.1e18);
        uint256 s0 = usd.totalSupply();
        uint256 u0 = _houseUsed();
        uint256 b0 = ledger.bookedEdge() + ledger.bookedTreasury();
        (uint128 d0,,,,) = ledger.ilkState(SIMD);
        assertEq(b0, uint256(d0) - 10_000e18, "the upfront fee is booked");
        _skip(365 days);
        ledger.accrue(SIMD);
        vm.prank(alice);
        ledger.setRate(id, 0.2e18, 0, 0);
        (uint128 d1,,,,) = ledger.ilkState(SIMD);
        assertEq(usd.totalSupply(), s0);
        assertEq(_houseUsed(), u0);
        assertEq(ledger.bookedEdge() + ledger.bookedTreasury() - b0, uint256(d1) - d0, "booked == the debt it added");
        assertApproxEqRel(ledger.bookedEdge() * 1e18 / (ledger.bookedEdge() + ledger.bookedTreasury()), 0.2e18, 0.001e18);
        _checkB6();
    }

    /// A repay that relies on a permit still works when someone front-runs the permit: the allowance it set stands.
    function test_permitFrontRunStillRepays() public {
        (address frank, uint256 key) = makeAddrAndKey("frank");
        weth.mint(frank, 100e18);
        vm.prank(frank);
        weth.approve(address(ledger), type(uint256).max);
        uint256 id = _open(frank, ETH, 10e18, 5_000e18, 0.05e18);
        uint256 amount = 2_000e18;
        uint256 deadline = block.timestamp + 1 hours;
        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01",
                usd.DOMAIN_SEPARATOR(),
                keccak256(
                    abi.encode(
                        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                        frank, address(ledger), amount, usd.nonces(frank), deadline
                    )
                )
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        vm.prank(stranger);
        usd.permit(frank, address(ledger), amount, deadline, v, r, s); // front-run
        vm.startPrank(frank);
        try usd.permit(frank, address(ledger), amount, deadline, v, r, s) {} catch {} // the batch's own permit fails
        ledger.adjust(id, Adjust(0, -int256(amount), 0, 0, 0, false, type(uint256).max, address(0)));
        vm.stopPrank();
        assertEq(usd.allowance(frank, address(ledger)), 0);
    }

    /// Without an allowance the house takes nothing: a repay reverts and no balance moves (the hub burns only the Ledger's
    /// own balance, which the Ledger fills only with an allowance).
    function test_noAllowanceNoCollection() public {
        (address frank,) = makeAddrAndKey("frank");
        weth.mint(frank, 100e18);
        vm.prank(frank);
        weth.approve(address(ledger), type(uint256).max);
        uint256 id = _open(frank, ETH, 10e18, 5_000e18, 0.05e18);
        vm.prank(frank);
        vm.expectRevert();
        ledger.adjust(id, Adjust(0, -1_000e18, 0, 0, 0, false, type(uint256).max, address(0)));
    }
}

interface IOpenBid {
    function openBid(bytes32 ilk) external;
}

/// @dev Runs at the Liquidator's address (vm.etch): opens the sleeve's bid, then tries a report in the same call.
contract BidThenReport {
    function go(address sleeve, Ledger ledger, bytes32 ilk) external returns (bytes4 err) {
        IOpenBid(sleeve).openBid(ilk);
        try ledger.reportLoss(ilk) {} catch (bytes memory e) {
            err = bytes4(e);
        }
    }
}
