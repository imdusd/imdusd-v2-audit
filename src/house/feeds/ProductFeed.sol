// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IFeed} from "../../interfaces/IFeed.sol";
import {ProductFeed as CoreProductFeed} from "../../feeds/ProductFeed.sol";
import {FeedTraits} from "../../feeds/FeedTraits.sol";

/// @notice The core's `a * b / 1e18` (src/feeds/ProductFeed.sol: value, age, staleness, `converged`), plus the two traits the
/// house Pricer's twin rule reads: `proven` and `attested`.
contract ProductFeed is CoreProductFeed {
    constructor(IFeed a_, IFeed b_) CoreProductFeed(a_, b_) {}

    /// @notice An input is a proven pool price AND the other has no attester in its path (it is proven too, or answers no
    /// `converged()`: FeedTraits.attesterFree). Audit wave 4, C5: `proven(a) || proven(b)` called a product of a proven
    /// price and a swarm leaf proven, giving the Pricer's twin rule to a spot an attester can hold clamped. The deploy graph
    /// pairs the proven price with Chainlink ETH/USD only (DeployConfig F_IMD_USD_PROVEN; DeployBase._provenAtDeploy mirrors
    /// this rule). Conservative: a product over a composite of attester-free feeds reads not proven (median rule, safe side).
    function proven() external view returns (bool) {
        return (FeedTraits.proven(a) && FeedTraits.attesterFree(b)) || (FeedTraits.proven(b) && FeedTraits.attesterFree(a));
    }

    /// @notice `a * b / 1e18` of the inputs' attested values (FeedTraits.attested): what the product would read with no clamp.
    function attested() external view returns (uint256) {
        uint256 va = FeedTraits.attested(a);
        uint256 vb = FeedTraits.attested(b);
        if (vb != 0 && va > type(uint256).max / vb) return 0; // wave-7 judge L1: too large reads as no attested value
        return va * vb / 1e18;
    }
}
