// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {Join} from "../Join.sol";
import {ParametersCommon} from "./ParametersCommon.sol";
import {LedgerCommon} from "./LedgerCommon.sol";

/// @notice The settlement module's code the core and the house share: the liquidation of a position and a rate change. The module
/// (each side's LedgerSettlement) runs ONLY by delegatecall from the
/// Ledger named at construction (`onlyLedger`; deployed just before it, at its predicted address: audit wave 3), on that
/// Ledger's storage, with the same immutables; a direct call reverts. Fixed at deployment: nothing here or in the Ledger can
/// point it anywhere else. It declares no state.
abstract contract SettlementCommon is LedgerCommon {
    using SafeCast for uint256;

    /// @notice The Ledger this module serves: `address(this)` inside a delegatecall from it.
    address public immutable ledger;

    error DirectCall();
    error NotUnhealthyAtTarget();

    modifier onlyLedger() {
        if (address(this) != ledger) revert DirectCall();
        _;
    }

    constructor(address ledger_) {
        ledger = ledger_;
    }

    /// @dev Liquidator: close this position. `payer` pays the debt the collateral covers and receives
    /// the collateral less the Treasury's `cut` and the marker's `chip` of the penalty. Debt the
    /// collateral cannot cover becomes the type's bad debt. Health is checked by the Liquidator.
    /// `reserve` (the house: an auction join that sold the position for a reserve asset the Treasury now holds, sprint 3b: USDG):
    /// the debt is not paid here; the imdUSD stays in circulation backed by that asset, as `reserveBacked` (the yield burn
    /// path retires it later), exactly as harvested yield repays debt.
    /// Returns `paid` too: the collateral the payer leg receives (seized less the Treasury's cut and the marker's chip), the
    /// figure the Liquidator holds to the caller's `minPaid` (goal audit GLP-3).
    function _liquidate(uint256 id, uint256 price, address payer, address marker, bool reserve)
        internal
        returns (uint256 repaid, uint256 seized, uint256 bad, uint256 paid)
    {
        if (msg.sender != liquidator) revert Unauthorized();
        bytes32 ilk = ilkOf(id);
        Cfg memory c = _cfg(ilk);
        ParametersCommon.RiskCore memory r = _risks.storedRisk(ilk);
        Position storage p = _positions[id];
        IlkState storage s = ilkState[ilk];
        _accrue(ilk, s);
        // Goal audit GLP-1/2/3: the position's bound record sets everything below (the quote's skew, the
        // harvest's fee, the penalty, the target, the buffer and the dust), not the type's newest numbers.
        (ParametersCommon.LiqRisk memory lr, Px memory q) = _liqQuote(ilk, p);
        // The pending harvest lands first (audit wave 1, panel 1): the Liquidator judged health on the harvested state
        // (Ledger.healthy), so the position is settled in the state it was judged in.
        uint256 debt = _harvest(ilk, id, c, q, s, p, _debtOf(p));
        if (debt == 0) revert NoDebt();
        r.chop = lr.chop;
        // SOLVENCY BEFORE PENALTY. The collateral's worth repays the debt FIRST; the penalty (and the
        // Treasury's and marker's cuts of it) comes only from what is left, and bad debt is booked only when the
        // collateral is worth less than the debt. (Maker's convention, penalty first, booked avoidable bad debt in the
        // band 100% <= CR < 1 + chop and paid the Treasury in collateral while doing so.)
        uint256 bonus;
        if (_auctioned(c)) {
            (repaid, seized, bad, bonus) = _sold(p.collateral, debt, price, r.chop);
        } else {
            uint256 full = Math.mulDiv(Math.mulDiv(debt, 1e18, price), 1e18 + r.chop, 1e18, Math.Rounding.Ceil);
            // On a type with a target buffer, repay only what restores mat + buffer (the dust rule and the
            // can't-cover case close in full, inside `_liquidationNeed`).
            uint256 need = debt;
            if (lr.buffer != 0) {
                need = _liquidationNeed(p.collateral, debt, price, lr.mat, r.chop, lr.buffer, lr.dust);
                if (need == 0) revert NotUnhealthyAtTarget();
            }
            if (need < debt) {
                repaid = need;
                seized = Math.mulDiv(Math.mulDiv(need, 1e18, price), 1e18 + r.chop, 1e18, Math.Rounding.Ceil);
            } else if (full <= p.collateral) {
                repaid = debt;
                seized = full;
            } else {
                seized = p.collateral;
                repaid = Math.min(debt, Math.mulDiv(seized, price, 1e18));
                bad = debt - repaid;
            }
            bonus = seized - Math.min(seized, Math.mulDiv(repaid, 1e18, price));
        }
        // A position that books bad debt pays the Treasury nothing: its cut would be collateral the Treasury cannot burn
        // against the hole it is being paid out of.
        uint256 toTreasury = bad == 0 ? Math.mulDiv(bonus, r.cut, 1e18) : 0;
        uint256 toMarker = Math.mulDiv(bonus, r.chip, 1e18);

        uint256 oldDebt = p.debt;
        p.collateral -= seized.toUint128();
        s.collateral -= seized.toUint128();
        uint256 left = debt - repaid - bad; // non-zero only after a partial liquidation
        s.debt -= (debt - left).toUint128();
        s.badDebt += bad.toUint128();
        totalBadDebt += bad;
        if (bad != 0) _badDebtMoved(); // goal-2 M05: the house's first-loss wait may open
        if (left != 0) {
            // Partial: the position stays open at its own rate and place in the redemption order.
            _record(s, p, oldDebt, p.rate, left, p.rate);
        } else {
            // A liquidated position forgets its rate (it cannot be self-induced for free: the penalty dwarfs the
            // premium), so reopening after a liquidation is a fresh open. Repayment and redemption to zero keep it.
            _record(s, p, oldDebt, p.rate, 0, 0);
            if (c.redeemable) _relist(ilk, id, oldDebt != 0, false, false, 0, 0);
        }

        if (reserve) reserveBacked += repaid;
        else _payDebt(ilk, payer, repaid);
        Join join = Join(c.join);
        if (toTreasury != 0) _toTreasury(join, toTreasury); // an internal review: a refused Treasury exit is held, never a revert
        if (toMarker != 0) _exitMarker(join, marker, toMarker);
        paid = seized - toTreasury - toMarker;
        join.exit(payer, paid);
        emit Liquidated(id, ilk, repaid, seized, bad);
    }

    /// @dev A marker the collateral token refuses (blocklisted, paused for it) must not freeze the
    /// liquidation: its chip goes to the Treasury instead, and if the token refuses the Treasury too it is held as owed
    ///. (A helper keeps liquidatePosition's stack within solc's reach.)
    function _exitMarker(Join join, address marker, uint256 amount) private {
        try join.exit(marker, amount) {}
        catch {
            _toTreasury(join, amount);
        }
    }

    /// @notice Change a position's rate (its owner, or an operator with SET_RATE). A change within RATE_COOLDOWN of the last
    /// (either direction, C4) adds RATE_COOLDOWN of interest at the old rate to the debt (minted as interest); after the
    /// cooldown it is free.
    function setRate(uint256 id, uint64 newRate, uint256 prevHint, uint256 nextHint)
        external
        onlyLedger
        nonReentrant // the Ledger's own lock slot (delegatecall)
    {
        bytes32 ilk = _ilkOf(id);
        if (msg.sender != nft.ownerOf(id)) nft.checkRights(id, msg.sender, RIGHT_SET_RATE);
        Cfg memory c = _config(ilk);
        ParametersCommon.RiskCore memory r = _risks.storedRisk(ilk);
        if (newRate < r.rateFloor || newRate > MAX_RATE) revert RateOutOfRange();
        Px memory q = _quote(ilk);
        Position storage p = _positions[id];
        IlkState storage s = ilkState[ilk];
        _accrue(ilk, s);
        uint256 oldDebt = p.debt;
        uint256 oldRate = p.rate;
        uint256 debt = _harvest(ilk, id, c, q, s, p, _debtOf(p));
        if (debt == 0) revert NoDebt();
        uint256 premium;
        bool inCooldown = block.timestamp < p.lastRateChange + RATE_COOLDOWN;
        if (newRate != oldRate && inCooldown) {
            // only the owner may pay a cooldown premium; SET_RATE alone must not be able to add debt.
            if (msg.sender != nft.ownerOf(id)) revert NotOwner(); // re-read: a local here is one stack slot too many for solc
            premium = _premium(debt, oldRate);
            debt += premium;
            s.debt += premium.toUint128();
            // The premium is new debt: the line binds it (a lowered or, in the house, depth-closed line stops in-cooldown changes
            // too: a documented effect, audit wave 1) and so does the unbacked brake (audit wave 1: it was not checked).
            // a rate change is not a borrow, so the borrow-price cap does not measure it.
            if (uint256(s.debt) + s.badDebt > _line(ilk, r)) revert CeilingExceeded();
            _checkBrake();
            _checkLines(ilk);
            _checkRoom(ilk);
            _mintInterest(ilk, premium);
            if (!q.borrowable || !q.agree) revert NotPriced(); // a pair above the pool is not a price to add debt at
            if (!_healthy(p.collateral, debt, q.low, q.mat)) revert Unhealthy();
            p.version = uint32(_risks.riskVersion(ilk)); // a risk-increasing action rebinds to the newest version
        }
        // A charged change leaves its old rate for top-ups inside the new cooldown; a free one leaves none. A chain of
        // changes inside one cooldown keeps the rate before the FIRST (audit wave 1: two changes on a dust debt set it to
        // any rate the owner chose, and the top-up premium was paid at that).
        // Goal audit CLP-1: only a CHANGE restarts the cooldown. A same-rate call (no premium, so open to an operator holding
        // SET_RATE alone) used to restart it and keep `premiumRate`, so the operator kept a charged change's top-up premium
        // alive on every later borrow of the owner's; now it moves neither the clock nor the premium (a lapsed one is cleared).
        if (newRate != oldRate) {
            p.premiumRate = inCooldown ? (p.premiumRate != 0 ? p.premiumRate : uint64(oldRate)) : 0;
            p.lastRateChange = uint40(block.timestamp);
        } else if (!inCooldown) {
            p.premiumRate = 0;
        }
        _record(s, p, oldDebt, oldRate, debt, newRate);
        if (c.redeemable) _relist(ilk, id, true, true, true, prevHint, nextHint);
        emit RateSet(id, ilk, newRate, premium);
    }

    /// @dev An auction type's split (`_auctioned`, house only): what the taker's price repaid, the units sold, the bad debt and the
    /// penalty the cuts come out of.
    function _sold(uint256 collateral, uint256 debt, uint256 price, uint256 chop)
        internal
        pure
        virtual
        returns (uint256 repaid, uint256 seized, uint256 bad, uint256 bonus)
    {}
}
