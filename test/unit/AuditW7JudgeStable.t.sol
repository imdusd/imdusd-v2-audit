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
import {Gov} from "../utils/Gov.sol";
import {Timelock} from "../../src/gov/Timelock.sol";

/// Wave-7 swarm audit, panel 2 (stable module exit path), judge job dcd31c11-b5c5-4adc-b2ab-4faaa50f4e1b.
/// THE STRUCTURE PASS (the vault path is stateless) changed what several findings are about:
///  M1, L7, L8, the info test: unchanged (the deposit guards, the harvest clock, the raw view read are kept).
///  M2 (abandonVault names its vault): abandonVault is removed. CONVERTED to the same property on its replacement, the
///      SET_YIELD drop: test_M2_aDropMeantForTheOldVaultNeverDropsTheSuccessor.
///  L6 (a refused exit charged the leg on every repeat; the fix cut the share to 0): a vault that pays short now reverts the
///      exit, so there is nothing to repeat and no cut. CONVERTED: test_L6_refusedExitNeverChargesTheLeg,
///      test_L6_aVaultThatPaysAgainNeedsNoAct, testFuzz_L6_noRefusalEverChargesOrMarksTheLeg. DELETED:
///      test_FR_L6_pendingSetYieldRestoresTheCutShare, test_FR_L6_automaticCutEmitsYieldSet (no automatic cut exists).
///  L4 (KNOWN: a vault's own lock read as a refusal halted the leg): no longer a known issue; CONVERTED:
///      test_L4_lockedVaultWritesNothing.
///  L5 (PULL_GAS measured two levels down): the gas floor is removed. DELETED AuditW7JudgeStableGasTest (2 tests); the
///      property that replaces it (no gas limit changes an outcome) is FixReviewD2StableGas.t.sol.
///  L3 (the issuer's pause must not be written as a refusal): nothing is written for any failed pull. CONVERTED in
///      AuditW7JudgeStablePauseTest; its control (a real refusal still halts) now asserts a real refusal writes nothing.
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

    // ------------------------------------------------------------------ M2: a drop never takes the successor

    /// C13 (judge M2), on the SET_YIELD drop: a drop the Safe queued for the OLD vault, executed after its own switch to a
    /// successor that already holds reserve, is refused (the successor's share is not 0, and its position is not dust); the
    /// successor stays listed and nothing is written off.
    function test_M2_aDropMeantForTheOldVaultNeverDropsTheSuccessor() public {
        _mint(alice, address(usds), 40_000e18);
        mod.rebalance(address(usds)); // vault 1 holds 30,000
        TroubleVault v2 = new TroubleVault(IERC20(address(usds)));
        usds.mint(address(this), 100_000_000e18);
        usds.approve(address(v2), type(uint256).max);
        v2.deposit(100_000_000e18, address(0xbeef));
        ERC4626Adapter a2 = new ERC4626Adapter(address(mod), IERC4626(address(v2)));
        vm.startPrank(governor);
        mod.lowerYield(1, 0);
        uint256 drop = Gov.tlOf(address(mod)).queue(address(mod), abi.encode(SET_YIELD | 1, address(0), uint16(0), uint16(2_500), uint128(10_000e18), uint16(0)));
        uint256 sw = Gov.tlOf(address(mod)).queue(address(mod), abi.encode(SET_YIELD | 1, address(a2), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(2_000)));
        vm.stopPrank();
        _pass(48 hours + 1);
        mod.rebalance(address(usds)); // the old vault pays after all: everything home
        Gov.execId(address(mod), sw); // the Safe switches instead of dropping
        vm.prank(stranger);
        mod.rebalance(address(usds)); // into the successor
        uint256 minted = mod.mintedOf(address(usds));
        assertGt(a2.assets(), 29_000e18, "setup: the successor holds the reserve");
        vm.expectRevert(StableModule.Impaired.selector);
        Gov.execId(address(mod), drop); // the stale drop
        assertEq(mod.leg(1).adapter, address(a2), "the successor stays listed");
        assertGt(mod.leg(1).booked, 29_000e18, "nothing written off");
        assertFalse(mod.leg(1).halted, "the leg stays open");
        assertEq(mod.mintedOf(address(usds)), minted, "no loss reported to the hub");
    }

    // ------------------------------------------------------------------ L6: a refusal never charges the leg

    /// C3 / P1 (judge L6): against a short-paying vault an exit that needs the vault reverts; a stranger with no imdUSD can
    /// repeat it at will and the leg never pays the vault's shortfall, nor is anything marked.
    function test_L6_refusedExitNeverChargesTheLeg() public {
        _mint(alice, address(usds), 40_000e18);
        usds.mint(address(mod), 10e18);
        mod.rebalance(address(usds)); // idle 10,010, vault 30,000
        vault.setShortBy(100e18);
        assertEq(usd.balanceOf(stranger), 0);
        uint256 r0 = mod.reserve(address(usds));
        uint256 inVault = adapter.assets();
        bytes32 leg0 = keccak256(abi.encode(mod.leg(1)));
        for (uint256 i; i < 5; ++i) {
            vm.prank(stranger);
            vm.expectRevert(StableModule.VaultStuck.selector);
            mod.redeem{gas: 8_000_000}(address(usds), 35_000e18, type(uint256).max, stranger);
        }
        assertEq(mod.reserve(address(usds)), r0, "a refused exit paid the vault's shortfall");
        assertEq(keccak256(abi.encode(mod.leg(1))), leg0, "a refused exit wrote to the leg");
        assertEq(adapter.assets(), inVault, "no share was burned for a short payment");
    }

    /// P4: a vault that refused and pays again is used again at once: no halt to lift, no share to restore, no REOPEN.
    function test_L6_aVaultThatPaysAgainNeedsNoAct() public {
        _mint(alice, address(usds), 40_000e18);
        mod.rebalance(address(usds));
        vault.setStuck(true);
        vm.prank(alice);
        vm.expectRevert(bytes("stuck"));
        mod.redeem(address(usds), 35_000e18, 0, alice);
        assertFalse(mod.leg(1).halted);
        assertEq(mod.leg(1).yieldBps, 7_500);
        // an exit idle can serve is served from idle; the vault is not called
        assertGt(_redeem(alice, address(usds), 5_000e18), 4_900e18);
        vault.setStuck(false);
        assertGt(_redeem(alice, address(usds), 30_000e18), 29_800e18, "the same exit lands once the vault pays");
        assertTrue(mod.mintOpen(address(usds)));
        assertEq(Gov.countOf(address(mod)), 0, "no governance act was needed");
    }

    /// Fuzz (lesson 14): whatever SET_YIELD or REOPEN is queued, a short pay or a refusal, any wait, a stranger trying to land
    /// what is queued (refused): the refused exit, repeated, never charges the leg and never marks it; the share stands.
    function testFuzz_L6_noRefusalEverChargesOrMarksTheLeg(uint16 y, uint16 rate, bool short_, uint32 wait, bool reopenToo) public {
        _mint(alice, address(usds), 40_000e18);
        usds.mint(address(mod), 10e18);
        mod.rebalance(address(usds));
        y = uint16(bound(y, 1, 8_000));
        rate = uint16(bound(rate, 0, 2_500));
        _propose(abi.encode(SET_YIELD | 1, address(adapter), y, uint16(2_500), uint128(10_000e18), rate));
        if (reopenToo) _propose(abi.encode(REOPEN | 1));
        if (short_) vault.setShortBy(100e18);
        else vault.setStuck(true);
        uint256 r1 = mod.reserve(address(usds));
        bytes32 leg0 = keccak256(abi.encode(mod.leg(1)));
        vm.prank(stranger);
        (bool ok,) = address(mod).call{gas: 8_000_000}(abi.encodeCall(StableModule.redeem, (address(usds), 35_000e18, type(uint256).max, stranger)));
        assertFalse(ok, "an exit the vault would not pay did not revert");
        _pass(bound(wait, 0, 10 days));
        vm.startPrank(stranger);
        (bool landedY,) = address(Gov.tlOf(address(mod))).call(abi.encodeCall(Timelock.execute, (Gov.idOf(address(mod), SET_YIELD | 1))));
        (bool landedR,) = address(Gov.tlOf(address(mod))).call(abi.encodeCall(Timelock.execute, (Gov.idOf(address(mod), REOPEN | 1))));
        assertFalse(landedY || landedR, "a stranger executed a queued change");
        (ok,) = address(mod).call{gas: 8_000_000}(abi.encodeCall(StableModule.redeem, (address(usds), 35_000e18, type(uint256).max, stranger)));
        assertFalse(ok);
        vm.stopPrank();
        assertEq(keccak256(abi.encode(mod.leg(1))), leg0, "a refusal marked the leg");
        assertEq(mod.reserve(address(usds)), r1, "the refused exit charged the leg");
    }

    // ------------------------------------------------------------------ L7: a rate change closes the stretch at the old rate

    /// T11 (judge L7): a raised maxYieldBps applied by a stranger never prices the time before the apply at the new rate.
    function test_L7_raisedRateIsNotRetroactive() public {
        _mint(alice, address(usds), 40_000e18);
        usds.mint(address(mod), 10e18);
        mod.rebalance(address(usds));
        mod.harvest(address(usds));
        _pass(6 days);
        _propose(abi.encode(SET_YIELD | 1, address(adapter), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(5_000)));
        _pass(8 days);
        vault.accrue(vault.totalAssets() / 10); // +10%: far above either cap over 14 days
        uint256 b0 = mod.leg(1).booked;
        uint256 s = vm.snapshotState();
        mod.harvest(address(usds));
        uint256 alone = mod.leg(1).booked - b0;
        vm.revertToState(s);
        Gov.execNotBy(stranger, address(mod), SET_YIELD | 1);
        vm.startPrank(stranger);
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
        _pass(6 days); // the change is queued so that it lands 14 days after the last harvest, inside its 7-day window
        _propose(abi.encode(SET_YIELD | 1, address(adapter), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(5_000)));
        _pass(8 days);
        vault.accrue(vault.totalAssets() / 10);
        uint256 b0 = mod.leg(1).booked;
        uint256 dip = vault.totalAssets() / 5; // under booked for a block
        vault.lose(dip);
        Gov.execNotBy(stranger, address(mod), SET_YIELD | 1);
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

    // ------------------------------------------------------------------ L4: a vault's own lock

    /// Judge L4 was KNOWN (a vault whose withdraw a stranger's outer frame can make revert, a lock held across an external
    /// call, was read as a refusal and the leg halted). Stateless: the griefer's exit reverts with the vault's lock and
    /// nothing is written. No listing rule is needed for this any more.
    function test_L4_lockedVaultWritesNothing() public {
        W7LockVault lv = new W7LockVault(IERC20(address(usds)));
        usds.mint(address(this), 100_000_000e18);
        usds.approve(address(lv), type(uint256).max);
        lv.deposit(100_000_000e18, address(0xbeef));
        ERC4626Adapter la = new ERC4626Adapter(address(mod), IERC4626(address(lv)));
        vm.prank(governor);
        mod.lowerYield(1, 0);
        _govern(abi.encode(SET_YIELD | 1, address(la), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(2_000)));
        _mint(alice, address(usds), 40_000e18);
        mod.rebalance(address(usds));
        uint256 r = mod.reserve(address(usds));
        bytes32 leg0 = keccak256(abi.encode(mod.leg(1)));
        W7Griefer gr = new W7Griefer();
        vm.prank(alice);
        usd.transfer(address(gr), 35_000e18); // the griefer even holds the imdUSD its exit needs
        vm.prank(stranger);
        lv.flash{gas: 9_000_000}(address(gr), abi.encodeCall(W7Griefer.go, (mod, address(usds))));
        assertEq(keccak256(abi.encode(mod.leg(1))), leg0, "the locked vault's refusal was written");
        assertFalse(mod.leg(1).halted);
        assertEq(mod.reserve(address(usds)), r, "nothing lost");
        assertEq(usd.balanceOf(address(gr)), 35_000e18, "the griefer's exit reverted whole");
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

contract W7Griefer {
    function go(StableModule m, address s) external {
        IERC20(address(m.usd())).approve(address(m), type(uint256).max);
        m.redeem(s, 35_000e18, 0, address(this)); // past idle: needs the (locked) vault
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
        mod = new StableModule(IERC20(address(usd)), IMinterHub(address(hub)), Gov.tl(address(this)), legs);
        assertEq(address(mod), predicted);
        vm.warp(block.timestamp + 7 hours);
        stable.mint(alice, 100_000 ether);
        vm.startPrank(alice);
        stable.approve(address(mod), type(uint256).max);
        mod.mint(address(stable), 100_000 ether, 0, alice);
        vm.stopPrank();
        mod.rebalance(address(stable)); // 75,000 into the vault
    }

    function _state() internal view returns (bytes32) {
        return keccak256(abi.encode(mod.leg(0), hub.outstanding(), hub.bad(), stable.balanceOf(address(mod)), usd.balanceOf(address(mod))));
    }

    /// Soundness (judge L3), stateless: the issuer's pause makes the honest vault's withdraw revert inside the token. An exit
    /// that needs the vault reverts with the token's reason; nothing is written, and it lands again once the pause lifts.
    function test_L3_issuerPauseIsNotWrittenAsAVaultRefusal() public {
        assertTrue(mod.mintOpen(address(stable)));
        bytes32 before = _state();
        stable.setPaused(true);
        vm.prank(alice);
        usd.approve(address(mod), type(uint256).max);
        vm.prank(alice);
        vm.expectRevert(bytes("paused"));
        mod.redeem{gas: 10_000_000}(address(stable), 60_000 ether, 0, alice);
        assertEq(_state(), before, "something was written");
        stable.setPaused(false);
        assertEq(adapter.liquid(), adapter.assets(), "the vault releases all it holds");
        assertFalse(mod.leg(0).halted);
        vm.prank(alice);
        assertGt(mod.redeem(address(stable), 60_000 ether, 0, alice), 59_000 ether, "P4: lands again with no act");
    }

    /// Same through rebalance's withdraw branch.
    function test_L3_issuerPauseViaRebalanceIsNotWritten() public {
        mod.lowerYield(0, 0);
        bytes32 before = _state();
        stable.setPaused(true);
        vm.prank(stranger);
        vm.expectRevert(bytes("paused"));
        mod.rebalance{gas: 10_000_000}(address(stable));
        assertEq(_state(), before);
        stable.setPaused(false);
        mod.rebalance(address(stable));
        assertEq(mod.leg(0).booked, 0);
    }

    /// Was the control "a real refusal still halts": a vault that really refuses while the token moves is not written either.
    function test_L3_realRefusalIsNotWrittenEither() public {
        vm.mockCallRevert(address(vault), abi.encodeWithSelector(IERC4626.withdraw.selector), "no");
        bytes32 before = _state();
        vm.prank(alice);
        usd.approve(address(mod), type(uint256).max);
        vm.prank(alice);
        vm.expectRevert(bytes("no"));
        mod.redeem{gas: 10_000_000}(address(stable), 60_000 ether, 0, alice);
        assertEq(_state(), before);
        assertFalse(mod.leg(0).halted);
        vm.prank(alice);
        assertGt(mod.redeem(address(stable), 20_000 ether, 0, alice), 19_000 ether, "an exit idle covers is paid");
    }
}
