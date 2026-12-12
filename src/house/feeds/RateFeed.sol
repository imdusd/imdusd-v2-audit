// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IFeed} from "../../interfaces/IFeed.sol";
import {RateFeed as CoreRateFeed} from "../../feeds/RateFeed.sol";
import {FeedTraits} from "../../feeds/FeedTraits.sol";

/// @notice The core's capped share-rate price (src/feeds/RateFeed.sol: rate, cap, poke, value, age, `converged`), plus the two
/// traits the house Pricer's twin rule reads: `proven` and `attested`.
contract RateFeed is CoreRateFeed {
    constructor(address rateSource_, bytes4 selector_, bool passOneE18_, IFeed underlying_, uint256 maxGrowthPerSecond_)
        CoreRateFeed(rateSource_, selector_, passOneE18_, underlying_, maxGrowthPerSecond_)
    {}

    /// @notice The underlying is a proven pool price (or a product over one) AND the rate source has no attester in its path
    /// (FeedTraits.attesterFree: a vault, wstETH, a proven price). Audit wave 5, low: as ProductFeed requires of its other
    /// input since wave 4 (C5); a swarm leaf as the rate source makes the feed not proven, so the Pricer uses the median rule.
    function proven() external view returns (bool) {
        return FeedTraits.proven(underlying) && FeedTraits.attesterFree(IFeed(rateSource));
    }

    /// @notice The capped rate times the underlying's attested value (FeedTraits.attested): what this feed would read with
    /// no clamp on the underlying. The rate is read live, as in `latestValue`.
    function attested() external view returns (uint256) {
        uint256 r = rate();
        uint256 u = FeedTraits.attested(underlying);
        if (u != 0 && r > type(uint256).max / u) return 0; // wave-7 judge L1: too large reads as no attested value
        return r * u / 1e18;
    }
}
