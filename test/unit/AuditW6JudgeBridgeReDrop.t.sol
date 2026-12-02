// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import {ImdBridge, UlnConfig, Origin, SetConfigParam, ILayerZeroEndpointV2, IMintableBurnable} from "../../src/bridge/ImdBridge.sol";

/// @dev The part of EndpointV2 the bridge uses: a stored payload hash per (receiver, srcEid, sender, nonce) that the DVNs
/// (anyone here) may write and overwrite until it executes; lzReceive clears it and calls the receiver, atomically.
contract W6B2EpMock {
    uint32 public eid = 30101;
    mapping(address => mapping(uint32 => mapping(bytes32 => mapping(uint64 => bytes32)))) public inboundPayloadHash;
    mapping(address => mapping(uint32 => mapping(bytes32 => uint64))) public lazyInboundNonce;
    mapping(address => mapping(uint32 => mapping(bytes32 => mapping(uint64 => bool)))) public executed;

    function inboundNonce(address, uint32, bytes32) external pure returns (uint64) { return 0; }
    function setConfig(address, address, SetConfigParam[] calldata) external {}
    function setSendLibrary(address, uint32, address) external {}
    function setReceiveLibrary(address, uint32, address, uint256) external {}

    function verify(address r, uint32 src, bytes32 sender, uint64 n, bytes32 guid, bytes calldata m) external {
        require(!executed[r][src][sender][n], "executed");
        inboundPayloadHash[r][src][sender][n] = keccak256(abi.encodePacked(guid, m));
    }

    function run(address r, uint32 src, bytes32 sender, uint64 n, bytes32 guid, bytes calldata m) external {
        require(inboundPayloadHash[r][src][sender][n] == keccak256(abi.encodePacked(guid, m)), "not verified");
        delete inboundPayloadHash[r][src][sender][n];
        executed[r][src][sender][n] = true;
        ImdBridge(r).lzReceive(Origin(src, sender, n), guid, m, address(0), "");
    }
}

contract W6B2TokMock {
    address public bridge;
    mapping(address => uint256) public balanceOf;
    function setBridge(address b) external { bridge = b; }
    function mint(address to, uint256 a) external returns (bool) { require(msg.sender == bridge, "minter"); balanceOf[to] += a; return true; }
    function burn(address from, uint256 a) external returns (bool) { require(msg.sender == bridge, "minter"); balanceOf[from] -= a; return true; }
}

contract W6B2LibMock {}

/// @dev The Safe: one transaction of several calls, all or nothing (MultiSend).
contract W6B2SafeMock {
    function batch(address target, bytes[] calldata calls) external {
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory ret) = target.call(calls[i]);
            if (!ok) assembly { revert(add(ret, 32), mload(ret)) }
        }
    }
}

