// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ImdUSD} from "../ImdUSD.sol";
import {ParametersBase} from "./ParametersBase.sol";
import {Parameters} from "./Parameters.sol";
import {Pricer} from "./Pricer.sol";
import {Join} from "../Join.sol";
import {SortedPositions} from "../SortedPositions.sol";
import {PositionNFT} from "../PositionNFT.sol";
import {IMinterHub} from "../hub/IMinterHub.sol";
import {ParametersCommon} from "../common/ParametersCommon.sol";
import {LedgerCommon, IPulse, IRateSource, IRevenueMeter} from "../common/LedgerCommon.sol";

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

/// @notice The house Ledger's own layer over LedgerCommon, shared by the Ledger and its settlement module. The house is a spoke of
/// the minter hub: it mints only through the hub (a borrow), books its interest instead of minting it, and pays the hub back
/// from what borrowers pay. Any loss it has not covered brakes its new debt; an edge type's loss is the edge sleeve's first.
/// Its types may be NHI-linked (a live mat), tied to IMD's market depth (a live line), grouped under one line, or sold whole by
/// auction (seats).
abstract contract LedgerBase is LedgerCommon {
    using SafeERC20 for IERC20;

    /// @notice `writeOff` needs the custody worthless at two readings this far apart, the first no older than the window:
    /// an issuer's burn-then-reissue inside an hour writes nothing off. 1 h = a keeper's polling horizon and well
    /// inside the 4663 Pulse grace; the debt keeps accruing on a worthless type meanwhile, which is all the delay costs.
    uint256 public constant WRITEOFF_DELAY = 1 hours;
    uint256 public constant WRITEOFF_WINDOW = 7 days;
    /// @notice The longest gap between two worthless readings that `writeOff` still treats as one stretch (audit wave 5,
    /// medium): a longer gap re-arms, because the custody may have been reissued and burned again unseen in it.
    uint256 public constant WRITEOFF_STEP = 15 minutes;
    Parameters public immutable params;
    Pricer public immutable pricer;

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

    error GroupLineExceeded();
    error NotWorthless();
    error WriteOffTooSoon(uint256 at);
    /// @notice A seizure (writeOff) inside the Pulse's sequencer grace (wave 5): it waits, as liquidation and redemption do.
    error SequencerGrace();
    error HolderBound();
    /// @notice The summed debt of the edge types would exceed what the edge sleeve stands behind.
    error EdgeCapacityExceeded(uint256 debt, uint256 capacity);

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
    ) LedgerCommon(token_, address(params_), treasury_, wirer_, pulse_, sorted_, nft_) {
        params = params_;
        pricer = pricer_;
    }

    /// @notice This Ledger's bad debt beyond what its Treasury could burn against it. What is reported to the hub is the hub's.
    function unbacked() public view returns (uint256) {
        return _uncovered();
    }

    /// @dev HOUSE: interest is BOOKED, never minted (B1). The edge sleeve's premium share of an edge type's
    /// interest is booked for it, the rest for the Treasury; `_payDebt` pays both out of what payers bring. The savers' branch
    /// is gone: the house has no savings vault, and a mint here would make every accrual (so every repay) revert.
    function _mintInterest(bytes32 ilk, uint256 amount) internal override {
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
    function _badDebtMoved() internal override {
        address edge = params.edgeBackstop();
        if (edge != address(0)) IEdgeSleeve(edge).noteOwed();
    }

    /// @dev HOUSE: every repayment and liquidation payment (cover and retire burn: Ledger._burnAgainst). Pull `amount` from `from` (an
    /// allowance or a permit; never a hub mint), then the booked interest first (O11): the edge sleeve's share to it, the
    /// hub's reserve share of what was collected by `payReserve`, the rest to the Treasury; the remainder burns through
    /// `hub.burn`, at most the hub's outstanding for this spoke by identity B6.
    function _payDebt(bytes32 ilk, address from, uint256 amount) internal override {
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

    /// @dev Cancel `x` of booked interest (the Treasury's first, then the edge sleeve's), saturating.
    function _cancel(uint256 x) internal {
        uint256 t = Math.min(x, bookedTreasury);
        bookedTreasury -= t;
        bookedEdge -= Math.min(x - t, bookedEdge);
    }

    /// @dev HOUSE brake (B8): no new debt while the hub holds any uncovered loss for this spoke (reported and not covered,
    /// or the Safe's mark on it), nor while bad debt is booked here and not yet reported (a liquidation's own
    /// report is best effort, so a loss it could not report brakes here until `reportLoss` moves it). Cover at the hub (or
    /// LOWER_MARK) releases it.
    function _checkBrake() internal view override {
        (uint256 bad, uint256 mark) = _hub().lossOf(address(this));
        if (mark > bad) bad = mark;
        if (totalBadDebt > bad) bad = totalBadDebt;
        if (bad != 0) revert Braked(bad, 0);
    }

    /// @dev The SUM of every edge type's debt (incl. bad debt) stays within what the edge sleeve stands behind
    /// for the borrowing type, less the edge debt under a live mark. Checked only where an edge type's debt is created.
    function _checkRoom(bytes32 ilk) internal view override {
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

    /// @dev The live line: the depth rule binds it (`Parameters.risk`), the stored risk does not show that.
    function _line(bytes32 ilk, ParametersCommon.RiskCore memory) internal view override returns (uint256) {
        return params.risk(ilk).line;
    }

    /// @dev NHI-linked types: the record carries no mat, the quote's live one binds.
    function _bindMat(ParametersCommon.LiqRisk memory lr, Px memory q) internal pure override {
        if (lr.mat == 0) lr.mat = uint64(q.mat);
    }

    function _auctioned(Cfg memory c) internal pure override returns (bool) {
        return c.auction;
    }

    function _groupCap(bytes32 ilk) internal view override returns (uint8, uint256) {
        return params.groupCap(ilk);
    }

    function _groupOf(bytes32 ilk) internal view override returns (uint8) {
        return params.groupOf(ilk);
    }

    function _groupExceeded() internal pure override {
        revert GroupLineExceeded();
    }

    function _toTreasury(Join join, uint256 amount) internal override {
        join.exit(treasury, amount);
    }

    // ================================================================ the types' records, as the shared Ledger reads them

    function _cfg(bytes32 ilk) internal view override returns (Cfg memory) {
        ParametersBase.Config memory c = params.config(ilk);
        return Cfg(c.token, c.join, c.yieldRate, c.redeemable, c.auction);
    }

    function _px(Pricer.Quote memory q) internal pure returns (Px memory) {
        return Px(q.low, q.mat, q.borrow, q.priced, q.borrowable, q.agree);
    }

    function _tryQuote(bytes32 ilk) internal view override returns (Px memory q) {
        try pricer.quote(ilk) returns (Pricer.Quote memory got) {
            q = _px(got);
        } catch {}
    }

    function _quoteAt(bytes32 ilk, uint256 skew) internal view override returns (Px memory) {
        return _px(pricer.quoteAt(ilk, skew));
    }

    function _tryQuoteAt(bytes32 ilk, uint256 skew) internal view override returns (Px memory q) {
        try pricer.quoteAt(ilk, skew) returns (Pricer.Quote memory got) {
            q = _px(got);
        } catch {}
    }
}
