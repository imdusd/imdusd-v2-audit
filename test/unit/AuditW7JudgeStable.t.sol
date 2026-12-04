// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {StableModule} from "../../src/peg/StableModule.sol";
import {IStableModule} from "../../src/peg/IStableModule.sol";
import {ERC4626Adapter} from "../../src/peg/ERC4626Adapter.sol";
import {IMinterHub} from "../../src/hub/IMinterHub.sol";
import {StableBase, StableViews, TroubleVault} from "../utils/StableKit.sol";
import {FixReviewD2StableGasTest} from "./FixReviewD2StableGas.t.sol";

/// Wave-7 swarm audit, panel 2 (stable module exit path), judge job dcd31c11-b5c5-4adc-b2ab-4faaa50f4e1b. Each regression
/// fails before the fix and passes after the fix; `test_known_*` pin a stated bound (pass on both).
contract AuditW7JudgeStableTest is StableBase {
    using StableViews for StableModule;

    function setUp() public {
        _setUpStable();
    }

    // ------------------------------------------------------------------ M1: rebalance guards the VAULT, not only the leg

    /// P4 (judge M1 a): the vault reads 5% under `booked` while the leg's owned value keeps R >= minted. A stranger's
    /// rebalance must not top the losing vault back up.
    function test_M1_rebalanceNeverDepositsIntoAVaultReadingUnderBooked() public {
        _mint(alice, address(usds), 40_000e18);
        usds.mint(address(mod), 5_000e18); // owned value (fees, toll, yield)
        mod.rebalance(address(usds)); // 33,750 into the vault
        vault.lose(vault.totalAssets() * 5 / 100); // every share loses 5%
        _mint(bob, address(usds), 8_000e18); // still open: R >= minted thanks to the owned value
        StableModule.Leg memory l0 = mod.leg(1);
        assertLt(adapter.assets() + 1_000e18, l0.booked, "setup: the vault reads well under booked");
        assertFalse(l0.halted, "setup: nothing halted the leg");
        vm.prank(stranger);
        try mod.rebalance(address(usds)) {} catch {}
        assertLe(mod.leg(1).booked, l0.booked, "P4: reserve moved into a vault that reads short of what was put in");
    }

    /// P4 (judge M1 b): the vault holds part of the reserve and releases nothing now (maxWithdraw 0): the deposit branch
    /// moves nothing more into it.
    function test_M1_rebalanceNeverDepositsIntoAVaultReleasingNothing() public {
        _mint(alice, address(usds), 40_000e18);
        mod.rebalance(address(usds)); // idle 10,000, vault 30,000
        _mint(alice, address(usds), 8_000e18);
        vault.setGate(0);
        assertFalse(mod.mintOpen(address(usds)), "setup: the module itself calls this vault unsound");
        uint256 idle = usds.balanceOf(address(mod));
        vm.prank(stranger);
        vm.expectRevert(StableModule.Impaired.selector);
        mod.rebalance(address(usds));
        assertEq(usds.balanceOf(address(mod)), idle, "idle stays liquid");
    }

    /// J1 kept (the vault-level checks above do not cover it): a leg the Safe closed with a sound vault does not feed it.
    function test_J1_closedLegNeverFeedsASoundVault() public {
        _mint(alice, address(usds), 40_000e18);
        mod.rebalance(address(usds));
        _mint(alice, address(usds), 8_000e18);
        vm.prank(governor);
        mod.close(1);
        uint256 idle = usds.balanceOf(address(mod));
        vm.prank(stranger);
        vm.expectRevert(StableModule.Impaired.selector);
        mod.rebalance(address(usds));
        assertEq(usds.balanceOf(address(mod)), idle);
    }

    /// Liveness: an honest vault one unit under booked (previewRedeem rounds down) still takes deposits, and the withdraw
    /// branch stays open on a short vault.
    function test_M1_roundingAndTheWithdrawBranchStayOpen() public {
        vault.accrue(3_333_333e18); // share price > 1: a deposit reads a unit under booked
        _mint(alice, address(usds), 20_000e18);
        mod.rebalance(address(usds));
        _mint(alice, address(usds), 20_000e18);
        assertLe(adapter.assets(), mod.leg(1).booked, "the read is at or under booked by rounding");
        mod.rebalance(address(usds)); // deposits: a rounding gap is not a loss
        vault.lose(vault.totalAssets() / 50);
        vm.prank(governor);
        mod.lowerYield(1, 0);
        mod.rebalance(address(usds)); // the withdraw branch brings it home
        assertLe(adapter.assets(), 1, "the withdraw branch emptied the short vault");
    }

    // ------------------------------------------------------------------ M2: abandonVault names the vault it drops

    /// C13 (judge M2): a matured SET_YIELD applied by a stranger in front of the Safe's abandonVault must not make the Safe
    /// abandon the sound successor. Tries the new form abandonVault(index, adapter) first (the call names the old vault).
    function test_M2_abandonVaultMeantForTheOldVaultNeverDropsTheSuccessor() public {
        _mint(alice, address(usds), 40_000e18);
        mod.rebalance(address(usds)); // vault 1 holds 30,000
        TroubleVault v2 = new TroubleVault(IERC20(address(usds)));
        usds.mint(address(this), 100_000_000e18);
        usds.approve(address(v2), type(uint256).max);
        v2.deposit(100_000_000e18, address(0xbeef));
        ERC4626Adapter a2 = new ERC4626Adapter(address(mod), IERC4626(address(v2)));
        _propose(abi.encode(SET_YIELD | 1, address(a2), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(2_000)));
        _pass(48 hours + 1);
        // In front of the Safe's transaction: anyone applies the matured switch and rebalances into the new vault.
        vm.startPrank(stranger);
        mod.applyPending(SET_YIELD | 1);
        mod.rebalance(address(usds));
        vm.stopPrank();
        uint256 minted = mod.mintedOf(address(usds));
        assertGt(a2.assets(), 29_000e18, "setup: the successor holds the reserve");
        vm.prank(governor);
        (bool ok,) = address(mod).call(abi.encodeWithSignature("abandonVault(uint256,address)", 1, address(adapter)));
        if (!ok) {
            vm.prank(governor);
            (ok,) = address(mod).call(abi.encodeWithSignature("abandonVault(uint256)", 1)); // the form before the fix
            assertTrue(ok);
        }
        assertEq(mod.strandedOf(address(a2)), 0, "the sound successor was abandoned");
        assertEq(mod.leg(1).adapter, address(a2), "the successor stays listed");
        assertFalse(mod.leg(1).halted, "the leg stays open");
        assertEq(mod.mintedOf(address(usds)), minted, "no loss reported to the hub");
    }

    // ------------------------------------------------------------------ L6: a refused vault is not pulled again by exits

    /// C3 / P1 (judge L6): against a short-paying vault the refused exit (returns 0) cannot be repeated by a stranger with no
    /// imdUSD: the leg pays the vault's shortfall at most once.
    function test_L6_refusedExitCannotBeRepeatedAgainstAShortPayingVault() public {
        _mint(alice, address(usds), 40_000e18);
        usds.mint(address(mod), 10e18);
        mod.rebalance(address(usds)); // idle 10,010, vault 30,000
        vault.setShortBy(100e18);
        assertEq(usd.balanceOf(stranger), 0);
        vm.prank(stranger);
        assertEq(mod.redeem{gas: 8_000_000}(address(usds), 35_000e18, type(uint256).max, stranger), 0);
        uint256 r1 = mod.reserve(address(usds));
        assertTrue(mod.leg(1).halted, "the short pay halted the leg");
        for (uint256 i; i < 4; ++i) {
            vm.prank(stranger);
            try mod.redeem{gas: 8_000_000}(address(usds), 35_000e18, type(uint256).max, stranger) returns (uint256 o) {
                assertEq(o, 0);
            } catch {}
        }
        assertEq(mod.reserve(address(usds)), r1, "each repeat paid the vault's shortfall again");
    }

    /// The vault's reserve still comes home: lowerYield(0) + anyone's rebalance (one pull); REOPEN lets exits pull again.
    function test_L6_aRefusedVaultStillComesHomeAndReopenClearsIt() public {
        _mint(alice, address(usds), 40_000e18);
        mod.rebalance(address(usds));
        vault.setStuck(true);
        vm.prank(stranger);
        assertEq(mod.redeem{gas: 8_000_000}(address(usds), 35_000e18, type(uint256).max, stranger), 0);
        assertTrue(mod.leg(1).halted);
        vault.setStuck(false);
        // an exit idle can serve is served from idle; the vault is not called
        uint256 got = _redeem(alice, address(usds), 5_000e18);
        assertGt(got, 4_900e18);
        vm.prank(governor);
        mod.lowerYield(1, 0);
        mod.rebalance(address(usds));
        assertEq(mod.leg(1).booked, 0, "everything came home in one pull");
        _govern(abi.encode(REOPEN | 1));
        assertFalse(mod.leg(1).halted);
    }

    /// A REVIEW, FR3 (L6): the automatic cut to 0 did not drop a pending SET_YIELD of the leg (every instant tightening drops
    /// the change that would undo it; `_report` drops only REOPEN). A SET_YIELD proposed before the refusal (here: a rate
    /// change for the same vault), applied by a stranger after it, restored the share: the free repeat came back once per
    /// apply. Fixed: the cut drops it (as `lowerYield(i, 0)`), so the stranger's apply finds nothing pending.
    function test_FR_L6_pendingSetYieldRestoresTheCutShare() public {
        _mint(alice, address(usds), 40_000e18);
        usds.mint(address(mod), 10e18);
        mod.rebalance(address(usds));
        _propose(abi.encode(SET_YIELD | 1, address(adapter), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(2_500)));
        vault.setShortBy(100e18);
        vm.prank(stranger);
        assertEq(mod.redeem{gas: 8_000_000}(address(usds), 35_000e18, type(uint256).max, stranger), 0);
        assertEq(mod.leg(1).yieldBps, 0, "cut to 0");
        uint256 r1 = mod.reserve(address(usds));
        _pass(48 hours);
        (, uint256 eta) = mod.pendingOf(SET_YIELD | 1);
        assertEq(eta, 0, "the cut dropped the pending SET_YIELD");
        assertEq(mod.leg(1).yieldBps, 0);
        vm.prank(stranger);
        try mod.applyPending(SET_YIELD | 1) {} catch {}
        vm.prank(stranger);
        try mod.redeem{gas: 8_000_000}(address(usds), 35_000e18, type(uint256).max, stranger) returns (uint256) {} catch {}
        assertEq(mod.reserve(address(usds)), r1, "a stranger's apply of the pending SET_YIELD restored the share: the leg paid the shortfall again");
    }

    /// FR3: the automatic cut is announced as YieldSet (share 0, the leg's other fields unchanged), like `lowerYield`.
    function test_FR_L6_automaticCutEmitsYieldSet() public {
        _mint(alice, address(usds), 40_000e18);
        mod.rebalance(address(usds));
        vault.setStuck(true);
        StableModule.Leg memory l = mod.leg(1);
        vm.expectEmit(true, false, false, true, address(mod));
        emit StableModule.YieldSet(1, l.adapter, 0, l.idleBps, l.idleFloor, l.maxYieldBps);
        vm.prank(stranger);
        assertEq(mod.redeem{gas: 8_000_000}(address(usds), 35_000e18, type(uint256).max, stranger), 0);
    }

    /// Fuzz FR3: whatever SET_YIELD for the leg was pending at the refusal (any share, any rate, the same vault),
    /// a short pay or a refusal, and whoever applies whatever is pending at any time after: the cut share stays 0 and the
    /// refused exit, repeated, never charges the leg again, until the Safe proposes anew after the cut.
    function testFuzz_FR_L6_noPendingChangeRestoresTheCut(uint16 y, uint16 rate, bool short_, uint32 wait, bool reopenToo) public {
        _mint(alice, address(usds), 40_000e18);
        usds.mint(address(mod), 10e18);
        mod.rebalance(address(usds));
        y = uint16(bound(y, 1, 8_000));
        rate = uint16(bound(rate, 0, 2_500));
        _propose(abi.encode(SET_YIELD | 1, address(adapter), y, uint16(2_500), uint128(10_000e18), rate));
        if (short_) vault.setShortBy(100e18);
        else vault.setStuck(true);
        vm.prank(stranger);
        assertEq(mod.redeem{gas: 8_000_000}(address(usds), 35_000e18, type(uint256).max, stranger), 0);
        assertEq(mod.leg(1).yieldBps, 0);
        uint256 r1 = mod.reserve(address(usds));
        if (reopenToo) {
            // the Safe's REOPEN alone does not restore the share (refused while the short pay left a shortfall)
            vm.prank(governor);
            try mod.propose(abi.encode(REOPEN | 1)) {} catch {}
        }
        _pass(bound(wait, 0, 10 days));
        vm.startPrank(stranger);
        try mod.applyPending(SET_YIELD | 1) {} catch {}
        try mod.applyPending(REOPEN | 1) {} catch {}
        try mod.redeem{gas: 8_000_000}(address(usds), 35_000e18, type(uint256).max, stranger) returns (uint256) {} catch {}
        vm.stopPrank();
        assertEq(mod.leg(1).yieldBps, 0, "a change pending at the refusal restored the share");
        assertEq(mod.reserve(address(usds)), r1, "the refused exit charged the leg again");
    }

    // ------------------------------------------------------------------ L7: a rate change closes the stretch at the old rate

    /// T11 (judge L7): a raised maxYieldBps applied by a stranger never prices the time before the apply at the new rate.
    function test_L7_raisedRateIsNotRetroactive() public {
        _mint(alice, address(usds), 40_000e18);
        usds.mint(address(mod), 10e18);
        mod.rebalance(address(usds));
        mod.harvest(address(usds));
        _propose(abi.encode(SET_YIELD | 1, address(adapter), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(5_000)));
        _pass(14 days);
        vault.accrue(vault.totalAssets() / 10); // +10%: far above either cap over 14 days
        uint256 b0 = mod.leg(1).booked;
        uint256 s = vm.snapshotState();
        mod.harvest(address(usds));
        uint256 alone = mod.leg(1).booked - b0;
        vm.revertToState(s);
        vm.startPrank(stranger);
        mod.applyPending(SET_YIELD | 1);
        mod.harvest(address(usds));
        vm.stopPrank();
        uint256 applied = mod.leg(1).booked - b0;
        assertGt(alone, 0);
        assertEq(applied, alone, "the raise priced the time before it at the new rate");
    }

    /// T11 at a dip: a stranger applies the raise while the vault reads under booked (nothing to harvest). The time before
    /// the apply is still never priced at the new rate (the apply restarts the clock: safe side, that stretch is not
    /// recognised).
    function test_L7_rateChangeAtADipRestartsTheClock() public {
        _mint(alice, address(usds), 40_000e18);
        mod.rebalance(address(usds));
        mod.harvest(address(usds));
        _propose(abi.encode(SET_YIELD | 1, address(adapter), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(5_000)));
        _pass(14 days);
        vault.accrue(vault.totalAssets() / 10);
        uint256 b0 = mod.leg(1).booked;
        uint256 dip = vault.totalAssets() / 5; // under booked for a block
        vault.lose(dip);
        vm.prank(stranger);
        mod.applyPending(SET_YIELD | 1);
        vault.accrue(dip);
        uint256 rec = mod.harvest(address(usds));
        assertLe(rec, b0 * 2_000 * 14 days / (10_000 * 365 days), "the time before the raise was priced at the new rate");
    }

    // ------------------------------------------------------------------ L8: a dip never throws the allowance away

    /// P8 (judge L8): a harvest at a one-block dip (the vault reads under booked) leaves the elapsed allowance in place.
    function test_L8_harvestAtADipKeepsTheAllowance() public {
        _mint(alice, address(usds), 40_000e18);
        mod.rebalance(address(usds));
        mod.harvest(address(usds));
        _pass(30 days);
        vault.accrue(vault.totalAssets() / 100); // 1% in 30 days: under the 20% a year cap
        uint256 gain = adapter.assets() - mod.leg(1).booked;
        assertGt(gain, 250e18);
        uint256 dip = vault.totalAssets() * 2 / 100;
        vault.lose(dip);
        vm.prank(stranger);
        assertEq(mod.harvest(address(usds)), 0);
        vault.accrue(dip);
        uint256 rec = mod.harvest(address(usds));
        assertGt(rec, gain - 1e18, "the elapsed allowance was thrown away by a harvest at a dip");
    }

    // ------------------------------------------------------------------ info: a view answering under 32 bytes

    /// P8 (judge info): an adapter view that ANSWERS with fewer than 32 bytes is unreadable (the vault counts 0), never a
    /// revert of the caller: an exit idle can serve is served.
    function test_info_shortViewAnswerIsUnreadableNotARevert() public {
        _mint(alice, address(usds), 40_000e18);
        mod.rebalance(address(usds));
        vm.mockCall(address(adapter), abi.encodeWithSignature("assets()"), "");
        vm.prank(alice);
        (bool ok, bytes memory ret) =
            address(mod).call(abi.encodeCall(StableModule.redeem, (address(usds), 1_000e18, 0, alice)));
        assertTrue(ok, "an exit idle can serve reverted on a short view answer");
        assertGt(abi.decode(ret, (uint256)), 990e18);
        assertFalse(mod.mintOpen(address(usds)), "a short answer reads unreadable (minting closed), not as a number");
        assertEq(mod.harvest(address(usds)), 0, "harvest reads it raw too (no revert)");
    }

    // ------------------------------------------------------------------ L4: a vault's own lock (stated, listing rule)

    /// KNOWN (judge L4, stated): a vault whose withdraw a stranger's outer frame can make revert (a lock held across an
    /// external call) is read as a refusal: the leg halts. No on-chain test tells it from a refusal; SET_YIELD's listing
    /// rule excludes such vaults (the operator runbook, not public). Pinned: the halt is written, and nothing is lost.
    function test_known_L4_lockedVaultReadsAsARefusal() public {
        W7LockVault lv = new W7LockVault(IERC20(address(usds)));
        usds.mint(address(this), 100_000_000e18);
        usds.approve(address(lv), type(uint256).max);
        lv.deposit(100_000_000e18, address(0xbeef));
        ERC4626Adapter la = new ERC4626Adapter(address(mod), IERC4626(address(lv)));
        _govern(abi.encode(SET_YIELD | 1, address(la), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(2_000)));
        _mint(alice, address(usds), 40_000e18);
        mod.rebalance(address(usds));
        uint256 r = mod.reserve(address(usds));
        W7Griefer gr = new W7Griefer();
        vm.prank(stranger);
        lv.flash{gas: 9_000_000}(address(gr), abi.encodeCall(W7Griefer.go, (mod, address(usds))));
        assertTrue(mod.leg(1).halted, "stated: the halt is written");
        assertEq(mod.reserve(address(usds)), r, "nothing lost");
    }
}

