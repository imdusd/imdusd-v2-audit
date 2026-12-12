// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LedgerCommon} from "../../src/common/LedgerCommon.sol";
import {ParametersCommon} from "../../src/common/ParametersCommon.sol";
import {LzPaths} from "../../script/LzPaths.sol";

import {TwoChains} from "../utils/TwoChains.sol";
import {ImdBridge} from "../../src/bridge/ImdBridge.sol";
import {Governed} from "../../src/Governed.sol";
import {Ledger} from "../../src/Ledger.sol";
import {LedgerBase} from "../../src/LedgerBase.sol";
import {ParametersBase} from "../../src/ParametersBase.sol";
import {Parameters} from "../../src/Parameters.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {MessagingFee, Origin} from "layerzero-v2/protocol/interfaces/ILayerZeroEndpointV2.sol";
import {SetConfigParam} from "layerzero-v2/protocol/interfaces/IMessageLibManager.sol";
import {SendParam, OFTReceipt} from "layerzero-v2/oft/interfaces/IOFT.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {_pid} from "../utils/Pid.sol";
import {Gov} from "../utils/Gov.sol";
import {Timelock} from "../../src/gov/Timelock.sol";

/// @notice The OFT path and the chain line on two offline chains built by the real deploy script.
contract BridgeTest is TwoChains {
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        _setUpChains();
        weth.mint(alice, 1000e18);
        other.mint(alice, 1_000_000e18);
        vm.startPrank(alice);
        weth.approve(address(rh.ledger), type(uint256).max);
        weth.approve(address(home.ledger), type(uint256).max);
        other.approve(address(rh.ledger), type(uint256).max);
        vm.stopPrank();
        vm.deal(alice, 10 ether);
    }

    function _borrow(Ledger l, bytes32 ilk, uint256 coll, uint256 debt) internal {
        vm.prank(alice);
        l.open(ilk, 0, Adjust(int256(coll), int256(debt), 0.05e18, 0, 0, false, type(uint256).max, address(0)));
    }

    function _param(uint32 dst, address to, uint256 amount) internal pure returns (SendParam memory) {
        return SendParam(dst, bytes32(uint256(uint160(to))), amount, 0, "", "", "");
    }

    function _send(ImdBridge b, uint32 dst, address to, uint256 amount) internal returns (uint256 sent) {
        SendParam memory p = _param(dst, to, amount);
        MessagingFee memory fee = b.quoteSend(p, false);
        vm.prank(alice);
        (, OFTReceipt memory r) = b.send{value: fee.nativeFee}(p, fee, alice);
        sent = r.amountSentLD;
    }

    // ------------------------------------------------------------ authority and wiring

    function test_noOwnerAndOnlyTheTimelockMakesItAMinter() public {
        (bool ok,) = address(rh.bridge).staticcall(abi.encodeWithSignature("owner()"));
        assertFalse(ok, "no owner()");
        assertEq(rh.bridge.governor(), safe);
        assertEq(rh.usd.bridge(), address(0), "deployed, not yet a minter");
        _open();
        assertEq(rh.usd.bridge(), address(rh.bridge));
        assertEq(rh.bridge.peers(HOME_EID), _peer(home.bridge));
        // the minter is set once: a second SET_BRIDGE is refused at propose (audit wave 1), and ImdUSD itself refuses one
        vm.prank(safe);
        vm.expectRevert(ParametersCommon.BadConfig.selector);
        Gov.tlOf(address(rh.params)).queue(address(rh.params), abi.encode(uint8(4), address(rh.bridge)));
        vm.prank(address(rh.params));
        vm.expectRevert(ImdUSD.AlreadySet.selector);
        rh.usd.setBridge(address(rh.bridge));
    }

    function test_pathBoundsAndBatch() public {
        vm.startPrank(safe);
        vm.expectRevert(ImdBridge.OutOfBounds.selector);
        Gov.tlOf(address(rh.bridge)).queue(address(rh.bridge), _path(HOME_EID, _peer(home.bridge), 250_000_001e18, 1)); // MAX_LIMIT 250,000,000
        vm.expectRevert(ImdBridge.OutOfBounds.selector);
        Gov.tlOf(address(rh.bridge)).queue(address(rh.bridge), abi.encode(uint8(1), HOME_EID, _peer(home.bridge), 1e18, uint256(30 minutes), 1e18, uint256(1 days), bytes("")));
        vm.expectRevert(ImdBridge.BadPayload.selector);
        Gov.tlOf(address(rh.bridge)).queue(address(rh.bridge), _path(RH_EID, _peer(home.bridge), 1e18, 1e18)); // own eid
        vm.expectRevert(ImdBridge.BadPayload.selector);
        Gov.tlOf(address(rh.bridge)).queue(address(rh.bridge), _path(HOME_EID, bytes32(0), 1e18, 1e18));
        bytes[] memory nested = new bytes[](1);
        nested[0] = abi.encode(uint8(6), new bytes[](0));
        vm.expectRevert(ImdBridge.BadPayload.selector);
        Gov.tlOf(address(rh.bridge)).queue(address(rh.bridge), abi.encode(uint8(6), nested));
        // a path alone (no pinned, configured libraries) is refused (audit wave 4)
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.Unconfigured.selector, HOME_EID));
        Gov.tlOf(address(rh.bridge)).queue(address(rh.bridge), _path(HOME_EID, _peer(home.bridge), OUT_LIMIT, IN_LIMIT));
        // a batch: the path, both pins and the DVN configs in one 48h window
        Gov.tlOf(address(rh.bridge)).queue(address(rh.bridge), _openBatch(_path(HOME_EID, _peer(home.bridge), OUT_LIMIT, IN_LIMIT), HOME_EID, rhSendLib, rhRecvLib));
        vm.stopPrank();
        vm.expectRevert(abi.encodeWithSelector(Timelock.TooEarly.selector, vm.getBlockTimestamp() + 48 hours));
        Gov.exec(address(rh.bridge));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(rh.bridge));
        assertEq(rh.bridge.peers(HOME_EID), _peer(home.bridge));
        assertEq(rhEp.configCalls(address(rh.bridge)), 2, "DVN config only through the timelock, by the OApp itself");
        assertEq(rh.bridge.availableOut(HOME_EID), OUT_LIMIT);
    }

    // ------------------------------------------------------------ round trip + supply

    function test_roundTripKeepsEverySupplyEquation() public {
        _open();
        _borrow(rh.ledger, ETH, 10e18, 5_000e18);
        _assertChainSupply(rh);
        uint256 sent = _send(rh.bridge, HOME_EID, bob, 2_000e18 + 123); // dust below 1e-6 stays home
        assertEq(sent, 2_000e18);
        assertEq(rh.usd.balanceOf(alice), 3_000e18, "only whole 1e-6 units are burned");
        _assertChainSupply(rh);
        _assertChainSupply(home);
        _assertGlobalSupply(); // 2,000 in flight (under the 10,000 instant cap)
        assertEq(_inFlight(rhEp), 2_000e18);
        assertTrue(rhEp.deliver(0));
        assertEq(home.usd.balanceOf(bob), 2_000e18);
        _assertChainSupply(home);
        _assertGlobalSupply();
        // and back
        vm.prank(bob);
        home.usd.transfer(alice, 2_000e18);
        _send(home.bridge, RH_EID, alice, 2_000e18);
        assertTrue(homeEp.deliver(0));
        assertEq(rh.usd.balanceOf(alice), 5_000e18);
        _assertChainSupply(rh);
        _assertChainSupply(home);
        _assertGlobalSupply();
        assertEq(home.usd.totalSupply(), 0);
        // repay on rh with the returned imdUSD (+ the upfront fee's worth, F1, from the Treasury that received it)
        uint256 owed = rh.ledger.debtOf(_pid(ETH, alice));
        vm.prank(address(rh.treasury));
        rh.usd.transfer(alice, owed - 5_000e18);
        vm.prank(alice);
        rh.ledger.open(ETH, 0, Adjust(0, -int256(owed), 0, 0, 0, false, type(uint256).max, address(0)));
        _assertChainSupply(rh);
    }

    /// A transfer above the instant cap is received and queued, not minted: in flight for the global
    /// equation, outside the per-chain one, until anyone claims it after DELAY (then received, minted, both hold).
    function test_queuedTransferKeepsEverySupplyEquation() public {
        _open();
        // the launch instant cap (10,000 since 2026-11-30) equals this harness's 10,000/day outbound limit from rh, so no
        // single send could pass it: the Safe tightens home's instant cap from rh first (instant), then a send above it queues
        uint256 cap = 2_500e18;
        vm.prank(safe);
        home.bridge.tighten(RH_EID, cap, 0, type(uint256).max, 0);
        uint256 amount = cap + 1_000e18;
        _borrow(rh.ledger, ETH, 20e18, amount + 1_000e18);
        _send(rh.bridge, HOME_EID, bob, amount);
        assertTrue(rhEp.deliver(0));
        assertEq(home.usd.balanceOf(bob), 0, "queued, not minted");
        assertEq(home.bridge.queued(), amount);
        assertEq(home.bridge.received(), 0);
        _assertChainSupply(home);
        _assertChainSupply(rh);
        _assertGlobalSupply();
        _claimAfterDelay(rhEp, 0, home.bridge);
        assertEq(home.usd.balanceOf(bob), amount);
        assertEq(home.bridge.queued(), 0);
        assertEq(home.bridge.received(), amount);
        _assertChainSupply(home);
        _assertGlobalSupply();
    }

    function test_outboundLimitAndDecay() public {
        _open();
        _borrow(rh.ledger, ETH, 100e18, 25_000e18);
        _send(rh.bridge, HOME_EID, bob, 8_000e18);
        SendParam memory p = _param(HOME_EID, bob, 3_000e18);
        MessagingFee memory fee = rh.bridge.quoteSend(p, false);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.RateLimited.selector, HOME_EID, 3_000e18, 2_000e18));
        rh.bridge.send{value: fee.nativeFee}(p, fee, alice);
        vm.warp(vm.getBlockTimestamp() + 12 hours); // half the window: 5,000 decays
        assertEq(rh.bridge.availableOut(HOME_EID), 7_000e18);
        _send(rh.bridge, HOME_EID, bob, 7_000e18);
        assertEq(rh.bridge.availableOut(HOME_EID), 0);
    }

    function test_inboundLimitLeavesMessageInFlightUntilRoom() public {
        _open();
        // lower rh's inbound limit from home to 1,000/day to exercise it (home's outbound stays 50k); lowering an inbound
        // limit needs a paused path (audit wave 4), reopened by its own proposal
        vm.prank(safe);
        rh.bridge.pause(HOME_EID);
        vm.prank(safe);
        Gov.tlOf(address(rh.bridge)).queue(address(rh.bridge), _path(HOME_EID, _peer(home.bridge), OUT_LIMIT, 1_000e18));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(rh.bridge));
        vm.prank(safe);
        Gov.tlOf(address(rh.bridge)).queue(address(rh.bridge), abi.encode(uint8(5), HOME_EID));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(rh.bridge));
        vm.warp(vm.getBlockTimestamp() + 1 days); // audit wave 5: a reopened path's instant allowance refills over a day
        deal(address(home.usd), alice, 2_000e18, true); // test-only supply on home (no supply equation asserted here)
        _send(home.bridge, RH_EID, alice, 800e18);
        _send(home.bridge, RH_EID, alice, 800e18);
        assertTrue(homeEp.deliver(0));
        assertFalse(homeEp.deliver(1), "over rh's inbound limit: refused, kept in flight");
        assertEq(_inFlight(homeEp), 800e18);
        vm.warp(vm.getBlockTimestamp() + 12 hours); // 200 + 500 room: still short
        assertFalse(homeEp.deliver(1));
        vm.warp(vm.getBlockTimestamp() + 6 hours); // 200 + 750
        assertTrue(homeEp.deliver(1), "retried once the window has room");
        assertEq(rh.usd.balanceOf(alice), 1_600e18);
        assertEq(_inFlight(homeEp), 0);
    }

    /// @dev A message larger than the receiving side's whole inbound limit can never land until the Safe raises the limit:
    /// that is why each side's OUTBOUND limit mirrors the other side's INBOUND (LzPaths.setPath).
    function test_mirroredLimitsRefuseAnUndeliverableSend() public {
        _open();
        deal(address(home.usd), alice, 60_000e18, true);
        SendParam memory p = _param(RH_EID, alice, 50_000e18 + 1e18);
        MessagingFee memory fee = home.bridge.quoteSend(p, false);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.RateLimited.selector, RH_EID, 50_001e18, 50_000e18));
        home.bridge.send{value: fee.nativeFee}(p, fee, alice);
    }

    function test_pauseIsFastUnpauseIsSlow() public {
        _open();
        _borrow(rh.ledger, ETH, 10e18, 5_000e18);
        vm.prank(alice);
        vm.expectRevert(Governed.NotGovernor.selector);
        rh.bridge.pause(HOME_EID);
        vm.prank(safe);
        rh.bridge.pause(HOME_EID);
        SendParam memory p = _param(HOME_EID, bob, 1_000e18);
        MessagingFee memory fee = rh.bridge.quoteSend(p, false);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.PathPaused.selector, HOME_EID));
        rh.bridge.send{value: fee.nativeFee}(p, fee, alice);
        // inbound waits too
        deal(address(home.usd), alice, 1_000e18, true);
        _send(home.bridge, RH_EID, alice, 1_000e18);
        assertFalse(homeEp.deliver(0));
        vm.prank(safe);
        Gov.tlOf(address(rh.bridge)).queue(address(rh.bridge), abi.encode(uint8(5), HOME_EID));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(rh.bridge));
        // audit wave 5: a reopened path's instant allowance starts empty, so what runs at the reopening queues for D
        assertTrue(homeEp.deliver(0));
        assertEq(rh.usd.balanceOf(alice), 5_000e18);
        assertEq(rh.bridge.queued(), 1_000e18);
        _claimAfterDelay(homeEp, 0, rh.bridge);
        assertEq(rh.usd.balanceOf(alice), 6_000e18);
    }

    function test_onlyEndpointAndPeer() public {
        _open();
        Origin memory o = Origin(HOME_EID, _peer(home.bridge), 1);
        bytes memory m = abi.encodePacked(bytes32(uint256(uint160(alice))), uint64(1e6));
        vm.expectRevert(ImdBridge.OnlyEndpoint.selector);
        rh.bridge.lzReceive(o, bytes32(0), m, address(0), "");
        o.sender = bytes32(uint256(uint160(alice)));
        vm.prank(address(rhEp));
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.OnlyPeer.selector, HOME_EID, o.sender));
        rh.bridge.lzReceive(o, bytes32(0), m, address(0), "");
        assertFalse(rh.bridge.allowInitializePath(o));
    }

    function test_composeAndLzTokenRefused() public {
        _open();
        _borrow(rh.ledger, ETH, 10e18, 5_000e18);
        SendParam memory p = _param(HOME_EID, bob, 1_000e18);
        p.composeMsg = hex"01";
        vm.expectRevert(ImdBridge.ComposeUnsupported.selector);
        rh.bridge.quoteSend(p, false);
        vm.expectRevert(ImdBridge.LzTokenUnsupported.selector);
        rh.bridge.quoteSend(_param(HOME_EID, bob, 1e18), true);
    }

    function test_beforeSetBridgeNothingMints() public {
        // a path opened without the minter: a delivery cannot mint, so it stays in flight
        vm.startPrank(safe);
        Gov.tlOf(address(rh.bridge)).queue(address(rh.bridge), _openBatch(_path(HOME_EID, _peer(home.bridge), OUT_LIMIT, IN_LIMIT), HOME_EID, rhSendLib, rhRecvLib));
        Gov.tlOf(address(home.bridge)).queue(address(home.bridge), _openBatch(_path(RH_EID, _peer(rh.bridge), IN_LIMIT, OUT_LIMIT), RH_EID, homeSendLib, homeRecvLib));
        Gov.tlOf(address(home.params)).queue(address(home.params), abi.encode(uint8(4), address(home.bridge)));
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(rh.bridge));
        Gov.exec(address(home.bridge));
        Gov.exec(address(home.params));
        deal(address(home.usd), alice, 1_000e18, true);
        _send(home.bridge, RH_EID, alice, 1_000e18);
        // a review before wave 5b: before SET_BRIDGE the path's instant allowance has not started, so the delivery QUEUES (visible, waits
        // D) instead of reverting in the mint; its claim cannot mint until SET_BRIDGE
        assertTrue(homeEp.deliver(0), "queued");
        assertEq(rh.bridge.queued(), 1_000e18);
        assertEq(rh.usd.balanceOf(alice), 0);
        _warp(LzPaths.CLAIM_DELAY);
        bytes32 k = _claimKey(homeEp, 0);
        vm.expectRevert();
        rh.bridge.claim(HOME_EID, k);
    }

    // ------------------------------------------------------------ chain line

    function test_chainLineCapsTheSumOfTypes() public {
        assertTrue(rh.params.chainCapped());
        assertEq(rh.params.chainLine(), CHAIN_LINE);
        assertFalse(home.params.chainCapped(), "mainnet-shaped: uncapped");
        _borrow(rh.ledger, ETH, 100e18, 20_000e18);
        vm.prank(alice);
        vm.expectRevert(LedgerCommon.ChainLineExceeded.selector);
        rh.ledger.open(OTHER, 0, Adjust(100_000e18, 10_001e18, 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        _borrow(rh.ledger, OTHER, 100_000e18, 9_900e18); // + both upfront fees stays under the 30k chain line
        // a type line alone would have allowed it on the uncapped chain
        _borrow(home.ledger, ETH, 100e18, 30_000e18);
        // repaying is never blocked; the room comes back
        vm.prank(alice);
        rh.ledger.open(ETH, 0, Adjust(0, -5_000e18, 0, 0, 0, false, type(uint256).max, address(0)));
        _borrow(rh.ledger, OTHER, 0, 4_000e18);
    }

    function test_chainLineGovernance() public {
        vm.startPrank(safe);
        vm.expectRevert(ParametersCommon.OutOfBounds.selector);
        Gov.tlOf(address(rh.params)).queue(address(rh.params), abi.encode(uint8(11), uint256(50_000_001e18)));
        vm.expectRevert(ParametersCommon.OutOfBounds.selector);
        Gov.tlOf(address(home.params)).queue(address(home.params), abi.encode(uint8(11), uint256(1e18))); // never capped: cannot be capped later either
        Gov.tlOf(address(rh.params)).queue(address(rh.params), abi.encode(uint8(11), uint256(60_000e18)));
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(rh.params));
        assertEq(rh.params.chainLine(), 60_000e18);
        vm.prank(deployer);
        vm.expectRevert(ParametersCommon.Sealed.selector);
        rh.params.setGenesisChainLine(1);
    }

    // ------------------------------------------------------------ per-destination fee

    function _setFee(ImdBridge b, uint32 eid, uint256 bps) internal {
        vm.prank(safe);
        Gov.tlOf(address(b)).queue(address(b), abi.encode(uint8(7), eid, bps));
        _warp(48 hours);
        Gov.exec(address(b));
    }

    function test_feeStartsAtZeroBoundedAndTimelocked() public {
        assertEq(rh.bridge.feeBps(HOME_EID), 0);
        assertEq(rh.bridge.treasury(), address(rh.treasury));
        vm.startPrank(safe);
        vm.expectRevert(ImdBridge.OutOfBounds.selector);
        Gov.tlOf(address(rh.bridge)).queue(address(rh.bridge), abi.encode(uint8(7), HOME_EID, uint256(26)));
        vm.expectRevert(ImdBridge.BadPayload.selector);
        Gov.tlOf(address(rh.bridge)).queue(address(rh.bridge), abi.encode(uint8(7), RH_EID, uint256(10))); // own eid
        vm.stopPrank();
        vm.prank(alice);
        vm.expectRevert();
        Gov.tlOf(address(rh.bridge)).queue(address(rh.bridge), abi.encode(uint8(7), HOME_EID, uint256(10)));
        vm.prank(safe);
        Gov.tlOf(address(rh.bridge)).queue(address(rh.bridge), abi.encode(uint8(7), HOME_EID, uint256(25)));
        vm.expectRevert(abi.encodeWithSelector(Timelock.TooEarly.selector, vm.getBlockTimestamp() + 48 hours));
        Gov.exec(address(rh.bridge));
        _warp(48 hours);
        Gov.exec(address(rh.bridge));
        assertEq(rh.bridge.feeBps(HOME_EID), 25);
        assertEq(rh.bridge.feeBps(uint32(30184)), 0, "per destination");
    }

    function test_feeMintedToTreasuryAndSupplyHolds() public {
        _open();
        _setFee(rh.bridge, HOME_EID, 25);
        _borrow(rh.ledger, ETH, 10e18, 5_000e18);
        uint256 tre0 = rh.usd.balanceOf(address(rh.treasury)); // the borrow's upfront fee
        SendParam memory p = _param(HOME_EID, bob, 2_000e18 + 123);
        OFTReceipt memory q = rh.bridge.quoteOFT(p);
        assertEq(q.amountSentLD, 2_000e18);
        assertEq(q.amountReceivedLD, 1_995e18);
        // minAmountLD bounds what is DELIVERED
        p.minAmountLD = 2_000e18;
        MessagingFee memory fee = rh.bridge.quoteSend(p, false);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.SlippageExceeded.selector, 1_995e18, 2_000e18));
        rh.bridge.send{value: fee.nativeFee}(p, fee, alice);
        p.minAmountLD = 1_995e18;
        vm.prank(alice);
        (, OFTReceipt memory r) = rh.bridge.send{value: fee.nativeFee}(p, fee, alice);
        assertEq(r.amountSentLD, 2_000e18);
        assertEq(r.amountReceivedLD, 1_995e18);
        assertEq(rh.usd.balanceOf(alice), 3_000e18, "burned the whole amount");
        assertEq(rh.usd.balanceOf(address(rh.treasury)) - tre0, 5e18, "fee minted to the Treasury");
        assertEq(rh.bridge.fees(), 5e18);
        assertEq(rh.bridge.sent(), 1_995e18, "sent counts only what is delivered");
        assertEq(rh.bridge.availableOut(HOME_EID), OUT_LIMIT - 1_995e18, "the limit counts what leaves the chain");
        _assertChainSupply(rh);
        _assertGlobalSupply();
        assertTrue(rhEp.deliver(0));
        assertEq(home.usd.balanceOf(bob), 1_995e18);
        _assertChainSupply(home);
        _assertGlobalSupply();
        // the other direction has no fee until home's Safe sets one
        vm.prank(bob);
        home.usd.transfer(alice, 1_000e18);
        assertEq(_send(home.bridge, RH_EID, alice, 1_000e18), 1_000e18);
        assertTrue(homeEp.deliver(0));
        assertEq(rh.usd.balanceOf(alice), 4_000e18);
        _assertChainSupply(rh);
        _assertChainSupply(home);
        _assertGlobalSupply();
    }

    /// @dev The fee takes the dust its own rounding leaves, so burned == delivered + fee and delivered is whole 1e-6 units.
    function testFuzz_feeSplitIsExact(uint256 amount, uint256 bps) public {
        _open();
        bps = bound(bps, 0, 25);
        amount = bound(amount, 10.03e18, 4_000e18); // delivers >= MIN_AMOUNT (10 imdUSD) after the largest fee (25 bps)
        if (bps != 0) _setFee(rh.bridge, HOME_EID, bps);
        _borrow(rh.ledger, ETH, 10e18, 5_000e18);
        uint256 before = rh.usd.balanceOf(alice);
        uint256 tre0 = rh.usd.balanceOf(address(rh.treasury)); // the borrow's upfront fee
        SendParam memory p = _param(HOME_EID, bob, amount);
        MessagingFee memory fee = rh.bridge.quoteSend(p, false);
        vm.prank(alice);
        (, OFTReceipt memory r) = rh.bridge.send{value: fee.nativeFee}(p, fee, alice);
        assertEq(r.amountSentLD, amount / 1e12 * 1e12);
        assertEq(r.amountReceivedLD % 1e12, 0);
        assertEq(before - rh.usd.balanceOf(alice), r.amountSentLD);
        assertEq(rh.usd.balanceOf(address(rh.treasury)) - tre0, r.amountSentLD - r.amountReceivedLD);
        assertLe(r.amountSentLD - r.amountReceivedLD, r.amountSentLD * bps / 10_000 + 1e12);
        _assertChainSupply(rh);
        _assertGlobalSupply();
    }
}
