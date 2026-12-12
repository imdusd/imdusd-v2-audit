// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IFeed} from "../../interfaces/IFeed.sol";
import {FeedTraits} from "../../feeds/FeedTraits.sol";

/// @notice The median leaf's second signed number: the distinct seats sold in its window (SwarmSeatMedianFeed).
interface ISeatFigure {
    function latestFigure() external view returns (uint256);
}

/// @notice The seat type's price: two attested legs (the `nft-sale-median` recipe: a 7-day p25
/// median and a 1-day spot, both in wei per seat) priced into USD by ETH/USD, with the reflexive LTV
/// terms folded into BOTH legs:
///
///     value  = min(median, spot) x factor,   factor = liquidity x trend
///     liquidity = min(1, sales7d / 100)       -- fewer sales, lower LTV
///     trend     = min(1, median / median30dAgo) -- a falling 30-day trend tightens 1:1; trend never exceeds 1
///
/// Folding the factor into the price is the same inequality as scaling `mat` (collateral x price x factor
/// >= debt x mat), and it needs no change to the Pricer or the Ledger. The skew check is unaffected: both
/// legs carry the same factor. The legs without the factor stay readable (`medianUsd`, `rawSpotUsd`): the
/// auction starts at the (fall-capped) median and the Treasury's floor option is guarded by the raw spot.
///
/// HOW THE REFLEXIVE INPUTS REACH THE CHAIN (design choice):
///  - `sales7d` is the median attestation's signed `figure`: the recipe (plane PR #701) signs the distinct
///    seats sold as the figure of every answer, so the price and its depth arrive in ONE attestation and can
///    never come from two different windows. The median leaf keeps it (`latestFigure`). (Beta seats,
///    2026-10-26: this replaced a separate count feed, one fewer question per refresh.)
///  - `median30dAgo` is a 32-slot daily ring kept HERE by permissionless `poke`. The slot for a day holds
///    the fall-capped USD median (`medianUsd`) first poked that day; `median30dAgo` is the newest slot at least 30 days old. With
///    less than 30 days of history the oldest slot stands in (a rising market then reads trend = 1, a
///    falling one tightens: conservative). An empty ring is trend = 1.
///
/// FALL CAP, PER UPDATE (the wash-trade blocker's fix 4): the attested wei median the
/// leg reads may fall at most `MAX_FALL_PER_UPDATE_BPS` (20%) below the previously ACCEPTED median per new
/// attestation. A lower attestation reads `previous x 0.8`, and that becomes the accepted value the next
/// attestation steps from: a real 40% crash lands at 0.8, then 0.64, then 0.6. No time-based wait. Rises
/// are not capped here: a RECORDED median rise raises the value 1:1 (trend only keeps factor <= 1), bounded only by
/// the median leaf's own epoch cap, and the later fall back is throttled to 20% per attestation. Only the median leg:
/// the spot leg is hardened in the recipe, and the Pricer collapses to the median when the legs diverge.
/// The cap bounds the accepted wei median, not the value: `trend` is computed in USD and is not under it, so a capped
/// 20% median step can show as a larger value step (0.8 x 0.8 = 36% at once), and an ETH/USD move enters both through
/// `ethUsd` and through `trend`.
/// The FIGURE (sales7d, which scales both legs through `liquidity`) steps by the same rule, at most 20% down and
/// 25% (+1 seat) up per new attestation (audit wave 1, panel 6): a rise in it loosens the LTV, so it is capped both ways.
///
/// "New attestation" = a strictly newer `updatedAt` on the median feed: one step from the accepted value live before it.
/// SwarmFeed refuses an attestation older than its current one but admits one with an EQUAL `issuedAt`; such a
/// replacement is NOT a new update: it is capped against the higher of the base of the attestation it replaced and the
/// accepted value live before it, so it never steps the value down further (no ratchet by alternating two equal-time
/// attestations), and never falls more than 20% from the value live before it either. Re-submitting, re-reading or
/// re-poking never steps the value down further.
///
/// THE CAP HOLDS AGAINST THE LIVE ACCEPTED VALUE, in every order of attestations and pokes (goal audit HS-2:
/// before, an unpoked rise was read live and an attestation replacing it unpoked was capped against the
/// OLDER recorded value, so a 50% fall passed in one step). The state holds the last RECORDED attestation (`raw`, `at`)
/// and the accepted value before it (`base`); the recorded accepted value is `raw` capped against `base`. A live reading
/// not yet recorded counts only DOWNWARD: a lower one reads capped 20% under the recorded accepted value at once (a fall
/// needs no poke, and two unpoked falls are one step: capped harder, never looser), a higher one waits for a `poke` to
/// record it (an unrecorded rise could be replaced, unread, by a fall the cap could no longer see). Every live accepted
/// value is therefore a recorded one or at most 20% under it, and each recording steps from the recorded accepted value.
/// Anyone who wants a rise recognised (a borrower, the relayer) pokes after the attestation; the keeper pokes after
/// every relay. One poke IS needed: with nothing recorded (a fresh leaf, the beta deploy) the type prices at 0 until a
/// poke records the first attestation (audit wave 1: before, every attestation ahead of the first poke was accepted raw).
contract SeatFeed is IFeed {
    struct Point {
        uint192 value;
        uint64 day;
    }

    uint256 public constant RING = 32;
    uint256 public constant TREND_DAYS = 30;
    /// @notice Weekly distinct seats sold at which `liquidity` is 1 (a plain count, the median's figure).
    uint256 public constant FULL_LIQUIDITY = 100;
    /// @notice Largest fall of the accepted median per new attestation, in basis points. Constant by design.
    uint256 public constant MAX_FALL_PER_UPDATE_BPS = 2000;
    /// @notice Largest rise of the accepted figure (distinct seats sold) per new attestation, in basis points, plus one
    /// seat so a small count can grow. A rise loosens the LTV, so unlike the median it is capped too (audit wave 1, panel 6).
    uint256 public constant MAX_FIGURE_RISE_BPS = 2500;

    /// @notice The last recorded median attestation: its raw wei value and figure, its `updatedAt`, and the accepted
    /// value and figure before it (the bases they are capped against), and `figureCeil`, the highest figure any attestation
    /// of time `at` may record: 25% (+1) over the accepted figure before that time, fixed when `at` moves, so equal-time
    /// replacements cannot ratchet the figure up (a review, FR-1). `at` 0 = nothing recorded: the type prices at 0
    /// until a `poke` records the first attestation (audit wave 1: otherwise every attestation before the first poke
    /// was accepted raw).
    struct Cap {
        uint128 base;
        uint128 raw;
        uint64 at;
        uint32 figureBase;
        uint32 figureRaw;
        uint32 figureCeil;
    }

    IFeed public immutable median; // attested 7-day p25, wei per seat; its figure = distinct seats sold
    IFeed public immutable spot; // attested 1-day spot, wei per seat
    IFeed public immutable ethUsd; // USD per 1e18 wei

    Point[RING] public ring;
    Cap public cap;
    /// @notice The day of the ring's first point, 0 until then. Lets `median30dAgo` go straight to its slot.
    uint64 public firstDay;

    error InvalidFeed();

    event Poked(uint256 day, uint256 medianUsd);
    event MedianRecorded(uint256 raw, uint64 at, uint256 base);

    constructor(IFeed median_, IFeed spot_, IFeed ethUsd_) {
        if (address(median_).code.length == 0 || address(spot_).code.length == 0 || address(ethUsd_).code.length == 0) {
            revert InvalidFeed();
        }
        median = median_;
        spot = spot_;
        ethUsd = ethUsd_;
        // Anchor the cap on the attestation live at deployment, so the first update after it is capped too. An empty
        // median (a fresh leaf, the beta deploy) records nothing: the type prices at 0 until the first attestation is
        // relayed AND poked (the keeper pokes after every relay), which records it raw (an operator duty).
        (uint256 m, uint64 t) = median_.latestValue();
        if (m != 0) {
            uint32 f = _figureNow();
            cap = Cap({base: uint128(m), raw: uint128(m), at: t, figureBase: f, figureRaw: f, figureCeil: _figureCeil(f)});
        }
    }

    // ---------------------------------------------------------------- raw legs

    /// @notice USD per seat from the attested 7-day median as it stands, no fall cap, no reflexive terms.
    function rawMedianUsd() public view returns (uint256) {
        (uint256 m,) = median.latestValue();
        (uint256 e,) = ethUsd.latestValue();
        return m * e / 1e18;
    }

    // ---------------------------------------------------------------- fall cap

    /// @notice The accepted wei median: the recorded attestation capped at a 20% fall from the accepted value before it,
    /// or, while a different live attestation is not yet recorded, the lower of that and the live one capped at a 20% fall
    /// from it (falls at once, rises after a `poke`; HS-2).
    function acceptedMedian() public view returns (uint256) {
        (uint256 m, uint64 t) = median.latestValue();
        Cap memory c = cap;
        if (m == 0 || c.at == 0) return 0;
        uint256 x = _capped(c.raw, c.base);
        if (t == c.at && m == c.raw) return x;
        uint256 v = _capped(m, t == c.at && c.base > x ? c.base : x); // what a poke would record (`_record`)
        return v < x ? v : x;
    }

    /// @notice The accepted figure (distinct seats sold): the live attestation's, moved at most 20% down or 25% (+1) up
    /// from the accepted figure before it, by the same new-attestation rule as the median (audit wave 1, panel 6: the
    /// liquidity term read the signed figure raw, so one attestation could cut both priced legs 90%).
    /// The same rule as the median (HS-2): an unrecorded live figure counts only downward until a `poke` records it.
    function acceptedFigure() public view returns (uint256) {
        (, uint64 t) = median.latestValue();
        Cap memory c = cap;
        if (c.at == 0) return 0;
        uint256 f = _figureNow();
        uint256 x = _cappedFigure(c.figureRaw, c.figureBase, c.figureCeil);
        if (t == c.at && f == c.figureRaw) return x;
        uint256 v = _cappedFigure(f, t == c.at && c.figureBase > x ? c.figureBase : x, c.figureCeil);
        return v < x ? v : x;
    }

    function _figureNow() private view returns (uint32) {
        uint256 f = ISeatFigure(address(median)).latestFigure();
        return f > type(uint32).max ? type(uint32).max : uint32(f);
    }

    /// @dev `raw` kept within [base x (1 - 20%), min(base x (1 + 25%) + 1, ceil)]. `base <= ceil` always (the base only
    /// moves to a value already under the ceiling), so the range is never empty. The lower bound is rounded UP (goal audit 2
    /// SFJ-2: rounded down, 4 fell to 3 and 1 to 0, a 100% fall that left the type unpriced): a figure of 4 or less does not
    /// fall by attestation at all, since one seat is more than 20% of it.
    function _cappedFigure(uint256 raw, uint256 base, uint256 ceil) private pure returns (uint32) {
        uint256 lowest = _lowest(base);
        uint256 highest = Math.min(base * (10_000 + MAX_FIGURE_RISE_BPS) / 10_000 + 1, ceil);
        return uint32(raw < lowest ? lowest : raw > highest ? highest : raw);
    }

    /// @dev The highest figure an attestation of a new time may record: 25% (+1) over the accepted figure before it.
    function _figureCeil(uint256 base) private pure returns (uint32) {
        return uint32(Math.min(base * (10_000 + MAX_FIGURE_RISE_BPS) / 10_000 + 1, type(uint32).max));
    }

    /// @notice USD per seat from the accepted (fall-capped) median, no reflexive terms. The auction's opening
    /// price, and the median the trend term and the ring use.
    function medianUsd() public view returns (uint256) {
        (uint256 e,) = ethUsd.latestValue();
        return acceptedMedian() * e / 1e18;
    }

    /// @dev `raw`, but never below `base x (1 - 20%)`. An empty base accepts `raw` as it is.
    function _capped(uint256 raw, uint256 base) private pure returns (uint256) {
        uint256 lowest = _lowest(base);
        return raw < lowest ? lowest : raw;
    }

    /// @dev The fall cap's lower bound, `base x (1 - 20%)` rounded UP, so no step falls more than 20% (SFJ-2).
    function _lowest(uint256 base) private pure returns (uint256) {
        return Math.mulDiv(base, 10_000 - MAX_FALL_PER_UPDATE_BPS, 10_000, Math.Rounding.Ceil);
    }

    /// @dev Record the live median attestation in the cap state. A strictly newer one steps the base to the recorded
    /// accepted value; an equal-time replacement raises the base to it if higher, never lowers it (HS-2: before, the
    /// replacement kept the old base and could undo a recorded rise in one step). The figure's base moves the same way for
    /// its fall cap, but its RISE stays under `figureCeil`, fixed when `at` moved (FR-1: a raised base would let alternated
    /// equal-time replacements step the figure up 25% per poke, past the wave-1 M5 cap per new attestation).
    function _record() private {
        (uint256 m, uint64 t) = median.latestValue();
        if (m == 0) return;
        uint32 f = _figureNow();
        Cap memory c = cap;
        if (c.at == 0) {
            // The first attestation recorded is accepted raw (value and figure).
            c.base = uint128(m);
            c.figureBase = f;
            c.figureCeil = _figureCeil(f);
            c.at = t;
        } else if (t < c.at || (t == c.at && m == c.raw && f == c.figureRaw)) {
            return;
        } else {
            uint256 x = _capped(c.raw, c.base);
            uint32 fx = _cappedFigure(c.figureRaw, c.figureBase, c.figureCeil);
            if (t > c.at) (c.base, c.figureBase, c.figureCeil, c.at) = (uint128(x), fx, _figureCeil(fx), t);
            else (c.base, c.figureBase) = (c.base > x ? c.base : uint128(x), c.figureBase > fx ? c.figureBase : fx);
        }
        c.raw = uint128(m);
        c.figureRaw = f;
        cap = c;
        emit MedianRecorded(m, t, c.base);
    }

    /// @notice USD per seat from the 1-day spot, no reflexive terms.
    function rawSpotUsd() public view returns (uint256) {
        (uint256 s,) = spot.latestValue();
        (uint256 e,) = ethUsd.latestValue();
        return s * e / 1e18;
    }

    function rawSpotFresh() external view returns (bool) {
        return !spot.isStale() && !ethUsd.isStale();
    }

    // ---------------------------------------------------------------- reflexive terms

    /// @notice min(1, sales7d / 100), sales7d = the distinct seats sold in the median's window (the accepted figure).
    function liquidity() public view returns (uint256) {
        return Math.min(1e18, Math.mulDiv(acceptedFigure(), 1e18, FULL_LIQUIDITY));
    }

    function median30dAgo() public view returns (uint256) {
        uint256 today = block.timestamp / 1 days;
        uint256 first = firstDay;
        if (first != 0) {
            // Nothing is TREND_DAYS old yet, so the first point is the oldest (a slot is reused only after RING days).
            if (today < first + TREND_DAYS) return ring[first % RING].value;
            // A day has one slot and the first value stands: exactly TREND_DAYS ago is the newest a point can be and qualify.
            Point memory exact = ring[(today - TREND_DAYS) % RING];
            if (exact.day == today - TREND_DAYS && exact.value != 0) return exact.value;
        }
        uint256 bestOld; // newest point at least TREND_DAYS old
        uint256 bestOldDay;
        uint256 oldest; // oldest point of any age
        uint256 oldestDay = type(uint256).max;
        for (uint256 i; i < RING; ++i) {
            Point memory pt = ring[i];
            if (pt.value == 0) continue;
            if (pt.day + TREND_DAYS <= today && pt.day >= bestOldDay) {
                bestOld = pt.value;
                bestOldDay = pt.day;
            }
            if (pt.day < oldestDay) {
                oldest = pt.value;
                oldestDay = pt.day;
            }
        }
        return bestOld != 0 ? bestOld : oldest;
    }

    function trend() public view returns (uint256) {
        uint256 past = median30dAgo();
        uint256 now_ = medianUsd();
        if (past == 0 || now_ == 0) return 1e18;
        return Math.min(1e18, Math.mulDiv(now_, 1e18, past));
    }

    /// @notice liquidity x trend, 1e18.
    function factor() public view returns (uint256) {
        return liquidity() * trend() / 1e18;
    }

    /// @notice Record the live median attestation in the fall cap (every call; a no-op for one already
    /// recorded), then today's accepted median in the ring (once per day, the first value stands; fresh
    /// feeds only). Permissionless, never reverts on a feed's state.
    function poke() external {
        _record();
        if (median.isStale() || ethUsd.isStale()) return;
        uint256 v = medianUsd();
        if (v == 0) return;
        uint256 today = block.timestamp / 1 days;
        Point storage pt = ring[today % RING];
        if (pt.day == today && pt.value != 0) return;
        pt.value = uint192(v);
        pt.day = uint64(today);
        if (firstDay == 0) firstDay = uint64(today);
        emit Poked(today, v);
    }

    // ---------------------------------------------------------------- IFeed (the median leg)

    function latestValue() external view returns (uint256 value, uint64 updatedAt) {
        (, uint64 tm) = median.latestValue();
        (uint256 e, uint64 te) = ethUsd.latestValue();
        uint256 m = acceptedMedian();
        if (m == 0 || e == 0) return (0, 0);
        value = m * e / 1e18 * factor() / 1e18;
        updatedAt = tm < te ? tm : te;
    }

    function isStale() external view returns (bool) {
        return median.isStale() || ethUsd.isStale();
    }

    /// @notice The attested median leaf and ETH/USD hold the values their sources attested (price design C).
    function converged() external view returns (bool) {
        return FeedTraits.converged(median) && FeedTraits.converged(ethUsd);
    }

    function maxAge() external view returns (uint256) {
        return Math.min(median.maxAge(), ethUsd.maxAge());
    }
}

/// @notice The seat type's spot leg: the raw 1-day spot in USD times the same reflexive factor as the
/// median leg, so the Pricer's skew check compares the two markets and not the factor.
contract SeatSpotLeg is IFeed {
    SeatFeed public immutable feed;

    constructor(SeatFeed feed_) {
        feed = feed_;
    }

    function latestValue() external view returns (uint256 value, uint64 updatedAt) {
        (uint256 s, uint64 ts) = feed.spot().latestValue();
        (uint256 e, uint64 te) = feed.ethUsd().latestValue();
        if (s == 0 || e == 0) return (0, 0);
        value = s * e / 1e18 * feed.factor() / 1e18;
        updatedAt = ts < te ? ts : te;
    }

    function isStale() external view returns (bool) {
        return feed.spot().isStale() || feed.ethUsd().isStale() || feed.median().isStale();
    }

    /// @notice The spot leaf, ETH/USD and the median leaf (its figure and trend set the factor) are all converged.
    function converged() external view returns (bool) {
        return FeedTraits.converged(feed.spot()) && FeedTraits.converged(feed.ethUsd()) && feed.converged();
    }

    function maxAge() external view returns (uint256) {
        return Math.min(feed.spot().maxAge(), feed.ethUsd().maxAge());
    }
}
