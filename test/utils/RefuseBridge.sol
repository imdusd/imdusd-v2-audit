// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {W5Bridge} from "./W5Bridge.sol";
import {Gov} from "./Gov.sol";
import {ImdBridge} from "../../src/bridge/ImdBridge.sol";
import {Origin} from "layerzero-v2/protocol/interfaces/ILayerZeroEndpointV2.sol";

/// Safe MultiSend stand-in (etched at the governor address): all calls or none.
contract RefuseBatcher {
    function exec(address[] calldata to, bytes[] calldata calls) external {
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory r) = to[i].call(calls[i]);
            if (!ok) assembly { revert(add(r, 32), mload(r)) }
        }
    }
}

/// @notice Harness for the bridge's two refusals: inbound payloads as free tuples
/// (nonce, guid, message), so a payload can be replayed at any nonce; rh's side of the path from HOME.
abstract contract RefuseBridge is W5Bridge {
    struct P {
        uint64 n;
        bytes32 guid;
        bytes m;
    }

    function _sender() internal view returns (bytes32) {
        return _b32(address(home));
    }

    function _h(P memory p) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(p.guid, p.m));
    }

    function _pay(uint64 n, bytes32 salt, address to, uint256 amount) internal pure returns (P memory) {
        return P(n, keccak256(abi.encode("guid", salt)), _msg(to, amount));
    }

    /// @dev The packet an honest send of `amount` to alice made (verified on rh at once by the mock's honest DVNs).
    function _honest(uint256 amount) internal returns (P memory p) {
        uint256 i = _send(alice, amount);
        (,,, p.n, p.guid, p.m,,) = homeEp.packets(i);
    }

    function _at(P memory p, uint64 n) internal pure returns (P memory) {
        return P(n, p.guid, p.m);
    }

    /// @dev The DVNs (honest or compromised) verify `p` at its nonce: overwrites what is stored; false once the nonce executed.
    function _verify(P memory p) internal returns (bool) {
        return rhEp.verify(Origin(HOME, _sender(), p.n), address(rh), _h(p));
    }

    /// @dev Anyone executes `p` at the endpoint.
    function _run(P memory p) internal returns (bool ok) {
        (ok,) = address(rhEp).call(abi.encodeCall(rhEp.lzReceive, (Origin(HOME, _sender(), p.n), address(rh), p.guid, p.m, "")));
    }

    function _next() internal view returns (uint64) {
        return rhEp.inboundNonce(address(rh), HOME, _sender()) + 1;
    }

    function _void(P memory p) internal {
        vm.prank(safe);
        rh.voidPayload(_h(p));
    }

    function _refuse(P memory p) internal {
        vm.prank(safe);
        rh.refuse(HOME, _sender(), p.n, _h(p));
    }

    function _unvoidP(P memory p) internal pure returns (bytes memory) {
        return abi.encode(uint8(11), _h(p));
    }

    function _unrefuseP(P memory p) internal view returns (bytes memory) {
        return abi.encode(uint8(12), HOME, _sender(), p.n, _h(p));
    }

    function _refused(P memory p) internal view returns (bool r, bool lifted) {
        return rh.refusals(HOME, _sender(), p.n, _h(p));
    }

    /// @dev The key ImdBridge queues a message at nonce `n` under.
    function _key(uint64 n) internal view returns (bytes32) {
        return keccak256(abi.encodePacked(n, HOME, _sender(), RH, _b32(address(rh))));
    }

    function _tl() internal returns (address) {
        return address(Gov.tlOf(address(rh)));
    }
}
