// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Governed} from "../Governed.sol";
import {TransientReentrancyGuard} from "../TransientReentrancyGuard.sol";
import {ImdUSD} from "../ImdUSD.sol";
import {IMinterHub} from "./IMinterHub.sol";

/// @notice The minter hub (day 1): one of imdUSD's three minters (Ledger, hub, one bridge). It mints only for a
/// SPOKE, a contract with a row here, inside that row's cap, the total cap and, for an exotic spoke, the exotic cap.
/// @dev Words. outstanding_s: imdUSD minted through spoke s and not yet burned or reported lost. bad_s: the part declared
/// lost that nobody has covered. covered_s: the part of a reported loss the pooled reserve paid (burned) and spoke s has
/// not yet paid back. used_s = outstanding_s + bad_s + covered_s (a reported loss frees no room, also once the reserve paid
/// it). mark_s: a loss the Safe suspects (it counts in `unbacked()`, up to outstanding_s + bad_s). Reserve: the imdUSD this
/// contract holds (pooled first loss).
///
/// COVERED (a review before wave 6, a governance decision). A loss the reserve pays is no longer unbacked supply (the reserve
/// burned imdUSD for it), so `unbacked()` and the core brake do not count it. It stays counted against row s: inside
/// used_s for every cap check (it frees no room), readable per row (`rows(i).covered`) and in total (`totalCovered`), and
/// in `lossOf(s)`, which every spoke with a brake reads. It falls only by (a) imdUSD paid back into the reserve for the
/// row: `repayReserve` (anyone) or the spoke's `restore` (its own value turned back into outstanding), or (b) the Safe's
/// RELEASE_COVERED (48 h, re-checked at apply). Supply identity: Σ used_s becomes Σ (used_s - covered_s).
///
/// No owner, upgrade, wirer or seal. It deploys with its totals and no rows, so it can mint nothing; every spoke arrives by
/// a 48 h operation. Every loosening waits 48 h in public in the chain's Timelock and lands only when the Safe executes it
/// (src/Governed.sol; re-validated then against the numbers in force). Every tightening (`lowerCap`, `lowerTotalCap`,
/// `lowerExoticCap`, `freeze`, `markLoss`) is instant, never reverts on a no-op and reads nothing queued: the Safe's
/// incident batch is [timelock.cancelAll(hub), the act] (the structure pass).
///
/// What a spoke can and cannot do. It can mint up to its room and burn its OWN balance against its outstanding. It cannot
/// make the hub touch any other account's imdUSD (the hub burns only `msg.sender`'s balance or its own, and pulls only the
/// caller's own approved imdUSD into the reserve), cannot raise any number, cannot take the reserve out (it can spend it only
/// by reporting a loss, which burns it and leaves the loss counted against its own row as covered), and cannot stop another
/// spoke's in-cap mint while the Safe keeps the totals over the caps (the cap rule below). `restore` turns its own reported
/// loss back into outstanding (minting back into the reserve only what the reserve burned for it): used_s never moves, so
/// no room opens. Whatever its code does or reports, the imdUSD it leaves unbacked is at most used_s.
///
/// The counters are this contract's own: nothing here reads `totalSupply()`, so a flash mint moves none of them. Every
/// counter is written before the only external calls made (the token, which has no transfer hooks).
contract MinterHub is Governed, TransientReentrancyGuard, IMinterHub {
    uint256 public constant MAX_SPOKES = 16;
    /// @notice Most rows one ADD_SPOKE proposal may carry (all or nothing).
    uint256 public constant MAX_ADD = 8;
    uint256 public constant MAX_RESERVE_SHARE = 5_000; // bps of a spoke's collected interest

    // Kinds: `class << 4 | row index` (a kind names its row; the first payload word, as everywhere).
    uint8 public constant SET_TOTAL_CAP = 0x00; //      (uint8, uint128 cap)
    uint8 public constant SET_EXOTIC_CAP = 0x01; //     (uint8, uint128 cap)
    uint8 public constant SET_RESERVE_RULE = 0x02; //   (uint8, uint128 exoticFloor, uint32 reserveMultiple)
    uint8 public constant RELEASE_RESERVE = 0x03; //    (uint8, uint256 amount), to the Treasury only
    uint8 public constant ADD_SPOKE = 0x10; //          (uint8, NewSpoke[] rows), 1 to MAX_ADD rows
    uint8 public constant SET_CAP = 0x20; //            | index: (uint8, uint128 cap), a raise
    uint8 public constant UNFREEZE = 0x30; //           | index: (uint8)
    uint8 public constant SET_RESERVE_SHARE = 0x40; //  | index: (uint8, uint16 bps)
    uint8 public constant LOWER_MARK = 0x50; //         | index: (uint8, uint128 mark)
    uint8 public constant RELEASE_COVERED = 0x60; //    | index: (uint8, uint128 amount), clamped to covered_s at apply

    struct Spoke {
        address spoke;
        bool exotic; // fixed when the row is added
        bool frozen;
        uint16 reserveShareBps;
        uint128 cap;
        uint128 outstanding;
        uint128 bad;
        uint128 mark;
        uint128 covered; // reported loss the reserve paid, not yet paid back (counts in used_s, not in unbacked)
    }

    struct NewSpoke {
        address spoke;
        uint128 cap;
        bool exotic;
        uint16 reserveShareBps;
    }

    ImdUSD public immutable token;
    address public immutable treasury;

    /// @notice The rows. Never deleted and never reordered: a spoke keeps its right to burn for good.
    Spoke[] public rows;
    /// @notice A spoke's row index + 1 (0 = not a spoke).
    mapping(address spoke => uint256) public indexOf;
    /// @notice imdUSD each row has paid into the reserve with `payReserve` (a record only; the reserve is pooled).
    mapping(uint256 index => uint256) public paidIn;

    uint128 public totalCap;
    /// @notice Σ used_s over every row.
    uint128 public totalUsed;
    uint128 public exoticCap;
    /// @notice Σ used_s over the exotic rows.
    uint128 public exoticUsed;
    /// @notice Σ bad_s.
    uint128 public totalBad;
    /// @notice Σ covered_s: reported losses the reserve paid that the spokes have not paid back (inside totalUsed).
    uint128 public totalCovered;
    /// @notice The exotic cap may be raised only as far as `exoticFloor + reserve x reserveMultiple`.
    uint128 public exoticFloor;
    uint32 public reserveMultiple;
    /// @notice Rows with a non-zero mark.
    uint8 public marks;
    /// @notice Every imdUSD that ever left the reserve (covers, RELEASE_RESERVE), gross and cumulative: the clock the
    /// low-water marks below are read against.
    uint256 public reserveOut;

    /// @dev The low-water mark of ONE queued SET_EXOTIC_CAP / RELEASE_RESERVE, keyed by its Timelock operation id (wave-6
    /// hub J0; the structure pass: this contract holds no pending slot and the Timelock hands every operation its id, so the
    /// mark belongs to exactly one queued operation). The level stored = the reserve when it was queued + `reserveOut` then.
    /// At execute its reserve legs are judged against min(level - reserveOut now, the reserve now) = the reserve that stood
    /// at ITS queue less EVERY outflow since (a cover, a release; wave-7 judge L1), so imdUSD that sits in the reserve only
    /// around the execute (a spoke minting from its own room and taking it back out as a covered loss in one transaction)
    /// backs nothing: an inflow after the queue never counts, parked or paid. An operation queued again is a new id with
    /// its own mark; the record is cleared when the operation executes (one cancelled or expired keeps a dead record).
    /// KNOWN, LIVENESS ONLY (goal audit hub F1): the mark falls by GROSS outflow and never rises, so an unfrozen spoke's
    /// `reportLoss` -> `restore` round trip (the reserve burns x, then mints x back) leaves the reserve as it was but the mark x
    /// lower, for gas; looped in one transaction it zeroes the mark and every matured RELEASE_RESERVE / SET_EXOTIC_CAP then
    /// reverts BadConfig, again after each re-queue. No imdUSD moves or is mis-minted. Netting a restore against this window's
    /// own covers would need a per-row record; the cure is the Safe's instant `freeze(row)` (a frozen row's restore mints
    /// nothing back, so each further report burns real reserve, bounded by its outstanding), then queue again. Our spokes do
    /// not loop it (StableModule.reportLoss is the Safe's; poke and the lender report only real shortfalls).
    /// CEILING BOUND (goal audit hub F2, wording): a spoke's own mint parked here before a SET_EXOTIC_CAP is queued counts in
    /// the reserve at the queue, so it lifts the exotic CEILING by at most room x `reserveMultiple` (the reserve legs count it
    /// once, bounded by the spoke's room; the cap multiplies it).
    mapping(uint256 id => uint256 level) internal _reserveMarks;

    error NotSpoke();
    error Frozen();
    error OverCap();
    error OverTotal();
    error OverExotic();
    error OverBurn();
    error BadConfig();
    error OutOfBounds();

    event SpokeAdded(uint256 indexed index, address indexed spoke, uint256 cap, bool exotic, uint256 reserveShareBps);
    event CapSet(uint256 indexed index, uint256 cap);
    event TotalCapSet(uint256 cap);
    event ExoticCapSet(uint256 cap);
    event ReserveRuleSet(uint256 exoticFloor, uint256 reserveMultiple);
    event ReserveShareSet(uint256 indexed index, uint256 bps);
    event FrozenSet(uint256 indexed index, bool frozen);
    event Minted(uint256 indexed index, address indexed to, uint256 amount);
    event Burned(uint256 indexed index, uint256 amount);
    event LossReported(uint256 indexed index, uint256 amount);
    event LossMarked(uint256 indexed index, uint256 mark);
    event Covered(uint256 indexed index, address indexed by, uint256 amount);
    event ReservePaid(uint256 indexed index, uint256 amount);
    event ReserveReleased(uint256 amount);
    event ReserveRepaid(uint256 indexed index, address indexed by, uint256 amount);
    event Restored(uint256 indexed index, uint256 fromBad, uint256 fromCovered);
    event CoveredReleased(uint256 indexed index, uint256 amount);

    /// @dev Numbers only: with no rows they mint nothing. The exotic cap starts inside the floor (the reserve
    /// is empty) and inside the total.
    constructor(
        ImdUSD token_,
        address timelock_,
        address treasury_,
        uint128 totalCap_,
        uint128 exoticCap_,
        uint128 exoticFloor_,
        uint32 reserveMultiple_
    ) Governed(timelock_) {
        if (address(token_) == address(0) || treasury_ == address(0)) revert ZeroAddress();
        if (exoticCap_ > totalCap_ || exoticCap_ > exoticFloor_) revert BadConfig();
        token = token_;
        treasury = treasury_;
        (totalCap, exoticCap, exoticFloor, reserveMultiple) = (totalCap_, exoticCap_, exoticFloor_, reserveMultiple_);
        emit TotalCapSet(totalCap_);
        emit ExoticCapSet(exoticCap_);
        emit ReserveRuleSet(exoticFloor_, reserveMultiple_);
    }

    // ---------------------------------------------------------------- spokes

    /// @inheritdoc IMinterHub
    /// @dev P1, P3: the three checks are on the hub's own counters, with no exemption for interest or anything else.
    /// P9 (wave-6 hub J1): never into the hub itself. The reserve grows only by payReserve, repayReserve, restore's
    /// mint-back or a transfer in; a mint to the hub would raise it with imdUSD nobody paid and no `paidIn` record.
    function mint(address to, uint256 amount) external nonReentrant returns (bool) {
        if (to == address(this)) revert BadConfig();
        (uint256 i, Spoke storage s) = _spoke();
        if (s.frozen) revert Frozen();
        if (_used(s) + amount > s.cap) revert OverCap();
        uint256 tu = uint256(totalUsed) + amount;
        if (tu > totalCap) revert OverTotal();
        if (s.exotic) {
            uint256 eu = uint256(exoticUsed) + amount;
            if (eu > exoticCap) revert OverExotic();
            exoticUsed = uint128(eu);
        }
        s.outstanding += uint128(amount); // fits: under the cap
        totalUsed = uint128(tu);
        emit Minted(i, to, amount);
        token.mint(to, amount);
        return true;
    }

    /// @inheritdoc IMinterHub
    /// @dev P6: no cap, freeze, loss, mark or pending proposal is read. P7: only the caller's own balance burns.
    function burn(uint256 amount) external nonReentrant returns (bool) {
        (uint256 i, Spoke storage s) = _spoke();
        if (amount > s.outstanding) revert OverBurn();
        s.outstanding -= uint128(amount);
        _less(s, amount);
        emit Burned(i, amount);
        token.burn(msg.sender, amount);
        return true;
    }

    /// @inheritdoc IMinterHub
    /// @dev P2: used_s is unchanged, so no room opens. The reserve burns against the loss at once; the rest stays as bad_s.
    function reportLoss(uint256 amount) external nonReentrant returns (uint256 moved) {
        (uint256 i, Spoke storage s) = _spoke();
        moved = amount > s.outstanding ? s.outstanding : amount;
        s.outstanding -= uint128(moved);
        s.bad += uint128(moved);
        totalBad += uint128(moved);
        emit LossReported(i, moved);
        _coverFromReserve(i, s);
    }

    /// @inheritdoc IMinterHub
    /// @dev A spoke's own claim that `amount` of its reported loss is backed again: bad_s first (no imdUSD moves: the supply
    /// it counted is backed by the spoke again), then covered_s, for which the hub mints into its OWN reserve what the reserve
    /// burned (not while the row is frozen: wave-7 judge L2). used_s and every total are unchanged, so no room opens and no
    /// cap is passed. A spoke is trusted
    /// for what backs its outstanding (P8 holds: nothing here raises used_s). StableModule uses it for a recovered leg.
    function restore(uint256 amount) external nonReentrant returns (uint256 moved) {
        (uint256 i, Spoke storage s) = _spoke();
        uint256 b = s.bad;
        uint256 fb = amount < b ? amount : b;
        uint256 c = s.covered;
        uint256 rest = amount - fb;
        uint256 fc = rest < c ? rest : c;
        // wave-7 panel 1 judge L2: a FROZEN row's restore never mints back into the reserve (only its bad goes back to
        // outstanding): the mint-back is imdUSD nobody paid, and parked in the reserve it lifted the exotic ceiling and moved a
        // non-exotic loss under the core's exotic margin past the row's room. A frozen row clears covered loss by
        // `repayReserve` or the Safe's RELEASE_COVERED.
        if (s.frozen) fc = 0;
        moved = fb + fc;
        if (moved == 0) return 0;
        (s.bad, s.covered) = (uint128(b - fb), uint128(c - fc));
        s.outstanding += uint128(moved);
        totalBad -= uint128(fb);
        totalCovered -= uint128(fc);
        emit Restored(i, fb, fc);
        if (fc != 0) token.mint(address(this), fc);
    }

    /// @inheritdoc IMinterHub
    function payReserve(uint256 amount) external nonReentrant {
        (uint256 i,) = _spoke();
        paidIn[i] += amount;
        emit ReservePaid(i, amount);
        token.transferFrom(msg.sender, address(this), amount);
    }

    // ---------------------------------------------------------------- anyone

    /// @inheritdoc IMinterHub
    function cover(uint256 index, uint256 amount) external nonReentrant returns (uint256 paid) {
        Spoke storage s = _row(index);
        paid = amount > s.bad ? s.bad : amount;
        if (paid == 0) return 0;
        _uncount(index, s, paid, msg.sender);
        token.burn(msg.sender, paid);
    }

    /// @inheritdoc IMinterHub
    function coverFromReserve(uint256 index) external nonReentrant returns (uint256 paid) {
        return _coverFromReserve(index, _row(index));
    }

    /// @inheritdoc IMinterHub
    function repayReserve(uint256 index, uint256 amount) external nonReentrant returns (uint256 paid) {
        Spoke storage s = _row(index);
        uint256 c = s.covered;
        paid = amount > c ? c : amount;
        if (paid == 0) return 0;
        _uncover(s, paid);
        emit ReserveRepaid(index, msg.sender, paid);
        token.transferFrom(msg.sender, address(this), paid);
    }

    /// @inheritdoc IMinterHub
    /// @dev Σ max(bad_s, min(mark_s, outstanding_s + bad_s)) less the reserve (covered_s excluded: the reserve paid it). One
    /// read while no mark stands.
    function unbacked() external view returns (uint256) {
        uint256 u = totalBad;
        if (marks != 0) {
            u = 0;
            uint256 n = rows.length;
            for (uint256 i; i < n; ++i) {
                Spoke storage s = rows[i];
                uint256 bad = s.bad;
                uint256 used = uint256(s.outstanding) + bad;
                uint256 m = s.mark > used ? used : s.mark;
                u += m > bad ? m : bad;
            }
        }
        uint256 r = token.balanceOf(address(this));
        return u > r ? u - r : 0;
    }

    /// @notice The part of the hub's loss on EXOTIC rows, before the reserve: Σ over them of max(bad_s, min(mark_s,
    /// outstanding_s + bad_s)) (covered_s excluded). At most `exoticUsed`, so bounded by the exotic cap the rows minted under. The core's brake ignores up to its exotic
    /// margin of it (Parameters.exoticMargin); `unbacked()` is unchanged.
    function exoticUnbacked() external view returns (uint256 u) {
        if (exoticUsed == 0) return 0; // bad stays in used until covered
        uint256 n = rows.length;
        for (uint256 i; i < n; ++i) {
            Spoke storage s = rows[i];
            if (!s.exotic) continue;
            uint256 bad = s.bad;
            uint256 used = uint256(s.outstanding) + bad;
            uint256 m = s.mark > used ? used : s.mark;
            u += m > bad ? m : bad;
        }
    }

    // ---------------------------------------------------------------- views

    function spokeCount() external view returns (uint256) {
        return rows.length;
    }

    /// @notice used_s of row `index`: outstanding + uncovered reported loss + reserve-covered loss not paid back. Readers of
    /// backing treat outstanding + bad as at risk in full; covered is loss already paid from the reserve.
    function usedOf(uint256 index) public view returns (uint256) {
        return _used(_row(index));
    }

    /// @notice The first-loss reserve: the imdUSD this contract holds.
    function reserve() public view returns (uint256) {
        return token.balanceOf(address(this));
    }

    /// @inheritdoc IMinterHub
    function room(address spoke) external view returns (uint256 r) {
        uint256 n = indexOf[spoke];
        if (n == 0) return 0;
        Spoke storage s = rows[n - 1];
        if (s.frozen) return 0;
        uint256 used = _used(s);
        r = s.cap > used ? s.cap - used : 0;
        uint256 t = totalCap > totalUsed ? totalCap - totalUsed : 0;
        if (t < r) r = t;
        if (s.exotic) {
            uint256 e = exoticCap > exoticUsed ? exoticCap - exoticUsed : 0;
            if (e < r) r = e;
        }
    }

    /// @inheritdoc IMinterHub
    function reserveShare(address spoke) external view returns (uint256) {
        uint256 n = indexOf[spoke];
        return n == 0 ? 0 : rows[n - 1].reserveShareBps;
    }

    /// @inheritdoc IMinterHub
    /// @dev `bad` here is bad_s + covered_s: everything the spoke still owes for its reported losses, so a spoke's own brake
    /// stays on after the reserve paid. `usedOf(row) - bad` is its outstanding.
    function lossOf(address spoke) external view returns (uint256 bad, uint256 mark) {
        uint256 n = indexOf[spoke];
        if (n != 0) {
            Spoke storage s = rows[n - 1];
            (bad, mark) = (uint256(s.bad) + s.covered, s.mark);
        }
    }

    // ---------------------------------------------------------------- the Safe: instant, tightening only

    /// @notice Lower a row's cap at once (to min(current, `cap`)). Stops new mints over it; burns are never blocked.
    function lowerCap(uint256 index, uint128 cap) external onlyGovernor {
        Spoke storage s = _row(index);
        if (cap < s.cap) {
            s.cap = cap;
            emit CapSet(index, cap);
        }
    }

    function lowerTotalCap(uint128 cap) external onlyGovernor {
        if (cap < totalCap) {
            totalCap = cap;
            emit TotalCapSet(cap);
        }
    }

    function lowerExoticCap(uint128 cap) external onlyGovernor {
        if (cap < exoticCap) {
            exoticCap = cap;
            emit ExoticCapSet(cap);
        }
    }

    /// @notice Stop a row's mints at once. Its cap number, its burns and its loss reports are untouched. UNFREEZE is 48 h.
    /// Drops nothing queued: the incident batch is [timelock.cancelAll(this), freeze], which withdraws a queued UNFREEZE or
    /// RELEASE_COVERED (an internal review: a release would give the row's room back and undo the freeze's intent).
    function freeze(uint256 index) external onlyGovernor {
        Spoke storage s = _row(index);
        if (!s.frozen) {
            s.frozen = true;
            emit FrozenSet(index, true);
        }
    }

    /// @notice Mark a suspected loss on a row at once (to max(current, `mark`)): `unbacked()` counts it up to used_s.
    /// Lowering a mark is LOWER_MARK, 48 h. Drops nothing queued: [timelock.cancelAll(this), markLoss] withdraws a queued
    /// LOWER_MARK or RELEASE_COVERED.
    function markLoss(uint256 index, uint128 mark) external onlyGovernor {
        Spoke storage s = _row(index);
        uint128 cur = s.mark;
        if (mark > cur) {
            if (cur == 0) ++marks;
            s.mark = mark;
            emit LossMarked(index, mark);
        }
    }

    // ---------------------------------------------------------------- the Safe: 48 h

    /// @dev Run at propose and again at apply, against the numbers then in force (P14).
    /// The cap rule (P4): Σ max(cap_s, used_s) <= totalCap and, over the exotic rows, <= exoticCap. A row whose cap was
    /// lowered under its use counts at its use, so a raise elsewhere can never be starved by that overhang.
    function _validate(bytes memory payload) internal view override {
        _check(payload, reserve());
    }

    /// @dev At execute the reserve legs (SET_EXOTIC_CAP, RELEASE_RESERVE) read the operation's low-water mark
    /// (`reserveLowOf`), not the balance of this instant (wave-6 hub J0, P5). The operation's record is cleared here (an
    /// execute that fails reverts the clearing with it).
    function _validateAtApply(uint256 id, bytes memory payload) internal override {
        uint256 r = reserve();
        uint256 low = _low(id);
        delete _reserveMarks[id];
        _check(payload, low < r ? low : r);
    }

    /// @notice The reserve the queued SET_EXOTIC_CAP / RELEASE_RESERVE of Timelock operation `id` is judged against at
    /// execute, at most: the reserve at its queue less every outflow since (0 for an id that is not a queued reserve kind of
    /// this hub, or already executed; the execute also takes the reserve now).
    function reserveLowOf(uint256 id) external view returns (uint256) {
        return _low(id);
    }

    function _low(uint256 id) private view returns (uint256) {
        uint256 level = _reserveMarks[id];
        uint256 out = reserveOut;
        return level > out ? level - out : 0;
    }

    /// @dev Queue-time hook (the Timelock's `queue`): a SET_EXOTIC_CAP or RELEASE_RESERVE starts its operation's low-water
    /// mark at the reserve now.
    function _queued(uint256 id, bytes memory payload) internal override {
        uint8 kind = abi.decode(payload, (uint8));
        if (kind == SET_EXOTIC_CAP || kind == RELEASE_RESERVE) _reserveMarks[id] = reserve() + reserveOut;
    }

    function _check(bytes memory payload, uint256 reserve_) private view {
        uint8 kind = abi.decode(payload, (uint8));
        uint256 class = kind >> 4;
        (uint256 sum, uint256 exoticSum) = _capSums();
        if (kind == SET_TOTAL_CAP) {
            (, uint128 cap) = abi.decode(payload, (uint8, uint128));
            if (sum > cap || exoticCap > cap) revert BadConfig();
        } else if (kind == SET_EXOTIC_CAP) {
            (, uint128 cap) = abi.decode(payload, (uint8, uint128));
            if (exoticSum > cap || cap > totalCap || cap > _exoticCeiling(reserve_)) revert BadConfig();
        } else if (kind == SET_RESERVE_RULE) {
            abi.decode(payload, (uint8, uint128, uint32));
        } else if (kind == RELEASE_RESERVE) {
            (, uint256 amount) = abi.decode(payload, (uint8, uint256));
            uint256 r = reserve_;
            // P11: never while a loss or a mark stands. And never so far that the exotic cap in force loses its backing rule.
            if (totalBad != 0 || marks != 0 || amount > r || exoticCap > _exoticCeiling(r - amount)) revert BadConfig();
        } else if (kind == ADD_SPOKE) {
            (, NewSpoke[] memory list) = abi.decode(payload, (uint8, NewSpoke[]));
            uint256 n = list.length;
            if (n == 0 || n > MAX_ADD || rows.length + n > MAX_SPOKES) revert BadConfig();
            address ledger = token.ledger();
            address bridge = token.bridge();
            for (uint256 i; i < n; ++i) {
                NewSpoke memory a = list[i];
                if (
                    a.spoke.code.length == 0 || indexOf[a.spoke] != 0 || a.spoke == address(token) || a.spoke == address(this)
                        || a.spoke == ledger || a.spoke == bridge || a.reserveShareBps > MAX_RESERVE_SHARE
                ) revert BadConfig();
                for (uint256 j; j < i; ++j) {
                    if (list[j].spoke == a.spoke) revert BadConfig();
                }
                sum += a.cap;
                if (a.exotic) exoticSum += a.cap;
            }
            if (sum > totalCap || exoticSum > exoticCap) revert BadConfig();
        } else if (class >= 2 && class <= 6) {
            uint256 index = kind & 15;
            if (index >= rows.length) revert OutOfBounds();
            Spoke storage s = rows[index];
            if (class == 2) {
                (, uint128 cap) = abi.decode(payload, (uint8, uint128));
                uint256 used = _used(s);
                // A raise only, of a row that may mint, and only inside the cap rule (the row's old effective cap leaves).
                if (cap <= s.cap || s.frozen || cap < used) revert BadConfig();
                uint256 was = s.cap > used ? s.cap : used;
                if (sum - was + cap > totalCap || (s.exotic && exoticSum - was + cap > exoticCap)) revert BadConfig();
            } else if (class == 3) {
                // Wave-6 hub J2: a loss the reserve paid (covered_s) is still owed (lossOf) and holds the freeze as bad_s
                // does, until repayReserve, restore or RELEASE_COVERED clears it.
                if (s.bad != 0 || s.covered != 0 || s.mark != 0) revert BadConfig();
            } else if (class == 4) {
                (, uint16 bps) = abi.decode(payload, (uint8, uint16));
                if (bps > MAX_RESERVE_SHARE) revert BadConfig();
            } else if (class == 5) {
                (, uint128 mark) = abi.decode(payload, (uint8, uint128));
                if (mark >= s.mark) revert BadConfig();
            } else {
                // RELEASE_COVERED: only while the row has covered loss; the amount is clamped at apply, so a stranger's
                // repayment in the 48 h shortens the release instead of making it fail.
                (, uint128 amount) = abi.decode(payload, (uint8, uint128));
                if (amount == 0 || s.covered == 0) revert BadConfig();
            }
        } else {
            revert BadConfig();
        }
    }

    function _apply(bytes memory payload) internal override {
        uint8 kind = abi.decode(payload, (uint8));
        uint256 class = kind >> 4;
        if (kind == SET_TOTAL_CAP) {
            (, totalCap) = abi.decode(payload, (uint8, uint128));
            emit TotalCapSet(totalCap);
        } else if (kind == SET_EXOTIC_CAP) {
            (, exoticCap) = abi.decode(payload, (uint8, uint128));
            emit ExoticCapSet(exoticCap);
        } else if (kind == SET_RESERVE_RULE) {
            (, exoticFloor, reserveMultiple) = abi.decode(payload, (uint8, uint128, uint32));
            emit ReserveRuleSet(exoticFloor, reserveMultiple);
        } else if (kind == RELEASE_RESERVE) {
            (, uint256 amount) = abi.decode(payload, (uint8, uint256));
            emit ReserveReleased(amount);
            token.transfer(treasury, amount);
            _fell(amount);
        } else if (kind == ADD_SPOKE) {
            (, NewSpoke[] memory list) = abi.decode(payload, (uint8, NewSpoke[]));
            for (uint256 i; i < list.length; ++i) {
                NewSpoke memory a = list[i];
                rows.push(Spoke(a.spoke, a.exotic, false, a.reserveShareBps, a.cap, 0, 0, 0, 0));
                indexOf[a.spoke] = rows.length;
                emit SpokeAdded(rows.length - 1, a.spoke, a.cap, a.exotic, a.reserveShareBps);
            }
        } else {
            uint256 index = kind & 15;
            Spoke storage s = rows[index];
            if (class == 2) {
                (, s.cap) = abi.decode(payload, (uint8, uint128));
                emit CapSet(index, s.cap);
            } else if (class == 3) {
                s.frozen = false;
                emit FrozenSet(index, false);
            } else if (class == 4) {
                (, s.reserveShareBps) = abi.decode(payload, (uint8, uint16));
                emit ReserveShareSet(index, s.reserveShareBps);
            } else if (class == 5) {
                (, uint128 mark) = abi.decode(payload, (uint8, uint128));
                s.mark = mark;
                if (mark == 0) --marks;
                emit LossMarked(index, mark);
            } else {
                (, uint256 amount) = abi.decode(payload, (uint8, uint128));
                uint256 c = s.covered;
                if (amount > c) amount = c;
                _uncover(s, amount);
                emit CoveredReleased(index, amount);
            }
        }
    }

    // ---------------------------------------------------------------- internals

    function _spoke() private view returns (uint256 i, Spoke storage s) {
        uint256 n = indexOf[msg.sender];
        if (n == 0) revert NotSpoke();
        i = n - 1;
        s = rows[i];
    }

    function _row(uint256 index) private view returns (Spoke storage) {
        if (index >= rows.length) revert OutOfBounds();
        return rows[index];
    }

    function _used(Spoke storage s) private view returns (uint256) {
        return uint256(s.outstanding) + s.bad + s.covered;
    }

    /// @dev `amount` of row `s`'s covered loss is paid back or released: its use is gone.
    function _uncover(Spoke storage s, uint256 amount) private {
        s.covered -= uint128(amount);
        totalCovered -= uint128(amount);
        _less(s, amount);
    }

    /// @dev `amount` of row `s`'s use is gone (burned or covered): the running sums follow.
    function _less(Spoke storage s, uint256 amount) private {
        totalUsed -= uint128(amount);
        if (s.exotic) exoticUsed -= uint128(amount);
    }

    /// @dev `paid` of row `index`'s bad was covered by `by`'s imdUSD; the caller burns that imdUSD right after.
    function _uncount(uint256 index, Spoke storage s, uint256 paid, address by) private {
        s.bad -= uint128(paid);
        totalBad -= uint128(paid);
        _less(s, paid);
        emit Covered(index, by, paid);
    }

    /// @dev `paid` of row `index`'s bad is paid by the reserve (burned right after): it leaves bad_s and `unbacked()`, and
    /// stays in used_s as covered_s (it frees no room until paid back or released).
    function _toCovered(uint256 index, Spoke storage s, uint256 paid) private {
        s.bad -= uint128(paid);
        s.covered += uint128(paid);
        totalBad -= uint128(paid);
        totalCovered += uint128(paid);
        emit Covered(index, address(this), paid);
    }

    /// @dev THE RESERVE HAS AN ORDER (a review before wave 6): non-exotic rows first. The pooled reserve is netted once in
    /// `unbacked()` while the core's exotic margin forgives the gross exotic loss, so if anyone could choose the row the
    /// reserve burns against, a stranger chose whether the core brake reads on or off. Covering an exotic row therefore
    /// first covers every non-exotic row's bad, and leaves alone what a non-exotic mark still claims; only the reserve
    /// beyond that reaches the exotic row. With this order `max(0, unbacked() - min(margin, exoticUnbacked()))` reads the
    /// same before and after any reserve cover by a stranger.
    /// KNOWN (a review before wave 7; inside the spoke trust model): an EXOTIC spoke that pays its own fresh mint into
    /// the reserve and then reports it as its own loss turns a non-exotic row's bad into covered and leaves an exotic bad the
    /// margin forgives, so the core brake reads up to min(exoticMargin, that spoke's room + its covered_s) less, for good
    /// (wave-7 panel 1 judge L2: `restore` mints covered_s back into the reserve with no room; once the Safe FREEZES the row
    /// restore mints nothing back and the bound is 0). Our spokes never do it (FramingR1HubBrake.t.sol pins it).
    /// KNOWN: while a Safe mark stands on a row (above its bad or not), covering that bad spends reserve while the mark still
    /// claims up to outstanding + bad (a mark falls only by LOWER_MARK, 48 h), so the braked amount can rise, by at most the
    /// reserve burned: never a loosening.
    function _coverFromReserve(uint256 index, Spoke storage s) private returns (uint256 paid) {
        uint256 r = token.balanceOf(address(this));
        if (r == 0) return 0;
        uint256 burned;
        if (s.exotic) {
            uint256 held;
            uint256 n = rows.length;
            for (uint256 i; i < n; ++i) {
                Spoke storage o = rows[i];
                if (o.exotic) continue;
                uint256 bad = o.bad;
                if (bad != 0 && r != 0) {
                    uint256 p = r > bad ? bad : r;
                    _toCovered(i, o, p);
                    (r, burned, bad) = (r - p, burned + p, bad - p);
                }
                uint256 used = uint256(o.outstanding) + bad;
                uint256 m = o.mark > used ? used : o.mark;
                held += m > bad ? m : bad;
            }
            r = r > held ? r - held : 0;
        }
        paid = r > s.bad ? s.bad : r;
        if (paid != 0) _toCovered(index, s, paid);
        if (burned + paid != 0) {
            token.burn(address(this), burned + paid);
            _fell(burned + paid);
        }
    }

    /// @dev The reserve fell by `out`: every queued reserve operation's low-water mark falls BY it (J0; wave-7 panel 1 judge
    /// L1: down TO the balance left the mark standing when imdUSD nobody paid, a spoke's mint parked for one transaction, held
    /// the balance up through the outflow, so another queued reserve kind landed on reserve that had already left).
    function _fell(uint256 out) private {
        reserveOut += out;
    }

    /// @dev Σ max(cap_s, used_s) over every row, and over the exotic rows.
    function _capSums() private view returns (uint256 sum, uint256 exoticSum) {
        uint256 n = rows.length;
        for (uint256 i; i < n; ++i) {
            Spoke storage s = rows[i];
            uint256 used = _used(s);
            uint256 c = s.cap > used ? s.cap : used;
            sum += c;
            if (s.exotic) exoticSum += c;
        }
    }

    function _exoticCeiling(uint256 reserve_) private view returns (uint256) {
        return exoticFloor + reserve_ * reserveMultiple;
    }
}
