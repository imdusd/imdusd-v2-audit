// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Governed} from "../Governed.sol";
import {TreasuryCommon, ICoverable, INoteBook} from "../common/TreasuryCommon.sol";

/// @notice The Ledger's Parameters, read for the edge waterfall.
interface IEdgeParams {
    function edgeIlk(bytes32 ilk) external view returns (bool);
    function edgeBackstop() external view returns (address);
}

interface ILedgerParams {
    function params() external view returns (address);
    function reporting() external view returns (bool);
}

/// @notice The edge sleeve's first-loss cover.
interface IEdgeCover {
    function coverBadDebt(bytes32 ilk) external returns (uint256);
}

/// @notice The house Treasury: TreasuryCommon plus three house rules. (1) The Ledger collects what it pays (an approval, not a
/// burn). (2) No fee notes once the Ledger is wired. (3) First loss: an edge type's bad debt is the edge sleeve's, then this
/// balance's, and only inside `Ledger.reportLoss`.
contract Treasury is TreasuryCommon {
    using SafeERC20 for IERC20;

    /// @dev Backstop.BidOpen()
    bytes4 private constant BID_OPEN = bytes4(keccak256("BidOpen()"));
    bytes4 private constant UNKNOWN_ILK = bytes4(keccak256("UnknownIlk()")); // Backstop: the type is not covered

    error EdgeBidOpen();
    error EdgeCoverFailed();

    constructor(address timelock_, IERC20 token_, address wirer_) TreasuryCommon(timelock_, token_, wirer_) {}

    /// @dev The Ledger collects cover / retire payments from this balance.
    function _onWire(ICoverable ledger_) internal override {
        token.forceApprove(address(ledger_), type(uint256).max);
    }

    /// @dev Wave-6 house J1: `wireNotes` is refused once the Ledger is wired. The house has no fee notes, and an open slot would
    /// leave the deploying EOA an untimelocked `payNote` drain of this balance for the Treasury's whole life; the house plan
    /// wires the Ledger at genesis, which closes it for good.
    function _notesOpen() internal view override returns (bool) {
        return address(ledger) == address(0);
    }

    /// @dev For an edge type, outside Ledger.reportLoss only the sleeve's imdUSD pays: the sleeve's collateral in kind and the
    /// Treasury's imdUSD pay only inside the report (a review before wave 6), so the order holds whoever moves first.
    function _coverFirst(bytes32 ilk) internal override returns (bool) {
        // An edge type's bad debt is the edge sleeve's first, then the Treasury's. Permissionless both, so
        // ordering lives here: nobody can make the Treasury pay ahead of the sleeve. A sleeve that refuses (the type is
        // no longer covered: UnknownIlk; or it has nothing above its floor: it returns 0) leaves the rest to us. Any other
        // revert is not a refusal and reverts here: a standing bid open (a collateral token re-entering mid-liquidation), the
        // sleeve's reentrancy lock (a sale's route calling back), or a call starved of gas.
        IEdgeParams p = IEdgeParams(ILedgerParams(address(ledger)).params());
        if (p.edgeIlk(ilk)) {
            address edge = p.edgeBackstop();
            try IEdgeCover(edge).coverBadDebt(ilk) {}
            catch (bytes memory err) {
                bytes4 sel = err.length >= 4 ? bytes4(err) : bytes4(0);
                if (sel == BID_OPEN) revert EdgeBidOpen();
                if (sel != UNKNOWN_ILK) revert EdgeCoverFailed();
            }
            // a review before wave 6: the sleeve pays in kind only inside Ledger.reportLoss, so outside it the Treasury pays
            // nothing either for an edge type: otherwise anyone could make the Treasury pay ahead of the sleeve's collateral
            // while a loss is booked but unreported.
            if (!ILedgerParams(address(ledger)).reporting()) return true;
        }
        return false;
    }
}
