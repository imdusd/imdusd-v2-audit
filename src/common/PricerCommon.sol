// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IFeed} from "../interfaces/IFeed.sol";

/// @notice What the core Pricer and the house's read the same way (the structure pass): a leg and its freshness,
/// the two legs' agreement, the borrow ceiling and the depeg breaker. The quote itself differs (the house adds NHI, the live
/// pool leg, converged legs and the twin rule), so each Pricer keeps its own `quoteAt`.
abstract contract PricerCommon {
    /// @dev A leg's value, and whether it may be used: non-zero and not stale (staleness is read only for a non-zero value).
    function _fresh(IFeed f) internal view returns (uint256 v, bool ok) {
        (v,) = f.latestValue();
        ok = v != 0 && !f.isStale();
    }

    /// @dev The spot leg beside a usable median `m`. One feed in both slots: the median read is the spot read.
    function _spotLeg(IFeed median, IFeed spot, uint256 m) internal view returns (uint256 s, bool ok, bool same) {
        same = address(spot) == address(median);
        (s, ok) = same ? (m, true) : _fresh(spot);
    }

    /// @dev The legs within `skew` of each other, measured against the median.
    function _within(uint256 m, uint256 s, uint256 skew) internal pure returns (bool) {
        return Math.mulDiv(m > s ? m - s : s - m, 1e18, m) <= skew;
    }

    /// @dev The price a borrow is measured at: `low` under the type's ceiling (0 = none).
    function _underCap(uint256 low, uint256 ceiling) internal pure returns (uint256) {
        return ceiling != 0 && ceiling < low ? ceiling : low;
    }

    /// @dev True when the stablecoin's Chainlink answer is below the floor, or unreadable.
    function _depegged(address aggregator, uint256 floor) internal view returns (bool) {
        if (aggregator == address(0) || floor == 0) return false;
        (bool ok, bytes memory data) = aggregator.staticcall(abi.encodeWithSignature("latestRoundData()"));
        (bool okd, bytes memory dd) = aggregator.staticcall(abi.encodeWithSignature("decimals()"));
        if (!ok || !okd || data.length < 160 || dd.length < 32) return true;
        (, int256 answer,,,) = abi.decode(data, (uint80, int256, uint256, uint256, uint80));
        uint256 dec = abi.decode(dd, (uint256));
        if (answer <= 0 || dec > 36) return true;
        return uint256(answer) * 10 ** (36 - dec) / 1e18 < floor;
    }
}
