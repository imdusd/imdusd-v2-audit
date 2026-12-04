// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";

/// @notice Campaign reach gate (an internal review): an invariant campaign whose fuzzed walk never reached a
/// time-gated money path (a fixed-loan forfeit / sale / close / extension, a seat auction take, the hub's RELEASE_COVERED,
/// a core harvest, a lender liquidation without bad debt) checked nothing on it, while its "reverts: 0" read as health.
///
/// `afterInvariant()` runs once at the end of every run of a campaign (forge 1.9; a failure in it fails the campaign) and the
/// handler is redeployed per run, so each run's success counters are summed here across the campaign in process environment
/// variables (`vm.setEnv`; one forge process runs one campaign per test contract; keys are prefixed by the campaign's name).
/// At run GATE_RUNS (the default profile's 128: the whole campaign) every gated path must have landed at least once, or the
/// campaign FAILS. Each gated path lands dozens of times per campaign (the fix report's counts), so a chance miss is
/// negligible: the mutation lists rerun these campaigns per row, and a spurious gate failure there would read as a kill.
/// The totals are logged (`forge test -vv`, or `decoded_logs` in --json). With fewer runs configured (FOUNDRY_INVARIANT_RUNS,
/// inline config) the gate never arms. REACH_MEASURE=true logs the totals without failing (measuring only).
abstract contract ReachGate is Test {
    uint256 internal constant GATE_RUNS = 128; // the default profile's [invariant] runs: the gate reads the whole campaign

    /// @dev The first `gated` names must be reached; the rest are summed and logged only.
    function _reach(string memory campaign, string[] memory names, uint256[] memory counts, uint256 gated) internal {
        require(names.length == counts.length, "reach: lengths");
        string memory runsKey = string.concat("REACH_", campaign, "_RUNS");
        uint256 runs = vm.envOr(runsKey, uint256(0)) + 1;
        vm.setEnv(runsKey, vm.toString(runs));
        emit log_named_uint(string.concat("reach ", campaign, " runs"), runs);
        bool measure = vm.envOr("REACH_MEASURE", false); // measuring only (the fix report's before/after): log, never fail
        for (uint256 i; i < names.length; ++i) {
            string memory key = string.concat("REACH_", campaign, "_", names[i]);
            uint256 total = vm.envOr(key, uint256(0)) + counts[i];
            vm.setEnv(key, vm.toString(total));
            emit log_named_uint(string.concat("reach ", campaign, " ", names[i]), total);
            if (i < gated && runs >= GATE_RUNS && !measure) {
                assertGt(total, 0, string.concat("reach gate: the campaign never reached ", names[i]));
            }
        }
    }
}
