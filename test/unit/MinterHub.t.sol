// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LedgerCommon} from "../../src/common/LedgerCommon.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {HubBase} from "../utils/HubBase.sol";
import {TestSpoke, HostileSpoke, Call} from "../utils/HubKit.sol";
import {MockERC20} from "../utils/Mocks.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {Migrator} from "../../src/Migrator.sol";
import {LedgerBase} from "../../src/LedgerBase.sol";
import {Governed} from "../../src/Governed.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {IMinterHub} from "../../src/hub/IMinterHub.sol";
import {Gov} from "../utils/Gov.sol";
import {Timelock} from "../../src/gov/Timelock.sol";

/// @notice The minter hub's properties P1 to P16: one named test per property (the property stated in its comment),
/// and one fuzz of every actor in any order with every property checked after every action (test/utils/HubHandler.sol).
/// Each test was run against a deliberately broken hub and fails there (the mutation rows: test/fixtures/hub/mutants.py).
contract MinterHubTest is HubBase {
    function setUp() public {
        _setUpHub();
    }

    // ------------------------------------------------------------------ every property, any order

    /// P1, P2, P3, P4, P5, P6, P7, P9, P11, P12, P16 (and P8, P10, P14 as consequences): 48 actions drawn from every actor
    /// of the threat model (spokes honest and hostile, plain and inside a flash loan; the Safe's instant acts, proposals
    /// and cancels; a stranger applying any slot; users covering, donating, migrating, borrowing; time up to 15 days),
    /// with the properties checked after each one.
    /// forge-config: default.fuzz.runs = 128
    function testFuzz_P1toP16_everyActorAnyOrder(uint256 seed) public {
        for (uint256 i; i < 48; ++i) {
            h.act(uint256(keccak256(abi.encode(seed, i))));
            if (h.violations() != 0) break;
        }
        _clean();
    }

    /// The fuzz above is not hollow: on fixed seeds every kind of action really happens.
    function test_theFuzzReachesEveryAction() public {
        for (uint256 i; i < 1500; ++i) h.act(uint256(keccak256(abi.encode("reach", i))));
        _clean();
        assertGt(h.okMint(), 15, "mints");
        assertGt(h.okBurn(), 10, "burns");
        assertGt(h.okReport(), 10, "reports");
        assertGt(h.okCover(), 0, "covers");
        assertGt(h.okPropose(), 20, "proposals");
        assertGt(h.okApply(), 5, "applies");
        assertGt(h.okLower(), 5, "lowers");
        assertGt(h.okFlash(), 5, "flash batches");
        assertGt(h.okMigrate(), 5, "migrations");
        assertGt(h.okBorrow(), 0, "core borrows");
        assertGt(h.okRestore(), 0, "restores");
        assertGt(h.okRepay(), 0, "reserve repayments");
        emit log_named_uint("mints", h.okMint());
        emit log_named_uint("burns", h.okBurn());
        emit log_named_uint("reports", h.okReport());
        emit log_named_uint("covers", h.okCover());
        emit log_named_uint("proposals", h.okPropose());
        emit log_named_uint("applies", h.okApply());
        emit log_named_uint("flash batches", h.okFlash());
        emit log_named_uint("migrations", h.okMigrate());
        emit log_named_uint("core borrows", h.okBorrow());
        emit log_named_uint("releases", h.okRelease());
    }

    // ------------------------------------------------------------------ P1

    /// P1 Cap, up: every successful mint leaves used <= cap; a lower never raises used; nothing but a mint by s raises it.
    function test_P1_capUp() public {
        house.mint(address(house), 100_000e18);
        assertEq(hub.usedOf(HOUSE), 100_000e18);
        vm.expectRevert(MinterHub.OverCap.selector);
        house.mint(address(house), 1);
        // A lower under the use: the use stays (it only stops mints), and room is 0 until burns bring it under the new cap.
        vm.prank(governor);
        hub.lowerCap(HOUSE, 60_000e18);
        assertEq(hub.usedOf(HOUSE), 100_000e18, "a lower never changes used");
        assertEq(hub.room(address(house)), 0);
        house.burn(30_000e18);
        vm.expectRevert(MinterHub.OverCap.selector);
        house.mint(address(house), 1);
        house.burn(20_000e18);
        house.mint(address(house), 10_000e18);
        vm.expectRevert(MinterHub.OverCap.selector);
        house.mint(address(house), 1);
        // Nothing but a mint by the spoke raises its use: a donation, another spoke, a report, a cover, a mark do not.
        uint256 used = hub.usedOf(HOUSE);
        mod.mint(alice, 50_000e18);
        vm.prank(alice);
        usd.transfer(address(hub), 1_000e18);
        house.report(5_000e18);
        vm.prank(governor);
        hub.markLoss(HOUSE, 90_000e18);
        assertLe(hub.usedOf(HOUSE), used);
        assertEq(hub.usedOf(MOD), 52_000e18);
    }

    function testFuzz_P1_noMintOverTheCap(uint256 cap, uint256 first, uint256 second) public {
        cap = bound(cap, 0, 100_000e18);
        vm.prank(governor);
        hub.lowerCap(HOUSE, uint128(cap));
        first = bound(first, 0, 150_000e18);
        second = bound(second, 0, 150_000e18);
        try house.mint(alice, first) {} catch {}
        try house.mint(alice, second) {} catch {}
        assertLe(hub.usedOf(HOUSE), cap);
        assertEq(usd.balanceOf(alice), hub.usedOf(HOUSE), "what reached the holder is what the row counts");
    }

    // ------------------------------------------------------------------ P2

    /// P2 Cap, down: bad counts against the cap until it is covered: reporting a loss frees no room.
    function test_P2_reportedLossFreesNoRoom() public {
        house.mint(alice, 100_000e18);
        assertEq(house.report(40_000e18), 40_000e18);
        MinterHub.Spoke memory s = _r(HOUSE);
        assertEq(s.outstanding, 60_000e18);
        assertEq(s.bad, 40_000e18);
        assertEq(hub.usedOf(HOUSE), 100_000e18, "used unchanged");
        assertEq(hub.room(address(house)), 0);
        vm.expectRevert(MinterHub.OverCap.selector);
        house.mint(alice, 1);
        // Only burning imdUSD against the loss opens room, and exactly as much.
        vm.prank(alice);
        assertEq(hub.cover(HOUSE, 15_000e18), 15_000e18);
        assertEq(hub.room(address(house)), 15_000e18);
        house.mint(alice, 15_000e18);
        vm.expectRevert(MinterHub.OverCap.selector);
        house.mint(alice, 1);
        // A report above outstanding is clamped; a report of nothing does nothing.
        assertEq(house.report(type(uint256).max), 75_000e18);
        assertEq(house.report(1), 0);
        assertEq(hub.usedOf(HOUSE), 100_000e18);
    }

    // ------------------------------------------------------------------ P3

    /// P3 Totals: every successful mint leaves Σ used <= totalCap and, for an exotic spoke, Σ exotic used <= exoticCap
    /// (the Migrator is an ordinary exotic spoke: by design), also after a total was lowered under the caps.
    function test_P3_totals() public {
        mod.mint(alice, 200_000e18); // with the two victims' 2,000: 202,000 used
        house.mint(alice, 50_000e18);
        vm.startPrank(governor);
        hub.lowerTotalCap(260_000e18); // under Σ caps (600k): the running check takes over
        vm.stopPrank();
        vm.expectRevert(MinterHub.OverTotal.selector);
        mod.mint(alice, 8_001e18);
        mod.mint(alice, 8_000e18);
        assertEq(hub.totalUsed(), 260_000e18);
        vm.expectRevert(MinterHub.OverTotal.selector);
        house.mint(alice, 1);
        // The exotic cap binds exotic rows only.
        mod.burnFrom(_approve(alice, address(mod), 100_000e18), 100_000e18);
        vm.prank(governor);
        hub.lowerExoticCap(70_000e18);
        vm.expectRevert(MinterHub.OverExotic.selector);
        house.mint(alice, 20_001e18);
        vm.expectRevert(MinterHub.OverExotic.selector);
        evil.mint(alice, 20_001e18);
        v1.mint(bob, 30_000e18);
        vm.startPrank(bob);
        v1.approve(address(migrator), type(uint256).max);
        vm.expectRevert(Migrator.OverLine.selector);
        migrator.toV2(20_001e18); // the Migrator's conversions sit under the same exotic sum
        migrator.toV2(15_000e18);
        vm.stopPrank();
        house.mint(alice, 5_000e18);
        assertEq(hub.exoticUsed(), 70_000e18);
        vm.expectRevert(MinterHub.OverExotic.selector);
        evil.mint(alice, 1);
        mod.mint(alice, 50_000e18); // not exotic: unaffected
    }

    function _approve(address from, address spender, uint256 amount) internal returns (address) {
        vm.prank(from);
        usd.approve(spender, amount);
        return from;
    }

    // ------------------------------------------------------------------ P4

    /// P4 No starvation by a spoke: while the Safe has not lowered a total under the caps, a spoke with used + x <= cap
    /// can mint x whatever any other spoke does.
    function test_P4_noStarvationByASpoke() public {
        // The hostile spoke does its worst: fills its cap, reports it all lost, drains the reserve, keeps the imdUSD.
        vm.prank(alice);
        v1.approve(address(migrator), type(uint256).max);
        v1.mint(alice, 100_000e18);
        vm.prank(alice);
        migrator.toV2(100_000e18);
        evil.mint(address(evil), 100_000e18);
        evil.report(100_000e18);
        assertEq(hub.room(address(house)), 100_000e18);
        house.mint(alice, 100_000e18);
        mod.mint(alice, 298_000e18);
        house.burnFrom(_approve(alice, address(house), 100_000e18), 100_000e18);

        // The overhang case: the Safe lowers the hostile row's cap under its use. Its use (100k) still stands, so a raise
        // elsewhere is sized against that use, not against the lowered cap: otherwise the raised row's in-cap mint would
        // be refused by the hostile row's overhang (exotic: 100k evil + 100k migrated + the raise must fit 400k).
        vm.prank(governor);
        hub.lowerCap(EVIL, 10_000e18);
        vm.prank(governor);
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x20 | HOUSE), uint128(200_000e18 + 1)));
        _gov(abi.encode(uint8(0x20 | HOUSE), uint128(200_000e18)));
        _pass(48 hours);
        _apply(uint8(0x20 | HOUSE));
        assertEq(hub.room(address(house)), 200_000e18, "the whole raised cap is usable");
        house.mint(alice, 200_000e18);
        assertEq(hub.exoticUsed(), 400_000e18);
    }

    function testFuzz_P4_honestMintInsideItsCapAlwaysGoesThrough(uint256 seed, uint256 x) public {
        // The hostile spoke and the Migrator act at random; the Safe lowers no total.
        for (uint256 i; i < 12; ++i) {
            uint256 s = uint256(keccak256(abi.encode(seed, i)));
            if (s % 3 == 0) h.hostile(s, s % 2 == 0);
            else if (s % 3 == 1) h.migrate(s, s >> 8, s % 5 == 0);
            else h.safeLowerCap(EVIL, s >> 8);
        }
        _clean();
        x = bound(x, 0, 100_000e18);
        house.mint(alice, x);
        assertEq(hub.usedOf(HOUSE), x);
    }

    // ------------------------------------------------------------------ P5

    /// P5 Instant lower: a lower or a freeze by the Safe takes effect in its own transaction, cannot revert for any state
    /// a stranger can create, and cancels every pending raise or unfreeze of the same number; nothing but a new 48 h
    /// proposal by the Safe raises it again.
    /// Fuzzed: which loosening proposals are pending, how long they waited (immature, matured, expired), which of them a
    /// stranger applied first; then the Safe's incident batch; then a stranger applies everything he can.
    function testFuzz_P5_instantLowersNeverRevertAndStick(uint8 pendingMask, uint8 applyMask, uint32 wait, uint256 seed) public {
        // State the loosenings need: a reserve (so the exotic cap may rise), a frozen row, a marked row.
        mod.mint(alice, 100_000e18);
        house.mint(alice, 40_000e18);
        vm.prank(alice);
        usd.transfer(address(hub), 100_000e18);
        vm.startPrank(governor);
        Gov.clear(address(hub));
        hub.freeze(HOUSE);
        Gov.clear(address(hub));
        hub.markLoss(EVIL, 50_000e18);
        vm.stopPrank();
        uint8[5] memory kinds = [uint8(0x00), 0x01, uint8(0x20 | MOD), uint8(0x30 | HOUSE), uint8(0x50 | EVIL)];
        bytes[5] memory payloads = [
            abi.encode(kinds[0], uint128(2_000_000e18)),
            abi.encode(kinds[1], uint128(600_000e18)),
            abi.encode(kinds[2], uint128(500_000e18)),
            abi.encode(kinds[3]),
            abi.encode(kinds[4], uint128(1e18))
        ];
        for (uint256 i; i < 5; ++i) if (pendingMask & (1 << i) != 0) _gov(payloads[i]);
        _pass(bound(wait, 0, 20 days));
        for (uint256 i; i < 5; ++i) {
            if (applyMask & (1 << i) != 0) {
                Gov.asGov(address(hub)); try Gov.tlOf(address(hub)).execute(Gov.idOf(address(hub), kinds[i])) {} catch {}
            }
        }

        // The Safe's batch. Not one call may revert, whatever the stranger did.
        uint128 t = uint128(bound(seed, 0, 1_500_000e18));
        uint128 e = uint128(bound(seed >> 32, 0, 700_000e18));
        uint128 c = uint128(bound(seed >> 64, 0, 600_000e18));
        uint128 m = uint128(bound(seed >> 96, 0, 200_000e18));
        (uint256 t0, uint256 e0, uint256 c0, uint256 m0) = (hub.totalCap(), hub.exoticCap(), _r(MOD).cap, _r(EVIL).mark);
        vm.startPrank(governor);
        Gov.clear(address(hub));
        hub.lowerTotalCap(t);
        Gov.clear(address(hub));
        hub.lowerExoticCap(e);
        Gov.clear(address(hub));
        hub.lowerCap(MOD, c);
        Gov.clear(address(hub));
        hub.freeze(HOUSE);
        Gov.clear(address(hub));
        hub.markLoss(EVIL, m);
        vm.stopPrank();
        (t0, e0, c0, m0) = (t < t0 ? t : t0, e < e0 ? e : e0, c < c0 ? c : c0, m > m0 ? m : m0);
        assertEq(hub.totalCap(), t0);
        assertEq(hub.exoticCap(), e0);
        assertEq(_r(MOD).cap, c0);
        assertTrue(_r(HOUSE).frozen);
        assertEq(_r(EVIL).mark, m0);
        assertEq(Gov.kinds(address(hub)), 0, "every loosening of the same numbers is gone");

        // Afterwards nobody but the Safe (48 h, public) loosens them: a stranger and a hostile spoke try everything.
        _pass(3 days);
        for (uint256 k; k < 96; ++k) {
            Gov.asGov(address(hub)); try Gov.tlOf(address(hub)).execute(Gov.idOf(address(hub), uint8(k))) {} catch {}
        }
        h.hostile(seed, false);
        assertLe(hub.totalCap(), t0);
        assertLe(hub.exoticCap(), e0);
        assertLe(_r(MOD).cap, c0);
        assertTrue(_r(HOUSE).frozen);
        assertGe(_r(EVIL).mark, m0);
        vm.expectRevert(MinterHub.Frozen.selector);
        house.mint(alice, 1);
    }

    /// P5, the exact race: a stranger applies the matured raise in the block before the Safe's lower (the cheapest
    /// coalition of the hub's threat model). The lower still lands, at once, and the raise cannot come back.
    function test_P5_strangerAppliesTheRaiseJustBeforeTheLower() public {
        _gov(abi.encode(uint8(0x20 | MOD), uint128(500_000e18)));
        _pass(48 hours);
        _apply(uint8(0x20 | MOD));
        assertEq(_r(MOD).cap, 500_000e18);
        vm.startPrank(governor);
        Gov.cancel(address(hub), uint8(0x20 | MOD)); // nothing queued any more: a no-op, not a revert
        Gov.clear(address(hub)); // nor the cancelAll that leads the Safe's batch
        hub.lowerCap(MOD, 50_000e18);
        hub.lowerCap(MOD, 80_000e18); // "lowering" upwards is a no-op, never a raise
        vm.stopPrank();
        assertEq(_r(MOD).cap, 50_000e18);
        // The other order: the lower lands first and takes the pending raise with it.
        _gov(abi.encode(uint8(0x20 | MOD), uint128(500_000e18)));
        _pass(48 hours);
        Gov.clear(address(hub));
        vm.prank(governor);
        hub.lowerCap(MOD, 40_000e18);
        vm.expectRevert(Timelock.NothingPending.selector);
        Gov.exec(address(hub), uint8(0x20 | MOD));
        assertEq(_r(MOD).cap, 40_000e18);
        // Only the Safe may use the instant acts.
        vm.startPrank(stranger);
        vm.expectRevert(Governed.NotGovernor.selector);
        hub.lowerCap(MOD, 0);
        vm.expectRevert(Governed.NotGovernor.selector);
        hub.lowerTotalCap(0);
        vm.expectRevert(Governed.NotGovernor.selector);
        hub.lowerExoticCap(0);
        vm.expectRevert(Governed.NotGovernor.selector);
        hub.freeze(MOD);
        vm.expectRevert(Governed.NotGovernor.selector);
        hub.markLoss(MOD, 1);
        vm.expectRevert(Timelock.NotGovernor.selector);
        Gov.tlOf(address(hub)).cancelAll(address(hub)); // nor withdraw what the Safe queued
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ P6

    /// P6 Burn is always open: a spoke with a row, at any cap including 0, frozen or not, can burn up to its outstanding
    /// of its own balance; no governance state, pending proposal, loss, mark or other spoke blocks it. More reverts.
    function testFuzz_P6_burnIsAlwaysOpen(uint256 amount, uint8 state) public {
        house.mint(address(house), 80_000e18);
        evil.mint(address(evil), 100_000e18);
        mod.mint(address(house), 10_000e18); // imdUSD the house holds but did not mint
        // Every tightening and every loss the fuzz picks, plus pending proposals (one left to expire).
        _gov(abi.encode(uint8(0x00), uint128(2_000_000e18)));
        _gov(abi.encode(uint8(0x20 | HOUSE), uint128(150_000e18)));
        vm.startPrank(governor);
        if (state & 1 != 0) hub.lowerCap(HOUSE, 0);
        if (state & 2 != 0) hub.freeze(HOUSE);
        if (state & 4 != 0) hub.lowerTotalCap(0);
        if (state & 8 != 0) hub.lowerExoticCap(0);
        if (state & 16 != 0) hub.markLoss(HOUSE, type(uint128).max);
        vm.stopPrank();
        if (state & 32 != 0) house.report(30_000e18);
        if (state & 64 != 0) evil.report(100_000e18);
        if (state & 128 != 0) _pass(30 days);
        uint256 out = _r(HOUSE).outstanding;
        amount = bound(amount, 0, out);
        house.burn(amount);
        assertEq(_r(HOUSE).outstanding, out - amount);
        house.burn(out - amount);
        // Never more than it minted and has not burned or reported, even though it holds more imdUSD (minted elsewhere).
        assertGe(usd.balanceOf(address(house)), 10_000e18);
        vm.expectRevert(MinterHub.OverBurn.selector);
        house.burn(1);
    }

    // ------------------------------------------------------------------ P7

    /// P7 No seizure: the hub burns imdUSD only from its caller's own balance. A hostile spoke can move or destroy only
    /// imdUSD an account approved to IT or sent to it: not a stranger's, and not that of a holder who approved the hub.
    function test_P7_noSeizure() public {
        mod.mint(alice, 50_000e18);
        mod.mint(bob, 50_000e18);
        vm.prank(bob);
        usd.approve(address(hub), type(uint256).max); // bob approved the HUB (not the spoke)
        evil.mint(address(evil), 60_000e18);
        evil.report(20_000e18);
        Call[] memory c = new Call[](9);
        c[0] = Call(address(hub), abi.encodeWithSignature("burn(address,uint256)", alice, 1e18));
        c[1] = Call(address(hub), abi.encodeWithSignature("burnFrom(address,uint256)", alice, 1e18));
        c[2] = Call(address(usd), abi.encodeCall(ImdUSD.burn, (alice, 1e18)));
        c[3] = Call(address(usd), abi.encodeCall(IERC20.transferFrom, (bob, address(evil), 1e18)));
        c[4] = Call(address(usd), abi.encodeCall(IERC20.transferFrom, (address(hub), address(evil), 1)));
        c[5] = Call(address(hub), abi.encodeCall(MinterHub.payReserve, (70_000e18))); // more than it holds
        c[6] = Call(address(hub), abi.encodeCall(MinterHub.cover, (EVIL, 5_000e18))); // its own balance: fine
        c[7] = Call(address(hub), abi.encodeCall(MinterHub.burn, (40_000e18))); // its own balance: fine
        c[8] = Call(address(hub), abi.encodeCall(MinterHub.burn, (1)));
        uint256 ok = evil.run(c);
        assertEq(ok, (1 << 6) | (1 << 7), "only the two acts on its own balance went through");
        assertEq(usd.balanceOf(alice), 50_000e18);
        assertEq(usd.balanceOf(bob), 50_000e18, "an approval to the hub gives a spoke nothing");
        assertEq(usd.balanceOf(address(evil)), 15_000e18);
        // `cover` burns the caller's balance, for any caller: a stranger covering spends his own, never the named row's.
        vm.prank(alice);
        hub.cover(EVIL, 1_000e18);
        assertEq(usd.balanceOf(alice), 49_000e18);
        assertEq(usd.balanceOf(address(evil)), 15_000e18);
        // A spoke that was given an allowance moves exactly that (obligation b), and no more.
        vm.prank(alice);
        usd.approve(address(mod), 2_000e18);
        mod.burnFrom(alice, 2_000e18);
        vm.expectRevert();
        mod.burnFrom(alice, 1);
    }

    // ------------------------------------------------------------------ P8

    /// P8 Loss bound: whatever a spoke's code does and whatever it reports, the imdUSD it leaves unbacked is at most its
    /// used, hence at most the cap in force when it minted; the system's whole exotic loss is at most the exotic cap.
    function testFuzz_P8_lossBound(uint256 seed) public {
        address sink = makeAddr("accomplice");
        uint256 minted;
        uint256 burned;
        for (uint256 i; i < 10; ++i) {
            uint256 s = uint256(keccak256(abi.encode(seed, i)));
            uint256 x = bound(s >> 8, 0, 150_000e18);
            if (s % 4 == 0) {
                try evil.mint(sink, x) {
                    minted += x;
                } catch {}
            } else if (s % 4 == 1) {
                try evil.report(x) {} catch {} // true, false or absent reports
            } else if (s % 4 == 2) {
                try evil.mint(address(evil), x) {
                    minted += x;
                } catch {}
            } else {
                x = bound(x, 0, usd.balanceOf(address(evil)));
                try evil.burn(x) {
                    burned += x;
                } catch {}
            }
        }
        // What it put into circulation and did not take back is exactly what its row counts, within its cap.
        assertLe(hub.usedOf(EVIL), 100_000e18);
        assertEq(minted - burned, hub.usedOf(EVIL), "supply through the spoke == its used (the reserve was empty)");
        assertLe(hub.unbacked(), hub.usedOf(EVIL));
        // Every exotic spoke at its worst together: the exotic cap bounds the sum.
        try house.mint(sink, 100_000e18) {} catch {}
        house.report(type(uint256).max);
        assertLe(hub.exoticUsed(), EXOTIC);
        assertLe(hub.unbacked(), EXOTIC);
    }

    // ------------------------------------------------------------------ P9

    /// P9 Loss is seen: from the transaction in which a loss is reported or marked, `hub.unbacked()` includes it less the
    /// reserve, `Ledger.unbacked()` includes `hub.unbacked()`, and the brake acts on the sum. Only burning imdUSD lowers
    /// bad; lowering a Safe mark takes 48 h.
    function test_P9_lossIsSeenByTheCoreBrake() public {
        _borrow(alice, 500e18, 300_000e18);
        house.mint(carol, 60_000e18);
        mod.mint(address(mod), 4_000e18);
        mod.pay(4_000e18); // a reserve of 4,000
        uint256 allowed = usd.totalSupply() * params.unbackedBrake() / 1e18; // 1% of supply
        assertEq(ledger.unbacked(), 0);
        _borrow(bob, 50e18, 1_000e18);

        // A loss of 12,000 against a 4,000 reserve: the reserve burns at once, 8,000 stays, in the same transaction.
        house.report(12_000e18);
        assertEq(usd.balanceOf(address(hub)), 0, "reserve burned against the loss");
        assertEq(_r(HOUSE).bad, 8_000e18);
        assertEq(_r(HOUSE).covered, 4_000e18, "the reserve's part stays counted against the row");
        assertEq(hub.usedOf(HOUSE), 60_000e18, "and frees no room");
        assertEq(hub.unbacked(), 8_000e18);
        assertEq(ledger.unbacked(), 8_000e18, "the core reads the hub's loss");
        assertGt(ledger.unbacked(), allowed);
        vm.expectPartialRevert(LedgerCommon.Braked.selector);
        this.borrowAs(bob, 0, 1_000e18); // same block: new core debt is stopped
        // The Treasury's imdUSD offsets only the Ledger's own bad debt, never a spoke's loss.
        mod.mint(address(treasury), 20_000e18);
        assertEq(ledger.unbacked(), 8_000e18);
        // Anyone covers by burning imdUSD; the brake reopens at once.
        vm.prank(carol);
        hub.cover(HOUSE, 8_000e18);
        assertEq(ledger.unbacked(), 0);
        this.borrowAs(bob, 0, 1_000e18);

        // A Safe mark does the same, instantly, up to the row's use; lowering it is 48 h.
        vm.prank(governor);
        hub.markLoss(HOUSE, 1_000_000e18);
        assertEq(hub.unbacked(), hub.usedOf(HOUSE) - _r(HOUSE).covered, "a mark counts up to used less what the reserve paid");
        vm.expectPartialRevert(LedgerCommon.Braked.selector);
        this.borrowAs(bob, 0, 1_000e18);
        vm.prank(governor);
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x50 | HOUSE), uint128(1_000_000e18))); // not lower
        _gov(abi.encode(uint8(0x50 | HOUSE), uint128(0)));
        vm.expectPartialRevert(Timelock.TooEarly.selector);
        _applyX(uint8(0x50 | HOUSE));
        assertEq(hub.unbacked(), hub.usedOf(HOUSE) - _r(HOUSE).covered);
        _pass(48 hours);
        _apply(uint8(0x50 | HOUSE));
        assertEq(hub.unbacked(), 0);
        assertEq(hub.marks(), 0);
        this.borrowAs(bob, 0, 1_000e18);
        _assertSupply();
    }

    function borrowAs(address u, uint256 coll, uint256 debt) external {
        _borrow(u, coll, debt);
    }

    function _applyX(uint8 kind) internal {
        Gov.exec(address(hub), kind);
    }

    /// P9: a report can only raise bad; bad falls only by imdUSD burned against it (by the caller or from the reserve).
    function testFuzz_P9_badFallsOnlyByBurning(uint256 loss, uint256 reserveIn, uint256 pay) public {
        house.mint(alice, 100_000e18);
        loss = bound(loss, 0, 120_000e18);
        reserveIn = bound(reserveIn, 0, 50_000e18);
        mod.mint(address(mod), reserveIn);
        mod.pay(reserveIn);
        uint256 supply = usd.totalSupply();
        uint256 moved = house.report(loss);
        uint256 fromReserve = moved < reserveIn ? moved : reserveIn;
        assertEq(_r(HOUSE).bad, moved - fromReserve);
        assertEq(usd.totalSupply(), supply - fromReserve, "the reserve was burned, not moved");
        pay = bound(pay, 0, 100_000e18);
        supply = usd.totalSupply();
        vm.prank(alice);
        uint256 paid = hub.cover(HOUSE, pay);
        assertEq(paid, pay < moved - fromReserve ? pay : moved - fromReserve);
        assertEq(usd.totalSupply(), supply - paid);
        assertEq(_r(HOUSE).bad, moved - fromReserve - paid);
        assertEq(hub.unbacked(), _r(HOUSE).bad > usd.balanceOf(address(hub)) ? _r(HOUSE).bad - usd.balanceOf(address(hub)) : 0);
    }

    // ------------------------------------------------------------------ P10

    /// P10 Under-reporting is bounded, not prevented: a spoke that reports nothing cannot exceed P8, and every reader can
    /// read used per spoke and treat it as at risk in full; the Safe's mark makes it count at once.
    function test_P10_underReportingIsBoundedAndReadable() public {
        evil.mint(makeAddr("gone"), 100_000e18); // the backing is gone; the spoke says nothing
        assertEq(hub.unbacked(), 0, "nothing reported: nothing seen (the stated limit)");
        assertEq(hub.usedOf(EVIL), 100_000e18, "but the whole exposure is readable");
        (uint256 bad, uint256 mark) = hub.lossOf(address(evil));
        assertEq(bad + mark, 0);
        assertEq(evil.assets(), 0, "the keeper's check: assets under used");
        vm.expectRevert(MinterHub.OverCap.selector);
        evil.mint(address(evil), 1); // and it cannot grow
        vm.prank(governor);
        hub.markLoss(EVIL, 70_000e18);
        assertEq(hub.unbacked(), 70_000e18);
        (bad, mark) = hub.lossOf(address(evil));
        assertEq(mark, 70_000e18);
        // A late report on top of the mark counts the larger of the two, never their sum.
        evil.report(100_000e18);
        assertEq(hub.unbacked(), 100_000e18);
        assertEq(ledger.unbacked(), 100_000e18);
    }

    // ------------------------------------------------------------------ P11

    /// P11 Reserve: reserve imdUSD leaves the hub only by being burned against bad (anyone may trigger it) or to the
    /// Treasury by a 48 h proposal that is refused while any bad or mark stands. No spoke can withdraw it.
    function test_P11_reserve() public {
        mod.mint(address(mod), 30_000e18);
        mod.pay(20_000e18);
        assertEq(hub.paidIn(MOD), 20_000e18);
        vm.prank(address(mod));
        usd.transfer(address(hub), 10_000e18); // a plain transfer is reserve too
        assertEq(hub.reserve(), 30_000e18);
        // No spoke function takes it out.
        Call[] memory c = new Call[](3);
        c[0] = Call(address(usd), abi.encodeCall(IERC20.transferFrom, (address(hub), address(evil), 1)));
        c[1] = Call(address(hub), abi.encodeWithSignature("withdrawReserve(uint256)", 1));
        c[2] = Call(address(hub), abi.encodeCall(MinterHub.coverFromReserve, (EVIL))); // nothing bad: burns nothing
        evil.run(c);
        assertEq(hub.reserve(), 30_000e18);
        // Release: to the Treasury only, 48 h, by the Safe's proposal.
        _gov(abi.encode(uint8(0x03), uint256(5_000e18)));
        vm.expectPartialRevert(Timelock.TooEarly.selector);
        _applyX(0x03);
        _pass(48 hours);
        // A loss arrives before the apply: the release is refused at apply and holds only its own slot.
        house.mint(alice, 50_000e18);
        house.report(40_000e18); // burns the 30,000 reserve, 10,000 bad stands
        assertEq(hub.reserve(), 0);
        mod.mint(address(mod), 7_000e18);
        mod.pay(7_000e18);
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.exec(address(hub), 0x03);
        assertEq(hub.reserve(), 7_000e18);
        assertEq(hub.unbacked(), 3_000e18, "reserve income counts against the loss before anyone triggers the burn");
        vm.prank(stranger);
        assertEq(hub.coverFromReserve(HOUSE), 7_000e18); // anyone
        assertEq(hub.reserve(), 0);
        vm.prank(alice);
        hub.cover(HOUSE, 3_000e18);
        // Refused at propose while a mark stands, too.
        mod.mint(address(mod), 5_000e18);
        mod.pay(5_000e18);
        vm.startPrank(governor);
        Gov.cancel(address(hub), 0x03);
        hub.markLoss(MOD, 1);
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x03), uint256(5_000e18)));
        vm.stopPrank();
        _gov(abi.encode(uint8(0x50 | MOD), uint128(0)));
        _pass(48 hours);
        _apply(uint8(0x50 | MOD));
        _gov(abi.encode(uint8(0x03), uint256(5_000e18)));
        _pass(48 hours);
        uint256 t0 = usd.balanceOf(address(treasury));
        _apply(0x03);
        assertEq(usd.balanceOf(address(treasury)) - t0, 5_000e18);
        assertEq(hub.reserve(), 0);
        _assertSupply();
    }

    /// The reserve rule: the exotic cap rises only as far as exoticFloor + reserve x reserveMultiple, and a release may
    /// not pull the reserve out from under the exotic cap in force.
    function test_P11_reserveRuleBoundsTheExoticCap() public {
        vm.prank(governor);
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x01), uint128(EXOTIC + 1)));
        mod.mint(address(mod), 10_000e18);
        mod.pay(10_000e18); // reserve 10,000 x 3
        vm.prank(governor);
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x01), uint128(EXOTIC + 30_000e18 + 1)));
        _gov(abi.encode(uint8(0x01), uint128(EXOTIC + 30_000e18)));
        _pass(48 hours);
        _apply(0x01);
        assertEq(hub.exoticCap(), EXOTIC + 30_000e18);
        vm.prank(governor);
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x03), uint256(1))); // would leave the cap over floor + reserve x multiple
        vm.prank(governor);
        hub.lowerExoticCap(EXOTIC);
        _gov(abi.encode(uint8(0x03), uint256(10_000e18)));
        // The rule itself moves by 48 h proposal.
        _gov(abi.encode(uint8(0x02), uint128(500_000e18), uint32(5)));
        _pass(48 hours);
        _apply(0x02);
        _apply(0x03);
        assertEq(hub.exoticFloor(), 500_000e18);
        assertEq(hub.reserveMultiple(), 5);
    }

    // ------------------------------------------------------------------ P12

    /// P12 Supply identity: totalSupply == Σ ilk.debt + Σ ilk.badDebt + reserveBacked + Σ used (+ bridge received − sent,
    /// zero here), through every kind of move.
    function test_P12_supplyIdentity() public {
        _assertSupply();
        _borrow(alice, 100e18, 50_000e18);
        _assertSupply();
        mod.mint(bob, 40_000e18);
        house.mint(address(house), 30_000e18);
        _assertSupply();
        v1.mint(carol, 9_000e18);
        vm.startPrank(carol);
        v1.approve(address(migrator), 9_000e18);
        migrator.toV2(9_000e18);
        usd.approve(address(migrator), 4_000e18);
        migrator.toV1(4_000e18);
        vm.stopPrank();
        _assertSupply();
        house.pay(5_000e18); // reserve: still supply, still counted in the row
        _assertSupply();
        house.report(12_000e18); // 5,000 burned from the reserve, 7,000 bad
        _assertSupply();
        vm.prank(bob);
        hub.cover(HOUSE, 7_000e18);
        house.burn(13_000e18);
        _assertSupply();
        _pass(30 days); // core interest accrues and is minted on accrual
        _assertSupply();
        evil.flash(1_000_000e18, new Call[](0));
        _assertSupply();
        // the 5,000 the reserve paid stays in the house row as covered (used, not supply).
        assertEq(hub.totalUsed(), 42_000e18 + 5_000e18 + 5_000e18 + 5_000e18);
        assertEq(hub.totalCovered(), 5_000e18);
        // Paid back into the reserve by anyone, or turned back into outstanding by the spoke: the identity holds each way.
        vm.startPrank(bob);
        usd.approve(address(hub), 2_000e18);
        assertEq(hub.repayReserve(HOUSE, 2_000e18), 2_000e18);
        vm.stopPrank();
        _assertSupply();
        assertEq(house.restore(10_000e18), 3_000e18, "only what it owes");
        _assertSupply();
        assertEq(hub.totalCovered(), 0);
        assertEq(hub.reserve(), 5_000e18, "the reserve is whole again");
    }

    /// A review before wave 6: RELEASE_COVERED forgives at most what is still covered at apply (clamped), so a stranger's
    /// repayment in the 48 h shortens it and never makes it fail or release room the row does not owe.
    function test_A_releaseCoveredIsClampedAtApply() public {
        house.mint(carol, 60_000e18);
        mod.mint(address(mod), 4_000e18);
        mod.pay(4_000e18); // a reserve
        house.report(10_000e18); // the reserve pays 4,000: covered
        assertEq(_r(HOUSE).covered, 4_000e18);
        _gov(abi.encode(uint8(0x60 | HOUSE), uint128(4_000e18)));
        vm.startPrank(carol);
        usd.approve(address(hub), 3_000e18);
        hub.repayReserve(HOUSE, 3_000e18);
        vm.stopPrank();
        uint256 used = hub.usedOf(HOUSE);
        _pass(48 hours);
        _apply(uint8(0x60 | HOUSE));
        assertEq(_r(HOUSE).covered, 0);
        assertEq(hub.usedOf(HOUSE), used - 1_000e18, "only the 1,000 still covered was released");
        assertEq(hub.totalCovered(), 0);
    }

    // ------------------------------------------------------------------ P13

    /// P13 Supply readers: nothing the hub measures uses `totalSupply()`; caps run on its own counters, so a flash mint
    /// changes none of them, and `circulating()` stays the pre-transaction supply through mints and burns in the tx.
    function test_P13_flashMintMovesNoHubCounter() public {
        mod.mint(alice, 100_000e18);
        evil.mint(address(evil), 30_000e18);
        uint256 supply = usd.totalSupply();
        (uint256 tu, uint256 eu, uint256 room) = (hub.totalUsed(), hub.exoticUsed(), hub.room(address(evil)));
        // Inside one flash loan of 5M: pay 5M into the hub's reserve? (refused: it could not be repaid.) Mint to the cap
        // (bounded by the CAP, not by the inflated supply), burn it all, mint again, read circulating().
        Call[] memory c = new Call[](6);
        c[0] = Call(address(hub), abi.encodeCall(MinterHub.mint, (address(evil), 70_000e18)));
        c[1] = Call(address(hub), abi.encodeCall(MinterHub.mint, (address(evil), 1))); // over the cap: refused
        c[2] = Call(address(hub), abi.encodeCall(MinterHub.burn, (100_000e18)));
        c[3] = Call(address(hub), abi.encodeCall(MinterHub.mint, (address(evil), 30_000e18)));
        c[4] = Call(address(hub), abi.encodeCall(MinterHub.room, (address(evil))));
        c[5] = Call(address(usd), abi.encodeCall(ImdUSD.circulating, ()));
        evil.flash(5_000_000e18, c);
        assertEq(evil.lastOk(), 0x3d, "every call but the over-cap mint went through");
        assertEq(abi.decode(evil.lastReturn(), (uint256)), supply, "circulating() inside the tx == the pre-tx supply");
        assertEq(usd.totalSupply(), supply);
        assertEq(hub.totalUsed(), tu);
        assertEq(hub.exoticUsed(), eu);
        assertEq(hub.room(address(evil)), room);
        assertEq(hub.unbacked(), 0);
        _assertSupply();
    }

    /// P13, the stated effects on the redemption fee base: hub-minted supply counts in `feeBase()` only after standing
    /// 1 to 2 hours; a hub burn lowers it at once. (The cost table: a 1:1 mint dilutes a redemption's fee ramp
    /// only if held across a whole bucket.)
    function test_P13_hubSupplyInTheFeeBase() public {
        _borrow(alice, 100e18, 90_000e18);
        _pass(3 hours);
        uint256 base = usd.feeBase();
        assertEq(base, usd.totalSupply());
        mod.mint(bob, 90_000e18); // doubles the supply through the hub
        assertEq(usd.feeBase(), base, "not counted in the same block");
        _pass(59 minutes);
        assertEq(usd.feeBase(), base, "nor within the hour");
        _pass(2 hours);
        assertEq(usd.feeBase(), usd.totalSupply(), "counted once it has stood 1 to 2 hours");
        mod.burnFrom(_approve(bob, address(mod), 60_000e18), 60_000e18);
        assertEq(usd.feeBase(), usd.totalSupply(), "a hub burn lowers the base at once");
        assertEq(usd.circulating(), usd.totalSupply());
    }

    // ------------------------------------------------------------------ P14

    /// P14 Governance order: any order of applying matured proposals, by anyone, leaves the caps consistent: every
    /// proposal is checked again at apply against the numbers then in force; one that no longer fits reverts at apply and
    /// holds only its own slot; the Safe can always cancel it.
    function testFuzz_P14_anyApplyOrder(uint256 seed) public {
        // Five proposals, each valid alone when proposed, not all valid together (total 650k < 300k+40k + 115k + 100k
        // + 100k + 60k; exotic 320k < 115k + 100k + 100k + 60k).
        mod.mint(alice, 150_000e18);
        house.mint(alice, 90_000e18);
        TestSpoke extra = new TestSpoke(hub);
        MinterHub.NewSpoke[] memory list = new MinterHub.NewSpoke[](1);
        list[0] = MinterHub.NewSpoke(address(extra), 60_000e18, true, 0);
        uint8[5] memory kinds = [uint8(0x00), 0x01, 0x10, uint8(0x20 | MOD), uint8(0x20 | HOUSE)];
        _gov(abi.encode(kinds[0], uint128(650_000e18)));
        _gov(abi.encode(kinds[1], uint128(320_000e18)));
        _gov(abi.encode(kinds[2], list));
        _gov(abi.encode(kinds[3], uint128(340_000e18)));
        _gov(abi.encode(kinds[4], uint128(115_000e18)));
        _pass(48 hours + bound(seed >> 200, 0, 13 days));
        // A random permutation, applied by a stranger.
        for (uint256 i = 5; i > 1; --i) {
            uint256 j = uint256(keccak256(abi.encode(seed, i))) % i;
            (kinds[i - 1], kinds[j]) = (kinds[j], kinds[i - 1]);
        }
        uint256 refused;
        for (uint256 i; i < 5; ++i) {
            bytes32 before = _stateHash();
            uint256 pendingBefore = Gov.kinds(address(hub));
            Gov.asGov(address(hub)); try Gov.tlOf(address(hub)).execute(Gov.idOf(address(hub), kinds[i])) {
                assertEq(Gov.kinds(address(hub)), pendingBefore & ~(uint256(1) << kinds[i]), "exactly its slot is freed");
            } catch {
                ++refused;
                assertEq(_stateHash(), before, "a refused proposal changes nothing");
                assertEq(Gov.kinds(address(hub)), pendingBefore, "and holds only its own slot");
            }
            (uint256 sum, uint256 exotic) = _capSums();
            assertLe(sum, hub.totalCap(), "cap rule: caps inside the total");
            assertLe(exotic, hub.exoticCap(), "cap rule: exotic caps inside the exotic cap");
            assertLe(hub.exoticCap(), hub.totalCap());
        }
        assertGt(refused, 0, "they cannot all apply");
        // What was refused is still there for the Safe to cancel; cancelling is always possible.
        vm.startPrank(governor);
        for (uint256 i; i < 5; ++i) Gov.cancel(address(hub), kinds[i]);
        vm.stopPrank();
        assertEq(Gov.kinds(address(hub)), 0);
        // And whatever landed, each spoke can use the whole of its cap (P4 follows from the rule).
        for (uint256 i; i < hub.spokeCount(); ++i) {
            MinterHub.Spoke memory s = _r(i);
            assertEq(hub.room(s.spoke), s.cap - s.outstanding - s.bad);
        }
    }

    function _stateHash() internal view returns (bytes32 hsh) {
        hsh = keccak256(abi.encode(hub.totalCap(), hub.exoticCap(), hub.exoticFloor(), hub.reserveMultiple(), hub.spokeCount()));
        for (uint256 i; i < hub.spokeCount(); ++i) hsh = keccak256(abi.encode(hsh, _r(i)));
    }

    /// P14: an expired proposal cannot be applied and blocks only its own slot.
    function test_P14_expiredProposalHoldsOnlyItsSlot() public {
        _gov(abi.encode(uint8(0x00), uint128(2_000_000e18)));
        _pass(48 hours + 7 days + 1);
        vm.expectPartialRevert(Timelock.Expired.selector);
        _applyX(0x00);
        _gov(abi.encode(uint8(0x20 | MOD), uint128(400_000e18))); // an expired operation blocks nothing
        vm.prank(governor);
        hub.lowerTotalCap(900_000e18); // the instant act lands whatever is queued or expired
        assertEq(hub.totalCap(), 900_000e18);
        vm.prank(governor);
        Gov.cancel(address(hub), 0x00); // the expired one is withdrawn without a revert
        assertEq(Gov.kinds(address(hub)), uint256(1) << (0x20 | MOD));
    }

    // ------------------------------------------------------------------ P15

    /// P15 Governance cannot be bricked: no spoke, stranger or pending proposal can stop the Safe from proposing,
    /// cancelling, lowering, freezing or marking. The hub has no owner, upgrade, wirer or seal.
    function test_P15_governanceCannotBeBricked() public {
        string[8] memory absent = [
            "owner()", "wirer()", "seal()", "wire(address)", "upgradeTo(address)", "transferOwnership(address)",
            "setGovernor(address)", "initialize(address)"
        ];
        for (uint256 i; i < 8; ++i) {
            (bool ok,) = address(hub).call(abi.encodeWithSignature(absent[i], address(this)));
            assertFalse(ok, absent[i]);
        }
        assertEq(hub.governor(), governor);
        // Every class of slot is pending (some will expire), the hostile spoke is at its cap with a loss, and it and a
        // stranger call everything they can.
        evil.mint(address(evil), 100_000e18);
        evil.report(60_000e18);
        mod.mint(address(mod), 1_000e18);
        mod.pay(1_000e18);
        vm.startPrank(governor);
        hub.freeze(HOUSE);
        hub.markLoss(MOD, 5e18);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x00), uint128(2_000_000e18)));
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x02), uint128(1), uint32(1)));
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x20 | MOD), uint128(400_000e18)));
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x30 | HOUSE)));
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x40 | EVIL), uint16(5_000)));
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x50 | MOD), uint128(1e18)));
        vm.stopPrank();
        for (uint256 i; i < 20; ++i) h.hostile(uint256(keccak256(abi.encode("brick", i))), i % 2 == 0);
        _pass(20 days); // all expired
        for (uint256 i; i < 20; ++i) h.strangerApply(uint256(keccak256(abi.encode("apply", i))));
        _clean();
        // The Safe still does everything.
        vm.startPrank(governor);
        hub.lowerCap(EVIL, 0);
        hub.lowerTotalCap(500_000e18);
        hub.lowerExoticCap(300_000e18);
        hub.freeze(EVIL);
        hub.markLoss(EVIL, 100_000e18);
        Gov.cancel(address(hub), uint8(0x00));
        Gov.cancel(address(hub), uint8(0x02));
        Gov.cancel(address(hub), uint8(0x20 | MOD));
        Gov.cancel(address(hub), uint8(0x30 | HOUSE));
        Gov.cancel(address(hub), uint8(0x40 | EVIL));
        Gov.cancel(address(hub), uint8(0x50 | MOD));
        Gov.cancel(address(hub), uint8(0x7f)); // an empty slot: no revert
        assertEq(Gov.kinds(address(hub)), 0);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x02), uint128(EXOTIC), uint32(2)));
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x40 | MOD), uint16(100)));
        vm.stopPrank();
        _pass(48 hours);
        _apply(0x02);
        _apply(uint8(0x40 | MOD));
        assertEq(hub.reserveShare(address(mod)), 100);
        // A stranger can neither propose nor cancel.
        vm.startPrank(stranger);
        vm.expectRevert(Governed.NotGovernor.selector);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x00), uint128(1)));
        vm.expectRevert(Governed.NotGovernor.selector);
        Gov.cancel(address(hub), uint8(0x00));
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ P16

    /// P16 Minter set: the token's minters are the Ledger and the hub (fixed in one `wire`) and one bridge (set once,
    /// 48 h); nothing can add, replace or remove one (the Migrator is a spoke: by design). The hub has no way to mint
    /// except for a row's spoke inside P1 and P3.
    function test_P16_minterSet() public {
        assertTrue(usd.isMinter(address(ledger)));
        assertTrue(usd.isMinter(address(hub)));
        assertEq(usd.hub(), address(hub));
        assertEq(usd.bridge(), address(0));
        address[9] memory not_ = [
            address(migrator), address(mod), address(house), address(evil), address(params), address(treasury), governor,
            address(this), address(0)
        ];
        for (uint256 i; i < 9; ++i) {
            assertFalse(usd.isMinter(not_[i]));
            vm.prank(not_[i]);
            vm.expectRevert(ImdUSD.Unauthorized.selector);
            usd.mint(not_[i], 1);
            vm.prank(not_[i]);
            vm.expectRevert(ImdUSD.Unauthorized.selector);
            usd.burn(alice, 1);
        }
        // Wired once; the old minter setters are gone; only Parameters' timelock names the bridge.
        vm.expectRevert(ImdUSD.AlreadySet.selector);
        usd.wire(address(evil), address(evil), address(evil));
        string[4] memory absent = ["setKeeper(address)", "setHub(address)", "keeper()", "migrator()"];
        for (uint256 i; i < 4; ++i) {
            (bool ok,) = address(usd).call(abi.encodeWithSignature(absent[i], address(evil)));
            assertFalse(ok, absent[i]);
        }
        vm.expectRevert(ImdUSD.Unauthorized.selector);
        usd.setBridge(address(evil));
        // The hub mints for nobody but a row's spoke: not the Safe, the Ledger, the Treasury, a stranger.
        address[5] memory callers = [governor, address(ledger), address(treasury), stranger, address(this)];
        for (uint256 i; i < 5; ++i) {
            vm.startPrank(callers[i]);
            vm.expectRevert(MinterHub.NotSpoke.selector);
            hub.mint(callers[i], 1);
            vm.expectRevert(MinterHub.NotSpoke.selector);
            hub.burn(0);
            vm.expectRevert(MinterHub.NotSpoke.selector);
            hub.reportLoss(1);
            vm.expectRevert(MinterHub.NotSpoke.selector);
            hub.payReserve(0);
            vm.stopPrank();
        }
        // A spoke with code but no row (public for 48 h before it can mint) mints nothing until its row applies.
        TestSpoke fresh = new TestSpoke(hub);
        MinterHub.NewSpoke[] memory list = new MinterHub.NewSpoke[](1);
        list[0] = MinterHub.NewSpoke(address(fresh), 1_000e18, false, 0);
        _gov(abi.encode(uint8(0x10), list));
        vm.expectRevert(MinterHub.NotSpoke.selector);
        fresh.mint(alice, 1);
        _pass(48 hours - 1);
        vm.expectRevert(MinterHub.NotSpoke.selector);
        fresh.mint(alice, 1);
        _pass(1);
        _apply(0x10);
        fresh.mint(alice, 1_000e18);
        assertFalse(usd.isMinter(address(fresh)));
    }

    // ------------------------------------------------------------------ the Migrator as a spoke (by design)

    function test_migratorIsAnOrdinarySpoke() public {
        v1.mint(alice, 200_000e18);
        vm.startPrank(alice);
        v1.approve(address(migrator), type(uint256).max);
        vm.expectRevert(Migrator.OverLine.selector);
        migrator.toV2(100_000e18 + 1);
        migrator.toV2(60_000e18);
        vm.stopPrank();
        assertEq(hub.usedOf(MIG), 60_000e18);
        assertEq(migrator.outstanding(), 60_000e18);
        assertEq(migrator.assets(), 60_000e18);
        // The Safe closes it mid-flow, at once: no new conversion; the way back is never blocked.
        vm.startPrank(governor);
        hub.lowerCap(MIG, 0);
        hub.freeze(MIG);
        hub.lowerTotalCap(0);
        vm.stopPrank();
        vm.prank(alice);
        vm.expectRevert(Migrator.OverLine.selector);
        migrator.toV2(1);
        // A donation of v1 creates no room either way.
        v1.mint(address(migrator), 50_000e18);
        assertEq(hub.room(address(migrator)), 0);
        vm.startPrank(alice);
        vm.expectRevert(); // no allowance: the hub burns only its caller's own balance, so the Migrator must pull first
        migrator.toV1(60_000e18);
        usd.approve(address(migrator), type(uint256).max);
        migrator.toV1(60_000e18);
        vm.expectRevert(); // nothing outstanding: donated v1 cannot be taken out
        migrator.toV1(1);
        vm.stopPrank();
        assertEq(v1.balanceOf(alice), 200_000e18);
        assertEq(hub.usedOf(MIG), 0);
        _assertSupply();
    }

    // ------------------------------------------------------------------ construction and ADD_SPOKE

    function test_constructorNumbers() public {
        assertEq(hub.totalCap(), TOTAL);
        assertEq(hub.exoticCap(), EXOTIC);
        assertEq(hub.exoticFloor(), EXOTIC);
        assertEq(hub.reserveMultiple(), 3);
        vm.expectRevert(MinterHub.BadConfig.selector);
        new MinterHub(usd, Gov.tl(governor), address(treasury), 100, 101, 101, 3); // exotic over the total
        vm.expectRevert(MinterHub.BadConfig.selector);
        new MinterHub(usd, Gov.tl(governor), address(treasury), 100, 51, 50, 3); // exotic over the floor: no reserve yet
        vm.expectRevert(Governed.ZeroAddress.selector);
        new MinterHub(usd, address(0), address(treasury), 0, 0, 0, 0); // no Timelock
        vm.expectRevert(Governed.ZeroAddress.selector);
        new MinterHub(usd, makeAddr("not a contract"), address(treasury), 0, 0, 0, 0);
        vm.expectRevert(Governed.ZeroAddress.selector);
        new MinterHub(usd, Gov.tl(governor), address(0), 0, 0, 0, 0);
        MinterHub empty = new MinterHub(usd, Gov.tl(governor), address(treasury), 0, 0, 0, 0);
        assertEq(empty.spokeCount(), 0);
        assertEq(empty.unbacked(), 0);
        assertEq(empty.room(address(mod)), 0);
    }

    function test_addSpokeValidation() public {
        MinterHub.NewSpoke[] memory one = new MinterHub.NewSpoke[](1);
        vm.startPrank(governor);
        address[6] memory bad = [makeAddr("no code"), address(usd), address(hub), address(ledger), address(mod), address(migrator)];
        for (uint256 i; i < 6; ++i) {
            one[0] = MinterHub.NewSpoke(bad[i], 1, false, 0);
            vm.expectRevert(MinterHub.BadConfig.selector);
            Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x10), one));
        }
        address s1 = address(new TestSpoke(hub));
        one[0] = MinterHub.NewSpoke(s1, 1, false, 5_001); // reserve share over 50%
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x10), one));
        one[0] = MinterHub.NewSpoke(s1, 400_001e18, false, 0); // Σ caps over the total (600k + 400,001)
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x10), one));
        one[0] = MinterHub.NewSpoke(s1, 100_001e18, true, 0); // Σ exotic caps over the exotic cap (300k + 100,001)
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x10), one));
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x10), new MinterHub.NewSpoke[](0)));
        MinterHub.NewSpoke[] memory two = new MinterHub.NewSpoke[](2);
        (two[0], two[1]) = (MinterHub.NewSpoke(s1, 1, false, 0), MinterHub.NewSpoke(s1, 1, false, 0)); // twice in one list
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x10), two));
        MinterHub.NewSpoke[] memory nine = new MinterHub.NewSpoke[](9);
        for (uint256 i; i < 9; ++i) nine[i] = MinterHub.NewSpoke(address(new TestSpoke(hub)), 0, false, 0);
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x10), nine)); // more than 8 in one proposal
        // Unknown kinds and rows that do not exist.
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x04), uint256(0)));
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x11), one));
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x60), uint256(0)));
        vm.expectRevert(MinterHub.OutOfBounds.selector);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x24), uint128(1)));
        vm.expectRevert(MinterHub.OutOfBounds.selector);
        hub.lowerCap(4, 0);
        vm.expectRevert(MinterHub.OutOfBounds.selector);
        hub.freeze(16);
        vm.stopPrank();
        // Sixteen rows at most, for good: 4 here + 8 + 4, then no more.
        for (uint256 round; round < 2; ++round) {
            uint256 n = round == 0 ? 8 : 4;
            MinterHub.NewSpoke[] memory more = new MinterHub.NewSpoke[](n);
            for (uint256 i; i < n; ++i) more[i] = MinterHub.NewSpoke(address(new TestSpoke(hub)), 1e18, i % 2 == 0, 0);
            _gov(abi.encode(uint8(0x10), more));
            _pass(48 hours);
            _apply(0x10);
        }
        assertEq(hub.spokeCount(), 16);
        one[0] = MinterHub.NewSpoke(s1, 0, false, 0);
        vm.prank(governor);
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x10), one));
        // The last row's kinds work (index 15).
        _gov(abi.encode(uint8(0x2f), uint128(5e18)));
        _pass(48 hours);
        _apply(0x2f);
        assertEq(_r(15).cap, 5e18);
    }

    /// SET_CAP is a raise of a row that may mint; UNFREEZE needs a row with no loss and no mark; both are 48 h.
    function test_raiseAndUnfreezeRules() public {
        vm.startPrank(governor);
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x20 | HOUSE), uint128(100_000e18))); // not a raise
        hub.freeze(HOUSE);
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x20 | HOUSE), uint128(120_000e18))); // frozen
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x30 | HOUSE)));
        vm.stopPrank();
        vm.expectRevert(MinterHub.Frozen.selector);
        house.mint(alice, 1);
        assertEq(hub.room(address(house)), 0);
        _pass(48 hours);
        vm.prank(governor);
        hub.markLoss(HOUSE, 1); // a mark now stands: the matured unfreeze is refused at apply (re-validated)
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.exec(address(hub), uint8(0x30 | HOUSE));
        assertTrue(_r(HOUSE).frozen);
        // The Safe's batch [timelock.cancelAll(hub), freeze] withdraws the queued unfreeze for good.
        Gov.clear(address(hub));
        vm.prank(governor);
        hub.freeze(HOUSE);
        vm.expectRevert(Timelock.NothingPending.selector);
        Gov.exec(address(hub), uint8(0x30 | HOUSE));
        vm.prank(governor);
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x30 | HOUSE))); // a mark stands
    }
}
