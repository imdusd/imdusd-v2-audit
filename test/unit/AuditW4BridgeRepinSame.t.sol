// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {W4Bridge} from "../utils/W4Bridge.sol";
import {Gov} from "../utils/Gov.sol";

/// @notice Wave 4 LOW (audit 34e546c2): re-pinning the library a path already uses passes _check but reverts at application
/// (EndpointV2 LZ_SameValue), failing the whole BATCH after 48h.
/// PROPERTY: a proposal accepted at proposal time applies. Goal audit BIA (the class): the same pin is ACCEPTED and its
/// apply is a no-op (it used to be refused at proposal, so a stranger's apply of a matured pin made the Safe's re-proposal of
/// it revert, and the Safe's batch with it).
contract AuditW4BridgeRepinSameTest is W4Bridge {
    function setUp() public {
        _setUpW4();
        _openBoth(10_000e18);
    }

    function test_samePinAppliesAsANoOp() public {
        bytes[] memory items = new bytes[](3);
        items[0] = _pinSend(HOME, rhSendLib);
        items[1] = _pinRecv(HOME, rhRecvLib, 100);
        items[2] = abi.encode(uint8(7), HOME, uint256(5)); // SET_FEE: the rest of the BATCH lands
        _govern(rh, _batch(items));
        assertEq(rh.sendLibrary(HOME), rhSendLib);
        assertEq(rh.receiveLibrary(HOME), rhRecvLib);
        assertEq(rh.feeBps(HOME), 5);
        assertEq(rhEp.receiveGrace(address(rh), HOME), 0, "no grace from a no-op pin");
    }

    /// The re-proposal of a pin a stranger applied in front lands with the Safe's batch.
    function test_reproposedPinAfterAStrangerApplyLands() public {
        address lib2 = address(new LibStub());
        vm.prank(safe);
        Gov.tlOf(address(rh)).queue(address(rh), _b(_recvCfg(lib2, HOME, 0x1000), _pinRecv(HOME, lib2, 0)));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(rh)); // stranger
        vm.startPrank(safe);
        rh.pause(HOME);
        Gov.cancel(address(rh));
        Gov.tlOf(address(rh)).queue(address(rh), _b(_recvCfg(lib2, HOME, 0x1000), _pinRecv(HOME, lib2, 0)));
        vm.stopPrank();
        assertTrue(rh.paused(HOME));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(rh));
        assertEq(rh.receiveLibrary(HOME), lib2);
    }
}

contract LibStub {
    function messageLibType() external pure returns (uint8) {
        return 2;
    }
}
