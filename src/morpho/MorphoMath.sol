// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {MarketParams, Market} from "../vendor/morpho/IMorpho.sol";
import {IIrm} from "../vendor/morpho/IIrm.sol";

/// @notice The share and interest arithmetic of Morpho Blue (morpho-blue 339a885: `SharesMathLib`, `MathLib`,
/// `Morpho._accrueInterest`), written out for the lender's reads. Not a copy: the same formulas, checked against live
/// Morpho in `test/fork/MorphoLender.fork.t.sol` (`assets()` before `accrueInterest` == the claim after it).
library MorphoMath {
    uint256 internal constant WAD = 1e18;
    /// @dev Morpho's virtual shares and assets (SharesMathLib): shares are minted ~1e6 per asset on an empty market.
    uint256 internal constant VIRTUAL_SHARES = 1e6;
    uint256 internal constant VIRTUAL_ASSETS = 1;

    function toAssetsDown(uint256 shares, uint256 totalAssets, uint256 totalShares) internal pure returns (uint256) {
        return shares * (totalAssets + VIRTUAL_ASSETS) / (totalShares + VIRTUAL_SHARES);
    }

    function toSharesDown(uint256 assets, uint256 totalAssets, uint256 totalShares) internal pure returns (uint256) {
        return assets * (totalShares + VIRTUAL_SHARES) / (totalAssets + VIRTUAL_ASSETS);
    }

    function toSharesUp(uint256 assets, uint256 totalAssets, uint256 totalShares) internal pure returns (uint256) {
        uint256 d = totalAssets + VIRTUAL_ASSETS;
        return (assets * (totalShares + VIRTUAL_SHARES) + (d - 1)) / d;
    }

    /// @dev e^(x n) - 1 by its first three Taylor terms (MathLib.wTaylorCompounded).
    function wTaylorCompounded(uint256 x, uint256 n) internal pure returns (uint256) {
        uint256 first = x * n;
        uint256 second = first * first / (2 * WAD);
        uint256 third = second * first / (3 * WAD);
        return first + second + third;
    }

    /// @dev The market as `accrueInterest` would leave it now (supply assets, borrow assets, supply shares incl. the
    /// fee recipient's new shares). A market that does not exist (lastUpdate 0) is returned as read.
    function accrued(MarketParams memory p, Market memory m) internal view returns (Market memory) {
        uint256 elapsed = block.timestamp - m.lastUpdate;
        if (elapsed == 0 || m.lastUpdate == 0 || p.irm == address(0) || m.totalBorrowAssets == 0) return m;
        uint256 rate = IIrm(p.irm).borrowRateView(p, m);
        uint256 interest = uint256(m.totalBorrowAssets) * wTaylorCompounded(rate, elapsed) / WAD;
        m.totalBorrowAssets += uint128(interest);
        m.totalSupplyAssets += uint128(interest);
        if (m.fee != 0) {
            uint256 feeAmount = interest * m.fee / WAD;
            m.totalSupplyShares +=
                uint128(toSharesDown(feeAmount, m.totalSupplyAssets - feeAmount, m.totalSupplyShares));
        }
        return m;
    }
}
