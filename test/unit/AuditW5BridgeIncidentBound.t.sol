// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {W5Bridge} from "../utils/W5Bridge.sol";

/// @notice A review before wave 5b: the Safe's loss across a reopening, stated honestly.
/// A forged stockpile verified at the endpoint while the path is closed cannot be told apart from honest packets on chain
/// (lzReceive does not know when a packet was verified), so after any reopening it runs in pieces that fit the refilling
/// allowance: instant Received, no Queued. The response is procedural, the VOID SWEEP: before any reopening the Safe voids
/// every forged payload the endpoint stores for the path. A refusal does not
/// expire: a forgery refused in time never runs.
/// BOUND (launch C 10,000, D 12 h):
///   Safe acts within D (pause, or C 0 + a cutoff at or before the first forged Queued) AND sweeps before reopening:
///     forged mints <= C x (1 + D / 1 day) = 15,000, across any number of reopenings;
///   without the sweep: + at most C x (1 + D'/ 1 day) per reopening, D' = the Safe's time to answer the first forged
///     Received after it (the allowance restarts empty and holds at most C at any moment);
///   no human action at all: 4C + B in any 72 h (140,000 at launch).
contract AuditW5BridgeIncidentBoundTest is W5Bridge {
    uint256[] stock;

    function setUp() public {
        _setUpW5();
        assertTrue(homeEp.deliver(_send(alice, 100e18))); // lazy above 0
        _warp(1 days);
    }

    /// The incident: forged C runs at once, the Safe pauses within D; a stockpile is verified meanwhile; DVN fix; UNPAUSE.
    function _incident(uint256 pieces, bool sweep) internal {
        (, bool ok) = _forgeRun(C); // instant: the first forged Received
        assertTrue(ok);
        _warp(D);
        (, ok) = _forgeRun(C * D / 1 days); // within D, still instant (the allowance refilled C x D / 1 day)
        assertTrue(ok);
        vm.prank(safe);
        rh.pause(HOME);
        for (uint256 j; j < pieces; ++j) {
            stock.push(_forge(500e18));
        }
        _governRh(_recvCfg(rhRecvLib, HOME, 0x2000)); // the DVN fix
        if (sweep) {
            for (uint256 j; j < stock.length; ++j) {
                bytes32 h = homeEp.payloadHashOf(stock[j]);
                vm.prank(safe);
                rh.voidPayload(h);
            }
        }
        _governRh(abi.encode(uint8(5), HOME)); // reopened
    }

    /// The forger runs a stockpiled piece only when it fits the refilled allowance (so it mints at once, no Queued), for
    /// 10 days, checking every 2 hours.
    function _drain() internal {
        uint256 next;
        for (uint256 step; step < 120 && next < stock.length; ++step) {
            while (next < stock.length && rh.availableInstant(HOME) >= 500e18) {
                homeEp.deliver(stock[next++]);
            }
            _warp(2 hours);
        }
    }

    function test_withTheSweepTheLossIsTheInstantPart() public {
        _incident(40, true);
        _drain();
        assertLe(rhTok.balanceOf(attacker), C + C * D / 1 days, "loss above C x (1 + D / 1 day) with the sweep");
        assertEq(rh.queued(), 0);
    }

    /// Without the sweep the stockpile runs in pieces at C per day after the reopening, unseen as claims: the residual.
    function test_withoutTheSweepEachDayAddsC() public {
        _incident(40, false);
        uint256 before = rhTok.balanceOf(attacker);
        uint256 t0 = vm.getBlockTimestamp();
        _drain();
        uint256 after_ = rhTok.balanceOf(attacker) - before;
        assertGt(after_, 0, "the residual is real");
        // the reviewer's arithmetic: without the sweep the incident total passes the C x (1 + D / 1 day) bound
        assertGt(rhTok.balanceOf(attacker), C + C * D / 1 days, "P3's C x (1 + D / 1 day) needs the sweep");
        assertLe(after_, C * (vm.getBlockTimestamp() - t0) / 1 days, "faster than C per day after the reopening");
    }

    /// A forgery refused by mistake-then-lifted runs as a claim; cancelled within D it never mints.
    function test_liftedForgeryQueuesAndCancels() public {
        uint256 f = _forge(6_000e18); // fits the instant cap: only the lifted refusal makes it queue
        (uint64 n, bytes32 snd) = _origin(f);
        bytes32 h = homeEp.payloadHashOf(f);
        vm.prank(safe);
        rh.refuse(HOME, snd, n, h);
        _warp(72 hours);
        assertFalse(homeEp.deliver(f), "nothing expires");
        _governRh(abi.encode(uint8(12), HOME, snd, n, h));
        assertTrue(homeEp.deliver(f));
        assertEq(rhTok.balanceOf(attacker), 0, "a lifted forgery minted at once");
        bytes32 k = _claimKey(homeEp, f);
        vm.prank(safe);
        rh.cancelClaim(HOME, k);
        _warp(30 days);
        assertFalse(_tryClaim(f));
        assertEq(rhTok.balanceOf(attacker), 0);
    }
}
