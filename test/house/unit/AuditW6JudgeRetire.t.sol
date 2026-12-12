// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LiqBase} from "./panel/LiqBase.sol";
import {Gov} from "../../utils/Gov.sol";

/// Wave-6 panel 1, judge J4, the house copy of ParametersRules (same class): a short RETIRE_SLEEVE_TOKEN (no `on` word) is
/// refused at propose, alone and in a BATCH. FAILS before the wave-6 fixes.
contract AuditW6JudgeHouseRetireTest is LiqBase {
    function test_J4_house_shortRetirePayloadIsRefusedAtPropose() public {
        uint8 k = params.RETIRE_SLEEVE_TOKEN();
        vm.prank(governor);
        vm.expectRevert(bytes("")); // the short payload fails to decode (no revert data)
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, false, address(weth)));
    }

    function test_J4_house_shortRetireItemCannotEnterABatch() public {
        bytes[] memory items = new bytes[](1);
        items[0] = abi.encode(params.RETIRE_SLEEVE_TOKEN(), false, address(weth));
        uint8 b = params.BATCH();
        vm.prank(governor);
        vm.expectRevert(bytes("")); // the short item fails to decode (no revert data)
        Gov.tlOf(address(params)).queue(address(params), abi.encode(b, items));
    }

    function test_J4_house_control_wellFormedRetireProposes() public {
        uint8 k = params.RETIRE_SLEEVE_TOKEN();
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, false, address(weth), true));
    }
}
