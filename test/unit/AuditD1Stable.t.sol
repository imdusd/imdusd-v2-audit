// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StableBase, TroubleVault, StableViews} from "../utils/StableKit.sol";
import {StableModule} from "../../src/peg/StableModule.sol";
import {IStableModule} from "../../src/peg/IStableModule.sol";
import {ERC4626Adapter} from "../../src/peg/ERC4626Adapter.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {Gov} from "../utils/Gov.sol";

using StableViews for StableModule;

/// Found by an internal review: a stable-module leg is never held for good by its vault.
/// RESTATED for the structure pass (the vault path is stateless). PROPERTY: whatever the vault does (views
/// revert, withdraw reverts, pays short, reports in the wrong units, releases nothing),
///  (a) minting on the leg is closed, per call, while the vault cannot be shown to back it, and NOTHING is written about it:
///      every call that needed the vault reverts and leaves the leg's storage as it was;
///  (b) exits up to the idle balance go on throughout;
///  (c) a vault that works again is used again with no act of anyone (no halt to lift, no share to restore);
///  (d) the Safe can leave a vault that never pays: `lowerYield(i, 0)` then SET_YIELD to no adapter (48 h), which never calls
///      the vault; the shortfall this opens stands on the module's own books and `poke` reports it; a new vault is then
///      listed by SET_YIELD; a stable whose leg is dead can be listed again.
/// Failure modes, the complete list this test covers: views revert (blind), withdraw reverts (stuck), withdraw pays short,
/// views in the wrong units (over and under), releases nothing (gate 0).
/// CONVERTED from the abandonVault / recover / halt-on-refusal tests of the goal-audit fixes (those acts and states are removed):
///  test_blindVault_abandonRecoverReopen -> test_blindVault_nothingRecorded_recoversByItself + test_deadVault_dropReportRelist;
///  test_stuckVault_firstRefusalHaltsThenAbandon, test_stuckVault_refusalInsideAnExitHalts -> test_stuckVault_callsRevertNothingRecorded;
///  test_shortPayingVault_halts -> test_shortPayingVault_revertsNothingRecorded;
///  test_underReportingVault_failsClosedAndComesBack -> the same name: closed per call, NO loss is reported from the vault's read.
/// DELETED: test_abandonDropsThePendingSetYield (no abandonVault).
contract AuditD1StableVaultTest is StableBase {
    address USDS;
    address USDC;

    function setUp() public {
        _setUpStable();
        (USDS, USDC) = (address(usds), address(usdc));
    }

    function _fill() internal {
        _mint(alice, USDS, 12_000e18);
        _pass(1 days);
        _mint(alice, USDS, 12_000e18);
        _pass(1 days);
        _mint(alice, USDS, 12_000e18);
        mod.rebalance(USDS);
        assertEq(adapter.assets(), 26_000e18, "26k in the vault, 10k idle");
    }

    function _bad() internal view returns (uint256 b) {
        (b,) = hub.lossOf(address(mod));
    }

    /// @dev Everything the module stores for leg 1 and its hub row.
    function _state() internal view returns (bytes32) {
        return keccak256(abi.encode(mod.leg(1), _bad(), _hubOutstanding(), usds.balanceOf(address(mod)), usd.balanceOf(address(mod))));
    }

    // ---------------------------------------------------------------- views revert

    function test_blindVault_nothingRecorded_recoversByItself() public {
        _fill();
        bytes32 before = _state();
        vault.setBlind(true);
        assertFalse(mod.mintOpen(USDS), "(a) unreadable and idle alone does not cover: closed");
        vm.prank(bob);
        vm.expectRevert(StableModule.Impaired.selector);
        mod.mint(USDS, 1_000e18, 0, bob);
        vm.expectRevert(StableModule.Impaired.selector);
        mod.rebalance(USDS);
        assertEq(mod.harvest(USDS), 0);
        mod.poke(USDS); // reads no vault for its report: the books (idle + booked) cover the outstanding
        assertEq(_state(), before, "(a) a call wrote something about a vault that does not answer");
        assertFalse(mod.leg(1).halted);
        assertEq(_bad(), 0);
        // (b) exits from idle go on, at feeMax while the vault cannot be read (R reads short); a larger one has nothing to draw on
        uint256 max = mod.maxRedeem(USDS);
        assertApproxEqRel(max, 10_000e18, 0.006e18, "the idle balance and its fee");
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StableModule.ExceedsLiquid.selector, max));
        mod.redeem(USDS, max + 1, 0, alice);
        assertGt(_redeem(alice, USDS, 1_000e18), 0);
        // (c) the vault answers again: open again, the vault used again, with no act of anyone
        vault.setBlind(false);
        assertTrue(mod.mintOpen(USDS), "(c) not latched");
        assertGt(_mint(bob, USDS, 1_000e18), 0);
        assertGt(_redeem(alice, USDS, 15_000e18), 14_900e18, "an exit past idle draws on the vault again");
        assertTrue(_backed(USDS));
    }

    /// (d) the vault never comes back: cut the share, SET_YIELD to no adapter (never calls the vault), the shortfall is on the
    /// books and reported by poke, a new vault is listed, the old shares are never counted or paid again.
    function test_deadVault_dropReportRelist() public {
        _fill();
        vault.setBlind(true);
        vault.setStuck(true);
        uint256 minted0 = mod.mintedOf(USDS);
        // refused while the share is not 0 (the Safe cuts it at once first), and to ANOTHER adapter while something is booked
        vm.startPrank(governor);
        uint256 early = Gov.tlOf(address(mod)).queue(address(mod), abi.encode(SET_YIELD | 1, address(0), uint16(0), uint16(2_500), uint128(10_000e18), uint16(0)));
        vm.stopPrank();
        _pass(48 hours);
        vm.expectRevert(StableModule.Impaired.selector);
        Gov.execId(address(mod), early);
        vm.prank(governor);
        Gov.tlOf(address(mod)).cancel(early);
        _dropVault(1); // lowerYield(1, 0) + SET_YIELD(no adapter), 48 h: lands although every vault call reverts
        assertEq(mod.leg(1).adapter, address(0));
        assertEq(mod.leg(1).booked, 0);
        assertEq(mod.reserve(USDS), usds.balanceOf(address(mod)), "the reserve stopped counting the dropped position");
        assertFalse(mod.mintOpen(USDS), "short on its own books: closed per call");
        assertFalse(mod.leg(1).halted, "the drop itself closes and reports nothing");
        // the shortfall now stands on the module's own books: anyone's poke reports it (and closes the leg)
        mod.poke(USDS);
        assertTrue(mod.leg(1).halted);
        assertApproxEqAbs(_bad(), 26_000e18, 50e18, "the dropped part, less what the leg owned, is a reported loss");
        assertEq(mod.mintedOf(USDS) + _bad(), minted0, "outstanding + loss = what was minted");
        assertTrue(_backed(USDS), "idle backs what is left");
        assertGt(_redeem(alice, USDS, 1_000e18), 0, "exits go on from idle");
        // the old vault paying again changes nothing here: the module calls no dropped adapter
        vault.setBlind(false);
        vault.setStuck(false);
        uint256 r = mod.reserve(USDS);
        mod.poke(USDS);
        vm.expectRevert(StableModule.NoAdapter.selector);
        mod.rebalance(USDS);
        assertEq(mod.reserve(USDS), r, "a dropped position is never counted again");
        assertEq(adapter.assets(), 26_000e18, "its shares stay with the old adapter");
        // a new vault is SET_YIELD (nothing booked: no call to any old vault); REOPEN waits for the row to owe nothing
        TroubleVault v2 = new TroubleVault(IERC20(USDS));
        usds.mint(address(this), 100_000_000e18);
        usds.approve(address(v2), type(uint256).max);
        v2.deposit(100_000_000e18, address(0xbeef));
        ERC4626Adapter a2 = new ERC4626Adapter(address(mod), IERC4626(address(v2)));
        _govern(abi.encode(SET_YIELD | 1, address(a2), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(2_000)));
        assertEq(mod.leg(1).adapter, address(a2));
        _propose(abi.encode(REOPEN | 1));
        _pass(48 hours);
        vm.expectRevert(StableModule.Impaired.selector);
        Gov.exec(address(mod), REOPEN | 1);
        // the loss is paid back (a donation of the stable is value the leg owns: poke restores the row's loss from it)
        usds.mint(address(mod), 26_100e18);
        mod.poke(USDS);
        assertEq(_bad(), 0);
        Gov.exec(address(mod), REOPEN | 1);
        assertTrue(mod.mintOpen(USDS));
        assertGt(_mint(bob, USDS, 1_000e18), 0);
        _pass(1 days);
        mod.rebalance(USDS);
        assertGt(a2.assets(), 0, "the leg earns in the new vault");
        assertTrue(_backed(USDS));
    }

    /// SET_YIELD to another adapter never calls the old vault either: it needs nothing booked (a paying vault is brought
    /// home by anyone's rebalance once the share is 0).
    function test_switchingVaultsNeedsNothingBooked_neverCallsTheOldOne() public {
        _fill();
        TroubleVault v2 = new TroubleVault(IERC20(USDS));
        usds.mint(address(this), 100_000_000e18);
        usds.approve(address(v2), type(uint256).max);
        v2.deposit(100_000_000e18, address(0xbeef));
        ERC4626Adapter a2 = new ERC4626Adapter(address(mod), IERC4626(address(v2)));
        bytes memory sw = abi.encode(SET_YIELD | 1, address(a2), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(2_000));
        _propose(sw); // queued while 26k is booked: the rule is read at execute
        _pass(48 hours);
        vm.expectRevert(StableModule.Impaired.selector);
        Gov.exec(address(mod), SET_YIELD | 1);
        vm.prank(governor);
        mod.lowerYield(1, 0);
        vm.prank(stranger);
        mod.rebalance(USDS); // anyone brings it home
        assertEq(mod.leg(1).booked, 0);
        vault.setBlind(true);
        vault.setStuck(true); // the old vault dies AFTER it was emptied: the switch cannot notice
        Gov.exec(address(mod), SET_YIELD | 1);
        assertEq(mod.leg(1).adapter, address(a2));
        assertTrue(mod.mintOpen(USDS));
        mod.rebalance(USDS);
        assertEq(a2.assets(), 26_000e18);
    }

    /// A vault that cannot be read backs nothing, and that is ALL it means: a leg whose idle balance alone covers its
    /// outstanding keeps minting (the read failing is not a state; nothing latches).
    function test_blindVaultWithIdleCoveringStaysOpen() public {
        _mint(alice, USDS, 12_000e18);
        mod.rebalance(USDS); // 2,000 in the vault, 10,000 idle
        usds.mint(address(mod), 2_100e18); // idle now covers the outstanding by itself
        vault.setBlind(true);
        assertTrue(mod.mintOpen(USDS), "an unreadable vault closed a leg that is whole without it");
        assertGt(_mint(bob, USDS, 1_000e18), 0);
        assertGt(_redeem(alice, USDS, 1_000e18), 0);
        assertEq(mod.reserve(USDS), usds.balanceOf(address(mod)), "the unreadable vault counts 0");
    }

    // ---------------------------------------------------------------- withdraw reverts

    function test_stuckVault_callsRevertNothingRecorded() public {
        _fill();
        bytes32 before = _state();
        vault.setStuck(true);
        assertTrue(mod.mintOpen(USDS), "the views still say it pays");
        // an exit past idle needs the vault: it reverts with the vault's own reason; nothing is recorded
        vm.prank(alice);
        vm.expectRevert(bytes("stuck"));
        mod.redeem(USDS, 12_000e18, 0, alice);
        assertEq(_state(), before, "(a) a refused exit wrote something");
        // (b) an exit idle covers never calls the vault
        assertGt(_redeem(alice, USDS, 5_000e18), 4_900e18);
        // the keeper's rebalance after the Safe cut the share: reverts, nothing recorded, the share and the leg as they were
        vm.prank(governor);
        mod.lowerYield(1, 0);
        before = _state();
        vm.expectRevert(bytes("stuck"));
        mod.rebalance(USDS);
        assertEq(_state(), before, "(a) a refused rebalance wrote something");
        assertFalse(mod.leg(1).halted);
        assertEq(_bad(), 0);
        // (c) the queue clears: the same calls land, no act of the Safe
        vault.setStuck(false);
        assertEq(mod.rebalance(USDS), 0);
        assertEq(mod.leg(1).booked, 0);
        assertGt(_redeem(alice, USDS, 20_000e18), 19_800e18);
        assertTrue(_backed(USDS));
    }

    // ---------------------------------------------------------------- withdraw pays short

    function test_shortPayingVault_revertsNothingRecorded() public {
        _fill();
        vault.setShortBy(100e18);
        vm.prank(governor);
        mod.lowerYield(1, 0);
        bytes32 before = _state();
        vm.expectRevert(StableModule.VaultStuck.selector);
        mod.rebalance(USDS); // asks for 26k, would get 25.9k
        vm.prank(alice);
        vm.expectRevert(StableModule.VaultStuck.selector);
        mod.redeem(USDS, 12_000e18, 0, alice);
        assertEq(_state(), before, "a short payment was accepted or recorded");
        assertEq(adapter.assets(), 26_000e18, "the shares were not burned for a short payment");
        vault.setShortBy(0);
        mod.rebalance(USDS);
        assertEq(mod.reserve(USDS), 36_000e18);
        assertTrue(_backed(USDS));
    }

    // ---------------------------------------------------------------- views in the wrong units

    function test_overReportingVault_cannotInflateTheReserve() public {
        _fill();
        vault.setUnits(1e12, 1);
        assertEq(mod.reserve(USDS), 36_000e18, "the vault counts at most what was booked");
        _pass(365 days);
        mod.harvest(USDS);
        // A phantom gain is recognised at most at the rate cap (20% a year on 26k): the same bound as any share-price push.
        assertLe(mod.leg(1).booked, 26_000e18 + 5_200e18 + 1);
    }

    function test_underReportingVault_failsClosedAndComesBack() public {
        _fill();
        bytes32 before = _state();
        vault.setUnits(1, 1e12);
        assertFalse(mod.mintOpen(USDS), "(a) reads short: closed");
        mod.poke(USDS);
        assertEq(_bad(), 0, "no loss is reported from what a vault says (the structure pass): the Safe reports a vault loss");
        assertEq(_state(), before);
        assertEq(mod.exitFeeNow(USDS), FEE_MAX, "exits pay feeMax while the reserve reads short");
        vault.setUnits(1, 1);
        assertTrue(mod.mintOpen(USDS), "(c) the value reads again: open, nothing to undo");
    }

    // ---------------------------------------------------------------- releases nothing

    function test_vaultReleasingNothing_closesMintingWhileItLasts() public {
        _fill();
        vault.setGate(0);
        assertFalse(mod.mintOpen(USDS), "(a) a vault holding reserve that releases nothing closes minting");
        vm.expectRevert(StableModule.Impaired.selector);
        vm.prank(bob);
        mod.mint(USDS, 1_000e18, 0, bob);
        assertGt(_redeem(alice, USDS, 1_000e18), 0, "exits still paid from idle");
        vault.setGate(type(uint256).max);
        assertTrue(mod.mintOpen(USDS), "not latched: reopens with the vault");
    }

    // ---------------------------------------------------------------- relisting a stable (d)

    function test_relistOverADeadLeg() public {
        _mint(alice, USDC, 20_000e6);
        IStableModule.LegConfig memory c = _legUsdc();
        // Refused while the old leg is live, or halted but still owing.
        vm.prank(governor);
        vm.expectRevert(StableModule.BadConfig.selector);
        Gov.tlOf(address(mod)).queue(address(mod), abi.encode(ADD_LEG, c));
        vm.prank(governor);
        mod.close(0);
        vm.prank(governor);
        vm.expectRevert(StableModule.BadConfig.selector);
        Gov.tlOf(address(mod)).queue(address(mod), abi.encode(ADD_LEG, c));
        // The Safe books the whole leg lost (say the issuer froze it for good, then lifts it): it owes nothing now.
        vm.prank(governor);
        mod.reportLoss(0, type(uint256).max);
        assertEq(mod.mintedOf(USDC), 0);
        uint256 assetsBefore = mod.assets();
        _govern(abi.encode(ADD_LEG, c));
        assertEq(mod.legIndex(USDC), 3, "the stable now points at its new leg");
        assertEq(mod.reserve(USDC), 20_000e6, "the old idle balance is the new leg's reserve");
        assertEq(mod.assets(), assetsBefore, "and is not counted twice");
        // Wave-6 stable J5: the relisted leg starts halted while the row owes the old leg's loss; poke restores that loss from
        // the reserve the new leg inherited, then REOPEN (which needs the row to owe nothing) opens it.
        assertTrue(mod.leg(2).halted, "a relisting starts halted");
        vm.prank(bob);
        vm.expectRevert(StableModule.MintClosed.selector);
        mod.mint(USDC, 1_000e6, 0, bob);
        mod.poke(USDC);
        (uint256 owed,) = hub.lossOf(address(mod));
        assertEq(owed, 0, "the old loss is restored from the inherited reserve");
        _govern(abi.encode(REOPEN | 2));
        assertGt(_mint(bob, USDC, 1_000e6), 0, "the stable mints again");
    }
}

