// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ThreeChains} from "./ThreePaths.t.sol";
import {ImdBridge} from "../../src/bridge/ImdBridge.sol";
import {LzPaths} from "../../script/LzPaths.sol";

/// Found by an internal review, then a governance decision (a review before wave 6), numbers
/// raised by a later governance decision.
/// PROPERTY: traffic the limiter accepts can never trip a path's queue breaker: with limit 50,000 per 4-day window (at most
/// 100,000 in any four days) and the breaker 100,000 over 4 UTC days, whatever honest or griefing traffic fits under the limit,
/// in any sizes and timing, never stops other users' claims. The limiter refuses at the source first.
/// (The structural rule, limit x (1 + span / window) <= breaker on every path both ways, is test/unit/LzPaths.t.sol.)
contract AuditD1BridgeLimitTest is ThreeChains {
    function setUp() public {
        _setUpThree();
        _openAll();
    }

    function _tripped() internal view returns (bool t) {
        (,, t,,,,) = br[0].breakers(BS);
    }

    function test_aFullWindowInOneTransferDoesNotTrip() public {
        address bob = makeAddr("bob");
        address whale = makeAddr("whale");
        assertEq(br[0].availableIn(BS), LzPaths.LIMIT);
        (, bool ok1) = _inbound(2, bob, LzPaths.INSTANT_CAP + 2_000e18); // over the instant cap: queued
        assertTrue(ok1);
        uint256 rest = br[0].availableIn(BS);
        (, bool ok2) = _inbound(2, whale, rest); // everything the limit still takes, in one message
        assertTrue(ok2);
        assertFalse(_tripped(), "a path's whole limit fits under its breaker");
        // bob's claim matures and pays
        vm.warp(vm.getBlockTimestamp() + 12 hours + 1);
        bytes32 key = keccak256(abi.encodePacked(uint64(1), BS, _b32(address(br[2])), ET, _b32(address(br[0]))));
        br[0].claim(BS, key);
    }

    /// Was proof-r1-5 test_D1_twoInLimitTransfersTripThePath / test_D1b_aQuarterOfTheLimitADayTrips, rescaled x4 with the
    /// numbers: transfers of 44% of the breaker (the reviewer's 11,010 of 25,000,
    /// now 44,040) and 26% of it a day (the reviewer's 6,500, now 26,000), together past the breaker if admitted; the second
    /// large one is refused at the source by the limit, and 26,000 a day for four days does not fit either.
    function test_D1_theReviewersTrafficIsRefusedBeforeItTrips() public {
        address whale = makeAddr("whale");
        assertGt(2 * uint256(44_040e18) + 4 * uint256(26_000e18), LzPaths.QUEUE_BREAKER, "the traffic would trip the breaker if admitted");
        (, bool ok1) = _inbound(2, whale, 44_040e18);
        assertTrue(ok1);
        vm.warp(vm.getBlockTimestamp() + 2 minutes);
        assertLt(br[0].availableIn(BS), 44_040e18, "the limit refuses the second one");
        for (uint256 d; d < 4; ++d) {
            vm.warp(vm.getBlockTimestamp() + 20 hours);
            uint256 a = br[0].availableIn(BS);
            if (a >= 26_000e18) _inbound(2, whale, 26_000e18);
            assertFalse(_tripped());
        }
    }

    /// The property over sizes and timing: a griefer sends everything the limit admits, in random slices at random times
    /// (several per block), for eight days; the path never trips.
    function testFuzz_inLimitTrafficNeverTrips(uint256 seed) public {
        address whale = makeAddr("whale");
        for (uint256 k; k < 40; ++k) {
            uint256 r = uint256(keccak256(abi.encode(seed, k)));
            uint256 avail = br[0].availableIn(BS);
            uint256 a = r % 3 == 0 ? avail : bound(r >> 8, 0, avail);
            if (a >= 10e18) {
                (, bool ok) = _inbound(2, whale, a);
                assertTrue(ok, "inside the limit");
            }
            assertFalse(_tripped(), "in-limit traffic tripped the breaker");
            if (r & 0x10000 != 0) vm.warp(vm.getBlockTimestamp() + bound(r >> 32, 1, 1 days));
        }
    }
}
