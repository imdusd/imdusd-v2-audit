// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import {ImdBridge, UlnConfig, IMintableBurnable, ILayerZeroEndpointV2} from "src/bridge/ImdBridge.sol";
import {Timelock} from "src/gov/Timelock.sol";

/// @dev The three structs below have the ABI layout of LayerZero's Origin / SetConfigParam, so nothing but src/ is imported.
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

contract EndpointMock_L14b {
    function eid() external pure returns (uint32) {
        return 30101;
    }

    function setConfig(address, address, Param[] calldata) external {}

    function setSendLibrary(address, uint32, address) external {}

    function setReceiveLibrary(address, uint32, address, uint256) external {}

    function deliver(address bridge, Org calldata o, bytes32 guid, bytes calldata message) external returns (bool ok) {
        (ok,) = bridge.call(
            abi.encodeWithSelector(ImdBridge.lzReceive.selector, o, guid, message, address(0), bytes(""))
        );
    }
}

/// @dev No `bridge()`: the bridge counts such a token as having accepted it.
contract TokenMock_L14b {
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

contract Lib_L14b {}

/// C13 / wave-7 C14: "a shorter D only on a paused path ... every claim it shortens was in front of the Safe for 48 h or more".
/// A SET_DELAY queued on an OPEN path as no shortening becomes one after the Safe's `tighten`; the :886 note stops an UNPAUSE
/// only while it is queued, and SET_DELAY writes no `pathChangedAt`, so [pause, execute(SET_DELAY), execute(UNPAUSE)] lands
/// in ONE block: the path is paused for zero seconds and a claim queued while it was open is freed 13 h after it queued.
contract W8bL14bTest is Test {
    uint32 constant EID = 30416;
    bytes32 constant PEER = bytes32(uint256(0xBEEF));
    uint256 constant DAY0 = 20_000 days;
    address constant TO = address(0xA11CE);

    Timelock tl;
    ImdBridge bridge;
    EndpointMock_L14b ep;
    TokenMock_L14b token;

    function setUp() public {
        vm.warp(DAY0 - 30 days);
        tl = new Timelock(address(this)); // this test is the Safe
        ep = new EndpointMock_L14b();
        token = new TokenMock_L14b();
        bridge = new ImdBridge(ILayerZeroEndpointV2(address(ep)), IMintableBurnable(address(token)), address(tl), address(0x7EA5));
        address sendLib = address(new Lib_L14b());
        address recvLib = address(new Lib_L14b());
        address[] memory dvns = new address[](3);
        (dvns[0], dvns[1], dvns[2]) = (address(1), address(2), address(3));
        bytes[] memory items = new bytes[](5);
        items[0] = abi.encode(uint8(1), EID, PEER, uint256(50_000e18), uint256(4 days), uint256(50_000e18), uint256(4 days), bytes(""));
        items[1] = abi.encode(uint8(3), EID, sendLib);
        items[2] = abi.encode(uint8(4), EID, recvLib, uint256(0));
        Param[] memory sp = new Param[](1);
        sp[0] = Param(EID, 2, abi.encode(UlnConfig(15, 3, 255, 0, dvns, new address[](0))));
        items[3] = abi.encode(uint8(2), sendLib, sp);
        Param[] memory rp = new Param[](1);
        rp[0] = Param(EID, 2, abi.encode(UlnConfig(18_000, 3, 255, 0, dvns, new address[](0))));
        items[4] = abi.encode(uint8(2), recvLib, rp);
        uint256 id = tl.queue(address(bridge), abi.encode(uint8(6), items));
        vm.warp(DAY0 - 28 days);
        tl.execute(id); // open path: C 10,000, D 12 h, B 100,000
    }

    function _delay() internal view returns (uint256 d) {
        (,,, d,) = bridge.breakers(EID);
    }

    function test_claimQueuedOpenNotFreedByAOneBlockPause() public {
        // the Safe queues a cap raise that restates D = 12 h (no shortening: accepted on the open path) and an UNPAUSE
        // (accepted on an open path; e.g. the second of two queued in an earlier reopening)
        vm.warp(DAY0 - 5 days);
        uint256 s = tl.queue(address(bridge), abi.encode(uint8(15), EID, uint256(20_000e18), uint256(12 hours), uint256(100_000e18), uint256(0)));
        uint256 u = tl.queue(address(bridge), abi.encode(uint8(5), EID));
        // the Safe lengthens D at once (its instant, tightening-only act)
        vm.warp(DAY0 - 2 days);
        bridge.tighten(EID, type(uint256).max, 7 days, type(uint256).max, 0);
        assertEq(_delay(), 7 days);
        // a transfer above C queues on the open path: Queued announces claimableAt = now + 7 days
        vm.warp(DAY0);
        Org memory o = Org(EID, PEER, 1);
        bytes memory message = abi.encodePacked(bytes32(uint256(uint160(TO))), uint64(20_000e6));
        assertTrue(ep.deliver(address(bridge), o, bytes32(uint256(1)), message), "queued");
        assertEq(bridge.queued(), 20_000e18);
        // 13 h later, one Safe MultiSend: pause, the stale SET_DELAY (now a shortening, accepted: the path is paused in this
        // block), the UNPAUSE (nothing live is noted for the eid any more, and no pathChangedAt was written)
        vm.warp(DAY0 + 13 hours);
        bridge.pause(EID);
        try tl.execute(s) {} catch {}
        try tl.execute(u) {} catch {}
        bytes32 guid = keccak256(abi.encodePacked(uint64(1), EID, PEER, uint32(30101), bytes32(uint256(uint160(address(bridge))))));
        (bool claimed,) = address(bridge).call(abi.encodeCall(ImdBridge.claim, (EID, guid)));
        emit log_named_uint("delay now (s)", _delay());
        emit log_named_uint("paused now", bridge.paused(EID) ? 1 : 0);
        assertFalse(claimed, "a claim queued on the open path minted 13 h later, through a shortening on a path paused for one block");
        assertEq(token.balanceOf(TO), 0);
    }
}