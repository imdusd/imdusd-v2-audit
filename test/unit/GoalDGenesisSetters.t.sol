// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
// Goal audit GIA-2 (info: STATED, not changed; Parameters.seal NatSpec + the operator runbook, not public): the verifier's InstantActs3. Pins
// the statement: before the seal the wirer's genesis setters can undo the Safe's instant lowers; from the seal they cannot.
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {System} from "test/utils/System.sol";
import {MockERC20, MockFeed} from "test/utils/Mocks.sol";
/// P2 against "the deployer until sealed": before `seal`, the wirer's genesis setters re-open what the Safe's instant
/// lowers closed, with no 48 h proposal.
contract ScratchDeployerUndo is System {
    bytes32 constant ETH = "ETH";

    function setUp() public {
        vm.warp(1_800_000_000);
        MockFeed feed = new MockFeed(2000e18);
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        _addIlk(ETH, address(new MockERC20("WETH", 18)), feed, feed, address(0), address(0), true, _risk(1.4e18, 10_000_000e18));
        params.setGenesisExoticMargin(1_000e18); // not sealed yet: this contract is the wirer
    }

    function testFuzz_GIA2_known_wirerUndoesPreSealLowers_neverAfterSeal(uint256 cap, uint256 margin) public {
        cap = bound(cap, 20e18, 1_000_000e18);
        margin = bound(margin, 0, 999e18);
        vm.startPrank(governor);
        params.lowerCap(ETH, cap);
        params.lowerExoticMargin(margin);
        vm.stopPrank();
        // KNOWN (stated): the deployer key, same block, no proposal, re-opens both before the seal
        params.setGenesisCap(ETH, 0); // 0 = no ceiling
        params.setGenesisExoticMargin(1_000_000e18);
        assertEq(params.cap(ETH), 0);
        assertEq(params.exoticMargin(), 1_000_000e18);
        params.seal();
        // after the seal the Safe's lowers stand: the genesis setters are closed for good
        vm.startPrank(governor);
        params.lowerCap(ETH, cap);
        params.lowerExoticMargin(margin);
        vm.stopPrank();
        vm.expectRevert();
        params.setGenesisCap(ETH, 0);
        vm.expectRevert();
        params.setGenesisExoticMargin(1_000_000e18);
        assertEq(params.cap(ETH), cap);
        assertLe(params.exoticMargin(), margin);
    }
}