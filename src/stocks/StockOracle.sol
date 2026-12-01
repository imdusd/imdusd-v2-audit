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
/// THE RULE (`price()`; "answer held at t" = the answer of the last round with `updatedAt <= t`; C = the answer held at the
/// last regular close):
///   1. frozen (issuer state, multiplier change)                      -> revert
///   2. latest answer <= 0, above MAX_ANSWER, undated, future-dated, or older than MAX_AGE of open-market time -> revert
///   3. calendar CLOSED, or EXTENDED and this is a regular-hours market -> revert
///   4. REGULAR: a pre-open answer in the first OPEN_GRACE             -> revert
///               answer < C x (1 - DOWN)                               -> revert
///               else min(answer, C x (1 + UP))
///   5. EXTENDED: the first EXTENDED_GRACE after 20:00                  -> revert
///                answer more than BOUND from C, either way            -> revert
///                else min(H, C), H = the highest answer held at any moment of the last HOLD
/// It NEVER returns 0 (in Morpho a zero price lets anyone seize collateral for nothing): every failure reverts, and a
/// revert makes Morpho refuse `borrow`, `liquidate` and `withdrawCollateral` with debt, while `repay`, `supply`,
/// `withdraw`, `supplyCollateral` and a debt-free `withdrawCollateral` never read the oracle.
///
/// C ON CHAIN. `checkpoint(roundId)` (anyone) stores the answer held at the last regular close: the caller chooses
/// nothing, the round that qualifies is unique. Without it `price()` finds C by walking the feed's rounds back to the
/// close while that takes at most MAX_ROUNDS reads; past that it reverts `NoClose` until anyone checkpoints.
///
/// MULTIPLIER (split or dividend). Frozen from the block a change is scheduled until `sync` records it. A change of at
/// most SMALL_STEP (measured against the multiplier at the last checkpoint) is released by `sync` itself. A larger one is
/// released only by `release`: an answer printed at or after the first regular open that follows `sync`, and continuous
/// with the close answer stored before the change (a correct token price is continuous across a corporate action; an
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
    /// @notice After 09:30 an answer printed before the open is not believed for this long.
    uint256 public constant OPEN_GRACE = 5 minutes;
    /// @notice Unpriced for this long after the 24-hour window opens (20:00).
    uint256 public constant EXTENDED_GRACE = 15 minutes;
    uint256 public constant FORCE_DELAY = 48 hours;
    uint256 public constant FORCE_EXPIRY = 14 days;
    /// @notice The release band of a large multiplier step: this share of the step (and at most BOUND).
    uint256 public constant BAND_OF_STEP = 0.4e18;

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
    /// @notice A multiplier change of at most this (1e18 = 100%) is released by `sync`.
    uint256 public immutable SMALL_STEP;
    /// @notice An answer above this (feed units) is garbage: unpriced. Also bounds the returned price at
    /// `MAX_ANSWER x SCALE`.
    uint256 public immutable MAX_ANSWER;
    /// @notice price = answer x SCALE.
    uint256 public immutable SCALE;

    /// @notice The stored close answer and the regular close it is for.
    uint64 public closeTime;
    uint128 public closeAnswer;
    /// @notice True from a `sync` that met a large step until `release` or `forceRelease`.
    bool public pendingRelease;
    /// @notice Counts large-step freezes (a forced release is bound to one).
    uint32 public freezeId;

    /// @notice The token's multiplier as last recorded by `sync` (at construction: the one then live).
    uint256 public seenMultiplier;
    /// @notice The multiplier at the last clean point (construction, `checkpoint`, a release): steps are measured from it.
    uint256 public baseMultiplier;

    /// @notice The close answer stored before the change that is pending release.
    uint128 public preClose;
    /// @notice The first regular open after the `sync` that recorded it: only an answer printed from then on can release.
    uint64 public releaseFrom;
    /// @notice When a proposed forced release can be executed (0: none).
    uint64 public forceEta;
    /// @notice How far from `preClose` the releasing answer may be (1e18 = 100%).
    uint64 public band;
    uint32 public forceId;

    error Frozen();
    error BadAnswer();
    error BadTime();
    error Stale();
    error Closed();
    error NoClose();
    error OpenGrace();
    error EveningGrace();
    error BelowRange();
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
            c.bound == 0 || c.bound > 5_000 || c.up > BPS || c.down == 0 || c.down >= BPS || c.smallStep > 0.05e18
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
            if (c == 0) (, c) = _walk(id, a, at, block.timestamp, lastClose, 0);
            if (a * BPS < c * (BPS - DOWN)) revert BelowRange();
            uint256 cap = c * (BPS + UP) / BPS;
            return (a < cap ? a : cap) * SCALE;
        }

        if (block.timestamp < uint256(extendedStart) + EXTENDED_GRACE) revert EveningGrace();
        uint256 h;
        (h, c) = _walk(id, a, at, block.timestamp - HOLD, lastClose, c);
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

    /// @notice Store the answer held at the last regular close (anyone, at any later time until the next close). Accepts
    /// only the round r with `updatedAt(r) <= lastClose` whose successor is later than the close (or that is the latest
    /// round): exactly one round qualifies. Refused while frozen.
    /// @dev A round of an older phase qualifies only if the next phase's first round is also later than the close.
    function checkpoint(uint80 roundId) external {
        if (frozen()) revert Frozen();
        uint64 lastClose = calendar.lastClose(block.timestamp);
        if (lastClose == 0) revert NoClose();
        (bool ok, int256 answer, uint256 at) = _round(roundId);
        if (!ok || at == 0 || at > lastClose) revert BadRound();
        if (answer <= 0 || uint256(answer) > MAX_ANSWER) revert BadAnswer();
        (uint80 latestId,,) = _latest();
        if (roundId != latestId) {
            (bool okN,, uint256 atN) = _round(roundId + 1);
            bool hasNext = okN && atN != 0;
            if (hasNext && atN <= lastClose) revert BadRound();
            uint256 phase = uint256(roundId) >> 64;
            if (phase < uint256(latestId) >> 64) {
                (bool okP,, uint256 atP) = _round(uint80(((phase + 1) << 64) | 1));
                if (!okP || atP <= lastClose) revert BadRound(); // atP == 0 (no such round) is refused here too
            } else if (!hasNext) {
                revert BadRound();
            }
        }
        closeTime = lastClose;
        closeAnswer = uint128(uint256(answer));
        baseMultiplier = seenMultiplier;
        emit Checkpoint(lastClose, roundId, uint256(answer));
    }

    // ---------------------------------------------------------------- the multiplier

    /// @notice Record the token's multiplier once a change has taken effect (anyone). A change of at most SMALL_STEP from
    /// the multiplier at the last checkpoint is released here; a larger one waits for `release`.
    function sync() external {
        (bool ok, uint256 current) = _settled();
        if (!ok) revert MultiplierPending();
        if (current == seenMultiplier) return;
        seenMultiplier = current;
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
    /// `band` of the close answer stored before the change, with nothing else holding the market.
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
    /// c = the answer held at `lastClose`, unless the caller already has it (c != 0).
    function _walk(uint80 id, uint256 a, uint256 at, uint256 windowStart, uint256 lastClose, uint256 c)
        private
        view
        returns (uint256 h, uint256)
    {
        h = a;
        bool inWindow = at > windowStart;
        if (c == 0 && at <= lastClose) c = a;
        uint256 phase = uint256(id) >> 64 << 64;
        uint256 n = uint64(id);
        uint256 reads;
        while (inWindow || c == 0) {
            if (n <= 1) revert PhaseTooYoung(); // the phase is younger than the window or the close
            if (++reads > MAX_ROUNDS) {
                if (inWindow) revert TooManyRounds();
                revert NoClose();
            }
            (bool ok, int256 answer, uint256 t) = _round(uint80(phase | --n));
            if (!ok || t == 0 || t > at) revert BadRound();
            at = t;
            bool isClose = c == 0 && t <= lastClose;
            if (inWindow || isClose) {
                if (answer <= 0 || uint256(answer) > MAX_ANSWER) revert BadAnswer();
                if (inWindow) {
                    if (uint256(answer) > h) h = uint256(answer);
                    if (t <= windowStart) inWindow = false;
                }
                if (isClose) c = uint256(answer);
            }
        }
        return (h, c);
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
