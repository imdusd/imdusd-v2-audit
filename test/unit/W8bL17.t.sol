// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {ImdBridge, IMintableBurnable} from "../../src/bridge/ImdBridge.sol";
import {ILayerZeroEndpointV2} from "layerzero-v2/protocol/interfaces/ILayerZeroEndpointV2.sol";
import {LzChains, LzPaths} from "../../script/LzPaths.sol";
import {BridgePathCheck} from "../../script/launch/BridgePathCheck.sol";
import {Gov} from "../utils/Gov.sol";
import {GoalPathEp, GoalPathLib, GoalPathTok} from "../unit/AuditD1BridgeGoalPaths.t.sol";

/// L17: file B2's check (BridgePathCheck) passes a launch path that is tripped and carries a 0.25% fee. Failed before the fix.
contract W8bL17Test is Test {
    bytes32 constant PEER = bytes32(uint256(0xbeef));

    function checkExt(ImdBridge b, uint256 local, uint256 remote, bytes32 peer) external view {
        BridgePathCheck.check(b, local, remote, peer);
    }

    function _bridge() internal returns (ImdBridge b) {
        LzChains.Chain memory c = LzChains.byId(LzChains.ETHEREUM);
        GoalPathEp ep = new GoalPathEp(c.eid);
        b = new ImdBridge(ILayerZeroEndpointV2(address(ep)), IMintableBurnable(address(new GoalPathTok())), Gov.tl(address(this)), address(1));
        vm.etch(c.sendUln, address(new GoalPathLib()).code);
        vm.etch(c.receiveUln, address(new GoalPathLib()).code);
        ep.addLib(c.sendUln, true);
        ep.addLib(c.receiveUln, false);
    }

    function test_checkRefusesATrippedPathWithAFee() public {
        ImdBridge b = _bridge();
        uint32 eid = LzChains.byId(LzChains.BASE).eid;
        b.tripBreaker(eid); // before the path exists: no set-path guard
        Gov.tlOf(address(b)).queue(address(b), abi.encode(uint8(7), eid, uint256(25)));
        vm.warp(Gov.eta(address(b)));
        Gov.execNotBy(address(0xdead), address(b));
        b.pause(eid);
        bytes[] memory items = LzPaths.batchItems(LzChains.ETHEREUM, LzChains.BASE, LzPaths.setPath(LzChains.ETHEREUM, LzChains.BASE, PEER));
        Gov.tlOf(address(b)).queue(address(b), abi.encode(uint8(6), items));
        vm.warp(Gov.eta(address(b)));
        Gov.execNotBy(address(0xdead), address(b));
        (, bool tripped,,,) = b.breakers(eid);
        assertTrue(tripped, "premise: tripped");
        assertEq(b.feeBps(eid), 25, "premise: fee");
        vm.expectRevert();
        this.checkExt(b, LzChains.ETHEREUM, LzChains.BASE, PEER);
    }
}
