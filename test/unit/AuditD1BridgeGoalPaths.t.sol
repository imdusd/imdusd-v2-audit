// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {SetConfigParam} from "layerzero-v2/protocol/interfaces/IMessageLibManager.sol";
import {MessagingParams, MessagingReceipt} from "layerzero-v2/protocol/interfaces/ILayerZeroEndpointV2.sol";
import {ImdBridge, IMintableBurnable} from "../../src/bridge/ImdBridge.sol";
import {ILayerZeroEndpointV2} from "layerzero-v2/protocol/interfaces/ILayerZeroEndpointV2.sol";
import {LzChains, LzPaths} from "../../script/LzPaths.sol";
import {BridgePathCheck} from "../../script/launch/BridgePathCheck.sol";
import {Gov} from "../utils/Gov.sol";

contract GoalPathLib {
    function messageLibType() external pure returns (uint8) {
        return 2;
    }
}

contract GoalPathTok {
    function mint(address, uint256) external pure returns (bool) {
        return true;
    }

    function burn(address, uint256) external pure returns (bool) {
        return true;
    }
}

/// Records every config the bridge writes (proof 0037's RecEp) and serves it back through getConfig, as the endpoint does.
contract GoalPathEp {
    uint32 public eid;
    mapping(address => bool) public isSendLib;
    mapping(address => bool) public isLib;
    mapping(address => mapping(address => mapping(uint32 => mapping(uint32 => bytes)))) internal cfg;

    constructor(uint32 e) {
        eid = e;
    }

    function addLib(address l, bool s) external {
        isLib[l] = true;
        isSendLib[l] = s;
    }

    function setConfig(address oapp, address lib, SetConfigParam[] calldata p) external {
        require(msg.sender == oapp && isLib[lib], "auth/lib");
        for (uint256 i; i < p.length; ++i) {
            cfg[oapp][lib][p[i].eid][p[i].configType] = p[i].config;
        }
    }

    function getConfig(address oapp, address lib, uint32 e, uint32 t) external view returns (bytes memory) {
        return cfg[oapp][lib][e][t];
    }

    function setSendLibrary(address, uint32, address) external {}
    struct Timeout {
        address lib;
        uint256 expiry;
    }

    mapping(address => mapping(uint32 => Timeout)) public receiveLibraryTimeout;
    mapping(address => mapping(uint32 => address)) internal receiveLib;

    /// As EndpointV2: a grace keeps the OLD library valid until block.number + grace; grace 0 clears the timeout.
    function setReceiveLibrary(address oapp, uint32 e, address lib, uint256 grace) external {
        address old = receiveLib[oapp][e];
        receiveLib[oapp][e] = lib;
        if (grace != 0) receiveLibraryTimeout[oapp][e] = Timeout(old == address(0) ? address(0xD0) : old, block.number + grace);
        else delete receiveLibraryTimeout[oapp][e];
    }

    function send(MessagingParams calldata, address) external payable returns (MessagingReceipt memory r) {
        r.nonce = 1;
    }
}

