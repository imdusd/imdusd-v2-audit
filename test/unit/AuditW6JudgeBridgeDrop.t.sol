// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import {ImdBridge, IMintableBurnable, UlnConfig} from "../../src/bridge/ImdBridge.sol";
import {ILayerZeroEndpointV2} from "layerzero-v2/protocol/interfaces/ILayerZeroEndpointV2.sol";

struct W6B1CfgParam {
    uint32 eid;
    uint32 configType;
    bytes config;
}

struct W6B1Org {
    uint32 srcEid;
    bytes32 sender;
    uint64 nonce;
}

/// EndpointV2's surface the bridge uses; `stored` is inboundPayloadHash (cleared when a nonce executes).
contract W6B1EpMock {
    mapping(uint64 => bytes32) public stored;

    function eid() external pure returns (uint32) {
        return 30101;
    }

    function setConfig(address, address, W6B1CfgParam[] calldata) external {}
    function setSendLibrary(address, uint32, address) external {}
    function setReceiveLibrary(address, uint32, address, uint256) external {}

    function verify(uint64 n, bytes32 h) external {
        stored[n] = h;
    }

    function inboundPayloadHash(address, uint32, bytes32, uint64 n) external view returns (bytes32) {
        return stored[n];
    }

    /// EndpointV2.lzReceive: clears the payload, then calls the receiver (permissionless).
    function lzReceive(address receiver, W6B1Org calldata o, bytes32 guid, bytes calldata message) external {
        require(stored[o.nonce] == keccak256(abi.encodePacked(guid, message)), "payload");
        stored[o.nonce] = bytes32(0);
        (bool ok,) = receiver.call(
            abi.encodeWithSignature(
                "lzReceive((uint32,bytes32,uint64),bytes32,bytes,address,bytes)", o, guid, message, address(0), bytes("")
            )
        );
        require(ok, "receiver");
    }
}

contract W6B1TokMock {
    mapping(address => uint256) public balanceOf;
    address public bridge;

    function setBridge(address b) external {
        bridge = b;
    }

    function mint(address to, uint256 a) external returns (bool) {
        require(msg.sender == bridge);
        balanceOf[to] += a;
        return true;
    }

    function burn(address from, uint256 a) external returns (bool) {
        require(msg.sender == bridge);
        balanceOf[from] -= a;
        return true;
    }
}

contract W6B1Lib {
    function x() external {}
}

/// The governor: a Safe executing a MultiSend (all or nothing).
contract W6B1SafeMock {
    function multiSend(address to, bytes[] calldata calls) external {
        for (uint256 i; i < calls.length; ++i) {
            (bool ok,) = to.call(calls[i]);
            require(ok, "MultiSend: a call reverted");
        }
    }
}

/// The documented DROP response to a forged replay is hold(nonce) + propose(RELEASE(nonce, 0)). hold is a silent no-op once
/// a stranger has executed the nonce, and RELEASE is refused for a nonce never held, so the stranger's lzReceive reverts
/// the Safe's whole incident MultiSend [hold, pause, propose(RELEASE 0)]: the pause does not land.
/// Wave-6 swarm audit, panel 5, judge J1. PROPERTY (P3): no stranger's transaction makes the Safe's incident batch revert:
/// the documented [hold, pause, propose(RELEASE 0)] lands even when a stranger executed the replay first (a DROP is
/// accepted on a nonce never held). FAILS before the wave-6 fixes.
contract W6B1DropBatchTest is Test {
    uint32 constant BASE = 30184;
    bytes32 peer = bytes32(uint256(0xBEEF));
    W6B1EpMock ep;
    W6B1TokMock tok;
    ImdBridge br;
    W6B1SafeMock safe;

    function setUp() public {
        vm.warp(20_000 days);
        ep = new W6B1EpMock();
        tok = new W6B1TokMock();
        safe = new W6B1SafeMock();
        br = new ImdBridge(ILayerZeroEndpointV2(address(ep)), IMintableBurnable(address(tok)), address(safe), address(0x7EA));
        tok.setBridge(address(br));
        address sendLib = address(new W6B1Lib());
        address recvLib = address(new W6B1Lib());
        address[] memory dvns = new address[](3);
        (dvns[0], dvns[1], dvns[2]) = (address(1), address(2), address(3));
        W6B1CfgParam[] memory sp = new W6B1CfgParam[](1);
        sp[0] = W6B1CfgParam(BASE, 2, abi.encode(UlnConfig(15, 3, 255, 0, dvns, new address[](0))));
        W6B1CfgParam[] memory rp = new W6B1CfgParam[](1);
        rp[0] = W6B1CfgParam(BASE, 2, abi.encode(UlnConfig(9000, 3, 255, 0, dvns, new address[](0))));
        bytes[] memory items = new bytes[](5);
        items[0] = abi.encode(uint8(1), BASE, peer, uint256(50_000e18), uint256(4 days), uint256(50_000e18), uint256(4 days), bytes(""));
        items[1] = abi.encode(uint8(3), BASE, sendLib);
        items[2] = abi.encode(uint8(4), BASE, recvLib, uint256(0));
        items[3] = abi.encode(uint8(2), sendLib, sp);
        items[4] = abi.encode(uint8(2), recvLib, rp);
        vm.prank(address(safe));
        br.propose(abi.encode(uint8(6), items));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        br.applyPending();
        vm.warp(vm.getBlockTimestamp() + 2 days); // the instant allowance is full
    }

    function test_J1_strangerExecutingTheReplayCannotRevertTheSafesDropBatch() public {
        // a forged replay of an honest packet, verified by the compromised DVNs at nonce 7 and waiting at the endpoint
        bytes32 guid = keccak256("an honest packet's guid");
        bytes memory message = abi.encodePacked(bytes32(uint256(uint160(address(0xBAD)))), uint64(9_000e6));
        ep.verify(7, keccak256(abi.encodePacked(guid, message)));

        // the Safe signs the documented response in one MultiSend: hold the nonce, close the path, propose the DROP
        bytes[] memory calls = new bytes[](3);
        calls[0] = abi.encodeWithSignature("hold(uint32,uint64)", BASE, uint64(7));
        calls[1] = abi.encodeWithSignature("pause(uint32)", BASE);
        calls[2] = abi.encodeWithSignature("propose(bytes)", abi.encode(uint8(12), BASE, peer, uint64(7), bytes32(0)));

        // a stranger (the forger) runs the packet first: EndpointV2.lzReceive is permissionless
        vm.prank(address(0xF00D));
        ep.lzReceive(address(br), W6B1Org(BASE, peer, 7), guid, message);
        assertEq(tok.balanceOf(address(0xBAD)), 9_000e18, "the forged replay minted at once");

        try safe.multiSend(address(br), calls) {} catch {}
        assertTrue(br.paused(BASE), "a stranger's lzReceive reverted the Safe's incident batch: the path is still open");
    }
}