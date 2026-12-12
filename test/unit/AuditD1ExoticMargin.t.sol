// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LedgerCommon} from "../../src/common/LedgerCommon.sol";
import {stdStorage, StdStorage} from "forge-std/Test.sol";
import {HubBase} from "../utils/HubBase.sol";
import {LedgerBase} from "../../src/LedgerBase.sol";
import {Governed} from "../../src/Governed.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {Gov} from "../utils/Gov.sol";

/// A governance decision after an internal review.
/// PROPERTIES. (1) An exotic hub loss brakes core borrowing only past the hub reserve plus the exotic margin: at
/// reserve + margin + allowed it does not, one unit more it does. (2) The margin only ever ignores EXOTIC losses (bounded by
/// the hub's exotic cap): a non-exotic row's loss (the stable module) brakes as before, whatever the margin. (3) Core bad
/// debt brakes at once, whatever the margin. (4) Raising the margin is 48 h, lowering instant and never reverting.
/// (`Ledger.unbacked()`, the alerting figure, still reads every loss.)
contract AuditD1ExoticMarginTest is HubBase {
    using stdStorage for StdStorage;

    uint256 constant MARGIN = 10_000e18;

    function setUp() public {
        _setUpHub();
        _borrow(alice, 100e18, 100_000e18); // core debt
        uint8 k = params.SET_EXOTIC_MARGIN();
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, MARGIN));
        vm.warp(vm.getBlockTimestamp() + 48 hours - 1);
        vm.expectPartialRevert(bytes4(keccak256("TooEarly(uint256)")));
        Gov.exec(address(params), k); // a raise waits 48 h
        _pass(1);
        Gov.exec(address(params), k);
        assertEq(params.exoticMargin(), MARGIN);
        house.mint(address(house), 50_000e18); // the exotic row's outstanding
        mod.mint(address(mod), 50_000e18); // the non-exotic row's
        _pass(3 hours); // wave-6 hub J3: the brake divides by the STANDING supply (feeBase), so let the setup supply stand
    }

    function _allowed() internal view returns (uint256) {
        return usd.feeBase() * params.unbackedBrake() / 1e18;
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

    function test_exoticLossBrakesOnlyPastReservePlusMargin() public {
        uint256 reserve = 2_000e18;
        house.pay(reserve); // the house's interest share in the hub reserve
        house.report(reserve); // the reserve takes the first loss (burned: hub bad 0)
        assertEq(hub.unbacked(), 0, "past the reserve only");
        (uint256 owed,) = hub.lossOf(address(house));
        assertEq(owed, reserve, "the house still owes what the reserve paid (its own brake reads it)");
        uint256 edge = MARGIN + _allowed();
        house.report(edge);
        assertGt(ledger.unbacked(), 0, "the alert figure still reads it");
        assertTrue(_canBorrow(), "at reserve + margin + allowed: not braked");
        house.report(50e18); // one step past it (the borrow above does not raise `allowed`: it has not stood a bucket)
        assertFalse(_canBorrow(), "past reserve + margin + allowed: braked");
    }

    function test_nonExoticLossIgnoresTheMargin() public {
        mod.report(_allowed() + 100e18);
        assertFalse(_canBorrow(), "a stable-module loss brakes as before");
    }

    /// A Safe MARK on an exotic row is an exotic loss too (hub.exoticUnbacked counts max(bad, min(mark, used))): inside the
    /// margin it does not brake, past it it does.
    function test_safeMarkOnAnExoticRowIsInsideTheMargin() public {
        uint256 i = hub.indexOf(address(house)) - 1;
        vm.prank(governor);
        hub.markLoss(i, uint128(5_000e18));
        assertEq(hub.exoticUnbacked(), 5_000e18, "a mark on an exotic row is an exotic loss");
        assertGt(ledger.unbacked(), 0, "the alert figure reads the mark");
        assertTrue(_canBorrow(), "a mark inside the margin: not braked");
        uint128 past = uint128(MARGIN + _allowed() + 1_000e18);
        vm.prank(governor);
        hub.markLoss(i, past);
        assertFalse(_canBorrow(), "a mark past the margin: braked");
    }

    function test_coreBadDebtBrakesAtOnce() public {
        uint256 cover = usd.balanceOf(ledger.treasury()); // the Treasury's imdUSD offsets core bad debt first
        stdstore.target(address(ledger)).sig("totalBadDebt()").checked_write(cover + _allowed() + 100e18);
        assertFalse(_canBorrow(), "core bad debt brakes whatever the margin");
    }

    function test_marginLowersInstantlyAndNeverReverts() public {
        house.report(5_000e18);
        assertTrue(_canBorrow());
        vm.startPrank(governor);
        params.lowerExoticMargin(MARGIN * 2); // above: a no-op
        assertEq(params.exoticMargin(), MARGIN);
        params.lowerExoticMargin(0);
        vm.stopPrank();
        assertEq(params.exoticMargin(), 0);
        assertFalse(_canBorrow(), "no margin: the exotic loss past the reserve brakes");
        vm.prank(stranger);
        vm.expectRevert(Governed.NotGovernor.selector);
        params.lowerExoticMargin(0);
    }

    function test_marginOverTheBound() public {
        uint256 maxM = params.MAX_EXOTIC_MARGIN();
        uint8 k = params.SET_EXOTIC_MARGIN();
        vm.prank(governor);
        vm.expectRevert(bytes4(keccak256("OutOfBounds()")));
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, maxM + 1));
    }
}
