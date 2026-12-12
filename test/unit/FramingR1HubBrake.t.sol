// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {W6Spoke, W6Stub} from "./AuditW6JudgeHub.t.sol";
import {Gov} from "../utils/Gov.sol";

/// A review before wave 7 (hub + core brake). Behaviour the review found untested or stated wrongly:
///  R1a  regression: the SECOND of the two reserve kinds pending keeps the low-water mark the first started (the mutant
///       "every reserve-kind propose restarts reserveLow" survived every hub suite before this test).
///  R1b  KNOWN (spoke trust model): an exotic spoke's own fresh mint, paid into the reserve and then reported as its own
///       loss, moves a non-exotic row's bad into `covered` and leaves an exotic loss the core's exotic margin forgives; the
///       core brake reads min(exoticMargin, the spoke's room) less. Our spokes never do it; the tests pin the bound.
///  R1c  KNOWN: a record of 0 reads as none, so until two buckets after the first ever mint (seed 0, no genesis mint: the
///       first 1-2 h of each chain's launch) feeBase() == circulating() and a fresh mint counts at once.
///  Record guards: `_noteStart`'s `rec != 0` guards only matter while the chain's clock is in bucket 0 or 1 (a test chain);
///       feeBase's `m == 0 ||` is the record-0 window (R1c).
contract FramingR1HubBrakeTest is Test {
    ImdUSD usd;
    MinterHub hub;
    W6Spoke stable; // row 0, not exotic
    W6Spoke exotic; // row 1, exotic
    address gov = address(0x5AFE);
    address treasury = address(0x7EA5);
    uint128 constant FLOOR = 100_000e18;
    uint32 constant MULT = 3;
    uint256 constant MARGIN = 15_000e18; // Parameters.exoticMargin, Ethereum genesis PLACEHOLDER (DeployConfig)

    function setUp() public {
        vm.warp(1_800_000_000);
        usd = new ImdUSD(address(this), 1_000_000e18, address(0));
        hub = new MinterHub(usd, Gov.tl(gov), treasury, 1_000_000e18, FLOOR, FLOOR, MULT);
        usd.wire(address(new W6Stub()), address(hub), address(new W6Stub()));
        stable = new W6Spoke(hub);
        exotic = new W6Spoke(hub);
        MinterHub.NewSpoke[] memory rows = new MinterHub.NewSpoke[](2);
        rows[0] = MinterHub.NewSpoke(address(stable), 300_000e18, false, 0);
        rows[1] = MinterHub.NewSpoke(address(exotic), 100_000e18, true, 0);
        vm.prank(gov);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x10), rows));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(hub), 0x10);
    }

    /// The hub's part of the core brake (LedgerBase._checkBrake, src/LedgerBase.sol) at margin MARGIN.
    function _hubPartOfTheBrake() internal view returns (uint256) {
        uint256 h = hub.unbacked();
        uint256 e = hub.exoticUnbacked();
        uint256 m = e < MARGIN ? e : MARGIN;
        return h > m ? h - m : 0;
    }

    /// R1a. SET_EXOTIC_CAP proposed at reserve 50k; a cover drops it to 20k; a refill to 50k; THEN RELEASE_RESERVE is
    /// proposed. The mark stays 20k, so the raise (needs 50k) is refused at apply.
    function test_R1a_secondReserveKindKeepsTheLowWaterMark() public {
        stable.mint(address(stable), 200_000e18);
        stable.pay(50_000e18);
        vm.prank(gov);
        uint256 raiseId = Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x01), uint128(250_000e18)));
        stable.report(30_000e18); // the reserve covers it: 20k
        assertEq(hub.reserveLowOf(raiseId), 20_000e18);
        stable.pay(30_000e18); // refilled to 50k
        vm.prank(gov);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x03), uint256(1e18))); // RELEASE_RESERVE 1: legal at propose
        assertEq(hub.reserveLowOf(raiseId), 20_000e18, "the second reserve kind restarted the mark");
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.exec(address(hub), 0x01);
    }

    /// R1b (known). A NON-exotic loss of 12k brakes in full. The exotic spoke mints 12k from its own room, pays it into the
    /// reserve, reports 12k: the reserve order spends it on row 0's bad (now covered) and leaves the exotic row's 12k as
    /// bad, which the margin forgives. Supply is unchanged (the free mint was burned).
    function test_known_R1b_exoticSpokeOwnMintMovesANonExoticLossUnderTheMargin() public {
        stable.mint(address(stable), 50_000e18);
        stable.report(12_000e18); // reserve empty: row 0 bad 12k
        assertEq(_hubPartOfTheBrake(), 12_000e18, "a non-exotic loss brakes in full");
        uint256 supply = usd.totalSupply();
        exotic.mint(address(exotic), 12_000e18);
        exotic.pay(12_000e18);
        assertEq(_hubPartOfTheBrake(), 0, "while parked: nothing read");
        exotic.report(12_000e18);
        assertEq(usd.totalSupply(), supply, "the free mint is gone again");
        (,,,,,, uint128 bad0,, uint128 covered0) = hub.rows(0);
        (,,,,,, uint128 bad1,, uint128 covered1) = hub.rows(1);
        assertEq(bad0, 0);
        assertEq(covered0, 12_000e18, "row 0's loss reads 'paid by the reserve'");
        assertEq(bad1, 12_000e18, "the exotic row holds the loss");
        assertEq(covered1, 0);
        assertEq(_hubPartOfTheBrake(), 0, "inside the margin: the brake no longer reads it");
    }

    /// R1b (known): the bound. A 20k non-exotic loss moved the same way still brakes by what exceeds the margin (20k - 15k).
    function test_known_R1b_boundIsTheMargin() public {
        stable.mint(address(stable), 50_000e18);
        stable.report(20_000e18);
        assertEq(_hubPartOfTheBrake(), 20_000e18);
        exotic.mint(address(exotic), 20_000e18);
        exotic.pay(20_000e18);
        exotic.report(20_000e18);
        assertEq(hub.exoticUnbacked(), 20_000e18);
        assertEq(_hubPartOfTheBrake(), 20_000e18 - MARGIN, "only min(margin, room) of it is forgiven");
    }

    /// R1c (known). No supply recorded yet. The first mint's bucket and the next read feeBase() == circulating().
    function test_known_R1c_recordZeroWindowCountsAFreshMintAtOnce() public {
        stable.mint(address(stable), 10_000e18); // first mint ever: the record holds 0
        stable.mint(address(stable), 90_000e18); // a later transaction, same bucket
        assertEq(usd.feeBase(), 100_000e18, "fresh supply counted at once");
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        stable.mint(address(stable), 100_000e18);
        assertEq(usd.feeBase(), 200_000e18, "still at once in the next bucket (previous record 0)");
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        stable.mint(address(stable), 50_000e18);
        assertEq(usd.feeBase(), 100_000e18, "from the third bucket the rule holds: bucket 2's 100k and this 50k wait");
    }

    /// `_noteStart` guard 1 (`rb == b && rec != 0`): on a clock in bucket 0 an all-zero record is no record, so the first
    /// non-zero transaction-start supply is recorded and later mints in the bucket wait.
    function test_bucketZero_firstNonZeroStartIsRecorded() public {
        vm.warp(1); // bucket 0
        stable.mint(address(stable), 100_000e18); // pre 0: the record stays all-zero
        stable.mint(address(stable), 100_000e18); // pre 100k: recorded
        stable.mint(address(stable), 50_000e18);
        assertEq(usd.feeBase(), 100_000e18, "the 100k start stood; this bucket's mints wait");
    }

    /// `_noteStart` guard 2 (`rb + 1 == b && rec != 0`): in bucket 1 an all-zero record is not a previous bucket of 0.
    function test_bucketOne_emptyRecordIsNotAPreviousBucket() public {
        vm.warp(1); // bucket 0
        stable.mint(address(stable), 100_000e18); // pre 0: the record stays all-zero
        vm.warp(3601); // bucket 1
        stable.mint(address(stable), 10_000e18); // pre 100k: both halves of the record = 100k
        assertEq(usd.feeBase(), 100_000e18, "the 10k waits; 100k stood");
    }
}
