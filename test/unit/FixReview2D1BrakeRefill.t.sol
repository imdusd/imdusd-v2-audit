// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LedgerCommon} from "../../src/common/LedgerCommon.sol";
import {LedgerBase} from "../../src/LedgerBase.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {HubBase} from "../utils/HubBase.sol";
import {TestSpoke} from "../utils/HubKit.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {Gov} from "../utils/Gov.sol";

contract FR2DTrip {
    function run(TestSpoke spoke, ImdUSD usd, int256 a) external {
        usd.approve(address(spoke), type(uint256).max);
        if (a > 0) spoke.mint(address(this), uint256(a));
        else spoke.burnFrom(address(this), uint256(-a));
    }
}

/// REGRESSION, a review before wave 7 (the review's proof passed before the fix: fresh supply that REFILLED a fall
/// inside the same hour bucket counted in `feeBase()` at once, so J3's mint-borrow-burn worked again while braked, bounded by
/// the bucket's fall). PROPERTY (the fee-base rule): per bucket `feeBase` keeps the MINIMUM of the supplies standing at the start of
/// each minting or burning transaction: a fall counts at once, supply added inside the bucket never counts until it stood
/// across a boundary, over every route (stable-module mint, Ledger borrow) and timing. Residual (claim): a round trip split
/// over two transactions lowers the figure for 1-2 h, then it recovers.
contract FixReview2D1BrakeRefillTest is HubBase {
    uint256 constant MARGIN = 10_000e18;
    FR2DTrip trip;

    function setUp() public {
        _setUpHub();
        _borrow(alice, 100e18, 100_000e18);
        uint8 k = params.SET_EXOTIC_MARGIN();
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, MARGIN));
        _pass(48 hours);
        Gov.exec(address(params), k);
        house.mint(address(house), 50_000e18);
        mod.mint(address(mod), 50_000e18);
        _pass(3 hours);
        trip = new FR2DTrip();
        vm.prank(alice);
        usd.transfer(address(trip), 60_000e18);
    }

    function _canBorrow() internal returns (bool ok) {
        (uint256 p, uint256 n) = sorted.findInsertPosition(ETH, 0.05e18);
        vm.prank(bob);
        try ledger.open(ETH, uint256(keccak256(abi.encode(vm.getBlockTimestamp(), gasleft()))), Adjust(int256(10e18), int256(1_000e18), 0.05e18, p, n, false, type(uint256).max, address(0))) {
            ok = true;
        } catch (bytes memory err) {
            assertEq(bytes4(err), LedgerCommon.Braked.selector, "only the brake refuses");
        }
    }

    function _freshBucket() internal {
        uint256 w = usd.FEE_BASE_WINDOW();
        vm.warp((vm.getBlockTimestamp() / w + 1) * w + 60);
        vm.roll(block.number + 1);
        ethFeed.set(ethFeed.value());
    }

    /// The reviewer's scenario, inverted: a real fall, a loss that brakes on the fallen supply, a refill of the whole fall
    /// one transaction earlier: bob stays braked (before the fix: borrowed).
    function test_FR2D1_refillAfterARealFallDoesNotLiftTheBrake() public {
        _freshBucket();
        uint256 s = usd.totalSupply();
        uint256 r = 50_000e18;
        trip.run(mod, usd, -int256(r));
        vm.roll(block.number + 1);
        assertEq(usd.feeBase(), s - r, "the fall counts at once");
        uint256 brakeOnFell = (s - r) * params.unbackedBrake() / 1e18;
        uint256 brakeOnS = s * params.unbackedBrake() / 1e18;
        house.report(MARGIN + (brakeOnFell + brakeOnS) / 2);
        assertFalse(_canBorrow(), "control: braked on the fallen supply");
        trip.run(mod, usd, int256(r));
        vm.roll(block.number + 1);
        assertEq(usd.feeBase(), s - r, "the refill does not count inside the bucket");
        assertFalse(_canBorrow(), "a mint one transaction earlier reopened braked borrowing");
        // and not in the next bucket either (it has not stood across a whole boundary)
        _pass(usd.FEE_BASE_WINDOW());
        ethFeed.set(ethFeed.value());
        assertFalse(_canBorrow(), "the refill counted before it stood across a boundary");
        // two boundaries later the refill is standing supply
        _pass(usd.FEE_BASE_WINDOW());
        ethFeed.set(ethFeed.value());
        assertEq(usd.feeBase(), s);
        assertTrue(_canBorrow(), "a refill that stood counts");
    }

    /// The Ledger route (reviewer's second proof, inverted): fresh debt borrowed a block after a fall does not restore the base.
    function test_FR2D1_freshDebtAfterAFallDoesNotRestoreTheBase() public {
        _freshBucket();
        uint256 s = usd.totalSupply();
        trip.run(mod, usd, -int256(40_000e18));
        vm.roll(block.number + 1);
        assertEq(usd.feeBase(), s - 40_000e18);
        _borrow(carol, 100e18, 40_000e18);
        vm.roll(block.number + 1);
        assertEq(usd.feeBase(), s - 40_000e18, "fresh debt after a fall counted at once (before the fix: s)");
    }

    /// J3 kept (the wave-6 judge's shape inside a bucket that already saw a fall): mint, borrow next tx, burn.
    function test_FR2D1_J3MintBorrowBurnStaysBraked() public {
        _freshBucket();
        uint256 s = usd.totalSupply();
        trip.run(mod, usd, -int256(30_000e18));
        vm.roll(block.number + 1);
        house.report(MARGIN + ((s - 30_000e18) + s) / 2 * params.unbackedBrake() / 1e18);
        assertFalse(_canBorrow());
        mod.mint(address(mod), 100_000e18);
        assertFalse(_canBorrow(), "J3: a hub mint one transaction earlier lifted the brake");
        mod.burn(100_000e18);
        assertFalse(_canBorrow());
    }

    /// The residual, as a claim: a round trip split over TWO transactions (burn, then re-mint in the next) lowers the base for
    /// the rest of the bucket and the next one, then it is back. A round trip inside ONE transaction leaves no trace.
    function test_FR2D1_twoTransactionRoundTripLowersTheBaseFor1To2Hours() public {
        _freshBucket();
        uint256 s = usd.totalSupply();
        trip.run(mod, usd, -int256(20_000e18));
        trip.run(mod, usd, int256(20_000e18)); // the next transaction (isolate = true), same block
        assertEq(usd.totalSupply(), s);
        assertEq(usd.feeBase(), s - 20_000e18, "the residual: a dip that stood at a transaction's start counts");
        _pass(usd.FEE_BASE_WINDOW());
        assertEq(usd.feeBase(), s - 20_000e18, "still in the next bucket");
        _pass(usd.FEE_BASE_WINDOW());
        assertEq(usd.feeBase(), s, "and gone two buckets later");
    }

    /// FUZZ over routes, sizes and timings: a fall of r at any moment of a bucket, then any number (1-3) of refills through the
    /// stable module or the Ledger, of any size, at any later moment up to the end of the NEXT bucket. Until two boundaries have
    /// passed since the fall, `feeBase` never exceeds the fallen supply; once every refill stood, it is the standing supply.
    function testFuzz_FR2D1_refillsNeverCountBeforeTheyStood(uint96 rIn, uint32 fallAt, uint8 n, uint256 seed) public {
        uint256 w = usd.FEE_BASE_WINDOW();
        uint256 r = 1e18 + uint256(rIn) % 50_000e18;
        uint256 b0 = vm.getBlockTimestamp() / w + 1;
        vm.warp(b0 * w + uint256(fallAt) % w);
        vm.roll(block.number + 1);
        ethFeed.set(ethFeed.value());
        trip.run(mod, usd, -int256(r));
        uint256 fallen = usd.totalSupply();
        n = uint8(1 + uint256(n) % 3);
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i; i < n; ++i) {
            uint256 x = uint256(keccak256(abi.encode(seed, i)));
            t += x % (((b0 + 2) * w - 1 - t) / (n - i) + 1);
            vm.warp(t);
            vm.roll(block.number + 1);
            ethFeed.set(ethFeed.value());
            uint256 amt = 1e18 + (x >> 64) % 60_000e18;
            if ((x >> 200) % 2 == 0) mod.mint(address(mod), amt);
            else _borrow(carol, 100e18, amt % 40_000e18 + 1_000e18);
            assertLe(usd.feeBase(), fallen, "a refill counted in the bucket of the fall or the next");
        }
        vm.warp((b0 + 2) * w - 1);
        assertLe(usd.feeBase(), fallen, "end of the next bucket");
        vm.warp((b0 + 2) * w);
        assertGe(usd.feeBase(), fallen, "a refill from the fall's bucket stood across a boundary: it counts");
        vm.warp((b0 + 3) * w);
        assertEq(usd.feeBase(), usd.totalSupply(), "every refill has stood across a boundary: the standing supply counts");
    }
}
