// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StableBase, StableViews} from "../utils/StableKit.sol";
import {StableModule} from "../../src/peg/StableModule.sol";
import {ERC4626Adapter} from "../../src/peg/ERC4626Adapter.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {Gov} from "../utils/Gov.sol";

using StableViews for StableModule;

/// SET_YIELD and the old vault. History: a review before wave 7 (D1): SET_YIELD's apply (then anyone's, in
/// a block they picked) withdrew the old vault's `assets()` as read; a one-block dip brought part home and stranded the rest.
/// The fix refused the apply while the old vault read under `booked`, with abandonVault + recover for a real loss.
/// THE STRUCTURE PASS replaces all of it. PROPERTY: a change of the yield source never calls or reads the
/// old vault, so its outcome depends on the module's own books alone:
///  - to another adapter: lands iff less than one unit of the stable is booked (dust is dropped), else Impaired;
///  - to no adapter: lands iff the share is 0 (or only dust is booked) and drops the record of what is booked;
///  - whatever the old vault reads or does at that moment (a dip, a pushed-up read, a gain, views reverting, withdrawals
///    reverting, a real loss), nothing is brought home in part and nothing else is written.
/// CONVERTED: test_D1_control_ordinaryBlockBringsEverythingHome -> test_D1_control_emptiedThenSwitched (bringing home is
/// anyone's rebalance now, not the apply); test_D1_setYieldAtADipIsRefused + testFuzz_D1_oldVaultReadAtApply ->
/// testFuzz_D1_theOldVaultCannotShapeTheSwitch; test_D1_realLossLeavesByAbandonAndRecover -> test_D1_realLossLeavesByTheDrop;
/// test_D1_roundingGapIsCuredByDust -> test_D1_roundingDustDoesNotHoldTheSwitch (no dust needs sending: dust is dropped).
contract FramingR1StableExitTest is StableBase {
    ERC4626Adapter next;

    function setUp() public {
        _setUpStable();
        next = new ERC4626Adapter(address(mod), IERC4626(address(vault)));
    }

    function _bad() internal view returns (uint256 b) {
        (b,) = hub.lossOf(address(mod));
    }

    function _state() internal view returns (bytes32) {
        return keccak256(abi.encode(mod.leg(1), _bad(), _hubOutstanding(), usds.balanceOf(address(mod)), usd.balanceOf(address(mod))));
    }

    function _switch() internal view returns (bytes memory) {
        return abi.encode(SET_YIELD | 1, address(next), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(2_000));
    }

    /// The USDS leg with 30,000 in the old vault and 10,000 idle, a SET_YIELD to `next` matured.
    function _matured() internal returns (uint256 booked) {
        _mint(alice, address(usds), 40_000e18);
        mod.rebalance(address(usds));
        _propose(_switch());
        _pass(48 hours);
        booked = mod.leg(1).booked;
        assertEq(booked, 30_000e18);
    }

    /// @dev The old vault misbehaves in one of the ways a vault can.
    function _trouble(uint256 mode, uint256 x) internal {
        mode %= 7;
        if (mode == 0) vault.setUnits(10_000 - bound(x, 1, 9_999), 10_000); // a dip of the read
        else if (mode == 1) vault.setUnits(10_000 + bound(x, 1, 10_000), 10_000); // a read pushed up
        else if (mode == 2) vault.accrue(bound(x, 1, 10_000_000e18)); // a real gain
        else if (mode == 3) vault.setBlind(true);
        else if (mode == 4) vault.setStuck(true);
        else if (mode == 5) vault.lose(bound(x, 1, 50_000_000e18)); // a real loss
        // 6: an ordinary block
    }

    function test_D1_control_emptiedThenSwitched() public {
        _matured();
        uint256 r = mod.reserve(address(usds));
        Gov.strangerCannotExec(address(mod), SET_YIELD | 1);
        vm.prank(governor);
        mod.lowerYield(1, 0);
        vm.prank(stranger);
        mod.rebalance(address(usds)); // anyone brings it home
        assertEq(adapter.assets(), 0, "the old adapter is emptied");
        Gov.exec(address(mod), SET_YIELD | 1);
        mod.poke(address(usds));
        assertEq(mod.leg(1).adapter, address(next));
        assertEq(mod.reserve(address(usds)), r, "the reserve came home whole");
        assertEq(_bad(), 0, "no loss");
        assertFalse(mod.leg(1).halted, "open");
    }

    /// While something is booked the switch is refused whatever the old vault reads or does, and writes nothing; once the
    /// books are empty it lands whatever the old vault reads or does, and moves nothing.
    function testFuzz_D1_theOldVaultCannotShapeTheSwitch(uint256 mode, uint256 x, bool emptied) public {
        _matured();
        if (emptied) {
            vm.prank(governor);
            mod.lowerYield(1, 0);
            mod.rebalance(address(usds));
            assertEq(mod.leg(1).booked, 0);
        }
        _trouble(mode, x);
        bytes32 before = _state();
        uint256 idle = usds.balanceOf(address(mod));
        uint256 old = usds.balanceOf(address(vault));
        if (!emptied) {
            vm.expectRevert(StableModule.Impaired.selector);
            Gov.exec(address(mod), SET_YIELD | 1);
            assertEq(_state(), before, "a refused switch wrote something");
        } else {
            Gov.exec(address(mod), SET_YIELD | 1);
            assertEq(mod.leg(1).adapter, address(next));
            assertEq(mod.leg(1).booked, 0);
            assertEq(mod.leg(1).yieldBps, 7_500);
        }
        assertEq(usds.balanceOf(address(mod)), idle, "the switch moved the stable");
        assertEq(usds.balanceOf(address(vault)), old, "the switch called the old vault");
        assertEq(_bad(), 0);
        assertFalse(mod.leg(1).halted);
    }

    /// The drop (no adapter): refused while the share is above 0, then lands whatever the old vault does; the record of
    /// what was booked goes, nothing moves, the reserve stops counting it.
    function testFuzz_D1_theDropNeverCallsTheVault(uint256 mode, uint256 x) public {
        _mint(alice, address(usds), 40_000e18);
        mod.rebalance(address(usds));
        bytes memory drop = abi.encode(SET_YIELD | 1, address(0), uint16(0), uint16(2_500), uint128(10_000e18), uint16(0));
        _propose(drop);
        _pass(48 hours);
        _trouble(mode, x);
        bytes32 before = _state();
        vm.expectRevert(StableModule.Impaired.selector);
        Gov.exec(address(mod), SET_YIELD | 1); // the share is still 7,500
        assertEq(_state(), before);
        vm.prank(governor);
        mod.lowerYield(1, 0);
        uint256 idle = usds.balanceOf(address(mod));
        uint256 old = usds.balanceOf(address(vault));
        Gov.exec(address(mod), SET_YIELD | 1);
        assertEq(mod.leg(1).adapter, address(0));
        assertEq(mod.leg(1).booked, 0);
        assertEq(usds.balanceOf(address(mod)), idle);
        assertEq(usds.balanceOf(address(vault)), old, "the drop called the old vault");
        assertEq(mod.reserve(address(usds)), idle, "the reserve counts idle alone");
        assertEq(_bad(), 0, "the drop reports nothing itself");
    }

    /// A real loss in the old vault: anyone's rebalance brings home what the vault releases; the switch to another vault is
    /// refused while the lost part is booked; the Safe drops it (no adapter), poke reports the shortfall that now stands on
    /// the books, and a SET_YIELD from no vault lands.
    function test_D1_realLossLeavesByTheDrop() public {
        _matured();
        vault.lose(1_000_000e18); // ~1% of the vault: the module's 30,000 read ~29,700
        vm.prank(governor);
        mod.lowerYield(1, 0);
        mod.rebalance(address(usds));
        uint256 left = mod.leg(1).booked;
        assertApproxEqAbs(left, 300e18, 5e18, "the lost part stays booked");
        vm.expectRevert(StableModule.Impaired.selector);
        Gov.exec(address(mod), SET_YIELD | 1);
        vm.startPrank(governor);
        Gov.tlOf(address(mod)).cancelAll(address(mod));
        uint256 drop = Gov.tlOf(address(mod)).queue(address(mod), abi.encode(SET_YIELD | 1, address(0), uint16(0), uint16(2_500), uint128(10_000e18), uint16(0)));
        vm.stopPrank();
        _pass(48 hours);
        Gov.execId(address(mod), drop);
        assertEq(mod.leg(1).adapter, address(0));
        assertEq(mod.leg(1).booked, 0);
        assertFalse(mod.leg(1).halted, "the drop closes nothing");
        mod.poke(address(usds));
        assertApproxEqAbs(_bad(), left, 50e18, "the shortfall on the books, less what the leg owned, reported once");
        assertTrue(mod.leg(1).halted, "a reported loss closes the leg (REOPEN, 48 h, once the row owes nothing)");
        _govern(_switch());
        assertEq(mod.leg(1).adapter, address(next), "a new vault from none");
        assertTrue(_backed(address(usds)));
    }

    /// Rounding: a vault with a share price over 1 that does not accrue reads a unit or two under `booked` after a deposit,
    /// so a full withdrawal leaves that dust booked. Under one unit of the stable it does not hold the switch.
    function test_D1_roundingDustDoesNotHoldTheSwitch() public {
        vault.accrue(33_333_333e18); // share price ~1.333, and it never moves again (no accrual in this mock)
        _mint(alice, address(usds), 40_003e18);
        mod.rebalance(address(usds));
        _propose(_switch());
        _pass(48 hours);
        uint256 booked = mod.leg(1).booked;
        uint256 read = adapter.assets();
        assertLt(read, booked, "rounding: the read is under booked");
        assertLe(booked - read, 2, "by at most two units");
        vm.prank(governor);
        mod.lowerYield(1, 0);
        mod.rebalance(address(usds));
        uint256 dust = mod.leg(1).booked;
        assertGt(dust, 0, "the dust stays booked");
        assertLt(dust, 1e18);
        Gov.exec(address(mod), SET_YIELD | 1);
        assertEq(mod.leg(1).adapter, address(next));
        assertEq(mod.leg(1).booked, 0);
        mod.poke(address(usds));
        assertEq(_bad(), 0, "no loss");
        assertFalse(mod.leg(1).halted, "open");
    }
}