/// A vault that holds its own lock while it hands control to a caller (a flash loan).
contract W7LockVault is ERC4626 {
    bool public locked;

    constructor(IERC20 a) ERC20("lv", "lv") ERC4626(a) {}

    function flash(address target, bytes calldata data) external {
        locked = true;
        (bool ok,) = target.call(data);
        ok;
        locked = false;
    }

    function _withdraw(address c, address r, address o, uint256 a, uint256 s) internal override {
        require(!locked, "locked");
        super._withdraw(c, r, o, a, s);
    }
}

contract W7GasProbe {
    function redeemErr(StableModule m, address s, uint256 amt, uint256 g) external returns (bytes4 sel) {
        try m.redeem{gas: g}(s, amt, 0, address(this)) {}
        catch (bytes memory e) {
            if (e.length >= 4) sel = bytes4(e);
        }
    }
}

contract W7Griefer {
    function go(StableModule m, address s) external {
        m.redeem(s, type(uint256).max, 0, address(this));
    }
}

/// L5 (judge): PULL_GAS is measured where it matters, below the adapter. The repository's own D2 property at the band the
/// judge found (an honest withdraw measured at the adapter under 4.9M), and the persisted fuzz counterexample.
contract AuditW7JudgeStableGasTest is FixReviewD2StableGasTest {
    /// An honest withdraw measured just under the 4.9M listing rule at the adapter (ample gas) is never starved into a halt:
    /// at the lowest gas limit at which the exit does not revert `PullGas` (the module then holds exactly PULL_GAS at the pull,
    /// the vault two levels down 63/64 of 63/64 of it) and just above. Found by search, so it holds under solc and Solar alike
    /// (the judge measured the halt at a 5,044,000 limit for a 4.88M withdraw under solc).
    function test_L5_noGasLimitStarvesAWithdrawUnderTheListingRule() public {
        ERC4626Adapter a = adapter_();
        heavy.setCost(0);
        uint256 s0 = vm.snapshotState();
        vm.prank(address(mod));
        a.withdraw(10_000e18, address(mod));
        uint256 overhead = vm.lastCallGas().gasTotalUsed;
        vm.revertToState(s0);
        heavy.setCost(4_899_000 - overhead);
        vm.prank(address(mod));
        a.withdraw(10_000e18, address(mod));
        uint256 measured = vm.lastCallGas().gasTotalUsed;
        vm.revertToState(s0);
        heavy.setCost(4_899_000 - overhead);
        assertLt(measured, 4_900_000, "setup: under the listing rule's 4.9M");
        assertGt(measured, 4_880_000, "setup: at the top of it");
        // The lowest gas limit at which the pull is tried with PULL_GAS (below it the exit reverts PullGas): monotonic in g.
        W7GasProbe probe = new W7GasProbe();
        (uint256 lo, uint256 hi) = (4_500_000, 6_500_000);
        while (hi - lo > 200) {
            uint256 mid = (lo + hi) / 2;
            uint256 s = vm.snapshotState();
            bytes4 e = probe.redeemErr(mod, address(usds), 20_000e18, mid);
            vm.revertToState(s);
            if (e == StableModule.PullGas.selector) lo = mid;
            else hi = mid;
        }
        // From there up through the band in which the vault, two levels down, gets less than it needs (D2Caller holds no
        // imdUSD, so only a halt completes: a paid exit reverts in its transferFrom, a starved one reverts PullGas).
        for (uint256 g = hi - 1_000; g <= hi + 80_000; g += 1_000) {
            uint256 s = vm.snapshotState();
            caller.redeem(mod, address(usds), 20_000e18, g);
            assertFalse(mod.leg(1).halted, "a gas limit starved an honest withdraw into a halt");
            vm.revertToState(s);
        }
    }

    /// The persisted counterexample of testFuzz_D2_honestHeavyVaultNeverHalts (cost 4,890,400, rebalance at 5.1M).
    function test_L5_persistedCounterexample() public {
        this.testFuzz_D2_honestHeavyVaultNeverHalts(1_793_390_400, 101_000_000, true);
    }

    function adapter_() internal view returns (ERC4626Adapter) {
        return ERC4626Adapter(mod.leg(1).adapter);
    }
}

