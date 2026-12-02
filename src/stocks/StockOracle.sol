// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IOracle} from "../vendor/morpho/IOracle.sol";
import {MarketCalendar2} from "./MarketCalendar2.sol";

/// @notice The price of one Robinhood stock token in imdUSD for ONE Morpho market on Robinhood Chain. No
/// owner, no upgrade: every parameter, the feed and the calendar address are immutable.
///
/// SCALE. Morpho's `IOracle.price()` is the price of 1 raw unit of collateral in raw units of the loan token, scaled by
/// 1e36 (`ORACLE_PRICE_SCALE` in morpho-blue `ConstantsLib.sol`, used as `collateral x price / 1e36` in `_isHealthy`), so
/// it carries `36 + loan decimals - collateral decimals` decimals. The feed answers USD per WHOLE token with `feed
/// decimals`, share multiplier included, and imdUSD counts as $1, so `price = answer x 10^(36 + loan - collateral - feed)`:
/// 1e28 for an 18-decimal token, 18-decimal imdUSD and an 8-decimal feed. Value = balance x feed. The token's
/// `uiMultiplier` is read only to DETECT a change and is never multiplied in (the feed already includes it).
///
/// THE RULE (`price()`; "answer held at t" = the answer of the last round with `updatedAt <= t`; C = the MEDIAN CLOSE: the
/// median of the answers held at the SAMPLES instants SAMPLE_STEP apart that end at the last regular close, i.e. every
/// 5 min over its last 30 min, 15:30 to 16:00 (12:30 to 13:00 on an early close)):
///   1. frozen (issuer state, multiplier change)                      -> revert
///   2. latest answer <= 0, above MAX_ANSWER, undated, future-dated, or older than MAX_AGE of open-market time -> revert
///   3. calendar CLOSED, or EXTENDED and this is a regular-hours market -> revert
///   4. REGULAR: a pre-open answer in the first OPEN_GRACE             -> revert OpenGrace
///               an answer printed at or after the open while a round printed before it holds any of M's sample instants
///                 -> revert OpenGrace (the open rule: the open prices from the first in-session round + HOLD_DROP at the
///                 latest; until the first in-session round the standing answer prices from open + OPEN_GRACE)
///               M = the MEDIAN of the answers held at the DROP_SAMPLES instants DROP_STEP apart that end now (the last
///               HOLD_DROP, now included)
///               answer or M < C x (1 - DOWN)                          -> revert BelowRange (the hard band)
///               answer < C x (1 - SOFT): M >= C x (1 - SOFT) (the drop is not held) -> revert DropNotHeld, else
///                 max(M, answer)
///               M < C x (1 - SOFT) (a recovery across the line not yet held) -> revert RiseNotHeld (the recovery rule), else
///                 min(answer, M, C x (1 + UP))  (the rise rule: a rise counts only once held)
///   5. EXTENDED: the first EXTENDED_GRACE after 20:00                  -> revert
///                answer more than BOUND from C, either way            -> revert
///                else min(H, C), H = the highest answer held at any moment of the last HOLD
/// SOFT LINE (refined by the held median after a review before wave 7): with DOWN wide enough for a real
/// crash to price (DOWN per market: CRCL/MSTR 60%), one glitch round between the old line and DOWN would price and liquidate at
/// once. Below the SOFT line an answer prices only once the drop is HELD: the price is the median M of the answers held at
/// DROP_SAMPLES (5) instants DROP_STEP (75 s) apart over the last HOLD_DROP (5 min), now included, and only while M is under
/// the line. Claims:
///  - a glitch held at a minority of the instants (at most 2 of 5: one episode shorter than 2 x DROP_STEP = 150 s) never
///    prices under the line; a stray round ABOVE the line held at a minority of the instants (a crash trading around the
///    line, a review before wave 7) does not restart the hold: M stays under it;
///  - a real drop prices once it is held at a majority of the instants: a drop that stands from t prices from
///    t + 2 x DROP_STEP (at the latest t + 2 x DROP_STEP + one round when it prints between instants, and it keeps pricing
///    while it stands), wherever stray rounds sit in the other instants;
///  - DOWN stays the hard band: M below C x (1 - DOWN) reverts BelowRange, as the answer does; never 0.
/// RISES (the rise rule, after a review before wave 7): in session the price is never above M,
/// at every level above the soft line (not only above C or some higher line: a wrong high round anywhere above the honest
/// held median would otherwise price, e.g. one round during a held crash). Claims:
///  - wrong rounds held at a minority of the 5 instants (one episode shorter than 150 s) never raise the price above the
///    honest median (the median of 5 with at most 2 wrong samples lies between honest samples), whatever their value;
///  - a real rise that stands from t prices from t + 2 x DROP_STEP (+ one round when it prints between instants), as a
///    real drop does; until then the price is the lower held level (the safe side for lending);
///  - on the way down above the soft line nothing changes (the latest answer is below M: min = the answer);
///  - a recovery from a held drop: under the soft line it prices at once (max(M, answer)); the round that crosses the line
///    while M is still under it reverts RiseNotHeld (the recovery rule, a review before wave 7, C13) until the
///    recovery holds at a majority of the 5 instants (up to 2 x DROP_STEP = 150 s, + one round), then prices min(answer, M,
///    cap). Pricing M there instead would step the price DOWN to the stale crash level while the market rises and liquidate
///    an honest borrower under the market; a wrong high round during a held crash is unpriced the same way (never priced up);
///  - every in-session price now reads the rounds of the last HOLD_DROP (TooManyRounds, PhaseTooYoung, a garbage round:
///    unpriced, fail closed).
/// BORROWING SIDE (claim): the price is max(M, answer) < C x (1 - SOFT). It sits above the latest answer a only by M / a,
/// and M is at most the answer held 2 x DROP_STEP (150 s) ago in a fall that does not reverse (the median of a falling
/// series is its middle sample), so in a steady fall price / a <= a(now - 150 s) / a(now) (was a(now - 300 s) with the
/// highest held: a review before wave 7); for any path price / a < (1 - SOFT) / (1 - DOWN). That worst case exceeds Morpho's
/// incentive on CRCL/MSTR (1.625 vs LIF 1.15: a fall of over 13% inside 150 s) and SGOV (1.102 vs 1.044: over 4.2% inside
/// 150 s): there a liquidation AT the oracle price can pay more than the collateral is worth at the latest answer. Our
/// backstop never does it (keeper: skips and alerts while price > latest answer x LIF; StockLiquidator: the operator names a
/// maximum price); outside liquidators simply wait, which is their choice. The rule test (StocksConfigRules R3) requires
/// LLTV x LIF x (1 - SOFT) <= 1 - DOWN per market: a position borrowed to the LLTV at any held price is still covered by
/// its collateral, incentive included, at any answer the oracle prices. Off-session (24-hour markets) the rule is "the
/// highest held over HOLD" within BOUND of C; R3 requires HOLD >= HOLD_DROP or BOUND <= SOFT there. There min(H, C) sits
/// up to 1 / (1 - BOUND) over the latest answer for up to HOLD after a fall (a review before wave 7, W1): past LIF on SPY (1.087 vs
/// 1.074), where the backstop waits the same way (StocksConfigRules R4 lists every market in and off session). More than MAX_ROUNDS
/// rounds inside HOLD_DROP fails closed (TooManyRounds; measured feeds print at most ~8 in 5 min).
/// It NEVER returns 0 (in Morpho a zero price lets anyone seize collateral for nothing): every failure reverts, and a
/// revert makes Morpho refuse `borrow`, `liquidate` and `withdrawCollateral` with debt, while `repay`, `supply`,
/// `withdraw`, `supplyCollateral` and a debt-free `withdrawCollateral` never read the oracle.
///
/// WHY A MEDIAN. Every price is bounded against C, so C must not be one round: a single wrong round held at the close
/// (a spike or a glitch corrected seconds later) would otherwise become the anchor at once (a 24-hour market prices
/// min(H, C) = C at the close itself) and cap or floor the whole next session. With SAMPLES = 7, wrong answers held at
/// up to 3 of the 7 instants leave C between the lowest and the highest honest sample; a real move printed at or before
/// 15 min before the close and held to it (4 of 7 instants) sets C.
///
/// C ON CHAIN. `checkpoint(roundId)` (anyone) stores C: `roundId` is the round held at the FIRST sample instant (the
/// close minus CLOSE_WINDOW), the contract walks forward from it through the proxy's rounds (and phases) to the close.
/// The caller chooses nothing: the round that qualifies is unique and every later sample follows from it. Without it
/// `price()` finds C by walking the feed's rounds back to the first sample instant while that takes at most MAX_ROUNDS
/// reads inside the latest phase; past that it reverts `NoClose` (or `PhaseTooYoung`) until anyone checkpoints.
///
/// MULTIPLIER (split or dividend). Frozen from the block a change is scheduled until `sync` records it. A change of at
/// most SMALL_STEP (measured against the step base: the multiplier recorded at the last checkpoint whose close's sample
/// window began after the last recorded change, or at the last release) is released by `sync` itself. A larger one is
/// released only by `release`: an answer printed at or after the first regular open that follows `sync`, and continuous
/// with the median close stored before the change (a correct token price is continuous across a corporate action; an
/// answer built with one leg stale is off by the split ratio). The one governed input: `proposeForce` + 48 h +
/// `forceRelease`, usable only while such a freeze stands.
contract StockOracle is IOracle {
    uint256 public constant VERSION = 1;
    /// @notice Morpho's `ORACLE_PRICE_SCALE` exponent (morpho-blue ConstantsLib.sol: 1e36).
    uint256 public constant MORPHO_SCALE_DECIMALS = 36;
    /// @notice The oldest latest answer priced, in open-market time (`calendar.openTime`): the feeds' 24 h heartbeat
    /// pauses while the market is closed, so one missed heartbeat plus an hour.
    uint256 public constant MAX_AGE = 49 hours;
    /// @notice The most `getRoundData` reads one `price()` makes (plus the one `latestRoundData`).
    uint256 public constant MAX_ROUNDS = 128;
    /// @notice After 09:30 an answer printed before the open is not believed for this long; once a round prints at or after
    /// the open, no round printed before it counts (the open rule).
    uint256 public constant OPEN_GRACE = 5 minutes;
    /// @notice Unpriced for this long after the 24-hour window opens (20:00).
    uint256 public constant EXTENDED_GRACE = 15 minutes;
    uint256 public constant FORCE_DELAY = 48 hours;
    uint256 public constant FORCE_EXPIRY = 14 days;
    /// @notice The release band of a large multiplier step: this share of the step (and at most BOUND).
    uint256 public constant BAND_OF_STEP = 0.4e18;
    /// @notice C is the median of the answers held at this many instants (odd), SAMPLE_STEP apart, the last at the close.
    uint256 public constant SAMPLES = 7;
    uint256 public constant SAMPLE_STEP = 5 minutes;
    /// @notice From the first sample instant to the close (30 min).
    uint256 public constant CLOSE_WINDOW = (SAMPLES - 1) * SAMPLE_STEP;
    /// @notice In session, below the SOFT line the price is the median of the answers held at DROP_SAMPLES (odd) instants
    /// DROP_STEP apart, the last one now, spanning HOLD_DROP (the soft line / the held median).
    uint256 public constant DROP_SAMPLES = 5;
    uint256 public constant DROP_STEP = 75 seconds;
    uint256 public constant HOLD_DROP = (DROP_SAMPLES - 1) * DROP_STEP;

    uint256 internal constant BPS = 10_000;
    uint256 internal constant WAD = 1e18;
    uint8 internal constant K_CLOSED = 0;
    uint8 internal constant K_REGULAR = 1;

    address public immutable token;
    address public immutable registry;
    address public immutable loanToken;
    address public immutable feed;
    MarketCalendar2 public immutable calendar;
    /// @notice The Morpho contract that custodies the collateral: blocked by the issuer => unpriced.
    address public immutable morpho;
    /// @notice Who may start the 48 h forced release of a split freeze (nothing else).
    address public immutable governor;
    /// @notice True: priced through the 24-hour weekday window. False: regular session only.
    bool public immutable HOURS24;
    /// @notice Off-session look-back for the highest held answer, seconds (0 for a regular-hours market).
    uint256 public immutable HOLD;
    /// @notice Off-session: a latest answer further than this from C, either way, is unpriced (bps). Also caps the band of
    /// `release`.
    uint256 public immutable BOUND;
    /// @notice In session: the price is clamped at C x (1 + UP) (bps).
    uint256 public immutable UP;
    /// @notice In session: an answer below C x (1 - DOWN) is unpriced (bps).
    uint256 public immutable DOWN;
    /// @notice In session: below C x (1 - SOFT) an answer prices only once the drop is held at most of the DROP_SAMPLES
    /// instants over HOLD_DROP (bps, 0 < SOFT <= DOWN; the soft line / the held median).
    uint256 public immutable SOFT;
    /// @notice A multiplier change of at most this (1e18 = 100%) is released by `sync`.
    uint256 public immutable SMALL_STEP;
    /// @notice An answer above this (feed units) is garbage: unpriced. Also bounds the returned price at
    /// `MAX_ANSWER x SCALE`.
    uint256 public immutable MAX_ANSWER;
    /// @notice price = answer x SCALE.
    uint256 public immutable SCALE;

    /// @notice The stored median close (C) and the regular close it is for.
    uint64 public closeTime;
    uint128 public closeAnswer;
    /// @notice True from a `sync` that met a large step until `release` or `forceRelease`.
    bool public pendingRelease;
    /// @notice Counts large-step freezes (a forced release is bound to one).
    uint32 public freezeId;

    /// @notice The token's multiplier as last recorded by `sync` (at construction: the one then live).
    uint256 public seenMultiplier;
    /// @notice The step base: the multiplier at the last clean point (construction, a `checkpoint` of a close whose sample
    /// window began after the last recorded change, a release): steps are measured from it.
    uint256 public baseMultiplier;

    /// @notice The median close stored before the change that is pending release (the last checkpoint).
    uint128 public preClose;
    /// @notice The first regular open after the `sync` that recorded it: only an answer printed from then on can release.
    uint64 public releaseFrom;
    /// @notice When a proposed forced release can be executed (0: none).
    uint64 public forceEta;
    /// @notice How far from `preClose` the releasing answer may be (1e18 = 100%).
    uint64 public band;
    uint32 public forceId;
    /// @notice When `sync` last recorded a multiplier change (0: never). A checkpoint whose close window began before it
    /// keeps the step base (C may hold answers in either unit).
    uint64 public syncedAt;

    error Frozen();
    error BadAnswer();
    error BadTime();
    error Stale();
    error Closed();
    error NoClose();
    error OpenGrace();
    error EveningGrace();
    error BelowRange();
    error DropNotHeld();
    error RiseNotHeld();
    error OutOfBound();
    error TooManyRounds();
    error PhaseTooYoung();
    error BadRound();
    error BadConfig();
    error MultiplierPending();
    error NotPending();
    error TooEarly();
    error NotContinuous();
    error NotGovernor();
    error NoForce();

    event Checkpoint(uint64 indexed closeTime, uint80 roundId, uint256 answer);
    event MultiplierSeen(uint256 multiplier, uint256 stepWad, bool pending);
    event Released(uint256 answer, bool forced);
    event ForceProposed(uint64 eta, uint32 freezeId);
    event ForceCancelled();

    struct Config {
        address token; // the stock token (collateral)
        address loanToken; // imdUSD
        address feed; // its Chainlink proxy
        address calendar; // MarketCalendar2
        address morpho;
        address governor;
        bool hours24;
        uint256 hold; // seconds
        uint256 bound; // bps
        uint256 up; // bps
        uint256 down; // bps
        uint256 soft; // bps, 0 < soft <= down (the soft line)
        uint256 smallStep; // 1e18 = 100%
        uint256 maxAnswer; // feed units
    }

    constructor(Config memory c) {
        (bool okR, uint256 reg) = _word(c.token, abi.encodeWithSignature("ACCESS_CONTROLLED_REGISTRY()"));
        (bool okM, uint256 m) = _word(c.token, abi.encodeWithSignature("uiMultiplier()"));
        (bool okT, uint256 tokenDec) = _word(c.token, abi.encodeWithSignature("decimals()"));
        (bool okL, uint256 loanDec) = _word(c.loanToken, abi.encodeWithSignature("decimals()"));
        (bool okF, uint256 feedDec) = _word(c.feed, abi.encodeWithSignature("decimals()"));
        if (
            !okR || !okM || !okT || !okL || !okF || m == 0 || address(uint160(reg)).code.length == 0
                || c.calendar.code.length == 0 || c.morpho == address(0) || c.governor == address(0)
                || tokenDec + feedDec > MORPHO_SCALE_DECIMALS + loanDec || loanDec > 36
        ) revert BadConfig();
        if (
            c.bound == 0 || c.bound > 5_000 || c.up > BPS || c.down == 0 || c.down >= BPS || c.soft == 0 || c.soft > c.down
                || c.smallStep > 0.05e18
                || c.maxAnswer == 0 || c.maxAnswer > type(uint128).max || (c.hours24 ? c.hold == 0 : c.hold != 0)
                || c.hold > 7 days
        ) revert BadConfig();
        token = c.token;
        registry = address(uint160(reg));
        loanToken = c.loanToken;
        feed = c.feed;
        calendar = MarketCalendar2(c.calendar);
        morpho = c.morpho;
        governor = c.governor;
        HOURS24 = c.hours24;
        HOLD = c.hold;
        BOUND = c.bound;
        UP = c.up;
        DOWN = c.down;
        SOFT = c.soft;
        SMALL_STEP = c.smallStep;
        MAX_ANSWER = c.maxAnswer;
        SCALE = 10 ** (MORPHO_SCALE_DECIMALS + loanDec - tokenDec - feedDec);
        seenMultiplier = m;
        baseMultiplier = m;
    }

    // ---------------------------------------------------------------- the price

    /// @inheritdoc IOracle
    function price() external view returns (uint256) {
        if (frozen()) revert Frozen();
        (uint80 id, uint256 a, uint256 at) = _latest();
        if (block.timestamp - at > MAX_AGE && calendar.openTime(at, block.timestamp) > MAX_AGE) revert Stale();
        (uint8 kind, uint64 lastClose, uint64 open, uint64 extendedStart) = calendar.session(block.timestamp);
        if (kind == K_CLOSED || (kind != K_REGULAR && !HOURS24)) revert Closed();
        if (lastClose == 0) revert NoClose();
        uint256 c = closeTime == lastClose ? closeAnswer : 0;

        if (kind == K_REGULAR) {
            // a pre-session print does not price the open
            if (at < open && block.timestamp < uint256(open) + OPEN_GRACE) revert OpenGrace();
            if (c == 0) (, c) = _walk(id, a, at, block.timestamp, lastClose, true);
            if (a * BPS < c * (BPS - DOWN)) revert BelowRange();
            // M: the median of the answers held at the DROP_SAMPLES instants DROP_STEP apart ending now (the soft line / the held median / the rise rule)
            (uint256 m, uint256 oldest) = _dropMedian(id, a, at);
            // the open rule: once a round has printed at or after the open, a round printed before it never sets the price: no
            // price until every sample instant is held by an in-session round (that round + HOLD_DROP at the latest)
            if (at >= open && oldest < open) revert OpenGrace();
            if (m * BPS < c * (BPS - DOWN)) revert BelowRange();
            if (a * BPS < c * (BPS - SOFT)) {
                // the soft line / the held median: under the soft line only a drop held at most of the sample instants prices, at their
                // median (or the latest answer when higher)
                if (m * BPS >= c * (BPS - SOFT)) revert DropNotHeld();
                return (m > a ? m : a) * SCALE;
            }
            // the recovery rule: a recovery across the soft line that has not held yet (M still under it) is unpriced: pricing M here
            // would drop the price to the stale crash level in a rising market (C13)
            if (m * BPS < c * (BPS - SOFT)) revert RiseNotHeld();
            // the rise rule: a rise counts only once held: never above M (nor the latest answer, nor the cap)
            uint256 v = a < m ? a : m;
            uint256 cap = c * (BPS + UP) / BPS;
            return (v < cap ? v : cap) * SCALE;
        }

        if (block.timestamp < uint256(extendedStart) + EXTENDED_GRACE) revert EveningGrace();
        (uint256 h, uint256 cw) = _walk(id, a, at, block.timestamp - HOLD, lastClose, c == 0);
        if (c == 0) c = cw;
        if ((a > c ? a - c : c - a) * BPS > c * BOUND) revert OutOfBound();
        return (h < c ? h : c) * SCALE;
    }

    /// @notice True while the issuer or a multiplier change holds the market: the token or registry is paused, the token's
    /// oracle flag is set, Morpho is blocked, any of those reads fails, a multiplier change is scheduled or not yet recorded
    /// by `sync`, or a large step awaits `release`.
    function frozen() public view returns (bool) {
        if (pendingRelease || issuerHold()) return true;
        (bool ok, uint256 current) = _settled();
        return !ok || current != seenMultiplier;
    }

    /// @notice The issuer-state part of `frozen` (fail closed: an unreadable flag counts as set).
    function issuerHold() public view returns (bool) {
        return _flag(token, abi.encodeWithSignature("paused()")) || _flag(token, abi.encodeWithSignature("oraclePaused()"))
            || _flag(registry, abi.encodeWithSignature("paused()"))
            || _flag(registry, abi.encodeWithSignature("isBlocked(address)", morpho));
    }

    // ---------------------------------------------------------------- the close checkpoint

    /// @notice Store C, the median close of the last regular close (anyone, at any later time until the next close).
    /// `roundId` = the round held at the first sample instant (`lastClose - CLOSE_WINDOW`): `updatedAt <= ` that instant
    /// and the next round in proxy order later than it. The next round in proxy order: the following round of the same
    /// phase, unless the next phase's first round is not later (a proxy phase change), then that one. Exactly one round
    /// qualifies; the walk forward from it to the close reads at most MAX_ROUNDS rounds. Refused while frozen.
    /// @dev A sample instant is held by the round printed at or before it whose successor is printed after it; a round that
    /// holds a sample must be a valid answer (0 < answer <= MAX_ANSWER).
    function checkpoint(uint80 roundId) external {
        if (frozen()) revert Frozen();
        uint64 lastClose = calendar.lastClose(block.timestamp);
        if (lastClose == 0) revert NoClose();
        (uint80 latestId,,) = _latest();
        (bool ok, int256 answer, uint256 at) = _round(roundId);
        if (!ok || at == 0 || at > lastClose - CLOSE_WINDOW) revert BadRound();
        uint256[SAMPLES] memory v;
        uint256 j; // the next sample to fill, oldest first: instant lastClose - (SAMPLES - 1 - j) x SAMPLE_STEP
        uint256 reads;
        uint80 id = roundId;
        while (true) {
            (uint80 nid, int256 nAnswer, uint256 nAt) = _next(id, latestId);
            // `id` holds every remaining sample instant earlier than its successor (all of them if it is the latest)
            bool holds = nid == 0 || nAt > lastClose - (SAMPLES - 1 - j) * SAMPLE_STEP;
            if (holds) {
                if (answer <= 0 || uint256(answer) > MAX_ANSWER) revert BadAnswer();
                while (j < SAMPLES && (nid == 0 || nAt > lastClose - (SAMPLES - 1 - j) * SAMPLE_STEP)) {
                    v[j++] = uint256(answer);
                }
                if (j == SAMPLES) break;
            } else if (j == 0) {
                revert BadRound(); // `roundId` is not the round held at the first sample instant
            }
            if (++reads > MAX_ROUNDS) revert TooManyRounds();
            if (nAt < at) revert BadRound();
            (id, answer, at) = (nid, nAnswer, nAt);
        }
        uint256 c = _median(v);
        // a checkpoint moves the step base (a release, `_clear`, also moves it) only to a multiplier recorded before this
        // close's sample window began (C observed wholly under it): a re-checkpoint after a later sync (C unchanged) or a close
        // whose window a recorded change overlaps keeps it, so steps of at most SMALL_STEP chain against the base and a large
        // total still freezes (a review before wave 7). With no sync since the window began, seenMultiplier is the
        // multiplier in force over the whole window.
        if (syncedAt <= lastClose - CLOSE_WINDOW) baseMultiplier = seenMultiplier;
        closeTime = lastClose;
        closeAnswer = uint128(c);
        emit Checkpoint(lastClose, roundId, c);
    }

    // ---------------------------------------------------------------- the multiplier

    /// @notice Record the token's multiplier once a change has taken effect (anyone). A change of at most SMALL_STEP from
    /// the step base (`baseMultiplier`) is released here; a larger one waits for `release`.
    function sync() external {
        (bool ok, uint256 current) = _settled();
        if (!ok) revert MultiplierPending();
        if (current == seenMultiplier) return;
        seenMultiplier = current;
        syncedAt = uint64(block.timestamp);
        uint256 base = baseMultiplier;
        // rounded up; to a multiplier of 0 is a step of 100%, from one of 0 is a step with no bound (never a revert: a
        // sync that cannot run would leave the market frozen with no exit)
        uint256 step = base == 0
            ? type(uint256).max / WAD
            : ((current > base ? current - base : base - current) * WAD + base - 1) / base;
        if (!pendingRelease && step <= SMALL_STEP) {
            emit MultiplierSeen(current, step, false);
            return;
        }
        if (!pendingRelease) {
            pendingRelease = true;
            preClose = closeAnswer; // recorded under the old multiplier (checkpoints are refused while frozen)
            band = 0;
        }
        uint256 b = step * BAND_OF_STEP / WAD;
        if (b > BOUND * WAD / BPS) b = BOUND * WAD / BPS;
        if (b > band) band = uint64(b);
        releaseFrom = calendar.nextOpen(block.timestamp);
        ++freezeId; // a forced release proposed for the freeze before this change no longer applies
        emit MultiplierSeen(current, step, true);
    }

    /// @notice End a large-step freeze (anyone): the latest answer was printed at or after `releaseFrom` and is within
    /// `band` of the median close stored before the change, with nothing else holding the market.
    function release() external {
        if (!pendingRelease) revert NotPending();
        (bool ok, uint256 current) = _settled();
        if (!ok || current != seenMultiplier || issuerHold()) revert MultiplierPending();
        (, uint256 a, uint256 at) = _latest();
        if (at < releaseFrom) revert TooEarly();
        uint256 p = preClose;
        if (p == 0) revert NoClose();
        if ((a > p ? a - p : p - a) * WAD > uint256(band) * p) revert NotContinuous();
        _clear(a, false);
    }

    /// @notice Start the 48 h forced release of the freeze that stands now (governor). For a real move larger than the
    /// band, which would otherwise freeze the market for good.
    function proposeForce() external {
        if (msg.sender != governor) revert NotGovernor();
        if (!pendingRelease) revert NotPending();
        forceEta = uint64(block.timestamp + FORCE_DELAY);
        forceId = freezeId;
        emit ForceProposed(forceEta, freezeId);
    }

    function cancelForce() external {
        if (msg.sender != governor) revert NotGovernor();
        forceEta = 0;
        emit ForceCancelled();
    }

    /// @notice Execute a proposed forced release (anyone, after 48 h, while the SAME freeze stands and the multiplier has
    /// not moved again).
    function forceRelease() external {
        if (!pendingRelease) revert NotPending();
        uint256 eta = forceEta;
        if (eta == 0 || forceId != freezeId) revert NoForce();
        if (block.timestamp < eta || block.timestamp > eta + FORCE_EXPIRY) revert TooEarly();
        (bool ok, uint256 current) = _settled();
        if (!ok || current != seenMultiplier) revert MultiplierPending();
        _clear(0, true);
    }

    function _clear(uint256 answer, bool forced) private {
        pendingRelease = false;
        forceEta = 0;
        baseMultiplier = seenMultiplier;
        emit Released(answer, forced);
    }

    // ---------------------------------------------------------------- internals

    /// @dev Walk back from the latest round (`a`, printed `at`) inside its phase.
    /// h = the highest answer held at any moment of [windowStart, now]: every round printed after `windowStart` and the one
    ///     standing when the window began (without it a single dip would be the only value in the window).
    /// c = (when `needC`) the median close of `lastClose`: the median of the answers held at its SAMPLES instants.
    function _walk(uint80 id, uint256 a, uint256 at, uint256 windowStart, uint256 lastClose, bool needC)
        private
        view
        returns (uint256 h, uint256 c)
    {
        h = a;
        bool inWindow = at > windowStart;
        uint256[SAMPLES] memory v;
        // samples j - 1 .. 0 are still to fill, newest first; sample j - 1 is at lastClose - (SAMPLES - j) x SAMPLE_STEP
        uint256 j = needC ? SAMPLES : 0;
        while (j != 0 && at <= lastClose - (SAMPLES - j) * SAMPLE_STEP) v[--j] = a;
        uint256 phase = uint256(id) >> 64 << 64;
        uint256 n = uint64(id);
        uint256 reads;
        while (inWindow || j != 0) {
            if (n <= 1) revert PhaseTooYoung(); // the phase is younger than the window or the close's samples
            if (++reads > MAX_ROUNDS) {
                if (inWindow) revert TooManyRounds();
                revert NoClose();
            }
            (bool ok, int256 answer, uint256 t) = _round(uint80(phase | --n));
            if (!ok || t == 0 || t > at) revert BadRound();
            at = t;
            bool sample = j != 0 && t <= lastClose - (SAMPLES - j) * SAMPLE_STEP;
            if (inWindow || sample) {
                if (answer <= 0 || uint256(answer) > MAX_ANSWER) revert BadAnswer();
                if (inWindow) {
                    if (uint256(answer) > h) h = uint256(answer);
                    if (t <= windowStart) inWindow = false;
                }
                while (j != 0 && t <= lastClose - (SAMPLES - j) * SAMPLE_STEP) v[--j] = uint256(answer);
            }
        }
        if (needC) c = _median(v);
    }

    /// @dev The median of the answers held at the DROP_SAMPLES instants now - i x DROP_STEP (i = 0 .. DROP_SAMPLES - 1),
    /// walking back from the latest round (`a`, printed `at`) inside its phase. The answer held at an instant is that of the
    /// last round printed at or before it, so the round standing at the oldest instant is read too.
    /// Also returns when that round (the oldest one held at a sample instant) was printed.
    function _dropMedian(uint80 id, uint256 a, uint256 at) private view returns (uint256, uint256) {
        uint256[DROP_SAMPLES] memory v;
        uint256 phase = uint256(id) >> 64 << 64;
        uint256 n = uint64(id);
        uint256 reads;
        for (uint256 i; i < DROP_SAMPLES; ++i) {
            uint256 s = block.timestamp - i * DROP_STEP;
            while (at > s) {
                if (n <= 1) revert PhaseTooYoung();
                if (++reads > MAX_ROUNDS) revert TooManyRounds();
                (bool ok, int256 answer, uint256 t) = _round(uint80(phase | --n));
                if (!ok || t == 0 || t > at) revert BadRound();
                if (answer <= 0 || uint256(answer) > MAX_ANSWER) revert BadAnswer();
                (a, at) = (uint256(answer), t);
            }
            v[i] = a;
        }
        for (uint256 i = 1; i < DROP_SAMPLES; ++i) {
            uint256 x = v[i];
            uint256 k = i;
            for (; k != 0 && v[k - 1] > x; --k) {
                v[k] = v[k - 1];
            }
            v[k] = x;
        }
        return (v[DROP_SAMPLES / 2], at);
    }

    /// @dev The round after `id` in proxy order: (0, 0, 0) when `id` is the latest; else the next round of its phase, or
    /// the next phase's first round when that is not later (or the phase has no next round). A hole reverts BadRound.
    function _next(uint80 id, uint80 latestId) private view returns (uint80 nid, int256 answer, uint256 at) {
        if (id == latestId) return (0, 0, 0);
        uint256 p = uint256(id) >> 64;
        bool hasA;
        int256 aA;
        uint256 tA;
        if (uint64(id) != type(uint64).max) {
            bool okA;
            (okA, aA, tA) = _round(id + 1);
            hasA = okA && tA != 0;
        }
        if (p < uint256(latestId) >> 64) {
            uint80 b = uint80(((p + 1) << 64) | 1);
            (bool okB, int256 aB, uint256 tB) = _round(b);
            if (!okB || tB == 0) revert BadRound();
            if (!hasA || tA >= tB) return (b, aB, tB);
        }
        if (!hasA) revert BadRound();
        return (id + 1, aA, tA);
    }

    /// @dev The median of SAMPLES (odd) values.
    function _median(uint256[SAMPLES] memory v) private pure returns (uint256) {
        for (uint256 i = 1; i < SAMPLES; ++i) {
            uint256 x = v[i];
            uint256 k = i;
            for (; k != 0 && v[k - 1] > x; --k) {
                v[k] = v[k - 1];
            }
            v[k] = x;
        }
        return v[SAMPLES / 2];
    }

    /// @dev The latest round: 0 < answer <= MAX_ANSWER, 0 < updatedAt <= now.
    function _latest() private view returns (uint80 id, uint256 a, uint256 at) {
        (bool ok, bytes memory ret) = feed.staticcall(abi.encodeWithSignature("latestRoundData()"));
        if (!ok || ret.length < 160) revert BadRound();
        int256 answer;
        (id, answer,, at,) = abi.decode(ret, (uint80, int256, uint256, uint256, uint80));
        if (answer <= 0 || uint256(answer) > MAX_ANSWER) revert BadAnswer();
        if (at == 0 || at > block.timestamp) revert BadTime();
        a = uint256(answer);
    }

    /// @dev One round by id. A standard proxy answers zeros for a round its aggregator never had and reverts for a phase
    /// that does not exist: both read as (ok, 0, 0) or (!ok).
    function _round(uint80 id) private view returns (bool ok, int256 answer, uint256 at) {
        bytes memory ret;
        (ok, ret) = feed.staticcall(abi.encodeWithSignature("getRoundData(uint80)", id));
        if (!ok || ret.length < 160) return (false, 0, 0);
        (, answer,, at,) = abi.decode(ret, (uint80, int256, uint256, uint256, uint80));
    }

    /// @dev (true, m) when no change is scheduled: `uiMultiplier() == newUIMultiplier() == m`.
    function _settled() private view returns (bool, uint256) {
        (bool ok1, uint256 current) = _word(token, abi.encodeWithSignature("uiMultiplier()"));
        (bool ok2, uint256 next) = _word(token, abi.encodeWithSignature("newUIMultiplier()"));
        return (ok1 && ok2 && current == next, current);
    }

    /// @dev True unless the call succeeds and returns false.
    function _flag(address target, bytes memory data) private view returns (bool) {
        (bool ok, uint256 v) = _word(target, data);
        return !ok || v != 0;
    }

    function _word(address target, bytes memory data) private view returns (bool, uint256) {
        (bool ok, bytes memory ret) = target.staticcall(data);
        if (!ok || ret.length < 32) return (false, 0);
        return (true, abi.decode(ret, (uint256)));
    }
}
