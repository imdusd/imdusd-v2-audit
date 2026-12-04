// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {TwoChains} from "../utils/TwoChains.sol";
import {ImdBridge} from "../../src/bridge/ImdBridge.sol";
import {Ledger} from "../../src/Ledger.sol";
import {MessagingFee} from "layerzero-v2/protocol/interfaces/ILayerZeroEndpointV2.sol";
import {SendParam, OFTReceipt} from "layerzero-v2/oft/interfaces/IOFT.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";

/// Wave-7 panel 1, judge L4 (carried to the panel-5 pass): a bridge round trip at feeBps 0 lowers the core brake's fee base
/// for 1-2 h. STATED (no code: the smallest fix is configuration, a path fee, a product decision). Pinned on the real
/// ImdBridge + ImdUSD of two chains built by the deploy script: the fall equals the round trip's amount, it costs no bridge
/// fee, it is bounded by the path's outbound room (a larger send is refused), and the base is whole two buckets later.
contract AuditW7JudgeBridgeFeeBaseTest is TwoChains {
    address alice = makeAddr("alice");

    function setUp() public {
        _setUpChains();
        weth.mint(alice, 1000e18);
        vm.prank(alice);
        weth.approve(address(home.ledger), type(uint256).max);
        vm.deal(alice, 10 ether);
    }

    function _p(uint32 dst, uint256 amount) internal view returns (SendParam memory) {
        return SendParam(dst, bytes32(uint256(uint160(alice))), amount, 0, "", "", "");
    }

    function _send(ImdBridge b, uint32 dst, uint256 amount) internal {
        SendParam memory p = _p(dst, amount);
        MessagingFee memory fee = b.quoteSend(p, false);
        vm.prank(alice);
        b.send{value: fee.nativeFee}(p, fee, alice);
    }

    function test_known_1L4_bridgeRoundTripLowersTheFeeBaseUpToTheOutboundRoom() public {
        _open();
        vm.prank(alice);
        home.ledger.open(ETH, 0, Adjust(int256(100e18), int256(60_000e18), 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        _warp(3 hours);
        uint256 supply = home.usd.totalSupply();
        uint256 base = home.usd.feeBase();
        assertEq(base, supply, "setup: the base is the standing supply");
        uint256 held = home.usd.balanceOf(alice);
        uint256 x = 9_000e18; // inside both instant allowances: the round trip takes minutes
        _send(home.bridge, RH_EID, x); // burned on Ethereum
        assertTrue(homeEp.deliver(homeEp.packetCount() - 1));
        _send(rh.bridge, HOME_EID, x); // and back
        assertTrue(rhEp.deliver(rhEp.packetCount() - 1)); // minted on Ethereum at once
        assertEq(home.usd.totalSupply(), supply, "the round trip is whole");
        assertEq(home.usd.balanceOf(alice), held, "at feeBps 0 it costs no bridge fee");
        assertEq(base - home.usd.feeBase(), x, "the stated fall: the round trip's amount");
        // the bound: what the path lets out in its window (50,000 a day here; 50,000 per 4 days at launch)
        uint256 room = home.bridge.availableOut(RH_EID);
        SendParam memory big = _p(RH_EID, room + 1e18);
        MessagingFee memory fee = home.bridge.quoteSend(big, false);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ImdBridge.RateLimited.selector, RH_EID, room + 1e18, room));
        home.bridge.send{value: fee.nativeFee}(big, fee, alice);
        _warp(2 hours + 1);
        assertGe(home.usd.feeBase(), supply, "whole again once the round trip's buckets passed");
    }
}