/// Goal audit lzpaths F1 / F2.
/// F1: the house path builder (script/house/DeployConfig.sol RobinhoodConfig.launchBatchMainnet, 20 confirmations from
///     4663, a 1-day window) is DELETED with script/house/DeployMainnetBridge.s.sol; the launch route (LzPaths) is at spec.
/// F2: file B2's check (BridgePathCheck, from BridgeBatch._checkPath) compares what the BATCH wrote to LzPaths: it accepts
///     the launch batch and refuses an off-spec one (the proof's 5x limits + 20 confirmations, and each value alone).
contract AuditD1BridgeGoalPathsTest is Test {
    bytes32 constant PEER = bytes32(uint256(0xbeef));

    function checkExt(ImdBridge b, uint256 local, uint256 remote, bytes32 peer) external view {
        BridgePathCheck.check(b, local, remote, peer);
    }

    function _bridge(uint256 localChainId) internal returns (GoalPathEp ep, ImdBridge b) {
        LzChains.Chain memory c = LzChains.byId(localChainId);
        ep = new GoalPathEp(c.eid);
        b = new ImdBridge(ILayerZeroEndpointV2(address(ep)), IMintableBurnable(address(new GoalPathTok())), Gov.tl(address(this)), address(1));
        vm.etch(c.sendUln, address(new GoalPathLib()).code);
        vm.etch(c.receiveUln, address(new GoalPathLib()).code);
        ep.addLib(c.sendUln, true);
        ep.addLib(c.receiveUln, false);
    }

    /// The launch batch for (local, remote), item `k` replaced by `item` (k = 99: none), applied on a paused path.
    function _open(uint256 local, uint256 remote, uint256 k, bytes memory item) internal returns (ImdBridge b) {
        (, b) = _bridge(local);
        bytes[] memory items = LzPaths.batchItems(local, remote, LzPaths.setPath(local, remote, PEER));
        if (k < items.length) items[k] = item;
        b.pause(LzChains.byId(remote).eid);
        Gov.tlOf(address(b)).queue(address(b), abi.encode(uint8(6), items));
        vm.warp(Gov.eta(address(b)));
        Gov.execNotBy(address(0xdead), address(b));
    }

    function test_F1_launchRouteOpens4663AtSpec() public {
        ImdBridge b = _open(LzChains.ETHEREUM, LzChains.ROBINHOOD, 99, "");
        (uint128 il, uint32 iw,,) = b.inbound(LzChains.ROBINHOOD_EID);
        assertEq(uint256(iw), LzPaths.LIMIT_WINDOW, "4-day window");
        assertEq(uint256(il), LzPaths.LIMIT);
        GoalPathEp ep = GoalPathEp(address(b.endpoint()));
        LzPaths.UlnConfig memory u = abi.decode(
            ep.getConfig(address(b), LzChains.ethereum().receiveUln, LzChains.ROBINHOOD_EID, 2), (LzPaths.UlnConfig)
        );
        assertEq(u.confirmations, LzChains.ROBINHOOD_CONFIRMATIONS, "18,000 confirmations from 4663");
    }

    function test_F2_acceptsTheLaunchBatchEverySide() public {
        uint256[3] memory ids = [LzChains.ETHEREUM, LzChains.ROBINHOOD, LzChains.BASE];
        for (uint256 i; i < 3; ++i) {
            for (uint256 j; j < 3; ++j) {
                if ((ids[i] == LzChains.ETHEREUM) == (ids[j] == LzChains.ETHEREUM)) continue;
                ImdBridge b = _open(ids[i], ids[j], 99, "");
                this.checkExt(b, ids[i], ids[j], PEER);
            }
        }
    }

    /// The proof's off-spec path: limits 5x the launch values AND 20 confirmations from 4663.
    function test_F2_refusesTheProofsOffSpecPath() public {
        (GoalPathEp ep, ImdBridge b) = _bridge(LzChains.ETHEREUM);
        ep;
        bytes[] memory items = LzPaths.batchItems(
            LzChains.ETHEREUM, LzChains.ROBINHOOD, LzPaths.setPath(LzChains.ETHEREUM, LzChains.ROBINHOOD, PEER)
        );
        uint32 RH = LzChains.ROBINHOOD_EID;
        items[0] = abi.encode(uint8(1), RH, PEER, 5 * LzPaths.LIMIT, 4 days, 5 * LzPaths.LIMIT, 4 days, LzPaths.enforcedOptions(LzChains.ROBINHOOD));
        SetConfigParam[] memory rp = new SetConfigParam[](1);
        rp[0] = SetConfigParam(RH, 2, abi.encode(LzPaths.UlnConfig(20, 3, 255, 0, LzPaths.sortedDvns(LzChains.ethereum()), new address[](0))));
        items[5] = abi.encode(uint8(2), LzChains.ethereum().receiveUln, rp);
        b.pause(RH);
        Gov.tlOf(address(b)).queue(address(b), abi.encode(uint8(6), items));
        vm.warp(Gov.eta(address(b)));
        Gov.exec(address(b));
        vm.expectRevert(bytes("simulated: limits and windows = LzPaths"));
        this.checkExt(b, LzChains.ETHEREUM, LzChains.ROBINHOOD, PEER);
    }

    function test_F2_refusesEachOffSpecValue() public {
        uint256 E = LzChains.ETHEREUM;
        uint256 R = LzChains.ROBINHOOD;
        uint32 RH = LzChains.ROBINHOOD_EID;
        LzChains.Chain memory e = LzChains.ethereum();
        address[] memory d = LzPaths.sortedDvns(e);
        // 1-day window (the house builder's)
        ImdBridge b = _open(E, R, 0, abi.encode(uint8(1), RH, PEER, LzPaths.LIMIT, 1 days, LzPaths.LIMIT, 1 days, LzPaths.enforcedOptions(R)));
        vm.expectRevert(bytes("simulated: limits and windows = LzPaths"));
        this.checkExt(b, E, R, PEER);
        // 20 confirmations from 4663 on the receive library (the house builder's)
        SetConfigParam[] memory rp = new SetConfigParam[](1);
        rp[0] = SetConfigParam(RH, 2, abi.encode(LzPaths.UlnConfig(20, 3, 255, 0, d, new address[](0))));
        b = _open(E, R, 5, abi.encode(uint8(2), e.receiveUln, rp));
        vm.expectRevert(bytes("simulated: receive ULN config = LzPaths"));
        this.checkExt(b, E, R, PEER);
        // another DVN set on the send library (a floor-passing but wrong set)
        address[] memory d2 = new address[](3);
        (d2[0], d2[1], d2[2]) = (address(0x1001), address(0x1002), address(0x1003));
        SetConfigParam[] memory sp = new SetConfigParam[](2);
        sp[0] = SetConfigParam(RH, 1, abi.encode(LzPaths.ExecutorConfig(LzPaths.MAX_MESSAGE_SIZE, e.executor)));
        sp[1] = SetConfigParam(RH, 2, abi.encode(LzPaths.UlnConfig(e.confirmations, 3, 255, 0, d2, new address[](0))));
        b = _open(E, R, 4, abi.encode(uint8(2), e.sendUln, sp));
        vm.expectRevert(bytes("simulated: send ULN config = LzPaths"));
        this.checkExt(b, E, R, PEER);
        // another executor
        sp[0] = SetConfigParam(RH, 1, abi.encode(LzPaths.ExecutorConfig(LzPaths.MAX_MESSAGE_SIZE, address(0xE0E0))));
        sp[1] = SetConfigParam(RH, 2, abi.encode(LzPaths.UlnConfig(e.confirmations, 3, 255, 0, d, new address[](0))));
        b = _open(E, R, 4, abi.encode(uint8(2), e.sendUln, sp));
        vm.expectRevert(bytes("simulated: executor = LzPaths"));
        this.checkExt(b, E, R, PEER);
        // another delay setting (instant cap halved)
        b = _open(E, R, 1, abi.encode(uint8(15), RH, LzPaths.INSTANT_CAP / 2, LzPaths.CLAIM_DELAY, LzPaths.QUEUE_BREAKER, uint256(0)));
        vm.expectRevert(bytes("simulated: delay settings (instant cap, claim delay, queue breaker)"));
        this.checkExt(b, E, R, PEER);
        // a claim cutoff left by the SET_DELAY item (a review)
        b = _open(E, R, 1, abi.encode(uint8(15), RH, LzPaths.INSTANT_CAP, LzPaths.CLAIM_DELAY, LzPaths.QUEUE_BREAKER, uint256(1)));
        vm.expectRevert(bytes("simulated: no claim cutoff"));
        this.checkExt(b, E, R, PEER);
        // a receive-library grace standing at the endpoint (a review; a first BATCH cannot propose one, Unconfigured,
        // so it is set on the endpoint directly: a re-pin with grace, or a hand-edited batch on a configured path)
        b = _open(E, R, 99, "");
        GoalPathEp(address(b.endpoint())).setReceiveLibrary(address(b), RH, e.receiveUln, 100);
        vm.expectRevert(bytes("simulated: no receive-library grace"));
        this.checkExt(b, E, R, PEER);
        // the wrong peer
        b = _open(E, R, 99, "");
        vm.expectRevert(bytes("simulated: peer"));
        this.checkExt(b, E, R, bytes32(uint256(0xdead)));
    }
}
