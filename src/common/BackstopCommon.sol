// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {TransientReentrancyGuard} from "../TransientReentrancyGuard.sol";
import {IBackstop, IBackstopOracle} from "../backstop/IBackstop.sol";

/// @title Backstop sleeve: a standing bid for liquidated collateral.
/// @notice Depositors pool imdUSD. When a covered type's position is liquidated, the sleeve is the payer: it buys the
/// collateral in the liquidation's own transaction at the liquidation price plus the type's penalty, so the
/// liquidation's value goes to depositors and the kicker earns only the marker's chip. One instance per chain: the blue
/// sleeve (ETH, BTC, staked stables).
///
/// POOLED, MULTI-ASSET. Assets = vested imdUSD + the collateral bought, held per token (at most MAX_TOKENS). Exits are
/// pro rata IN KIND (imdUSD and each collateral), so no price is needed to leave and a sleeve that holds only collateral
/// still pays out exactly what it holds. A collateral transfer that fails (a paused or blocklisting token) never blocks
/// the rest of an exit: that token's part is credited to the leaver as `unsent` and pulled later with `claim`. Entries are priced: a deposit converts to shares at the net asset value with
/// collateral at its HIGH price (protects existing holders: a newcomer can only overpay), and waits while any held
/// collateral is unpriced (fail closed), with two exceptions so a dead feed cannot stop conversions for good: a
/// holding worth under DUST_VALUE at its last good high price counts as 0, and a token Parameters has `retired` (its
/// timelock) counts as 0 while it is unpriced. Exits always pay every held token in kind, retired or not.
///
/// NO JIT, NO EVASION. A deposit waits in a day bucket and becomes shares only once a full day has passed (bucket day D
/// converts from the start of day D+2). Until then it bears no gains or losses and buys nothing; it may be cancelled.
/// Withdrawals are a 7-day queue; queued shares keep taking gains and losses until paid. A flash loan can therefore
/// neither fund a bid nor take part in one. Nothing in the sleeve depends on who holds shares at the moment of a bid.
/// A matured request may be paid only within CLAIM_WINDOW (2 days) after its 7 days; after that it must be re-queued.
/// EXCEPTION (house edge sleeve, wave 8b L8): a request held by a first-loss wait stays payable until
/// CLAIM_WINDOW after the CHAIN of waits ends, and waits that start less than CLAIM_WINDOW after the last one ended join the
/// chain, so a run of short waits keeps every request matured since the chain began payable for as long as it lasts. Each
/// wait needs a real booked edge loss; an exit is pro rata and net of what is booked.
///
/// STREAMED ARRIVALS. imdUSD that arrives without a deposit (donations) joins a 7-day linear stream
/// (SavingsVault's rule), so no arrival can move the share price inside a block. Collateral sent outside a bid is not
/// counted (it is stuck: never send collateral here).
///
/// FLOOR. A bid never spends below a fixed residue of MIN_RESIDUE (1 imdUSD) of
/// vested imdUSD. The floor is NOT derived from the share supply: a supply-derived floor reached exactly turns every new
/// share into floor (a recapitalisation of a wiped sleeve was swallowed whole). With a fixed residue a deposit after a
/// wipe converts at the true (tiny) share price, so the old shares keep exactly the residue's worth and the new money
/// is the new depositors'. Share amounts are uint256 throughout (no silent truncation); imdUSD amounts are SafeCast.
/// Conversions wait (never revert) if the share price ever falls under 1/MAX_RATE per wei (only after many wipes).
///
/// SHARED (the structure pass): the core's sleeve and the house's are this contract plus the hooks at the end
/// (house: the edge first loss, the withdrawal wait, the sale path).
abstract contract BackstopCommon is ERC20, TransientReentrancyGuard, IBackstop {
    using SafeERC20 for IERC20;

    uint256 public constant STREAM = 7 days;
    uint256 public constant QUEUE = 7 days;
    uint256 public constant MAX_TOKENS = 10; // was 6: BetaConfig filled blue at genesis (wave 2, 3-running Q4)
    uint256 public constant MAX_ILKS = 12;
    /// @notice How long a matured withdrawal request stays payable before it must be re-queued.
    uint256 public constant CLAIM_WINDOW = 2 days;
    /// @dev Minted to DEAD at the first conversion into an empty pool, so entries and exits price over the same supply (an
    /// entry-only offset hands its share of the pool to the next converter).
    uint256 internal constant VIRTUAL_SHARES = 1e6;
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;
    /// @notice The least vested imdUSD a bid leaves in the pool (H2: a fixed residue, not supply-derived).
    uint256 public constant MIN_RESIDUE = 1e18;
    /// @notice Most shares per wei a conversion may mint at; above it buckets wait (bounds every share figure < 2^256).
    uint256 public constant MAX_RATE = 1e36;
    /// @notice An unpriced holding worth less than this at its last good high price does not stop conversions.
    uint256 public constant DUST_VALUE = 10e18;

    // transient slots for the open bid
    uint256 internal constant T_OPEN = 0x8a3b1f1c4b5e8f6c0d2a7e9b3c5d1f0e2a4b6c8d0e1f3a5b7c9d1e3f5a7b9c01; // ilk
    uint256 internal constant T_USD = 0x8a3b1f1c4b5e8f6c0d2a7e9b3c5d1f0e2a4b6c8d0e1f3a5b7c9d1e3f5a7b9c02;
    uint256 internal constant T_COLL = 0x8a3b1f1c4b5e8f6c0d2a7e9b3c5d1f0e2a4b6c8d0e1f3a5b7c9d1e3f5a7b9c03;
    uint256 internal constant T_ROOM = 0x8a3b1f1c4b5e8f6c0d2a7e9b3c5d1f0e2a4b6c8d0e1f3a5b7c9d1e3f5a7b9c04;

    struct Bucket {
        uint128 amount;
        uint256 shares;
        bool listed; // pushed to `openDays` (once, even if cancelled to zero and refilled)
        bool converted;
    }

    struct Pend {
        uint64 day;
        uint128 amount;
    }

    struct Request {
        uint256 shares;
        uint64 at;
    }

    IERC20 public immutable imdUSD;
    IBackstopOracle public immutable oracle;
    address public immutable deployer;

    address public liquidator;
    /// @notice Parameters: lists and disables types after `seal` (its timelock governs that).
    address public params;
    bool public isSealed;

    /// @notice Every type ever listed (bounded by MAX_ILKS).
    bytes32[] public ilkList;
    address[] public tokens;
    mapping(address token => bool) public isToken;
    /// @notice Collateral held per token (bought in bids, not yet paid out).
    mapping(address token => uint256) public coll;
    /// @notice The last good high price seen per held token (imdUSD per 1e18 raw), for the dust rule.
    mapping(address token => uint256) public lastHigh;
    /// @notice Tokens Parameters has retired: valued at 0 for conversions while unpriced.
    mapping(address token => bool) public retired;
    mapping(address token => uint256) public retiredAt;

    /// @notice imdUSD in the pool, counted or streaming (excludes deposits still waiting in buckets).
    uint256 public tracked;
    /// @notice imdUSD waiting in unconverted buckets.
    uint256 public staged;
    uint256 public unvestedAtSync;
    uint64 public lastSync;
    uint64 public streamEnd;

    mapping(uint256 day => Bucket) public buckets;
    uint256[] public openDays;
    uint256 public openHead;
    mapping(address user => Pend[2]) internal _pend;
    mapping(address user => Request) public requests;
    /// @notice Collateral an exit could not send (the token refused the transfer): the leaver's to `claim`.
    mapping(address user => mapping(address token => uint256)) public unsent;

    event Deposited(address indexed from, address indexed to, uint256 amount, uint256 day);
    event Cancelled(address indexed user, uint256 amount);
    event Converted(uint256 indexed day, uint256 amount, uint256 shares);
    event Realized(address indexed user, uint256 shares);
    event WithdrawRequested(address indexed user, uint256 shares, uint256 total);
    event WithdrawCancelled(address indexed user);
    event Withdrawn(address indexed user, address indexed to, uint256 shares, uint256 imdUSDOut);
    event Unsent(address indexed user, address indexed token, uint256 amount);
    event Claimed(address indexed user, address indexed token, address to, uint256 amount);
    event Bid(bytes32 indexed ilk, uint256 spent, uint256 received);
    event Streamed(uint256 received, uint256 unvested, uint256 streamEnd);
    event IlkDisabled(bytes32 indexed ilk);
    event Retired(address indexed token, bool retired);

    error Unauthorized();
    error Sealed();
    error AlreadyWired();
    error BidOpen();
    error NoBid();
    error UnknownIlk();
    error TooManyTokens();
    error TooManyPending();
    error ZeroAmount();
    error Locked();
    error NotReady();
    error OverRoom();
    error BadPrice();
    error Exists();
    error Expired();
    error StillPriced();

    constructor(IERC20 imdUSD_, IBackstopOracle oracle_, string memory name_, string memory symbol_)
        ERC20(name_, symbol_)
    {
        imdUSD = imdUSD_;
        oracle = oracle_;
        deployer = msg.sender;
        lastSync = uint64(block.timestamp);
        streamEnd = uint64(block.timestamp);
    }

    modifier notInBid() {
        if (_openIlk() != bytes32(0)) revert BidOpen();
        _;
    }

    // ================================================================ setup

    /// @dev Deployer, once: the Liquidator (bids) and Parameters (listing after seal).
    function _wire(address liquidator_, address params_) internal {
        if (msg.sender != deployer) revert Unauthorized();
        if (liquidator != address(0)) revert AlreadyWired();
        liquidator = liquidator_;
        params = params_;
    }

    /// @dev Who lists and disables types: the deployer before `seal`, then only Parameters.
    modifier onlyLister() {
        if (isSealed ? msg.sender != params : msg.sender != deployer) revert Unauthorized();
        _;
    }

    /// @dev A type listed for the first time: its collateral token (true if new to the sleeve) and its place in the list.
    function _register(bytes32 ilk, address token) internal returns (bool newToken) {
        if (token == address(0) || token == address(imdUSD)) revert UnknownIlk();
        newToken = !isToken[token];
        if (newToken) {
            if (tokens.length == MAX_TOKENS) revert TooManyTokens();
            isToken[token] = true;
            tokens.push(token);
        }
        if (ilkList.length == MAX_ILKS) revert TooManyTokens();
        ilkList.push(ilk);
    }

    /// @notice Stop bidding on a type (instant: the safe direction). Parameters after seal, the deployer before.
    function disableIlk(bytes32 ilk) external onlyLister {
        (address token,) = _ilk(ilk);
        if (token == address(0)) revert UnknownIlk();
        _switchOff(ilk);
        emit IlkDisabled(ilk);
        _listingChanged();
    }

    function seal() external {
        if (msg.sender != deployer) revert Unauthorized();
        isSealed = true;
    }

    /// @notice Parameters only (RETIRE_SLEEVE_TOKEN, its 48h timelock): value a held token at 0 for conversions while it has no price (a dead
    /// feed, a written-off stock), so new deposits convert again. It dilutes the holders' claim on that token's value,
    /// which they still receive in kind on exit; RETIRE_SLEEVE_TOKEN with `on` false undoes it. Refused while the token has a
    /// price (at apply), and it holds only while the token's legs have not updated since: a recovery nobody transacted in
    /// must not leave it at 0 at the next stale read, a gift to whoever's bucket converted then. The next
    /// conversion step clears a flag so overtaken.
    function retire(address token, bool on) external {
        if (msg.sender != params) revert Unauthorized();
        if (!isToken[token]) revert UnknownIlk();
        if (on) {
            // Refused while the type has ANY price, good or refused as a one-leg value (PricerOracle reports a refused quote's
            // prices with ok = false): a pushed-up proof must not open a window to retire a priced token (a review of the wave-5 fixes).
            (, uint256 high,) = oracle.priceOf(token);
            if (high != 0) revert StillPriced();
        }
        retired[token] = on;
        retiredAt[token] = on ? block.timestamp : 0;
        emit Retired(token, on);
    }

    // ================================================================ views

    /// @notice Arrivals still to vest, rounded up so the vested figure never overstates.
    function unvested() public view returns (uint256) {
        uint256 end = streamEnd;
        if (block.timestamp >= end) return 0;
        return Math.mulDiv(unvestedAtSync, end - block.timestamp, end - lastSync, Math.Rounding.Ceil);
    }

    /// @notice imdUSD the pool may spend or pay out now.
    function vested() public view returns (uint256) {
        return tracked - unvested();
    }

    /// @notice The least imdUSD a bid leaves in the pool.
    function floor() public pure returns (uint256) {
        return MIN_RESIDUE;
    }

    function bidRoom(bytes32 ilk) public view returns (uint256) {
        if (!_covers(ilk)) return 0;
        uint256 a = _spendable();
        uint256 f = floor();
        return a > f ? a - f : 0;
    }

    /// @notice What `bidRoom` will read inside the next bid: matured deposits convert in `openBid`, so the site and the
    /// keeper should show this, not `bidRoom`, as the room available now. A view; converts nothing.
    function bidRoomNow(bytes32 ilk) external view returns (uint256) {
        if (!_covers(ilk)) return 0;
        uint256 today = block.timestamp / 1 days;
        uint256 matured;
        // The same gates as `_convert`: a bucket it would leave waiting is no room.
        (uint256 value, bool ok) = nav();
        bool waits = !ok || _lossBlocks() || _priceSupply() / (value + 1) >= MAX_RATE;
        for (uint256 h = waits ? openDays.length : openHead; h < openDays.length; ++h) {
            uint256 day = openDays[h];
            if (day + 2 > today) break;
            matured += buckets[day].amount;
        }
        uint256 a = _spendable() + matured;
        uint256 f = floor();
        return a > f ? a - f : 0;
    }

    /// @notice Net asset value with collateral at its high price; `ok` false while any held collateral is unpriced.
    function nav() public view returns (uint256 value, bool ok) {
        value = _spendable();
        for (uint256 i; i < tokens.length; ++i) {
            uint256 c = coll[tokens[i]];
            if (c == 0) continue;
            (, uint256 high, bool good) = oracle.priceOf(tokens[i]);
            if (!good || high == 0) {
                // A retired token, or dust at its last good price, counts as 0; anything else fails closed.
                if (_stillRetired(tokens[i]) || Math.mulDiv(c, lastHigh[tokens[i]], 1e18) < DUST_VALUE) continue;
                return (value, false);
            }
            value += Math.mulDiv(c, high, 1e18);
        }
        ok = true;
    }

    /// @notice A user's deposits still in buckets: (day, amount) for each slot.
    function pendingOf(address user) external view returns (Pend[2] memory) {
        return _pend[user];
    }

    function tokenCount() external view returns (uint256) {
        return tokens.length;
    }

    function ilkCount() external view returns (uint256) {
        return ilkList.length;
    }

    function openDaysLength() external view returns (uint256) {
        return openDays.length;
    }

    // ================================================================ deposits

    /// @notice Deposit imdUSD for `to`. It waits in today's bucket and becomes shares from the start of the day after
    /// tomorrow (at least one full day), at the asset value then. A deposit for someone else may only add to their slot of
    /// today (audit wave 1: two wei from a stranger could fill both of a user's pending slots and block their deposits).
    function deposit(uint256 amount, address to) external nonReentrant notInBid {
        if (amount == 0) revert ZeroAmount();
        sync();
        _convert();
        _realize(to);
        uint256 before = imdUSD.balanceOf(address(this));
        imdUSD.safeTransferFrom(msg.sender, address(this), amount);
        amount = imdUSD.balanceOf(address(this)) - before;
        uint256 day = block.timestamp / 1 days;
        Bucket storage b = buckets[day];
        if (!b.listed) {
            b.listed = true;
            openDays.push(day);
        }
        uint128 a128 = SafeCast.toUint128(amount);
        b.amount += a128;
        staged += amount;
        Pend[2] storage p = _pend[to];
        if (p[0].day == day && p[0].amount != 0) p[0].amount += a128;
        else if (p[1].day == day && p[1].amount != 0) p[1].amount += a128;
        else if (to != msg.sender) revert TooManyPending();
        else if (p[0].amount == 0) p[0] = Pend(uint64(day), a128);
        else if (p[1].amount == 0) p[1] = Pend(uint64(day), a128);
        else revert TooManyPending();
        emit Deposited(msg.sender, to, amount, day);
    }

    /// @notice Take back deposits that have not become shares yet (they took no part in anything).
    function cancelDeposit(uint256 amount) external nonReentrant notInBid {
        if (amount == 0) revert ZeroAmount();
        sync();
        _convert();
        _realize(msg.sender);
        Pend[2] storage p = _pend[msg.sender];
        uint256 left = amount;
        for (uint256 i = 2; i > 0 && left != 0; --i) {
            Pend storage s = p[i - 1];
            if (s.amount == 0) continue;
            Bucket storage b = buckets[s.day];
            if (b.converted) continue;
            uint256 take = Math.min(left, s.amount);
            s.amount -= uint128(take);
            b.amount -= uint128(take);
            left -= take;
        }
        if (left != 0) revert NotReady();
        staged -= amount;
        imdUSD.safeTransfer(msg.sender, amount);
        emit Cancelled(msg.sender, amount);
    }

    /// @notice Convert matured buckets and hand `user` the shares their deposits became. Permissionless.
    function realize(address user) external nonReentrant notInBid {
        sync();
        _convert();
        _realize(user);
    }

    // ================================================================ withdrawals

    /// @notice Queue `shares` to leave. They stay in the pool (gains and losses) until `withdraw`, 7 days after the
    /// latest request and at most CLAIM_WINDOW after that; adding to a request restarts its clock, and
    /// `requestWithdraw(0)` re-queues an existing request as it stands.
    function requestWithdraw(uint256 shares) external nonReentrant notInBid {
        Request storage r = requests[msg.sender];
        if (shares == 0 && r.shares == 0) revert ZeroAmount();
        sync();
        _convert();
        _realize(msg.sender);
        if (balanceOf(msg.sender) - r.shares < shares) revert Locked();
        r.shares += shares;
        r.at = uint64(block.timestamp);
        emit WithdrawRequested(msg.sender, shares, r.shares);
    }

    function cancelWithdraw() external nonReentrant notInBid {
        delete requests[msg.sender];
        emit WithdrawCancelled(msg.sender);
    }

    /// @notice Pay out a matured request: the shares' pro-rata part of vested imdUSD and of every collateral held.
    function withdraw(address to) external nonReentrant notInBid returns (uint256 usdOut, uint256[] memory collOut) {
        sync();
        Request memory r = requests[msg.sender];
        if (r.shares == 0 || block.timestamp < uint256(r.at) + QUEUE) revert NotReady();
        if (block.timestamp >= _claimEnd(uint256(r.at) + QUEUE)) revert Expired();
        uint256 shares = r.shares;
        uint256 supply = totalSupply();
        delete requests[msg.sender];
        usdOut = Math.mulDiv(_spendable(), shares, supply);
        collOut = new uint256[](tokens.length);
        for (uint256 i; i < tokens.length; ++i) {
            collOut[i] = Math.mulDiv(coll[tokens[i]], shares, supply);
            coll[tokens[i]] -= collOut[i];
        }
        tracked -= usdOut;
        _burn(msg.sender, shares);
        if (usdOut != 0) imdUSD.safeTransfer(to, usdOut);
        for (uint256 i; i < tokens.length; ++i) {
            if (collOut[i] == 0 || _trySend(tokens[i], to, collOut[i])) continue;
            unsent[msg.sender][tokens[i]] += collOut[i]; // a paused/blocklisting token: pull it later
            emit Unsent(msg.sender, tokens[i], collOut[i]);
        }
        emit Withdrawn(msg.sender, to, shares, usdOut);
    }

    /// @notice Pull collateral an exit could not send, to any address (e.g. once the token unpauses, or to an address
    /// the issuer does not block).
    function claim(address token, address to) external nonReentrant notInBid returns (uint256 amount) {
        amount = unsent[msg.sender][token];
        if (amount == 0) revert ZeroAmount();
        delete unsent[msg.sender][token];
        IERC20(token).safeTransfer(to, amount);
        emit Claimed(msg.sender, token, to, amount);
    }

    // ================================================================ standing bid

    function openBid(bytes32 ilk) external nonReentrant notInBid {
        if (msg.sender != liquidator) revert Unauthorized();
        (address token, bool on) = _ilk(ilk);
        if (!on || ilk == bytes32(0)) revert UnknownIlk();
        sync();
        // Matured deposit buckets join the pool here too, so bid room never waits for a keeper's `realize` (that only
        // hands a depositor the shares their bucket became; the imdUSD counts from conversion). Bounded: a bucket per day.
        _convert();
        uint256 room = bidRoom(ilk);
        uint256 usd = imdUSD.balanceOf(address(this));
        uint256 c = IERC20(token).balanceOf(address(this));
        assembly ("memory-safe") {
            tstore(T_OPEN, ilk)
            tstore(T_USD, usd)
            tstore(T_COLL, c)
            tstore(T_ROOM, room)
        }
    }

    function closeBid(bytes32 ilk, uint256 repaid) external nonReentrant returns (uint256 spent, uint256 received) {
        if (msg.sender != liquidator) revert Unauthorized();
        if (_openIlk() != ilk || ilk == bytes32(0)) revert NoBid();
        uint256 usdBefore;
        uint256 collBefore;
        uint256 room;
        assembly ("memory-safe") {
            usdBefore := tload(T_USD)
            collBefore := tload(T_COLL)
            room := tload(T_ROOM)
            tstore(T_OPEN, 0)
            tstore(T_USD, 0)
            tstore(T_COLL, 0)
            tstore(T_ROOM, 0)
        }
        (address token,) = _ilk(ilk);
        uint256 usdAfter = imdUSD.balanceOf(address(this));
        uint256 collAfter = IERC20(token).balanceOf(address(this));
        // The sleeve lost at most what the Ledger reports it burned (an arrival during the bid only raises usdAfter).
        if (collAfter < collBefore || usdAfter + repaid < usdBefore) revert OverRoom();
        spent = repaid;
        received = collAfter - collBefore;
        if (spent > room) revert OverRoom();
        if (spent != 0) {
            (uint256 low, uint256 high, bool ok) = oracle.priceOf(token);
            if (!ok || Math.mulDiv(received, low, 1e18, Math.Rounding.Ceil) < spent) revert BadPrice();
            if (high != 0) lastHigh[token] = high;
        }
        tracked -= spent;
        coll[token] += received;
        _credited(token, received);
        emit Bid(ilk, spent, received);
    }

    // ================================================================ arrivals

    /// @notice Fold imdUSD that arrived without a deposit (the house's edge premium, donations) into the 7-day stream. Permissionless.
    /// A no-op during a bid (and, the house, during a sale).
    function sync() public {
        uint256 bal = imdUSD.balanceOf(address(this));
        uint256 counted = tracked + staged;
        if (bal <= counted || _busy()) return;
        uint256 received = bal - counted;
        uint256 u = unvested();
        uint256 end = streamEnd;
        uint256 remaining = end > block.timestamp ? end - block.timestamp : 0;
        uint256 total = u + received;
        uint256 duration = (u * remaining + received * STREAM) / total;
        if (duration == 0) duration = 1;
        tracked += received;
        unvestedAtSync = total;
        lastSync = uint64(block.timestamp);
        streamEnd = uint64(block.timestamp + duration);
        emit Streamed(received, total, block.timestamp + duration);
    }

    // ================================================================ internals

    /// @dev ERC-20 transfer that reports failure instead of reverting (SafeERC20's success rule: no return data from a
    /// contract, or a returned true). Copies at most one word of return data.
    function _trySend(address token, address to, uint256 amount) internal returns (bool ok) {
        bytes memory data = abi.encodeCall(IERC20.transfer, (to, amount));
        assembly ("memory-safe") {
            ok := call(gas(), token, 0, add(data, 0x20), mload(data), 0, 0x20)
            if ok {
                switch returndatasize()
                case 0 { ok := gt(extcodesize(token), 0) }
                default { ok := and(gt(returndatasize(), 31), eq(mload(0), 1)) }
            }
        }
    }

    function _openIlk() internal view returns (bytes32 ilk) {
        assembly ("memory-safe") {
            ilk := tload(T_OPEN)
        }
    }

    /// @dev The supply a conversion now would price over: DEAD's shares are minted by that conversion if the pool is empty.
    function _priceSupply() internal view returns (uint256) {
        uint256 s = totalSupply();
        return s == 0 ? VIRTUAL_SHARES : s;
    }

    function _stillRetired(address token) internal view returns (bool) {
        return retired[token] && oracle.pricedAt(token) <= retiredAt[token];
    }

    /// @dev A retired token with a good price again, or whose legs have updated since, stops being retired. Runs on every conversion
    /// step, before any bucket has to have matured, so a recovered feed clears the flag at the first deposit, realize or bid after it.
    function _clearRetired() internal {
        for (uint256 i; i < tokens.length; ++i) {
            address t = tokens[i];
            if (!retired[t]) continue;
            (, uint256 high, bool good) = oracle.priceOf(t);
            if ((good && high != 0) || !_stillRetired(t)) {
                retired[t] = false;
                emit Retired(t, false);
            }
        }
    }

    /// @dev Convert every bucket that has matured (day + 2 <= today), oldest first, at the asset value now. Waits (all of
    /// them convert later) while held collateral is unpriced (fail closed) or a booked loss must be taken first (house).
    function _convert() internal {
        _clearRetired();
        uint256 today = block.timestamp / 1 days;
        // The dust rule's reference (M4), refreshed on EVERY conversion step, before any bucket has to have matured (goal
        // audit CBS-2: refreshed only when a bucket converted, a holding bought as dust and re-priced since read at its old
        // price once its feed died, so the next bucket converted without it). Residual: a re-price with no conversion step
        // (deposit, cancel, realize, request, bid) between it and the feed's death still reads the older price, so a holding
        // under DUST_VALUE at that price counts as 0: at most DUST_VALUE x (price at death / lastHigh) moves, shared by the
        // converting buckets.
        for (uint256 i; i < tokens.length; ++i) {
            if (coll[tokens[i]] == 0) continue;
            (, uint256 high, bool good) = oracle.priceOf(tokens[i]);
            if (good && high != 0) lastHigh[tokens[i]] = high;
        }
        uint256 h = openHead;
        uint256 n = openDays.length;
        if (h == n || openDays[h] + 2 > today) return;
        (uint256 value, bool ok) = nav();
        if (!ok || _lossBlocks()) return;
        while (h < n) {
            uint256 day = openDays[h];
            if (day + 2 > today) break;
            Bucket storage b = buckets[day];
            uint256 amount = b.amount;
            uint256 shares;
            if (amount != 0) {
                // Into an empty pool: what it already holds (unvested premium, an exit's remainder) stays with DEAD's shares.
                if (totalSupply() == 0) _mint(DEAD, VIRTUAL_SHARES);
                uint256 supply = totalSupply();
                if (supply / (value + 1) >= MAX_RATE) break; // share price too low to price new money: wait
                shares = Math.mulDiv(amount, supply, value + 1);
                b.shares = shares;
                staged -= amount;
                tracked += amount;
                value += amount;
                _mint(address(this), shares);
            }
            b.converted = true;
            emit Converted(day, amount, shares);
            ++h;
        }
        openHead = h;
    }

    function _realize(address user) internal {
        Pend[2] storage p = _pend[user];
        uint256 total;
        for (uint256 i; i < 2; ++i) {
            Pend memory s = p[i];
            if (s.amount == 0) continue;
            Bucket memory b = buckets[s.day];
            if (!b.converted) continue;
            total += b.amount == 0 ? 0 : Math.mulDiv(s.amount, b.shares, b.amount);
            delete p[i];
        }
        if (total != 0) {
            _transfer(address(this), user, total);
            emit Realized(user, total);
        }
    }

    /// @dev Queued shares cannot move; the contract's own (bucket) shares move only to their owners.
    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && from != address(this) && to != address(0)) {
            if (balanceOf(from) - requests[from].shares < value) revert Locked();
        }
        super._update(from, to, value);
    }

    // ================================================================ hooks (each Backstop)

    /// @dev The type's collateral token (zero: never listed), and whether the sleeve bids on it now.
    function _ilk(bytes32 ilk) internal view virtual returns (address token, bool on);

    function _covers(bytes32 ilk) internal view returns (bool on) {
        (, on) = _ilk(ilk);
    }

    /// @dev Stop bidding on a listed type.
    function _switchOff(bytes32 ilk) internal virtual;

    /// @dev Called after a type was listed, re-listed or disabled.
    function _listingChanged() internal virtual {}

    /// @dev The vested imdUSD conversions, exits and bids count.
    function _spendable() internal view virtual returns (uint256) {
        return vested();
    }

    /// @dev Whether deposits must wait for a booked loss.
    function _lossBlocks() internal view virtual returns (bool) {
        return false;
    }

    /// @dev When a request that matured at `matured` lapses; reverts if no request may be paid now.
    function _claimEnd(uint256 matured) internal view virtual returns (uint256) {
        return matured + CLAIM_WINDOW;
    }

    /// @dev A bid bought `received` of `token`.
    function _credited(address token, uint256 received) internal virtual {}

    /// @dev Whether the imdUSD balance is in the middle of a bid (or a sale), so nothing may be counted as an arrival.
    function _busy() internal view virtual returns (bool) {
        return _openIlk() != bytes32(0);
    }
}
