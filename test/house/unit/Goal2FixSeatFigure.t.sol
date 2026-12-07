// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {SeatFeed} from "src/house/feeds/SeatFeed.sol";
import {Leaf} from "test/house/unit/AuditW3SeatClockUnpriced.t.sol";

/// @notice Goal audit 2 SFJ-2: SeatFeed's fall cap rounded its lower bound DOWN, so a small figure fell more than
/// 20% per new attestation (4 -> 3, 1 -> 0: the type then priced 0). PROPERTY (SeatFeed NatSpec, "at most 20% down per new
/// attestation"): the accepted figure and the accepted wei median are each >= 80% of the accepted value before the new
/// attestation, in both readers of the rule: the live view (an unrecorded attestation counts downward at once) and the
/// recorded state (after `poke`), and across a run of attestations. The bound is rounded UP (whole seats, whole wei), so a
/// figure of 4 or less cannot fall by attestation at all (one seat is more than 20% of it). The fixed tests FAIL before the fix.
contract Goal2FixSeatFigureTest is Test {
    uint256 constant T0 = 1_800_000_000;
    Leaf median;
    SeatFeed feed;

    function _feedWith(uint256 m, uint256 fig) internal {
        vm.warp(T0);
        median = new Leaf(26 hours, fig);
        Leaf spot = new Leaf(26 hours, fig);
        Leaf eth = new Leaf(1 hours + 10 minutes, 0);
        median.set(m, uint64(T0), fig);
        spot.set(m, uint64(T0), fig);
        eth.set(3000e18, uint64(T0), 0);
        feed = new SeatFeed(median, spot, eth);
    }

    function _floor20(uint256 base) internal pure returns (uint256) {
        return (base * 8000 + 9999) / 10_000;
    }

    /// The finding's cases: 4 -> 0 reads 4 (was 3), 1 -> 0 reads 1 (was 0: unpriced).
    function test_SFJ2_smallFigureFallsAtMost20Percent() public {
        _feedWith(1e18, 4);
        vm.warp(T0 + 1);
        median.set(1e18, uint64(T0 + 1), 0);
        assertGe(feed.acceptedFigure() * 10_000, 4 * 8000, "live view: 4 -> at least 3.2");
        feed.poke();
        assertGe(feed.acceptedFigure() * 10_000, 4 * 8000, "recorded: 4 -> at least 3.2");
    }

    function test_SFJ2_figureOneDoesNotFallToZero() public {
        _feedWith(1e18, 1);
        vm.warp(T0 + 1);
        median.set(1e18, uint64(T0 + 1), 0);
        assertEq(feed.acceptedFigure(), 1, "1 -> 0 would be a 100% fall");
        (uint256 v,) = feed.latestValue();
        assertGt(v, 0, "the type stays priced");
    }

    /// Fuzz over any start, any run of new attestations (figure and median), view and recorded readers.
    function testFuzz_SFJ2_eachNewAttestationFallsAtMost20Percent(uint256 fig0, uint256 m0, uint256[6] memory figs, uint256[6] memory meds)
        public
    {
        fig0 = bound(fig0, 1, 400);
        m0 = bound(m0, 1, 100e18);
        _feedWith(m0, fig0);
        for (uint256 i; i < 6; ++i) {
            uint256 prevF = feed.acceptedFigure();
            uint256 prevM = feed.acceptedMedian();
            uint64 t = uint64(T0 + 1 + i);
            vm.warp(t);
            median.set(bound(meds[i], 1, 100e18), t, bound(figs[i], 0, 500));
            assertGe(feed.acceptedFigure(), _floor20(prevF), "figure, live view");
            assertGe(feed.acceptedMedian(), _floor20(prevM), "median, live view");
            feed.poke();
            assertGe(feed.acceptedFigure(), _floor20(prevF), "figure, recorded");
            assertGe(feed.acceptedMedian(), _floor20(prevM), "median, recorded");
        }
    }
}
