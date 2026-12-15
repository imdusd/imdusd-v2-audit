// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import {ImdBridge, UlnConfig, IMintableBurnable, ILayerZeroEndpointV2} from "src/bridge/ImdBridge.sol";
import {Timelock} from "src/gov/Timelock.sol";

/// @dev The ABI layout of LayerZero's Origin / SetConfigParam, so nothing but src/ is imported.
struct Org {
    uint32 srcEid;
    bytes32 sender;
    uint64 nonce;
}

struct Param {
    uint32 eid;
    uint32 configType;
    bytes config;
}

contract EndpointStub_L15 {
    function eid() external pure returns (uint32) {
        return 30101;
    }

    function setConfig(address, address, Param[] calldata) external {}

    function setSendLibrary(address, uint32, address) external {}

    function setReceiveLibrary(address, uint32, address, uint256) external {}

    function deliver(address bridge, Org calldata o, bytes32 guid, bytes calldata message) external returns (bool ok) {
        (ok,) = bridge.call(abi.encodeWithSelector(ImdBridge.lzReceive.selector, o, guid, message, address(0), bytes("")));
    }
}

/// @dev No `bridge()`: the bridge counts such a token as having accepted it.
contract TokenStub_L15 {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external returns (bool) {
        balanceOf[to] += amount;
        return true;
    }

    function burn(address from, uint256 amount) external returns (bool) {
        balanceOf[from] -= amount;
        return true;
    }
}

contract LibStub_L15 {}

/// P1: after refuse(e, s, n, h) none of h at nonce n of e mints or queues until its lift. The refusal is keyed by a sender
/// argument nothing checks: under any s but the path's peer it lands, emits Refused and refuses nothing.
contract W8bL15Test is Test {
    uint32 constant EID = 30416;
    bytes32 constant PEER = bytes32(uint256(0xBEEF));
    address constant TO = address(0xA11CE);

    Timelock tl;
    ImdBridge bridge;
    EndpointStub_L15 ep;
    TokenStub_L15 token;

    function setUp() public {
        vm.warp(19_000 days);
        tl = new Timelock(address(this)); // this test is the Safe
        ep = new EndpointStub_L15();
        token = new TokenStub_L15();
        bridge = new ImdBridge(ILayerZeroEndpointV2(address(ep)), IMintableBurnable(address(token)), address(tl), address(0x7EA5));
        address sendLib = address(new LibStub_L15());
        address recvLib = address(new LibStub_L15());
        bytes[] memory items = new bytes[](5);
        // script/LzPaths.sol's values: 50,000 / 4 d both ways; C 10,000, D 12 h, B 100,000 by the bridge's defaults
        items[0] = abi.encode(uint8(1), EID, PEER, uint256(50_000e18), uint256(4 days), uint256(50_000e18), uint256(4 days), bytes(""));
        items[1] = abi.encode(uint8(3), EID, sendLib);
        items[2] = abi.encode(uint8(4), EID, recvLib, uint256(0));
        Param[] memory sp = new Param[](1);
        sp[0] = Param(EID, 2, _uln(15));
        items[3] = abi.encode(uint8(2), sendLib, sp);
        Param[] memory rp = new Param[](1);
        rp[0] = Param(EID, 2, _uln(18_000));
        items[4] = abi.encode(uint8(2), recvLib, rp);
        uint256 id = tl.queue(address(bridge), abi.encode(uint8(6), items));
        vm.warp(19_002 days);
        tl.execute(id);
        vm.warp(19_005 days); // the instant allowance has refilled
    }

    function _uln(uint64 confirmations) internal pure returns (bytes memory) {
        address[] memory dvns = new address[](3);
        (dvns[0], dvns[1], dvns[2]) = (address(1), address(2), address(3));
        return abi.encode(UlnConfig(confirmations, 3, 255, 0, dvns, new address[](0)));
    }

    function _message(uint256 amount) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes32(uint256(uint160(TO))), uint64(amount / 1e12));
    }

    function test_refuseUnderAnotherSenderStillRefusesAtTheNonce() public {
        bytes32 guid = bytes32(uint256(77));
        bytes memory message = _message(5_000e18);
        bytes32 h = keccak256(abi.encodePacked(guid, message));
        // the peer's address right-padded instead of left-padded: the call lands and emits Refused(EID, s, 1, h)
        bridge.refuse(EID, bytes32(bytes20(address(0xBEEF))), 1, h);
        bool ran = ep.deliver(address(bridge), Org(EID, PEER, 1), guid, message);
        assertFalse(ran, "h ran at nonce n of e after refuse(e, s, n, h)");
        assertEq(token.balanceOf(TO), 0, "h minted at nonce n of e after refuse(e, s, n, h)");
    }

    /// control: the same refusal under the peer refuses, and another nonce is untouched (P2)
    function test_control_refuseUnderThePeerRefusesThatNonceOnly() public {
        bytes32 guid = bytes32(uint256(77));
        bytes memory message = _message(5_000e18);
        bridge.refuse(EID, PEER, 1, keccak256(abi.encodePacked(guid, message)));
        assertFalse(ep.deliver(address(bridge), Org(EID, PEER, 1), guid, message));
        assertEq(token.balanceOf(TO), 0);
        assertTrue(ep.deliver(address(bridge), Org(EID, PEER, 2), guid, message));
        assertEq(token.balanceOf(TO), 5_000e18);
    }
}