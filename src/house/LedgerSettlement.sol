// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {ImdUSD} from "../ImdUSD.sol";
import {ParametersBase} from "./ParametersBase.sol";
import {Parameters} from "./Parameters.sol";
import {Pricer} from "./Pricer.sol";
import {Join} from "./Join.sol";
import {SortedPositions} from "./SortedPositions.sol";
import {IStockCustody} from "./interfaces/IERC4626Min.sol";
import {PositionNFT} from "./PositionNFT.sol";
import {Adjust, IHolderJoin} from "./interfaces/IPositions.sol";
import {LedgerBase, IPulse, IRateSource, ISavingsAssets, IRevenueMeter} from "./LedgerBase.sol";

/// @notice The Ledger's redemption, liquidation and write-off (size split). Runs ONLY by delegatecall from the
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

    /// @notice HOUSE (O2, B10): if a position's rate is below its type's governed floor, set it to the floor,
    /// through `_record`, with no premium and no cooldown change. Its debt is only its accrued debt: no debt is added and its
    /// health is unchanged. Permissionless; a no-op on a position at or above the floor, or with no debt.
    function lift(uint256 id) external onlyLedger nonReentrant {
        bytes32 ilk = _ilkOf(id);
        uint256 floor = params.storedRisk(ilk).rateFloor;
        Position storage p = _positions[id];
        uint256 oldRate = p.rate;
        if (oldRate >= floor || p.debt == 0) return;
        IlkState storage s = ilkState[ilk];
        _accrue(ilk, s);
        _record(s, p, p.debt, oldRate, _debtOf(p), floor);
        emit RateSet(id, ilk, floor, 0);
    }

    /// @notice Liquidator: close this position. `payer` pays the debt the collateral covers and receives
    /// the collateral less the Treasury's `cut` and the marker's `chip` of the penalty. Debt the
    /// collateral cannot cover becomes the type's bad debt. Health is checked by the Liquidator.
    /// `reserve` (an auction join that sold the position for a reserve asset the Treasury now holds, e.g. USDG): the
    /// debt is not burned; the imdUSD stays in circulation backed by that asset, as `reserveBacked` (the yield burn path
    /// retires it later), exactly as harvested yield repays debt.
    /// Returns `paid` too: the collateral the payer leg receives (seized less the Treasury's cut and the marker's chip), the
    /// figure the Liquidator holds to the caller's `minPaid` (goal audit GLP-3).
    function liquidatePosition(uint256 id, uint256 price, address payer, address marker, bool reserve)
        external
        onlyLedger
        nonReentrant // the Ledger's own lock slot (delegatecall)
        returns (uint256 repaid, uint256 seized, uint256 bad, uint256 paid)
    {
        _notInReport();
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
        if (c.auction) {
            // Non-fungible: every unit goes, at the price the auction's taker paid for the whole position.
            // The join settles what the taker paid: debt burned here, the penalty's cuts below, the rest to the
            // borrower. Only the penalty carries a bonus, and only out of what the sale left after the debt.
            seized = p.collateral;
            uint256 paid = Math.mulDiv(seized, price, 1e18);
            repaid = Math.min(debt, paid);
            bad = debt - repaid;
            bonus = Math.mulDiv(Math.min(paid - repaid, Math.mulDiv(repaid, r.chop, 1e18)), 1e18, price);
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
        if (s.badDebt == 0 && bad != 0) badSince[ilk] = block.timestamp; // HEFL-1: when a first-loss wait could begin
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

        if (reserve) reserveBacked += repaid;
        else _collect(ilk, payer, repaid);
        Join join = Join(c.join);
        if (toTreasury != 0) join.exit(treasury, toTreasury);
        if (toMarker != 0) _exitMarker(join, marker, toMarker);
        paid = seized - toTreasury - toMarker;
        join.exit(payer, paid);
        emit Liquidated(id, ilk, repaid, seized, bad);
    }

    /// @dev A marker the collateral token refuses (blocklisted, paused for it) must not freeze the
    /// liquidation: its chip goes to the Treasury instead. (A helper keeps liquidatePosition's stack within solc's reach.)
    function _exitMarker(Join join, address marker, uint256 amount) private {
        try join.exit(marker, amount) {}
        catch {
            join.exit(treasury, amount);
        }
    }

    /// @notice Realise a position whose collateral its issuer has destroyed: permissionless, only while the type's
    /// custody (a StockVault) reads `worthless()`: it holds under 10^-6 of the stock its shares claim (e.g. the issuer
    /// `adminBurn`ed the vault's stock). Audit wave 5 (low): judged against that material threshold, not `convertToAssets ==
    /// 0`, so a dust donation into the hollow vault neither blocks nor clears a write-off. No price is needed, or available: such a type reads unpriced. The debt becomes the type's bad debt
    /// (covered by the Treasury's `coverBadDebt`, the type's own surplus first) and the seized shares go to the Treasury:
    /// if the issuer reissues (burn-then-reissue for a migration or corporate action), the value is governable,
    /// not stranded in the Join. A type whose custody keeps any value is liquidated instead, at a price.
    /// STICKY ZERO: worthless readings spanning WRITEOFF_DELAY. The first call that sees the custody worthless
    /// only records the time (arms); a call that sees it worth something again clears that record (and returns, so the
    /// clearing persists); a record older than WRITEOFF_WINDOW is re-armed rather than trusted. CHAINED READINGS (audit wave
    /// 5, medium): every worthless reading is recorded, and one more than WRITEOFF_STEP after the previous re-arms, so a
    /// reissue nobody reported (and a second burn after it) cannot ride an old record: a seizure needs readings no more than
    /// WRITEOFF_STEP apart from the arming, WRITEOFF_DELAY or more before, up to now. A reading inside the delay records
    /// itself and returns. A reissue that lasts under WRITEOFF_STEP between two readings stays unseen (keepers read at a
    /// shorter cadence). SEQUENCER GRACE (wave 5): on a chain with a Pulse the seizing step reverts `SequencerGrace` while the chain
    /// is down or inside the grace after it (`Pulse.inGrace`), like every other seizure.
    function writeOff(uint256 id) external onlyLedger nonReentrant {
        _notInReport();
        bytes32 ilk = _ilkOf(id);
        ParametersBase.Config memory c = _config(ilk);
        uint256 since = worthlessSince[ilk];
        if (!IStockCustody(c.token).worthless()) {
            if (since == 0) revert NotWorthless();
            delete worthlessSince[ilk];
            return;
        }
        uint256 last = worthlessLast[ilk];
        worthlessLast[ilk] = block.timestamp;
        if (since == 0 || block.timestamp > since + WRITEOFF_WINDOW || block.timestamp > last + WRITEOFF_STEP) {
            worthlessSince[ilk] = block.timestamp;
            return;
        }
        if (block.timestamp < since + WRITEOFF_DELAY) return; // a reading inside the delay: recorded, nothing seized
        Position storage p = _positions[id];
        IlkState storage s = ilkState[ilk];
        _accrue(ilk, s); // pokes the Pulse
        // wave 5: a seizure waits out the sequencer grace, as liquidation (Liquidator) and redemption (Redeemer) do; arming
        // above seizes nothing and is not held
        if (address(pulse) != address(0) && pulse.inGrace()) revert SequencerGrace();
        uint256 debt = _debtOf(p);
        if (debt == 0) revert NoDebt();
        uint256 oldDebt = p.debt;
        uint256 seized = p.collateral;
        s.collateral -= p.collateral;
        p.collateral = 0;
        s.debt -= debt.toUint128();
        if (s.badDebt == 0) badSince[ilk] = block.timestamp; // HEFL-1 (debt != 0 here)
        s.badDebt += debt.toUint128();
        totalBadDebt += debt;
        _record(s, p, oldDebt, p.rate, 0, 0); // as a liquidation: the rate is forgotten
        if (c.redeemable) _relist(ilk, id, true, false, false, 0, 0);
        if (seized != 0) Join(c.join).exit(treasury, seized);
        emit Liquidated(id, ilk, 0, seized, debt);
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
            // The premium is new debt: the live line binds it (a lowered or depth-closed line stops in-cooldown changes
            // too: a documented effect, audit wave 1) and so does the unbacked brake (audit wave 1: it was not checked).
            // a rate change is not a borrow, so the borrow-price cap does not measure it.
            if (uint256(s.debt) + s.badDebt > params.risk(ilk).line) revert CeilingExceeded(); // `r` is the stored risk: the depth rule binds here
            _checkBrake();
            _checkLines(ilk);
            _checkEdge(ilk);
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
