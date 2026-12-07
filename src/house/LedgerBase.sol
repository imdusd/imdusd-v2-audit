// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {TransientReentrancyGuard} from "../TransientReentrancyGuard.sol";
import {ImdUSD} from "../ImdUSD.sol";
import {ParametersBase} from "./ParametersBase.sol";
import {Parameters} from "./Parameters.sol";
import {Pricer} from "./Pricer.sol";
import {Join} from "./Join.sol";
import {SortedPositions} from "./SortedPositions.sol";
import {IERC4626Min} from "./interfaces/IERC4626Min.sol";
import {PositionNFT} from "./PositionNFT.sol";
import {Adjust, IHolderJoin} from "./interfaces/IPositions.sol";
import {IMinterHub} from "../hub/IMinterHub.sol";

interface IRateSource {
    function rate() external view returns (uint256);
    /// @dev The highest rate the source ever accepted (RateFeed.highRate): a return to it is not new value.
    function highRate() external view returns (uint256);
}

interface IPulse {
    function poke() external;
    function inGrace() external view returns (bool);
}

interface ISavingsAssets {
    /// @dev The vault's assets less this block's deposits (SavingsVault.settledAssets): the flash-proof uptake figure.
    function settledAssets() external view returns (uint256);
    /// @dev Fold arrivals into the vesting stream (SavingsVault.sync), so vesting starts at arrival.
    function sync() external;
}

/// @notice What the Ledger calls on the edge Backstop sleeve.
interface IEdgeSleeve {
    function sync() external;
    function noteOwed() external;
    function edgeCapacity(bytes32 ilk, uint256 inAuction) external view returns (uint256);
}

/// @notice The Liquidator's running total of edge-type debt under a live mark.
interface IEdgeAuctions {
    function edgeInAuction() external view returns (uint256);
}

/// @dev An auction type's join: void the position's auction, if it is healthy or has no debt.
interface IAuctionJoin {
    function cancel(uint256 id) external;
}

interface IRevenueMeter {
    function noteRevenue(bytes32 ilk, uint256 amount) external;
}

