// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {HubBase} from "../utils/HubBase.sol";
import {Governed} from "../../src/Governed.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {Gov} from "../utils/Gov.sol";
import {Timelock} from "../../src/gov/Timelock.sol";

/// An internal review: every hub instant act drops the pending proposal that would undo it.
/// `freeze(i)` and `markLoss(i)` now also drop a pending RELEASE_COVERED of the row (it gives the row's room back and lowers
/// `lossOf`). On the code before the fix a stranger applied the release after the Safe's freeze / mark.
contract AuditS12HubDropsTest is HubBase {
    function setUp() public {
        _setUpHub();
    }

    function _coveredHouse() internal {
        house.mint(carol, 60_000e18);
        mod.mint(address(mod), 4_000e18);
        mod.pay(4_000e18);
        house.report(10_000e18); // the reserve pays 4,000: covered
        assertEq(_r(HOUSE).covered, 4_000e18);
        _gov(abi.encode(uint8(0x60 | HOUSE), uint128(4_000e18)));
    }

    function test_freezeDropsAPendingRelease() public {
        _coveredHouse();
        Gov.clear(address(hub));
        vm.prank(governor);
        hub.freeze(HOUSE);
        _pass(48 hours);
        vm.expectRevert(Timelock.NothingPending.selector);
        Gov.exec(address(hub), uint8(0x60 | HOUSE));
        assertEq(_r(HOUSE).covered, 4_000e18, "the release did not land");
    }

    function test_markLossDropsAPendingRelease() public {
        _coveredHouse();
        Gov.clear(address(hub));
        vm.prank(governor);
        hub.markLoss(HOUSE, 1_000e18);
        _pass(48 hours);
        vm.expectRevert(Timelock.NothingPending.selector);
        Gov.exec(address(hub), uint8(0x60 | HOUSE));
        assertEq(_r(HOUSE).covered, 4_000e18, "the release did not land");
    }

    /// Another row's release is untouched.
    function test_otherRowsReleaseStays() public {
        _coveredHouse();
        vm.prank(governor);
        hub.freeze(MOD);
        _pass(48 hours);
        _apply(uint8(0x60 | HOUSE));
        assertEq(_r(HOUSE).covered, 0);
    }
}
