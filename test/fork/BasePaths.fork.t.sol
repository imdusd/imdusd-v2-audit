// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ForkGuard} from "../utils/ForkGuard.sol";

import {Test, console2, Vm} from "forge-std/Test.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {ImdBridge, IMintableBurnable} from "../../src/bridge/ImdBridge.sol";
import {ILayerZeroEndpointV2, MessagingFee, Origin} from "layerzero-v2/protocol/interfaces/ILayerZeroEndpointV2.sol";
import {SendParam} from "layerzero-v2/oft/interfaces/IOFT.sol";
import {LzChains, LzPaths} from "../../script/LzPaths.sol";
import {DeployTypes, BaseConfig, BetaConfig, MainnetConfig} from "../../script/DeployConfig.sol";
import {Deploy} from "../../script/Deploy.s.sol";
import {BaseFork} from "./Base.t.sol";
import {ForkSetter, IEndpointFull, IReceiveUln302, Uln} from "./AuditW4BridgeEndpoint.t.sol";
import {Gov} from "../utils/Gov.sol";

/// @notice One chain's ImdBridge on that chain's REAL EndpointV2 / ReceiveUln302 with a REAL ImdUSD, opened with the real launch
/// payloads of LzPaths. The DVNs are LzChains' own (the packet is signed as them); the far bridges are addresses.
abstract contract RealPaths is Test {
    address safe = makeAddr("safe");
    address alice = makeAddr("alice");
    ImdUSD usd;
    ImdBridge bridge;
    ForkSetter fs;
    LzChains.Chain local;

    function _make(uint256 chainId, uint256 preSupply) internal {
        local = LzChains.byId(chainId);
        fs = new ForkSetter(safe, makeAddr("treasury"));
        usd = new ImdUSD(address(this), 0, local.endpoint);
        usd.wire(address(fs), address(fs), address(fs));
        bridge = new ImdBridge(ILayerZeroEndpointV2(local.endpoint), IMintableBurnable(address(usd)), Gov.tl(safe), makeAddr("treasury"));
        if (preSupply != 0) fs.mint(usd, makeAddr("holder"), preSupply);
        fs.setBridge(usd, address(bridge)); // ImdUSD.checkBridge against the real endpoint
    }

    function _peer(uint256 remote) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(0xB0B00000) + remote));
    }

    function _openPath(uint256 remote) internal {
        vm.prank(safe);
        Gov.tlOf(address(bridge)).queue(address(bridge), LzPaths.launchBatch(local.chainId, remote, _peer(remote)));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(bridge));
    }

    struct Pkt {
        uint256 remote;
        uint64 nonce;
        bytes32 guid;
        bytes message;
        bytes header;
    }

    function _pkt(uint256 remote, uint64 nonce, address to, uint256 amount) internal view returns (Pkt memory p) {
        uint32 eid = LzChains.byId(remote).eid;
        p.remote = remote;
        p.nonce = nonce;
        p.guid = keccak256(abi.encodePacked(nonce, eid, _peer(remote), local.eid, bytes32(uint256(uint160(address(bridge))))));
        p.message = abi.encodePacked(bytes32(uint256(uint160(to))), uint64(amount / 1e12));
        p.header = abi.encodePacked(uint8(1), nonce, eid, _peer(remote), local.eid, bytes32(uint256(uint160(address(bridge)))));
    }

    /// @dev The three configured DVNs sign with `conf` confirmations; true if the packet commits.
    function _verify(Pkt memory p, uint64 conf) internal returns (bool ok) {
        address[] memory d = LzPaths.sortedDvns(local);
        bytes32 h = keccak256(abi.encodePacked(p.guid, p.message));
        IReceiveUln302 uln = IReceiveUln302(local.receiveUln);
        for (uint256 i; i < 3; ++i) {
            vm.prank(d[i]);
            uln.verify(p.header, h, conf);
        }
        try uln.commitVerification(p.header, h) {
            ok = true;
        } catch {}
    }

    function _exec(Pkt memory p) internal returns (bool ok, uint256 gasUsed) {
        Origin memory o = Origin(LzChains.byId(p.remote).eid, _peer(p.remote), p.nonce);
        uint256 g = gasleft();
        try IEndpointFull(local.endpoint).lzReceive(o, address(bridge), p.guid, p.message, "") {
            ok = true;
        } catch {}
        gasUsed = g - gasleft();
    }

    /// @dev The config the REAL library holds for this OApp and remote: exactly LzPaths', on both sides.
    function _checkUln(uint256 remote) internal view {
        LzChains.Chain memory r = LzChains.byId(remote);
        Uln memory u = IReceiveUln302(local.receiveUln).getUlnConfig(address(bridge), r.eid);
        assertEq(u.confirmations, r.confirmations, "receive confirmations");
        assertEq(u.requiredDVNCount, 3);
        assertEq(u.optionalDVNCount, 0, "NIL reads back as none");
        address[] memory d = LzPaths.sortedDvns(local);
        for (uint256 i; i < 3; ++i) assertEq(u.requiredDVNs[i], d[i]);
        u = IReceiveUln302(local.sendUln).getUlnConfig(address(bridge), r.eid);
        assertEq(u.confirmations, local.confirmations, "send confirmations");
        for (uint256 i; i < 3; ++i) assertEq(u.requiredDVNs[i], d[i]);
        (address lib, bool isDefault) = IEndpointFull(local.endpoint).getReceiveLibrary(address(bridge), r.eid);
        assertTrue(lib == local.receiveUln && !isDefault, "pinned");
    }

    /// @dev Gas of the worst receive paths, at the endpoint (what the executor's option pays for).
    function _gas(uint256 remote) internal returns (uint256 worst) {
        uint256 snap = vm.snapshotState();
        // first message on the path, first mint of the token
        _make(local.chainId, 0);
        _openPath(remote);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        worst = _one(remote, 1, "first message, token's first mint");
        // steady
        _make(local.chainId, 1_000_000e18);
        _openPath(remote);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _one(remote, 1, "(first)");
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        uint256 x = _one(remote, 2, "steady path, new holder");
        if (x > worst) worst = x;
        // the launch order: path open before SET_BRIDGE, the first message starts the meter and queues
        fs = new ForkSetter(safe, makeAddr("treasury"));
        usd = new ImdUSD(address(this), 0, local.endpoint);
        usd.wire(address(fs), address(fs), address(fs));
        bridge = new ImdBridge(ILayerZeroEndpointV2(local.endpoint), IMintableBurnable(address(usd)), Gov.tl(safe), makeAddr("treasury"));
        _openPath(remote);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        fs.setBridge(usd, address(bridge));
        x = _one(remote, 1, "first message after SET_BRIDGE (queues)");
        if (x > worst) worst = x;
        vm.revertToState(snap);
    }

    function _one(uint256 remote, uint64 n, string memory what) internal returns (uint256 g) {
        Pkt memory p = _pkt(remote, n, makeAddr(what), 100e18);
        assertTrue(_verify(p, LzChains.byId(remote).confirmations));
        bool ok;
        (ok, g) = _exec(p);
        assertTrue(ok, what);
        console2.log(what, g);
    }
}

