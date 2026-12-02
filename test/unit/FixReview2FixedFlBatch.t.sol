// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {FixedBase} from "../utils/FixedBase.sol";
import {FixedLoans} from "../../src/spokes/FixedLoans.sol";
import {FlGate} from "../../script/launch/FlGate.sol";

/// REGRESSION, a review before wave 7 (the review's proof passed before the fix: a stranger's apply of a
/// matured SET_TERMS in front of the weekly FL file reverted the whole MultiSend, the risk-reducing lower included).
/// PROPERTY: no stranger's apply can revert an FL file SafeBatch.fl builds. fl() now refuses to build while FlGate.blocking
/// (SET_TERMS or SET_LIMITS pending, matured or not) is non-zero; for every other pending set, any subset a stranger applies
/// in front (in any order, once matured) leaves the file executable: the lower lands and the affirm binds the numbers read.
contract FixReview2FixedFlBatchTest is FixedBase {
    /// The Safe's MultiSend, modelled: all or nothing, as the governor.
    function flBatch(uint128 p, bytes32 h) external {
        vm.startPrank(governor);
        fl.lowerLendPrice(p);
        fl.affirm(h);
        vm.stopPrank();
    }

    /// The reviewer's scenario: the gate refuses to build (so the file that would revert is never signed).
    function test_FR2D3_matureSetTermsBlocksTheBuild() public {
        _affirm();
        FixedLoans.Terms memory t = _terms();
        t.feeBps += 1;
        _gov(abi.encode(uint8(2), t));
        assertTrue(FlGate.blocking(fl.pendingKinds()) != 0, "unmatured: refused already (it may mature before execution)");
        _pass(48 hours);
        assertTrue(FlGate.blocking(fl.pendingKinds()) != 0, "matured: refused");
        // after the apply (anyone), the file builds and nothing can revert it
        vm.prank(stranger);
        fl.applyPending(2);
        assertEq(FlGate.blocking(fl.pendingKinds()), 0);
        uint128 p = fl.lendPrice() * 9 / 10;
        this.flBatch(p, keccak256(abi.encode(p, fl.terms(), fl.limits())));
        assertEq(fl.lendPrice(), p);
        assertEq(fl.affirmedAt(), vm.getBlockTimestamp());
    }

    function test_FR2D3_gateKindsAreFixedLoansKinds() public view {
        assertEq(FlGate.SET_TERMS, fl.SET_TERMS());
        assertEq(FlGate.SET_LIMITS, fl.SET_LIMITS());
    }

    function test_FR2D3_setLimitsBlocksTheBuild() public {
        FixedLoans.Limits memory l = _limits();
        l.dailyLimit += 1;
        _gov(abi.encode(uint8(3), l));
        assertTrue(FlGate.blocking(fl.pendingKinds()) != 0);
    }

    /// FUZZ: any pending set the gate lets through (SET_LEND_PRICE raise, UNPAUSE after a pause, or none), matured or not,
    /// any subset applied by a stranger in front in either order: the FL file built before those applies lands.
    function testFuzz_FR2D3_whatTheGatePassesNoApplyCanRevert(uint8 which, uint8 applied, uint32 wait, uint16 cut) public {
        _affirm();
        bool paused = which & 4 != 0;
        if (paused) {
            vm.prank(governor);
            fl.pause();
        }
        if (which & 1 != 0) _gov(abi.encode(uint8(1), uint128(uint256(fl.lendPrice()) * 12 / 10)));
        if (paused && which & 2 != 0) _gov(abi.encode(uint8(4)));
        // sometimes a SET_TERMS too: then the gate must refuse
        if (which & 8 != 0) {
            FixedLoans.Terms memory t = _terms();
            t.feeBps += 1;
            _gov(abi.encode(uint8(2), t));
        }
        _pass(uint256(wait) % 4 days);
        // the build
        uint128 p = uint128(uint256(fl.lendPrice()) * (5_000 + uint256(cut) % 5_000) / 10_000);
        bytes32 h = keccak256(abi.encode(p, fl.terms(), fl.limits()));
        if (FlGate.blocking(fl.pendingKinds()) != 0) {
            assertTrue(which & 8 != 0, "refused with nothing that could revert it pending");
            return;
        }
        // the strangers in front, any order
        uint8[4] memory kinds = applied & 1 == 0 ? [uint8(1), 4, 2, 3] : [uint8(2), 4, 1, 3];
        for (uint256 i; i < 4; ++i) {
            if (applied & (2 << i) == 0) continue;
            vm.prank(stranger);
            try fl.applyPending(kinds[i]) {} catch {}
        }
        this.flBatch(p, h);
        assertEq(fl.lendPrice(), p, "the lower landed");
        assertEq(fl.affirmedAt(), vm.getBlockTimestamp(), "affirmed");
        assertEq(fl.configHash(), h);
    }
}
