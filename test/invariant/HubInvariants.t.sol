// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {HubBase} from "../utils/HubBase.sol";
import {HubHandler} from "../utils/HubHandler.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {ReachGate} from "../utils/ReachGate.sol";

/// @notice The minter hub's invariants I1 to I7, on the whole system (hub, token, core Ledger, real Migrator) with every
/// actor of the threat model live in the same run: three spokes of which one hostile (any call sequence, also from inside
/// a flash loan's callback: the reentrant one) plus the spokes governance adds during the run, the Migrator, the Safe
/// (instant acts, proposals, cancels), a stranger applying every pending slot in any order, users (cover, donate,
/// borrow), a flash borrower, and time (hours to 15 days: past the 48 h timelock and the 14 d expiry).
/// The handler checks the per-action forms after EVERY call from the call's own logs (test/utils/HubHandler.sol) and
/// records a broken one; the invariants below assert none was recorded and re-check the state forms from outside.
/// Not in this run: a bridge (the per-chain identity with the hub term and a live bridge is BridgeInvariants').
contract HubInvariantsTest is HubBase, ReachGate {
    function setUp() public {
        _setUpHub();
        bytes4[] memory sel = new bytes4[](21);
        sel[0] = HubHandler.spokeMint.selector;
        sel[1] = HubHandler.spokeBurn.selector;
        sel[2] = HubHandler.spokeReport.selector;
        sel[3] = HubHandler.spokePay.selector;
        sel[4] = HubHandler.hostile.selector;
        sel[5] = HubHandler.cover.selector;
        sel[6] = HubHandler.coverFromReserve.selector;
        sel[7] = HubHandler.donate.selector;
        sel[8] = HubHandler.strangerApply.selector;
        sel[9] = HubHandler.warp.selector;
        sel[10] = HubHandler.safeLowerCap.selector;
        sel[11] = HubHandler.safeLowerTotal.selector;
        sel[12] = HubHandler.safeFreeze.selector;
        sel[13] = HubHandler.safeMark.selector;
        sel[14] = HubHandler.safePropose.selector;
        sel[15] = HubHandler.safeCancel.selector;
        sel[16] = HubHandler.migrate.selector;
        sel[17] = HubHandler.coreBorrow.selector;
        sel[18] = HubHandler.spokeRestore.selector;
        sel[19] = HubHandler.repay.selector;
        sel[20] = HubHandler.releaseCovered.selector; // an internal review: the 48 h release lifecycle (0 in 128 runs before)
        targetContract(address(h));
        targetSelector(FuzzSelector(address(h), sel));
    }

    /// Every per-action check of the handler: P1 (used rises only by the spoke's own in-cap mint; used <= max(cap, used
    /// at the last lower)), P2, P3 / I2 (totals after every mint and every toV2), P4, P5, P6 / I4 (a funded burn inside
    /// outstanding never reverts; toV1 never blocked), P7, P9 / I5, P11 / I6, P12, P16.
    function invariant_noPropertyBrokenByAnyAction() public view {
        assertEq(h.violations(), 0, h.lastViolation());
    }

    /// I1 (P1, P2), from outside: the hub's running sums are its rows, and no row is over its cap unless the Safe lowered
    /// the cap under it (then the handler's ghost bound applies, checked per action).
    function invariant_I1_rowsAndSums() public view {
        uint256 used;
        uint256 exotic;
        uint256 bad;
        uint256 covered;
        uint256 marks;
        for (uint256 i; i < hub.spokeCount(); ++i) {
            MinterHub.Spoke memory s = _r(i);
            used += uint256(s.outstanding) + s.bad + s.covered;
            if (s.exotic) exotic += uint256(s.outstanding) + s.bad + s.covered;
            bad += s.bad;
            covered += s.covered;
            if (s.mark != 0) ++marks;
            assertEq(hub.indexOf(s.spoke), i + 1, "rows are never moved");
        }
        assertEq(hub.totalUsed(), used);
        assertEq(hub.exoticUsed(), exotic);
        assertEq(hub.totalBad(), bad);
        assertEq(hub.totalCovered(), covered);
        assertEq(hub.marks(), marks);
        assertLe(hub.spokeCount(), hub.MAX_SPOKES());
        assertGe(hub.spokeCount(), 4, "rows are never deleted");
    }

    /// I3 (P12): the supply identity with the Ledger and the Migrator live.
    function invariant_I3_supplyIdentity() public {
        _assertSupply();
        assertEq(migrator.outstanding(), hub.usedOf(MIG), "the Migrator's count is its row");
        assertGe(v1.balanceOf(address(migrator)), migrator.outstanding());
    }

    /// I5 (P9): the core's reading includes the hub's.
    function invariant_I5_coreSeesTheHubLoss() public view {
        assertGe(ledger.unbacked(), hub.unbacked());
        assertLe(hub.unbacked(), hub.totalUsed(), "never more than everything the spokes use (P8)");
    }

    /// I7 (P16): the minters are exactly the Ledger and the hub for the whole run (no bridge is ever set here).
    function invariant_I7_minterSet() public view {
        assertTrue(usd.isMinter(address(ledger)) && usd.isMinter(address(hub)));
        assertEq(usd.ledger(), address(ledger));
        assertEq(usd.hub(), address(hub));
        assertEq(usd.bridge(), address(0));
        for (uint256 i; i < hub.spokeCount(); ++i) assertFalse(usd.isMinter(_r(i).spoke));
        assertFalse(usd.isMinter(address(h)) || usd.isMinter(governor) || usd.isMinter(address(params)) || usd.isMinter(address(treasury)));
    }

    /// the campaign must release a covered loss through RELEASE_COVERED (ReachGate: over the whole campaign, at least once).
    function afterInvariant() public {
        string[] memory names = new string[](2);
        uint256[] memory counts = new uint256[](2);
        (names[0], counts[0]) = ("releaseCovered", h.okReleaseCovered());
        (names[1], counts[1]) = ("report", h.okReport());
        _reach("HUB", names, counts, 2);
    }

    /// Not hollow: a fixed walk through the handler really mints, burns, reports, covers, proposes, applies and lowers.
    function test_handlerActionsSucceed() public {
        for (uint256 i; i < 600; ++i) h.act(uint256(keccak256(abi.encode("walk", i))));
        assertEq(h.violations(), 0, h.lastViolation());
        assertGt(h.okMint(), 10);
        assertGt(h.okBurn(), 5);
        assertGt(h.okReport(), 5);
        assertGt(h.okPropose(), 5);
        assertGt(h.okApply(), 2);
        assertGt(h.okLower(), 2);
        assertGt(h.okFlash(), 2);
        assertGt(h.okMigrate(), 2);
    }
}