/// Wave-6 swarm audit, panel 5, judge J2. PROPERTY (C4): a forged replay stored at an unexecuted nonce is kept from minting
/// by the documented nonce-scoped acts, also a SECOND replay verified over a nonce already dropped: a DROP over a DROP
/// closes the nonce (no payload runs there until a RELEASE names the honest one); the honest twin at its own path runs.
/// FAILS before the wave-6 fixes.
contract W6B2W6BridgeReDropTest is Test {
    uint32 constant A = 30184; // Base
    uint32 constant B = 30416; // Robinhood
    bytes32 constant PEER_A = bytes32(uint256(0xA11CE));
    bytes32 constant PEER_B = bytes32(uint256(0xB0B));
    W6B2EpMock ep;
    W6B2TokMock tok;
    W6B2SafeMock safe;
    ImdBridge bridge;
    address sendLib;
    address recvLib;

    function setUp() public {
        vm.warp(1_800_000_000);
        ep = new W6B2EpMock();
        tok = new W6B2TokMock();
        safe = new W6B2SafeMock();
        sendLib = address(new W6B2LibMock());
        recvLib = address(new W6B2LibMock());
        bridge = new ImdBridge(ILayerZeroEndpointV2(address(ep)), IMintableBurnable(address(tok)), address(safe), address(0x7EA));
        tok.setBridge(address(bridge)); // SET_BRIDGE applied
    }

    function _safe(bytes memory call_) internal {
        bytes[] memory c = new bytes[](1);
        c[0] = call_;
        safe.batch(address(bridge), c);
    }

    function _govern(bytes memory payload) internal {
        _safe(abi.encodeWithSignature("propose(bytes)", payload));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        bridge.applyPending(); // anyone
    }

    function _uln(uint64 conf) internal pure returns (bytes memory) {
        address[] memory d = new address[](3);
        (d[0], d[1], d[2]) = (address(1), address(2), address(3));
        return abi.encode(UlnConfig(conf, 3, 255, 0, d, new address[](0)));
    }

    /// @dev The launch BATCH of a path at the launch numbers (50,000 per 4 days each way), NOT paused first.
    function _launch(uint32 eid_, bytes32 peer) internal view returns (bytes memory) {
        bytes[] memory items = new bytes[](5);
        items[0] = abi.encode(uint8(1), eid_, peer, 50_000e18, 4 days, 50_000e18, 4 days, bytes(""));
        items[1] = abi.encode(uint8(3), eid_, sendLib);
        items[2] = abi.encode(uint8(4), eid_, recvLib, uint256(0));
        SetConfigParam[] memory sp = new SetConfigParam[](1);
        sp[0] = SetConfigParam(eid_, 2, _uln(15));
        items[3] = abi.encode(uint8(2), sendLib, sp);
        SetConfigParam[] memory rp = new SetConfigParam[](1);
        rp[0] = SetConfigParam(eid_, 2, _uln(9_000));
        items[4] = abi.encode(uint8(2), recvLib, rp);
        return abi.encode(uint8(6), items);
    }

    function _msg(address to, uint256 amount) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes32(uint256(uint160(to))), uint64(amount / 1e12));
    }

    function _try(uint32 src, bytes32 peer, uint64 n, bytes32 guid, bytes memory m) internal returns (bool ok) {
        (ok,) = address(ep).call(abi.encodeCall(ep.run, (address(bridge), src, peer, n, guid, m)));
    }

    /// Lead 1 (C4): a nonce that was dropped once cannot be dropped again: `hold` is a no-op and RELEASE with hash 0 keeps
    /// the OLD hash, so the documented replay response lands as nothing and the second replay runs.
    function test_J2_secondReplayAtADroppedNonceIsDropped() public {
        _govern(_launch(A, PEER_A));
        _govern(_launch(B, PEER_B));
        _safe(abi.encodeWithSignature("pause(uint32)", A));
        // two honest path-B packets in flight (their guid and message), the second still waiting at B's nonce 3
        (bytes32 g1, bytes memory m1) = (keccak256("honest B #2"), _msg(address(0xCAFE), 20_000e18));
        (bytes32 g2, bytes memory m2) = (keccak256("honest B #3"), _msg(address(0xCAFE), 30_000e18));
        // the compromised DVNs replay the first on path A at nonce 7: the Safe holds it and drops it (RELEASE, hash 0)
        ep.verify(address(bridge), A, PEER_A, 7, g1, m1);
        _safe(abi.encodeWithSignature("hold(uint32,uint64)", A, uint64(7)));
        _govern(abi.encode(uint8(12), A, PEER_A, uint64(7), bytes32(0)));
        // they replay the second honest packet over the same nonce; its honest twin waits on path B
        ep.verify(address(bridge), A, PEER_A, 7, g2, m2);
        ep.verify(address(bridge), B, PEER_B, 3, g2, m2);
        // the documented response again: hold the nonce, RELEASE it with hash 0 (accepted, applied, HoldReleased emitted)
        _safe(abi.encodeWithSignature("hold(uint32,uint64)", A, uint64(7)));
        _govern(abi.encode(uint8(12), A, PEER_A, uint64(7), bytes32(0)));
        // the sweep is "done": reopen
        _govern(abi.encode(uint8(5), A));
        assertFalse(_try(A, PEER_A, 7, g2, m2), "the replay stored at the dropped nonce ran after hold + RELEASE 0");
        assertEq(bridge.queued(), 0, "a forged claim was queued");
        // the nonce-scoped act left the honest twin alone: it runs at its own path and nonce
        assertTrue(_try(B, PEER_B, 3, g2, m2), "the honest twin at path B still runs");
    }
}