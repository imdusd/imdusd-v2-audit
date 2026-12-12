// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import {ImdBridge, IMintableBurnable, UlnConfig} from "../../src/bridge/ImdBridge.sol";
import {ILayerZeroEndpointV2} from "layerzero-v2/protocol/interfaces/ILayerZeroEndpointV2.sol";
import {Gov} from "../utils/Gov.sol";

struct W6B0CfgParam {
    uint32 eid;
    uint32 configType;
    bytes config;
}

struct W6B0Org {
    uint32 srcEid;
    bytes32 sender;
    uint64 nonce;
}

contract W6B0EpMock {
    function eid() external pure returns (uint32) {
        return 30101;
    }

    function setConfig(address, address, W6B0CfgParam[] calldata) external {}
    function setSendLibrary(address, uint32, address) external {}
    function setReceiveLibrary(address, uint32, address, uint256) external {}

    function inboundPayloadHash(address, uint32, bytes32, uint64) external pure returns (bytes32) {
        return bytes32(0);
    }
}

contract W6B0TokMock {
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

contract W6B0Lib {
    function x() external {}
}

/// In-limit traffic trips the queue breaker across a SET_PATH that itself obeys L x (1 + 4 days / window) <= B.
/// Wave-6 swarm audit, panel 5 (bridge), judge finding J0 (job dc9419af). PROPERTY (P2 / C8): no traffic inside the limit
/// trips a path's queue breaker, also across a SET_PATH that changes the inbound limit while both the old and the new
/// (limit, window) keep L x (1 + 4 days / W) <= B. The judge's proof + the case that defeats a fraction-kept raise + a fuzz.
/// FAIL before the wave-6 fixes.
contract W6B0RaiseTripsTest is Test {
    uint32 constant BASE = 30184;
    uint256 constant B = 100_000e18;
    address safe = address(0x5AFE);
    bytes32 peer = bytes32(uint256(0xBEEF));
    W6B0EpMock ep;
    W6B0TokMock tok;
    ImdBridge br;
    address sendLib;
    address recvLib;
    uint64 nonce;

    function setUp() public {
        vm.warp(20_000 days);
        ep = new W6B0EpMock();
        tok = new W6B0TokMock();
        br = new ImdBridge(ILayerZeroEndpointV2(address(ep)), IMintableBurnable(address(tok)), Gov.tl(safe), address(0x7EA));
        tok.setBridge(address(br));
        sendLib = address(new W6B0Lib());
        recvLib = address(new W6B0Lib());
        address[] memory dvns = new address[](3);
        (dvns[0], dvns[1], dvns[2]) = (address(1), address(2), address(3));
        W6B0CfgParam[] memory sp = new W6B0CfgParam[](1);
        sp[0] = W6B0CfgParam(BASE, 2, abi.encode(UlnConfig(15, 3, 255, 0, dvns, new address[](0))));
        W6B0CfgParam[] memory rp = new W6B0CfgParam[](1);
        rp[0] = W6B0CfgParam(BASE, 2, abi.encode(UlnConfig(9000, 3, 255, 0, dvns, new address[](0))));
        bytes[] memory items = new bytes[](5);
        items[0] = _path(50_000e18, 4 days); // the launch limit: 50,000 per 4 days
        items[1] = abi.encode(uint8(3), BASE, sendLib);
        items[2] = abi.encode(uint8(4), BASE, recvLib, uint256(0));
        items[3] = abi.encode(uint8(2), sendLib, sp);
        items[4] = abi.encode(uint8(2), recvLib, rp);
        _govern(abi.encode(uint8(6), items));
    }

    function _path(uint256 limit, uint256 window) internal view returns (bytes memory) {
        return abi.encode(uint8(1), BASE, peer, limit, window, limit, window, bytes(""));
    }

    function _govern(bytes memory p) internal {
        vm.prank(safe);
        Gov.tlOf(address(br)).queue(address(br), p);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(br));
    }

    function _tripped() internal view returns (bool t) {
        (, t,,,) = br.breakers(BASE);
    }

    /// @dev Everything the inbound limit admits right now, as one message (refused by the limiter otherwise).
    function _inboundAll() internal returns (uint256 a) {
        a = br.availableIn(BASE) / 1e12 * 1e12;
        if (a < 10e18) return 0;
        bytes memory message = abi.encodePacked(bytes32(uint256(uint160(address(0xB0B)))), uint64(a / 1e12));
        vm.prank(address(ep));
        (bool ok,) = address(br).call(
            abi.encodeWithSignature(
                "lzReceive((uint32,bytes32,uint64),bytes32,bytes,address,bytes)",
                W6B0Org(BASE, peer, ++nonce),
                bytes32(uint256(nonce)),
                message,
                address(0),
                bytes("")
            )
        );
        assertTrue(ok, "inside the limit");
    }

    function test_J0_judgesProof_noTripAcrossARuleAbidingRaise() public {
        (uint256 l2, uint256 w2) = (60_000e18, 6 days);
        // both configurations obey the launch rule L x (1 + 4 days / window) <= B
        assertLe(uint256(50_000e18) * (4 days + 4 days) / 4 days, B);
        assertLe(l2 * (w2 + 4 days) / w2, B);

        uint256 day0 = (vm.getBlockTimestamp() / 1 days + 1) * 1 days; // 00:00:00 UTC
        vm.warp(day0);
        uint256 total = _inboundAll(); // 50,000: the whole limit, queued
        // the Safe proposes the raise (public, 48 h); it applies at 23:00 of the window's fourth UTC day
        vm.warp(day0 + 3 days + 23 hours - 48 hours);
        vm.prank(safe);
        Gov.tlOf(address(br)).queue(address(br), _path(l2, w2));
        vm.warp(day0 + 3 days + 23 hours);
        total += _inboundAll(); // what refilled at 12,500 a day
        assertFalse(_tripped(), "not tripped before the SET_PATH");
        Gov.exec(address(br));
        total += _inboundAll(); // the raise's headroom, at once
        vm.warp(day0 + 4 days - 1);
        total += _inboundAll();
        emit log_named_decimal_uint("queued inside one breaker window, all inside the limit", total, 18);
        assertFalse(_tripped(), "in-limit traffic tripped the path's queue breaker");
    }

    /// Spend the whole limit at the window's start, nothing until the change, then a raise to 60,000 / 6 days: with the
    /// in-flight amount kept as a fraction (scaled up) this let 105,000 in; restarting full keeps it under B.
    function test_J0_spendEarlyThenRaise() public {
        uint256 day0 = (vm.getBlockTimestamp() / 1 days + 3) * 1 days;
        vm.warp(day0);
        uint256 total = _inboundAll();
        vm.warp(day0 + 3 days - 48 hours);
        vm.prank(safe);
        Gov.tlOf(address(br)).queue(address(br), _path(60_000e18, 6 days));
        vm.warp(day0 + 3 days);
        Gov.exec(address(br));
        total += _inboundAll();
        vm.warp(day0 + 4 days - 1);
        total += _inboundAll();
        assertLe(total, B, "admitted past B in one breaker window");
        assertFalse(_tripped(), "in-limit traffic tripped the path");
    }

    /// Any rule-abiding raise (or the same limit with another window), applied at any moment of a breaker window, with the
    /// limit spent at the window's start, just before and after the change, at a random moment after it and at the end.
    function testFuzz_J0_noRuleAbidingChangeTripsInLimitTraffic(uint256 l2Seed, uint256 w2Seed, uint256 sSeed, uint256 tSeed)
        public
    {
        uint256 w2 = bound(w2Seed, 1 hours, 7 days);
        uint256 maxL2 = B * w2 / (w2 + 4 days); // L2 x (1 + 4 days / W2) <= B
        uint256 l2 = bound(l2Seed, 50_000e18, 50_000e18 > maxL2 ? 50_000e18 : maxL2) / 1e12 * 1e12;
        vm.assume(l2 * (w2 + 4 days) / w2 <= B);
        uint256 day0 = (vm.getBlockTimestamp() / 1 days + 3) * 1 days;
        uint256 s = bound(sSeed, 1 hours, 4 days - 2 hours);
        vm.warp(day0);
        uint256 total = _inboundAll();
        vm.warp(day0 + s - 48 hours);
        vm.prank(safe);
        Gov.tlOf(address(br)).queue(address(br), _path(l2, w2));
        vm.warp(day0 + s - 1);
        total += _inboundAll();
        vm.warp(day0 + s);
        Gov.exec(address(br));
        total += _inboundAll();
        vm.warp(day0 + s + bound(tSeed, 1, 4 days - 1 - s));
        total += _inboundAll();
        vm.warp(day0 + 4 days - 1);
        total += _inboundAll();
        assertLe(total, B, "admitted past B in one breaker window");
        assertFalse(_tripped(), "in-limit traffic tripped the path");
    }
}

