// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StableBase, TroubleVault, StableViews} from "../utils/StableKit.sol";
import {StableModule} from "../../src/peg/StableModule.sol";
import {IStableModule} from "../../src/peg/IStableModule.sol";
import {ERC4626Adapter} from "../../src/peg/ERC4626Adapter.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";

using StableViews for StableModule;

/// Found by an internal review: a stable-module leg is never held for good by its vault.
/// PROPERTY: whatever the vault does (views revert, withdraw reverts, pays short, reports in the wrong units, releases
/// nothing), (a) minting on the leg is closed while the vault cannot be shown to back it, (b) the Safe can drop the vault at
/// once without calling it and move the leg to idle or a new vault, (c) what the vault releases later comes back to the
/// leg, and (d) a stable whose leg is dead can be listed again.
/// Failure modes, the complete list this test covers: views revert (blind), withdraw reverts (stuck), withdraw pays short,
/// views in the wrong units (over and under), releases nothing (gate 0). Each proves (a); blind and stuck prove (b)-(c).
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

    function _halted(uint256 i) internal view returns (bool) {
        return mod.leg(i).halted;
    }

    // ---------------------------------------------------------------- views revert

    function test_blindVault_abandonRecoverReopen() public {
        _fill();
        vault.setBlind(true);
        assertFalse(mod.mintOpen(USDS), "(a) unreadable: closed");
        // (b) the Safe drops the vault at once; the 26k it cannot read is reported now.
        uint256 minted0 = mod.mintedOf(USDS);
        vm.prank(governor);
        mod.abandonVault(1);
        assertEq(mod.leg(1).adapter, address(0));
        assertEq(mod.leg(1).booked, 0);
        assertEq(mod.strandedOf(address(adapter)), 2);
        assertTrue(_halted(1));
        assertApproxEqAbs(_bad(), 26_000e18, 50e18, "the dropped vault part, less what the leg owned, is a reported loss");
        assertEq(mod.mintedOf(USDS) + _bad(), minted0, "outstanding + loss = what was minted");
        assertTrue(_backed(USDS), "idle backs what is left");
        // A second call is a no-op, never a revert.
        vm.prank(governor);
        mod.abandonVault(1);
        // Exits keep working from idle.
        assertGt(_redeem(alice, USDS, 1_000e18), 0);
        // Nothing can be recovered while the vault is blind (anyone may try).
        vm.expectRevert();
        mod.recover(address(adapter));
        // (c) the vault answers again: anyone pulls it back to idle.
        vault.setBlind(false);
        vm.prank(stranger);
        uint256 got = mod.recover(address(adapter));
        assertEq(got, 26_000e18);
        assertGt(mod.owned(USDS), 25_000e18, "recovered past the outstanding: owned by the leg");
        mod.poke(USDS); // wave 6: anyone's poke turns the reported loss back into outstanding from that owned value
        assertEq(_bad(), 0);
        // REOPEN is accepted again (it was refused for ever before), and minting comes back after 48 h.
        _govern(abi.encode(REOPEN | 1));
        assertTrue(mod.mintOpen(USDS));
        assertGt(_mint(bob, USDS, 1_000e18), 0);
        // A new vault: SET_YIELD no longer calls the dropped one.
        TroubleVault v2 = new TroubleVault(IERC20(USDS));
        usds.mint(address(this), 100_000_000e18);
        usds.approve(address(v2), type(uint256).max);
        v2.deposit(100_000_000e18, address(0xbeef));
        ERC4626Adapter a2 = new ERC4626Adapter(address(mod), IERC4626(address(v2)));
        _govern(abi.encode(SET_YIELD | 1, address(a2), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(2_000)));
        mod.rebalance(USDS);
        assertGt(a2.assets(), 0, "the leg earns in the new vault");
        assertTrue(_backed(USDS));
    }

    /// Abandoning drops a pending SET_YIELD (it would call the vault and revert, or bring the dropped one back).
    function test_abandonDropsThePendingSetYield() public {
        _fill();
        _propose(abi.encode(SET_YIELD | 1, address(0), uint16(0), uint16(2_500), uint128(10_000e18), uint16(0)));
        vm.prank(governor);
        mod.abandonVault(1);
        (, uint256 eta) = mod.pendingOf(SET_YIELD | 1);
        assertEq(eta, 0);
    }

    // ---------------------------------------------------------------- withdraw reverts

    function test_stuckVault_firstRefusalHaltsThenAbandon() public {
        _fill();
        vault.setStuck(true);
        assertTrue(mod.mintOpen(USDS), "the views still say it pays");
        // The keeper's rebalance asks for less than the vault says it releases; the refusal halts the leg (kept).
        vm.prank(governor);
        mod.lowerYield(1, 0);
        assertEq(mod.rebalance(USDS), 0);
        assertTrue(_halted(1), "(a) a vault that refuses what it said it releases closes minting");
        assertFalse(mod.mintOpen(USDS));
        vm.expectRevert(StableModule.MintClosed.selector);
        vm.prank(bob);
        mod.mint(USDS, 1_000e18, 0, bob);
        // (b) SET_YIELD to idle would revert at apply (it empties the vault first): the Safe abandons instead.
        vm.prank(governor);
        mod.abandonVault(1);
        assertApproxEqAbs(_bad(), 26_000e18, 50e18);
        // (c) the queue clears: recovered.
        vault.setStuck(false);
        assertEq(mod.recover(address(adapter)), 26_000e18);
        mod.poke(USDS);
        _govern(abi.encode(REOPEN | 1));
        assertTrue(mod.mintOpen(USDS));
    }

    /// The refusal inside an exit halts minting too (the exit itself is still paid from idle, P10).
    function test_stuckVault_refusalInsideAnExitHalts() public {
        _fill();
        vault.setStuck(true);
        uint256 out = _redeem(alice, USDS, 10_010e18); // more than idle: the pull is tried and refused
        assertGt(out, 9_900e18);
        assertTrue(_halted(1));
        assertFalse(mod.mintOpen(USDS));
    }

    // ---------------------------------------------------------------- withdraw pays short

    function test_shortPayingVault_halts() public {
        _fill();
        vault.setShortBy(100e18);
        vm.prank(governor);
        mod.lowerYield(1, 0);
        mod.rebalance(USDS); // asks for 26k, gets 25.9k
        assertTrue(_halted(1), "(a) a short payment closes minting");
        assertEq(mod.leg(1).booked, 0);
        assertEq(mod.reserve(USDS), 35_900e18, "the reserve reads what arrived");
        mod.poke(USDS);
        assertGt(_bad(), 0, "the short part is reported (less what the leg owned)");
        assertLe(_bad(), 100e18);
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
        vault.setUnits(1, 1e12);
        assertFalse(mod.mintOpen(USDS), "(a) reads short: closed");
        mod.poke(USDS);
        assertApproxEqAbs(_bad(), 26_000e18, 50e18, "read as a vault loss (fails closed)");
        vm.prank(governor);
        mod.abandonVault(1);
        vault.setUnits(1, 1);
        mod.recover(address(adapter));
        assertGt(mod.owned(USDS), 25_000e18, "the value is back with the leg");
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
        mod.propose(abi.encode(ADD_LEG, c));
        vm.prank(governor);
        mod.close(0);
        vm.prank(governor);
        vm.expectRevert(StableModule.BadConfig.selector);
        mod.propose(abi.encode(ADD_LEG, c));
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