/// @notice BASE: its bridge on Base's real EndpointV2, receiving from Ethereum.
contract BasePathForkTest is RealPaths {
    function setUp() public {
        string memory rpc = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(ForkGuard.skipOk());
            return;
        }
        vm.createSelectFork(rpc);
        _make(LzChains.BASE, 0);
    }

    function test_launchBatchLandsOnTheRealEndpoint() public {
        _openPath(LzChains.ETHEREUM);
        _checkUln(LzChains.ETHEREUM);
    }

    function test_confirmationsFromEthereumEnforced() public {
        _openPath(LzChains.ETHEREUM);
        Pkt memory p = _pkt(LzChains.ETHEREUM, 1, alice, 100e18);
        assertFalse(_verify(p, 14), "14 confirmations");
        assertTrue(_verify(p, 15));
    }

    /// lzReceive on Base's REAL EndpointV2 with the REAL ImdUSD: under the enforced 250,000.
    function test_lzReceiveGasUnderTheEnforced() public {
        uint256 worst = _gas(LzChains.ETHEREUM);
        console2.log("worst / enforced", worst, uint256(local.receiveGas));
        assertLt(worst, local.receiveGas);
    }
}

/// @notice ETHEREUM: one bridge with the 4663 AND the Base path live on the real EndpointV2.
contract EthTwoPathsForkTest is RealPaths {
    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(ForkGuard.skipOk());
            return;
        }
        vm.createSelectFork(rpc);
        _make(LzChains.ETHEREUM, 1_000_000e18);
        _openPath(LzChains.ROBINHOOD);
        _openPath(LzChains.BASE);
        vm.warp(vm.getBlockTimestamp() + 1 days);
    }

    function test_bothPathsConfigured() public view {
        _checkUln(LzChains.ROBINHOOD);
        _checkUln(LzChains.BASE);
    }

    /// PROPERTY F's number on the real library: a Base packet with 8,999 confirmations does not commit, with 9,000 it does;
    /// LayerZero's default for Base (10) and the code floor (20) do not.
    function test_baseConfirmationsEnforced() public {
        Pkt memory p = _pkt(LzChains.BASE, 1, alice, 100e18);
        assertFalse(_verify(p, 10));
        assertFalse(_verify(p, 20));
        assertFalse(_verify(p, LzChains.BASE_CONFIRMATIONS - 1));
        assertTrue(_verify(p, LzChains.BASE_CONFIRMATIONS));
    }

    /// PROPERTY F for 4663 (measured 2026-11-29) on Ethereum's real ReceiveUln302: a 4663 packet signed at
    /// 17,999 confirmations does not commit, at 18,000 it does; the old 20 (the code floor, 2.2 s of soft confirmations there)
    /// and the IMD OFT's 5 do not.
    function test_robinhoodConfirmationsEnforced() public {
        Pkt memory q = _pkt(LzChains.ROBINHOOD, 1, alice, 100e18);
        assertFalse(_verify(q, 5));
        assertFalse(_verify(q, 20));
        assertFalse(_verify(q, LzChains.ROBINHOOD_CONFIRMATIONS - 1));
        assertTrue(_verify(q, LzChains.ROBINHOOD_CONFIRMATIONS));
    }

    /// Nonce 1 on each path, the same amount and receiver: two channels, two mints; an incident on Base leaves 4663 alone.
    function test_incidentOnOnePathTheOtherCarriesOn() public {
        Pkt memory a = _pkt(LzChains.ROBINHOOD, 1, alice, 1_000e18);
        Pkt memory b = _pkt(LzChains.BASE, 1, alice, 1_000e18);
        assertTrue(_verify(a, LzChains.ROBINHOOD_CONFIRMATIONS) && _verify(b, LzChains.BASE_CONFIRMATIONS));
        (bool ok,) = _exec(a);
        assertTrue(ok);
        (ok,) = _exec(b);
        assertTrue(ok);
        assertEq(usd.balanceOf(alice), 2_000e18);
        // Base forges a stream: verified packets wait while the Safe pauses, tightens and voids there
        Pkt memory f = _pkt(LzChains.BASE, 2, makeAddr("thief"), 4_000e18);
        assertTrue(_verify(f, LzChains.BASE_CONFIRMATIONS));
        vm.startPrank(safe);
        bridge.pause(LzChains.BASE_EID);
        bridge.tighten(LzChains.BASE_EID, 0, 0, 0, uint40(block.timestamp));
        bridge.voidPayload(keccak256(abi.encodePacked(f.guid, f.message)));
        vm.stopPrank();
        (ok,) = _exec(f);
        assertFalse(ok);
        for (uint64 n = 2; n < 6; ++n) {
            Pkt memory h = _pkt(LzChains.ROBINHOOD, n, alice, 300e18); // within 4663's own instant cap (10,000 a day)
            assertTrue(_verify(h, LzChains.ROBINHOOD_CONFIRMATIONS));
            (ok,) = _exec(h);
            assertTrue(ok, "4663 stopped");
        }
        assertEq(usd.balanceOf(alice), 3_200e18);
        assertEq(usd.balanceOf(makeAddr("thief")), 0);
        // sends: to 4663 yes, to Base no
        fs.mint(usd, alice, 1_000e18);
        vm.deal(alice, 1 ether);
        SendParam memory p = SendParam(LzChains.ROBINHOOD_EID, bytes32(uint256(uint160(alice))), 500e18, 0, "", "", "");
        MessagingFee memory fee = bridge.quoteSend(p, false);
        vm.prank(alice);
        bridge.send{value: fee.nativeFee}(p, fee, alice);
        p.dstEid = LzChains.BASE_EID;
        fee = bridge.quoteSend(p, false);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.PathPaused.selector, LzChains.BASE_EID));
        bridge.send{value: fee.nativeFee}(p, fee, alice);
    }

    function test_lzReceiveGasUnderTheEnforced() public {
        uint256 worst = _gas(LzChains.BASE);
        console2.log("Ethereum from Base: worst / enforced", worst, uint256(local.receiveGas));
        assertLt(worst, local.receiveGas);
    }
}

