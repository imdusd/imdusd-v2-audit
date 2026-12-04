// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {W5Bridge} from "../utils/W5Bridge.sol";
import {ImdBridge} from "../../src/bridge/ImdBridge.sol";

/// @notice A review of the wave-5 fixes: UNPAUSE was accepted on an OPEN path, where it reopens nothing and (since audit wave 5)
/// empties the honest instant allowance.
/// PROPERTY: UNPAUSE applies only to a paused path (checked at proposal and at application); on an open path it is refused,
/// so the only effect of an UNPAUSE is the reopening it names.
contract AuditW5BridgeUnpauseOpenTest is W5Bridge {
    function setUp() public {
        _setUpW5();
    }

    /// Round 2 P3, kept by wave-7 judge L4: an UNPAUSE of an open path never empties its allowance. Since L4 it is ACCEPTED
    /// at propose (so a stranger applying a matured reopening in front cannot revert the Safe's [hold, pause, propose]) and
    /// its apply is a no-op on an open path.
    function test_unpauseOnAnOpenPathIsANoOp() public {
        _warp(1 days);
        _governRh(abi.encode(uint8(5), HOME));
        assertFalse(rh.paused(HOME));
        assertEq(rh.availableInstant(HOME), C, "the honest allowance untouched");
    }

    function test_unpauseOnAPausedPathApplies() public {
        vm.prank(safe);
        rh.pause(HOME);
        _governRh(abi.encode(uint8(5), HOME));
        assertFalse(rh.paused(HOME));
    }
}
