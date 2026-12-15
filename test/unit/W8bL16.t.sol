// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import {ImdBridge, UlnConfig, IMintableBurnable} from "src/bridge/ImdBridge.sol";
import {Timelock} from "src/gov/Timelock.sol";
import {ILayerZeroEndpointV2, Origin} from "layerzero-v2/protocol/interfaces/ILayerZeroEndpointV2.sol";
import {SetConfigParam} from "layerzero-v2/protocol/interfaces/IMessageLibManager.sol";

/// Minimal EndpointV2 stand-in: the bridge's own configuration calls are accepted, and `deliver` runs a verified packet.
contract ScratchEp_L16 {
    uint32 public eid = 30101;

    fallback() external payable {}

    function deliver(ImdBridge b, uint32 src, bytes32 sender, uint64 nonce, bytes calldata m) external {
        b.lzReceive(Origin(src, sender, nonce), keccak256(abi.encode(nonce)), m, address(0), "");
    }
}

contract ScratchTok_L16 {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 a) external returns (bool) {
        balanceOf[to] += a;
        return true;
    }

    function burn(address from, uint256 a) external returns (bool) {
        balanceOf[from] -= a;
        return true;
    }
}

contract ScratchLib_L16 {}

contract W8bL16Test is Test {
    uint32 constant E = 30184;
    address safe = address(0x5AFE);
    bytes32 peer = bytes32(uint256(0xBEEF));
    Timelock tl;
    ScratchEp_L16 ep;
    ScratchTok_L16 tok;
    ImdBridge b;
    address sendLib;
    address recvLib;
    address recv2;
    uint64 nonce;

    function setUp() public {
        vm.warp(1_800_000_000);
        vm.roll(1_000_000);
        tl = new Timelock(safe);
        ep = new ScratchEp_L16();
        tok = new ScratchTok_L16();
        b = new ImdBridge(ILayerZeroEndpointV2(address(ep)), IMintableBurnable(address(tok)), address(tl), address(0x7EA5));
        sendLib = address(new ScratchLib_L16());
        recvLib = address(new ScratchLib_L16());
        recv2 = address(new ScratchLib_L16());
        bytes[] memory it = new bytes[](5);
        it[0] = _path(1_030e18, 1 hours);
        it[1] = abi.encode(uint8(3), E, sendLib);
        it[2] = abi.encode(uint8(4), E, recvLib, uint256(0));
        it[3] = _cfg(sendLib);
        it[4] = _cfg(recvLib);
        uint256 id = _queue(abi.encode(uint8(6), it));
        skip(48 hours);
        _exec(id);
    }

    function _path(uint256 limit, uint256 window) internal view returns (bytes memory) {
        return abi.encode(uint8(1), E, peer, limit, window, limit, window, bytes(""));
    }

    function _cfg(address lib) internal pure returns (bytes memory) {
        address[] memory d = new address[](3);
        (d[0], d[1], d[2]) = (address(0x11), address(0x12), address(0x13));
        SetConfigParam[] memory p = new SetConfigParam[](1);
        p[0] = SetConfigParam(E, 2, abi.encode(UlnConfig(20, 3, 255, 0, d, new address[](0))));
        return abi.encode(uint8(2), lib, p);
    }

    function _queue(bytes memory payload) internal returns (uint256 id) {
        vm.prank(safe);
        id = tl.queue(address(b), payload);
    }

    function _exec(uint256 id) internal {
        vm.prank(safe);
        tl.execute(id);
    }

    function _tryExec(uint256 id) internal returns (bool ok) {
        vm.prank(safe);
        (ok,) = address(tl).call(abi.encodeCall(tl.execute, (id)));
    }

    function _send(uint256 amount) internal {
        ep.deliver(b, E, peer, ++nonce, abi.encodePacked(bytes32(uint256(uint160(address(0xA11CE)))), uint64(amount / 1e12)));
    }

    function _tripped() internal view returns (bool t) {
        (, t,,,) = b.breakers(E);
    }

    /// Known issues: "an UNPAUSE cannot be queued during a receive-library grace". One queued BEFORE the pin executes can.
    function test_unpauseQueuedBeforePin_doesNotLandAsGraceEnds() public {
        vm.prank(safe);
        b.pause(E);
        bytes[] memory it = new bytes[](2);
        it[0] = abi.encode(uint8(4), E, recv2, uint256(20_000));
        it[1] = _cfg(recv2);
        uint256 idPin = _queue(abi.encode(uint8(6), it));
        uint256 idU = _queue(abi.encode(uint8(5), E)); // no grace running yet: accepted
        skip(48 hours);
        _exec(idPin);
        uint256 graceEnd = block.number + 20_000;
        // the rule as written: while the old library still verifies no UNPAUSE can be queued (so one lands >= 48 h after it stops)
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.GraceRunning.selector, E, graceEnd));
        vm.prank(safe);
        tl.queue(address(b), abi.encode(uint8(5), E));
        vm.roll(graceEnd - 1);
        skip(20_000 * 12);
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.GraceRunning.selector, E, graceEnd));
        vm.prank(safe);
        tl.execute(idU);
        vm.roll(graceEnd);
        skip(12);
        bool reopened = _tryExec(idU);
        assertFalse(reopened, "reopened in the first block after the old receive library's last verifying block");
    }
}