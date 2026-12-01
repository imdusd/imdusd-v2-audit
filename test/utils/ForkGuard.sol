// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";

/// Every fork suite that skips when its RPC env var is unset asks this first (an internal review). With REQUIRE_FORK=1
/// (CI's full job) a missing RPC fails the test instead of passing it as skipped, so a missing secret is loud.
library ForkGuard {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// True (skip) unless REQUIRE_FORK=1, which reverts instead.
    function skipOk() internal view returns (bool) {
        require(!VM.envOr("REQUIRE_FORK", false), "REQUIRE_FORK=1 and this fork suite's RPC env var is unset");
        return true;
    }
}
