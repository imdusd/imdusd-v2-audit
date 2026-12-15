// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IMorpho, MarketParams, Id} from "../vendor/morpho/IMorpho.sol";
import {IMorphoLender} from "./IMorphoLender.sol";

/// @notice Our backstop liquidator for the lender's Morpho markets (D12): the keeper's operator key calls
/// `liquidate`, paid from an imdUSD FLOAT this contract holds (never a hub or module mint), with the lender's `settle`
/// after, so a loss our liquidation realises is reported in the same transaction (hub obligation (c)). Seized collateral stays here until the operator takes it to sell.
/// LIQUIDATIONS STAY OPEN TO ANYONE (the operator rule): Morpho Blue's own `liquidate` is permissionless on our stock
/// markets and the lender's `settle` is anyone's. Only THIS backstop, which spends the protocol's imdUSD float, is gated, and
/// its immutable `operator` is the stocks keeper's liquidation key (StocksConfig.OPERATOR), not the Safe.
/// MAXIMUM PRICE (a review before wave 7, the held median; wave-7 panel 4 judge M1): only Morpho's `seizedAssets` mode is accepted
/// (`repaidShares` must be 0: in that mode Morpho fixes the spend and computes the seized amount at the price AT INCLUSION, so
/// no allowance bounds the price). Morpho pulls `repaid = seized x price / LIF` through this contract's EXACT allowance, so
/// `maxRepaid / seizedAssets` is the operator's maximum price: a price that rose above it before inclusion reverts the
/// liquidation and spends nothing. The keeper passes at most the seized stock's value at min(the feed's latest answer, its
/// reference price), and sends nothing while they differ by more than the market's JUMP (goal audit SL-1:
/// a keeper rule, no contract change). The latest answer is not the market under the oracle's F7 (two consecutive
/// wrong rounds within JUMP price any level): THE FLOAT SHARES THE F7 LOSS up to that gate (a wrong level within JUMP of the
/// reference, or any level while the reference is wrong too); without the keeper rule an operator call at an F7 price pays
/// the F7 price.
/// UP TO (wave-7 panel 4 judge L7): `seizedAssets` is a maximum. The seize is min(seizedAssets, the borrower's collateral at
/// inclusion) and the allowance is cut in the same proportion (rounded down), so the maximum price is unchanged while a
/// stranger's liquidation in front (1 wei is enough) can no longer make the whole-collateral seize that realises bad debt
/// revert: the backstop takes what is left, down to collateral 0.
/// DEBT SIDE (wave 8b L3, a keeper rule, no contract change): the seize is NOT cut to the borrower's debt. In `seizedAssets`
/// mode Morpho's `borrowShares -= repaidShares` underflows (panic 0x11) when the seize is worth more than the debt left at
/// inclusion, so a dust repay on the borrower's behalf (anyone's `repay`) or a price rise in front of a seize sized to close
/// the whole debt makes the call revert. Nothing is spent (liveness only). The keeper sizes a debt-closing seize under the
/// debt by a margin (at least 0.1% of the debt and the price's one-round move) and re-sends smaller on a revert.
/// SAME-TRANSACTION REPORT (wave-7 panel 4, dropped specialist lead, kept as hardening): a settle that fails while the gas left
/// after it is under 1/32 of what was left before it (it ran out of gas: the caller's limit was short) reverts the liquidation
/// (`SettleGasShort`) instead of returning with the loss unreported; a settle that reverts by itself is still only tried.
/// A STOLEN OPERATOR KEY (an internal review, the operator-key bound): the operator is a hot key, so what it can move is
/// bounded here, not by its custody. `liquidate` runs only on a market the lender approved (`lender.indexOf(id) != 0`: never an
/// attacker's own Morpho market), and `take` hands out only the collateral token of an approved market (seized stock, to
/// sell), never imdUSD: the float leaves only by the Safe's `recover`, to the Treasury. What a thief can still do: turn the
/// float into seized stock by liquidating positions that are really liquidatable on OUR markets (Morpho prices the seize at
/// our StockOracle) and take that stock. Bounded by what is liquidatable and by the float: size the float well under the
/// largest market cap (the operator runbook, not public).
/// @dev The settle cannot block a liquidation: it is tried (design S: the oracle keeps no close, so there is
/// no checkpoint to bundle). Outputs: the operator (seized stock only, to sell; refills come back as imdUSD sent here) and the
/// Treasury (the Safe's `recover`: float and anything else). Allowance to Morpho is exact and reset.
contract StockLiquidator {
    using SafeERC20 for IERC20;

    IMorpho public immutable morpho;
    IMorphoLender public immutable lender;
    IERC20 public immutable imdUSD;
    address public immutable operator;
    address public immutable governor;
    address public immutable treasury;

    error NotOperator();
    error NotGovernor();
    error TooMuch(uint256 repaid);
    error SharesMode();
    error NothingToSeize();
    error SettleGasShort();
    error NotOurMarket();
    error NotCollateral();

    event Liquidated(Id indexed id, address indexed borrower, uint256 seized, uint256 repaid, bool settled);

    constructor(IMorpho morpho_, IMorphoLender lender_, IERC20 imdUSD_, address operator_, address governor_, address treasury_) {
        morpho = morpho_;
        lender = lender_;
        imdUSD = imdUSD_;
        operator = operator_;
        governor = governor_;
        treasury = treasury_;
    }

    /// @notice Liquidate `borrower` in market `p`, seizing up to `seizedAssets` of collateral (Morpho's `seizedAssets` mode:
    /// `repaidShares` must be 0) and paying at most `maxRepaid x seized / seizedAssets` imdUSD from the float.
    function liquidate(
        MarketParams calldata p,
        address borrower,
        uint256 seizedAssets,
        uint256 repaidShares,
        uint256 maxRepaid
    ) external returns (uint256 seized, uint256 repaid) {
        if (msg.sender != operator) revert NotOperator();
        if (repaidShares != 0) revert SharesMode();
        Id id = Id.wrap(keccak256(abi.encode(p)));
        uint256 n = lender.indexOf(id);
        if (n == 0) revert NotOurMarket(); // an internal review: the float pays only into the lender's approved markets
        uint256 have = morpho.position(id, borrower).collateral;
        uint256 seize = seizedAssets < have ? seizedAssets : have;
        if (seize == 0) revert NothingToSeize();
        uint256 allowed = seize == seizedAssets ? maxRepaid : Math.mulDiv(maxRepaid, seize, seizedAssets);
        imdUSD.forceApprove(address(morpho), allowed);
        (seized, repaid) = morpho.liquidate(p, borrower, seize, 0, "");
        if (repaid > allowed) revert TooMuch(repaid); // unreachable: Morpho pulls through the exact allowance
        imdUSD.forceApprove(address(morpho), 0);
        bool settled;
        uint256 g = gasleft();
        try lender.settle(n - 1) {
            settled = true;
        } catch {
            if (gasleft() < g / 32) revert SettleGasShort(); // as Liquidator.BidGasShort: a starved call leaves ~g / 64
        }
        emit Liquidated(id, borrower, seized, repaid, settled);
    }

    /// @notice The operator takes seized collateral to sell: only the collateral token of a market the lender approved, never
    /// imdUSD (an internal review: the float leaves only by `recover`).
    function take(IERC20 t, uint256 amount) external {
        if (msg.sender != operator) revert NotOperator();
        if (address(t) == address(imdUSD) || !_collateral(address(t))) revert NotCollateral();
        t.safeTransfer(operator, amount);
    }

    /// @dev True if `t` is the collateral token of one of the lender's approved markets (at most MAX_MARKETS rows).
    function _collateral(address t) internal view returns (bool) {
        uint256 n = lender.marketCount();
        for (uint256 i; i < n; ++i) {
            (MarketParams memory p,,) = lender.marketOf(i);
            if (p.collateralToken == t) return true;
        }
        return false;
    }

    /// @notice The Safe sends anything held here to the Treasury.
    function recover(IERC20 t, uint256 amount) external {
        if (msg.sender != governor) revert NotGovernor();
        t.safeTransfer(treasury, amount);
    }
}