/// @notice imdUSD Base -> Ethereum -> Base across two forks (BASE_RPC_URL and MAINNET_RPC_URL): both deployments, each chain's real
/// EndpointV2 quote/send and the packet it emits, verified on the destination's REAL ReceiveUln302 by the configured DVNs at the
/// configured confirmations and executed through the real endpoint.
contract BaseMainnetRoundTripTest is BaseFork {
    bytes32 constant PACKET_SENT = keccak256("PacketSent(bytes,bytes,address)");
    address constant EP = 0x1a44076050125825900e736c501f859c50fE728c; // the same on both chains
    uint256 baseFork;
    uint256 ethFork;
    Deploy.Deployed m;

    function setUp() public {
        baseFork = _forkBase();
        string memory mrpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (!live || bytes(mrpc).length == 0) {
            vm.skip(ForkGuard.skipOk());
            return;
        }
        _deployBase();
        _fresh();
        ethFork = vm.createSelectFork(mrpc);
        vm.pauseGasMetering();
        DeployTypes.Config memory c = BetaConfig.get();
        m = new Deploy().deployAs(c, deployer);
        Gov.register(address(m.timelock));
        m.bridge = new ImdBridge(ILayerZeroEndpointV2(EP), IMintableBurnable(address(m.usd)), Gov.tl(MainnetConfig.GOVERNANCE_SAFE), address(m.treasury));
        vm.resumeGasMetering();
        address mSafe = MainnetConfig.GOVERNANCE_SAFE;
        vm.prank(mSafe);
        Gov.tlOf(address(m.params)).queue(address(m.params), abi.encode(uint8(4), address(m.bridge)));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(m.params));
        bytes memory batch = LzPaths.launchBatch(LzChains.ETHEREUM, LzChains.BASE, _b32(address(d.bridge)));
        vm.prank(mSafe);
        Gov.tlOf(address(m.bridge)).queue(address(m.bridge), batch);
        vm.warp(vm.getBlockTimestamp() + 3 days);
        Gov.exec(address(m.bridge));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.selectFork(baseFork);
        vm.prank(safe);
        Gov.tlOf(address(d.params)).queue(address(d.params), abi.encode(uint8(4), address(d.bridge)));
        _keepAlive(48 hours);
        Gov.exec(address(d.params));
        batch = LzPaths.launchBatch(LzChains.BASE, LzChains.ETHEREUM, _b32(address(m.bridge)));
        vm.prank(safe);
        Gov.tlOf(address(d.bridge)).queue(address(d.bridge), batch);
        _keepAlive(48 hours);
        Gov.exec(address(d.bridge));
        _keepAlive(1 days + 1 minutes);
        deal(BaseConfig.WETH, alice, 100e18);
        vm.deal(alice, 1 ether);
    }

    /// @return header the packet header the ULN verifies, guid, message
    function _sendAndCapture(ImdBridge b, uint32 dst, uint256 amount)
        internal
        returns (bytes memory header, bytes32 guid, bytes memory message, uint64 nonce)
    {
        SendParam memory p = SendParam(dst, _b32(alice), amount, amount, "", "", "");
        MessagingFee memory fee = b.quoteSend(p, false);
        vm.recordLogs();
        vm.prank(alice);
        b.send{value: fee.nativeFee}(p, fee, alice);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes memory payload;
        bytes memory options;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == PACKET_SENT) (payload, options,) = abi.decode(logs[i].data, (bytes, bytes, address));
        }
        require(payload.length > 113, "no PacketSent");
        assertEq(options, LzPaths.enforcedOptions(LzChains.BASE), "the enforced lzReceive gas (the same both ways)");
        header = _slice(payload, 0, 81);
        assembly ("memory-safe") {
            guid := mload(add(payload, 113))
            nonce := shr(192, mload(add(payload, 33)))
        }
        message = _slice(payload, 113, payload.length - 113);
    }

    function _slice(bytes memory p, uint256 from, uint256 n) internal pure returns (bytes memory r) {
        r = new bytes(n);
        for (uint256 i; i < n; ++i) r[i] = p[from + i];
    }

    function _deliver(uint256 dst, uint32 srcEid, address src, address to, bytes memory header, bytes32 guid, bytes memory message, uint64 nonce, uint64 conf)
        internal
    {
        LzChains.Chain memory c = LzChains.byId(dst);
        address[] memory dv = LzPaths.sortedDvns(c);
        bytes32 h = keccak256(abi.encodePacked(guid, message));
        for (uint256 i; i < 3; ++i) {
            vm.prank(dv[i]);
            IReceiveUln302(c.receiveUln).verify(header, h, conf);
        }
        IReceiveUln302(c.receiveUln).commitVerification(header, h);
        IEndpointFull(EP).lzReceive(Origin(srcEid, _b32(src), nonce), to, guid, message, "");
    }

    function test_roundTripThroughBothRealEndpoints() public {
        _open("ETH", BaseConfig.WETH, 10e18, 5_000e18);
        (bytes memory hd, bytes32 g, bytes memory ms, uint64 n) = _sendAndCapture(d.bridge, LzChains.ETHEREUM_EID, 2_000e18);
        assertEq(d.usd.balanceOf(alice), 3_000e18);
        _supplyHolds();
        vm.selectFork(ethFork);
        uint256 s0 = m.usd.totalSupply();
        _deliver(LzChains.ETHEREUM, LzChains.BASE_EID, address(d.bridge), address(m.bridge), hd, g, ms, n, LzChains.BASE_CONFIRMATIONS);
        assertEq(m.usd.balanceOf(alice), 2_000e18);
        vm.deal(alice, 1 ether);
        (hd, g, ms, n) = _sendAndCapture(m.bridge, LzChains.BASE_EID, 2_000e18);
        assertEq(m.usd.totalSupply(), s0);
        vm.selectFork(baseFork);
        _deliver(LzChains.BASE, LzChains.ETHEREUM_EID, address(m.bridge), address(d.bridge), hd, g, ms, n, 15);
        assertEq(d.usd.balanceOf(alice), 5_000e18);
        _supplyHolds();
    }
}
