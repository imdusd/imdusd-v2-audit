// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {System} from "../utils/System.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {Gov} from "../utils/Gov.sol";

/// Found by an internal review. Core Parameters.
/// PROPERTY: an instant lower never reverts because the value already stands at or below it, whatever ran
/// first (an earlier lower, a matured tightening a stranger applied): the value lands at min(standing, asked). Argument
/// errors still revert (an unknown type; a cap of 0 or a unit error below 1/100 of the live price).
contract AuditD1InstantLowersTest is System {
    bytes32 constant ETH = "ETH";
    MockFeed feed;

    function setUp() public {
        vm.warp(1_800_000_000);
        feed = new MockFeed(2000e18);
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        _addIlk(ETH, address(new MockERC20("WETH", 18)), feed, feed, address(0), address(0), true, _risk(1.4e18, 10_000_000e18));
        params.seal();
    }

    function _line() internal view returns (uint256) {
        return params.storedRisk(ETH).line;
    }

    /// The incident batch "freeze every type" with one type already frozen, and any order of lowers.
    function testFuzz_lowerLineNeverRevertsAndLandsAtTheMin(uint128 a, uint128 b) public {
        vm.startPrank(governor);
        params.lowerLine(ETH, a);
        uint256 afterA = _line();
        assertEq(afterA, a < 10_000_000e18 ? a : 10_000_000e18);
        params.lowerLine(ETH, b); // at, above or below: never reverts
        assertEq(_line(), b < afterA ? b : afterA);
        params.lowerLine(ETH, 0);
        params.lowerLine(ETH, 0); // already frozen
        vm.stopPrank();
        assertEq(_line(), 0);
    }

    /// A stranger applies a matured tightening of the brake first; the Safe's lower signed against the old value still lands.
    function testFuzz_brakeAfterAStrangersTightening(uint64 planned, uint64 asked) public {
        planned = uint64(bound(planned, 0, 0.01e18));
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(19), planned));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.execNotBy(makeAddr("stranger"), address(params), 19);
        vm.prank(governor);
        params.lowerUnbackedBrake(asked);
        assertEq(params.unbackedBrake(), asked < planned ? asked : planned);
    }

    function testFuzz_lowerCapNeverRevertsOnAStandingLowerCap(uint256 a, uint256 b) public {
        a = bound(a, 20e18, 1_000_000e18); // above 1/100 of the live 2,000
        b = bound(b, a / 100 > 20e18 ? a / 100 : 20e18, 1_000_000e18); // goal audit GIA-1: a lower is held to 1/100 of the cap standing
        vm.startPrank(governor);
        params.lowerCap(ETH, a);
        params.lowerCap(ETH, b);
        vm.stopPrank();
        assertEq(params.cap(ETH), a < b ? a : b);
    }

    function test_argumentErrorsStillRevert() public {
        vm.startPrank(governor);
        vm.expectRevert(bytes4(keccak256("OutOfBounds()")));
        params.lowerCap(ETH, 0);
        params.lowerCap(ETH, 2_000e18);
        vm.expectRevert(bytes4(keccak256("OutOfBounds()")));
        params.lowerCap(ETH, 1e18); // under 1/100 of the cap standing: a unit error (goal audit GIA-1: no price read)
        vm.expectRevert(bytes4(keccak256("UnknownIlk()")));
        params.lowerLine("NOPE", 0);
        vm.stopPrank();
    }
}