/// Found by an internal review.
/// PROPERTY: a loss the module reported is un-booked from the value it later gets back, with no outside imdUSD: once the
/// exits paid from reserve it owns have brought in imdUSD, `settleLoss` (anyone; also `mint` and `poke`) burns it against
/// the module's own hub row, so the hub's bad, the row's room and the core brake return to where they were, up to what came
/// back. The module never burns more than its row's bad and never anyone else's imdUSD.
contract AuditD1StableRecoveredLossTest is StableBase {
    address USDC;

    function setUp() public {
        _setUpStable();
        USDC = address(usdc);
    }

    function _bad() internal view returns (uint256 b) {
        (b,) = hub.lossOf(address(mod));
    }

    function _borrow(address who, uint256 amount, uint256 salt) internal {
        ethFeed.set(2000e18);
        (uint256 p, uint256 n) = ledger.sorted().findInsertPosition(ETH, 0.05e18);
        vm.prank(who);
        ledger.open(
            ETH, salt, Adjust(int256(amount / 500), int256(amount), 0.05e18, p, n, false, type(uint256).max, address(0))
        );
    }

    function test_recoveredFreezeIsUnbookedAndTheBrakeClears() public {
        _borrow(carol, 100_000e18, 1);
        _mint(alice, USDC, 20_000e6);
        uint256 roomBefore = hub.room(address(mod));
        uint256 unbackedBefore = ledger.unbacked();
        usdc.setFrozen(address(mod), true);
        mod.poke(USDC);
        vm.prank(governor);
        mod.reportLoss(0, type(uint256).max);
        uint256 bad = _bad();
        assertGt(bad, 19_000e18);
        assertEq(ledger.unbacked(), bad, "braked while the freeze lasts");
        usdc.setFrozen(address(mod), false);
        // Alice exits 19k: the module keeps that imdUSD (it paid from reserve it owns now).
        _redeem(alice, USDC, 19_000e18);
        assertEq(usd.balanceOf(address(mod)), 19_000e18);
        uint256 supply = usd.totalSupply();
        uint256 minted0 = mod.mintedOf(USDC);
        // `settleLoss()` was removed for size (wave-6 swarm fixes): anyone's poke of the leg burns the kept imdUSD against the
        // module's own loss and (wave-6 D2/D3) turns the rest back into outstanding from the value the leg owns.
        vm.prank(stranger);
        mod.poke(USDC);
        assertEq(usd.balanceOf(address(mod)), 0);
        assertEq(usd.totalSupply(), supply - 19_000e18, "the kept imdUSD burned; the restored part moved no supply");
        assertEq(mod.mintedOf(USDC), minted0 + bad - 19_000e18, "the leg's outstanding took back what its value backs");
        assertTrue(mod.reserve(USDC) * 1e12 >= mod.mintedOf(USDC), "P1: R >= minted");
        assertEq(_bad(), 0, "the whole reported loss is un-booked from the value that came back");
        assertEq(ledger.unbacked(), unbackedBefore, "the core brake is back where it was");
        assertGe(hub.room(address(mod)), roomBefore, "the row's room is back");
        // Core borrowing works again.
        _borrow(bob, 1_000e18, 2);
        // Nothing left to settle: a no-op, never a revert.
        assertEq(mod.settleLoss(), 0);
    }

    /// The module burns only up to its row's bad: imdUSD held with no loss standing is served to the next mint as before.
    function test_settleNeverBurnsPastTheLoss() public {
        _mint(alice, USDC, 20_000e6);
        vm.prank(alice);
        usd.transfer(address(mod), 500e18); // a donation: owned by the module
        assertEq(mod.settleLoss(), 0, "no loss: nothing burns");
        assertEq(usd.balanceOf(address(mod)), 500e18);
        uint256 out = _mint(bob, USDC, 100e6);
        assertEq(usd.balanceOf(address(mod)), 500e18 - out, "served to the mint, as before");
    }
}

