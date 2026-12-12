// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Ledger, IPulse} from "./Ledger.sol";
import {Pricer} from "./Pricer.sol";
import {ParametersBase} from "./ParametersBase.sol";
import {Parameters} from "./Parameters.sol";
import {IAuctionJoin} from "./interfaces/IPositions.sol";
import {LiquidatorCommon, IPulseView} from "../common/LiquidatorCommon.sol";

/// @notice The house's Liquidator (LiquidatorCommon) plus four house rules: a grace on NHI-linked types, edge-debt marks, auction
/// types and the loss report. The grace (`lull`) is non-zero only on NHI-linked types (sIMD: up to 6h while the network is healthy,
/// giving its borrowers time to repair). Marks and grace memory belong to the position, not its owner: a transfer mid-grace
/// changes nothing.
/// GRACE MEMORY: the grace a mark grants is remembered per position (`graces`), and `clear` does not
/// erase it. A new mark set while the previous one would still have been alive (within `MARK_TTL` of it) inherits the
/// earlier grace end, so a borrower cannot top up to mat for one block, clear, and start a fresh 6h on every dip.
/// AUCTION TYPES (`Config.auction`, seats): `bite` does not close the position. It opens a Dutch
/// auction in the type's join, and the join calls `settle` with the price a taker paid; the Ledger then
/// seizes the whole position at that price. The position must still be unhealthy when it settles, so a
/// borrower who repairs it during the auction keeps it.
/// While a Pulse grace runs an auction cannot settle either. A loss is reported (the edge sleeve, the Treasury, then the hub) in
/// the liquidation's own transaction.
contract Liquidator is LiquidatorCommon {
    /// @notice How long a type must have read unpriced before a mark on it stops counting against the edge capacity.
    uint256 public constant EDGE_MARK_MAX_UNPRICED = 7 days;

    Ledger public immutable ledger;
    Pricer public immutable pricer;
    Parameters public immutable params;

    /// @notice Per position: when its latest mark was set, when that mark's grace ends, and the type's paused clock then.
    struct Grace {
        uint64 markedAt;
        uint64 end;
        uint64 pausedAtMark;
    }

    /// @notice Edge-type debt recorded at each live mark, and their sum (the edge sleeve's capacity is net of it).
    /// A mark's debt is counted from `bark` until the mark is bitten, cleared or replaced by a new mark; an expired mark that
    /// nobody replaced keeps counting, which only makes the edge bound stricter, until `releaseEdgeMark`.
    mapping(uint256 id => uint256) public markedEdgeDebt;
    uint256 public edgeInAuction;

    mapping(uint256 id => Grace) public graces;

    error InGrace(uint256 until);
    error EdgeMarkLive();
    error SequencerGrace();
    error Unauthorized();

    event AuctionOpened(uint256 indexed id, bytes32 indexed ilk, address marker);

    constructor(Ledger ledger_, Pricer pricer_) LiquidatorCommon(address(ledger_)) {
        ledger = ledger_;
        pricer = pricer_;
        params = ledger_.params();
    }

    /// @notice An auction type's join closes the position it has just sold, at the price the taker paid
    /// (per 1e18 units, in imdUSD). The join is the payer: the Ledger burns the debt from what the taker
    /// paid into it, or, with `reserve` (a sale paid in a reserve asset sent to the Treasury, the USDG auction),
    /// books it as reserve-backed supply instead of burning. Bad debt the sale leaves is covered in the same transaction, as
    /// `bite` does (audit wave 1: it was left booked for anyone to cover later).
    function settle(uint256 id, uint256 price, address marker, bool reserve)
        external
        nonReentrant
        returns (uint256 repaid, uint256 seized, uint256 bad)
    {
        bytes32 ilk = ledger.ilkOf(id);
        ParametersBase.Config memory c = params.config(ilk);
        if (!c.auction || msg.sender != c.join) revert Unauthorized();
        if (_poke()) revert SequencerGrace();
        _requireUnhealthy(ilk, id);
        (repaid, seized, bad,) = ledger.liquidatePosition(id, price, msg.sender, marker, reserve);
        _cover(ilk, bad);
    }

    /// @notice Stop counting a mark's debt against the edge capacity, for a mark nothing else can end: the position has no debt
    /// left, or its type has been unpriced past EDGE_MARK_MAX_UNPRICED (recorded by `tick`), when `bite` and `clear` both refuse and one
    /// dead feed would shrink every edge type's room for good. The debt itself still counts in the bound; the mark stays.
    function releaseEdgeMark(uint256 id) external {
        if (ledger.debtOf(id) != 0) {
            bytes32 ilk = ledger.ilkOf(id);
            tick(ilk); // goal audit 2 LRH-4: through `tick`'s try, so a type whose quote read reverts is unpriced, not stuck
            uint256 since = clocks[ilk].unpricedSince;
            if (since == 0 || block.timestamp <= since + EDGE_MARK_MAX_UNPRICED) revert EdgeMarkLive();
        }
        _setEdgeMark(id, 0);
    }

    function _setEdgeMark(uint256 id, uint256 debt) private {
        uint256 old = markedEdgeDebt[id];
        if (old == debt) return;
        markedEdgeDebt[id] = debt;
        edgeInAuction = edgeInAuction - old + debt;
    }

    // ---------------------------------------------------------------- hooks

    function _liqQuote(bytes32 ilk, uint256 version) internal view override returns (LiqPx memory) {
        Pricer.Quote memory q = pricer.liqQuote(ilk, version);
        return LiqPx(q.low, q.lull, q.priced, q.agree);
    }

    function _pricedNow(bytes32 ilk) internal view override returns (bool priced) {
        try pricer.quote(ilk) returns (Pricer.Quote memory q) {
            priced = q.priced;
        } catch {}
    }

    function _close(uint256 id, uint256 price, address payer, address marker)
        internal
        override
        returns (uint256, uint256, uint256, uint256)
    {
        return ledger.liquidatePosition(id, price, payer, marker, false);
    }

    /// @dev HOUSE: the sleeve, the Treasury, then the hub (Ledger.reportLoss).
    function _coverLoss(bytes32 ilk) internal override {
        try ledger.reportLoss(ilk) {} catch {}
    }

    function _sleeve(bytes32 ilk) internal view override returns (address) {
        return params.edgeIlk(ilk) ? params.edgeBackstop() : params.blueBackstop();
    }

    /// @dev L2: a mark set while the previous one would still be alive inherits that mark's grace end.
    function _marked(bytes32 ilk, uint256 id, LiqPx memory q) internal override {
        Grace storage g = graces[id];
        uint64 end = uint64(block.timestamp + q.lull);
        if (g.markedAt != 0 && block.timestamp <= g.markedAt + MARK_TTL && g.end < end) end = g.end;
        graces[id] = Grace({markedAt: uint64(block.timestamp), end: end, pausedAtMark: clocks[ilk].paused});
    }

    function _pausedAtMark(uint256 id) internal view override returns (uint256) {
        return graces[id].pausedAtMark;
    }

    function _markSet(bytes32 ilk, uint256 id) internal override {
        if (params.edgeIlk(ilk)) _setEdgeMark(id, ledger.debtOf(id));
    }

    function _markEnded(uint256 id) internal override {
        _setEdgeMark(id, 0);
    }

    /// @dev The grace granted at the mark (or inherited, L2), never longer than the lull the NHI schedule allows now. The
    /// governed cap (`maxLull`) is applied once, at the mark (`bark`), and is not read here: a matured SET_MAX_LULL lowering,
    /// applied by anyone, never shortens a grace already running (goal audit GLP-6).
    function _checkGrace(bytes32 ilk, uint256 id, uint256 markedAt) internal view override {
        uint256 until = Math.min(graces[id].end, markedAt + pricer.nhiLull(ilk));
        if (block.timestamp < until) revert InGrace(until);
    }

    function _openedAuction(bytes32 ilk, uint256 id, address marker) internal override returns (bool) {
        ParametersBase.Config memory c = params.config(ilk);
        if (!c.auction) return false;
        IAuctionJoin(c.join).open(id, marker);
        emit AuctionOpened(id, ilk, marker);
        return true;
    }
}
