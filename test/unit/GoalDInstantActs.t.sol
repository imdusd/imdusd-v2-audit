// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
// Goal audit GIA-1 regression: the verifier's assembly of the item's InstantActs proofs, core part. FAILS before the fix
// (lowerCap reverted OutOfBounds under a >100x spike and the pending SET_CAP raise survived), passes after: the unit guard
// reads no price and the pending raise is dropped.
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {System} from "test/utils/System.sol";
import {MockERC20, MockFeed} from "test/utils/Mocks.sol";
import {Gov} from "../utils/Gov.sol";
/// >100x on the median: the Safe's instant cap at the true price still lands and drops the pending SET_CAP raise.
contract ScratchParamsSpike is System {
    bytes32 constant ETH = "ETH";
    MockFeed feed;

    function setUp() public {
        vm.warp(1_800_000_000);
        feed = new MockFeed(2000e18);
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        _addIlk(ETH, address(new MockERC20("WETH", 18)), feed, feed, address(0), address(0), true, _risk(1.4e18, 10_000_000e18));
        params.seal();
    }

    function testFuzz_GIA1_lowerCapLandsUnderASpike(uint256 mult) public {
        mult = bound(mult, 101, 1_000_000);
        vm.prank(governor);
        params.lowerCap(ETH, 3000e18); // a cap the Safe set earlier
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(21), ETH, uint256(3500e18))); // a pending SET_CAP raise
        feed.set(2000e18 * mult); // the feed spikes (median = spot here)
        Gov.clear(address(params)); // the Safe's batch: [timelock.cancelAll(params), lowerCap]
        vm.prank(governor);
        params.lowerCap(ETH, 2000e18); // the instant act at the true price lands
        assertEq(params.cap(ETH), 2000e18);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vm.expectRevert(); // the raise was dropped with the lower (nothing pending of that kind)
        Gov.exec(address(params), 21);
        assertEq(params.cap(ETH), 2000e18);
    }
}

/// P1 as a property (fails): the Safe's instant cap at the true price lands whatever the feed prints.
contract ScratchParamsSpikeProperty is ScratchParamsSpike {
    function testFuzz_P1_lowerCapLandsInAnyState(uint256 mult) public {
        mult = bound(mult, 1, 1_000_000);
        Gov.clear(address(params));
        vm.prank(governor);
        params.lowerCap(ETH, 3000e18); // a cap the Safe set earlier (SET_CAP raises only a standing cap)
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(21), ETH, uint256(3500e18)));
        feed.set(2000e18 * mult);
        Gov.clear(address(params));
        vm.prank(governor);
        params.lowerCap(ETH, 2000e18);
        assertLe(params.cap(ETH), 2000e18);
        (, uint256 eta) = Gov.pendingOf(address(params), 21);
        assertEq(eta, 0, "P2: the pending raise is dropped");
    }
}

