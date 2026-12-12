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

contract D2HouseYRate {
    uint256 public rate = 1e18;
    uint256 public constant highRate = 0; // no accepted high: marks follow the rate

    function set(uint256 r) external {
        rate = r;
    }
}

/// A median leaf whose `converged()` trait read fails WITH data (FeedTraits reads that as TraitUnreadable, by design).
contract D2HouseTrapFeed is MockFeed {
    bool public trap;

    constructor(uint256 v) MockFeed(v) {}

    function setTrap(bool t) external {
        trap = t;
    }

    function converged() external view returns (bool) {
        if (trap) revert("unreadable");
        return true;
    }
}

/// @notice D2 (a fact-check of goal audit 2's framing, house): the harvest reads the position's BOUND quote through a try. The house quote calls
/// `FeedTraits.converged` only when the legs agree at the GIVEN skew, so when the bound skew is ABOVE the stored one (a skew
/// lowering postponed behind a pending harsher mat raise) the bound read can revert where the stored `_quote` (try/catch) did
/// not. Repayment, deposits and harvests never need a price: they land and the mark is kept. Each non-control test FAILED
/// at the D1 fix (TraitUnreadable) and passed before it.
contract GoalFixD2BoundQuoteHouseTest is System {
    bytes32 constant Y2 = "Y2";
    bytes32 constant E2 = "E2";
    MockERC20 ytok;
    MockERC20 etok;
    D2HouseTrapFeed med;
    MockFeed spot;
    MockFeed efeed;
    D2HouseYRate yrate;
    address alice = makeAddr("alice");
    address dave = makeAddr("dave");
    address stranger = makeAddr("stranger");
    uint256 id;

    function setUp() public {
        vm.warp(1_800_000_000);
        ytok = new MockERC20("Y2", 18);
        etok = new MockERC20("E2", 18);
        med = new D2HouseTrapFeed(110e18);
        spot = new MockFeed(110e18);
        efeed = new MockFeed(2000e18);
        med.setMaxAge(3650 days);
        spot.setMaxAge(3650 days);
        efeed.setMaxAge(3650 days);
        yrate = new D2HouseYRate();
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        _addIlk(Y2, address(ytok), med, spot, IFeed(address(0)), address(yrate), address(0), true, _risk(1.4e18, 1_000_000e18));
        _addIlk(E2, address(etok), efeed, efeed, IFeed(address(0)), address(0), address(0), true, _risk(1.4e18, 1_000_000e18));
        params.seal();
        ytok.mint(alice, 1000e18);
        vm.startPrank(alice);
        ytok.approve(address(ledger), type(uint256).max);
        ledger.open(Y2, 0, Adjust(100e18, 6_000e18, 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        vm.stopPrank();
        id = _pid(Y2, alice);
        etok.mint(dave, 1000e18);
        vm.startPrank(dave);
        etok.approve(address(ledger), type(uint256).max);
        ledger.open(E2, 0, Adjust(100e18, 10_000e18, 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        usd.approve(address(ledger), type(uint256).max);
        vm.stopPrank();
    }

    function _set(ParametersBase.Risk memory r) internal {
        bytes memory payload = abi.encode(params.SET_RISK(), Y2, r);
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), payload);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.execNotBy(stranger, address(params), 1);
    }

    /// A mat raise (harsher: pending RISK_GRACE), then a skew lowering (kinder in skew, harsher than the version in force in
    /// mat: postponed behind the raise, so the position keeps the higher bound skew); yield pending; legs 3% apart (disagree
    /// at the stored 2%, agree at the bound 5%); the median's trait read fails with data.
    function _scenario(bool lowerSkew) internal {
        efeed.set(2000e18);
        ParametersBase.Risk memory r = params.storedRisk(Y2);
        r.mat = 1.45e18;
        _set(r);
        if (lowerSkew) {
            r.skew = 0.02e18;
            _set(r);
            assertEq(params.storedRisk(Y2).skew, 0.02e18);
            assertEq(params.boundRisk(Y2, ledger.position(id).version).skew, 0.05e18, "old skew still bound");
        }
        efeed.set(2000e18);
        yrate.set(1.2e18);
        med.set(100e18);
        spot.set(97e18);
        med.setTrap(true);
    }

    function _repay() internal {
        vm.startPrank(alice);
        usd.approve(address(ledger), type(uint256).max);
        ledger.adjust(id, Adjust(0, -1e18, 0, 0, 0, false, 0, address(0)));
        vm.stopPrank();
    }

    /// Control: bound skew == stored skew: the trait read sits only inside the try/catch'd stored quote, the repay lands.
    function test_D2h_control_sameSkew_repayLands() public {
        _scenario(false);
        _repay();
    }

    /// The review's proof as a regression: bound skew above stored, the owner's repay lands; no harvest, the mark is kept.
    function test_D2h_boundSkewAboveStored_repayLands() public {
        _scenario(true);
        uint256 debtBefore = ledger.debtOf(id);
        uint256 markBefore = ledger.position(id).yieldMark;
        _repay();
        assertEq(ledger.debtOf(id), debtBefore - 1e18, "repaid only, no harvest");
        assertEq(ledger.position(id).yieldMark, markBefore, "mark kept");
        med.setTrap(false); // the trait reads again: the next touch harvests at the bound quote
        _repay();
        assertGt(ledger.position(id).yieldMark, markBefore, "harvested once readable");
    }

    /// Twin: anyone's repayFor lands.
    function test_D2h_boundSkewAboveStored_repayForLands() public {
        _scenario(true);
        uint256 debtBefore = ledger.debtOf(id);
        vm.prank(dave);
        ledger.repayFor(id, 1e18);
        assertEq(ledger.debtOf(id), debtBefore - 1e18, "repaid only");
    }

    /// Twin: anyone's addFor (a deposit) lands.
    function test_D2h_boundSkewAboveStored_addForLands() public {
        _scenario(true);
        ytok.mint(stranger, 1e18);
        vm.startPrank(stranger);
        ytok.approve(address(ledger), 1e18);
        ledger.addFor(id, 1e18, false);
        vm.stopPrank();
        assertEq(ledger.position(id).collateral, 101e18, "deposited");
    }

    /// Twin: a stranger's harvest lands as a no-op (mark kept), never a revert.
    function test_D2h_boundSkewAboveStored_strangerHarvestKeepsMark() public {
        _scenario(true);
        uint256 debtBefore = ledger.debtOf(id);
        uint256 markBefore = ledger.position(id).yieldMark;
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.prank(stranger);
        ledger.harvest(Y2, ids);
        assertEq(ledger.debtOf(id), debtBefore, "no credit");
        assertEq(ledger.position(id).yieldMark, markBefore, "mark kept");
    }
}
