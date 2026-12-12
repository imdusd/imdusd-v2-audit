// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {System} from "../utils/System.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {ParametersBase} from "../../src/ParametersBase.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {_pid} from "../utils/Pid.sol";
import {Gov} from "../utils/Gov.sol";

contract D1YRate {
    uint256 public rate = 1e18;
    uint256 public constant highRate = 0; // no accepted high: marks follow the rate

    function set(uint256 r) external {
        rate = r;
    }
}

/// @notice A harvest the owner did not choose prices the yield at the position's BOUND quote. Before the fix anyone's
/// `harvest` (and a redemption's harvest, an `addFor`/`repayFor`) priced it at the STORED skew's low, while liquidation health
/// (`Ledger.healthy`, `_afterHarvest`) and `liquidatePosition` price the same pending harvest at the BOUND skew's low. After a
/// matured skew raise applied by anyone, with the legs apart between the old and the new skew, the stored quote agrees
/// (low = min(median, spot)) and the bound one does not (low = median): the stranger's harvest credited `yield x spot` instead
/// of `yield x median` and flipped an untouched healthy position liquidatable inside RISK_GRACE. Each test FAILED before the fix.
contract GoalFixD1HarvestTest is System {
    bytes32 constant Y2 = "Y2";
    bytes32 constant E2 = "E2";
    MockERC20 ytok;
    MockERC20 etok;
    MockFeed med;
    MockFeed spot;
    MockFeed efeed;
    D1YRate yrate;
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
        yrate = new D1YRate();
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        _addIlk(Y2, address(ytok), med, spot, address(yrate), address(0), true, _risk(1.4e18, 1_000_000e18));
        _addIlk(E2, address(etok), efeed, efeed, address(0), address(0), true, _risk(1.4e18, 1_000_000e18));
        params.setGenesisChainLine(10_000_000e18);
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

    /// A skew raise (5% -> 20%) proposed, 48 h, yield accrues (1/6 of the shares), the legs move 10% apart (past the old skew,
    /// inside the raised one), a stranger applies it. Returns health at the bound record right after the apply.
    function _raiseAndApart(bool raise) internal returns (bool before) {
        if (raise) {
            ParametersBase.Risk memory r = params.storedRisk(Y2);
            r.skew = 0.2e18;
            bytes memory payload = abi.encode(params.SET_RISK(), Y2, r);
            vm.prank(governor);
            Gov.tlOf(address(params)).queue(address(params), payload);
        }
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        yrate.set(1.2e18);
        med.set(100e18);
        spot.set(90e18);
        if (raise) {
            Gov.execNotBy(stranger, address(params), 1);
            assertEq(params.storedRisk(Y2).skew, 0.2e18, "raise stored");
            assertEq(params.boundRisk(Y2, ledger.position(id).version).skew, 0.05e18, "old skew still bound");
        }
        (before,) = ledger.healthy(id);
    }

    function _strangerHarvest() internal {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.prank(stranger);
        ledger.harvest(Y2, ids);
    }

    /// Control: no skew change; a stranger's harvest leaves the liquidation verdict alone.
    function test_D1_control_noRaise_harvestKeepsHealth() public {
        assertTrue(_raiseAndApart(false), "healthy before");
        _strangerHarvest();
        (bool ok,) = ledger.healthy(id);
        assertTrue(ok, "still healthy");
    }

    /// The review's proof as a regression: after a skew raise applied by a stranger, the stranger's harvest must not flip it.
    function test_D1_strangerHarvestAfterSkewRaise_keepsHealthInsideGrace() public {
        assertTrue(_raiseAndApart(true), "healthy at the bound record after the apply");
        _strangerHarvest();
        (bool ok,) = ledger.healthy(id);
        assertTrue(ok, "P1: a stranger's harvest inside RISK_GRACE must not make it liquidatable");
        vm.expectRevert(); // Healthy
        liquidator.liquidate(id);
    }

    /// The harvest lands exactly where liquidation health simulated it: debt after = the bound view's debt.
    function test_D1_harvestEqualsTheBoundView() public {
        _raiseAndApart(true);
        uint256 debtBefore = ledger.debtOf(id);
        _strangerHarvest();
        uint256 credited = debtBefore - ledger.debtOf(id);
        // yield shares = 100e18 x (1.2 - 1) / 1.2 = 16.67e18, at the BOUND low (median 100: the legs disagree at 5%), fee 0
        assertApproxEqAbs(credited, uint256(100e18) * 0.2e18 / 1.2e18 * 100, 1e3, "credited at the median, not the spot");
    }

    /// Twin: anyone's repayFor (1 wei) runs the same harvest.
    function test_D1_strangerRepayForAfterSkewRaise_keepsHealth() public {
        assertTrue(_raiseAndApart(true), "healthy after the apply");
        vm.prank(dave);
        usd.approve(address(ledger), type(uint256).max);
        vm.prank(dave);
        ledger.repayFor(id, 1);
        (bool ok,) = ledger.healthy(id);
        assertTrue(ok, "a stranger's repayFor must not make it liquidatable");
    }

    /// Twin: anyone's addFor (1 wei) runs the same harvest.
    function test_D1_strangerAddForAfterSkewRaise_keepsHealth() public {
        assertTrue(_raiseAndApart(true), "healthy after the apply");
        ytok.mint(stranger, 1);
        vm.startPrank(stranger);
        ytok.approve(address(ledger), 1);
        ledger.addFor(id, 1, false);
        vm.stopPrank();
        (bool ok,) = ledger.healthy(id);
        assertTrue(ok, "a stranger's addFor must not make it liquidatable");
    }

    /// Twin: a redemption's harvest (LedgerSettlement.redeemPosition) inside the grace.
    function test_D1_redemptionHarvestAfterSkewRaise_keepsHealth() public {
        assertTrue(_raiseAndApart(true), "healthy after the apply");
        vm.prank(dave);
        redeemer.redeem(Y2, 1e18, 1e18, 1, 0);
        (bool ok,) = ledger.healthy(id);
        assertTrue(ok, "a redemption inside RISK_GRACE must not make it liquidatable");
    }
}
