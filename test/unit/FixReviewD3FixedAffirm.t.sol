// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {FixedBase} from "../utils/FixedBase.sol";
import {FixedLoans} from "../../src/spokes/FixedLoans.sol";
import {Gov} from "../utils/Gov.sol";
import {Timelock} from "../../src/gov/Timelock.sol";

/// REGRESSION, a review before wave 7 (the review's proof passed before the fix). PROPERTIES:
///  (a) no stranger's `applyPending` can revert the Safe's affirm: the Safe affirms the numbers AFTER the apply
///      (`affirm(configHash)` built for them) and never batches `applyPending` with it, so whoever applies first, the affirm
///      lands and the borrower's extension stays open;
///  (b) `affirm` binds the numbers the Safe read: lending is open only on a lend price, terms and limits some affirm was
///      signed for (or tightened since by an instant lower), across any order of matured applies, instant lowers and
///      affirms (fuzzed).
contract FixReviewD3FixedAffirmTest is FixedBase {
    function _limitsUp() internal pure returns (FixedLoans.Limits memory) {
        return FixedLoans.Limits(DAILY * 2, SURGE, 50e18, 7 days);
    }

    function _hashOf(uint128 p, FixedLoans.Terms memory t, FixedLoans.Limits memory x) internal pure returns (bytes32) {
        return keccak256(abi.encode(p, t, x));
    }

    /// (a) The reviewer's FR1, inverted: the Safe's affirm for the post-apply numbers lands after a stranger's apply, and the
    /// borrower in her window extends.
    function test_D3_strangerApplyCannotRevertTheSafesAffirm() public {
        uint256 id = _open(alice, 100e18);
        FixedLoans.Loan memory l = fl.loan(id);
        vm.warp(l.expiry - fl.extendWindow() - 48 hours); // queued 48 h before her window (the Timelock's 7-day window)
        _gov(abi.encode(uint8(3), _limitsUp()));
        vm.warp(l.expiry - fl.extendWindow());
        _affirm();
        // the Safe signs ONE call: affirm for the numbers after the apply it means to see
        bytes32 h = _hashOf(fl.lendPrice(), fl.terms(), _limitsUp());
        // a stranger applies first (or a signer does: the order does not matter)
        Gov.execNotBy(stranger, address(fl), 3);
        vm.prank(governor);
        fl.affirm(h);
        vm.prank(alice);
        fl.extend(id, type(uint256).max); // her extension is not lost
    }

    /// (a) The same affirm landing BEFORE the apply is refused (it was signed for the numbers after it), and lands once the
    /// apply is in: the Safe's single call works in either order of arrival once applied.
    function test_D3_affirmForTheNewNumbersWaitsForTheApply() public {
        _gov(abi.encode(uint8(3), _limitsUp()));
        _pass(48 hours);
        bytes32 h = _hashOf(fl.lendPrice(), fl.terms(), _limitsUp());
        vm.prank(governor);
        vm.expectRevert(FixedLoans.ConfigChanged.selector);
        fl.affirm(h);
        Gov.execNotBy(stranger, address(fl), 3);
        vm.prank(governor);
        fl.affirm(h);
        assertGt(fl.openRoom(), 0);
    }

    /// (b) The reviewer's FR2, inverted: an affirm signed while the price was 0.7 does not open lending at 0.875.
    function test_D3_affirmBindsTheNumbers() public {
        bytes32 seen = fl.configHash(); // the Safe signs while the price is 0.7
        _gov(abi.encode(uint8(1), uint128(0.875e18)));
        _pass(48 hours);
        Gov.execNotBy(stranger, address(fl), 1);
        vm.prank(governor);
        vm.expectRevert(FixedLoans.ConfigChanged.selector);
        fl.affirm(seen);
        assertEq(fl.openRoom(), 0, "lending stays shut at a price no affirm was signed for");
    }

    /// configHash covers each of the three: price, terms, limits.
    function test_D3_configHashCoversPriceTermsLimits() public {
        bytes32 h0 = fl.configHash();
        assertEq(h0, _hashOf(fl.lendPrice(), fl.terms(), fl.limits()));
        FixedLoans.Terms memory t = _terms();
        t.feeBps += 1;
        assertTrue(_hashOf(fl.lendPrice(), t, fl.limits()) != h0, "terms");
        assertTrue(_hashOf(fl.lendPrice(), fl.terms(), _limitsUp()) != h0, "limits");
        assertTrue(_hashOf(fl.lendPrice() - 1, fl.terms(), fl.limits()) != h0, "price");
    }

    // ------------------------------------------------------------------ fuzz (b) across routes and governance changes

    struct Seen {
        uint128 price;
        FixedLoans.Terms terms;
        FixedLoans.Limits limits;
    }

    /// FUZZ: any sequence of the Safe proposing (price raise, terms, limits raise), a stranger applying matured ones, the
    /// Safe's instant lowers, the Safe's affirms (of the numbers it read some steps earlier, possibly stale), and time.
    /// Whenever lending is open, the numbers in force are those of the last affirm, at most tightened by an instant lower
    /// since (price and daily / surge only down; terms and the rest equal).
    function testFuzz_D3_lendingOpenOnlyOnAffirmedNumbers(uint256 seed) public {
        Seen memory affirmed = Seen(fl.lendPrice(), fl.terms(), fl.limits());
        bytes32 snap = fl.configHash();
        Seen memory snapSeen = affirmed;
        for (uint256 i; i < 24; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 act = r % 9;
            if (act == 0) {
                uint128 p = fl.lendPrice();
                if (p != 0) {
                    vm.prank(governor);
                    try Gov.tlOf(address(fl)).queue(address(fl), abi.encode(uint8(1), uint128(uint256(p) * (10_001 + (r >> 8) % 2_499) / 10_000))) {} catch {}
                }
            } else if (act == 1) {
                FixedLoans.Terms memory t = fl.terms();
                t.feeBps = uint16(1 + (r >> 8) % 200);
                vm.prank(governor);
                try Gov.tlOf(address(fl)).queue(address(fl), abi.encode(uint8(2), t)) {} catch {}
            } else if (act == 2) {
                FixedLoans.Limits memory x = fl.limits();
                x.dailyLimit += uint128((r >> 8) % 1_000e18);
                vm.prank(governor);
                try Gov.tlOf(address(fl)).queue(address(fl), abi.encode(uint8(3), x)) {} catch {}
            } else if (act == 3) {
                Gov.asGov(address(fl)); try Gov.tlOf(address(fl)).execute(Gov.idOf(address(fl), uint8(1 + (r >> 8) % 3))) {} catch {}
            } else if (act == 4) {
                uint128 p = fl.lendPrice();
                p -= uint128((r >> 8) % (p / 10 + 1));
                vm.prank(governor);
                fl.lowerLendPrice(p);
            } else if (act == 5) {
                uint128 d = fl.limits().dailyLimit;
                d -= uint128((r >> 8) % (d / 10 + 1));
                vm.prank(governor);
                fl.lowerDailyLimit(d);
            } else if (act == 6) {
                // the Safe reads the numbers now (it will sign for them later)
                (snap, snapSeen) = (fl.configHash(), Seen(fl.lendPrice(), fl.terms(), fl.limits()));
            } else if (act == 7) {
                vm.prank(governor);
                try fl.affirm(snap) {
                    affirmed = snapSeen;
                } catch {}
            } else {
                _pass(1 hours + (r >> 8) % 3 days);
            }
            if (fl.openRoom() != 0) {
                FixedLoans.Limits memory x = fl.limits();
                assertLe(fl.lendPrice(), affirmed.price, "lending open above the affirmed price");
                assertEq(keccak256(abi.encode(fl.terms())), keccak256(abi.encode(affirmed.terms)), "lending open on unaffirmed terms");
                assertLe(x.dailyLimit, affirmed.limits.dailyLimit, "daily limit above the affirmed one");
                assertLe(x.surgeLimit, affirmed.limits.surgeLimit, "surge limit above the affirmed one");
                assertEq(x.minDebt, affirmed.limits.minDebt);
                assertEq(x.affirmEvery, affirmed.limits.affirmEvery);
            }
        }
    }
}