/// Wave-6 swarm audit, panel 5, judge J4. PROPERTY (P2 / C1): a path's instant allowance starts EMPTY at its first settings,
/// also when an UNPAUSE of the unset path started its meter first. FAILS before the wave-6 fixes.
contract W6B4FirstSettingsTest is Test {
    uint32 constant BASE = 30184;
    address safe = address(0x5AFE);
    bytes32 peer = bytes32(uint256(0xBEEF));
    W6B0EpMock ep;
    W6B0TokMock tok;
    ImdBridge br;

    function setUp() public {
        vm.warp(20_000 days);
        ep = new W6B0EpMock();
        tok = new W6B0TokMock();
        br = new ImdBridge(ILayerZeroEndpointV2(address(ep)), IMintableBurnable(address(tok)), Gov.tl(safe), address(0x7EA));
        tok.setBridge(address(br)); // the token has accepted the bridge
    }

    function _govern(bytes memory p) internal {
        vm.prank(safe);
        Gov.tlOf(address(br)).queue(address(br), p);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(br));
    }

    function _launch() internal returns (bytes memory) {
        address sendLib = address(new W6B0Lib());
        address recvLib = address(new W6B0Lib());
        address[] memory dvns = new address[](3);
        (dvns[0], dvns[1], dvns[2]) = (address(1), address(2), address(3));
        W6B0CfgParam[] memory sp = new W6B0CfgParam[](1);
        sp[0] = W6B0CfgParam(BASE, 2, abi.encode(UlnConfig(15, 3, 255, 0, dvns, new address[](0))));
        W6B0CfgParam[] memory rp = new W6B0CfgParam[](1);
        rp[0] = W6B0CfgParam(BASE, 2, abi.encode(UlnConfig(9000, 3, 255, 0, dvns, new address[](0))));
        bytes[] memory items = new bytes[](5);
        items[0] = abi.encode(uint8(1), BASE, peer, uint256(50_000e18), uint256(4 days), uint256(50_000e18), uint256(4 days), bytes(""));
        items[1] = abi.encode(uint8(3), BASE, sendLib);
        items[2] = abi.encode(uint8(4), BASE, recvLib, uint256(0));
        items[3] = abi.encode(uint8(2), sendLib, sp);
        items[4] = abi.encode(uint8(2), recvLib, rp);
        return abi.encode(uint8(6), items);
    }

    function test_J4_unpauseOfAnUnsetPathThenFirstSettingsStartEmpty() public {
        vm.prank(safe);
        br.pause(BASE);
        _govern(abi.encode(uint8(5), BASE)); // UNPAUSE the unset path: its meter starts (cap 0)
        _govern(_launch());
        assertEq(br.availableInstant(BASE), 0, "a path's first settings must start the instant allowance empty");
    }

    function test_J4_control_firstSettingsStartEmpty() public {
        _govern(_launch());
        assertEq(br.availableInstant(BASE), 0);
    }
}
