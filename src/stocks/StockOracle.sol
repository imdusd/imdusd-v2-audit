// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IOracle} from "../vendor/morpho/IOracle.sol";
import {MarketCalendar2} from "./MarketCalendar2.sol";

/// @dev The chain's sequencer-outage grace (src/Pulse.sol).
interface IPulseGrace {
    function inGrace() external view returns (bool);
}

/// @notice The price of one Robinhood stock token in imdUSD for ONE Morpho market on Robinhood Chain (design S,
/// the design report). No owner, no upgrade: every parameter,
/// the feed and the calendar address are immutable.
///
/// SCALE. Morpho's `IOracle.price()` is the price of 1 raw unit of collateral in raw units of the loan token, scaled by
/// 1e36 (`ORACLE_PRICE_SCALE` in morpho-blue `ConstantsLib.sol`, used as `collateral x price / 1e36` in `_isHealthy`), so
/// it carries `36 + loan decimals - collateral decimals` decimals. The feed answers USD per WHOLE token with `feed
/// decimals`, share multiplier included, and imdUSD counts as $1, so `price = answer x 10^(36 + loan - collateral - feed)`:
/// 1e28 for an 18-decimal token, 18-decimal imdUSD and an 8-decimal feed. Value = balance x feed. The token's
/// `uiMultiplier` is read only to DETECT a change and is never multiplied in (the feed already includes it).
///
/// THE RULE (`price()`; the latest round = (id, a0, t0), the round before it in the same proxy phase = (a1, t1)):
///   1. frozen (issuer state, multiplier change)                                   -> revert Frozen
///      the chain's Pulse reads a sequencer grace (`pulse` set: Robinhood Chain)    -> revert Grace
///   2. a0 < MIN_ANSWER, a0 > MAX_ANSWER (a0 <= 0 included)                         -> revert BadAnswer
///      t0 = 0 or t0 > now                                                         -> revert BadTime
///      more than MAX_AGE of open-market time since t0                             -> revert Stale
///   3. the calendar is not in a REGULAR session (09:30 to 16:00, 13:00 early)       -> revert Closed
///   4. the latest round is the first of its proxy phase (uint64(id) <= 1)         -> revert NoPrevious
///      round id - 1 unreadable, undated or dated after t0                         -> revert BadRound
///      a1 < MIN_ANSWER or a1 > MAX_ANSWER                                         -> revert BadAnswer
///   5. t0 <= the latest multiplier change (max of the token's `effectiveAt`, `syncedAt` and `heldAt`: no round since it),
///      or SESSION_ROUNDS, t1 < today's regular open and less than SESSION_WAIT since it (the session has not printed two
///      rounds yet)                                                                -> revert NotYet
///   6. |a0 - a1| > a1 x JUMP                                                      -> revert Jump
///   7. price = min(a0, a1) x SCALE
/// CLAIMS (the audit's F1-F8, corrected by later reviews; F7 is the answer floor, F8 the sequencer grace).
/// "A round" is one the feed prints: on a 0.5% deviation or the 24 h heartbeat,
/// both in open-market time.
///  - F1 one wrong LOW round within JUMP of the round before it prices until the SECOND round after it (min keeps it through
///    the corrective round; the next needs another 0.5% move or the heartbeat: on SPY, AAPL, SGOV up to about a trading day).
///    One further than JUMP is refused but can price as the PREVIOUS round once the next lands within JUMP (100, 94, 98 -> 94).
///    The price is never below the adjacent honest round x (1 - JUMP): a borrower within JUMP of the line can be liquidated
///    wrongly. The lender loses nothing on one HEALTHY at the honest round; one past LLTV yet solvent there (after a gap, a
///    Jump wait, a Pulse grace) leaves Morpho bad debt (LLTV 62.5%: 122 on 7,267 of collateral; LIQUIDATION AT ... below).
///  - F2 never above the latest answer, and never above the round before it: a single wrong HIGH round never prices; raising
///    the price needs two consecutive wrong rounds within JUMP of each other.
///  - F3 on a market with SESSION_ROUNDS off, a LOWER pre-market print within JUMP of the round before it can set the opening
///    price (a higher one is capped by min); with it on, nothing prices in the first SESSION_WAIT (30 min) of a session until
///    two rounds of the session exist. After SESSION_WAIT the off rule applies (goal audit SOS-1): a feed that prints on a 0.5%
///    move and has not printed twice in 30 min of the regular session has its latest round within 0.5% of the market, so a
///    pre-market or older round can then price, within JUMP and never above the latest answer (F1's lender-safe class).
///  - F4 nothing prices outside the regular session: a gap waits for the open. A REAL move past JUMP printed in one round is
///    unpriced until the feed prints a round within JUMP of it (another 0.5% move or the heartbeat): on a flat tape after the
///    move, liquidations wait up to the 24 h heartbeat of open-market time (on a SESSION_ROUNDS market up to SESSION_WAIT of
///    the session the heartbeat round lands in, or the next one's, longer).
///  - F5 a dead feed, a proxy phase change (its first round), any issuer action or an answer outside [MIN_ANSWER, MAX_ANSWER]
///    is unpriced (fails closed).
///  - F6 at a fast open the price is the lower of the last two rounds: up to one round under the market.
///  - F7 there is no bound against an older level: two consecutive rounds within JUMP of each other price ANY level from
///    MIN_ANSWER to MAX_ANSWER (a scale change downward, a persistent wrong low; the feeds changed scale once inside a phase,
///    upward, on 2026-06-23). MIN_ANSWER (a tenth of the level at deploy) is the floor: a fall below it, a real 90% fall
///    included, fails closed as a dead feed. Between MIN_ANSWER and a wrong low, borrowers are liquidated and the lender can
///    book its supply as bad debt, bounded by the market's cap and the lender's hub row; the keeper's reference-price page
///    alerts on an answer far from a second source.
///  - F8 nothing prices while the chain's Pulse reads a sequencer grace (`pulse` set; zero where there is none): after a halt,
///    answers that landed late but read fresh, and the pre-halt answer, wait out the grace as the core does.
/// LIQUIDATION AT THE ORACLE PRICE. The price is min(a0, a1), never above the latest answer, so a liquidation at it never pays
/// more than the collateral is worth at that answer. A borrower at the LLTV under ONE wrong-low round (F1) is liquidated
/// against collateral worth at most 1 / (1 - JUMP) x the price; the config rule (StocksConfigRules R1b, and MorphoLender's
/// APPROVE) requires LLTV x LIF / (1 - JUMP) < 1 per market, so even then Morpho's incentive is paid from collateral and no
/// bad debt follows (not for one already past LLTV at the honest round: F1). Two wrong rounds (F7) are not bounded by it.
/// It NEVER returns 0 (in Morpho a zero price lets anyone seize collateral for nothing): every failure reverts, and a
/// revert makes Morpho refuse `borrow`, `liquidate` and `withdrawCollateral` with debt, while `repay`, `supply`,
/// `withdraw`, `supplyCollateral` and a debt-free `withdrawCollateral` never read the oracle.
///
/// MULTIPLIER (split or dividend). Frozen from the block a change is scheduled (the token reads two multipliers, or an
/// `effectiveAt` still to come) until `sync` records it. A change of at
/// most SMALL_STEP measured against the step base is released by `sync` itself. The step base is the multiplier recorded
/// before the last change while that change is younger than STEP_SETTLE of open-market time, else the last recorded
/// multiplier: quick small steps add up against the base and a large total still freezes. A larger step stays frozen until
/// the Safe's forced release: `proposeForce` (governor) + 48 h + `forceRelease` (governor; wave 8b M1: the Safe's incident batch
/// then needs no `cancelForce`, and no stranger re-prices a market the Safe refused), usable only while that freeze stands. THE PRICE NEVER USES A ROUND OLDER THAN THE LAST RECORDED CHANGE AS ITS LATEST (goal audit SMF-1): after any
/// recorded change (released or forced) nothing prices until the feed prints a round after `syncedAt` (NotYet), so the latest
/// answer is printed under the current multiplier and the price, min(a0, a1) <= a0, is never above the token's value at it,
/// however many steps a stalled feed sits through (it is unpriced instead: the base moving on time alone no longer matters to
/// the price, only to which changes need the Safe). The round before it may predate the change: it can only lower the price,
/// within JUMP (F1's class). Cost: after a change the market waits for the feed's next round (a 0.5% move or the 24 h
/// heartbeat). Residual: a round the DON prints after `sync` still in the old unit (its own lag) is trusted.
/// UNRECORDED CHANGES (goal audit 2 SO-1): a change that takes effect and is undone (A -> B -> A) before
/// any `sync` can record it (while the return is scheduled the token is unsettled) leaves `seenMultiplier` at A, so the
/// rounds the DON printed in B units would price after the return. So the price never uses a latest round printed at or
/// before the LATEST change the chain shows, recorded or not: the token's `effectiveAt()` (Robinhood's stock token, read on
/// 4663: `updateMultiplier(m, at)` needs at >= now and overwrites a change still pending, `updateMultiplier(m)` sets
/// at = now, so `effectiveAt` never moves back and is the time of the latest change once it has passed), `syncedAt`, and
/// `heldAt`: `sync` called while a change is pending records the time instead of reverting (the keeper syncs every pass
/// while frozen). An unreadable `effectiveAt` FAILS CLOSED (wave 8b L2: read as 0 it let B-unit rounds price after an
/// unsynced A -> B -> A): the market reads frozen and `sync` only records `heldAt` until the getter answers again.
/// `sync` never reverts on a readable settled multiplier (goal audit SMF-2: the step saturates instead of overflowing), so a
/// freeze always reaches `pendingRelease` and the Safe's forced release.
contract StockOracle is IOracle {
    /// @notice 2 = design S (min of the last two rounds, regular session only). MorphoLender approves only this version.
    uint256 public constant VERSION = 2;
    /// @notice Morpho's `ORACLE_PRICE_SCALE` exponent (morpho-blue ConstantsLib.sol: 1e36).
    uint256 public constant MORPHO_SCALE_DECIMALS = 36;
    /// @notice The oldest latest answer priced, in open-market time (`calendar.openTime`): the feeds' 24 h heartbeat
    /// pauses while the market is closed, so one missed heartbeat plus an hour.
    uint256 public constant MAX_AGE = 49 hours;
    /// @notice Open-market time after a recorded multiplier change before the next change is measured from it.
    uint256 public constant STEP_SETTLE = 24 hours;
    uint256 public constant FORCE_DELAY = 48 hours;
    uint256 public constant FORCE_EXPIRY = 14 days;
    /// @notice The widest JUMP the constructor accepts (bps).
    uint256 public constant MAX_JUMP = 2_000;
    /// @notice On a SESSION_ROUNDS market, how long into the regular session two rounds of the session are required (goal
    /// audit SOS-1: after it the market prices by the SESSION_ROUNDS-off rule, so a quiet tape is bounded by the heartbeat).
    uint256 public constant SESSION_WAIT = 30 minutes;

    uint256 internal constant BPS = 10_000;
    uint256 internal constant WAD = 1e18;
    uint8 internal constant K_REGULAR = 1;

    address public immutable token;
    address public immutable registry;
    address public immutable loanToken;
    address public immutable feed;
    MarketCalendar2 public immutable calendar;
    /// @notice The Morpho contract that custodies the collateral: blocked by the issuer => unpriced.
    address public immutable morpho;
    /// @notice Who may start the 48 h forced release of a large-step freeze (nothing else).
    address public immutable governor;
    /// @notice True: both rounds must be printed in this regular session (feeds that print often in session).
    bool public immutable SESSION_ROUNDS;
    /// @notice The largest move between the last two rounds that prices (bps).
    uint256 public immutable JUMP;
    /// @notice A multiplier change of at most this (1e18 = 100%) is released by `sync`.
    uint256 public immutable SMALL_STEP;
    /// @notice An answer above this (feed units) is garbage: unpriced. Also bounds the returned price at
    /// `MAX_ANSWER x SCALE`.
    uint256 public immutable MAX_ANSWER;
    /// @notice An answer below this (feed units) is unpriced, as a dead feed (F7; the answer floor: a tenth of the level at
    /// deploy). Also bounds the returned price at `MIN_ANSWER x SCALE` from below.
    uint256 public immutable MIN_ANSWER;
    /// @notice The chain's sequencer-outage grace (F8; the sequencer grace). Zero where the chain has none.
    IPulseGrace public immutable pulse;
    /// @notice price = answer x SCALE.
    uint256 public immutable SCALE;

    /// @notice True from a `sync` that met a large step until `forceRelease`.
    bool public pendingRelease;
    /// @notice Counts large-step freezes (a forced release is bound to one).
    uint32 public freezeId;
    uint32 public forceId;
    /// @notice When a proposed forced release can be executed (0: none).
    uint64 public forceEta;
    /// @notice When `sync` last recorded a multiplier change (0: never). `price` needs a latest round printed after it.
    uint64 public syncedAt;
    /// @notice When `sync` last saw a change pending (0: never; SO-1). `price` needs a latest round printed after it.
    uint64 public heldAt;
    /// @notice The token's multiplier as last recorded by `sync` (at construction: the one then live).
    uint256 public seenMultiplier;
    /// @notice The step base (see MULTIPLIER).
    uint256 public baseMultiplier;

    error Frozen();
    error BadAnswer();
    error BadTime();
    error Stale();
    error Closed();
    error NoPrevious();
    error NotYet();
    error Jump();
    error BadRound();
    error BadConfig();
    error MultiplierPending();
    error NotPending();
    error TooEarly();
    error NotGovernor();
    error NoForce();
    error Grace();

    event MultiplierSeen(uint256 multiplier, uint256 stepWad, bool pending);
    event Released();
    event ForceProposed(uint64 eta, uint32 freezeId);
    event ForceCancelled();

    struct Config {
        address token; // the stock token (collateral)
        address loanToken; // imdUSD
        address feed; // its Chainlink proxy
        address calendar; // MarketCalendar2
        address morpho;
        address governor;
        bool sessionRounds;
        uint256 jump; // bps, 0 < jump <= MAX_JUMP
        uint256 smallStep; // 1e18 = 100%
        uint256 maxAnswer; // feed units
        uint256 minAnswer; // feed units, 0 < minAnswer < maxAnswer
        address pulse; // the chain's Pulse, or zero
    }

    constructor(Config memory c) {
        (bool okR, uint256 reg) = _word(c.token, abi.encodeWithSignature("ACCESS_CONTROLLED_REGISTRY()"));
        (bool okM, uint256 m) = _word(c.token, abi.encodeWithSignature("uiMultiplier()"));
        (bool okT, uint256 tokenDec) = _word(c.token, abi.encodeWithSignature("decimals()"));
        (bool okE,) = _word(c.token, abi.encodeWithSignature("effectiveAt()")); // wave 8b L2: read fail-closed
        (bool okL, uint256 loanDec) = _word(c.loanToken, abi.encodeWithSignature("decimals()"));
        (bool okF, uint256 feedDec) = _word(c.feed, abi.encodeWithSignature("decimals()"));
        if (
            !okR || !okM || !okT || !okE || !okL || !okF || m == 0 || address(uint160(reg)).code.length == 0
                || c.calendar.code.length == 0 || c.morpho == address(0) || c.governor == address(0)
                || tokenDec + feedDec > MORPHO_SCALE_DECIMALS + loanDec || loanDec > 36
        ) revert BadConfig();
        if (
            c.jump == 0 || c.jump > MAX_JUMP || c.smallStep > 0.05e18 || c.minAnswer == 0 || c.minAnswer >= c.maxAnswer
                || c.maxAnswer > type(uint128).max || (c.pulse != address(0) && c.pulse.code.length == 0)
        ) revert BadConfig();
        token = c.token;
        registry = address(uint160(reg));
        loanToken = c.loanToken;
        feed = c.feed;
        calendar = MarketCalendar2(c.calendar);
        morpho = c.morpho;
        governor = c.governor;
        SESSION_ROUNDS = c.sessionRounds;
        JUMP = c.jump;
        SMALL_STEP = c.smallStep;
        MAX_ANSWER = c.maxAnswer;
        MIN_ANSWER = c.minAnswer;
        pulse = IPulseGrace(c.pulse);
        SCALE = 10 ** (MORPHO_SCALE_DECIMALS + loanDec - tokenDec - feedDec);
        seenMultiplier = m;
        baseMultiplier = m;
    }

    // ---------------------------------------------------------------- the price

    /// @inheritdoc IOracle
    function price() external view returns (uint256) {
        (bool f, uint256 last) = _hold();
        if (f) revert Frozen();
        if (address(pulse) != address(0) && pulse.inGrace()) revert Grace();
        (uint80 id, uint256 a0, uint256 t0) = _latest();
        if (block.timestamp - t0 > MAX_AGE && calendar.openTime(t0, block.timestamp) > MAX_AGE) revert Stale();
        (uint8 kind,, uint64 open,) = calendar.session(block.timestamp);
        if (kind != K_REGULAR) revert Closed();
        if (uint64(id) <= 1) revert NoPrevious();
        (bool ok, int256 ans1, uint256 t1) = _round(id - 1);
        if (!ok || t1 == 0 || t1 > t0) revert BadRound();
        if (ans1 <= 0 || uint256(ans1) < MIN_ANSWER || uint256(ans1) > MAX_ANSWER) revert BadAnswer();
        uint256 a1 = uint256(ans1);
        if (syncedAt > last) last = syncedAt;
        if (heldAt > last) last = heldAt;
        if (t0 <= last || (SESSION_ROUNDS && t1 < open && block.timestamp < open + SESSION_WAIT)) revert NotYet();
        if ((a0 > a1 ? a0 - a1 : a1 - a0) * BPS > a1 * JUMP) revert Jump();
        return (a0 < a1 ? a0 : a1) * SCALE;
    }

    /// @notice True while the issuer or a multiplier change holds the market: the token or registry is paused, the token's
    /// oracle flag is set, Morpho is blocked, any of those reads fails, a multiplier change is scheduled or not yet recorded
    /// by `sync`, or a large step awaits the forced release.
    function frozen() public view returns (bool f) {
        (f,) = _hold();
    }

    /// @notice The issuer-state part of `frozen` (fail closed: an unreadable flag counts as set).
    function issuerHold() public view returns (bool) {
        return _flag(token, abi.encodeWithSignature("paused()")) || _flag(token, abi.encodeWithSignature("oraclePaused()"))
            || _flag(registry, abi.encodeWithSignature("paused()"))
            || _flag(registry, abi.encodeWithSignature("isBlocked(address)", morpho));
    }

    // ---------------------------------------------------------------- the multiplier

    /// @notice Record the token's multiplier once a change has taken effect (anyone). A change of at most SMALL_STEP from
    /// the step base is released here; a larger one freezes the market until the forced release. While a change is pending
    /// it records the time in `heldAt` and never reverts (SO-1: a return scheduled while the change is live must not keep
    /// the change unrecorded).
    function sync() external {
        (bool ok, uint256 current, uint256 at) = _settled();
        if (!ok) {
            heldAt = uint64(block.timestamp);
            return;
        }
        if (current == seenMultiplier) return;
        // the last recorded change has settled: the next step is measured from it (never while a freeze stands: the base
        // stays the multiplier before the large step until the release). Wave 8b L4: measured up to THIS change taking effect
        // (`effectiveAt`), not up to this call, so a late sync cannot turn two quick steps into two settled ones.
        if (!pendingRelease && calendar.openTime(syncedAt, at > syncedAt ? at : syncedAt) >= STEP_SETTLE) {
            baseMultiplier = seenMultiplier;
        }
        seenMultiplier = current;
        syncedAt = uint64(block.timestamp);
        uint256 base = baseMultiplier;
        // rounded up; to a multiplier of 0 is a step of 100%, from one of 0 is a step with no bound, and one too large to
        // compute saturates (never a revert: a sync that cannot run would leave the market frozen with no exit; SMF-2)
        // goal audit 2 SO-3: the bound is on the ratio (diff / base), never on diff x WAD, so a small step at a large base
        // is measured, not saturated
        uint256 diff = current > base ? current - base : base - current;
        uint256 step = type(uint256).max / WAD;
        if (base != 0 && diff / base < step) step = Math.mulDiv(diff, WAD, base, Math.Rounding.Ceil);
        if (!pendingRelease && step <= SMALL_STEP) {
            emit MultiplierSeen(current, step, false);
            return;
        }
        pendingRelease = true;
        ++freezeId; // a forced release proposed for the freeze before this change no longer applies
        emit MultiplierSeen(current, step, true);
    }

    /// @notice Start the 48 h forced release of freeze `id` (governor). Wave 8b L1: the call names the freeze the signers
    /// reviewed, so a signed proposal landed after the multiplier moved again (a newer freeze) reverts `NoForce`.
    function proposeForce(uint32 id) external {
        if (msg.sender != governor) revert NotGovernor();
        if (!pendingRelease) revert NotPending();
        if (id != freezeId) revert NoForce();
        forceEta = uint64(block.timestamp + FORCE_DELAY);
        forceId = freezeId;
        emit ForceProposed(forceEta, freezeId);
    }

    function cancelForce() external {
        if (msg.sender != governor) revert NotGovernor();
        forceEta = 0;
        emit ForceCancelled();
    }

    /// @notice Execute a proposed forced release (governor, after 48 h and within FORCE_EXPIRY, while the SAME freeze stands
    /// and the multiplier has not moved again). Governor-only (wave 8b M1): like every Timelock execute, only the Safe lands it.
    /// Wave 8b L1: it names the freeze `id` it releases (`NoForce` unless that freeze still stands).
    function forceRelease(uint32 id) external {
        if (msg.sender != governor) revert NotGovernor();
        if (!pendingRelease) revert NotPending();
        uint256 eta = forceEta;
        if (eta == 0 || forceId != freezeId || id != freezeId) revert NoForce();
        if (block.timestamp < eta || block.timestamp > eta + FORCE_EXPIRY) revert TooEarly();
        (bool ok, uint256 current,) = _settled();
        if (!ok || current != seenMultiplier) revert MultiplierPending();
        pendingRelease = false;
        forceEta = 0;
        baseMultiplier = current;
        emit Released();
    }

    // ---------------------------------------------------------------- internals

    /// @dev The latest round: MIN_ANSWER <= answer <= MAX_ANSWER, 0 < updatedAt <= now.
    function _latest() private view returns (uint80 id, uint256 a, uint256 at) {
        (bool ok, bytes memory ret) = feed.staticcall(abi.encodeWithSignature("latestRoundData()"));
        if (!ok || ret.length < 160) revert BadRound();
        int256 answer;
        (id, answer,, at,) = abi.decode(ret, (uint80, int256, uint256, uint256, uint80));
        if (answer <= 0 || uint256(answer) < MIN_ANSWER || uint256(answer) > MAX_ANSWER) revert BadAnswer();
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

    /// @dev (frozen, the token's latest change time): see `frozen` and THE RULE 5.
    function _hold() private view returns (bool, uint256) {
        (bool ok, uint256 current, uint256 at) = _settled();
        return (pendingRelease || issuerHold() || !ok || current != seenMultiplier, at);
    }

    /// @dev (true, m, at) when no change is scheduled: `uiMultiplier() == newUIMultiplier() == m` and `effectiveAt() = at`
    /// has passed. An unreadable `effectiveAt` is unsettled (wave 8b L2: fail closed, like every other issuer read).
    function _settled() private view returns (bool, uint256, uint256) {
        (bool ok1, uint256 current) = _word(token, abi.encodeWithSignature("uiMultiplier()"));
        (bool ok2, uint256 next) = _word(token, abi.encodeWithSignature("newUIMultiplier()"));
        (bool ok3, uint256 at) = _word(token, abi.encodeWithSignature("effectiveAt()"));
        return (ok1 && ok2 && ok3 && current == next && at <= block.timestamp, current, at);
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
