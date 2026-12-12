// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {FixedBase} from "../utils/FixedBase.sol";
import {FixedLoans} from "../../src/spokes/FixedLoans.sol";
import {Gov} from "../utils/Gov.sol";

/// The FL Safe file: [lowerLendPrice(p), affirm(h)], h = hash of (p, terms, limits) read at build.
/// History: a review of the wave-6 fixes (D3) (a stranger's apply of a matured SET_TERMS in front of the file reverted the whole
/// MultiSend, the risk-reducing lower included) was answered by a build gate (FlGate: never build across a pending SET_TERMS
/// / SET_LIMITS) and, in wave 7, by the one-call `lowerAndAffirm`. The structure pass removed
/// both: only the Safe executes a queued change.
/// PROPERTY: no stranger can revert an FL file, WHATEVER is queued for FixedLoans (SET_TERMS and SET_LIMITS included, matured
/// or not): the lower lands and the affirm binds the numbers the Safe read.
/// The Safe's own order stays the Safe's: if it executes a SET_TERMS / SET_LIMITS between the build and the file, the affirm
/// reverts ConfigChanged and the file with it (all or nothing); the file rebuilt after the execute lands.
/// CONVERTED: testFuzz_FR2D3_whatTheGatePassesNoApplyCanRevert -> testFuzz_G2_noStrangerCanRevertTheFlFile (the gate is gone,
/// so every queued set is in scope; the strangers' applies are asserted refused). DELETED with FlGate:
/// test_FR2D3_matureSetTermsBlocksTheBuild, test_FR2D3_gateKindsAreFixedLoansKinds, test_FR2D3_setLimitsBlocksTheBuild.
contract FixReview2FixedFlBatchTest is FixedBase {
    /// The Safe's MultiSend, modelled: all or nothing, as the governor.
    function flBatch(uint128 p, bytes32 h) external {
        vm.startPrank(governor);
        fl.lowerLendPrice(p);
        fl.affirm(h);
        vm.stopPrank();
    }

    function _queueSome(uint8 which) internal returns (bool paused) {
        paused = which & 4 != 0;
        if (paused) {
            vm.prank(governor);
            fl.pause();
        }
        if (which & 1 != 0) _gov(abi.encode(uint8(1), uint128(uint256(fl.lendPrice()) * 12 / 10)));
        if (paused && which & 2 != 0) _gov(abi.encode(uint8(4)));
        if (which & 8 != 0) {
            FixedLoans.Terms memory t = _terms();
            t.feeBps += 1;
            _gov(abi.encode(uint8(2), t));
        }
        if (which & 16 != 0) {
            FixedLoans.Limits memory l = _limits();
            l.dailyLimit += 1;
            _gov(abi.encode(uint8(3), l));
        }
    }

    /// FUZZ: any queued set, matured or not; strangers try every queued kind in front (refused): the FL file lands.
    function testFuzz_G2_noStrangerCanRevertTheFlFile(uint8 which, uint32 wait, uint16 cut) public {
        _affirm();
        _queueSome(which);
        _pass(uint256(wait) % 4 days);
        uint128 p = uint128(uint256(fl.lendPrice()) * (5_000 + uint256(cut) % 5_000) / 10_000);
        bytes32 h = keccak256(abi.encode(p, fl.terms(), fl.limits())); // the build
        uint256 queued = Gov.countOf(address(fl));
        for (uint8 k = 1; k <= 4; ++k) {
            if (Gov.idOf(address(fl), k) != 0) Gov.strangerCannotExec(address(fl), k);
        }
        assertEq(Gov.countOf(address(fl)), queued, "a stranger landed or dropped a queued change");
        this.flBatch(p, h);
        assertEq(fl.lendPrice(), p, "the lower landed");
        assertEq(fl.affirmedAt(), vm.getBlockTimestamp(), "affirmed");
        assertEq(fl.configHash(), h);        // lowerLendPrice only lowers: a figure at or above the price in force is a no-op (the affirm stands)
        vm.prank(governor);
        fl.lowerLendPrice(uint128(uint256(p) + 1 + cut));
        assertEq(fl.lendPrice(), p, "lowerLendPrice raised the price");
        assertEq(fl.configHash(), h);
    }

    /// The Safe's own order (kind 2 = SET_TERMS, 3 = SET_LIMITS): its execute between build and file reverts the file whole;
    /// rebuilt against the numbers in force it lands. A SET_LEND_PRICE raise executed in between does not (the lower undoes it
    /// and the hash binds p).
    function testFuzz_G2_theSafesOwnExecuteBetweenBuildAndFile(uint8 kind, uint16 cut) public {
        _affirm();
        kind = uint8(bound(kind, 1, 3));
        _queueSome(kind == 1 ? 1 : kind == 2 ? 8 : 16);
        uint128 p = uint128(uint256(fl.lendPrice()) * (5_000 + uint256(cut) % 5_000) / 10_000);
        bytes32 h = keccak256(abi.encode(p, fl.terms(), fl.limits()));
        _pass(48 hours);
        Gov.exec(address(fl), kind);
        if (kind == 1) {
            this.flBatch(p, h);
        } else {
            uint128 before = fl.lendPrice();
            vm.expectRevert(FixedLoans.ConfigChanged.selector);
            this.flBatch(p, h);
            assertEq(fl.lendPrice(), before, "all or nothing");
            assertEq(fl.affirmedAt(), 0, "an executed change stops new loans until an affirm of the new numbers");
            this.flBatch(p, keccak256(abi.encode(p, fl.terms(), fl.limits()))); // rebuilt
        }
        assertEq(fl.lendPrice(), p);
        assertEq(fl.affirmedAt(), vm.getBlockTimestamp());
    }
}
