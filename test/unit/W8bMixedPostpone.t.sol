// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {RiskVersionsTest} from "./RiskVersions.t.sol";
import {ParametersBase} from "../../src/ParametersBase.sol";
import {_pid} from "../utils/Pid.sol";
import {Gov} from "../utils/Gov.sol";

/// Wave 8b M2 (panel 3): a SET_RISK that only softens a pending MIXED version postpones that version's relief.
contract W8bMixedPostponeTest is RiskVersionsTest {
    function _run(bool soften) internal returns (bool ok, uint256 m) {
        _adjust(alice, ETH, 10e18, 13_500e18, 0.01e18); // ~148% at mat 1.4, never touched again
        uint64 c0 = params.storedRisk(ETH).chop;
        uint256 e1 = vm.getBlockTimestamp() + 48 hours;
        _setRisk(ETH, _ethRisk(1.3e18, c0 + 0.05e18)); // v1 mixed: kinder mat, harsher chop -> binds e1 + 7 d
        if (soften) {
            vm.warp(e1 + 4 days);
            _propose(abi.encode(params.SET_RISK(), ETH, _ethRisk(1.3e18, c0 + 0.02e18))); // v2 softens v1 only
            vm.warp(e1 + 6 days);
            Gov.exec(address(params));
        }
        vm.warp(e1 + 8 days);
        _ethTo(1830e18); // ~135.5%: healthy at 1.3, not at 1.4
        _refresh();
        (ok,) = ledger.healthy(_pid(ETH, alice));
        (m,) = params.liqRisk(ETH, _version(ETH, alice));
    }

    function test_control_noSofteningHealthyOnDay8() public {
        (bool ok, uint256 m) = _run(false);
        assertEq(m, 1.3e18);
        assertTrue(ok);
    }

    function test_softeningMustNotDelayThePendingMatRelief() public {
        (bool ok, uint256 m) = _run(true);
        assertEq(m, 1.3e18, "mat alice is judged at on day 8");
        assertTrue(ok, "healthy without the softening, liquidatable with it");
    }
}
