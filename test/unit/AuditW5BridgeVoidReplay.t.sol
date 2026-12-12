// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ImdBridge} from "../../src/bridge/ImdBridge.sol";
import {W5Bridge} from "../utils/W5Bridge.sol";
import {Origin} from "layerzero-v2/protocol/interfaces/ILayerZeroEndpointV2.sol";
import {Gov} from "../utils/Gov.sol";

/// @notice Wave-5 audit 74838ad4, LOW 6 (judge; flow): `voided` is keyed by the payload hash alone, so voiding a forged
/// replay of an honest (guid, message) verified at another nonce also refuses the honest message, and UNVOID reopens both.
/// The response to a replayed payload is NONCE-SCOPED: `refuse` it at the forged nonce (instant; the structure pass replaced
/// the hold + 48 h DROP). It refuses that payload at that nonce alone: the honest twin at its own nonce mints at once (it was
/// never refused), and so does the honest peer's next message at the forged nonce.
/// PROPERTY (P4/P6): the Safe can refuse a forged replay for good while the honest twin runs, and no later honest message at
/// the forged nonce waits for another Safe act.
contract AuditW5BridgeVoidReplayTest is W5Bridge {
    function setUp() public {
        _setUpW5();
    }

    function run(Origin calldata o, bytes32 guid, bytes calldata m) external {
        rhEp.lzReceive(o, address(rh), guid, m, "");
    }

    /// The judge's case, as it stands: a void by hash refuses the honest twin too (the documented hazard).
    function test_voidByHashRefusesTheTwin() public {
        (Origin memory h, bytes32 guid, bytes memory m, Origin memory f) = _twins();
        vm.prank(safe);
        rh.voidPayload(keccak256(abi.encodePacked(guid, m)));
        vm.expectRevert();
        this.run(f, guid, m);
        vm.expectRevert();
        this.run(h, guid, m);
    }

    /// The response: refuse it at the forged nonce. The replay never runs (now, later, after a re-verify); the twin runs at once.
    function test_nonceScopedResponseKeepsTheHonestTwin() public {
        (Origin memory h, bytes32 guid, bytes memory m, Origin memory f) = _twins();
        vm.prank(safe);
        rh.refuse(HOME, f.sender, f.nonce, keccak256(abi.encodePacked(guid, m)));
        this.run(h, guid, m); // the honest twin runs
        assertEq(rhTok.balanceOf(alice), 100e18);
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.PayloadRefused.selector, HOME, f.nonce, keccak256(abi.encodePacked(guid, m))));
        this.run(f, guid, m);
        _warp(30 days);
        rhEp.verify(f, address(rh), keccak256(abi.encodePacked(guid, m)));
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.PayloadRefused.selector, HOME, f.nonce, keccak256(abi.encodePacked(guid, m))));
        this.run(f, guid, m);
        assertEq(rhTok.balanceOf(alice), 100e18);
    }

    /// The honest peer's NEXT message at the forged nonce (the honest DVNs verify it over the replay) runs at once, with no act of
    /// the Safe: the refusal named the replay's payload, not the nonce. The replay never can again.
    function test_nextHonestMessageAtTheRefusedNonceRuns() public {
        (Origin memory h, bytes32 guid, bytes memory m, Origin memory f) = _twins();
        this.run(h, guid, m); // the twin runs at once
        vm.prank(safe);
        rh.refuse(HOME, f.sender, f.nonce, keccak256(abi.encodePacked(guid, m)));
        uint256 j = _send(alice, 200e18); // the honest next send takes nonce f.nonce, verified over the replay
        assertEq(homeEp.originOf(j).nonce, f.nonce);
        assertTrue(homeEp.deliver(j), "it waits for no Safe act");
        assertEq(rhTok.balanceOf(alice), 300e18, "at once");
        assertFalse(rhEp.verify(f, address(rh), keccak256(abi.encodePacked(guid, m))), "an executed nonce cannot be verified again");
    }

    /// An honest 100 imdUSD transfer waiting at nonce n, and the same (guid, message) verified by the DVNs at nonce n + 1.
    function _twins() internal returns (Origin memory h, bytes32 guid, bytes memory m, Origin memory f) {
        uint256 i = _send(alice, 100e18); // verified at once by the mock's honest DVNs, not executed
        h = homeEp.originOf(i);
        (,,,, guid, m,,) = homeEp.packets(i);
        f = Origin(h.srcEid, h.sender, h.nonce + 1);
        rhEp.verify(f, address(rh), keccak256(abi.encodePacked(guid, m)));
    }
}
