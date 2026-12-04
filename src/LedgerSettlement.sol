// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {ImdUSD} from "./ImdUSD.sol";
import {ParametersBase} from "./ParametersBase.sol";
import {Parameters} from "./Parameters.sol";
import {Pricer} from "./Pricer.sol";
import {Join} from "./Join.sol";
import {SortedPositions} from "./SortedPositions.sol";
import {PositionNFT} from "./PositionNFT.sol";
import {Adjust} from "./interfaces/IPositions.sol";
import {LedgerBase, IPulse, IRateSource, ISavingsAssets, IRevenueMeter} from "./LedgerBase.sol";

/// @notice The Ledger's redemption and liquidation (16-CORE-NEXT, size split). Runs ONLY by delegatecall from the
/// Ledger named at construction (`onlyLedger`; deployed just before it, at its predicted address: audit wave 3), on that
/// Ledger's storage, with the same immutables; a direct call reverts. Fixed at deployment: nothing here or in the Ledger can
/// point it anywhere else.
contract LedgerSettlement is LedgerBase {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;

    /// @notice The Ledger this module serves: `address(this)` inside a delegatecall from it.
    address public immutable ledger;

    error DirectCall();
    error NotUnhealthyAtTarget();

    modifier onlyLedger() {
        if (address(this) != ledger) revert DirectCall();
        _;
    }

    constructor(
        ImdUSD token_,
        Parameters params_,
        Pricer pricer_,
        address treasury_,
        address wirer_,
        IPulse pulse_,
        SortedPositions sorted_,
        PositionNFT nft_,
        address ledger_
    ) LedgerBase(token_, params_, pricer_, treasury_, wirer_, pulse_, sorted_, nft_) {
        ledger = ledger_;
    }

    // ================================================================ module actions (run by delegatecall from the Ledger)

    /// @notice Redeemer: take up to `maxDebt` of this position's debt for collateral at `price`, less `fee`.
    /// The position gives up exactly `taken / price` of collateral for `taken` of debt (whole on the principal); the
    /// redeemer receives it less the fee, and the fee's collateral goes to the Treasury (left in the position it
    /// made self-redemption free). Skips (returns 0) a position whose collateral is worth less than its debt. Leaves
    /// either no debt or at least dust.
    function redeemPosition(uint256 id, uint256 maxDebt, uint256 price, uint256 fee, address to)
        external
        onlyLedger
        nonReentrant // the Ledger's own lock slot (delegatecall), so a hook token cannot re-enter mid-adjust
        returns (uint256 taken, uint256 collateralOut)
    {
        if (msg.sender != redeemer) revert Unauthorized();
        bytes32 ilk = ilkOf(id);
        ParametersBase.Config memory c = params.config(ilk);
        ParametersBase.Risk memory r = params.storedRisk(ilk);
        Position storage p = _positions[id];
        IlkState storage s = ilkState[ilk];
        _accrue(ilk, s);
        uint256 oldDebt = p.debt;
        Pricer.Quote memory q; // only a yield type's harvest reads it; the Redeemer has already quoted this type
        if (c.yieldRate != address(0)) q = pricer.quote(ilk);
        uint256 debt = _harvest(ilk, id, c, q, s, p, _debtOf(p));
        // Skipped: worth less than its debt, or a dust-sized remainder that cannot be split.
        bool skip = debt == 0 || Math.mulDiv(p.collateral, price, 1e18) < debt;
        if (!skip) {
            taken = Math.min(maxDebt, debt);
            if (taken < debt && debt - taken < r.dust) {
                if (debt <= r.dust) skip = true;
                else taken = debt - r.dust;
            }
        }
        uint256 gross; // $1 of collateral per imdUSD taken, at `price`
        if (skip) {
            taken = 0;
        } else {
            gross = Math.mulDiv(taken, 1e18, price);
            collateralOut = Math.mulDiv(gross, 1e18 - fee, 1e18);
        }
        // Recorded either way: a skipped position's harvest still has to land.
        p.collateral -= gross.toUint128();
        s.collateral -= gross.toUint128();
        s.debt -= taken.toUint128();
        _record(s, p, oldDebt, p.rate, debt - taken, p.rate);
        if (c.redeemable) _relist(ilk, id, oldDebt != 0, debt != taken, false, 0, 0);
        if (collateralOut != 0) Join(c.join).exit(to, collateralOut);
        if (gross > collateralOut) _toTreasury(Join(c.join), gross - collateralOut);
        if (taken != 0) emit Redeemed(id, ilk, taken, collateralOut);
    }

    /// @notice Liquidator: close this position. `payer` pays the debt the collateral covers and receives
    /// the collateral less the Treasury's `cut` and the marker's `chip` of the penalty. Debt the
    /// collateral cannot cover becomes the type's bad debt. Health is checked by the Liquidator.
    /// Returns `paid` too: the collateral the payer leg receives (seized less the Treasury's cut and the marker's chip), the
    /// figure the Liquidator holds to the caller's `minPaid` (goal audit GLP-3).
    function liquidatePosition(uint256 id, uint256 price, address payer, address marker)
        external
        onlyLedger
        nonReentrant // the Ledger's own lock slot (delegatecall)
        returns (uint256 repaid, uint256 seized, uint256 bad, uint256 paid)
    {
        if (msg.sender != liquidator) revert Unauthorized();
        bytes32 ilk = ilkOf(id);
        ParametersBase.Config memory c = params.config(ilk);
        ParametersBase.Risk memory r = params.storedRisk(ilk);
        Position storage p = _positions[id];
        IlkState storage s = ilkState[ilk];
        _accrue(ilk, s);
        // Goal audit GLP-1/2/3: the position's bound record sets everything below (the quote's skew, the
        // harvest's fee, the penalty, the target, the buffer and the dust), not the type's newest numbers.
        (ParametersBase.LiqRisk memory lr, Pricer.Quote memory q) = _liqQuote(ilk, p);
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
        {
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
        if (left != 0) {
            // Partial: the position stays open at its own rate and place in the redemption order.
            _record(s, p, oldDebt, p.rate, left, p.rate);
        } else {
            // A liquidated position forgets its rate (it cannot be self-induced for free: the penalty dwarfs the
            // premium), so reopening after a liquidation is a fresh open. Repayment and redemption to zero keep it.
            _record(s, p, oldDebt, p.rate, 0, 0);
            if (c.redeemable) _relist(ilk, id, oldDebt != 0, false, false, 0, 0);
        }

        token.burn(payer, repaid);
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

    /// @notice Pay out collateral held for the Treasury in `join` (`owedToTreasury`; an internal review:
    /// the owed rule). Called by anyone: ALL of it goes to the Treasury (`to` and `amount` are ignored), the retry once the
    /// token sends there again. Called by the Treasury (its 48 h timelocked payout, `Treasury._apply` with the Join as the
    /// asset): `amount` of it goes to `to`, the address the Safe chose, for a Treasury the token will not pay at all.
    /// Nothing owed: nothing happens (so no call reaches an address that is not one of this Ledger's Joins).
    function payOwed(address join, address to, uint256 amount) external onlyLedger nonReentrant {
        uint256 owed = owedToTreasury[join];
        if (msg.sender != treasury) (to, amount) = (treasury, owed);
        if (amount > owed) revert ExcessRepayment();
        if (amount == 0) return;
        owedToTreasury[join] = owed - amount;
        Join(join).exit(to, amount);
        emit OwedPaid(join, to, amount);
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
        ParametersBase.Config memory c = _config(ilk);
        ParametersBase.Risk memory r = params.storedRisk(ilk);
        if (newRate < r.rateFloor || newRate > MAX_RATE) revert RateOutOfRange();
        Pricer.Quote memory q = _quote(ilk);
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
            // The premium is new debt: the line binds it (a lowered line stops in-cooldown changes
            // too: a documented effect, audit wave 1) and so does the unbacked brake (audit wave 1: it was not checked).
            // a rate change is not a borrow, so the borrow-price cap does not measure it.
            if (uint256(s.debt) + s.badDebt > r.line) revert CeilingExceeded();
            _checkBrake();
            _checkLines(ilk);
            _mintInterest(ilk, premium);
            if (!q.borrowable || !q.agree) revert NotPriced(); // a pair above the pool is not a price to add debt at
            if (!_healthy(p.collateral, debt, q.low, q.mat)) revert Unhealthy();
            p.version = uint32(params.riskVersion(ilk)); // a risk-increasing action rebinds to the newest version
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

}
