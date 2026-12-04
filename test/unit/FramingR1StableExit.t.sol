// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StableBase, StableViews} from "../utils/StableKit.sol";
import {StableModule} from "../../src/peg/StableModule.sol";
import {ERC4626Adapter} from "../../src/peg/ERC4626Adapter.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

using StableViews for StableModule;

/// A review before wave 7, panel 2 (stable exit), defect D1: SET_YIELD's apply (anyone's, in a block they pick) withdrew the
/// old vault's `assets()` as read. A one-block dip of that read brought part home, left the rest in the dropped adapter (not
/// `strandedOf`, so `recover` refused it) and the next `poke` booked it as a hub loss and halted the leg. Fixed: the apply
/// reverts Impaired while the old vault reads below `booked`; a real loss leaves by abandonVault + recover (never a read).
/// Residual (rounding): a vault whose share price is over 1 and does not accrue can read a few units under `booked` after a
/// deposit; the switch then waits until the read is whole again, which anyone can make so with dust (a share sent to the old
/// adapter), as `test_D1_roundingGapIsCuredByDust` shows.
contract FramingR1StableExitTest is StableBase {
    ERC4626Adapter next;

    function setUp() public {
        _setUpStable();
        next = new ERC4626Adapter(address(mod), IERC4626(address(vault)));
    }

    function _bad() internal view returns (uint256 b) {
        (b,) = hub.lossOf(address(mod));
    }

    /// The USDS leg with 30,000 in the old vault and 10,000 idle, a SET_YIELD to `next` matured (anyone may apply it).
    function _matured() internal returns (uint256 booked) {
        _mint(alice, address(usds), 40_000e18);
        mod.rebalance(address(usds));
        _propose(abi.encode(SET_YIELD | 1, address(next), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(2_000)));
        _pass(48 hours);
        booked = mod.leg(1).booked;
        assertEq(booked, 30_000e18);
    }

    /// Control (passes before and after the fix): applied in an ordinary block, everything comes home, no loss.
    function test_D1_control_ordinaryBlockBringsEverythingHome() public {
        _matured();
        uint256 r = mod.reserve(address(usds));
        vm.prank(stranger);
        mod.applyPending(SET_YIELD | 1);
        mod.poke(address(usds));
        assertEq(adapter.assets(), 0, "the old adapter is emptied");
        assertEq(mod.leg(1).adapter, address(next));
        assertEq(mod.reserve(address(usds)), r, "the reserve came home whole");
        assertEq(_bad(), 0, "no loss");
        assertFalse(mod.leg(1).halted, "open");
    }

    /// Regression (fails before the fix): a stranger applying in the block the old vault's read dips is refused; the next block
    /// it lands and brings everything home, no loss, the leg open.
    function test_D1_setYieldAtADipIsRefused() public {
        _matured();
        uint256 r = mod.reserve(address(usds));
        vault.setUnits(1, 2); // for one block the vault's previewRedeem reads half
        vm.prank(stranger);
        vm.expectRevert(StableModule.Impaired.selector);
        mod.applyPending(SET_YIELD | 1);
        vault.setUnits(1, 1); // the dip is over
        vm.prank(stranger);
        mod.applyPending(SET_YIELD | 1);
        mod.poke(address(usds));
        assertEq(adapter.assets(), 0, "nothing left in the dropped adapter");
        assertEq(mod.reserve(address(usds)), r, "the reserve came home whole");
        assertEq(_bad(), 0, "no loss reported");
        assertFalse(mod.leg(1).halted, "the leg stays open");
    }

    /// The old vault's read at apply, fuzzed: a dip of any size (1 bp .. 99.99%) is refused Impaired and moves nothing; an
    /// exact read and a real gain land and bring at least `booked` home with no loss; a read pushed ABOVE what the shares
    /// redeem for makes the withdraw revert (the apply waits: griefing only, never a loss).
    function testFuzz_D1_oldVaultReadAtApply(uint256 mode, uint256 x) public {
        uint256 booked = _matured();
        uint256 r = mod.reserve(address(usds));
        uint256 idle = usds.balanceOf(address(mod));
        mode %= 4;
        if (mode == 0) {
            vault.setUnits(10_000 - bound(x, 1, 9_999), 10_000); // a dip
            vm.prank(stranger);
            vm.expectRevert(StableModule.Impaired.selector);
            mod.applyPending(SET_YIELD | 1);
            assertEq(mod.leg(1).adapter, address(adapter), "nothing switched");
            assertEq(mod.leg(1).booked, booked, "nothing moved");
            assertEq(usds.balanceOf(address(mod)), idle);
            return;
        }
        if (mode == 3) {
            vault.setUnits(10_000 + bound(x, 1, 10_000), 10_000); // a read pushed up for a block
            vm.prank(stranger);
            vm.expectPartialRevert(bytes4(keccak256("ERC4626ExceededMaxWithdraw(address,uint256,uint256)"))); // the pushed-up read cannot be withdrawn
            mod.applyPending(SET_YIELD | 1);
            assertEq(mod.leg(1).adapter, address(adapter), "nothing switched");
            return;
        }
        if (mode == 2) vault.accrue(bound(x, 1, 10_000_000e18)); // a real gain, any size
        uint256 all = adapter.assets();
        assertGe(all, booked);
        vm.prank(stranger);
        mod.applyPending(SET_YIELD | 1);
        assertEq(mod.leg(1).adapter, address(next));
        assertEq(usds.balanceOf(address(mod)), idle + all, "the whole read came home");
        assertLe(adapter.assets(), 1, "at most a rounding unit left behind");
        mod.poke(address(usds));
        assertGe(mod.reserve(address(usds)), r, "no reserve lost");
        assertEq(_bad(), 0, "no loss");
        assertFalse(mod.leg(1).halted, "open");
    }

    /// A real loss in the old vault: the switch is refused; the Safe drops the vault (abandonVault, instant), anyone recovers
    /// what it releases, and a SET_YIELD from no vault lands. The shortfall is reported once, by abandonVault.
    function test_D1_realLossLeavesByAbandonAndRecover() public {
        _matured();
        vault.lose(1_000_000e18); // ~1% of the vault: the module's 30,000 read ~29,700
        vm.expectRevert(StableModule.Impaired.selector);
        mod.applyPending(SET_YIELD | 1);
        _abandon(1);
        assertTrue(mod.leg(1).halted, "the abandon halts the leg");
        uint256 got = mod.recover(address(adapter));
        assertGt(got, 29_000e18, "recover brings the vault's part home without trusting a read");
        assertEq(mod.leg(1).adapter, address(0));
        _govern(abi.encode(SET_YIELD | 1, address(next), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(2_000)));
        assertEq(mod.leg(1).adapter, address(next), "a new vault from none");
    }

    /// Residual: a vault with a share price over 1 that does not accrue reads a unit or two under `booked` after a deposit,
    /// and the switch is refused while it does. Dust makes the read whole (here: vault shares sent to the old adapter, as
    /// anyone may), and the switch lands with no loss.
    function test_D1_roundingGapIsCuredByDust() public {
        vault.accrue(33_333_333e18); // share price ~1.333, and it never moves again (no accrual in this mock)
        _mint(alice, address(usds), 40_003e18);
        mod.rebalance(address(usds));
        _propose(abi.encode(SET_YIELD | 1, address(next), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(2_000)));
        _pass(48 hours);
        uint256 booked = mod.leg(1).booked;
        uint256 read = adapter.assets();
        emit log_named_uint("booked - read (units)", booked - read);
        assertLt(read, booked, "rounding: the read is under booked");
        assertLe(booked - read, 2, "by at most two units");
        vm.expectRevert(StableModule.Impaired.selector);
        mod.applyPending(SET_YIELD | 1);
        vm.prank(address(0xbeef)); // any holder of the vault's shares
        vault.transfer(address(adapter), 3);
        assertGe(adapter.assets(), booked);
        vm.prank(stranger);
        mod.applyPending(SET_YIELD | 1);
        mod.poke(address(usds));
        assertEq(_bad(), 0, "no loss");
        assertFalse(mod.leg(1).halted, "open");
    }
}
