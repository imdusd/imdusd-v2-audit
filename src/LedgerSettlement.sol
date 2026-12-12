// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {ImdUSD} from "./ImdUSD.sol";
import {Parameters} from "./Parameters.sol";
import {Pricer} from "./Pricer.sol";
import {Join} from "./Join.sol";
import {SortedPositions} from "./SortedPositions.sol";
import {PositionNFT} from "./PositionNFT.sol";
import {ParametersCommon} from "./common/ParametersCommon.sol";
import {SettlementCommon} from "./common/SettlementCommon.sol";
import {LedgerCommon, IPulse} from "./common/LedgerCommon.sol";
import {LedgerBase} from "./LedgerBase.sol";

/// @notice The core Ledger's settlement module (SettlementCommon: liquidation, rate changes) plus redemption and the owed payout.
/// Runs ONLY by delegatecall from its Ledger.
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
        Cfg memory c = _cfg(ilk);
        ParametersCommon.RiskCore memory r = _risks.storedRisk(ilk);
        Position storage p = _positions[id];
        IlkState storage s = ilkState[ilk];
        _accrue(ilk, s);
        uint256 oldDebt = p.debt;
        Px memory q; // only a yield type's harvest reads it; the Redeemer has already quoted this type
        if (c.yieldRate != address(0)) q = _px(pricer.quote(ilk));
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

    /// @notice Liquidator: close this position (SettlementCommon._liquidate).
    function liquidatePosition(uint256 id, uint256 price, address payer, address marker)
        external
        onlyLedger
        nonReentrant // the Ledger's own lock slot (delegatecall)
        returns (uint256 repaid, uint256 seized, uint256 bad, uint256 paid)
    {
        return _liquidate(id, price, payer, marker, false);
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
}
