// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {GovernedByKind} from "../GovernedByKind.sol";
import {TransientReentrancyGuard} from "../TransientReentrancyGuard.sol";
import {ImdUSD} from "../ImdUSD.sol";
import {IMinterHub} from "./IMinterHub.sol";

/// @notice The minter hub (day 1): one of imdUSD's three minters (Ledger, hub, one bridge). It mints only for a
/// SPOKE, a contract with a row here, inside that row's cap, the total cap and, for an exotic spoke, the exotic cap.
/// @dev Words. outstanding_s: imdUSD minted through spoke s and not yet burned or reported lost. bad_s: the part declared
/// lost that nobody has covered. used_s = outstanding_s + bad_s (a reported loss frees no room). mark_s: a loss the Safe
/// suspects (it counts in `unbacked()`, up to used_s). Reserve: the imdUSD this contract holds (pooled first loss).
///
/// No owner, upgrade, wirer or seal. It deploys with its totals and no rows, so it can mint nothing; every spoke arrives by
/// a 48 h proposal. Every loosening is 48 h and public (GovernedByKind, one pending slot per kind, re-validated at apply
/// against the numbers then in force). Every tightening (`lowerCap`, `lowerTotalCap`, `lowerExoticCap`, `freeze`,
/// `markLoss`) is instant, never reverts on a no-op, and first drops the pending proposal that would loosen the same
/// number, so no stranger's `applyPending` can undo it.
///
/// What a spoke can and cannot do. It can mint up to its room and burn its OWN balance against its outstanding. It cannot
/// make the hub touch any other account's imdUSD (the hub burns only `msg.sender`'s balance or its own), cannot raise any
/// number, cannot take the reserve out (it can spend it only by reporting a loss, which burns it), and cannot stop another
/// spoke's in-cap mint while the Safe keeps the totals over the caps (the cap rule below). Whatever its code does or
/// reports, the imdUSD it leaves unbacked is at most used_s.
///
/// The counters are this contract's own: nothing here reads `totalSupply()`, so a flash mint moves none of them. Every
/// counter is written before the only external calls made (the token, which has no transfer hooks).
contract MinterHub is GovernedByKind, TransientReentrancyGuard, IMinterHub {
    uint256 public constant MAX_SPOKES = 16;
    /// @notice Most rows one ADD_SPOKE proposal may carry (all or nothing).
    uint256 public constant MAX_ADD = 8;
    uint256 public constant MAX_RESERVE_SHARE = 5_000; // bps of a spoke's collected interest

    // Kinds: `class << 4 | row index`, so each class has one pending slot per row with GovernedByKind unchanged.
    uint8 public constant SET_TOTAL_CAP = 0x00; //      (uint8, uint128 cap)
    uint8 public constant SET_EXOTIC_CAP = 0x01; //     (uint8, uint128 cap)
    uint8 public constant SET_RESERVE_RULE = 0x02; //   (uint8, uint128 exoticFloor, uint32 reserveMultiple)
    uint8 public constant RELEASE_RESERVE = 0x03; //    (uint8, uint256 amount), to the Treasury only
    uint8 public constant ADD_SPOKE = 0x10; //          (uint8, NewSpoke[] rows), 1 to MAX_ADD rows
    uint8 public constant SET_CAP = 0x20; //            | index: (uint8, uint128 cap), a raise
    uint8 public constant UNFREEZE = 0x30; //           | index: (uint8)
    uint8 public constant SET_RESERVE_SHARE = 0x40; //  | index: (uint8, uint16 bps)
    uint8 public constant LOWER_MARK = 0x50; //         | index: (uint8, uint128 mark)

    struct Spoke {
        address spoke;
        bool exotic; // fixed when the row is added
        bool frozen;
        uint16 reserveShareBps;
        uint128 cap;
        uint128 outstanding;
        uint128 bad;
        uint128 mark;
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
    /// @notice The exotic cap may be raised only as far as `exoticFloor + reserve x reserveMultiple`.
    uint128 public exoticFloor;
    uint32 public reserveMultiple;
    /// @notice Rows with a non-zero mark.
    uint8 public marks;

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

    /// @dev Numbers only: with no rows they mint nothing. The exotic cap starts inside the floor (the reserve
    /// is empty) and inside the total.
    constructor(
        ImdUSD token_,
        address governor_,
        address treasury_,
        uint128 totalCap_,
        uint128 exoticCap_,
        uint128 exoticFloor_,
        uint32 reserveMultiple_
    ) GovernedByKind(governor_) {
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
    function mint(address to, uint256 amount) external nonReentrant returns (bool) {
        (uint256 i, Spoke storage s) = _spoke();
        if (s.frozen) revert Frozen();
        if (uint256(s.outstanding) + s.bad + amount > s.cap) revert OverCap();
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
    /// @dev Σ max(bad_s, min(mark_s, used_s)) less the reserve. One read while no mark stands.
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

    // ---------------------------------------------------------------- views

    function spokeCount() external view returns (uint256) {
        return rows.length;
    }

    /// @notice used_s of row `index`: outstanding + uncovered reported loss. Readers of backing treat it as at risk in full.
    function usedOf(uint256 index) public view returns (uint256) {
        Spoke storage s = _row(index);
        return uint256(s.outstanding) + s.bad;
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
        uint256 used = uint256(s.outstanding) + s.bad;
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
    function lossOf(address spoke) external view returns (uint256 bad, uint256 mark) {
        uint256 n = indexOf[spoke];
        if (n != 0) (bad, mark) = (rows[n - 1].bad, rows[n - 1].mark);
    }

    // ---------------------------------------------------------------- the Safe: instant, tightening only

    /// @notice Lower a row's cap at once (to min(current, `cap`)). Stops new mints over it; burns are never blocked.
    function lowerCap(uint256 index, uint128 cap) external onlyGovernor {
        Spoke storage s = _row(index);
        _clear(SET_CAP | uint8(index));
        if (cap < s.cap) {
            s.cap = cap;
            emit CapSet(index, cap);
        }
    }

    function lowerTotalCap(uint128 cap) external onlyGovernor {
        _clear(SET_TOTAL_CAP);
        if (cap < totalCap) {
            totalCap = cap;
            emit TotalCapSet(cap);
        }
    }

    function lowerExoticCap(uint128 cap) external onlyGovernor {
        _clear(SET_EXOTIC_CAP);
        if (cap < exoticCap) {
            exoticCap = cap;
            emit ExoticCapSet(cap);
        }
    }

    /// @notice Stop a row's mints at once. Its cap number, its burns and its loss reports are untouched. UNFREEZE is 48 h.
    function freeze(uint256 index) external onlyGovernor {
        Spoke storage s = _row(index);
        _clear(UNFREEZE | uint8(index));
        if (!s.frozen) {
            s.frozen = true;
            emit FrozenSet(index, true);
        }
    }

    /// @notice Mark a suspected loss on a row at once (to max(current, `mark`)): `unbacked()` counts it up to used_s.
    /// Lowering a mark is LOWER_MARK, 48 h.
    function markLoss(uint256 index, uint128 mark) external onlyGovernor {
        Spoke storage s = _row(index);
        _clear(LOWER_MARK | uint8(index));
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
        uint8 kind = abi.decode(payload, (uint8));
        uint256 class = kind >> 4;
        (uint256 sum, uint256 exoticSum) = _capSums();
        if (kind == SET_TOTAL_CAP) {
            (, uint128 cap) = abi.decode(payload, (uint8, uint128));
            if (sum > cap || exoticCap > cap) revert BadConfig();
        } else if (kind == SET_EXOTIC_CAP) {
            (, uint128 cap) = abi.decode(payload, (uint8, uint128));
            if (exoticSum > cap || cap > totalCap || cap > _exoticCeiling(reserve())) revert BadConfig();
        } else if (kind == SET_RESERVE_RULE) {
            abi.decode(payload, (uint8, uint128, uint32));
        } else if (kind == RELEASE_RESERVE) {
            (, uint256 amount) = abi.decode(payload, (uint8, uint256));
            uint256 r = reserve();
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
        } else if (class >= 2 && class <= 5) {
            uint256 index = kind & 15;
            if (index >= rows.length) revert OutOfBounds();
            Spoke storage s = rows[index];
            if (class == 2) {
                (, uint128 cap) = abi.decode(payload, (uint8, uint128));
                uint256 used = uint256(s.outstanding) + s.bad;
                // A raise only, of a row that may mint, and only inside the cap rule (the row's old effective cap leaves).
                if (cap <= s.cap || s.frozen || cap < used) revert BadConfig();
                uint256 was = s.cap > used ? s.cap : used;
                if (sum - was + cap > totalCap || (s.exotic && exoticSum - was + cap > exoticCap)) revert BadConfig();
            } else if (class == 3) {
                if (s.bad != 0 || s.mark != 0) revert BadConfig();
            } else if (class == 4) {
                (, uint16 bps) = abi.decode(payload, (uint8, uint16));
                if (bps > MAX_RESERVE_SHARE) revert BadConfig();
            } else {
                (, uint128 mark) = abi.decode(payload, (uint8, uint128));
                if (mark >= s.mark) revert BadConfig();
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
        } else if (kind == ADD_SPOKE) {
            (, NewSpoke[] memory list) = abi.decode(payload, (uint8, NewSpoke[]));
            for (uint256 i; i < list.length; ++i) {
                NewSpoke memory a = list[i];
                rows.push(Spoke(a.spoke, a.exotic, false, a.reserveShareBps, a.cap, 0, 0, 0));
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
            } else {
                (, uint128 mark) = abi.decode(payload, (uint8, uint128));
                s.mark = mark;
                if (mark == 0) --marks;
                emit LossMarked(index, mark);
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

    function _coverFromReserve(uint256 index, Spoke storage s) private returns (uint256 paid) {
        uint256 r = token.balanceOf(address(this));
        paid = r > s.bad ? s.bad : r;
        if (paid == 0) return 0;
        _uncount(index, s, paid, address(this));
        token.burn(address(this), paid);
    }

    /// @dev Σ max(cap_s, used_s) over every row, and over the exotic rows.
    function _capSums() private view returns (uint256 sum, uint256 exoticSum) {
        uint256 n = rows.length;
        for (uint256 i; i < n; ++i) {
            Spoke storage s = rows[i];
            uint256 used = uint256(s.outstanding) + s.bad;
            uint256 c = s.cap > used ? s.cap : used;
            sum += c;
            if (s.exotic) exoticSum += c;
        }
    }

    function _exoticCeiling(uint256 reserve_) private view returns (uint256) {
        return exoticFloor + reserve_ * reserveMultiple;
    }
}
