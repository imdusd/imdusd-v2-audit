// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {System} from "../utils/System.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {Adjust} from "../../../src/house/Ledger.sol";
import {IFeed} from "../../../src/house/interfaces/IFeed.sol";
import {_pid} from "../utils/Pid.sol";

/// A rate source as the house RateFeed reads to the Ledger: the capped rate and the highest rate it ever accepted.
contract FG3HouseRate {
    uint256 public rate = 1e18;
    uint256 public highRate = 1e18;

    function set(uint256 r) external {
        rate = r;
        if (r > highRate) highRate = r;
    }

    function dip(uint256 r) external {
        rate = r;
    }
}

/// @notice HOUSE twin of the core FG-3 tests (goal audit 2). PROPERTY (P4): a return of the rate to its
/// accepted high is never harvested as yield; shares that join a position while the rate reads below the high are marked at
/// max(rate, highRate): the first mark (`_harvest`) and a deposit's blend (`_blendMark`). Both FAIL before the fix.
contract Goal2FixFG3HouseTest is System {
    bytes32 constant Y = "Y";
    MockERC20 ytok;
    MockFeed med;
    FG3HouseRate yrate;
    address alice = makeAddr("alice");
    address keeper = makeAddr("keeper");

    function setUp() public {
        vm.warp(1_800_000_000);
        ytok = new MockERC20("Y", 18);
        med = new MockFeed(100e18);
        med.setMaxAge(3650 days);
        yrate = new FG3HouseRate();
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        _addIlk(Y, address(ytok), med, med, IFeed(address(0)), address(yrate), address(0), true, _risk(1.4e18, 1_000_000e18));
        params.seal();
        ytok.mint(alice, 1000e18);
        vm.prank(alice);
        ytok.approve(address(ledger), type(uint256).max);
    }

    function _ids(uint256 id) internal pure returns (uint256[] memory a) {
        a = new uint256[](1);
        a[0] = id;
    }

    function test_FG3h_openDuringDipReturnIsNotYield() public {
        yrate.set(1.1e18); // the accepted high
        yrate.dip(1.05e18); // reads low
        vm.prank(alice);
        ledger.open(Y, 0, Adjust(100e18, 5_000e18, 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        uint256 id = _pid(Y, alice);
        assertEq(ledger.position(id).yieldMark, 1.1e18, "first mark at the accepted high");
        yrate.set(1.1e18);
        vm.prank(keeper);
        ledger.harvest(Y, _ids(id));
        assertEq(ledger.position(id).collateral, 100e18, "P4: the return to the high is not yield");
    }

    function test_FG3h_depositDuringDipBlendsAtTheHigh() public {
        vm.prank(alice);
        ledger.open(Y, 0, Adjust(100e18, 5_000e18, 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        uint256 id = _pid(Y, alice);
        yrate.set(1.2e18);
        med.setStale(true); // unpriced: the deposit's harvest is skipped, the mark stays 1.0
        yrate.dip(1.1e18);
        vm.prank(alice);
        ledger.adjust(id, Adjust(100e18, 0, 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        med.set(100e18);
        yrate.set(1.2e18);
        vm.prank(keeper);
        ledger.harvest(Y, _ids(id));
        uint256 oldYield = uint256(100e18) * 0.2e18 / 1.2e18;
        assertApproxEqAbs(200e18 - ledger.position(id).collateral, oldYield, 2, "P4: the old shares' yield only");
    }

    /// Debt-free sibling: untouched while the rate rose to a new high, the rate dips below the old mark, the owner borrows.
    function test_FG3h_debtFreeRiseThenDipBelowMarkThenBorrow() public {
        vm.prank(alice);
        ledger.open(Y, 0, Adjust(100e18, 0, 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        uint256 id = _pid(Y, alice);
        yrate.set(1.2e18);
        yrate.dip(0.95e18);
        vm.prank(alice);
        ledger.adjust(id, Adjust(0, 5_000e18, 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        assertEq(ledger.position(id).yieldMark, 1.2e18, "the debt-free touch marks at the accepted high");
        yrate.set(1.2e18);
        ledger.harvest(Y, _ids(id));
        assertEq(ledger.position(id).collateral, 100e18, "P4: neither the debt-free rise nor the return is harvested");
    }
}
