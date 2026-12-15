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

contract EndpointMock_L14 {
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
contract TokenMock_L14 {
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

contract Lib_L14 {}

/// P4 / C13: "an inbound lower keeps it closed >= 96 h" leans on the old single pending slot. A SET_PATH queued on an OPEN
/// path as no lower (its inLimit equals the limit in force) becomes a lower once an earlier-queued raise has landed; it then
/// needs the path paused only at its execute, and the UNPAUSE lands REOPEN_GAP (48 h) later. One 4-UTC-day breaker window
/// then holds traffic from both sides of the lower, and in-limit traffic trips the path.
contract W8bL14Test is Test {
    uint32 constant EID = 30416;
    bytes32 constant PEER = bytes32(uint256(0xBEEF));
    uint256 constant DAY0 = 20_000 days; // 00:00:00 UTC of "day d"

    Timelock tl;
    ImdBridge bridge;
    EndpointMock_L14 ep;
    TokenMock_L14 token;
    address sendLib;
    address recvLib;
    uint64 nonce;

    function setUp() public {
        vm.warp(DAY0 - 30 days);
        tl = new Timelock(address(this)); // this test is the Safe
        ep = new EndpointMock_L14();
        token = new TokenMock_L14();
        bridge = new ImdBridge(ILayerZeroEndpointV2(address(ep)), IMintableBurnable(address(token)), address(tl), address(0x7EA5));
    }

    // ---- helpers

    function _setPath(uint256 inLimit, uint256 inWindow) internal pure returns (bytes memory) {
        return abi.encode(uint8(1), EID, PEER, uint256(50_000e18), uint256(4 days), inLimit, inWindow, bytes(""));
    }

    function _uln(uint64 confirmations) internal pure returns (bytes memory) {
        address[] memory dvns = new address[](3);
        (dvns[0], dvns[1], dvns[2]) = (address(1), address(2), address(3));
        return abi.encode(UlnConfig(confirmations, 3, 255, 0, dvns, new address[](0)));
    }

    function _launch() internal {
        sendLib = address(new Lib_L14());
        recvLib = address(new Lib_L14());
        bytes[] memory items = new bytes[](5);
        items[0] = _setPath(50_000e18, 4 days); // script/LzPaths.sol: LIMIT / LIMIT_WINDOW; C 10,000, D 12 h, B 100,000 by default
        items[1] = abi.encode(uint8(3), EID, sendLib);
        items[2] = abi.encode(uint8(4), EID, recvLib, uint256(0));
        Param[] memory sp = new Param[](1);
        sp[0] = Param(EID, 2, _uln(15));
        items[3] = abi.encode(uint8(2), sendLib, sp);
        Param[] memory rp = new Param[](1);
        rp[0] = Param(EID, 2, _uln(18_000));
        items[4] = abi.encode(uint8(2), recvLib, rp);
        uint256 id = tl.queue(address(bridge), abi.encode(uint8(6), items));
        vm.warp(DAY0 - 28 days);
        tl.execute(id);
    }

    function _receive(uint256 amount) internal returns (bool) {
        Org memory o = Org(EID, PEER, ++nonce);
        bytes memory message = abi.encodePacked(bytes32(uint256(uint160(address(0xA11CE)))), uint64(amount / 1e12));
        return ep.deliver(address(bridge), o, keccak256(abi.encode(nonce)), message);
    }

    function _inLimit() internal view returns (uint256 l) {
        (l,,,) = bridge.inbound(EID);
    }

    function _tripped() internal view returns (bool t) {
        (, t,,,) = bridge.breakers(EID);
    }

    function _tryExecute(uint256 id) internal returns (bool ok) {
        try tl.execute(id) {
            ok = true;
        } catch {}
    }

    /// The Safe's acts, each valid when it is made; no stranger is needed. Returns when the path was paused for the lower.
    function _sequence() internal returns (uint256 pausedAt, uint256 unpauseId) {
        _launch(); // open path at the launch values (the meter has started: the token accepts the bridge)
        // a raise inside the header's rule L x (1 + 4 days / W) <= B: 63,636 x (1 + 4/7) = 100,000
        vm.warp(DAY0 - 10 days);
        uint256 raise = tl.queue(address(bridge), _setPath(63_636e18, 7 days));
        // one second before the raise lands the Safe queues the way back to the launch values: equal to the limit in
        // force, so `_check` (:908) asks for no pause and the path stays OPEN
        vm.warp(DAY0 - 8 days - 1);
        uint256 back = tl.queue(address(bridge), _setPath(50_000e18, 4 days));
        assertFalse(bridge.paused(EID), "queued on an open path");
        vm.warp(DAY0 - 8 days);
        tl.execute(raise); // restarts the window full; refilled 7 days later
        assertEq(_inLimit(), 63_636e18);

        // day d, 00:00:00: an honest transfer of the whole (raised) limit; above C, so it queues
        vm.warp(DAY0);
        assertTrue(_receive(63_636e18), "in-limit transfer");
        // one second later the Safe pauses and lands the way back: now a LOWER, paused only at its execute
        vm.warp(DAY0 + 1);
        pausedAt = DAY0 + 1;
        bridge.pause(EID);
        unpauseId = tl.queue(address(bridge), abi.encode(uint8(5), EID));
        _tryExecute(back);
    }

    /// P4: "an inbound lower keeps it closed >= 96 h".
    function test_inboundLowerKeepsPathClosed96h() public {
        (uint256 pausedAt, uint256 unpauseId) = _sequence();
        bool lowered = _inLimit() < 63_636e18;
        vm.warp(pausedAt + 48 hours);
        _tryExecute(unpauseId);
        bool openBefore96h = !bridge.paused(EID); // read 48 h after the pause
        assertFalse(lowered && openBefore96h, "an inbound lower landed and the path reopened before 96 h closed");
    }

    /// The consequence the 96 h rule exists for (ImdBridge.sol :1207-1211): both limits keep L x (1 + 4 days / W) <= B,
    /// every transfer is within the limit, and the 4-UTC-day window still holds more than B.
    function test_inLimitTrafficDoesNotTripAcrossTheLower() public {
        (uint256 pausedAt, uint256 unpauseId) = _sequence();
        vm.warp(pausedAt + 48 hours);
        _tryExecute(unpauseId);
        // days d+2 and d+3: in-limit honest transfers, each above C (they queue), as the limiter admits them
        uint256 got;
        uint256 last;
        for (uint256 h; h < 47; ++h) {
            last = pausedAt + 48 hours + h * 1 hours;
            vm.warp(last);
            if (bridge.availableIn(EID) >= 10_500e18 && _receive(10_500e18)) got += 10_500e18;
        }
        assertLt(last, DAY0 + 4 days, "still inside the 4-UTC-day window of the first transfer");
        emit log_named_decimal_uint("queued after the reopening (imdUSD)", got, 18);
        assertFalse(_tripped(), "in-limit traffic tripped the queue breaker across an inbound lower");
    }
}