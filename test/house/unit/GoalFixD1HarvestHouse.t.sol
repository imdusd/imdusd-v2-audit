// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {System} from "../utils/System.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {ParametersBase} from "../../../src/house/ParametersBase.sol";
import {Adjust} from "../../../src/house/Ledger.sol";
import {IFeed} from "../../../src/interfaces/IFeed.sol";
import {_pid} from "../utils/Pid.sol";
import {Gov} from "../../utils/Gov.sol";

contract D1HouseYRate {
    uint256 public rate = 1e18;
    uint256 public constant highRate = 0; // no accepted high: marks follow the rate

    function set(uint256 r) external {
        rate = r;
    }
}

/// @notice HOUSE twin of GoalFixD1HarvestTest: a harvest the owner did not choose (anyone's `harvest`, `addFor`, `repayFor`)
/// prices the yield at the position's BOUND quote, the one liquidation health simulates it at. Each stranger test FAILED
/// before the fix (the harvest read the STORED skew's low and flipped an untouched position inside RISK_GRACE).
contract GoalFixD1HarvestHouseTest is System {
    bytes32 constant Y2 = "Y2";
    bytes32 constant E2 = "E2";
    MockERC20 ytok;
    MockERC20 etok;
    MockFeed med;
    MockFeed spot;
    MockFeed efeed;
    D1HouseYRate yrate;
    address alice = makeAddr("alice");
    address dave = makeAddr("dave");
    address stranger = makeAddr("stranger");
    uint256 id;

    function setUp() public {
        vm.warp(1_800_000_000);
        ytok = new MockERC20("Y2", 18);
        etok = new MockERC20("E2", 18);
        med = new MockFeed(110e18);
        spot = new MockFeed(110e18);
        efeed = new MockFeed(2000e18);
        med.setMaxAge(3650 days);
        spot.setMaxAge(3650 days);
        efeed.setMaxAge(3650 days);
        yrate = new D1HouseYRate();
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        _addIlk(Y2, address(ytok), med, spot, IFeed(address(0)), address(yrate), address(0), true, _risk(1.4e18, 1_000_000e18));
        _addIlk(E2, address(etok), efeed, efeed, IFeed(address(0)), address(0), address(0), true, _risk(1.4e18, 1_000_000e18));
        params.seal();
        ytok.mint(alice, 1000e18);
        vm.prank(alice);
        ytok.approve(address(ledger), type(uint256).max);
        etok.mint(dave, 1000e18);
        vm.startPrank(dave);
        etok.approve(address(ledger), type(uint256).max);
        ledger.open(E2, 0, Adjust(100e18, 10_000e18, 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        vm.stopPrank();
        vm.prank(alice);
        ledger.open(Y2, 0, Adjust(100e18, 7_500e18, 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        id = _pid(Y2, alice);
    }

    function _raiseAndApart(bool raise) internal returns (bool before) {
        if (raise) {
            ParametersBase.Risk memory r = params.storedRisk(Y2);
            r.skew = 0.2e18;
            bytes memory payload = abi.encode(params.SET_RISK(), Y2, r);
            vm.prank(governor);
            Gov.tlOf(address(params)).queue(address(params), payload);
        }
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        efeed.set(2000e18);
        yrate.set(1.2e18);
        med.set(100e18);
        spot.set(90e18);
        if (raise) {
            Gov.execNotBy(stranger, address(params), 1);
            assertEq(params.boundRisk(Y2, ledger.position(id).version).skew, 0.05e18, "old skew still bound");
        }
        (before,) = ledger.healthy(id);
    }

    function test_D1h_control_noRaise_harvestKeepsHealth() public {
        assertTrue(_raiseAndApart(false), "healthy before");
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.prank(stranger);
        ledger.harvest(Y2, ids);
        (bool ok,) = ledger.healthy(id);
        assertTrue(ok, "still healthy");
    }

    function test_D1h_strangerHarvestAfterSkewRaise_keepsHealthInsideGrace() public {
        assertTrue(_raiseAndApart(true), "healthy at the bound record after the apply");
        uint256 debtBefore = ledger.debtOf(id);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.prank(stranger);
        ledger.harvest(Y2, ids);
        (bool ok,) = ledger.healthy(id);
        assertTrue(ok, "P1: a stranger's harvest inside RISK_GRACE must not make it liquidatable");
        assertApproxEqAbs(debtBefore - ledger.debtOf(id), uint256(100e18) * 0.2e18 / 1.2e18 * 100, 1e3, "at the median");
    }

    function test_D1h_strangerRepayForAfterSkewRaise_keepsHealth() public {
        assertTrue(_raiseAndApart(true), "healthy after the apply");
        vm.startPrank(dave);
        usd.approve(address(ledger), type(uint256).max);
        ledger.repayFor(id, 1);
        vm.stopPrank();
        (bool ok,) = ledger.healthy(id);
        assertTrue(ok, "a stranger's repayFor must not make it liquidatable");
    }

    function test_D1h_strangerAddForAfterSkewRaise_keepsHealth() public {
        assertTrue(_raiseAndApart(true), "healthy after the apply");
        ytok.mint(stranger, 1);
        vm.startPrank(stranger);
        ytok.approve(address(ledger), 1);
        ledger.addFor(id, 1, false);
        vm.stopPrank();
        (bool ok,) = ledger.healthy(id);
        assertTrue(ok, "a stranger's addFor must not make it liquidatable");
    }
}
