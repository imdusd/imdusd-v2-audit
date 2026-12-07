// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {AuditW4BridgeEndpointForkTest} from "./AuditW4BridgeEndpoint.t.sol";

/// @notice Goal audit 2 M08-F1 (bridge-acts-order F1 / BAM-1 / BAE-F1) on the REAL EndpointV2 (mainnet fork, MAINNET_RPC_URL):
/// EndpointV2.skip walks every verified nonce above the lazy one, so on a paused path with a backlog no fixed gas floor bounds
/// it. P3: at every gas limit a stranger's apply of the Safe's matured SKIP either skips the nonce or reverts with the
/// proposal kept; never a silent no-op. Failed on 619ffff at 440,000 gas (k = 220).
contract Goal2BridgeSkipStarveForkTest is AuditW4BridgeEndpointForkTest {
    function test_M08F1_strangerCannotStarveSkipIntoANoOp() public {
        _launch();
        vm.prank(safe);
        bridge.pause(RH);
        uint64 k = 220; // honest packets verified while the path is closed
        for (uint64 n = 1; n <= k; ++n) _verify(_pkt(n, alice, 1_000e18), _dvns(0xC000), 20);
        assertEq(EP.inboundNonce(address(bridge), RH, peer), k);
        vm.prank(safe);
        bridge.propose(abi.encode(uint8(8), RH, peer, k + 1)); // ENDPOINT_SKIP of the next, never-verified nonce
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        uint256 starvedAt;
        uint256 reverted;
        for (uint256 g = 100_000; g <= 3_000_000; g += 20_000) {
            uint256 s = vm.snapshotState();
            vm.prank(attacker);
            (bool ok,) = address(bridge).call{gas: g}(abi.encodeWithSignature("applyPending()"));
            bool skipped = EP.lazyInboundNonce(address(bridge), RH, peer) == k + 1;
            bool slotFree = bridge.pendingEta() == 0;
            vm.revertToState(s);
            if (ok) assertTrue(skipped && slotFree, "a landed apply skipped the nonce");
            else ++reverted;
            if (ok && slotFree && !skipped && starvedAt == 0) starvedAt = g;
        }
        assertGt(reverted, 0, "low gas limits revert (the proposal stays)");
        bridge.applyPending{gas: 10_000_000}();
        assertEq(EP.lazyInboundNonce(address(bridge), RH, peer), k + 1, "skip lands with gas");
        assertEq(starvedAt, 0, "P3: a stranger's gas limit turned an accepted ENDPOINT_SKIP into a silent no-op");
    }
}
