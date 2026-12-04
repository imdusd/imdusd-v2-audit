// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {GovernedByKind} from "../GovernedByKind.sol";
import {TransientReentrancyGuard} from "../TransientReentrancyGuard.sol";
import {IMinterHub} from "../hub/IMinterHub.sol";

/// @dev The hub's token read (MinterHub has it).
interface IHubToken {
    function token() external view returns (address);
}

/// @dev The one read of the collateral vault: the underlying a number of shares is worth now.
interface IShareRate {
    function convertToAssets(uint256 shares) external view returns (uint256);
}

/// @notice Fixed loans: imdUSD lent against vault shares (sIMD) for a fixed term at a price GOVERNANCE sets. No
/// price feed, no liquidation: nothing can happen to a loan's collateral before its end date + grace. A hub spoke (exotic).
///
/// Words. Lend price: imdUSD lent per 1e18 underlying (IMD). Debt: what a loan owes; fixed at open, it never grows. Lot: the
/// collateral of a forfeited loan while its sale runs. Σ debts of open loans and lots == this spoke's `outstanding` at the
/// hub at all times (openDebt + saleDebt): `open` mints, `repay` and `take` burn, a lot's end reports what is left.
///
/// Properties:
///  - P1 repay is always open: until `forfeit(id)` has been called, anyone can burn the debt and the borrower gets all the
///    shares. `repay` reads no governance state, mints nothing, never unwraps shares. An amount over the debt is clamped to it,
///    so a stranger's dust repayment in front cannot make a full repayment revert (`repay(id, type(uint256).max)`).
///  - P2 no early taking: an open loan's shares, debt and expiry change only in `repay` and `extend`.
///  - P3/P4 the only path that issues debt is `open` (`repay`, `extend` and `take` only burn it). In any closed window T it issues <= dailyLimit x (1 + T / 1 day) (a
///    leaky bucket, the largest dailyLimit in force in the window) and <= surgeLimit between two `affirm` calls.
///  - P5 a loan's terms are copied into it when it opens (and replaced only when its borrower extends it).
///  - P6 a lot's price PER SHARE is a function of time only (`_lotPrice` / `lotShares`, both fixed at forfeit): a partial take
///    changes neither, so it cannot change what the next buyer pays per share.
///  - P7 loss = debt - burned, reported in the transaction that ends the lot (sold out below its debt, or `close`).
///  - P8 A LOT BRINGS AT MOST ITS DEBT: a `take` whose price would reach the debt left is clamped to it (the
///    buyer pays exactly that debt and gets the shares it buys at the price, rounded down); every share not needed returns to
///    the borrower in that same transaction and the loan is DONE. So the spoke never holds imdUSD for anyone, and a debt of
///    a few wei left by a partial take is ended by the next take of one share. The borrower may buy her own lot: she then
///    repays late, at the sale's price per share, and has every share back (accepted).
///  - P10 no function here calls `withdraw` or `redeem` on the vault.
///  - P13 an extension is checked against the lend price then in force (the lower of the current and the last affirmed one)
///    at most min(EXTEND_WINDOW, term / 4) before the old expiry (the LAST AFFIRMED term), so no loan ever has more than term
///    + that window left, and the window is always shorter than the term it adds: the extensions cannot be bought together
///    (one long put), also with a 1-day term (wave-6 W4) and across any apply (the affirmed term moves only at `affirm`).
///  - P14 (the extension rule) no rule-abiding apply, by anyone at any moment, closes `extend`: an applied change
///    closes NEW loans until the Safe affirms it (PriceStale), but an extension stays open until the last affirm + its
///    affirmEvery, on the more conservative of the last affirmed numbers and the current ones (`extendTerms`, field by field:
///    lend price the lower, fee the higher, maxExtensions the lower, minimum debt the higher; term, grace and the sale curve
///    the AFFIRMED ones, taken whole). So an apply can make an extension cost more (within the caller's maxPay) or refuse it
///    for the numbers it brings (as the affirm would), never close it or change the term, grace or sale she gets.
///  - P11 `forfeit`, `take`, `close` are open to anyone; no governance or hub state (a cap of 0, a freeze, a loss or mark)
///    blocks repay, forfeit, take or close: of the hub they use only `burn` and `reportLoss`, which no state
///    closes. `mint`, `room`, `reserveShare` and `payReserve` are used by `open` and `extend` alone.
///
/// COMPLETE LISTS (tested one by one in FixedLoans.t.sol):
///  - Issues debt: `open`. Nothing else (extend, repay, forfeit, take, close and every Safe act mint nothing).
///  - Reopens issuance: `affirm(configHash())` (starts a new affirm period: issuedSinceAffirm = 0, nothing else; refused
///    unless its hash is that of the lend price, terms and limits in force: D3), UNPAUSE, SET_LIMITS,
///    SET_LEND_PRICE, SET_TERMS here; SET_CAP, SET_TOTAL_CAP, SET_EXOTIC_CAP, UNFREEZE, a burn or `cover` at the hub. None of
///    them adds to the bucket (time alone does, up to dailyLimit) and only `affirm` resets the surge count.
///
/// Governance (`governor` = the Safe; GovernedByKind, 48 h, anyone applies): SET_LEND_PRICE (a raise, at most +25% of the
/// price in force at apply), SET_TERMS, SET_LIMITS (raises), UNPAUSE. Instant, tightening, never reverting: `lowerLendPrice`,
/// `lowerDailyLimit`, `lowerSurgeLimit`, `pause`; each first drops the pending proposal that would loosen the same number
/// (`pause` drops all four), so no stranger's `applyPending` undoes it. `affirm` is the one instant act that keeps risk open.
/// A lend price lowered to 0 is final (a +25% step cannot leave 0): use `pause` to stop for a while.
///
/// It deploys unable to lend: `affirmedAt` = 0 is stale, the bucket is empty, and the hub has no row for it.
contract FixedLoans is GovernedByKind, TransientReentrancyGuard {
    using SafeERC20 for IERC20;

    uint8 public constant SET_LEND_PRICE = 0x01; // (uint8, uint128 price), a raise of at most +25%
    uint8 public constant SET_TERMS = 0x02; //      (uint8, Terms)
    uint8 public constant SET_LIMITS = 0x03; //     (uint8, Limits): neither limit below the one in force
    uint8 public constant UNPAUSE = 0x04; //        (uint8)

    uint256 public constant MAX_RAISE_BPS = 12_500;
    /// @notice A take that does NOT pay the debt off leaves none of the lot or at least this share of it. Its purpose since P8
    /// (2026-11-25) is only below the debt: a lot that cannot pay its debt reports its loss when it sells out, and without the
    /// rule a buyer could leave a dust rest to put that report off to `close`. A take that pays the debt off is not bound by
    /// it (the rest goes back to the borrower).
    uint256 public constant MIN_REST_BPS = 1_000;

    /// @notice A loan can be extended only this close to its expiry (P13).
    uint256 public constant EXTEND_WINDOW = 3 days;

    uint8 public constant OPEN = 1;
    uint8 public constant SALE = 2;
    uint8 public constant DONE = 3;

    /// @notice What a new loan (or an extension) takes. `startMultipleBps` x debt = a lot's first price.
    struct Terms {
        uint32 term;
        uint32 grace;
        uint16 feeBps; // of the debt, up front
        uint8 maxExtensions;
        uint32 startMultipleBps;
        uint32 halfLife;
        uint32 saleLength;
        uint16 floorBps; // of the debt: a lot's lowest price
    }

    struct Limits {
        uint128 dailyLimit;
        uint128 surgeLimit;
        uint96 minDebt;
        uint32 affirmEvery;
    }

    struct Loan {
        address borrower;
        uint40 expiry;
        uint8 extensions;
        uint8 state; // 0 none, OPEN, SALE, DONE
        uint32 grace;
        uint128 shares; // still held for this loan
        uint128 debt; // still owed (or, in a sale, not yet paid by buyers)
        uint40 saleStart;
        uint32 startMultipleBps;
        uint32 halfLife;
        uint32 saleLength;
        uint16 floorBps;
        uint96 minDebt;
        uint128 lotShares; // shares and debt when it was forfeited: what the lot's price is made of (P6)
        uint128 lotDebt;
    }

    IMinterHub public immutable hub;
    IERC20 public immutable token;
    IERC20 public immutable collateral;
    address public immutable treasury;

    mapping(uint256 id => Loan) internal _loans;
    /// @notice The next loan's id (ids start at 1).
    uint256 public nextId = 1;

    /// @notice imdUSD lent per 1e18 underlying. 0 = closed for good.
    uint128 public lendPrice;
    uint128 public issuedSinceAffirm;
    uint40 public affirmedAt;
    bool public paused;
    /// @dev The bucket: `_allowance` at `_allowanceAt`, refilled `dailyLimit` per day, at most `dailyLimit`.
    uint40 internal _allowanceAt;
    uint128 internal _allowance;

    Terms internal _terms;
    Limits internal _limits;

    /// @dev The extension rule: the numbers of the last `affirm` (written there only, never by an apply). Before the first affirm the
    /// price is 0 and the time 0: no extension.
    Terms internal _affirmedTerms;
    uint128 internal _affirmedPrice;
    uint96 internal _affirmedMinDebt;
    uint32 internal _affirmedEvery;
    uint40 internal _affirmedLast;

    /// @notice Σ debt of open loans / of lots in sale. Their sum is this spoke's `outstanding` at the hub.
    uint128 public openDebt;
    uint128 public saleDebt;

    error IsPaused();
    error PriceStale();
    error ConfigChanged();
    error OverAllowance();
    error Surge();
    error OverCap();
    error TooSmall();
    error ZeroAmount();
    error MinOut();
    error MaxPay();
    error NotOpen();
    error NotExpired();
    error LoanExpired();
    error ExtendTooEarly();
    error NotInSale();
    error SaleOver();
    error SaleNotOver();
    error TooManyExtensions();
    error NotBorrower();
    error BadConfig();

    event Opened(uint256 indexed id, address indexed borrower, uint256 shares, uint256 debt, uint256 fee, uint256 expiry);
    event Repaid(uint256 indexed id, address indexed payer, uint256 amount, uint256 sharesOut);
    event Extended(uint256 indexed id, uint256 paidDown, uint256 fee, uint256 expiry);
    event Forfeited(uint256 indexed id, uint256 shares, uint256 debt);
    /// @notice `paid` (never more than the debt left) was burned against lot `id`; `shares` went to the buyer.
    event Taken(uint256 indexed id, address indexed buyer, uint256 shares, uint256 paid);
    /// @notice A lot ended: `unsold` shares went to `to` (the borrower when buyers paid the debt, in that `take`; the Treasury
    /// at `close`), `loss` was reported.
    event Closed(uint256 indexed id, address to, uint256 unsold, uint256 loss);
    event LendPriceSet(uint256 price);
    event TermsSet(Terms terms);
    event LimitsSet(Limits limits);
    event Affirmed();
    event AffirmSkipped(bytes32 signed, bytes32 inForce);
    event PausedSet(bool paused);

    constructor(
        IMinterHub hub_,
        IERC20 collateral_,
        address treasury_,
        address governor_,
        uint128 lendPrice_,
        Terms memory terms_,
        Limits memory limits_
    ) GovernedByKind(governor_) {
        if (address(hub_) == address(0) || treasury_ == address(0)) revert ZeroAddress();
        if (address(collateral_).code.length == 0 || lendPrice_ == 0) revert BadConfig();
        _checkTerms(terms_);
        _checkLimits(limits_);
        hub = hub_;
        token = IERC20(IHubToken(address(hub_)).token());
        collateral = collateral_;
        treasury = treasury_;
        (lendPrice, _terms, _limits) = (lendPrice_, terms_, limits_);
        _affirmedTerms = terms_; // read by `extendWindow` only until the first affirm (price 0: no extension)
        _allowanceAt = uint40(block.timestamp); // the bucket starts empty
        emit LendPriceSet(lendPrice_);
        emit TermsSet(terms_);
        emit LimitsSet(limits_);
    }

    // ---------------------------------------------------------------- borrow

    /// @notice `open` bound to the numbers the borrower read (wave-7 panel 3 judge L3, P3): reverts ConfigChanged unless
    /// `expect == configHash()`, so nobody can apply a change and execute the Safe's signed affirm in front of her and bind
    /// her to a term, grace or sale curve she was not quoted (`minOut` bounds only the price and the fee).
    function open(uint256 shares, uint256 minOut, bytes32 expect) external returns (uint256) {
        if (expect != configHash()) revert ConfigChanged();
        return open(shares, minOut);
    }

    /// @notice Pledge `shares` for a new loan of `convertToAssets(shares) x lendPrice` imdUSD; the fee is kept out of it and
    /// the rest, at least `minOut`, sent to the caller. The only function that issues debt. Takes the numbers in force: a
    /// borrower who must not be bound to terms changed in front of her calls `open(shares, minOut, configHash())`.
    function open(uint256 shares, uint256 minOut) public nonReentrant returns (uint256 id) {
        _live();
        if (shares == 0) revert ZeroAmount();
        if (shares > type(uint128).max) revert BadConfig();
        uint256 debt = _lendable(shares);
        if (debt < _limits.minDebt) revert TooSmall();
        // P4: the bucket, then the surge stop. P3: the hub's room (its own check runs again inside `mint`).
        uint256 a = available();
        if (debt > a) revert OverAllowance();
        uint256 issued = uint256(issuedSinceAffirm) + debt;
        if (issued > _limits.surgeLimit) revert Surge();
        if (debt > hub.room(address(this))) revert OverCap();
        (_allowance, _allowanceAt) = (uint128(a - debt), uint40(block.timestamp)); // debt <= a, a uint128
        issuedSinceAffirm = uint128(issued);

        Terms memory t = _terms;
        uint256 fee = Math.mulDiv(debt, t.feeBps, 10_000, Math.Rounding.Ceil);
        if (debt - fee < minOut) revert MinOut();
        id = nextId++;
        Loan storage l = _loans[id];
        (l.borrower, l.state) = (msg.sender, OPEN);
        (l.shares, l.debt) = (uint128(shares), uint128(debt));
        l.expiry = uint40(block.timestamp + t.term);
        _copyTerms(l, t, _limits.minDebt);
        openDebt += uint128(debt);
        emit Opened(id, msg.sender, shares, debt, fee, l.expiry);

        collateral.safeTransferFrom(msg.sender, address(this), shares);
        hub.mint(address(this), debt);
        _payFee(fee);
        token.transfer(msg.sender, debt - fee);
    }

    /// @notice Burn `amount` (at most the debt: a larger amount is clamped to it) of the caller's imdUSD against loan `id`
    /// and release the same share of its collateral to the BORROWER, all of it when nothing is left to pay. Open until
    /// `forfeit`, whatever the state of governance or the hub (P1). A part left owing stays at least the loan's minimum.
    function repay(uint256 id, uint256 amount) external nonReentrant returns (uint256 sharesOut) {
        Loan storage l = _loans[id];
        if (l.state != OPEN) revert NotOpen();
        (uint256 shares, uint256 debt) = (l.shares, l.debt);
        if (amount > debt) amount = debt;
        if (amount == 0) revert ZeroAmount();
        uint256 rest = debt - amount;
        if (rest == 0) {
            (sharesOut, l.state) = (shares, DONE);
        } else {
            // Wave-6 fixed J1: only the borrower repays in part (anyone may still repay in full, P1). A stranger's partial
            // payment could take her extension away for good (the shares left lend under the minimum) or, 1 wei in front,
            // revert her own partial repayment.
            if (msg.sender != l.borrower) revert NotBorrower();
            if (rest < l.minDebt) revert TooSmall();
            sharesOut = Math.mulDiv(shares, amount, debt); // down: debt per share never rises (P9)
        }
        (l.shares, l.debt) = (uint128(shares - sharesOut), uint128(rest));
        openDebt -= uint128(amount);
        emit Repaid(id, msg.sender, amount, sharesOut);
        token.transferFrom(msg.sender, address(this), amount);
        hub.burn(amount);
        if (sharesOut != 0) collateral.safeTransfer(l.borrower, sharesOut);
    }

    /// @notice In the last min(`EXTEND_WINDOW`, term / 4) before its expiry, the borrower extends a loan by the term of the
    /// numbers `extendTerms` gives (the extension rule: the more conservative of the last affirmed and the current ones) for a new
    /// full fee, taking those terms. Open while not paused, the price is not 0 and the last affirm is at most its affirmEvery
    /// old, whatever was applied since; mints nothing. Debt above what the collateral would be lent at that price is burned
    /// here from the caller with no collateral released (`repay` releases in proportion, so it can never bring a loan back
    /// under a lowered price). The caller pays that and the fee on the debt left, at most `maxPay` together.
    function extend(uint256 id, uint256 maxPay) public nonReentrant returns (uint256 paid) {
        if (paused) revert IsPaused();
        (uint256 liveUntil, uint128 lend, Terms memory t, uint96 minDebt) = extendTerms();
        if (lend == 0 || block.timestamp > liveUntil) revert PriceStale();
        Loan storage l = _loans[id];
        if (l.state != OPEN) revert NotOpen();
        if (msg.sender != l.borrower) revert NotBorrower();
        if (block.timestamp >= l.expiry) revert LoanExpired();
        // a review before wave 6: the window scales with the term in force (a quarter of it, at most EXTEND_WINDOW), so it is always shorter
        // than the term an extension adds: a loan can never be extended twice under the same terms in one window, whatever
        // the term SET_TERMS allows (a 1-3 day term used to buy every extension at open).
        if (l.expiry - block.timestamp > _window(t.term)) revert ExtendTooEarly();
        if (l.extensions >= t.maxExtensions) revert TooManyExtensions();
        uint256 debt = l.debt;
        uint256 assets = IShareRate(address(collateral)).convertToAssets(l.shares);
        // Wave-6 W5: the minimum is checked on EVERY extension (paid down or not), as at `open`. Wave-7 panel 3 judge L4 (C12):
        // against each set WHOLE, not a mix of their fields: refused only if the extension fails under the last affirmed numbers
        // (paid down to their price, their minimum) or under the numbers in force (theirs), so an apply in front refuses it only
        // for the numbers it brings, as the affirm of them would.
        uint256 dA = Math.min(debt, Math.mulDiv(assets, _affirmedPrice, 1e18));
        uint256 dC = Math.min(debt, Math.mulDiv(assets, lendPrice, 1e18));
        if (dA < _affirmedMinDebt || dC < _limits.minDebt) revert TooSmall();
        uint256 fits = Math.mulDiv(assets, lend, 1e18);
        uint256 over = debt > fits ? debt - fits : 0;
        if (over != 0) {
            debt = fits;
            l.debt = uint128(debt);
            openDebt -= uint128(over);
        }
        // the loan keeps the higher minimum, never one above its own debt (paid down to the lower price, it may be under it)
        if (minDebt > debt) minDebt = uint96(debt);
        uint256 fee = Math.mulDiv(debt, t.feeBps, 10_000, Math.Rounding.Ceil);
        paid = over + fee;
        if (paid > maxPay) revert MaxPay();
        ++l.extensions;
        uint256 was = uint256(l.expiry) + l.grace;
        l.expiry += t.term;
        _copyTerms(l, t, minDebt);
        // Wave-6 fixed J0 (C5, P2): an extension never brings the forfeit date (expiry + grace) earlier. The grace in force is
        // taken, but never so short that expiry + grace falls under the date the loan had (the kept grace is at most the old).
        if (uint256(l.expiry) + l.grace < was) l.grace = uint32(was - l.expiry);
        emit Extended(id, over, fee, l.expiry);
        token.transferFrom(msg.sender, address(this), paid);
        if (over != 0) hub.burn(over);
        _payFee(fee);
    }

    /// @notice `extend` bound to the numbers the borrower read (wave-7 panel 3 judge L3): reverts ConfigChanged unless
    /// `expect == extendHash()`, the numbers this extension would use (a signed affirm executed in front changes them).
    function extend(uint256 id, uint256 maxPay, bytes32 expect) external returns (uint256) {
        if (expect != extendHash()) revert ConfigChanged();
        return extend(id, maxPay);
    }

    // ---------------------------------------------------------------- the end of a loan: anyone

    /// @notice After expiry + grace, put a loan's collateral up for sale. Its price falls with time from this block on.
    function forfeit(uint256 id) external nonReentrant {
        Loan storage l = _loans[id];
        if (l.state != OPEN) revert NotOpen();
        if (block.timestamp <= uint256(l.expiry) + l.grace) revert NotExpired();
        (uint128 shares, uint128 debt) = (l.shares, l.debt);
        (l.state, l.saleStart) = (SALE, uint40(block.timestamp));
        (l.lotShares, l.lotDebt) = (shares, debt);
        openDebt -= debt;
        saleDebt += debt;
        emit Forfeited(id, shares, debt);
    }

    /// @notice Buy up to `shares` of lot `id` (more than is left is clamped to it) at the price now, paying at most `maxPay`.
    /// The payment burns the lot's debt and never exceeds it (P8): a take whose price reaches the debt left pays exactly that
    /// debt for the shares it buys, and every other share goes back to the borrower here. Otherwise a partial take leaves at
    /// least 10% of the lot, and a lot sold out below its debt reports the rest lost here. `quoteTake` says what a call would do.
    /// KNOWN (wave-6 swarm J5): `shares` is absolute, so a partial take sized to leave exactly the 10% minimum reverts TooSmall
    /// after anyone takes one raw share in front (1 wei, each block). Take-all (`type(uint256).max`) is clamped and always runs.
    function take(uint256 id, uint256 shares, uint256 maxPay) external nonReentrant returns (uint256 taken, uint256 paid) {
        Loan storage l = _loans[id];
        if (l.state != SALE) revert NotInSale();
        if (block.timestamp >= uint256(l.saleStart) + l.saleLength) revert SaleOver();
        bool paysOff;
        (taken, paid, paysOff) = _quoteTake(l, shares);
        if (paid > maxPay) revert MaxPay();
        uint256 rest = l.shares - taken;
        uint256 debt = l.debt;
        uint256 loss;
        if (paysOff) {
            l.state = DONE;
        } else if (rest == 0) {
            (loss, l.state) = (debt - paid, DONE);
        } else if (rest * 10_000 < uint256(l.lotShares) * MIN_REST_BPS) {
            revert TooSmall();
        }
        (l.shares, l.debt) = paysOff || rest == 0 ? (0, 0) : (uint128(rest), uint128(debt - paid));
        saleDebt -= uint128(paysOff ? debt : paid + loss);
        emit Taken(id, msg.sender, taken, paid);
        token.transferFrom(msg.sender, address(this), paid);
        hub.burn(paid); // paid >= 1: a lot's debt is never 0 while it is in sale
        collateral.safeTransfer(msg.sender, taken);
        if (paysOff) {
            if (rest != 0) collateral.safeTransfer(l.borrower, rest);
            emit Closed(id, l.borrower, rest, 0);
        } else if (rest == 0) {
            _end(id, address(0), 0, loss);
        }
    }

    /// @notice End a lot whose sale is over (its debt not paid: a paid lot ended in its last `take`): unsold shares to the
    /// Treasury and the unpaid debt reported lost.
    function close(uint256 id) external nonReentrant {
        Loan storage l = _loans[id];
        if (l.state != SALE) revert NotInSale();
        if (block.timestamp < uint256(l.saleStart) + l.saleLength) revert SaleNotOver();
        (uint256 shares, uint256 debt) = (l.shares, l.debt);
        (l.state, l.shares, l.debt) = (DONE, 0, 0);
        saleDebt -= uint128(debt);
        collateral.safeTransfer(treasury, shares); // never 0 here: a lot sold out is DONE
        _end(id, treasury, shares, debt);
    }

    // ---------------------------------------------------------------- views

    function loan(uint256 id) external view returns (Loan memory) {
        return _loans[id];
    }

    /// @notice How long before its expiry a loan may extend now: a quarter of the last affirmed term, at most EXTEND_WINDOW
    /// (W4; the extension rule: the term an extension adds).
    function extendWindow() external view returns (uint256) {
        return _window(_affirmedTerms.term);
    }

    /// @notice The extension rule: the numbers an extension uses now, the more conservative of the last affirmed ones and the current
    /// ones: `lend` the lower lend price (0 = no extension), `t` the affirmed terms with the higher feeBps and the lower
    /// maxExtensions, `minDebt` the higher minimum. `liveUntil` = the last affirm + its affirmEvery (an apply moves neither).
    /// While nothing was applied since the last affirm, these are the numbers in force (an instant lower included).
    function extendTerms() public view returns (uint256 liveUntil, uint128 lend, Terms memory t, uint96 minDebt) {
        liveUntil = uint256(_affirmedLast) + _affirmedEvery;
        lend = lendPrice < _affirmedPrice ? lendPrice : _affirmedPrice;
        t = _affirmedTerms;
        if (_terms.feeBps > t.feeBps) t.feeBps = _terms.feeBps;
        if (_terms.maxExtensions < t.maxExtensions) t.maxExtensions = _terms.maxExtensions;
        minDebt = _limits.minDebt > _affirmedMinDebt ? _limits.minDebt : _affirmedMinDebt;
    }

    /// @notice keccak256(abi.encode(lend, t, minDebt)) of `extendTerms()`: what `extend(id, maxPay, expect)` binds.
    function extendHash() public view returns (bytes32) {
        (, uint128 lend, Terms memory t, uint96 minDebt) = extendTerms();
        return keccak256(abi.encode(lend, t, minDebt));
    }

    function terms() external view returns (Terms memory) {
        return _terms;
    }

    function limits() external view returns (Limits memory) {
        return _limits;
    }

    /// @notice The bucket now: what the daily limit alone lets a new loan be.
    function available() public view returns (uint256 a) {
        uint256 day = _limits.dailyLimit;
        a = _allowance + day * (block.timestamp - _allowanceAt) / 1 days;
        if (a > day) a = day;
    }

    /// @notice The largest debt a new loan may be now (0 while paused, stale, full or not a spoke).
    function openRoom() external view returns (uint256 r) {
        if (paused || lendPrice == 0 || block.timestamp > uint256(affirmedAt) + _limits.affirmEvery) return 0;
        r = available();
        uint256 s = _limits.surgeLimit;
        s = s > issuedSinceAffirm ? s - issuedSinceAffirm : 0;
        if (s < r) r = s;
        s = hub.room(address(this));
        if (s < r) r = s;
        if (r < _limits.minDebt) r = 0;
    }

    /// @notice What `open(shares)` would lend now, its fee, and what the borrower would receive (limits not checked).
    function quote(uint256 shares) external view returns (uint256 debt, uint256 fee, uint256 out) {
        debt = _lendable(shares);
        fee = Math.mulDiv(debt, _terms.feeBps, 10_000, Math.Rounding.Ceil);
        out = debt - fee;
    }

    /// @notice Everything left of lot `id` at the lot's price this block, BEFORE the debt clamp (P6's price; a buyer pays the
    /// lesser of this, pro rata, and the debt left: `quoteTake`).
    function price(uint256 id) external view returns (uint256) {
        Loan storage l = _loans[id];
        if (l.state != SALE) revert NotInSale();
        return Math.mulDiv(_lotPrice(l), l.shares, l.lotShares, Math.Rounding.Ceil);
    }

    /// @notice What `take(id, shares, ..)` would do at this block: shares received, imdUSD paid, and whether it pays the debt
    /// off (the rest then goes back to the borrower). `quoteTake(id, type(uint256).max)` = the most a buyer can buy and its
    /// cost. The minimum-rest rule (`TooSmall`) is not checked here.
    function quoteTake(uint256 id, uint256 shares) external view returns (uint256 taken, uint256 paid, bool paysOff) {
        Loan storage l = _loans[id];
        if (l.state != SALE || block.timestamp >= uint256(l.saleStart) + l.saleLength) revert NotInSale();
        return _quoteTake(l, shares);
    }

    /// @notice Hub obligation (d): this spoke's estimate of what backs its `used`, in imdUSD, for the keeper (never read on
    /// chain): every claim at face value. With no feed it cannot see a loss before a lot ends, and then it reports it itself;
    /// `saleDebt` is the part at risk within a sale's length (the keeper warns on it).
    function assets() external view returns (uint256) {
        return uint256(openDebt) + saleDebt;
    }

    // ---------------------------------------------------------------- the Safe: instant

    /// @notice Lower the lend price at once to min(current, `p`), dropping a pending raise. 0 is final.
    function lowerLendPrice(uint128 p) external onlyGovernor {
        _lower(p);
    }

    function _lower(uint128 p) internal {
        _clear(SET_LEND_PRICE);
        if (p < lendPrice) {
            lendPrice = p;
            emit LendPriceSet(p);
        }
    }

    /// @notice Lower the daily limit at once (the bucket never holds more than it), dropping a pending SET_LIMITS.
    function lowerDailyLimit(uint128 x) external onlyGovernor {
        _clear(SET_LIMITS);
        if (x < _limits.dailyLimit) {
            _limits.dailyLimit = x;
            emit LimitsSet(_limits);
        }
    }

    /// @notice Lower the surge limit at once, dropping a pending SET_LIMITS.
    function lowerSurgeLimit(uint128 x) external onlyGovernor {
        _clear(SET_LIMITS);
        if (x < _limits.surgeLimit) {
            _limits.surgeLimit = x;
            emit LimitsSet(_limits);
        }
    }

    /// @notice Stop new loans and extensions at once, dropping every pending proposal. Exits are untouched. UNPAUSE is 48 h.
    function pause() external onlyGovernor {
        _clear(UNPAUSE);
        _clear(SET_LEND_PRICE);
        _clear(SET_LIMITS);
        _clear(SET_TERMS);
        if (!paused) {
            paused = true;
            emit PausedSet(true);
        }
    }

    /// @notice The Safe looked at the lending numbers: new loans stay open for another `affirmEvery`, with a new surge period.
    /// Changes no price, no limit and nothing in the bucket.
    /// A review before wave 7: `h` must be `configHash()` as the Safe read it (the lend price, terms and limits in force): an affirm
    /// signed for other numbers reverts ConfigChanged, so a matured change a stranger applies in front of it is never
    /// affirmed unread. The Safe never batches `applyPending` with it: apply is anyone's (a signer's EOA, the keeper), and
    /// an affirm built for the numbers AFTER the apply passes whoever applied first, so no stranger's apply can revert it.
    function affirm(bytes32 h) external onlyGovernor {
        if (h != configHash()) revert ConfigChanged();
        _affirm();
    }

    function _affirm() internal {
        (affirmedAt, issuedSinceAffirm) = (uint40(block.timestamp), 0);
        // the extension rule: what extensions keep using through applies until the next affirm
        (_affirmedPrice, _affirmedMinDebt, _affirmedEvery) = (lendPrice, _limits.minDebt, _limits.affirmEvery);
        _affirmedLast = uint40(block.timestamp);
        _affirmedTerms = _terms;
        emit Affirmed();
    }

    /// @notice The FL Safe file in one call (wave-7 panel 3 judge L2, P6): lower the lend price as `lowerLendPrice(p)` does
    /// (always), then affirm only if `h == configHash()` after the lower. A SET_TERMS / SET_LIMITS that matured while the file
    /// was being signed and that a stranger applies in front no longer reverts the lower with the affirm: the lower lands, the
    /// affirm is skipped (`AffirmSkipped`; new loans stay closed until the Safe affirms what is in force).
    function lowerAndAffirm(uint128 p, bytes32 h) external onlyGovernor returns (bool affirmed) {
        _lower(p);
        bytes32 now_ = configHash();
        if (h != now_) {
            emit AffirmSkipped(h, now_);
            return false;
        }
        _affirm();
        return true;
    }

    /// @notice What `affirm` binds: keccak256(abi.encode(lendPrice, terms, limits)) in force now.
    function configHash() public view returns (bytes32) {
        return keccak256(abi.encode(lendPrice, _terms, _limits));
    }

    // ---------------------------------------------------------------- the Safe: 48 h

    /// @dev Run at propose and again at apply, against the numbers then in force.
    function _validate(bytes memory payload) internal view override {
        uint8 kind = abi.decode(payload, (uint8));
        if (kind == SET_LEND_PRICE) {
            (, uint128 p) = abi.decode(payload, (uint8, uint128));
            if (p <= lendPrice || uint256(p) * 10_000 > uint256(lendPrice) * MAX_RAISE_BPS) revert BadConfig();
        } else if (kind == SET_TERMS) {
            (, Terms memory t) = abi.decode(payload, (uint8, Terms));
            _checkTerms(t);
        } else if (kind == SET_LIMITS) {
            (, Limits memory x) = abi.decode(payload, (uint8, Limits));
            _checkLimits(x);
            if (x.dailyLimit < _limits.dailyLimit || x.surgeLimit < _limits.surgeLimit) revert BadConfig();
        } else if (kind == UNPAUSE) {
            if (!paused) revert BadConfig();
        } else {
            revert BadConfig();
        }
    }

    /// Wave-6 fixed J2/J3/J4: every applied change (anyone may apply it once matured) closes NEW lending until the Safe affirms
    /// again (a review before wave 7: `affirm(configHash())`, which binds the numbers in force, so the affirm is of the numbers the
    /// Safe read): a raised price, new terms or new limits lend only once the Safe has looked at them, and a stranger's apply in
    /// front of an `open` makes it revert PriceStale instead of binding the caller to terms she was not quoted. The extension rule:
    /// `extend` does not read `affirmedAt`; it keeps the last affirmed numbers where they are more conservative and their term
    /// (P13, P14), so an apply never closes it and an apply alone never lets two extensions be bought in one transaction.
    /// KNOWN (wave-7 panel 3 judge info, C5): the Safe's signed AFFIRM of a widened term, executed by the borrower between two
    /// of her own extends, buys both in one transaction; bounded as one extension under the new term (the time left after both
    /// is at most the new term + its window; each pays its fee, counts against maxExtensions, at min(lend, affirmed) price), and
    /// only from a term under 3 days. Exits (repay, forfeit, take, close) never read `affirmedAt` or the affirmed numbers.
    function _apply(bytes memory payload) internal override {
        affirmedAt = 0;
        uint8 kind = abi.decode(payload, (uint8));
        if (kind == SET_LEND_PRICE) {
            (, lendPrice) = abi.decode(payload, (uint8, uint128));
            emit LendPriceSet(lendPrice);
        } else if (kind == SET_TERMS) {
            (, _terms) = abi.decode(payload, (uint8, Terms));
            emit TermsSet(_terms);
        } else if (kind == SET_LIMITS) {
            (_allowance, _allowanceAt) = (uint128(available()), uint40(block.timestamp)); // at the old limit: no top-up
            (, _limits) = abi.decode(payload, (uint8, Limits));
            emit LimitsSet(_limits);
        } else {
            paused = false;
            emit PausedSet(false);
        }
    }

    // ---------------------------------------------------------------- internals

    /// @dev `open` only (`extend`: `extendTerms`, the extension rule).
    function _live() internal view {
        if (paused) revert IsPaused();
        if (lendPrice == 0 || block.timestamp > uint256(affirmedAt) + _limits.affirmEvery) revert PriceStale();
    }

    /// @dev imdUSD `shares` may be lent now (down). The vault's rate cannot fall and is not a market price.
    function _lendable(uint256 shares) internal view returns (uint256) {
        return Math.mulDiv(IShareRate(address(collateral)).convertToAssets(shares), lendPrice, 1e18);
    }

    function _window(uint256 term) internal pure returns (uint256 w) {
        w = term / 4;
        if (w > EXTEND_WINDOW) w = EXTEND_WINDOW;
    }

    function _copyTerms(Loan storage l, Terms memory t, uint96 minDebt) internal {
        l.grace = t.grace;
        (l.startMultipleBps, l.halfLife, l.saleLength, l.floorBps) = (t.startMultipleBps, t.halfLife, t.saleLength, t.floorBps);
        l.minDebt = minDebt;
    }

    /// @dev Hub obligation (e): the hub's reserve share of the fee, the rest to the Treasury. `open` and `extend` only.
    function _payFee(uint256 fee) internal {
        uint256 res = fee * hub.reserveShare(address(this)) / 10_000;
        if (res != 0) {
            token.approve(address(hub), res);
            hub.payReserve(res);
        }
        if (fee != res) token.transfer(treasury, fee - res);
    }

    /// @dev P8's clamp. `want` = min(shares, what is left); its cost at the lot's price per share (up). Under the debt left:
    /// that. At or over it: the buyer pays exactly the debt and gets the shares the debt buys (down, so every share is paid at
    /// least its price), at most `want`, at least one (a dust debt below one raw share's price: that share ends it).
    function _quoteTake(Loan storage l, uint256 shares) internal view returns (uint256 taken, uint256 paid, bool paysOff) {
        taken = shares < l.shares ? shares : l.shares;
        if (taken == 0) revert ZeroAmount();
        uint256 p = _lotPrice(l); // > 0: at least floorBps of a debt >= minDebt
        paid = Math.mulDiv(p, taken, l.lotShares, Math.Rounding.Ceil);
        uint256 debt = l.debt;
        if (paid >= debt) {
            uint256 k = Math.mulDiv(debt, l.lotShares, p);
            if (k < taken) taken = k == 0 ? 1 : k;
            (paid, paysOff) = (debt, true);
        }
    }

    /// @dev Hub obligation (c): the loss is reported in the transaction that ends the lot (the hub's `outstanding` for this
    /// spoke is Σ debts >= `loss`, so it moves all of it).
    function _end(uint256 id, address to, uint256 unsold, uint256 loss) internal {
        if (loss != 0) hub.reportLoss(loss);
        emit Closed(id, to, unsold, loss);
    }

    uint256 private constant RAY = 1e27;
    uint256 private constant LN2_UP = 693147180559945309417232122; // ln 2 x 1e27, rounded up

    /// @dev imdUSD for the WHOLE lot now (P6): lotDebt x startMultiple x 2^-(dt / halfLife), at least floorBps x lotDebt,
    /// rounded up: the multiplier within 3.3e-26 of the formula, the price within that plus 1 wei (the final round-up; so a
    /// relative 1e-18 needs a floor price of at least 1e18 wei, wave-6 swarm J7). 2^-(dt/h) = 2^-(n + 1) x e^(ln2 x (h - r) / h) with n, r = dt divmod h; the
    /// exponential by its series (every term positive and rounded down, so it is monotone; + 32 units = more than was lost).
    function _lotPrice(Loan storage l) internal view returns (uint256 p) {
        uint256 debt = l.lotDebt;
        p = Math.ceilDiv(debt * l.floorBps, 10_000);
        uint256 h = l.halfLife;
        uint256 dt = block.timestamp - l.saleStart;
        uint256 n = dt / h;
        if (n >= 32) return p; // the terms' bounds put the price at the floor long before
        uint256 y = Math.ceilDiv(LN2_UP * (h - dt % h), h);
        uint256 s = RAY + 32;
        uint256 term = RAY;
        for (uint256 k = 1; term != 0; ++k) {
            term = term * y / (k * RAY);
            s += term;
        }
        // debt < 2^128, startMultipleBps < 2^19, s < 2^91
        uint256 q = Math.ceilDiv(debt * l.startMultipleBps * s, (2 * RAY * 10_000) << n);
        if (q > p) p = q;
    }

    function _checkTerms(Terms memory t) internal pure {
        if (
            t.term < 1 days || t.term > 90 days || t.grace < 12 hours || t.grace > 14 days || t.feeBps == 0 || t.feeBps > 1_000
                || t.maxExtensions > 12 || t.startMultipleBps < 10_000 || t.startMultipleBps > 500_000
                || t.halfLife < 1 hours || t.halfLife > 7 days || t.saleLength < 1 days || t.saleLength > 30 days
                || t.floorBps < 2_500 || t.floorBps > 10_000
        ) revert BadConfig();
        // The price reaches the floor at least one half-life before the sale ends.
        uint256 n = t.saleLength / t.halfLife;
        if (n == 0 || (uint256(t.startMultipleBps) >> (n > 33 ? 32 : n - 1)) > t.floorBps) revert BadConfig();
    }

    function _checkLimits(Limits memory x) internal pure {
        if (x.minDebt < 1e18 || x.minDebt > 10_000e18 || x.affirmEvery < 1 days || x.affirmEvery > 14 days) revert BadConfig();
    }
}
