// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {PositionsTest} from "./Positions.t.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";

/// @notice Goal audit (job 92cb2435) TA-1 (P3/C6), core PositionNFT: a signed per-id grant, BorrowFor or OpenFor binds the
/// position's transfer epoch, so it dies at a transfer and never revives when the position returns. Fails before the fix.
contract GoalETokenAuthTest is PositionsTest {
    /// The goal proof (TA-1): alice signs a per-id PermitOperator (WITHDRAW_ANY), sells the position, the buyer sends it back
    /// with no consent needed, and anyone submits the pre-sale signature: it revived (a direct grant lapses at the transfer).
    function test_TA1_preSalePermitDoesNotRevive() public {
        uint256 id = _openAt(alice, ETH, 0, 10e18, 5_000e18, 0.05e18);
        address op = makeAddr("op");
        uint256 dl = vm.getBlockTimestamp() + 30 days;
        bytes memory sig = _permitSig(aliceKey, alice, id, op, uint8(32), dl);
        vm.prank(alice);
        nft.approveOperator(id, op, 32); // the direct grant of the same right
        vm.prank(alice);
        nft.transferFrom(alice, bob, id);
        vm.prank(bob);
        nft.transferFrom(bob, alice, id);
        assertEq(nft.rightsOf(id, op), 0, "the direct grant lapsed");
        try nft.permitOperator(alice, id, op, 32, dl, sig) {} catch {}
        assertEq(nft.rightsOf(id, op) & 32, 0, "pre-sale per-id PermitOperator revived after a transfer");
    }

    /// BorrowFor revived the same way: a pre-sale signed borrow drew on the position once it came back.
    function test_TA1_preSaleBorrowForDoesNotRevive() public {
        uint256 id = _openAt(alice, ETH, 0, 10e18, 5_000e18, 0.05e18);
        address sink = makeAddr("sink");
        uint256 dl = vm.getBlockTimestamp() + 30 days;
        bytes memory sig = _borrowSig(aliceKey, alice, id, 1_000e18, sink, dl);
        vm.prank(alice);
        nft.transferFrom(alice, bob, id);
        vm.prank(bob);
        nft.transferFrom(bob, alice, id);
        try nft.borrowFor(id, 1_000e18, sink, type(uint256).max, dl, sig) {} catch {}
        assertEq(usd.balanceOf(sink), 0, "pre-sale BorrowFor revived after a transfer");
    }

    /// OpenFor on an existing position (the same route: a signed change of alice's position) revived the same way.
    function test_TA1_preSaleOpenForDoesNotRevive() public {
        uint256 id = _openAt(alice, ETH, 0, 10e18, 5_000e18, 0.05e18);
        Adjust memory a = Adjust(0, 100e18, 0, 0, 0, false, type(uint256).max, alice);
        uint256 dl = vm.getBlockTimestamp() + 30 days;
        bytes memory sig = _openSig(aliceKey, alice, ETH, 0, a, dl);
        vm.prank(alice);
        nft.transferFrom(alice, bob, id);
        vm.prank(bob);
        nft.transferFrom(bob, alice, id);
        uint256 debt = ledger.debtOf(id);
        try nft.openFor(alice, ETH, 0, a, dl, sig) {} catch {}
        assertEq(ledger.debtOf(id), debt, "pre-sale OpenFor revived after a transfer");
    }

    /// Fuzz: any of the three signatures made in one epoch acts in that epoch only; after any number of round trips it is dead.
    function testFuzz_TA1_signatureBoundToItsEpoch(uint8 trips, uint8 kind) public {
        uint256 id = _openAt(alice, ETH, 0, 10e18, 5_000e18, 0.05e18);
        address op = makeAddr("op");
        address sink = makeAddr("sink");
        uint256 dl = vm.getBlockTimestamp() + 30 days;
        Adjust memory a = Adjust(0, 100e18, 0, 0, 0, false, type(uint256).max, sink);
        kind %= 3;
        bytes memory sig = kind == 0
            ? _permitSig(aliceKey, alice, id, op, uint8(32), dl)
            : kind == 1 ? _borrowSig(aliceKey, alice, id, 1_000e18, sink, dl) : _openSig(aliceKey, alice, ETH, 0, a, dl);
        uint256 n = bound(trips, 0, 3);
        for (uint256 i; i < n; ++i) {
            vm.prank(alice);
            nft.transferFrom(alice, bob, id);
            vm.prank(bob);
            nft.transferFrom(bob, alice, id);
        }
        bool ok;
        if (kind == 0) {
            try nft.permitOperator(alice, id, op, 32, dl, sig) {
                ok = true;
            } catch {}
        } else if (kind == 1) {
            try nft.borrowFor(id, 1_000e18, sink, type(uint256).max, dl, sig) {
                ok = true;
            } catch {}
        } else {
            try nft.openFor(alice, ETH, 0, a, dl, sig) {
                ok = true;
            } catch {}
        }
        assertEq(ok, n == 0, "a signature acts in its own epoch only");
    }
}