// ---------------------------------------------------------------------- L3: the issuer's pause is not the vault's refusal
// The judge's self-contained kit (flow specialist's proof): a pausable stable behind an honest ERC-4626, the hub's arithmetic.

contract W7PausableTok is ERC20 {
    bool public paused;

    constructor() ERC20("T", "T") {}

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }

    function burn(address from, uint256 a) external {
        _burn(from, a);
    }

    function setPaused(bool p) external {
        paused = p;
    }

    function isBlacklisted(address) external pure returns (bool) {
        return false;
    }

    function _update(address f, address t, uint256 v) internal override {
        require(!paused, "paused");
        super._update(f, t, v);
    }
}

contract W7PlainVault is ERC4626 {
    constructor(IERC20 a) ERC20("v", "v") ERC4626(a) {}
}

contract W7Hub {
    W7PausableTok public token;
    uint256 public outstanding;
    uint256 public bad;

    constructor(W7PausableTok t) {
        token = t;
    }

    function mint(address to, uint256 a) external returns (bool) {
        outstanding += a;
        token.mint(to, a);
        return true;
    }

    function burn(uint256 a) external returns (bool) {
        outstanding -= a;
        token.burn(msg.sender, a);
        return true;
    }

    function reportLoss(uint256 a) external returns (uint256 m) {
        m = a > outstanding ? outstanding : a;
        outstanding -= m;
        bad += m;
    }

    function restore(uint256 a) external returns (uint256 m) {
        m = a > bad ? bad : a;
        bad -= m;
        outstanding += m;
    }

    function room(address) external pure returns (uint256) {
        return type(uint256).max;
    }

    function lossOf(address) external view returns (uint256, uint256) {
        return (bad, 0);
    }
}

