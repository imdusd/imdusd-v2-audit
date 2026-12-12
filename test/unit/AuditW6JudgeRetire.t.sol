// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LiqBase} from "./panel/LiqBase.sol";
import {Gov} from "../utils/Gov.sol";

/// Wave-6 swarm audit, panel 1, judge J4. PROPERTY (P5, BATCH): a payload that passes propose is one `_apply` can decode;
/// a malformed RETIRE_SLEEVE_TOKEN (2 words, no `on`) is refused at propose, alone and as a BATCH item, so it can never
/// hold a BATCH's valid items and kind locks for 48 h and then revert it whole. FAILS before the wave-6 fixes.
contract AuditW6JudgeRetireTest is LiqBase {
    function test_J4_shortRetirePayloadIsRefusedAtPropose() public {
        uint8 k = params.RETIRE_SLEEVE_TOKEN();
        vm.prank(governor);
        vm.expectRevert(bytes("")); // the short payload fails to decode (no revert data)
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, address(weth)));
    }

    function test_J4_shortRetireItemCannotEnterABatch() public {
        bytes[] memory items = new bytes[](2);
        items[0] = abi.encode(params.SET_EXOTIC_MARGIN(), uint256(5_000e18));
        items[1] = abi.encode(params.RETIRE_SLEEVE_TOKEN(), address(weth));
        uint8 b = params.BATCH();
        vm.prank(governor);
        vm.expectRevert(bytes("")); // the short item fails to decode (no revert data)
        Gov.tlOf(address(params)).queue(address(params), abi.encode(b, items));
    }

    /// Control: the well-formed 3-word payload still proposes (it may wait on state at apply, as documented).
    function test_J4_control_wellFormedRetireProposes() public {
        uint8 k = params.RETIRE_SLEEVE_TOKEN();
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, address(weth), true));
    }
}
