// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ImdUSD} from "./ImdUSD.sol";
import {Parameters} from "./Parameters.sol";
import {Pricer} from "./Pricer.sol";
import {SortedPositions} from "./SortedPositions.sol";
import {PositionNFT} from "./PositionNFT.sol";
import {Adjust} from "./interfaces/IPositions.sol";
import {LedgerActions} from "./common/LedgerActions.sol";
import {LedgerCommon, IPulse, IRateSource, IRevenueMeter} from "./common/LedgerCommon.sol";
import {LedgerBase, ISavingsAssets} from "./LedgerBase.sol";
import {LedgerSettlement} from "./LedgerSettlement.sol";

/// @notice The core Ledger: positions by id, collateral of one type, debt, a borrower-set rate; mints and burns
/// imdUSD. Its rules are LedgerCommon's and LedgerActions' (shared with the house) and LedgerBase's (the core's own); here: the
/// wiring, and the module actions of the Redeemer, the Liquidator and the owed payout.
contract Ledger is LedgerBase, LedgerActions {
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

    function wire(address redeemer_, address liquidator_) external {
        if (msg.sender != wirer) revert Unauthorized();
        // wave 8b L11: one-shot whatever the first call names (as the house): both must be set, or a zero Redeemer left the
        // flag clear and the wirer could replace the Liquidator after the seal
        if (redeemer != address(0) || redeemer_ == address(0) || liquidator_ == address(0)) revert AlreadyWired();
        if (nft.ledger() != address(this)) revert Unauthorized(); // the NFT must be bound to this Ledger first
        redeemer = redeemer_;
        liquidator = liquidator_;
    }

    // ================================================================ module actions (in LedgerSettlement)

    /// @notice Redeemer: take up to `maxDebt` of this position's debt for collateral at `price`, less `fee`
    /// (LedgerSettlement.redeemPosition).
    function redeemPosition(uint256, uint256, uint256, uint256, address) external returns (uint256, uint256) {
        _settle();
    }

    /// @notice Liquidator: close this position (LedgerSettlement.liquidatePosition): repaid, seized, bad debt, and what the
    /// payer leg received.
    function liquidatePosition(uint256, uint256, address, address) external returns (uint256, uint256, uint256, uint256) {
        _settle();
    }

    /// @notice Pay out collateral held for the Treasury in a Join (LedgerSettlement.payOwed): anyone pushes all of it to the
    /// Treasury; the Treasury's timelocked payout sends part of it where the Safe chose.
    function payOwed(address, address, uint256) external {
        _settle();
    }

    /// @notice Redeemer only: burn the redeemer's imdUSD once per redemption.
    function burnFrom(address from, uint256 amount) external {
        if (msg.sender != redeemer) revert Unauthorized();
        token.burn(from, amount);
    }

    // ================================================================ hooks

    function _mintDebt(address to, uint256 amount) internal override {
        token.mint(to, amount);
    }

    function _burnAgainst(address from, uint256 amount) internal override {
        token.burn(from, amount);
    }

    function _brakeFirst() internal pure override returns (bool) {
        return true;
    }
}