contract W7Feed {
    uint256 public at;

    constructor() {
        at = block.timestamp;
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, 1e8, at, at, 1);
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        return (id, 1e8, at, at, id);
    }
}

contract AuditW7JudgeStablePauseTest is Test {
    W7PausableTok usd;
    W7PausableTok stable;
    W7PlainVault vault;
    W7Hub hub;
    ERC4626Adapter adapter;
    StableModule mod;
    address alice = address(0xA11CE);
    address stranger = address(0x5712);

    function setUp() public {
        vm.warp(1_700_000_000);
        usd = new W7PausableTok();
        stable = new W7PausableTok();
        hub = new W7Hub(usd);
        W7Feed feed = new W7Feed();
        vault = new W7PlainVault(IERC20(address(stable)));
        stable.mint(address(this), 1e9 ether);
        stable.approve(address(vault), type(uint256).max);
        vault.deposit(1e9 ether, address(0x77));
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        adapter = new ERC4626Adapter(predicted, IERC4626(address(vault)));
        IStableModule.LegConfig[] memory legs = new IStableModule.LegConfig[](1);
        legs[0] = IStableModule.LegConfig({
            stable: address(stable),
            feed: address(feed),
            maxAge: 25 hours,
            bandBps: 100,
            reopenDelay: 6 hours,
            freezeSelector: W7PausableTok.isBlacklisted.selector,
            cap: 1_000_000e18,
            dailyCap: 1_000_000e18,
            target: 25_000e18,
            feeMin: 0.001e18,
            feeMax: 0.005e18,
            mintFeeMax: 0.001e18,
            adapter: address(adapter),
            yieldBps: 7_500,
            idleBps: 2_500,
            idleFloor: 10_000e18,
            maxYieldBps: 2_000
        });
        mod = new StableModule(IERC20(address(usd)), IMinterHub(address(hub)), address(this), legs);
        assertEq(address(mod), predicted);
        vm.warp(block.timestamp + 7 hours);
        stable.mint(alice, 100_000 ether);
        vm.startPrank(alice);
        stable.approve(address(mod), type(uint256).max);
        mod.mint(address(stable), 100_000 ether, 0, alice);
        vm.stopPrank();
        mod.rebalance(address(stable)); // 75,000 into the vault
    }

    /// Soundness (judge L3): a halt is written only when the vault broke its word. The issuer's pause makes the honest
    /// vault's withdraw revert inside the token; a stranger with no imdUSD must not turn that into a standing halt.
    function test_L3_issuerPauseIsNotWrittenAsAVaultRefusal() public {
        assertTrue(mod.mintOpen(address(stable)));
        stable.setPaused(true);
        vm.prank(stranger);
        (bool ok,) = address(mod).call{gas: 10_000_000}(
            abi.encodeCall(StableModule.redeem, (address(stable), type(uint256).max, 0, stranger))
        );
        ok;
        stable.setPaused(false);
        assertEq(adapter.liquid(), adapter.assets(), "the vault releases all it holds");
        assertFalse(mod.leg(0).halted, "a halt was written although the vault did not break its word");
    }

    /// Same through rebalance's withdraw branch.
    function test_L3_issuerPauseViaRebalanceIsNotWritten() public {
        mod.lowerYield(0, 0);
        stable.setPaused(true);
        vm.prank(stranger);
        try mod.rebalance{gas: 10_000_000}(address(stable)) {} catch {}
        stable.setPaused(false);
        assertFalse(mod.leg(0).halted, "a halt was written although the vault did not break its word");
    }

    /// Control: a vault that really refuses while the token moves still halts the leg.
    function test_L3_control_realRefusalStillHalts() public {
        vm.mockCallRevert(address(vault), abi.encodeWithSelector(IERC4626.withdraw.selector), "no");
        vm.prank(stranger);
        assertEq(mod.redeem{gas: 10_000_000}(address(stable), type(uint256).max, 0, stranger), 0);
        assertTrue(mod.leg(0).halted);
    }
}