/// @notice Shared state, events and helpers of the Ledger and its settlement module (size split). The
/// Ledger delegate-calls LedgerSettlement for redemption, liquidation and write-off: one fixed module, deployed by the
/// Ledger's own constructor with the same immutables, so both run the same helpers on the same storage. Nothing is
/// upgradeable.
///
/// Positions by id: collateral of one type, debt, a borrower-set rate. Mints and burns imdUSD.
/// The Redeemer and Liquidator act on positions only through the module functions here.
///
/// POSITIONS ARE ACCOUNTS. Each position is an ERC-721 of `nft` (PositionNFT), any number per owner and type, its whole
/// state under its id (a transfer carries the rate, cooldown and premium rate). Ids are counterfactual:
/// `positionId(owner, ilk, salt)` is known before the position exists, so a batch (EIP-5792), a signature or a contract can
/// name it in advance; `open` creates it on first use (for the caller), `PositionNFT.openFor` for a signer. The owner can do anything;
/// an operator only what the owner granted on the NFT (ADD, REPAY, SET_RATE, WITHDRAW / BORROW to the owner, WITHDRAW_ANY /
/// BORROW_ANY to any address). Anyone may add collateral to (`addFor`) or repay (`repayFor`) any position.
/// HOLDER-BOUND TYPES (a join that is its own token: seats). Their units follow the seats' holder, so collateral of such a
/// position comes only from its owner and leaves only to its owner, and a transfer moves the seats (`IHolderJoin`).
///
/// INTEREST. Each position accrues simple interest at its own annual rate on its recorded
/// debt since its last touch. The type keeps `weighted = Σ debt_i * rate_i`, so the interest the whole
/// type has accrued is `weighted * dt` and is minted to the Treasury on every touch without visiting
/// each position (Liquity v2's aggregate pattern). The aggregate rounds UP and each position rounds
/// down, so the type's recorded debt is never below the sum of its positions'.
///
/// SUPPLY (invariant): at rest,
///   token.totalSupply() == Σ ilk.debt + Σ ilk.badDebt + reserveBacked + hub.totalUsed − hub.totalCovered (Σ used − covered)
///                          + bridge.received − bridge.sent   (ImdBridge's cumulative mints and burns on this chain)
/// Every function below moves the two sides together.
///
/// YIELD. For a type with a `yieldRate`, a position with debt pays down that debt from its
/// collateral's yield: on every touch (and on `harvest`) the shares that are pure yield since the last
/// harvest, measured at the CAPPED share rate, move to the Treasury; 1 - yieldFee of their value is
/// credited against the debt. The debt so cancelled is now backed by the Treasury's shares instead of a
/// position, which is `reserveBacked`. A position with no debt keeps its yield (its high-water mark just
/// follows the rate), so no yield is ever taken from a period with nothing to repay.
abstract contract LedgerBase is TransientReentrancyGuard {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;

    struct Position {
        uint128 collateral;
        uint128 debt; // recorded at lastUpdate
        uint64 rate; // annual, 1e18
        uint40 lastUpdate; // uint40 (to year 36812): room for ilkIndex in this slot, which every open writes (gas review)
        uint40 lastRateChange;
        uint64 premiumRate; // the rate before the last rate change: debt added inside the cooldown pays 7 days of it
        uint16 ilkIndex; // 1 + the position's type's index in `_ilkList`; 0 = no such position (gas review)
        // In slot 2 with the fields above, which every open writes (audit wave 3, info: in slot 3 beside `yieldMark`, an open on a
        // non-yield type created an 8th slot once the type's riskVersion was non-zero).
        uint32 version; // liquidation-risk version bound at the last risk-increasing action
        uint192 yieldMark; // capped share rate at the last harvest (high-water mark)
    }

    struct IlkState {
        uint128 debt; // Σ position debt incl. interest accrued to lastAccrual
        uint128 collateral;
        uint256 weighted; // Σ debt_i * rate_i (1e36)
        uint64 lastAccrual;
        uint128 badDebt; // debt liquidation could not cover, still in circulation
    }

    // PositionNFT's rights (kept equal to its constants)
    uint8 internal constant RIGHT_ADD = 1;
    uint8 internal constant RIGHT_REPAY = 2;
    uint8 internal constant RIGHT_SET_RATE = 4;
    uint8 internal constant RIGHT_WITHDRAW = 8;
    uint8 internal constant RIGHT_BORROW = 16;
    uint8 internal constant RIGHT_WITHDRAW_ANY = 32;
    uint8 internal constant RIGHT_BORROW_ANY = 64;

    uint256 public constant YEAR = 365 days;
    uint256 public constant MAX_RATE = 1e18; // 100% a year
    /// @dev Changing your rate within this long of your last change pays this long of interest at the OLD rate on the
    /// debt (either direction, as Liquity v2: a free raise would spike the type's average and tax every newcomer's
    /// upfront fee, and raise-ahead-of-a-redemption would be free). Debt added inside the cooldown pays the
    /// same on the added amount at `premiumRate` (the rate before the change), so a dust reopen followed by a top-up
    /// costs what one reopen does. A position's rate and `lastRateChange` survive a repayment (or redemption) to
    /// zero, so reopening the SAME id at another rate inside the cooldown pays the premium (a flash mint cannot launder a
    /// rate drop on that id). A fresh id (another salt) starts with no cooldown: moving the collateral there and borrowing
    /// at a lower rate pays only the upfront fee, 7 days at the type's average rate, which on a type with no other debt
    /// is the borrower's own new rate.
    uint256 public constant RATE_COOLDOWN = 7 days;
    /// @notice `writeOff` needs the custody worthless at two readings this far apart, the first no older than the window:
    /// an issuer's burn-then-reissue inside an hour writes nothing off. 1 h = a keeper's polling horizon and well
    /// inside the 4663 Pulse grace; the debt keeps accruing on a worthless type meanwhile, which is all the delay costs.
    uint256 public constant WRITEOFF_DELAY = 1 hours;
    uint256 public constant WRITEOFF_WINDOW = 7 days;
    /// @notice The longest gap between two worthless readings that `writeOff` still treats as one stretch (audit wave 5,
    /// medium): a longer gap re-arms, because the custody may have been reissued and burned again unseen in it.
    uint256 public constant WRITEOFF_STEP = 15 minutes;
    /// @notice The least of each accrual savers get while there are any: the effective share scales with uptake
    /// between this floor and `Parameters.savingsShare`.
    uint256 public constant SAVINGS_FLOOR = 0.05e18;

    ImdUSD public immutable token;
    Parameters public immutable params;
    Pricer public immutable pricer;
    SortedPositions public immutable sorted;
    PositionNFT public immutable nft;
    address public immutable treasury;
    address public immutable wirer;
    /// @notice The chain's sequencer-outage grace, poked on every accrual; zero on chains that do not use one (mainnet).
    IPulse public immutable pulse;

    address public liquidator;

    mapping(uint256 id => Position) internal _positions;
    /// @dev The collateral types positions were created for, in first-use order. A position records 1 + its type's index here
    /// in its own third slot (`Position.ilkIndex`, written on open anyway) instead of a slot of its own (gas review:
    /// one storage slot fewer per open, 110k gas at Glamsterdam prices). `ilkOf(id)` reads it back.
    bytes32[] internal _ilkList;
    mapping(bytes32 ilk => uint16) internal _ilkIndex;
    mapping(bytes32 ilk => IlkState) public ilkState;

    /// @notice imdUSD whose position debt was repaid by harvested yield now held by the Treasury.
    uint256 public reserveBacked;
    /// @notice Σ ilkState.badDebt over every type: what liquidation could not cover and nobody has burned yet.
    uint256 public totalBadDebt;
    /// @notice When `writeOff` first saw `ilk`'s custody worth nothing (0 = not seen, or seen worth something since).
    mapping(bytes32 ilk => uint256) public worthlessSince;
    /// @notice The latest reading at which `writeOff` saw `ilk`'s custody worth nothing (wave 5; appended: storage layout).
    /// A keeper's next reading must land within WRITEOFF_STEP of it, or it re-arms; the write-off lands at the first reading
    /// at or after `worthlessSince + WRITEOFF_DELAY`.
    mapping(bytes32 ilk => uint256) public worthlessLast;
    /// @notice HOUSE: interest accrued and not yet collected, booked, never minted. The edge sleeve's premium
    /// share and the rest (the Treasury's, less the hub reserve share at collection). Identity B6, at rest:
    /// Σ debt + Σ badDebt + reserveBacked == hub outstanding of this spoke + bookedEdge + bookedTreasury.
    uint256 public bookedEdge;
    uint256 public bookedTreasury;

    /// @dev Set by Ledger.reportLoss around the bad-debt cover (read by the edge sleeve and the Treasury, and by the settlement
    /// module, which shares this transient storage through delegatecall).
    uint256 internal constant T_REPORTING = 0x5d2c7a1e9b3f4c6d8e0a2b4c6d8e0f1a3b5c7d9e1f2a4b6c8d0e2f4a6b8c0d01;

    /// @dev a review before wave 6: no bad debt is booked while a report's cover runs. A hooked collateral transfer inside
    /// the cover could otherwise liquidate a position whose loss the outer report then clears past the sleeve.
    error InReport();

    function _notInReport() internal view {
        uint256 r;
        assembly ("memory-safe") {
            r := tload(T_REPORTING)
        }
        if (r != 0) revert InReport();
    }

    error Unauthorized();
    /// @notice Unbacked supply (`unbacked()`) is past `Parameters.unbackedBrake` of the circulating supply: no new debt on
    /// any type until cover (`Treasury.coverBadDebt`, anyone's `cover`) brings it back under.
    error Braked(uint256 unbacked, uint256 allowed);
    error AlreadyWired();
    error UnknownIlk();
    error RateOutOfRange();
    error NotPriced();
    error Unhealthy();
    error CeilingExceeded();
    error DustDebt();
    error InsufficientCollateral();
    error NoDebt();
    error NotYieldBearing();
    error ExcessRepayment();
    error ChainLineExceeded();
    error GroupLineExceeded();
    error NotWorthless();
    error WriteOffTooSoon(uint256 at);
    /// @notice A seizure (writeOff) inside the Pulse's sequencer grace (wave 5): it waits, as liquidation and redemption do.
    error SequencerGrace();
    error UpfrontFeeTooHigh(uint256 fee);
    error UnknownPosition();
    error WrongType();
    error HolderBound();
    error NotOwner();
    /// @notice The summed debt of the edge types would exceed what the edge sleeve stands behind.
    error EdgeCapacityExceeded(uint256 debt, uint256 capacity);

    event Opened(uint256 indexed id, bytes32 indexed ilk, address indexed owner, uint256 salt);
    event Adjusted(uint256 indexed id, bytes32 indexed ilk, int256 dCollateral, int256 dDebt, uint256 debt);
    event RateSet(uint256 indexed id, bytes32 indexed ilk, uint256 rate, uint256 premium);
    event Harvested(uint256 indexed id, bytes32 indexed ilk, uint256 shares, uint256 credit);
    event InterestMinted(bytes32 indexed ilk, uint256 amount);
    event Liquidated(uint256 indexed id, bytes32 indexed ilk, uint256 repaid, uint256 seized, uint256 badDebt);
    event Covered(bytes32 indexed ilk, uint256 amount);
    event UpfrontFee(uint256 indexed id, bytes32 indexed ilk, uint256 fee);
    event Retired(uint256 amount);
    /// @notice HOUSE: `amount` of a type's bad debt left these books into the hub; `cancelled` of it was booked interest.
    event LossReported(bytes32 indexed ilk, uint256 amount, uint256 cancelled);

    constructor(
        ImdUSD token_,
        Parameters params_,
        Pricer pricer_,
        address treasury_,
        address wirer_,
        IPulse pulse_,
        SortedPositions sorted_,
        PositionNFT nft_
    ) {
        token = token_;
        pulse = pulse_;
        params = params_;
        pricer = pricer_;
        treasury = treasury_;
        wirer = wirer_;
        sorted = sorted_;
        nft = nft_;
    }

    /// @notice Supply nothing backs: Σ bad debt less the imdUSD the Treasury holds and could burn against it
    /// (`Treasury.coverBadDebt`). The loss absorber of last resort is the holder: the Treasury's other assets reach bad
    /// debt only through a Safe sale. Ops alert on any non-zero reading; the brake acts on it.
    /// Day 1: plus what the minter hub reports unbacked (its spokes' reported and marked losses less its
    /// reserve). The Treasury's balance offsets only this Ledger's own bad debt: core borrowers' interest is not spent on a
    /// spoke's loss automatically. The hub is found through the token, so a loss there brakes new debt here.
    function unbacked() public view returns (uint256) {
        uint256 bad = totalBadDebt;
        uint256 cover_ = token.balanceOf(treasury);
        return bad > cover_ ? bad - cover_ : 0;
    }


    // ================================================================ internals

    /// @dev The type's quote, or an unpriced one if a feed reverts outright: repayment and deposits never need a price, so
    /// a broken feed must not block them. Everything that needs a price checks `priced`/`borrowable` and still refuses.
    /// NEW DEBT WAITS OUT THE SEQUENCER GRACE (fixed before audit wave 5, Aave's sentinel): on a chain with a Pulse, `borrowable` reads
    /// false while the chain is down or inside the grace after it (`inGrace` also counts a silence no poke has ended yet),
    /// so a borrow, a withdrawal that leaves debt and a charged rate change are refused as seizure and redemption are;
    /// repayment, deposits and debt-free actions never read `borrowable`.
    function _quote(bytes32 ilk) internal view returns (Pricer.Quote memory q) {
        try pricer.quote(ilk) returns (Pricer.Quote memory got) {
            q = got;
        } catch {}
        if (address(pulse) != address(0) && pulse.inGrace()) q.borrowable = false;
    }

    /// @notice The collateral type of a position (zero: no such position).
    function ilkOf(uint256 id) public view returns (bytes32) {
        uint256 i = _positions[id].ilkIndex;
        return i == 0 ? bytes32(0) : _ilkList[i - 1];
    }

    function _ilkOf(uint256 id) internal view returns (bytes32 ilk) {
        ilk = ilkOf(id);
        if (ilk == bytes32(0)) revert UnknownPosition();
    }

    function _config(bytes32 ilk) internal view returns (ParametersBase.Config memory c) {
        c = params.config(ilk);
        if (c.token == address(0)) revert UnknownIlk();
    }

    function _accrue(bytes32 ilk, IlkState storage s) internal {
        if (address(pulse) != address(0)) pulse.poke();
        uint256 dt = block.timestamp - s.lastAccrual;
        if (dt == 0) return;
        s.lastAccrual = uint64(block.timestamp);
        if (s.weighted == 0) return;
        uint256 interest = Math.mulDiv(s.weighted, dt, YEAR * 1e18, Math.Rounding.Ceil);
        s.debt += interest.toUint128();
        _mintInterest(ilk, interest);
        emit InterestMinted(ilk, interest);
    }

    /// @dev HOUSE: interest is BOOKED, never minted (B1). The edge sleeve's premium share of an edge type's
    /// interest is booked for it, the rest for the Treasury; `_collect` pays both out of what payers bring. The savers' branch
    /// is gone: the house has no savings vault, and a mint here would make every accrual (so every repay) revert.
    function _mintInterest(bytes32 ilk, uint256 amount) internal {
        uint256 toEdge = params.edgeIlk(ilk) ? Math.mulDiv(amount, params.edgePremium(), 1e18) : 0;
        if (toEdge > amount) toEdge = amount;
        bookedEdge += toEdge;
        bookedTreasury += amount - toEdge;
    }

    /// @dev HOUSE: the hub this spoke mints through (the token's hub minter).
    function _hub() internal view returns (IMinterHub) {
        return IMinterHub(token.hub());
    }

    /// @dev Goal-2 M05-1/2/3: after every change to a type's booked bad debt (liquidation, write-off, cover, report) the edge
    /// sleeve records whether a first-loss wait opened or ended, in the same transaction (`Backstop.noteOwed`).
    function _noteOwed() internal {
        address edge = params.edgeBackstop();
        if (edge != address(0)) IEdgeSleeve(edge).noteOwed();
    }

    /// @dev HOUSE: every repayment and liquidation payment (cover and retire burn: Ledger._burnAgainst). Pull `amount` from `from` (an
    /// allowance or a permit; never a hub mint), then the booked interest first (O11): the edge sleeve's share to it, the
    /// hub's reserve share of what was collected by `payReserve`, the rest to the Treasury; the remainder burns through
    /// `hub.burn`, at most the hub's outstanding for this spoke by identity B6.
    function _collect(bytes32 ilk, address from, uint256 amount) internal {
        if (amount == 0) return;
        IERC20(address(token)).safeTransferFrom(from, address(this), amount);
        IMinterHub hub = _hub();
        uint256 e = Math.min(amount, bookedEdge);
        uint256 t = Math.min(amount - e, bookedTreasury);
        if (amount > e + t) hub.burn(amount - e - t);
        bookedEdge -= e;
        bookedTreasury -= t;
        address edge = params.edgeBackstop();
        if (edge == address(0)) (e, t) = (0, e + t); // no sleeve named now: its share is the Treasury's
        uint256 r = Math.min(t, Math.mulDiv(e + t, hub.reserveShare(address(this)), 10_000));
        if (e != 0) {
            IERC20(address(token)).safeTransfer(edge, e);
            IEdgeSleeve(edge).sync(); // streams over 7 days; a no-op inside an open bid (the next sync() streams it)
        }
        if (r != 0) {
            token.approve(address(hub), r);
            hub.payReserve(r);
        }
        if (t > r) {
            IERC20(address(token)).safeTransfer(treasury, t - r);
            IRevenueMeter(treasury).noteRevenue(ilk, t - r);
        }
    }

    /// @dev amount x average rate x RATE_COOLDOWN / YEAR, rounded up. Average = Σ debt_i rate_i / the type's debt (recorded
    /// at the last accrual, so marginally below the exact figure); `ownRate` when the type has no borrower. "No borrower"
    /// is `weighted == 0`, not `debt == 0`: the type's debt keeps a rounding residue after its last position closes
    /// (the aggregate rounds up, each position down), which would otherwise read as an average of zero.
    /// `harvested`: what this call's harvest took off `s.debt` so far. `s.weighted` moves only when the position is recorded,
    /// so without it a borrower harvested to nothing divides by zero, or by a residue.
    function _upfrontFee(IlkState storage s, uint256 amount, uint256 ownRate, uint256 harvested) internal view returns (uint256) {
        uint256 avg = s.weighted == 0 ? ownRate : s.weighted / (s.debt + harvested);
        return _premium(amount, avg);
    }

    /// @dev RATE_COOLDOWN of interest on `amount` at `rate`, rounded up.
    function _premium(uint256 amount, uint256 rate) internal pure returns (uint256) {
        return Math.mulDiv(amount, rate * RATE_COOLDOWN, YEAR * 1e18, Math.Rounding.Ceil);
    }

    /// @dev HOUSE brake (B8): no new debt while the hub holds any uncovered loss for this spoke (reported and not covered,
    /// or the Safe's mark on it), nor while bad debt is booked here and not yet reported (a liquidation's own
    /// report is best effort, so a loss it could not report brakes here until `reportLoss` moves it). Cover at the hub (or
    /// LOWER_MARK) releases it.
    function _checkBrake() internal view {
        (uint256 bad, uint256 mark) = _hub().lossOf(address(this));
        if (mark > bad) bad = mark;
        if (totalBadDebt > bad) bad = totalBadDebt;
        if (bad != 0) revert Braked(bad, 0);
    }

    function _debtOf(Position storage p) internal view returns (uint256) {
        uint256 d = p.debt;
        if (d == 0) return 0;
        return d + Math.mulDiv(d, uint256(p.rate) * (block.timestamp - p.lastUpdate), YEAR * 1e18);
    }

    /// @dev Write the position's new recorded debt and rate, and move the type's weighted sum with it.
    function _record(
        IlkState storage s,
        Position storage p,
        uint256 oldDebt,
        uint256 oldRate,
        uint256 newDebt,
        uint256 newRate
    ) internal {
        s.weighted = s.weighted - oldDebt * oldRate + newDebt * newRate;
        p.debt = newDebt.toUint128();
        p.rate = newRate.toUint64();
        p.lastUpdate = uint40(block.timestamp);
    }

    /// @dev Pay `debt` down from yield accrued since `p.yieldMark` (see the contract docstring). Returns
    /// the new debt. Does not write `p.debt`; the caller records it. Skips when unpriced.
    /// The fee is the position's BOUND yieldFee (goal audit GLP-2): a matured raise reaches an open position's yield only once
    /// its version binds (RISK_GRACE later); every touch before that settles the yield at the old fee. The PRICE is bound the
    /// same way: the quote at the bound record's skew, never the stored one (`q` only gates `priced`).
    function _harvest(
        bytes32 ilk,
        uint256 id,
        ParametersBase.Config memory c,
        Pricer.Quote memory q,
        IlkState storage s,
        Position storage p,
        uint256 debt
    ) internal returns (uint256) {
        if (c.yieldRate == address(0)) return debt;
        uint256 rateNow = IRateSource(c.yieldRate).rate();
        uint256 mark = p.yieldMark;
        if (rateNow == 0) return debt;
        if (debt == 0 || mark == 0 || p.collateral == 0) {
            // Nothing to pay: the mark follows the rate, never below the source's accepted high (FG-3), never down.
            uint256 h = _freshMark(c.yieldRate, rateNow);
            if (h > mark) p.yieldMark = uint192(h);
            return debt;
        }
        if (rateNow <= mark) return debt; // a loss is never harvested; the mark holds
        if (!q.priced) return debt; // keep the mark: harvest later at a trustworthy price
        // The price, like the fee, is the position's BOUND one (`_liqQuote`'s quote), whoever touches it: anyone's `harvest`,
        // a redemption's harvest, an `addFor`/`repayFor`, a relayed signature, the owner's own adjust, a liquidation. So the
        // harvest always lands exactly where liquidation health simulated it (`_afterHarvest`), and between a governed apply
        // and the end of RISK_GRACE no touch can move an untouched position across its bound record's line (before this fix a
        // stranger's harvest priced the yield at the STORED skew's low, which after a skew raise could credit less than the
        // liquidation view and flip the position inside the grace). The bound quote is read through a try, like `_quote`: its
        // feed and trait reads depend on the skew (house: `FeedTraits.converged` only when the legs agree at it; core: the
        // peg aggregator under `agree`), so at a bound skew other than the stored one it can revert or read unpriced where
        // `q` did not. Then the mark is kept (no harvest this time), exactly as for an unpriced `q`: a repay, a deposit, a
        // harvest, an `addFor`/`repayFor` or a rate change never needs a price, so this read never blocks one. Liquidation
        // views read the same bound quote directly and revert in that state, so no view disagrees with a skipped harvest.
        ParametersBase.LiqRisk memory lr = params.boundRisk(ilk, p.version);
        uint256 price;
        try pricer.quoteAt(ilk, lr.skew) returns (Pricer.Quote memory b) {
            if (!b.priced) return debt;
            price = b.low;
        } catch {
            return debt;
        }
        (uint256 taken, uint256 credit) = _yieldTake(p.collateral, mark, rateNow, price, lr.yieldFee, debt);
        p.yieldMark = uint192(rateNow);
        if (credit == 0) return debt;
        p.collateral -= taken.toUint128();
        s.collateral -= taken.toUint128();
        s.debt -= credit.toUint128();
        reserveBacked += credit;
        Join(c.join).exit(treasury, taken);
        emit Harvested(id, ilk, taken, credit);
        return debt - credit;
    }

    /// @dev The harvest's arithmetic: the yield shares since `mark` leave (`taken`) and (1 - fee) of their worth at `price`
    /// pays the debt (`credit`, at most `debt`; only the shares that pay it leave when it binds).
    function _yieldTake(uint256 collateral, uint256 mark, uint256 rateNow, uint256 price, uint256 fee, uint256 debt)
        internal
        pure
        returns (uint256 taken, uint256 credit)
    {
        uint256 yieldShares = Math.mulDiv(collateral, rateNow - mark, rateNow);
        uint256 net = Math.mulDiv(Math.mulDiv(yieldShares, price, 1e18), 1e18 - fee, 1e18);
        credit = Math.min(net, debt);
        taken = credit == net ? yieldShares : Math.mulDiv(yieldShares, credit, net, Math.Rounding.Ceil);
    }

    /// @dev Collateral and debt as `_harvest` would leave them now (a view twin; same skips). Liquidation health is measured
    /// on this state (audit wave 1, panel 1): otherwise a third party's harvest could turn a healthy position liquidatable at an
    /// unchanged price (below 1/(1 - yieldFee) the fee lowers the ratio), and a position its own harvest heals could be
    /// liquidated by a keeper that simply does not harvest.
    function _afterHarvest(ParametersBase.Config memory c, uint256 yieldFee, Pricer.Quote memory q, Position storage p)
        internal
        view
        returns (uint256 collateral, uint256 debt)
    {
        collateral = p.collateral;
        debt = _debtOf(p);
        if (c.yieldRate == address(0) || !q.priced || debt == 0 || collateral == 0) return (collateral, debt);
        uint256 rateNow = IRateSource(c.yieldRate).rate();
        uint256 mark = p.yieldMark;
        if (rateNow == 0 || mark == 0 || rateNow <= mark) return (collateral, debt);
        (uint256 taken, uint256 credit) = _yieldTake(collateral, mark, rateNow, q.low, yieldFee, debt);
        if (credit == 0) return (collateral, debt);
        return (collateral - taken, debt - credit);
    }

    /// @dev A deposit while the mark lags the rate (harvest skipped because unpriced) must not let the new
    /// shares be harvested for yield they never earned: the new shares join at a fresh mark `h` (`_freshMark`) and the
    /// position's mark becomes the share-weighted one, so its unharvested yield is unchanged: mark' = h - old x (h - mark) /
    /// (old + added). Goal audit 2 FG-3: `h` was the rate, so new shares deposited while the rate read below its accepted high
    /// were harvested on the return to it.
    function _blendMark(address rateSource, Position storage p, uint256 added) internal {
        uint256 rateNow = IRateSource(rateSource).rate();
        uint256 mark = p.yieldMark;
        if (rateNow == 0 || mark == 0) return;
        uint256 h = _freshMark(rateSource, rateNow);
        if (h <= mark) return;
        uint256 old = p.collateral;
        p.yieldMark = uint192(h - Math.mulDiv(old, h - mark, old + added));
    }

    /// @dev The mark shares get when they join a position (its first mark, a debt-free or emptied position, a deposit):
    /// max(rate, the source's accepted high). Goal audit 2 FG-3: a return from a dip below the high is not
    /// yield, so a position marked in the dip (a Chainlink rate answer reading low inside skew) paid yieldFee on the whole
    /// return. Trade-off (stated): after a REAL loss, nothing is harvested until the rate passes the old high again.
    function _freshMark(address rateSource, uint256 rateNow) internal view returns (uint256) {
        uint256 high = IRateSource(rateSource).highRate();
        return high > rateNow ? high : rateNow;
    }

    /// @dev The chain's global cap and the borrowing type's group cap (stock + SGOV debt within 25% of the
    /// chain line), checked only where debt is created: Σ recorded debt + bad debt over every type (over the group's types) must
    /// stay within `Parameters.chainLine` when the chain is capped (within the group's line when the type is in a group). Kept
    /// out of storage (one loop over the few types, on the borrow path only) so no other path changes.
    function _checkLines(bytes32 ilk) internal view {
        (bool capped, uint256 line) = params.chainCap();
        (uint8 group, uint256 gLine) = params.groupCap(ilk);
        if (!capped && group == 0) return;
        uint256 n = params.ilkCount();
        uint256 total;
        uint256 inGroup;
        for (uint256 i; i < n; ++i) {
            bytes32 k = params.ilks(i);
            IlkState storage t = ilkState[k];
            uint256 d = uint256(t.debt) + t.badDebt;
            total += d;
            if (group != 0 && params.groupOf(k) == group) inGroup += d;
        }
        if (capped && total > line) revert ChainLineExceeded();
        if (inGroup > gLine && group != 0) revert GroupLineExceeded();
    }

    /// @dev The SUM of every edge type's debt (incl. bad debt) stays within what the edge sleeve stands behind
    /// for the borrowing type, less the edge debt under a live mark. Checked only where an edge type's debt is created.
    function _checkEdge(bytes32 ilk) internal view {
        if (!params.edgeIlk(ilk)) return;
        uint256 n = params.edgeIlkCount();
        uint256 sum;
        for (uint256 i; i < n; ++i) {
            IlkState storage t = ilkState[params.edgeIlks(i)];
            sum += uint256(t.debt) + t.badDebt;
        }
        uint256 cap = IEdgeSleeve(params.edgeBackstop()).edgeCapacity(ilk, IEdgeAuctions(liquidator).edgeInAuction());
        if (sum > cap) revert EdgeCapacityExceeded(sum, cap);
    }

    /// @dev Partial liquidation to the type's target (Aave v4's target health factor): the debt `x` to repay so
    /// that (C - x(1+chop)/P) P >= T (D - x), T = mat + targetBuffer, i.e. x = (T D - C P) / (T - 1 - chop), rounded up.
    /// Returns `debt` (close in full) when the type closes in full (buffer 0), the collateral cannot pay the full debt plus
    /// penalty, the target is not above 1 + chop (no repayment can raise the ratio then), or the remainder would be dust.
    function _liquidationNeed(
        uint256 collateral,
        uint256 debt,
        uint256 price,
        uint256 mat,
        uint256 chop,
        uint256 buffer,
        uint256 dust
    ) internal pure returns (uint256) {
        if (buffer == 0 || debt == 0) return debt;
        if (Math.mulDiv(Math.mulDiv(debt, 1e18, price), 1e18 + chop, 1e18, Math.Rounding.Ceil) > collateral) return debt;
        uint256 t = mat + buffer;
        if (t <= 1e18 + chop) return debt;
        uint256 owed = Math.mulDiv(debt, t, 1e18, Math.Rounding.Ceil);
        uint256 worth = Math.mulDiv(collateral, price, 1e18);
        if (owed <= worth) return 0; // already at the target: nothing to take
        uint256 need = Math.mulDiv(owed - worth, 1e18, t - 1e18 - chop, Math.Rounding.Ceil);
        if (need >= debt || debt - need < dust) return debt;
        return need;
    }

    /// @dev What a liquidation of `p` reads (goal audit GLP-1/2/3): the record its version binds now (mat, chop,
    /// skew, yieldFee, buffer, dust; the quote's live mat on an NHI-linked type) and the quote at that record's skew.
    function _liqQuote(bytes32 ilk, Position storage p)
        internal
        view
        returns (ParametersBase.LiqRisk memory lr, Pricer.Quote memory q)
    {
        lr = params.boundRisk(ilk, p.version);
        q = pricer.quoteAt(ilk, lr.skew);
        if (lr.mat == 0) lr.mat = uint64(q.mat);
    }

    function _healthy(uint256 collateral, uint256 debt, uint256 price, uint256 mat) internal pure returns (bool) {
        if (debt == 0) return true;
        return Math.mulDiv(collateral, price, 1e18) >= Math.mulDiv(debt, mat, 1e18, Math.Rounding.Ceil);
    }

    /// @dev Keep the redemption order equal to {positions with recorded debt}, sorted by rate.
    function _relist(
        bytes32 ilk,
        uint256 id,
        bool listed,
        bool has,
        bool rateChanged,
        uint256 prevHint,
        uint256 nextHint
    ) internal {
        uint64 rate = _positions[id].rate;
        if (!listed && has) sorted.insert(ilk, id, rate, prevHint, nextHint);
        else if (listed && !has) sorted.remove(ilk, id);
        else if (listed && has && rateChanged) sorted.reinsert(ilk, id, rate, prevHint, nextHint);
    }}
