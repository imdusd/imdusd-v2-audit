// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {SeatFeed} from "src/house/feeds/SeatFeed.sol";
import {Leaf} from "test/house/unit/AuditW3SeatClockUnpriced.t.sol";

/// @notice Goal audit (job 92cb2435) HS-2 (fixed in code): SeatFeed's fall cap holds against the LIVE
/// accepted value in every order of attestations and pokes (NatSpec: "an unpoked fall is capped harder, never looser").
/// The goal proof (an unpoked rise, then a fall replacing it unpoked: 2 -> 1 in one step) fails before the fix.
contract GoalESeatFeedCapTest is Test {
    uint256 constant T0 = 1_800_000_000;
    Leaf median;
    Leaf spot;
    Leaf eth;
    SeatFeed feed;

    function setUp() public {
        vm.warp(T0);
        median = new Leaf(26 hours, 100);
        spot = new Leaf(26 hours, 100);
        eth = new Leaf(1 hours + 10 minutes, 0);
        median.set(1e18, uint64(T0), 100);
        spot.set(1e18, uint64(T0), 100);
        eth.set(3000e18, uint64(T0), 0);
        feed = new SeatFeed(median, spot, eth);
    }

    function _floor(uint256 prev) internal pure returns (uint256) {
        return prev * 8000 / 10_000;
    }

    /// The goal proof: an honest rally (or a wash pump within the leaf cap) not yet poked, then a fall in the next block
    /// ordered ahead of the keeper's poke. The accepted median fell 50% in one new attestation.
    function test_HS2_unpokedRiseThenFallIsCapped() public {
        vm.warp(T0 + 1);
        median.set(2e18, uint64(T0 + 1), 100);
        uint256 a1 = feed.acceptedMedian();
        vm.warp(T0 + 2);
        median.set(1e18, uint64(T0 + 2), 100);
        uint256 a2 = feed.acceptedMedian();
        assertGe(a2, _floor(a1), "accepted median fell more than 20% in one new attestation");
        feed.poke();
        assertGe(feed.acceptedMedian(), _floor(a1), "after the poke too");
    }

    /// A rise is read once recorded (anyone's poke), then a fall replacing it unpoked is capped against it.
    function test_HS2_recordedRiseThenUnpokedFallIsCapped() public {
        vm.warp(T0 + 1);
        median.set(2e18, uint64(T0 + 1), 100);
        assertEq(feed.acceptedMedian(), 1e18, "an unrecorded rise waits for a poke");
        feed.poke();
        assertEq(feed.acceptedMedian(), 2e18, "recorded: read");
        vm.warp(T0 + 2);
        median.set(1e18, uint64(T0 + 2), 100);
        assertEq(feed.acceptedMedian(), 1.6e18, "a 20% step from the live 2.0");
    }

    /// An equal-time replacement of a recorded rise cannot undo it in one step either (it kept the old base before).
    function test_HS2_equalTimeReplacementOfARecordedRiseIsCapped() public {
        vm.warp(T0 + 1);
        median.set(2e18, uint64(T0 + 1), 100);
        feed.poke();
        median.set(1e18, uint64(T0 + 1), 100); // same issuedAt, lower value
        assertEq(feed.acceptedMedian(), 1.6e18);
        feed.poke();
        assertEq(feed.acceptedMedian(), 1.6e18);
        // Alternating the two equal-time attestations never ratchets the value down.
        for (uint256 i; i < 5; ++i) {
            median.set(2e18, uint64(T0 + 1), 100);
            feed.poke();
            median.set(1e18, uint64(T0 + 1), 100);
            feed.poke();
        }
        assertEq(feed.acceptedMedian(), 1.6e18, "no ratchet by equal-time replacements");
    }

    /// The figure (sales7d) follows the same rule: an unpoked figure rise then a fall cannot cut it more than 20%.
    function test_HS2_figureUnpokedRiseThenFallIsCapped() public {
        feed.poke();
        vm.warp(T0 + 1);
        median.set(1e18, uint64(T0 + 1), 125);
        uint256 f1 = feed.acceptedFigure();
        vm.warp(T0 + 2);
        median.set(1e18, uint64(T0 + 2), 50);
        assertGe(feed.acceptedFigure(), _floor(f1), "figure fell more than 20% in one attestation");
    }

    /// Fuzz: any order of new attestations (newer or equal time, any value and figure) and pokes; after every action the
    /// accepted median and figure are at least 80% of what they were just before it.
    function testFuzz_HS2_capHoldsInEveryOrder(uint256[16] memory vals, uint8[16] memory ops, uint8[16] memory figs) public {
        uint64 t = uint64(T0);
        uint256 m = feed.acceptedMedian();
        uint256 f = feed.acceptedFigure();
        for (uint256 i; i < 16; ++i) {
            uint8 op = ops[i] % 4;
            if (op == 0) {
                feed.poke();
            } else {
                if (op == 1) t += uint64(1 + (vals[i] % 3)); // a strictly newer attestation (op 2, 3: equal time)
                vm.warp(t);
                uint256 v = bound(vals[i], 1e15, 1e21);
                median.set(v, t, figs[i]);
                if (op == 3) feed.poke();
            }
            uint256 m2 = feed.acceptedMedian();
            uint256 f2 = feed.acceptedFigure();
            assertGe(m2, _floor(m), "median: fall cap broken against the live value");
            assertGe(f2, _floor(f), "figure: fall cap broken against the live value");
            (m, f) = (m2, f2);
        }
    }

    function _ceil(uint256 prev) internal pure returns (uint256) {
        return prev * 12_500 / 10_000 + 1;
    }

    /// A review (FR-1, the proof inverted): alternating two equal-time attestations with pokes must not step the
    /// FIGURE up past the wave-1 M5 cap (+25% (+1) per new attestation time). Before the fix it reached 250 in 12 pokes.
    function test_FR1_equalTimeReplacementsNeverRatchetTheFigureUp() public {
        feed.poke();
        assertEq(feed.acceptedFigure(), 100);
        vm.warp(T0 + 1);
        median.set(1e18, uint64(T0 + 1), 250);
        feed.poke();
        assertEq(feed.acceptedFigure(), 126, "one new attestation: +25% (+1)");
        for (uint256 i; i < 6; ++i) {
            median.set(1e18 + 1, uint64(T0 + 1), 250);
            feed.poke();
            median.set(1e18, uint64(T0 + 1), 250);
            feed.poke();
        }
        assertEq(feed.acceptedFigure(), 126, "figure rise cap bypassed by equal-time replacements");
        // The next NEW time steps the ceiling from the recorded 126: 126 x 1.25 + 1 = 158.
        vm.warp(T0 + 2);
        median.set(1e18, uint64(T0 + 2), 250);
        feed.poke();
        assertEq(feed.acceptedFigure(), 158, "a new time moves the ceiling");
        // The fall side still holds against the live value: a low equal-time replacement steps 20% from 158, not from 126.
        median.set(1e18, uint64(T0 + 2), 10);
        assertEq(feed.acceptedFigure(), 127, "158 x 0.8, rounded up (goal audit 2 SFJ-2)");
        feed.poke();
        assertEq(feed.acceptedFigure(), 127);
        // and the same-time ceiling still binds after the fall was recorded
        median.set(1e18, uint64(T0 + 2), 250);
        feed.poke();
        assertEq(feed.acceptedFigure(), 158);
    }

    /// Fuzz FR-1 + HS-2: any order of equal-time replacements, pokes and new attestations. After every action the accepted
    /// median and figure are >= 80% of the live value just before it, and the figure never exceeds 25% (+1) over the
    /// accepted figure last RECORDED before its attestation time began.
    function testFuzz_FR1_figureRiseAndFallCapsInEveryOrder(uint256[24] memory vals, uint8[24] memory ops, uint16[24] memory figs)
        public
    {
        uint64 t = uint64(T0);
        uint256 m = feed.acceptedMedian();
        uint256 f = feed.acceptedFigure();
        uint256 rec = f; // the accepted figure as last recorded (the constructor recorded T0's)
        uint256 ceil = _ceil(rec);
        for (uint256 i; i < 24; ++i) {
            uint8 op = ops[i] % 5;
            if (op == 0) {
                feed.poke();
            } else {
                if (op == 1) {
                    t += uint64(1 + (vals[i] % 3));
                    ceil = _ceil(rec); // a new time steps from the recorded accepted figure
                }
                vm.warp(t);
                median.set(bound(vals[i], 1e15, 1e21), t, figs[i]);
                if (op >= 3) feed.poke();
            }
            uint256 m2 = feed.acceptedMedian();
            uint256 f2 = feed.acceptedFigure();
            if (op == 0 || op >= 3) rec = f2; // after a poke the live reading is the recorded one
            assertGe(m2, _floor(m), "median: fall cap broken against the live value");
            assertGe(f2, _floor(f), "figure: fall cap broken against the live value");
            assertLe(f2, ceil, "figure: rise cap (+25% (+1) per new attestation time) broken");
            (m, f) = (m2, f2);
        }
    }
}
