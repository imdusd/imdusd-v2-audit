// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {FixedLoans} from "../../src/spokes/FixedLoans.sol";
import {MockERC20} from "./Mocks.sol";
import {MockStakedImd} from "./MockStakedImd.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Gov} from "./Gov.sol";
import {Timelock} from "../../src/gov/Timelock.sol";

/// @notice Every actor of the threat model, one action per call, with I1-I7 checked after each. A broken property is
/// RECORDED (violations, lastViolation), never reverted, so `fail_on_revert = false` cannot hide it.
contract FixedHandler is Test {
    ImdUSD public usd;
    MinterHub public hub;
    FixedLoans public fl;
    MockERC20 public imd;
    MockStakedImd public simd;
    address public governor;
    address public treasury;
    address[3] public borrowers;
    address public payer = makeAddr("bob");
    address public stranger = makeAddr("stranger");

    uint256 public violations;
    string public lastViolation;
    uint256 public lastKind;
    uint256[32] public ok; // successes per action kind

    // ghosts
    uint256[] internal _opAt;
    uint256[] internal _opAmt;
    uint256 public maxDaily;
    uint256 public maxSurge;
    uint256 public ghostSinceAffirm;
    // the extension rule: the numbers of the last affirm, kept here independently of the contract
    uint256 public ghostAffirmAt;
    uint256 public ghostAffirmEvery;
    uint128 public ghostAffirmPrice;
    uint96 public ghostAffirmMinDebt;
    FixedLoans.Terms internal _ghostTerms;
    uint256 public extendsAcrossApply; // extensions that landed while an affirm was pending (affirmedAt 0)
    // An internal review: the action a gate warp (kind 26) set up, tried next (3 times in 4).
    uint256 internal _follow;
    uint256 internal _follow2; // tried after _follow

    struct Ghost {
        uint256 shares0; // at open
        uint256 debt0;
        uint256 burned;
        uint256 loss;
        uint256 paidIn; // by lot buyers
        uint256 returned; // shares back to the borrower when buyers paid the debt off (P8)
    }

    mapping(uint256 => Ghost) public ghost;

    struct Snap {
        uint256 next;
        uint256 allowance;
        uint256 issued;
        uint256 out;
        uint256 bad;
        uint256 used;
        uint256 supply;
        uint256 at;
        bytes32[] loans;
    }

    constructor(
        ImdUSD usd_,
        MinterHub hub_,
        FixedLoans fl_,
        MockERC20 imd_,
        MockStakedImd simd_,
        address governor_,
        address treasury_,
        address[3] memory borrowers_
    ) {
        (usd, hub, fl, imd, simd, governor, treasury) = (usd_, hub_, fl_, imd_, simd_, governor_, treasury_);
        borrowers = borrowers_;
        (maxDaily, maxSurge) = (fl_.limits().dailyLimit, fl_.limits().surgeLimit);
        _seeAffirm(); // built after the base's affirm
    }

    function _seeAffirm() internal {
        (ghostAffirmAt, ghostAffirmEvery, ghostAffirmPrice) = (vm.getBlockTimestamp(), fl.limits().affirmEvery, fl.lendPrice());
        (ghostAffirmMinDebt, _ghostTerms) = (fl.limits().minDebt, fl.terms());
    }

    /// The extension rule, from the ghosts: is `extend` open now (not paused, a price, the last affirm fresh), whatever was applied.
    function _extendLive() internal view returns (bool) {
        uint128 p = fl.lendPrice() < ghostAffirmPrice ? fl.lendPrice() : ghostAffirmPrice;
        return !fl.paused() && p != 0 && vm.getBlockTimestamp() <= ghostAffirmAt + ghostAffirmEvery;
    }

    function _bad(string memory what) internal {
        ++violations;
        lastViolation = what;
    }

    function _snap() internal view returns (Snap memory s) {
        s.next = fl.nextId();
        s.allowance = fl.available();
        s.issued = fl.issuedSinceAffirm();
        (,,,,, s.out, s.bad,,) = hub.rows(1);
        s.used = hub.usedOf(1);
        s.supply = usd.totalSupply();
        s.at = vm.getBlockTimestamp();
        s.loans = new bytes32[](s.next);
        for (uint256 id = 1; id < s.next; ++id) s.loans[id] = keccak256(abi.encode(fl.loan(id)));
    }

    // ------------------------------------------------------------------ the walk

    function act(uint256 seed) external {
        _act(seed, false);
    }

    /// @dev The invariant campaign's entry: forge's fuzzer draws seeds from a dictionary of small and seen values,
    /// so `seed % 26` and the high bits of `seed` repeat and most kinds are starved; hashing spreads every field of the seed.
    function actHashed(uint256 seed) external {
        _act(uint256(keccak256(abi.encode(seed, ++_nonce))), true);
    }

    uint256 internal _nonce;

    function _act(uint256 seed, bool gates) internal {
        uint256 kind = seed % 26;
        uint256 r = seed >> 16;
        // the rough governance acts are rarer than the money ones, or every walk dies paused at a price of nothing
        if ((kind == 16 && (seed >> 220) % 3 != 0) || (kind == 21 && (seed >> 220) % 4 != 0)) kind = 24;
        if (kind == 10 && (seed >> 220) % 4 > 1) kind = 13; // or no lot ever ends unsold
        if (kind == 4 && (seed >> 220) % 2 != 0) kind = 6;
        if (kind == 18 || kind == 2) kind = 8; // buyers come while a sale runs
        if (kind == 15 && (seed >> 220) % 2 == 0) kind = 14;
        if (lastKind >= 14 && lastKind <= 15 && kind > 18) kind = 5;
        // a 64-step walk rarely ages a 14-day loan past its expiry + grace, or a lot through its 72 h sale, so the
        // campaign never forfeited, sold or closed. Every small time step and half the day-sized ones become a gate warp to
        // one loan's next gate, and the action that gate opens is tried next.
        // (Campaign only: the scripted walks keep their own sequences and thresholds.)
        if (gates && (kind == 13 || (kind == 14 && (seed >> 230) % 2 == 0))) kind = 26;
        if (_follow != 0) {
            if ((seed >> 240) % 4 != 0) kind = _follow;
            (_follow, _follow2) = (_follow2, 0);
        }
        lastKind = kind;
        Snap memory s0 = _snap();
        uint256 touched; // the one loan this action may change
        bool isTime;
        if (kind <= 2) touched = _open(r);
        else if (kind == 3) touched = _repay(r, false);
        else if (kind == 4) touched = _repay(r, true);
        else if (kind == 5) touched = _extend(r);
        else if (kind == 6 || kind == 7) touched = _forfeit(r);
        else if (kind == 8 || kind == 9) touched = _take(r, false);
        else if (kind == 10) touched = _take(r, true);
        else if (kind == 11) touched = _close(r);
        else if (kind == 12) touched = _take(r, false); // (was: claim a surplus; P8 left none to claim)
        else if (kind <= 15) {
            isTime = true;
            uint256 dt = kind == 13 ? r % 2 hours : kind == 14 ? r % 2 days : r % 9 days;
            // half the time: the big jump ends in some open loan's extension window, and an extension is tried next
            uint256 into = kind >= 14 && r % 2 == 0 ? _pick(r >> 8, 1) : 0;
            if (into != 0) {
                uint256 at = uint256(fl.loan(into).expiry) - 1 - (r >> 8) % (fl.extendWindow() - 1);
                if (at > s0.at && at < s0.at + 9 days) dt = at - s0.at - 1;
            }
            vm.warp(s0.at + dt + 1);
            vm.roll(vm.getBlockNumber() + dt / 12 + 1);
            ++ok[kind];
        } else if (kind == 26) {
            isTime = true;
            _gateWarp(r, s0.at);
        } else if (kind == 16) _safeLower(r);
        else if (kind == 17 || kind == 18) _safeAffirm();
        else if (kind == 19) _safePropose(r);
        else if (kind == 20) _apply(r);
        else if (kind == 21) _hubAct(r);
        else if (kind == 22) _hubApply(r);
        else if (kind == 23) _outside(r);
        else if (kind == 24) _unpauseAndRaise();
        else _repayFor(r);
        _checks(s0, touched, isTime, kind <= 2, kind == 17 || kind == 18 || kind == 24);
    }

    /// @dev an internal review: warp to one loan's next time gate: a lot in sale to a moment inside its sale (a take follows) or past its
    /// end (a close follows); else an open loan into its extension window (an extension follows) or to just past its
    /// expiry + grace (a forfeit follows). Only forward.
    function _gateWarp(uint256 r, uint256 now_) internal {
        uint256 id = r % 4 != 0 ? _pick(r >> 4, 2) : 0;
        uint256 at;
        uint256 next;
        if (id != 0) {
            FixedLoans.Loan memory l = fl.loan(id);
            uint256 end = uint256(l.saleStart) + l.saleLength;
            uint256 x = (r >> 8) % 5;
            if (x < 2) (at, next) = (end + (r >> 16) % 1 hours, 11);
            else (at, next) = (uint256(l.saleStart) + (r >> 16) % l.saleLength, x == 2 ? 8 : 10);
        } else {
            id = _pick(r >> 4, 1);
            if (id == 0) return;
            FixedLoans.Loan memory l = fl.loan(id);
            // one in three: into its extension window (the last extendWindow before expiry; an extension follows)
            // (the Safe's weekly affirm first: a loan's window is a term after its open, past affirmEvery)
            if ((r >> 8) % 3 == 0) (at, next, _follow2) = (uint256(l.expiry) - 1 - (r >> 16) % (fl.extendWindow() - 1), 17, 5);
            else (at, next) = (uint256(l.expiry) + l.grace + 1 + (r >> 16) % 6 hours, 6);
        }
        if (at <= now_) at = now_ + 1;
        if (at > now_ + 30 days) at = now_ + 30 days;
        vm.warp(at);
        vm.roll(vm.getBlockNumber() + (at - now_) / 12 + 1);
        ++ok[26];
        _follow = next;
    }

    function _pick(uint256 r, uint8 state) internal view returns (uint256) {
        uint256 n = fl.nextId() - 1;
        if (n == 0) return 0;
        for (uint256 k; k < n; ++k) {
            uint256 id = (r + k) % n + 1;
            if (fl.loan(id).state == state) return id;
        }
        return 0;
    }

    function _open(uint256 r) internal returns (uint256 id) {
        address who = borrowers[r % 3];
        uint256 room = fl.openRoom();
        uint256 want = (r >> 8) % 4 == 0 ? (r >> 16) % 1_200e18 : room == 0 ? 60e18 : 50e18 + (r >> 16) % room;
        uint256 p = fl.lendPrice();
        if (p == 0) p = 1e15;
        uint256 shares = simd.convertToShares(want * 1e18 / p) + (r >> 200) % 1e8;
        if (shares > simd.balanceOf(who)) return 0;
        uint256 a = fl.available();
        vm.prank(who);
        try fl.open(shares, 0) returns (uint256 got) {
            id = got;
            ++ok[0];
            FixedLoans.Loan memory l = fl.loan(id);
            ghost[id].shares0 = l.shares;
            ghost[id].debt0 = l.debt;
            _opAt.push(vm.getBlockTimestamp());
            _opAmt.push(l.debt);
            ghostSinceAffirm += l.debt;
            if (fl.available() + l.debt != a) _bad("I5: open did not take its debt out of the bucket");
            if (hub.usedOf(1) > _cap()) _bad("I1: opened over the hub cap");
            uint256 sum;
            uint256 n = _opAt.length;
            for (uint256 k = n; k > 0; --k) {
                sum += _opAmt[k - 1];
                uint256 T = vm.getBlockTimestamp() - _opAt[k - 1];
                if (sum > maxDaily + maxDaily * T / 1 days + n) {
                    _bad("I5: a closed window over its bound");
                    break;
                }
            }
        } catch {}
    }

    function _cap() internal view returns (uint256 c) {
        (,,,, c,,,,) = hub.rows(1);
    }

    function _repay(uint256 r, bool full) internal returns (uint256 id) {
        id = _pick(r, 1);
        if (id == 0) return 0;
        FixedLoans.Loan memory l = fl.loan(id);
        uint256 amt = full ? type(uint256).max : (r >> 8) % 3 == 0 ? (r >> 16) % 1e6 : (r >> 16) % (uint256(l.debt) + 1);
        _doRepay(id, l, l.borrower, amt, full ? 4 : 3);
    }

    function _repayFor(uint256 r) internal {
        uint256 id = _pick(r, 1);
        if (id == 0) return;
        FixedLoans.Loan memory l = fl.loan(id);
        // Wave-6 swarm J1: another payer repays in FULL only; a partial payment by anyone but the borrower is refused.
        if ((r >> 8) % 2 == 0) {
            uint256 part = uint256(l.debt) > l.minDebt ? (r >> 16) % (uint256(l.debt) - l.minDebt) : 0;
            if (part != 0) {
                vm.prank(payer);
                try fl.repay(id, part) {
                    _bad("J1: a stranger repaid a loan in part");
                } catch {}
            }
            return;
        }
        Snap memory s0 = _snap();
        _doRepay(id, l, payer, type(uint256).max, 25);
        _others(s0, id);
    }

    function _doRepay(uint256 id, FixedLoans.Loan memory l, address who, uint256 amt, uint256 k) internal {
        uint256 b0 = simd.balanceOf(l.borrower);
        vm.prank(who);
        try fl.repay(id, amt) returns (uint256 out) {
            ++ok[k];
            uint256 paid = amt > l.debt ? l.debt : amt;
            ghost[id].burned += paid;
            FixedLoans.Loan memory m = fl.loan(id);
            if (simd.balanceOf(l.borrower) - b0 != out || l.shares - m.shares != out) _bad("I3: released shares not to the borrower");
            if (l.debt - m.debt != paid) _bad("I3: debt");
            if (m.debt == 0 && (m.state != 3 || m.shares != 0)) _bad("I3: full repay left something");
            if (uint256(l.debt) * m.shares < uint256(m.debt) * l.shares) _bad("I7: a partial repay raised debt per share");
        } catch {
            if (amt >= l.debt) _bad("I2: a full repay reverted");
        }
    }

    function _extend(uint256 r) internal returns (uint256 id) {
        id = _pick(r, 1);
        // usually a loan in its window, when there is one (a random loan rarely is)
        for (uint256 k = 1; k < fl.nextId() && r % 8 != 0; ++k) {
            FixedLoans.Loan memory c = fl.loan(k);
            uint256 at = vm.getBlockTimestamp();
            if (c.state == 1 && c.expiry > at && c.expiry - at <= fl.extendWindow()) id = k;
        }
        if (id == 0) return 0;
        FixedLoans.Loan memory l = fl.loan(id);
        bool live = _extendLive();
        bool pending = fl.affirmedAt() == 0;
        vm.prank(l.borrower);
        try fl.extend(id, type(uint256).max) {
            ++ok[5];
            if (!live) _bad("D14: extended while paused, at price 0 or past the last affirm + affirmEvery");
            if (pending) ++extendsAcrossApply;
            if (l.expiry > vm.getBlockTimestamp() + fl.extendWindow()) _bad("P13: extended early");
            FixedLoans.Loan memory m = fl.loan(id);
            ghost[id].burned += l.debt - m.debt;
            if (m.expiry != l.expiry + _ghostTerms.term || m.extensions != l.extensions + 1) _bad("I3/D14: extend added another term than the affirmed one");
            if (m.grace != _ghostTerms.grace && uint256(m.expiry) + m.grace != uint256(l.expiry) + l.grace) _bad("D14: grace not the affirmed one");
            uint256 minD = fl.limits().minDebt > ghostAffirmMinDebt ? fl.limits().minDebt : ghostAffirmMinDebt;
            if (m.minDebt != minD) _bad("D14: minimum not the higher of the affirmed and current ones");
            if (m.debt > l.debt || m.shares != l.shares || m.borrower != l.borrower) _bad("I3: extend moved more than its terms");
            (uint256 fits,,) = fl.quote(m.shares);
            if (m.debt > fits) _bad("extend over the lend price");
            uint256 fitsA = Math.mulDiv(simd.convertToAssets(m.shares), ghostAffirmPrice, 1e18);
            if (m.debt > fitsA) _bad("D14: extend over the last affirmed lend price");
        } catch (bytes memory e) {
            if (live && (bytes4(e) == FixedLoans.PriceStale.selector || bytes4(e) == FixedLoans.IsPaused.selector)) {
                _bad("D14: an apply closed extend");
            }
        }
    }

    function _forfeit(uint256 r) internal returns (uint256 id) {
        id = _pick(r, 1);
        if (id == 0) return 0;
        FixedLoans.Loan memory l = fl.loan(id);
        bool due = vm.getBlockTimestamp() > uint256(l.expiry) + l.grace;
        vm.prank(stranger);
        try fl.forfeit(id) {
            ++ok[6];
            if (!due) _bad("P2: forfeited early");
        } catch {
            if (due) _bad("I8: forfeit of a due loan reverted");
        }
    }

    function _take(uint256 r, bool all) internal returns (uint256 id) {
        id = _pick(r, 2);
        // every third lot finds no buyer and ends by `close` (since P8 a lot a buyer pays off ends in that take)
        if (id == 0 || id % 3 == 0) return 0;
        FixedLoans.Loan memory l = fl.loan(id);
        bool over = vm.getBlockTimestamp() >= uint256(l.saleStart) + l.saleLength;
        uint256 want = all ? type(uint256).max : 1 + (r >> 16) % l.shares;
        uint256 whole = over ? 0 : fl.price(id);
        (uint256 bad0, uint256 res0) = (_badOf(), hub.reserve());
        uint256 back0 = simd.balanceOf(l.borrower);
        vm.prank(payer);
        try fl.take(id, want, type(uint256).max) returns (uint256 taken, uint256 paid) {
            ++ok[all ? 10 : 8];
            if (over) _bad("P6: sold after the end");
            if (taken == 0) _bad("P8: charged for zero shares");
            if (paid > l.debt) _bad("P8: a lot brought more than its debt");
            // rounding for the protocol: at least the price per share, but one raw share may end a dust debt below its price
            if (!(taken == 1 && paid == l.debt) && paid * l.shares < (whole - 1) * taken) _bad("P6: paid less per share than the price");
            FixedLoans.Loan memory m = fl.loan(id);
            ghost[id].paidIn += paid;
            ghost[id].burned += paid;
            if (m.state == 3 && paid == l.debt) {
                // P8: the debt paid off, every other share back to the borrower in the same transaction
                ++ok[12];
                uint256 rest = l.shares - taken;
                ghost[id].returned += rest;
                if (l.borrower != payer && simd.balanceOf(l.borrower) - back0 != rest) _bad("P8: the rest did not go back at once");
            } else if (m.state == 3) {
                if (taken != l.shares) _bad("P7: ended below its debt with shares left");
                ghost[id].loss += l.debt - paid;
                _lossSeen(bad0, res0, l.debt - paid);
            } else if (paid == l.debt) {
                _bad("P8: a paid lot left in sale");
            }
        } catch {
            if (all && !over) _bad("P11: a whole-lot take reverted");
        }
    }

    function _badOf() internal view returns (uint256 b) {
        (,,,,,, b,,) = hub.rows(1);
    }

    function _lossSeen(uint256 bad0, uint256 res0, uint256 loss) internal {
        if (_badOf() + res0 != bad0 + loss + hub.reserve()) _bad("I6: the loss did not reach the hub in the same transaction");
    }

    function _close(uint256 r) internal returns (uint256 id) {
        id = _pick(r, 2);
        if (id == 0) return 0;
        FixedLoans.Loan memory l = fl.loan(id);
        bool over = vm.getBlockTimestamp() >= uint256(l.saleStart) + l.saleLength;
        (uint256 bad0, uint256 res0) = (_badOf(), hub.reserve());
        if (l.debt == 0) _bad("P8: a lot in sale with no debt");
        address to = treasury;
        uint256 b0 = simd.balanceOf(to);
        vm.prank(stranger);
        try fl.close(id) {
            ++ok[11];
            if (!over) _bad("P6: closed early");
            ghost[id].loss += l.debt;
            _lossSeen(bad0, res0, l.debt);
            if (simd.balanceOf(to) - b0 != l.shares) _bad("P8: unsold shares went elsewhere");
        } catch {
            if (over) _bad("I8: close of an ended lot reverted");
        }
    }

    // ------------------------------------------------------------------ governance in any order

    /// @dev The structure pass: the Safe's incident batch is [timelock.cancel(what would undo the act) or cancelAll, the act];
    /// a bare withdrawal is `Timelock.cancel(id)`. Neither can revert (test/unit/Timelock.t.sol).
    function _safeLower(uint256 r) internal {
        uint256 w = r % 6;
        uint128 pr = fl.lendPrice();
        FixedLoans.Limits memory x = fl.limits();
        if (w == 0) Gov.drop(address(fl), 1);
        else if (w == 1 || w == 2) Gov.drop(address(fl), 3);
        else if (w == 3) Gov.clear(address(fl));
        else Gov.drop(address(fl), uint8(1 + (r >> 8) % 4));
        vm.startPrank(governor);
        if (w == 0) _try(abi.encodeCall(fl.lowerLendPrice, (uint128(uint256(pr) * (70 + (r >> 8) % 40) / 100))));
        else if (w == 1) _try(abi.encodeCall(fl.lowerDailyLimit, (uint128(uint256(x.dailyLimit) * (60 + (r >> 8) % 60) / 100))));
        else if (w == 2) _try(abi.encodeCall(fl.lowerSurgeLimit, (uint128(uint256(x.surgeLimit) * (60 + (r >> 8) % 60) / 100))));
        else if (w == 3) _try(abi.encodeCall(fl.pause, ()));
        vm.stopPrank();
        if (fl.lendPrice() > pr || fl.limits().dailyLimit > x.dailyLimit || fl.limits().surgeLimit > x.surgeLimit) {
            _bad("an instant act loosened a number");
        }
        ++ok[16];
    }

    function _try(bytes memory data) internal {
        (bool good,) = address(fl).call(data);
        if (!good) _bad("an instant tightening act reverted");
    }

    function _safeAffirm() internal {
        {
            bytes32 h_ = fl.configHash();
            vm.prank(governor);
            fl.affirm(h_);
        }
        ghostSinceAffirm = 0;
        _seeAffirm();
        ++ok[17];
    }

    function _safePropose(uint256 r) internal {
        bytes memory p;
        uint256 w = r % 4;
        if (w == 0) {
            p = abi.encode(uint8(1), uint128(uint256(fl.lendPrice()) * (101 + (r >> 8) % 30) / 100));
        } else if (w == 1) {
            p = abi.encode(uint8(2), _terms(r >> 8));
        } else if (w == 2) {
            FixedLoans.Limits memory x = fl.limits();
            x.dailyLimit += uint128((r >> 8) % 400e18);
            x.surgeLimit += uint128((r >> 40) % 900e18);
            x.minDebt = uint96(20e18 + (r >> 80) % 100e18);
            p = abi.encode(uint8(3), x);
        } else {
            p = abi.encode(uint8(4));
        }
        vm.prank(governor);
        try Gov.tlOf(address(fl)).queue(address(fl), p) {
            ++ok[19];
        } catch {}
    }

    function _terms(uint256 r) internal pure returns (FixedLoans.Terms memory t) {
        t = FixedLoans.Terms({
            term: uint32(1 days + r % 30 days),
            grace: uint32(12 hours + (r >> 32) % 3 days),
            feeBps: uint16((r >> 64) % 1_001),
            maxExtensions: uint8((r >> 80) % 5),
            startMultipleBps: uint32(10_000 + (r >> 96) % 150_000),
            halfLife: uint32(1 hours + (r >> 128) % 8 hours),
            saleLength: uint32(3 days + (r >> 160) % 3 days),
            floorBps: uint16(2_500 + (r >> 192) % 7_501)
        });
    }

    function _apply(uint256 r) internal {
        uint8 k = uint8(1 + r % 4);
        FixedLoans.Limits memory x = fl.limits();
        uint128 pr = fl.lendPrice();
        (, uint256 eta) = Gov.pendingOf(address(fl), k);
        Gov.asGov(address(fl)); try Gov.tlOf(address(fl)).execute(Gov.idOf(address(fl), k)) {
            ++ok[20];
            if (vm.getBlockTimestamp() < eta || eta == 0) _bad("applied before its 48 h");
            if (uint256(fl.lendPrice()) * 10_000 > uint256(pr) * 12_500) _bad("a raise over +25% of the price at apply");
            if (fl.limits().dailyLimit > maxDaily) maxDaily = fl.limits().dailyLimit;
            if (fl.limits().surgeLimit > maxSurge) maxSurge = fl.limits().surgeLimit;
            if (k != 3 && fl.limits().dailyLimit != x.dailyLimit) _bad("limits moved by another kind");
        } catch {}
    }

    /// The Safe repairing: whatever is matured applies, what is shut gets its 48 h proposal, the hub's loss is covered.
    function _unpauseAndRaise() internal {
        for (uint256 k; k < 4; ++k) _apply(k);
        _hubApply(0);
        FixedLoans.Limits memory x = fl.limits();
        vm.startPrank(governor);
        if (fl.paused()) {
            try Gov.tlOf(address(fl)).queue(address(fl), abi.encode(uint8(4))) {} catch {}
        }
        if (fl.lendPrice() < 0.6e18) {
            try Gov.tlOf(address(fl)).queue(address(fl), abi.encode(uint8(1), uint128(uint256(fl.lendPrice()) * 124 / 100))) {} catch {}
        }
        if (x.dailyLimit < 800e18 || x.surgeLimit < 2_500e18) {
            (x.dailyLimit, x.surgeLimit, x.minDebt) = (x.dailyLimit + 500e18, x.surgeLimit + 1_500e18, 50e18);
            try Gov.tlOf(address(fl)).queue(address(fl), abi.encode(uint8(3), x)) {} catch {}
        }
        (,, bool frozen,, uint128 cap,, uint128 bad, uint128 mark, uint128 cov) = hub.rows(1);
        if (mark != 0) try Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x51), uint128(0))) {} catch {}
        if (frozen) try Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x31))) {} catch {}
        if (cap < 10_000e18) try Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x21), uint128(10_000e18))) {} catch {}
        vm.stopPrank();
        if (bad != 0) {
            vm.prank(stranger);
            hub.cover(1, bad);
        }
        if (cov != 0) {
            // Wave-6 hub J2: a reserve-paid loss (covered) holds the freeze too; a stranger pays it back into the reserve.
            vm.startPrank(stranger);
            usd.approve(address(hub), cov);
            try hub.repayReserve(1, cov) {} catch {}
            vm.stopPrank();
        }
        _safeAffirm();
    }

    function _hubAct(uint256 r) internal {
        vm.startPrank(governor);
        uint256 w = r % 7;
        if (w == 0) hub.freeze(1);
        else if (w == 1) hub.lowerCap(1, uint128((r >> 8) % 10_000e18));
        else if (w == 2) hub.markLoss(1, uint128((r >> 8) % 500e18));
        else if (w == 3) try Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x31))) {} catch {}
        else if (w == 4) try Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x21), uint128(10_000e18))) {} catch {}
        else if (w == 5) try Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x51), uint128(0))) {} catch {}
        else try Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x41), uint16((r >> 8) % 5_001))) {} catch {}
        vm.stopPrank();
        ++ok[21];
    }

    function _hubApply(uint256 r) internal {
        uint8[4] memory ks = [uint8(0x51), 0x31, 0x21, 0x41];
        for (uint256 k; k < 4; ++k) {
            Gov.asGov(address(hub)); try Gov.tlOf(address(hub)).execute(Gov.idOf(address(hub), ks[(r + k) % 4])) {
                ++ok[22];
            } catch {}
        }
    }

    function _outside(uint256 r) internal {
        uint256 w = r % 4;
        vm.startPrank(stranger);
        if (w == 0) imd.transfer(address(simd), (r >> 8) % 100e18); // donate to the vault
        else if (w == 1) hub.cover(1, (r >> 8) % 200e18); // cover some loss
        else if (w == 2) usd.transfer(address(hub), (r >> 8) % 10e18); // feed the reserve
        else {
            simd.deposit(1e18, stranger); // stamp the spoke's hold (and donate dust)
            simd.transfer(address(fl), 1);
        }
        vm.stopPrank();
        ++ok[23];
    }

    // ------------------------------------------------------------------ after every action

    function _others(Snap memory s0, uint256 touched) internal {
        for (uint256 id = 1; id < s0.next; ++id) {
            if (id != touched && keccak256(abi.encode(fl.loan(id))) != s0.loans[id]) _bad("I3/I4: a loan changed outside its own call");
        }
    }

    function _checks(Snap memory s0, uint256 touched, bool isTime, bool isOpen, bool isAffirm) internal {
        if (lastKind != 25) _others(s0, touched);
        if (!isOpen && fl.nextId() != s0.next) _bad("only open makes loans");
        // I1
        (,,,,, uint256 out, uint256 bad,,) = hub.rows(1);
        if (uint256(fl.openDebt()) + fl.saleDebt() != out) _bad("I1: books != hub outstanding");
        if (!isOpen && out + bad > s0.used) _bad("P3: used rose outside open");
        uint256 o;
        uint256 s;
        uint256 sh;
        for (uint256 id = 1; id < fl.nextId(); ++id) {
            FixedLoans.Loan memory l = fl.loan(id);
            Ghost memory g = ghost[id];
            if (l.state == 1) o += l.debt;
            else if (l.state == 2) s += l.debt;
            else if (l.debt != 0 || l.shares != 0) _bad("a finished loan holds something");
            sh += l.shares;
            if (g.burned + g.loss + l.debt != g.debt0) _bad("I6: burned + loss + left != debt at open");
            if (l.state == 1) {
                // I7, per loan over its whole life: debt per share never above that at open, never debt with no shares
                if (uint256(l.debt) * g.shares0 > g.debt0 * l.shares) _bad("I7: debt per share above that at open");
                if (l.debt == 0 || l.shares == 0) _bad("I7: an open loan with no debt or no shares");
            }
        }
        if (o != fl.openDebt() || s != fl.saleDebt()) _bad("I1: totals");
        if (simd.balanceOf(address(fl)) < sh) _bad("I7: holds less than its loans' shares");
        // I6 (P8): buyers' payments are all burned; the spoke holds no imdUSD for anyone
        if (usd.balanceOf(address(fl)) != 0) _bad("I6: the spoke holds imdUSD");
        // I5
        if (fl.issuedSinceAffirm() != ghostSinceAffirm || ghostSinceAffirm > maxSurge) _bad("I5: surge");
        if (!isAffirm && !isOpen && fl.issuedSinceAffirm() != s0.issued) _bad("I5: something but affirm moved the surge count");
        if (!isTime && fl.available() > s0.allowance) _bad("I5: an act refilled the bucket");
        if (fl.available() > fl.limits().dailyLimit) _bad("I5: bucket over the daily limit");
        _i2(uint256(keccak256(abi.encode(s0.at, s0.supply, lastKind))));
    }

    /// I2 (P1): a funded payer's full repay of any open loan succeeds in the state just reached (tried, then undone).
    function _i2(uint256 r) internal {
        uint256 id = _pick(r, 1);
        if (id == 0) return;
        uint256 snap = vm.snapshotState();
        vm.prank(payer);
        (bool good,) = address(fl).call(abi.encodeCall(fl.repay, (id, type(uint256).max)));
        vm.revertToStateAndDelete(snap);
        if (!good) _bad("I2: a full repay would revert");
    }

    /// I8 (P11): past the horizon, strangers alone end every loan.
    function endAll() external {
        for (uint256 id = 1; id < fl.nextId(); ++id) {
            FixedLoans.Loan memory l = fl.loan(id);
            if (l.state != 1) continue;
            uint256 at = uint256(l.expiry) + l.grace + 1;
            if (vm.getBlockTimestamp() < at) vm.warp(at);
            vm.prank(stranger);
            try fl.forfeit(id) {} catch {
                _bad("I8: forfeit");
            }
        }
        for (uint256 id = 1; id < fl.nextId(); ++id) {
            FixedLoans.Loan memory l = fl.loan(id);
            if (l.state != 2) continue;
            uint256 at = uint256(l.saleStart) + l.saleLength;
            if (vm.getBlockTimestamp() < at) vm.warp(at);
            vm.prank(stranger);
            try fl.close(id) {} catch {
                _bad("I8: close");
            }
        }
        (,,,,, uint256 out,,,) = hub.rows(1);
        if (out != 0 || fl.openDebt() != 0 || fl.saleDebt() != 0) _bad("I8: something left outstanding");
    }
}
