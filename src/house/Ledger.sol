// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ImdUSD} from "../ImdUSD.sol";
import {Parameters} from "./Parameters.sol";
import {Pricer} from "./Pricer.sol";
import {SortedPositions} from "../SortedPositions.sol";
import {PositionNFT} from "../PositionNFT.sol";
import {IMinterHub} from "../hub/IMinterHub.sol";
import {Adjust, IHolderJoin} from "./interfaces/IPositions.sol";
import {LedgerActions} from "../common/LedgerActions.sol";
import {LedgerCommon, IPulse, IRateSource, IRevenueMeter} from "../common/LedgerCommon.sol";
import {LedgerBase, IAuctionJoin} from "./LedgerBase.sol";
import {LedgerSettlement} from "./LedgerSettlement.sol";

/// @dev HOUSE: the hub's row reads (src/hub/MinterHub.sol) for this spoke's outstanding.
interface IHubRows {
    function indexOf(address spoke) external view returns (uint256);
    function usedOf(uint256 index) external view returns (uint256);
}

/// @notice The IMD house's Ledger: the core's rules (LedgerCommon, LedgerActions) under the house's own (LedgerBase). Here: the
/// wiring (no Redeemer: non-redeemable), what a cover burns at the hub, the module actions (loss report, lift,
/// liquidation, write-off) and the holder-bound seats.
contract Ledger is LedgerBase, LedgerActions {
    using SafeERC20 for IERC20;

    constructor(
        ImdUSD token_,
        Parameters params_,
        Pricer pricer_,
        address treasury_,
        address wirer_,
        IPulse pulse_,
        PositionNFT nft_,
        LedgerSettlement settlement_
    )
        LedgerBase(
            token_,
            params_,
            pricer_,
            treasury_,
            wirer_,
            pulse_,
            new SortedPositions(address(this)),
            nft_
        )
        LedgerActions(address(settlement_), address(pricer_))
    {}

    /// @dev HOUSE: no Redeemer (non-redeemable), so the "already wired" flag is the Liquidator itself (the old
    /// flag, `redeemer != 0`, would never set and the wirer could replace the Liquidator). A zero Liquidator is refused.
    function wire(address liquidator_) external {
        if (msg.sender != wirer) revert Unauthorized();
        if (liquidator != address(0) || liquidator_ == address(0)) revert AlreadyWired();
        if (nft.ledger() != address(this)) revert Unauthorized(); // the NFT must be bound to this Ledger first
        liquidator = liquidator_;
    }

    // ================================================================ losses

    /// @notice True only while `reportLoss` runs the cover (the edge sleeve's in-kind leg reads it).
    function reporting() external view returns (bool r) {
        assembly ("memory-safe") {
            r := tload(T_REPORTING)
        }
    }

    /// @notice What a cover or retire can collect now: this spoke's hub outstanding (used less its reported loss). Bad debt
    /// above it is booked interest that was never supply: a cover cancels it (`_cancel`). The edge sleeve's in-kind first loss
    /// is capped by it too (wave-7 panel 3 judge L5).
    function collectable() public view returns (uint256) {
        IMinterHub hub = _hub();
        (uint256 bad,) = hub.lossOf(address(this));
        return IHubRows(address(hub)).usedOf(IHubRows(address(hub)).indexOf(address(this)) - 1) - bad;
    }

    /// @dev HOUSE: `cover` and `retire` BURN what they are paid against the hole (no interest is collected from them: a
    /// sleeve's first loss and the Treasury's cover go to the burn, so the waterfall order B7 holds in imdUSD), through
    /// `hub.burn`, at most the hub's outstanding for this spoke. A part above it is booked interest that was never supply:
    /// it is cancelled and not taken from the payer (identity B6).
    function _burnAgainst(address from, uint256 amount) internal override {
        uint256 b = Math.min(amount, collectable());
        _cancel(amount - b);
        if (b == 0) return;
        IERC20(address(token)).safeTransferFrom(from, address(this), b);
        _hub().burn(b);
    }

    // ================================================================ module actions (in LedgerSettlement)

    /// @notice HOUSE (B7): realise a type's bad debt: the edge sleeve, the Treasury, then the hub
    /// (LedgerSettlement.reportLoss). Permissionless.
    function reportLoss(bytes32) external {
        _settle();
    }

    /// @notice HOUSE (O2, B10): raise a position's rate to its type's floor (LedgerSettlement.lift). Permissionless.
    function lift(uint256) external {
        _settle();
    }

    /// @notice Liquidator: close this position (LedgerSettlement.liquidatePosition).
    function liquidatePosition(uint256, uint256, address, address, bool)
        external
        returns (uint256, uint256, uint256, uint256)
    {
        _settle();
    }

    /// @notice Realise a position whose collateral its issuer has destroyed (LedgerSettlement.writeOff). Permissionless.
    function writeOff(uint256) external {
        _settle();
    }

    // ================================================================ views

    /// @notice HOUSE (hub obligation d): this spoke's own estimate of what backs its hub `used`, Σ debt − Σ bad debt. For the
    /// keeper only; never read on chain.
    function assets() external view returns (uint256 a) {
        for (uint256 i; i < _ilkList.length; ++i) a += ilkState[_ilkList[i]].debt;
        return a > totalBadDebt ? a - totalBadDebt : 0;
    }

    // ================================================================ hooks

    /// @dev HOUSE: the only hub mint (B2); over the cap or frozen, only this borrow fails.
    function _mintDebt(address to, uint256 amount) internal override {
        _hub().mint(to, amount);
    }

    function _brakeFirst() internal pure override returns (bool) {
        return false;
    }

    /// @dev Holder-bound units (seats) belong to their holder: in only from the owner, out only to the owner.
    function _checkHolder(Cfg memory c, Adjust memory a, bool byOwner, bool toOwner) internal pure override {
        if (c.token == c.join && ((a.dCollateral > 0 && !byOwner) || (a.dCollateral < 0 && !toOwner))) revert HolderBound();
    }

    /// @dev Holder-bound custody (seats) moves with the position.
    function _moved(uint256 id, address from, address to) internal override {
        Cfg memory c = _cfg(ilkOf(id));
        if (c.token == c.join) IHolderJoin(c.join).onPositionTransfer(from, to, _positions[id].collateral);
    }

    /// @dev A borrower who heals the position must not stay for sale at the old auction's decayed price if it dips again. The
    /// join's `cancel` refuses unless the position is healthy, so a repayment that leaves it unhealthy cannot reset the sale.
    function _settled(Cfg memory c, uint256 id, Adjust memory a) internal override {
        if (c.auction && (a.dDebt < 0 || a.dCollateral > 0)) {
            try IAuctionJoin(c.join).cancel(id) {} catch {}
        }
    }
}
