// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {ImdUSD} from "../ImdUSD.sol";
import {Parameters} from "./Parameters.sol";
import {Pricer} from "./Pricer.sol";
import {Join} from "../Join.sol";
import {SortedPositions} from "../SortedPositions.sol";
import {PositionNFT} from "../PositionNFT.sol";
import {IStockCustody} from "./interfaces/IERC4626Min.sol";
import {SettlementCommon} from "../common/SettlementCommon.sol";
import {LedgerCommon, IPulse} from "../common/LedgerCommon.sol";
import {LedgerBase} from "./LedgerBase.sol";

/// @dev HOUSE: the Treasury's waterfall (edge sleeve first, then its own imdUSD), run before a loss reaches the hub.
interface IHouseTreasury {
    function coverBadDebt(bytes32 ilk) external;
}

/// @notice The house Ledger's settlement module (SettlementCommon: liquidation, rate changes) plus the loss report, lift, write-off, and the split
/// of an auction sale. Runs ONLY by delegatecall from its Ledger.
contract LedgerSettlement is LedgerBase, SettlementCommon {
    using SafeCast for uint256;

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
    ) LedgerBase(token_, params_, pricer_, treasury_, wirer_, pulse_, sorted_, nft_) SettlementCommon(ledger_) {}

    /// @notice HOUSE (O2, B10): if a position's rate is below its type's governed floor, set it to the floor,
    /// through `_record`, with no premium and no cooldown change. Its debt is only its accrued debt: no debt is added and its
    /// health is unchanged. Permissionless; a no-op on a position at or above the floor, or with no debt.
    function lift(uint256 id) external onlyLedger nonReentrant {
        bytes32 ilk = _ilkOf(id);
        uint256 floor = _risks.storedRisk(ilk).rateFloor;
        Position storage p = _positions[id];
        uint256 oldRate = p.rate;
        if (oldRate >= floor || p.debt == 0) return;
        IlkState storage s = ilkState[ilk];
        _accrue(ilk, s);
        _record(s, p, p.debt, oldRate, _debtOf(p), floor);
        emit RateSet(id, ilk, floor, 0);
    }

    /// @notice HOUSE (B7): realise a type's bad debt. Permissionless. The edge sleeve covers first, then the
    /// Treasury (`Treasury.coverBadDebt`: a sleeve mid-bid reverts it, so no report can jump the order); what is left leaves
    /// these books into the hub (`hub.reportLoss`: its reserve burns against it, the rest is `hub.unbacked()` and brakes new
    /// debt here, B8). A part above the hub's outstanding is booked interest that was never supply: it is cancelled.
    function reportLoss(bytes32 ilk) external onlyLedger {
        // a review before wave 6: the edge sleeve pays first loss IN KIND only inside this call, where `_report` then
        // clears the bad debt it paid for in the same transaction (or everything reverts together). Outside it, a booked
        // but unreported loss could be paid in kind again on every permissionless coverBadDebt.
        // a review before wave 6: a nested report (a hooked collateral transfer inside the cover) must not clear the outer one's flag:
        // restore the value found on entry.
        uint256 was;
        assembly ("memory-safe") {
            was := tload(T_REPORTING)
            tstore(T_REPORTING, 1)
        }
        IHouseTreasury(treasury).coverBadDebt(ilk);
        assembly ("memory-safe") {
            tstore(T_REPORTING, was)
        }
        _report(ilk);
    }

    function _report(bytes32 ilk) private nonReentrant {
        IlkState storage s = ilkState[ilk];
        uint256 left = s.badDebt;
        if (left == 0) return;
        s.badDebt = 0;
        totalBadDebt -= left;
        uint256 gone = left - _hub().reportLoss(left);
        _cancel(gone);
        _badDebtMoved(); // goal-2 M05
        emit LossReported(ilk, left, gone);
    }

    /// @notice Liquidator: close this position (SettlementCommon._liquidate). Never inside a loss report's cover.
    function liquidatePosition(uint256 id, uint256 price, address payer, address marker, bool reserve)
        external
        onlyLedger
        nonReentrant // the Ledger's own lock slot (delegatecall)
        returns (uint256 repaid, uint256 seized, uint256 bad, uint256 paid)
    {
        _notInReport();
        return _liquidate(id, price, payer, marker, reserve);
    }

    /// @dev Non-fungible: every unit goes, at the price the auction's taker paid for the whole position.
    /// The join settles what the taker paid: debt paid here, the penalty's cuts below, the rest to the
    /// borrower. Only the penalty carries a bonus, and only out of what the sale left after the debt.
    function _sold(uint256 collateral, uint256 debt, uint256 price, uint256 chop)
        internal
        pure
        override
        returns (uint256 repaid, uint256 seized, uint256 bad, uint256 bonus)
    {
        seized = collateral;
        uint256 paid = Math.mulDiv(seized, price, 1e18);
        repaid = Math.min(debt, paid);
        bad = debt - repaid;
        bonus = Math.mulDiv(Math.min(paid - repaid, Math.mulDiv(repaid, chop, 1e18)), 1e18, price);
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
        Cfg memory c = _config(ilk);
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
        s.badDebt += debt.toUint128();
        totalBadDebt += debt;
        _badDebtMoved(); // goal-2 M05
        _record(s, p, oldDebt, p.rate, 0, 0); // as a liquidation: the rate is forgotten
        if (c.redeemable) _relist(ilk, id, true, false, false, 0, 0);
        if (seized != 0) Join(c.join).exit(treasury, seized);
        emit Liquidated(id, ilk, 0, seized, debt);
    }
}
