// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ParametersCommon} from "../../../src/common/ParametersCommon.sol";
import {HouseRig} from "../utils/HouseRig.sol";
import {ParametersBase} from "../../../src/house/ParametersBase.sol";
import {Gov} from "../../utils/Gov.sol";

/// Found by an internal review: the house Parameters refuses, AT PROPOSE, the kinds no house contract reads:
/// SET_BRIDGE (4: the token's one bridge is the core's to name) and SET_BUFFER_TARGET (14: the house deploys no peg hook),
/// alone and inside a BATCH. (Kinds 3/6/7 are retired, 8 needs notes: pinned elsewhere.)
contract AuditD1HouseKindsTest is HouseRig {
    function setUp() public {
        _setUpHouse();
    }

    function test_houseRefusesBridgeAndBufferKinds() public {
        uint8 b = params.BATCH();
        vm.startPrank(governor);
        vm.expectRevert(ParametersCommon.UnknownKind.selector);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(4), address(ledger)));
        vm.expectRevert(ParametersCommon.UnknownKind.selector);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(14), uint256(5_000e6)));
        bytes[] memory items = new bytes[](1);
        items[0] = abi.encode(uint8(14), uint256(5_000e6));
        vm.expectRevert(ParametersCommon.UnknownKind.selector);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(b, items));
        vm.stopPrank();
    }
}
