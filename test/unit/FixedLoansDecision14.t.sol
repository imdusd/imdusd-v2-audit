// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {FixedBase} from "../utils/FixedBase.sol";
import {FixedLoans} from "../../src/spokes/FixedLoans.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IMinterHub} from "../../src/hub/IMinterHub.sol";
import {Gov} from "../utils/Gov.sol";
import {Timelock} from "../../src/gov/Timelock.sol";

/// The extension rule (a review before wave 7, C12): an applied change closes NEW loans until the Safe
/// affirms it, but EXTENSIONS stay open on the more conservative of the last affirmed numbers and the current ones (lend price
/// the lower, fee the higher, maxExtensions the lower, minimum the higher; term, grace and sale curve the affirmed ones), until
/// the last affirm + its affirmEvery. So no rule-abiding apply, by anyone at any moment, costs a live loan its extension.
contract FixedLoansDecision14Test is FixedBase {
    uint256 constant MAX = type(uint256).max;

    function _t(uint32 term) internal pure returns (FixedLoans.Terms memory) {
        return FixedLoans.Terms(term, 12 hours, 100, 3, 80_000, 6 hours, 72 hours, 5_000);
    }

    function _limitsUp() internal pure returns (FixedLoans.Limits memory) {
        return FixedLoans.Limits(DAILY * 2, SURGE, 50e18, 7 days);
    }

    function _toWindow(uint256 id) internal {
        uint256 at = fl.loan(id).expiry - fl.extendWindow();
        if (vm.getBlockTimestamp() < at) _pass(at - vm.getBlockTimestamp());
    }

    /// 48 h before her window: the Safe affirms and proposes `payload`; then into her window, where the proposal is mature.
    function _affirmProposeToWindow(uint256 id, bytes memory payload) internal {
        uint256 at = fl.loan(id).expiry - fl.extendWindow() - 48 hours;
        if (vm.getBlockTimestamp() < at) _pass(at - vm.getBlockTimestamp());
        _affirm();
        _gov(payload);
        _toWindow(id);
    }

    // ------------------------------------------------------------------ R1A, now a regression

    /// REGRESSION (R1A, a review before wave 7): a stranger applies a matured, rule-abiding change as her last window opens (6 h at a 1-day
    /// term); the Safe affirms only after her expiry. She still extends, inside her window, before the affirm.
    function test_R1A_strangerApplyInHerLastWindowNoLongerCostsTheExtension() public {
        _govApply(abi.encode(uint8(2), _t(1 days))); // term 1 day: extendWindow = 6 h
        assertEq(fl.extendWindow(), 6 hours);
        uint256 id = _open(alice, 100e18);
        FixedLoans.Loan memory l = fl.loan(id);
        vm.warp(l.expiry - 6 hours - 48 hours);
        _affirm();
        _gov(abi.encode(uint8(3), _limitsUp()));
        vm.warp(l.expiry - 6 hours); // her window opens and the raise matures
        Gov.execNotBy(stranger, address(fl), 3);
        assertEq(fl.openRoom(), 0, "new loans wait for the affirm");
        uint256 s = _sharesFor(100e18);
        vm.prank(bob);
        vm.expectRevert(FixedLoans.PriceStale.selector);
        fl.open(s, 0);
        vm.prank(alice);
        fl.extend(id, MAX); // her extension is not lost
        assertEq(fl.loan(id).expiry, l.expiry + 1 days);
        assertEq(fl.loan(id).extensions, 1);
    }

    // ------------------------------------------------------------------ field by field

    /// Lend price: the LOWER of the last affirmed and the current one. A raise applied after the affirm does not reach an
    /// extension (the loan is paid down to the affirmed 0.6, not to the applied 0.7); an instant lower does at once.
    function test_D14_priceIsTheLowerOfAffirmedAndCurrent() public {
        uint256 id = _open(alice, 500e18); // at 0.7
        vm.prank(governor);
        fl.lowerLendPrice(0.6e18);
        _affirmProposeToWindow(id, abi.encode(uint8(1), uint128(0.7e18))); // the Safe affirms 0.6, proposes 0.7
        Gov.execNotBy(stranger, address(fl), 1); // the raise back to 0.7 lands, not affirmed
        (, uint128 p,,) = fl.extendTerms();
        assertEq(p, 0.6e18, "extensions keep the affirmed (lower) price");
        uint256 fits = Math.mulDiv(simd.convertToAssets(fl.loan(id).shares), 0.6e18, 1e18);
        vm.prank(alice);
        fl.extend(id, MAX);
        assertEq(fl.loan(id).debt, fits, "paid down to the affirmed price, not the applied raise");
    }

    function test_D14_anInstantLowerReachesTheNextExtensionWithoutAnAffirm() public {
        uint256 id = _open(alice, 500e18);
        _toWindow(id);
        _affirm();
        vm.prank(governor);
        fl.lowerLendPrice(0.5e18);
        uint256 fits = Math.mulDiv(simd.convertToAssets(fl.loan(id).shares), 0.5e18, 1e18);
        vm.prank(alice);
        fl.extend(id, MAX);
        assertEq(fl.loan(id).debt, fits);
    }

    /// Fee: the HIGHER. Term, grace and sale curve: the AFFIRMED ones, whole.
    function test_D14_termsAppliedButNotAffirmed() public {
        uint256 id = _open(alice, 500e18); // affirmed: 14 d, grace 24 h, fee 1%, 3 ext, curve 80_000 / 6 h / 72 h / 5_000
        FixedLoans.Terms memory n = FixedLoans.Terms(20 days, 2 days, 300, 3, 40_000, 3 hours, 96 hours, 4_000);
        _affirmProposeToWindow(id, abi.encode(uint8(2), n));
        Gov.execNotBy(stranger, address(fl), 2);
        FixedLoans.Loan memory l = fl.loan(id);
        uint256 before = usd.balanceOf(alice);
        vm.prank(alice);
        fl.extend(id, MAX);
        FixedLoans.Loan memory m = fl.loan(id);
        assertEq(m.expiry, l.expiry + 14 days, "the affirmed term");
        assertEq(m.grace, 24 hours, "the affirmed grace");
        assertEq(m.startMultipleBps, 80_000);
        assertEq(m.halfLife, 6 hours);
        assertEq(m.saleLength, 72 hours);
        assertEq(m.floorBps, 5_000);
        assertEq(before - usd.balanceOf(alice), Math.mulDiv(m.debt, 300, 10_000, Math.Rounding.Ceil), "the higher fee");
    }

    function test_D14_aLowerFeeAppliedIsNotTaken() public {
        uint256 id = _open(alice, 500e18);
        FixedLoans.Terms memory n = _terms();
        n.feeBps = 1;
        _affirmProposeToWindow(id, abi.encode(uint8(2), n));
        Gov.execNotBy(stranger, address(fl), 2);
        uint256 before = usd.balanceOf(alice);
        vm.prank(alice);
        fl.extend(id, MAX);
        assertEq(before - usd.balanceOf(alice), Math.mulDiv(fl.loan(id).debt, 100, 10_000, Math.Rounding.Ceil), "the affirmed (higher) fee");
    }

    /// maxExtensions: the LOWER (a refusal for the numbers the apply brings, as the affirm would bring it).
    function test_D14_maxExtensionsIsTheLower() public {
        uint256 id = _open(alice, 500e18);
        FixedLoans.Terms memory n = _terms();
        n.maxExtensions = 0;
        _affirmProposeToWindow(id, abi.encode(uint8(2), n));
        Gov.execNotBy(stranger, address(fl), 2);
        vm.prank(alice);
        vm.expectRevert(FixedLoans.TooManyExtensions.selector);
        fl.extend(id, MAX);
    }

    /// Minimum debt: the HIGHER; and it is what the loan copies.
    function test_D14_minDebtIsTheHigher() public {
        uint256 id = _open(alice, 100e18);
        uint256 id2 = _open(carol, 400e18);
        FixedLoans.Limits memory x = _limitsUp();
        x.minDebt = 200e18;
        _affirmProposeToWindow(id, abi.encode(uint8(3), x));
        Gov.execNotBy(stranger, address(fl), 3);
        vm.prank(alice);
        vm.expectRevert(FixedLoans.TooSmall.selector);
        fl.extend(id, MAX);
        vm.prank(carol);
        fl.extend(id2, MAX);
        assertEq(fl.loan(id2).minDebt, 200e18);
    }

    /// ... and a LOWER minimum applied is not taken: a loan paid down under the affirmed minimum by an instant price lower
    /// cannot extend before the Safe affirms the lower minimum.
    function test_D14_aLowerMinimumAppliedIsNotTaken() public {
        uint256 id = _open(alice, 60e18);
        FixedLoans.Limits memory x = _limits();
        x.minDebt = 10e18;
        _affirmProposeToWindow(id, abi.encode(uint8(3), x));
        Gov.execNotBy(stranger, address(fl), 3);
        vm.prank(governor);
        fl.lowerLendPrice(0.45e18); // the debt left would be ~38.6
        // Wave-7 panel 3 judge L4: each set is judged whole: under the affirmed numbers (no pay-down at the affirmed price, 60 >=
        // the affirmed minimum) and under those in force (paid down to ~38.6 >= the applied minimum of 10) the extension passes,
        // so it is not refused for a mix of the two (was TooSmall: 38.6 against the affirmed 50). The loan keeps the higher
        // minimum, clamped to its debt (never a minimum above its own debt, W5).
        vm.prank(alice);
        fl.extend(id, MAX);
        FixedLoans.Loan memory l = fl.loan(id);
        assertLt(l.debt, 50e18, "paid down to the lower price");
        assertEq(l.minDebt, l.debt, "the higher minimum, clamped to the debt left");
    }

    /// Liveness: the last affirm + ITS affirmEvery. A shorter affirmEvery applied does not close extensions early; a longer one
    /// does not keep them open past the affirmed period.
    function test_D14_liveUntilTheLastAffirmPlusItsAffirmEvery() public {
        uint256 id = _open(alice, 500e18);
        uint256 a0 = vm.getBlockTimestamp();
        FixedLoans.Limits memory x = _limits();
        x.affirmEvery = 1 days;
        _gov(abi.encode(uint8(3), x));
        _pass(48 hours);
        Gov.execNotBy(stranger, address(fl), 3); // affirmEvery 1 day, 2 days after the affirm
        (uint256 until,,,) = fl.extendTerms();
        assertEq(until, a0 + 7 days);
        uint256 snap = vm.snapshotState();
        // a longer one: still the affirmed 7 days
        x.affirmEvery = 14 days;
        _gov(abi.encode(uint8(3), x));
        _pass(48 hours);
        Gov.execNotBy(stranger, address(fl), 3);
        (until,,,) = fl.extendTerms();
        assertEq(until, a0 + 7 days, "a longer affirmEvery applied does not extend the affirmed period");
        vm.revertToState(snap);
        // the loan (14-day term) reaches its window after the affirmed period: then stale, as with no apply at all
        _toWindow(id);
        assertGt(vm.getBlockTimestamp(), a0 + 7 days);
        vm.prank(alice);
        vm.expectRevert(FixedLoans.PriceStale.selector);
        fl.extend(id, MAX);
        _affirm();
        vm.prank(alice);
        fl.extend(id, MAX);
    }

    function test_D14_pauseStopsExtensions_anUnpauseAppliedReopensThemOnTheAffirmedNumbers() public {
        uint256 id = _open(alice, 500e18);
        _toWindow(id);
        _affirm();
        vm.prank(governor);
        fl.pause();
        vm.prank(alice);
        vm.expectRevert(FixedLoans.IsPaused.selector);
        fl.extend(id, MAX);
        _gov(abi.encode(uint8(4)));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.execNotBy(stranger, address(fl), 4);
        assertEq(fl.openRoom(), 0, "new loans wait for the affirm");
        vm.prank(alice);
        fl.extend(id, MAX); // still inside her 3-day window, the last affirm 48 h old
        assertEq(fl.loan(id).extensions, 1);
    }

    function test_D14_aPriceOfZeroIsFinalForExtensionsToo() public {
        uint256 id = _open(alice, 500e18);
        _toWindow(id);
        _affirm();
        vm.prank(governor);
        fl.lowerLendPrice(0);
        vm.prank(alice);
        vm.expectRevert(FixedLoans.PriceStale.selector);
        fl.extend(id, MAX);
    }

    function test_D14_neverAffirmedNeverExtends() public {
        FixedLoans f =
            new FixedLoans(IMinterHub(address(hub)), IERC20(address(simd)), treasury, Gov.tl(governor), PRICE, _terms(), _limits());
        (uint256 until, uint128 p,,) = f.extendTerms();
        assertEq(p, 0, "no affirmed price before the first affirm");
        assertEq(until, 0);
        assertEq(f.extendWindow(), 3 days, "the window reads the constructor's terms");
        vm.expectRevert(FixedLoans.PriceStale.selector);
        f.extend(1, MAX);
    }

    // ------------------------------------------------------------------ W3 (accepted): at most once per pending proposal

    /// ACCEPTED (W3, a review before wave 7): with two matured proposals pending, a stranger's apply of the second reverts the Safe's affirm
    /// signed for the numbers after the first (ConfigChanged), or closes new lending again after it. At most once per pending
    /// proposal (one slot per kind, 4 kinds, each 48 h old), new loans only: extensions stay open throughout (the extension rule).
    function test_W3_secondApplyRevertsTheAffirmOrClosesAgain_newLoansOnly() public {
        uint256 id = _open(alice, 500e18);
        _pass(fl.loan(id).expiry - fl.extendWindow() - 48 hours - vm.getBlockTimestamp()); // queued 48 h before her window
        _gov(abi.encode(uint8(3), _limitsUp()));
        _gov(abi.encode(uint8(2), _t(30 days)));
        _toWindow(id);
        _affirm();
        Gov.exec(address(fl), 3);
        bytes32 h = fl.configHash();
        Gov.execNotBy(stranger, address(fl), 2);
        vm.prank(governor);
        vm.expectRevert(FixedLoans.ConfigChanged.selector);
        fl.affirm(h);
        assertEq(fl.openRoom(), 0, "new lending closed until the next affirm");
        uint256 e0 = fl.loan(id).expiry;
        vm.prank(alice);
        fl.extend(id, MAX); // on the affirmed 14-day term
        assertEq(fl.loan(id).expiry, e0 + 14 days);
        _affirm(); // the Safe re-signs for the numbers after both: no proposal is left to apply
        assertGt(fl.openRoom(), 0);
        assertEq(Gov.kinds(address(fl)), 0);
    }

    // ------------------------------------------------------------------ J4 across an apply

    /// P13 / J4: with the affirmed term fixed until an affirm, no transaction buys two extensions across any apply, also
    /// when the applied term is shorter (the counterexample a field-by-field "shorter term" would allow: 1-day window, then
    /// a longer applied term reopening a 3-day window in the same transaction).
    function test_J4_noSecondExtensionAcrossAnyApply() public {
        // a longer term applied in between
        _govApply(abi.encode(uint8(2), _t(3 days)));
        uint256 id = _open(alice, 500e18);
        _gov(abi.encode(uint8(2), _t(90 days)));
        _toWindow(id);
        _affirm();
        vm.startPrank(alice);
        fl.extend(id, MAX);
        vm.stopPrank();
        Gov.execNotBy(alice, address(fl), 2);
        vm.startPrank(alice);
        assertEq(fl.extendWindow(), 18 hours, "the window is the affirmed term's, not the applied one's");
        vm.expectRevert(FixedLoans.ExtendTooEarly.selector);
        fl.extend(id, MAX);
        vm.stopPrank();
        assertEq(fl.loan(id).extensions, 1);
        // a shorter term applied in between
        _govApply(abi.encode(uint8(2), _t(3 days)));
        uint256 id2 = _open(carol, 500e18);
        _gov(abi.encode(uint8(2), _t(1 days)));
        _toWindow(id2);
        _affirm();
        id = id2;
        vm.startPrank(carol);
        fl.extend(id, MAX);
        vm.stopPrank();
        Gov.execNotBy(carol, address(fl), 2);
        vm.startPrank(carol);
        vm.expectRevert(FixedLoans.ExtendTooEarly.selector);
        fl.extend(id, MAX);
        vm.stopPrank();
        assertEq(fl.loan(id).extensions, 1);
    }

    // ------------------------------------------------------------------ the property, fuzzed

    struct Ev {
        uint256 at;
        uint8 kind; // 1..3 apply that kind, 9 = the extension
    }

    function _rTerms(uint256 r, uint32 term) internal pure returns (FixedLoans.Terms memory t) {
        t = FixedLoans.Terms({
            term: term,
            grace: uint32(12 hours + (r >> 32) % 3 days),
            feeBps: uint16(1 + (r >> 64) % 1_000),
            maxExtensions: uint8((r >> 80) % 4),
            startMultipleBps: uint32(10_000 + (r >> 96) % 150_000),
            halfLife: uint32(1 hours + (r >> 128) % 8 hours),
            saleLength: uint32(3 days + (r >> 160) % 3 days),
            floorBps: uint16(2_500 + (r >> 192) % 7_501)
        });
    }

    /// FUZZ (P14): affirmed numbers at random; a loan; the Safe proposes a raise, new terms and new limits (any minimum, any
    /// affirmEvery); strangers apply each (or not) at random moments, before or inside her window; she extends at a random
    /// moment of her window. The extension lands exactly when the conservative numbers allow it (extensions < the lower
    /// maxExtensions, the debt at the lower price >= the higher minimum), never reverts PriceStale / ExtendTooEarly because
    /// of an apply, adds the AFFIRMED term, takes the higher fee and pays down to the lower price; and no second extension
    /// follows in the same transaction, whatever is applied next.
    function testFuzz_D14_noApplyClosesAnExtension(uint256 seed) public {
        FixedLoans.Terms memory A = _rTerms(seed, uint32(3 days + seed % 3 days));
        _govApply(abi.encode(uint8(2), A));
        uint256 id = _open(alice, 100e18 + (seed >> 200) % 400e18);
        uint256 opened = vm.getBlockTimestamp();
        FixedLoans.Loan memory l = fl.loan(id);
        // the Safe's three proposals, right after the open (they mature 48 h later, before or inside her window)
        uint256 r1 = uint256(keccak256(abi.encode(seed, 1)));
        _gov(abi.encode(uint8(1), uint128(uint256(PRICE) * (10_001 + r1 % 2_499) / 10_000)));
        _gov(abi.encode(uint8(2), _rTerms(r1 >> 8, uint32(1 days + (r1 >> 40) % 60 days))));
        FixedLoans.Limits memory x = _limits();
        (x.dailyLimit, x.minDebt, x.affirmEvery) =
            (DAILY + uint128(r1 % 500e18), uint96(1e18 + (r1 >> 100) % 300e18), uint32(1 days + (r1 >> 140) % 13 days));
        _gov(abi.encode(uint8(3), x));
        // events: each kind applied at a random moment from maturity to her expiry (or never), the extension in her window
        uint256 w = fl.extendWindow();
        Ev[4] memory ev;
        for (uint8 k = 1; k <= 3; ++k) {
            uint256 rk = uint256(keccak256(abi.encode(seed, k, "at")));
            uint256 from = opened + 48 hours;
            ev[k - 1] = Ev(rk % 5 == 0 ? type(uint256).max : from + rk % (l.expiry - from), k);
        }
        ev[3] = Ev(l.expiry - 1 - uint256(keccak256(abi.encode(seed, "ext"))) % w, 9);
        for (uint256 i; i < 4; ++i) {
            for (uint256 j = i + 1; j < 4; ++j) {
                if (ev[j].at < ev[i].at) (ev[i], ev[j]) = (ev[j], ev[i]);
            }
        }
        for (uint256 i; i < 4; ++i) {
            if (ev[i].at == type(uint256).max) break;
            if (ev[i].at > vm.getBlockTimestamp()) vm.warp(ev[i].at);
            if (ev[i].kind != 9) {
                Gov.execNotBy(stranger, address(fl), ev[i].kind); // rule-abiding: validated again at apply
                continue;
            }
            _checkExtension(id, A);
            break; // (it may apply what is left, to try a second extension in the same transaction)
        }
    }

    function _checkExtension(uint256 id, FixedLoans.Terms memory A) internal {
        FixedLoans.Loan memory l = fl.loan(id);
        uint256 price = fl.lendPrice() < PRICE ? fl.lendPrice() : PRICE;
        uint256 fee = fl.terms().feeBps > A.feeBps ? fl.terms().feeBps : A.feeBps;
        uint256 maxExt = fl.terms().maxExtensions < A.maxExtensions ? fl.terms().maxExtensions : A.maxExtensions;
        uint256 minD = fl.limits().minDebt > 50e18 ? fl.limits().minDebt : 50e18;
        uint256 fits = Math.mulDiv(simd.convertToAssets(l.shares), price, 1e18);
        uint256 debt = l.debt > fits ? fits : l.debt;
        bool want = l.extensions < maxExt && debt >= minD;
        uint256 before = usd.balanceOf(alice);
        vm.prank(alice);
        try fl.extend(id, MAX) {
            assertTrue(want, "extended against the conservative numbers");
            FixedLoans.Loan memory m = fl.loan(id);
            assertEq(m.expiry, l.expiry + A.term, "the affirmed term");
            assertEq(m.debt, debt, "paid down to the lower price");
            assertEq(before - usd.balanceOf(alice), l.debt - debt + Math.mulDiv(debt, fee, 10_000, Math.Rounding.Ceil), "the higher fee");
            assertGe(uint256(m.expiry) + m.grace, uint256(l.expiry) + l.grace, "J0");
            // no second extension right after it, whatever lands now. The structure pass: she cannot land anything herself (her
            // execute is refused); the Safe executing every matured change in the same block does not give her one either.
            for (uint8 k = 1; k <= 3; ++k) {
                uint256 op = Gov.idOf(address(fl), k);
                vm.prank(alice);
                (bool hers,) = address(Gov.tlOf(address(fl))).call(abi.encodeCall(Timelock.execute, (op)));
                assertFalse(hers, "a borrower executed a queued change");
                Gov.asGov(address(fl));
                try Gov.tlOf(address(fl)).execute(op) {} catch {}
            }
            vm.prank(alice);
            try fl.extend(id, MAX) {
                assertTrue(false, "two extensions around one apply");
            } catch {}
        } catch (bytes memory e) {
            assertFalse(want, "an apply cost her the extension");
            bytes4 s = bytes4(e);
            assertTrue(s == FixedLoans.TooManyExtensions.selector || s == FixedLoans.TooSmall.selector, "refused for another reason");
        }
    }
}
