// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Pulse} from "../../src/Pulse.sol";
import {DeployTypes, BaseConfig} from "../../script/DeployConfig.sol";

/// @notice PULSE ON BASE, against what Base really did (read from chain 2026-11-25: block timestamps and transaction counts,
/// Chainlink ETH/USD rounds, Chainlink's L2 uptime feed 0xBCF8…6433).
/// PROPERTY: while a Chainlink answer on chain may be one OBSERVED before a halt (its `updatedAt` is the inclusion time, so
/// it reads fresh), the Pulse grace is running: no seizing, no redemption, no new borrowing.
/// The keeper pokes every gap / 3 = 5 minutes; a halt's catch-up blocks carried no user transaction (one deposit each), so
/// the first poke after it sees the whole silence.
contract BasePulseTest is Test {
    Pulse p;

    function setUp() public {
        DeployTypes.ChainSpec memory c = BaseConfig.get().chain;
        assertTrue(c.pulse);
        vm.warp(1_780_000_000);
        p = new Pulse(c.pulseGap, c.pulseGrace);
    }

    /// @dev The keeper's cadence (a poke every 5 minutes) up to and at `t`.
    function _keeper(Pulse q, uint256 t) internal {
        while (vm.getBlockTimestamp() + 5 minutes < t) {
            vm.warp(vm.getBlockTimestamp() + 5 minutes);
            q.poke();
        }
        vm.warp(t);
        q.poke();
    }

    /// 2026-06-25: no user transaction from 15:47:15 to 17:02:35 UTC. Answers observed 15:50:12, 15:57:12, 16:10:43 landed
    /// at 17:02:35, 17:26:47, 17:29:01 (72 to 89 minutes old, `updatedAt` fresh); the first answer observed after the halt
    /// landed at 17:31:49.
    function test_2026_06_25_graceCoversEveryLateAnswer() public {
        uint256 lastTx = 1_782_402_435; // 15:47:15
        vm.warp(lastTx - 3 hours);
        Pulse q = new Pulse(p.gap(), p.grace());
        _keeper(q, lastTx);
        assertFalse(q.inGrace(), "a steady chain");
        uint256 resumed = 1_782_406_955; // 17:02:35
        vm.warp(resumed);
        assertTrue(q.inGrace(), "held even before anyone pokes");
        q.poke();
        uint256[4] memory late = [uint256(1_782_406_955), 1_782_408_407, 1_782_408_541, 1_782_408_709];
        for (uint256 i; i < 4; ++i) {
            _keeper(q, late[i]);
            assertTrue(q.inGrace(), "an answer observed before the halt is on chain");
        }
        _keeper(q, resumed + 1 hours - 1);
        assertTrue(q.inGrace());
        vm.warp(resumed + 1 hours);
        q.poke();
        assertFalse(q.inGrace(), "and ends");
    }

    /// 2025-08-05: the unsafe head stalled; the blocks from 06:13:47 at the latest to 06:41:29 UTC hold one transaction each.
    function test_2025_08_05_graceStarts() public {
        Pulse q = new Pulse(p.gap(), p.grace());
        uint256 t = vm.getBlockTimestamp();
        vm.warp(t + 1_464); // the shortest silence the blocks prove
        q.poke();
        assertTrue(q.inGrace());
    }

    /// 2026-05-28 and 2026-06-26: Chainlink's uptime feed said DOWN for 46 and 60 minutes while the chain went on (largest gap
    /// between user transactions 40 s and 440 s; answers landed at most 195 s and 435 s late). Pulse does not hold there, by design:
    /// the lateness is inside the feeds' own heartbeat allowance.
    function test_degradedChainIsNotAnOutage() public {
        Pulse q = new Pulse(p.gap(), p.grace());
        for (uint256 i; i < 8; ++i) {
            vm.warp(vm.getBlockTimestamp() + 440);
            q.poke();
            assertFalse(q.inGrace());
        }
        assertLt(uint256(435), BaseConfig.MAX_AGE_FAST - 1_230, "the feeds' allowance over the largest gap covers the lateness");
    }

    /// Five blocks share one timestamp on Base (0.2 s): poking in each of them changes nothing.
    function test_fiveBlocksPerSecond() public {
        Pulse q = new Pulse(p.gap(), p.grace());
        vm.warp(vm.getBlockTimestamp() + 1);
        for (uint256 i; i < 5; ++i) {
            vm.roll(vm.getBlockNumber() + 1);
            q.poke();
        }
        assertEq(q.lastPulse(), vm.getBlockTimestamp());
        assertFalse(q.inGrace());
    }
}
