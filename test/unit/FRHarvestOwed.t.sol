// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {System} from "../utils/System.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {FreezableStable} from "../utils/StableKit.sol";
import {ParametersBase} from "../../src/ParametersBase.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";

contract FRYieldRate {
    uint256 public rate = 1e18;
    uint256 public constant highRate = 0; // no accepted high: marks follow the rate

    function set(uint256 r) external {
        rate = r;
    }
}

/// A review ("the harvest path has no test"). PROPERTY (the owed rule): the yield harvest's
/// Treasury exit goes through `_toTreasury` like the settlement's: a token that refuses the Treasury never reverts the harvest;
/// the taken shares stay in the Join as `owedToTreasury[join]` (Join = positions + owed), the debt is still paid down, and
/// `payOwed` pushes exactly that amount to the Treasury once the token sends there again.
contract FRHarvestOwedTest is System {
    bytes32 constant SY = "SY";
    FreezableStable sy;
    MockFeed feed;
    FRYieldRate rate;
    address alice = makeAddr("alice");
    address stranger = makeAddr("stranger");
    address join;

    function setUp() public {
        vm.warp(1_800_000_000);
        sy = new FreezableStable("sY", 18);
        feed = new MockFeed(1e18);
        rate = new FRYieldRate();
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        ParametersBase.Risk memory r = _risk(1.1e18, 10_000_000e18);
        r.yieldFee = 0.1e18;
        _addIlk(SY, address(sy), feed, feed, address(rate), address(0), false, r);
        params.seal();
        join = params.config(SY).join;
        sy.mint(alice, 100_000e18);
        vm.prank(alice);
        sy.approve(address(ledger), type(uint256).max);
    }

    function _ids(uint256 id) private pure returns (uint256[] memory ids) {
        ids = new uint256[](1);
        ids[0] = id;
    }

    function _custodyHolds() internal view {
        (, uint128 coll,,,) = ledger.ilkState(SY);
        assertEq(sy.balanceOf(join), uint256(coll) + ledger.owedToTreasury(join), "Join = positions + owed");
    }

    function test_harvestIntoARefusingTreasuryIsHeldAsOwedAndPaidByPayOwed() public {
        vm.prank(alice);
        uint256 id = ledger.open(SY, 0, Adjust(10_000e18, 5_000e18, 0.02e18, 0, 0, false, type(uint256).max, address(0)));
        rate.set(1.1e18);
        feed.set(1.1e18);
        sy.setFrozen(address(treasury), true); // the issuer blocklists the Treasury
        uint256 debt0 = ledger.debtOf(id);
        uint256 coll0 = ledger.position(id).collateral;
        ledger.harvest(SY, _ids(id)); // never reverts on the Treasury's standing
        uint256 taken = coll0 - ledger.position(id).collateral;
        assertGt(taken, 0, "yield shares taken");
        assertLt(ledger.debtOf(id), debt0, "the debt is still paid down");
        assertEq(ledger.owedToTreasury(join), taken, "the taken shares are held as owed");
        assertEq(sy.balanceOf(address(treasury)), 0);
        _custodyHolds();
        // a push while the token still refuses changes nothing
        vm.prank(stranger);
        vm.expectRevert(FreezableStable.Blacklisted.selector);
        ledger.payOwed(join, stranger, taken);
        assertEq(ledger.owedToTreasury(join), taken);
        // the token sends to the Treasury again: anyone pushes all of it, to the Treasury only
        sy.setFrozen(address(treasury), false);
        vm.prank(stranger);
        ledger.payOwed(join, stranger, 1);
        assertEq(sy.balanceOf(stranger), 0, "never to the caller");
        assertEq(sy.balanceOf(address(treasury)), taken, "paid to the Treasury");
        assertEq(ledger.owedToTreasury(join), 0);
        _custodyHolds();
    }

    /// Control: unblocked, the harvest pays the Treasury at once and nothing is owed.
    function test_control_harvestPaysTheTreasuryAtOnce() public {
        vm.prank(alice);
        uint256 id = ledger.open(SY, 0, Adjust(10_000e18, 5_000e18, 0.02e18, 0, 0, false, type(uint256).max, address(0)));
        rate.set(1.1e18);
        feed.set(1.1e18);
        uint256 coll0 = ledger.position(id).collateral;
        ledger.harvest(SY, _ids(id));
        assertEq(sy.balanceOf(address(treasury)), coll0 - ledger.position(id).collateral);
        assertEq(ledger.owedToTreasury(join), 0);
        _custodyHolds();
    }
}
