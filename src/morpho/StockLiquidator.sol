// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IMorpho, MarketParams, Id} from "../vendor/morpho/IMorpho.sol";
import {IMorphoLender} from "./IMorphoLender.sol";

interface ICheckpoint {
    function checkpoint(uint80 roundId) external;
}

/// @notice Our backstop liquidator for the lender's Morpho markets (D12): the keeper's operator key calls
/// `liquidate`, paid from an imdUSD FLOAT this contract holds (never a hub or module mint), with the oracle's close
/// `checkpoint` bundled first and the lender's `settle` after, so a loss our liquidation realises is reported in the same
/// transaction (hub obligation (c)). Seized collateral stays here until the operator takes it to sell.
/// LIQUIDATIONS STAY OPEN TO ANYONE (the operator rule): Morpho Blue's own `liquidate` is permissionless on our stock
/// markets and the lender's `settle` is anyone's. Only THIS backstop, which spends the protocol's imdUSD float, is gated, and
/// its immutable `operator` is the stocks keeper's liquidation key (StocksConfig.OPERATOR), not the Safe.
/// MAXIMUM PRICE (a review before wave 7, the held median): with `seizedAssets` exact, Morpho pulls `repaid = seized x price / LIF` through
/// this contract's EXACT allowance of `maxRepaid`, so `maxRepaid / seizedAssets` is the operator's maximum price: a price that
/// rose above it before inclusion reverts the liquidation and spends nothing. The keeper passes at most the seized stock's value
/// at the feed's latest answer, and skips while the oracle's price is over that answer x LIF (a held price lagging a fall), so
/// the float never pays above market. No further on-chain guard: the bound is already the allowance.
/// @dev Neither the checkpoint nor the settle can block a liquidation: both are tried. Outputs: the operator (float and
/// seized stock, to refill and sell) and the Treasury (the Safe's `recover`). Allowance to Morpho is exact and reset.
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

    event Liquidated(Id indexed id, address indexed borrower, uint256 seized, uint256 repaid, bool settled);

    constructor(IMorpho morpho_, IMorphoLender lender_, IERC20 imdUSD_, address operator_, address governor_, address treasury_) {
        morpho = morpho_;
        lender = lender_;
        imdUSD = imdUSD_;
        operator = operator_;
        governor = governor_;
        treasury = treasury_;
    }

    /// @notice Liquidate `borrower` in market `p` (Morpho's `seizedAssets` / `repaidShares`: exactly one non-zero), paying
    /// at most `maxRepaid` imdUSD from the float. `checkpointRound` != 0: store the oracle's median close first (tried; the
    /// round held at the close's first sample instant, close - 30 min, as `StockOracle.checkpoint` takes it).
    function liquidate(
        MarketParams calldata p,
        address borrower,
        uint256 seizedAssets,
        uint256 repaidShares,
        uint80 checkpointRound,
        uint256 maxRepaid
    ) external returns (uint256 seized, uint256 repaid) {
        if (msg.sender != operator) revert NotOperator();
        if (checkpointRound != 0) {
            try ICheckpoint(p.oracle).checkpoint(checkpointRound) {} catch {}
        }
        imdUSD.forceApprove(address(morpho), maxRepaid);
        (seized, repaid) = morpho.liquidate(p, borrower, seizedAssets, repaidShares, "");
        if (repaid > maxRepaid) revert TooMuch(repaid); // unreachable: Morpho pulls through the exact allowance
        imdUSD.forceApprove(address(morpho), 0);
        Id id = Id.wrap(keccak256(abi.encode(p)));
        uint256 n = lender.indexOf(id);
        bool settled;
        if (n != 0) {
            try lender.settle(n - 1) {
                settled = true;
            } catch {}
        }
        emit Liquidated(id, borrower, seized, repaid, settled);
    }

    /// @notice The operator takes float or seized collateral (to sell and refill).
    function take(IERC20 t, uint256 amount) external {
        if (msg.sender != operator) revert NotOperator();
        t.safeTransfer(operator, amount);
    }

    /// @notice The Safe sends anything held here to the Treasury.
    function recover(IERC20 t, uint256 amount) external {
        if (msg.sender != governor) revert NotGovernor();
        t.safeTransfer(treasury, amount);
    }
}