/// Found by an internal review.
/// PROPERTY: minting on a leg needs the leg's feed to have been in band for the whole reopen delay, read from the feed's
/// own round history, whether or not anyone poked during a depeg. Edges: a round exactly at the window's start counts;
/// more than MAX_ROUNDS rounds in the window reads as out of band; a feed with no readable history behaves as before.
contract AuditD1StableReopenTest is StableBase {
    address USDC;

    function setUp() public {
        _setUpStable();
        USDC = address(usdc);
        usdcFeed.push(1e8); // the feed now keeps its rounds
        _pass(1 days);
        usdcFeed.push(1e8);
    }

    function test_depegBetweenPokesHoldsMintingForTheDelay() public {
        mod.poke(USDC);
        assertTrue(mod.mintOpen(USDC));
        usdcFeed.push(0.95e8); // a 40-minute depeg; nobody pokes
        _pass(40 minutes);
        usdcFeed.push(0.995e8);
        assertFalse(mod.mintOpen(USDC), "the depeg is in the history: closed");
        vm.expectRevert(StableModule.OutOfBand.selector);
        vm.prank(alice);
        mod.mint(USDC, 10_000e6, 0, alice);
        _pass(6 hours - 1);
        assertFalse(mod.mintOpen(USDC), "one second short of the delay");
        _pass(1);
        assertTrue(mod.mintOpen(USDC), "in band for the whole delay: open, with no poke");
        assertGt(_mint(alice, USDC, 10_000e6), 0);
    }

    function test_tooManyRoundsInTheWindowReadsOut() public {
        for (uint256 i; i < 25; ++i) {
            _pass(1 minutes);
            usdcFeed.push(i % 2 == 0 ? int256(0.999e8) : int256(1.001e8)); // all in band, but 25 rounds in 6 h
        }
        assertFalse(mod.mintOpen(USDC), "more rounds than the walk reads: closed");
        _pass(6 hours);
        assertTrue(mod.mintOpen(USDC));
    }

    function test_inBandHistoryMintsAtOnce() public {
        _pass(10 minutes);
        usdcFeed.push(0.998e8);
        assertTrue(mod.mintOpen(USDC), "every round in the window in band: open");
        assertGt(_mint(alice, USDC, 1_000e6), 0);
    }
}
