// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {TransientReentrancyGuard} from "../TransientReentrancyGuard.sol";
import {LedgerCommon, IPulse} from "./LedgerCommon.sol";
import {IBackstop} from "../backstop/IBackstop.sol";

interface IPulseView {
    function inGrace() external view returns (bool);
}

/// @dev What the shared Liquidator calls on its Ledger.
interface ILiquidatedLedger {
    function pulse() external view returns (IPulse);
    function ilkOf(uint256 id) external view returns (bytes32);
    function position(uint256 id) external view returns (LedgerCommon.Position memory);
    function healthy(uint256 id) external view returns (bool ok, bool priced);
    function liquidationNeed(uint256 id, uint256 price) external view returns (uint256);
}

/// @notice Mark (`bark`) an unhealthy position (by id), then close it (`bite`).
/// Marks belong to the position, not its owner.
/// @dev v1's two-step liquidation, per type. No core type has a grace: `liquidate` marks and bites in one call (the house's
/// NHI-linked types have one). A mark expires
/// after `MARK_TTL` of PRICED time, and a position that recovers can have its mark cleared by anyone.
/// PRICED CLOCK: `MARK_TTL` counts only time the type was priced. `tick(ilk)` (permissionless; every
/// mark and bite runs it) records when the type's quote turns unpriced and when it is priced again; the unpriced span
/// extends every mark's expiry. Nobody ticking during an outage is the only way a mark ages through one, so the keeper
/// ticks whenever a feed goes stale or returns.
/// Price: the quote's `low`, which collapses to the median when the legs disagree, so a manipulated spot
/// cannot start a liquidation the median does not support.
/// PULSE (chains with no sequencer-uptime feed): every mark and bite pokes the Ledger's Pulse first. While its grace
/// runs (a silence longer than its gap has just ended), marking proceeds but seizing does not: `bite` returns zeros and keeps
/// the mark (it must not revert, or the grace its own poke started would be undone).
///
/// SHARED (the structure pass): the core's Liquidator and the house's are this code plus the hooks at the end
/// (house: the grace and its memory, edge-debt marks, auction types, the edge sleeve's bid, the loss report).
abstract contract LiquidatorCommon is TransientReentrancyGuard {
    struct Mark {
        uint64 at;
        address marker;
    }

    /// @dev What a liquidation uses of the Pricer's quote. `lull`: the grace before a bite, seconds (house only).
    struct LiqPx {
        uint256 low;
        uint256 lull;
        bool priced;
        bool agree;
    }

    uint256 public constant MARK_TTL = 24 hours;

    ILiquidatedLedger internal immutable _led; // `ledger`, as the shared code reads it
    /// @notice The Ledger's Pulse; zero where the chain does not use one.
    IPulse public immutable pulse;

    /// @notice Per type: since when its quote has read unpriced (0 while priced), and the unpriced seconds recorded so far.
    struct Clock {
        uint64 unpricedSince;
        uint64 paused;
    }

    mapping(uint256 id => Mark) public marks;
    mapping(bytes32 ilk => Clock) public clocks;

    /// @dev Gas a liquidation that booked bad debt must still hold to attempt its cover. Far above what a cover uses, with room for Glamsterdam's storage prices. It only has to be held: what is not used is not paid for.
    uint256 internal constant COVER_MIN_GAS = 2_000_000;

    error NotPriced();
    error Healthy();
    error NotMarked();
    error MarkExpired();
    error AlreadyMarked();
    error StillUnhealthy();

    event Barked(uint256 indexed id, bytes32 indexed ilk, address marker);
    event Cleared(uint256 indexed id, bytes32 indexed ilk);
    event HeldByGrace(uint256 indexed id, bytes32 indexed ilk);
    event StandingBid(uint256 indexed id, bytes32 indexed ilk, address indexed sleeve, uint256 repaid, uint256 received);

    error PaidTooLow(uint256 paid, uint256 minPaid);
    error RepaidTooHigh(uint256 repaid, uint256 maxRepaid);
    error CoverGasShort();
    error BidGasShort();
    error NotSelf();

    constructor(address ledger_) {
        _led = ILiquidatedLedger(ledger_);
        pulse = _led.pulse();
    }

    function bark(uint256 id) public nonReentrant {
        _poke();
        bytes32 ilk = _led.ilkOf(id);
        Mark storage m = marks[id];
        LiqPx memory q = _requireUnhealthy(ilk, id);
        if (m.at != 0 && !_expired(ilk, id, m.at)) revert AlreadyMarked();
        _marked(ilk, id, q);
        marks[id] = Mark({at: uint64(block.timestamp), marker: msg.sender});
        _markSet(ilk, id);
        emit Barked(id, ilk, msg.sender);
    }

    /// @notice Close a marked position. The caller pays its debt and takes the collateral. Unguarded: see the three-argument form.
    function bite(uint256 id) public returns (uint256 repaid, uint256 seized, uint256 bad) {
        (repaid, seized, bad,) = bite(id, 0, type(uint256).max);
    }

    /// @notice `bite`, reverting on the caller path unless the payer leg receives at least `minPaid` of collateral and repays at
    /// most `maxRepaid` imdUSD (goal audit GLP-3). These are the two numbers a caller risks: a price update
    /// or a matured governed change landing in front of it (a cut or chip raise shrinks what the payer receives at the same
    /// seizure; a size change moves what it repays) can only make the call revert, never execute differently from its quote by
    /// more than the caller allowed. Keepers and the site always use this form, by private send. A standing bid does not read
    /// it: the caller pays nothing there (and earns only the chip, if it is also the marker); `paid` is 0 then.
    function bite(uint256 id, uint256 minPaid, uint256 maxRepaid)
        public
        nonReentrant
        returns (uint256 repaid, uint256 seized, uint256 bad, uint256 paid)
    {
        Mark memory m = marks[id];
        if (m.at == 0) revert NotMarked();
        bytes32 ilk = _led.ilkOf(id);
        LiqPx memory q = _requireUnhealthy(ilk, id);
        if (_expired(ilk, id, m.at)) revert MarkExpired();
        _checkGrace(ilk, id, m.at);
        if (_poke()) {
            emit HeldByGrace(id, ilk);
            return (0, 0, 0, 0);
        }
        delete marks[id];
        _markEnded(id);
        if (_openedAuction(ilk, id, m.marker)) return (0, 0, 0, 0);
        // STANDING BID: a sleeve that covers the type and can pay what this liquidation repays buys the
        // collateral now, at the same price a caller would; the penalty (less the Treasury's cut and the marker's chip) is
        // the sleeve's. Otherwise the caller pays, as before. The kick is the marker's chip: a `bite` caller who did not mark
        // earns nothing, but `liquidate` on a type with no grace (every beta type) marks first, so its caller IS the marker.
        // only while the type's legs agree. Apart past `skew`, `low` is the (possibly lagging) median, and a
        // forced bid there would overpay; a caller may still choose to pay it. `q` is the position's liquidation quote (its
        // bound skew, goal audit GLP-1).
        address sleeve = _sleeve(ilk);
        if (sleeve != address(0) && q.agree) {
            uint256 need = _led.liquidationNeed(id, q.low);
            // openBid first: it folds matured deposit buckets into the pool, so the room read next is the real one. A sleeve
            // that does not cover this type refuses to open: the caller path below is unchanged then.
            if (need != 0) {
                // the whole bid (open, room, settle, close) runs as one self-call inside the try, so ANY revert in
                // it (a collateral token that refuses the sleeve, closeBid's checks) rolls the bid back and falls through
                // to the caller path, instead of reverting every liquidation of the type. A caller cannot starve the
                // self-call into the fallback: one that ran out of gas leaves too little here and reverts (BidGasShort).
                uint256 g = gasleft();
                try this.standingBid(id, ilk, q.low, need, sleeve, m.marker) returns (uint256 r_, uint256 s_, uint256 b_, uint256 received) {
                    if (r_ != 0 || s_ != 0) {
                        emit StandingBid(id, ilk, sleeve, r_, received);
                        _cover(ilk, b_);
                        return (r_, s_, b_, 0);
                    }
                } catch {
                    if (gasleft() < g / 32) revert BidGasShort();
                }
            }
        }
        (repaid, seized, bad, paid) = _close(id, q.low, msg.sender, m.marker);
        if (paid < minPaid) revert PaidTooLow(paid, minPaid);
        if (repaid > maxRepaid) revert RepaidTooHigh(repaid, maxRepaid);
        _cover(ilk, bad);
    }

    /// @notice The standing bid of one liquidation. Only this contract calls it, from `bite`, inside a try: the
    /// sleeve opens (it may refuse: a revert), and if its room covers `need` it pays and takes the collateral, else it is
    /// released and zeros are returned (the caller path runs). Any revert undoes the whole bid. `need` = the liquidation's
    /// repay at `price`, read by `bite`.
    function standingBid(uint256 id, bytes32 ilk, uint256 price, uint256 need, address sleeve, address marker)
        external
        returns (uint256 repaid, uint256 seized, uint256 bad, uint256 received)
    {
        if (msg.sender != address(this)) revert NotSelf();
        IBackstop(sleeve).openBid(ilk);
        if (IBackstop(sleeve).bidRoom(ilk) >= need) {
            (repaid, seized, bad,) = _close(id, price, sleeve, marker);
            (, received) = IBackstop(sleeve).closeBid(ilk, repaid);
        } else {
            IBackstop(sleeve).closeBid(ilk, 0); // not enough room: release the sleeve, the caller pays
        }
    }

    /// @dev Cover booked bad debt in the liquidation's own transaction (the Treasury; the house: the edge
    /// sleeve first), so no depositor can leave between the loss and its
    /// cover, and the unbacked brake sees only what both could not pay. Best effort: a cover that cannot run now (a sleeve
    /// mid-bid, an empty Treasury) never blocks the liquidation; anyone may call coverBadDebt (the house: reportLoss) later. The caller picks the gas
    /// limit, so a cover starved on purpose would look the same and leave the gap this closes: too little gas for it reverts.
    function _cover(bytes32 ilk, uint256 bad) internal {
        if (bad == 0) return;
        if (gasleft() < COVER_MIN_GAS) revert CoverGasShort();
        _coverLoss(ilk);
    }

    /// @notice Mark and bite in one call, for types with no grace (or once a grace has already run). Unguarded.
    function liquidate(uint256 id) external returns (uint256 repaid, uint256 seized, uint256 bad) {
        (repaid, seized, bad,) = liquidate(id, 0, type(uint256).max);
    }

    /// @notice `liquidate` with the caller's bounds on `bite` (`minPaid`, `maxRepaid`).
    function liquidate(uint256 id, uint256 minPaid, uint256 maxRepaid)
        public
        returns (uint256, uint256, uint256, uint256)
    {
        Mark memory m = marks[id];
        if (m.at == 0 || _expired(_led.ilkOf(id), id, m.at)) bark(id);
        return bite(id, minPaid, maxRepaid);
    }

    /// @notice Record whether the type is priced now, so unpriced time does not age its marks. Permissionless;
    /// every mark and bite does it too.
    function tick(bytes32 ilk) public {
        _tick(ilk, _pricedNow(ilk));
    }

    /// @notice When the position's mark expires: `MARK_TTL` after it was set, plus the type's unpriced time since.
    function markExpiresAt(uint256 id) external view returns (uint256) {
        Mark memory m = marks[id];
        if (m.at == 0) return 0;
        return m.at + MARK_TTL + (_pausedNow(_led.ilkOf(id)) - _pausedAtMark(id));
    }

    /// @notice Remove the mark from a position that is healthy again.
    function clear(uint256 id) external {
        (bool ok, bool priced) = _led.healthy(id);
        if (!priced) revert NotPriced();
        if (!ok) revert StillUnhealthy();
        delete marks[id];
        _markEnded(id);
        emit Cleared(id, _led.ilkOf(id));
    }

    /// @dev Poke the Pulse (if any) and report whether seizing must wait.
    function _poke() internal returns (bool held) {
        if (address(pulse) == address(0)) return false;
        pulse.poke();
        return IPulseView(address(pulse)).inGrace();
    }

    /// @dev The position's liquidation quote (its bound skew: goal audit GLP-1), the clock ticked, and unhealthy at its bound
    /// record (`Ledger.healthy`), or a revert.
    function _requireUnhealthy(bytes32 ilk, uint256 id) internal returns (LiqPx memory q) {
        q = _liqQuote(ilk, _led.position(id).version);
        _tick(ilk, q.priced);
        if (!q.priced) revert NotPriced();
        (bool ok,) = _led.healthy(id);
        if (ok) revert Healthy();
    }

    function _tick(bytes32 ilk, bool priced) private {
        Clock storage c = clocks[ilk];
        if (!priced) {
            if (c.unpricedSince == 0) c.unpricedSince = uint64(block.timestamp);
        } else if (c.unpricedSince != 0) {
            c.paused += uint64(block.timestamp - c.unpricedSince);
            c.unpricedSince = 0;
        }
    }

    /// @dev The type's unpriced seconds to date, including a span still open.
    function _pausedNow(bytes32 ilk) private view returns (uint256) {
        Clock memory c = clocks[ilk];
        return c.paused + (c.unpricedSince != 0 ? block.timestamp - c.unpricedSince : 0);
    }

    function _expired(bytes32 ilk, uint256 id, uint64 at) private view returns (bool) {
        return block.timestamp > at + MARK_TTL + (_pausedNow(ilk) - _pausedAtMark(id));
    }

    // ---------------------------------------------------------------- hooks (each Liquidator)

    /// @dev The quote a liquidation of a position on risk version `version` reads (`Pricer.liqQuote`).
    function _liqQuote(bytes32 ilk, uint256 version) internal view virtual returns (LiqPx memory);

    /// @dev Whether the type is priced now; false if its quote reverts.
    function _pricedNow(bytes32 ilk) internal view virtual returns (bool);

    /// @dev Close the position in the Ledger: `payer` pays and receives.
    function _close(uint256 id, uint256 price, address payer, address marker)
        internal
        virtual
        returns (uint256 repaid, uint256 seized, uint256 bad, uint256 paid);

    /// @dev Cover the type's booked bad debt, best effort (never reverts).
    function _coverLoss(bytes32 ilk) internal virtual;

    /// @dev The Backstop sleeve that bids on the type; zero = none.
    function _sleeve(bytes32 ilk) internal view virtual returns (address);

    /// @dev Record a new mark's grace and the type's paused clock at it (`_pausedAtMark`).
    function _marked(bytes32 ilk, uint256 id, LiqPx memory q) internal virtual;

    /// @dev The type's paused clock when the position's latest mark was set.
    function _pausedAtMark(uint256 id) internal view virtual returns (uint256);

    /// @dev A mark now stands on the position.
    function _markSet(bytes32 ilk, uint256 id) internal virtual {}

    /// @dev The position's mark is gone (bitten or cleared).
    function _markEnded(uint256 id) internal virtual {}

    /// @dev Revert while the mark's grace still runs.
    function _checkGrace(bytes32 ilk, uint256 id, uint256 markedAt) internal view virtual {}

    /// @dev An auction type: open its sale instead of closing the position; true if it did.
    function _openedAuction(bytes32 ilk, uint256 id, address marker) internal virtual returns (bool) {}
}
