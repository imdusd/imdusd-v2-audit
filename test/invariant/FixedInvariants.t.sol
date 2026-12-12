// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {FixedBase} from "../utils/FixedBase.sol";
import {FixedHandler} from "../utils/FixedHandler.sol";
import {ReachGate} from "../utils/ReachGate.sol";

/// @notice Fixed-loan invariants (I1-I8) under every actor in any order: three borrowers, payers, buyers,
/// strangers forfeiting / closing / applying matured proposals, the Safe in any governance order on the spoke and on the hub,
/// vault donations, hold stamps, reserve gifts, covers and time.
contract FixedInvariantsTest is FixedBase, ReachGate {
    FixedHandler h;

    function setUp() public override {
        super.setUp();
        address dave = makeAddr("dave");
        imd.mint(dave, 800_000e18);
        faucet.mint(dave, 500_000e18);
        vm.startPrank(dave);
        imd.approve(address(simd), type(uint256).max);
        simd.deposit(800_000e18, dave);
        simd.approve(address(fl), type(uint256).max);
        usd.approve(address(fl), type(uint256).max);
        vm.stopPrank();
        // let the hub's exotic room never bind: the spoke's own limits and row are what is under test
        h = new FixedHandler(usd, hub, fl, imd, simd, governor, treasury, [alice, carol, dave]);
        targetContract(address(h));
        bytes4[] memory sel = new bytes4[](1);
        sel[0] = FixedHandler.actHashed.selector; // an internal review: hashed seeds (the dictionary starves most kinds of `act`)
        targetSelector(FuzzSelector(address(h), sel));
    }

    function invariant_I1toI7_noPropertyBrokenByAnyAction() public view {
        assertEq(h.violations(), 0, h.lastViolation());
    }

    /// the campaign must reach every time-gated money path (ReachGate: over the whole campaign, each at least once).
    function afterInvariant() public {
        string[6] memory n = ["extend", "forfeit", "takePart", "takeAll", "close", "gateWarp"];
        uint8[6] memory k = [5, 6, 8, 10, 11, 26];
        string[] memory names = new string[](6);
        uint256[] memory counts = new uint256[](6);
        for (uint256 i; i < 6; ++i) (names[i], counts[i]) = (n[i], h.ok(k[i]));
        _reach("FIXED", names, counts, 5); // gateWarp: logged only
    }

    /// forge-config: default.fuzz.runs = 128
    function testFuzz_I1toI8_everyActorAnyOrder(uint256 seed) public {
        for (uint256 k; k < 160; ++k) {
            h.act(uint256(keccak256(abi.encode(seed, k))));
            if (h.violations() != 0) {
                emit log_named_uint("step", k);
                emit log_named_uint("kind", h.lastKind());
                break;
            }
        }
        assertEq(h.violations(), 0, h.lastViolation());
        h.endAll();
        assertEq(h.violations(), 0, h.lastViolation());
    }

    /// The walk is not hollow: on fixed seeds every kind of action really happens.
    function test_theWalkReachesEveryAction() public {
        vm.pauseGasMetering(); // 1,200 actions with every check after each: over a test's gas limit
        for (uint256 k; k < 1200; ++k) {
            h.act(uint256(keccak256(abi.encode("reach-g", k))));
            if (h.violations() != 0) break;
        }
        assertEq(h.violations(), 0, h.lastViolation());
        string[15] memory names = [
            "open", "", "", "repay part", "repay full", "extend", "forfeit", "", "take part", "", "take all", "close", "take paid off", "", ""
        ];
        for (uint256 k; k < 15; ++k) {
            if (bytes(names[k]).length != 0) emit log_named_uint(names[k], h.ok(k));
        }
        emit log_named_uint("propose", h.ok(19));
        emit log_named_uint("apply", h.ok(20));
        emit log_named_uint("hub apply", h.ok(22));
        emit log_named_uint("extends while an affirm was pending (the extension rule)", h.extendsAcrossApply());
        assertGt(h.ok(0), 25, "opens");
        assertGt(h.ok(3), 5, "partial repays");
        assertGt(h.ok(4), 5, "full repays");
        assertGt(h.ok(5), 3, "extends");
        assertGt(h.ok(6), 5, "forfeits");
        assertGt(h.ok(8), 2, "partial takes");
        assertGt(h.ok(10), 0, "whole takes");
        assertGt(h.ok(11), 1, "closes");
        assertGt(h.ok(12), 0, "takes that paid the debt off and returned the rest");
        assertGt(h.ok(20), 5, "applied by a stranger");
        assertGt(h.ok(22), 1, "hub proposals applied");
        assertGt(h.ok(25), 3, "repaid for another");
    }
}
