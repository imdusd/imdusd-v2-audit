// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ParametersCommon} from "../../src/common/ParametersCommon.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {System} from "../utils/System.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {Join} from "../../src/Join.sol";
import {ParametersBase} from "../../src/ParametersBase.sol";
import {Parameters} from "../../src/Parameters.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {Governed} from "../../src/Governed.sol";
import {IFeed} from "../../src/interfaces/IFeed.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {_pid} from "../utils/Pid.sol";
import {Gov} from "../utils/Gov.sol";

/// @notice Redemption: per-type fees and base rates. (The live payout leg and the window cap left the core.)
contract RedemptionTest is System {
    bytes32 constant ETH = "ETH";
    bytes32 constant STABLE = "USDX";
    bytes32 constant SIMD = "SIMD";
    uint256 constant CAP = 20_000e18;

    MockERC20 weth;
    MockERC20 usdx;
    MockERC20 simd;
    MockFeed ethFeed;
    MockFeed usdxFeed;
    MockFeed simdMedian;
    MockFeed simdSpot;
    MockFeed nhi;

    address alice = makeAddr("alice"); // sIMD borrower (lowest rate)
    address bob = makeAddr("bob"); // second sIMD borrower
    address whale = makeAddr("whale"); // holds imdUSD from ETH and stable positions
    address dave = makeAddr("dave"); // redeemer

    function setUp() public {
        vm.warp(1_800_000_000);
        weth = new MockERC20("WETH", 18);
        usdx = new MockERC20("USDX", 18);
        simd = new MockERC20("sIMD", 18);
        ethFeed = new MockFeed(2000e18);
        usdxFeed = new MockFeed(1e18);
        simdMedian = new MockFeed(5e18);
        simdSpot = new MockFeed(5e18);
        nhi = new MockFeed(0.98e18);

        _deploySystem(IERC20(address(new MockERC20("v1", 18))));
        ParametersBase.Risk memory er = _risk(1.4e18, 100_000_000e18);
        er.redeemDivisor = 4;
        _addIlk(ETH, address(weth), ethFeed, ethFeed, address(0), address(0), true, er);
        ParametersBase.Risk memory sr = _risk(1.05e18, 100_000_000e18);
        sr.chop = 0.03e18;
        sr.rateFloor = 0.005e18;
        sr.redeemFloor = 0.001e18;
        sr.redeemDivisor = 8;
        _addIlk(STABLE, address(usdx), usdxFeed, usdxFeed, address(0), address(0), true, sr);
        ParametersBase.Risk memory ir = _risk(1.7e18, 100_000_000e18);
        ir.chop = 0.2e18;
        ir.skew = 0.1e18;
        _addIlk(SIMD, address(simd), simdMedian, simdSpot, address(0), address(0), true, ir);
        params.seal();

        address[4] memory us = [alice, bob, whale, dave];
        for (uint256 i; i < 4; ++i) {
            weth.mint(us[i], 1_000_000e18);
            usdx.mint(us[i], 100_000_000e18);
            simd.mint(us[i], 10_000_000e18);
            vm.startPrank(us[i]);
            weth.approve(address(ledger), type(uint256).max);
            usdx.approve(address(ledger), type(uint256).max);
            simd.approve(address(ledger), type(uint256).max);
            vm.stopPrank();
        }
        // sIMD book: 2 x 100k debt on $1.5M of collateral each (redeemable, healthy).
        _open(alice, SIMD, 300_000e18, 100_000e18, 0.04e18);
        _open(bob, SIMD, 300_000e18, 100_000e18, 0.05e18);
        // The rest of supply: ETH and stablecoin positions, whose imdUSD the redeemer buys.
        _open(whale, ETH, 1_000e18, 500_000e18, 0.05e18);
        _open(whale, STABLE, 1_000_000e18, 500_000e18, 0.05e18);
        vm.prank(whale);
        usd.transfer(dave, 400_000e18);
    }

    function _open(address u, bytes32 ilk, uint256 coll, uint256 debt, uint64 rate) internal {
        (uint256 p, uint256 n) = sorted.findInsertPosition(ilk, rate);
        vm.prank(u);
        ledger.open(ilk, 0, Adjust(int256(coll), int256(debt), rate, p, n, false, type(uint256).max, address(0)));
    }

    function _redeem(bytes32 ilk, uint256 amount) internal returns (uint256 redeemed, uint256 out) {
        vm.prank(dave);
        return redeemer.redeem(ilk, amount, 0.05e18, 10, 0);
    }

    // ------------------------------------------------------------ per-type fees

    function test_baseRatesAreIndependentPerType() public {
        _keepFresh(vm.getBlockTimestamp() + 60 days); // past the launch decay: every base rate back to ~0
        uint256 ethBefore = redeemer.feeFor(ETH, 1_000e18);
        uint256 stableBefore = redeemer.feeFor(STABLE, 1_000e18);
        _redeem(SIMD, CAP);
        assertGt(redeemer.decayedBaseRate(SIMD), 0);
        assertEq(redeemer.decayedBaseRate(ETH), 0);
        assertEq(redeemer.decayedBaseRate(STABLE), 0);
        // Other types' fees moved only through the smaller supply, never through sIMD's base rate.
        uint256 supply = usd.totalSupply();
        assertEq(redeemer.feeFor(ETH, 1_000e18), 0.005e18 + uint256(1_000e18) * 1e18 / supply / 4);
        assertEq(redeemer.feeFor(STABLE, 1_000e18), 0.001e18 + uint256(1_000e18) * 1e18 / supply / 8);
        assertGe(redeemer.feeFor(ETH, 1_000e18), ethBefore);
        assertGe(redeemer.feeFor(STABLE, 1_000e18), stableBefore);
        assertGt(redeemer.feeFor(SIMD, 1_000e18), redeemer.feeFor(ETH, 1_000e18));
    }

    function test_stableFeeFloorIsTenBasisPoints() public {
        _keepFresh(vm.getBlockTimestamp() + 60 days); // past the launch decay
        uint256 f = redeemer.feeFor(STABLE, 1e18);
        assertEq(f, 0.001e18 + uint256(1e18) * 1e18 / usd.totalSupply() / 8);
        assertLt(f, 0.0011e18);
    }

    function test_feeNeverExceedsTheCap() public {
        assertEq(redeemer.feeFor(SIMD, usd.totalSupply()), 0.05e18);
        assertEq(redeemer.feeFor(STABLE, usd.totalSupply()), 0.05e18);
        (uint256 r,) = _redeem(ETH, 300_000e18);
        assertEq(r, 300_000e18);
        assertLe(redeemer.decayedBaseRate(ETH), 0.05e18);
        assertEq(redeemer.feeFor(ETH, 300_000e18), 0.05e18);
    }

    function test_redemptionBoundsAreEnforced() public {
        ParametersBase.Risk memory r = params.risk(SIMD);
        vm.startPrank(governor);
        r.redeemFloor = 0.0009e18;
        vm.expectRevert(ParametersCommon.OutOfBounds.selector);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(1), SIMD, r));
        r.redeemFloor = 0.051e18;
        vm.expectRevert(ParametersCommon.OutOfBounds.selector);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(1), SIMD, r));
        r.redeemFloor = 0.005e18;
        r.redeemDivisor = 0;
        vm.expectRevert(ParametersCommon.OutOfBounds.selector);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(1), SIMD, r));
        r.redeemDivisor = 17;
        vm.expectRevert(ParametersCommon.OutOfBounds.selector);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(1), SIMD, r));
        vm.stopPrank();
    }

    // ------------------------------------------------------------ D4: minCollateralOut

    function test_minCollateralOutBoundsTheFill() public {
        uint256 snap = vm.snapshotState();
        (, uint256 out) = _redeem(ETH, 1_000e18);
        assertGt(out, 0);
        vm.revertToState(snap);
        vm.prank(dave);
        vm.expectRevert(abi.encodeWithSelector(Redeemer.CollateralTooLow.selector, out));
        redeemer.redeem(ETH, 1_000e18, 0.05e18, 10, out + 1);
        vm.prank(dave);
        (, uint256 got) = redeemer.redeem(ETH, 1_000e18, 0.05e18, 10, out);
        assertEq(got, out);
    }

    // ------------------------------------------------------------ C9: launch at LISTING_BASE (was the cap until audit wave 2)

    function test_baseRateStartsAtListingBaseAndDecaysFromLaunch() public {
        uint256 start = redeemer.LISTING_BASE();
        uint256 launch = params.listedAt(ETH);
        assertEq(launch, params.sealedAt(), "a genesis type goes live at the seal");
        assertEq(redeemer.decayedBaseRate(ETH), start, "0h: at the listing base");
        assertEq(redeemer.decayedBaseRate(STABLE), start);
        assertEq(redeemer.decayedBaseRate(SIMD), start);
        assertLe(redeemer.feeFor(STABLE, 1e18), 0.01e18, "the fee at launch is at or under the toll's 1% wall");
        _keepFresh(launch + 12 hours);
        assertApproxEqRel(redeemer.decayedBaseRate(ETH), start / 2, 0.001e18, "12h: one half-life");
        _keepFresh(launch + 40 hours);
        // 0.5% x 2^(-40/12) = 0.0496%
        assertApproxEqRel(redeemer.decayedBaseRate(ETH), 0.000496e18, 0.002e18, "40h: ~0.05%");
        uint256 f = redeemer.feeFor(STABLE, 1e18);
        assertApproxEqRel(f, 0.001e18 + 0.000496e18, 0.002e18, "floor + decayed base");
        // A redemption starts from the decayed launch rate, not from zero.
        uint256 before = redeemer.decayedBaseRate(ETH);
        _redeem(ETH, 1_000e18);
        assertGe(redeemer.decayedBaseRate(ETH), before);
        (, uint64 at) = redeemer.rates(ETH);
        assertEq(at, block.timestamp);
    }

    function test_typeAddedLaterStartsAtListingBase() public {
        _keepFresh(vm.getBlockTimestamp() + 10 days);
        ParametersBase.Config memory c = params.config(ETH);
        Join j = new Join(c.token, address(this));
        j.wire(address(ledger));
        c.join = address(j);
        bytes32 NEW = "ETH-2";
        bytes memory add = abi.encode(params.ADD_ILK(), NEW, c, params.risk(ETH));
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), add);
        _keepFresh(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(params));
        assertEq(params.listedAt(NEW), block.timestamp, "a later type goes live when added");
        assertEq(redeemer.decayedBaseRate(NEW), redeemer.LISTING_BASE());
        assertLt(redeemer.decayedBaseRate(ETH), 1e12, "the genesis type has long decayed (12 days: ~3e-9)");
        _keepFresh(vm.getBlockTimestamp() + 12 hours);
        assertApproxEqRel(redeemer.decayedBaseRate(NEW), redeemer.LISTING_BASE() / 2, 0.001e18);
    }

    function _keepFresh(uint256 t) internal {
        vm.warp(t);
        ethFeed.set(ethFeed.value());
        usdxFeed.set(usdxFeed.value());
        simdMedian.set(simdMedian.value());
        simdSpot.set(simdSpot.value());
        nhi.set(nhi.value());
    }
}
