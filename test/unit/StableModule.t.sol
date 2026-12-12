// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {StableBase, FreezableStable, TroubleVault, StableViews} from "../utils/StableKit.sol";
import {MockERC20, MockLiveAggregator} from "../utils/Mocks.sol";
import {StableModule} from "../../src/peg/StableModule.sol";
import {IStableModule} from "../../src/peg/IStableModule.sol";
import {ERC4626Adapter} from "../../src/peg/ERC4626Adapter.sol";
import {Governed} from "../../src/Governed.sol";
import {IMinterHub} from "../../src/hub/IMinterHub.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {Gov} from "../utils/Gov.sol";
import {Timelock} from "../../src/gov/Timelock.sol";

using StableViews for StableModule;

/// @notice The stable module: one named test per property (P6 is the Redeemer's own suite; P11 is in PegHook.t.sol), then the threat
/// table's cases. The same properties run over random orders in test/invariant/StableInvariants.t.sol.
contract StableModuleTest is StableBase {
    address USDC;
    address USDS;

    function setUp() public {
        _setUpStable();
        (USDC, USDS) = (address(usdc), address(usds));
    }

    /// @dev imdUSD that did not come from the module: a loan against ETH.
    function _borrow(address who, uint256 amount) internal {
        ethFeed.set(2000e18);
        (uint256 p, uint256 n) = ledger.sorted().findInsertPosition(ETH, 0.05e18);
        vm.prank(who);
        ledger.open(ETH, uint256(uint160(who)) + amount, Adjust(int256(amount / 500), int256(amount), 0.05e18, p, n, false, type(uint256).max, address(0)));
    }

    // ------------------------------------------------------------------ P1

    /// P1: R_i >= O_i in units after every call; only an external loss breaks it, the shortfall is exactly that loss, and no
    /// module call makes it grow. The structure pass: a VAULT loss is reported to the hub by the Safe (`reportLoss`); `poke`
    /// reports only what stands on the module's own books, and writes nothing from a vault's read.
    function test_P1_backingInUnits() public {
        _mint(alice, USDC, 40_000e6);
        assertTrue(_backed(USDC));
        _mint(bob, USDS, 40_000e18);
        assertTrue(_backed(USDS));
        _redeem(alice, USDC, 10_000e18);
        mod.rebalance(USDS);
        assertTrue(_backed(USDC) && _backed(USDS));
        _redeem(bob, USDS, 35_000e18); // pulls from the vault in the same call
        assertTrue(_backed(USDS));
        assertEq(mod.mintedOf(USDC) + mod.mintedOf(USDS), _hubOutstanding(), "the legs' counters are the hub's");

        // An external loss: the vault loses 30% of everything. The leg's share of it, beyond what it owned, is the shortfall.
        _pass(2 days);
        _mint(bob, USDS, 30_000e18);
        mod.rebalance(USDS);
        uint256 owned = mod.owned(USDS);
        uint256 before = mod.reserve(USDS);
        vault.lose(usds.balanceOf(address(vault)) * 30 / 100);
        uint256 lost = before - mod.reserve(USDS);
        assertGt(lost, owned, "the loss is larger than what the leg owned");
        uint256 minted = mod.mintedOf(USDS);
        uint256 shortfall = minted - mod.reserve(USDS);
        assertEq(shortfall, lost - owned, "the shortfall is exactly the loss beyond P");
        vm.prank(stranger);
        mod.poke(USDS);
        (uint256 bad,) = hub.lossOf(address(mod));
        assertEq(bad, 0, "poke reports nothing from the vault's read");
        assertFalse(mod.leg(1).halted);
        vm.expectRevert(StableModule.Impaired.selector); // closed per call while R < minted
        vm.prank(alice);
        mod.mint(USDS, 1e18, 0, alice);
        vm.prank(governor);
        mod.reportLoss(1, shortfall); // the Safe's figure
        (bad,) = hub.lossOf(address(mod));
        assertEq(bad, shortfall, "reported to the hub in full");
        assertEq(mod.mintedOf(USDS), minted - shortfall);
        assertTrue(_backed(USDS), "what is left outstanding is backed again");
        // Nothing the module does makes the reported loss grow.
        _redeem(bob, USDS, 3_000e18);
        vm.prank(stranger);
        mod.poke(USDS);
        vm.expectRevert(StableModule.MintClosed.selector);
        vm.prank(alice);
        mod.mint(USDS, 1e18, 0, alice);
        (uint256 bad2,) = hub.lossOf(address(mod));
        assertLe(bad2, bad, "the shortfall cannot grow through a module call");
        assertTrue(_backed(USDC), "the other leg never noticed");
    }

    /// P1 / P13 when the exit's own vault pull loses a unit (share rounding) and the leg owns nothing to absorb it (fees
    /// set to 0, which the curve allows): the exit is trimmed by that unit, the leg is never left short. Without the trim
    /// in `redeem` this test fails by exactly the lost unit.
    function test_P1_lossyPullOnAFeeFreeLegNeverShorts() public {
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        LossyAdapter la = new LossyAdapter(USDS, predicted);
        IStableModule.LegConfig[] memory legs = new IStableModule.LegConfig[](1);
        legs[0] = _legUsds(address(la));
        (legs[0].feeMin, legs[0].feeMax, legs[0].mintFeeMax) = (0, 0, 0);
        StableModule m = new StableModule(IERC20(address(usd)), IMinterHub(address(hub)), Gov.tl(governor), legs);
        require(address(m) == predicted, "module address");
        _addSpoke(address(m), 1_000_000e18, false);
        vm.startPrank(alice);
        usds.approve(address(m), type(uint256).max);
        usd.approve(address(m), type(uint256).max);
        m.mint(USDS, 40_000e18, 0, alice);
        vm.stopPrank();
        assertEq(m.owned(USDS), 0, "fee-free: the leg owns nothing");
        m.rebalance(USDS);
        assertGt(la.assets(), 0, "part of the reserve is in the vault");
        vm.prank(alice);
        uint256 out = m.redeem(USDS, 35_000e18, 0, alice); // needs a pull, which loses 1 unit
        assertEq(out, 35_000e18 - 1, "the exit carries the lost unit");
        assertGe(m.reserve(USDS), m.mintedOf(USDS), "P1: never short after the exit");
    }

    // ------------------------------------------------------------------ P2

    /// P2: every mint saw a fresh answer inside the band, and O_i <= cap_i (and the daily bucket).
    function test_P2_mintOnlyInBandFreshAndUnderTheCap() public {
        usdcFeed.set(0.9899e8);
        vm.expectRevert(StableModule.OutOfBand.selector);
        vm.prank(alice);
        mod.mint(USDC, 1_000e6, 0, alice);
        usdcFeed.set(0.99e8); // the edge is inside
        // fee into an empty leg: 0.1% x 1,000^2 / (2 x 25,000) = 0.02; then priced at the feed
        assertEq(_mint(alice, USDC, 1_000e6), 999.98e18 * 99 / 100, "priced at the feed below $1");
        usdcFeed.set(1e8);
        usdcFeed.setAge(25 hours + 1);
        vm.expectRevert(StableModule.OutOfBand.selector);
        vm.prank(alice);
        mod.mint(USDC, 1_000e6, 0, alice);
        usdcFeed.setAge(0);

        // The daily bucket: a quarter of the cap, refilling in a straight line.
        vm.prank(governor);
        mod.lowerCaps(0, CAP_USDC, CAP_USDC / 4);
        _mint(alice, USDC, 20_000e6);
        vm.expectRevert(StableModule.OverDaily.selector);
        vm.prank(alice);
        mod.mint(USDC, 5_000e6, 0, alice);
        _pass(6 hours); // a quarter of the bucket came back: 6,250
        _mint(alice, USDC, 5_000e6);
        // The cap: lower it under what a mint would reach.
        uint128 tight = uint128(mod.mintedOf(USDC) + 100e18);
        vm.prank(governor);
        mod.lowerCaps(0, tight, type(uint128).max);
        _pass(2 days);
        vm.expectRevert(StableModule.OverCap.selector);
        vm.prank(alice);
        mod.mint(USDC, 200e6, 0, alice);
        _mint(alice, USDC, 100e6);
        assertLe(mod.mintedOf(USDC), mod.leg(0).cap);
    }

    /// T3: USDC falls to $0.88 and comes back. Mints close at 0.99 (and stay closed 6 h after the return); exits stay open;
    /// the other leg is untouched; what is at risk is at most `minted x 12%`.
    function test_T3_depegTo88AndBack() public {
        _mint(alice, USDC, 20_000e6);
        _mint(bob, USDS, 20_000e18);
        usdcFeed.set(0.88e8);
        vm.expectRevert(StableModule.OutOfBand.selector);
        vm.prank(carol);
        mod.mint(USDC, 1_000e6, 0, carol);
        vm.prank(stranger);
        mod.poke(USDC);
        assertFalse(mod.mintOpen(USDC));
        assertTrue(mod.mintOpen(USDS), "legs are independent");
        _mint(carol, USDS, 1_000e18);
        assertGt(_redeem(alice, USDC, 1_000e18), 0, "exits in the fallen stable stay open (nobody wants them)");
        assertLe(mod.mintedOf(USDC), CAP_USDC, "P2: the dollar shortfall is at most cap x 12%");
        // Back in band: the answer alone does not reopen it.
        usdcFeed.set(1e8);
        vm.expectRevert(StableModule.MintClosed.selector);
        vm.prank(carol);
        mod.mint(USDC, 1_000e6, 0, carol);
        vm.prank(stranger);
        mod.poke(USDC); // starts the clock
        _pass(6 hours - 1);
        mod.poke(USDC);
        assertFalse(mod.mintOpen(USDC));
        // A dip during the wait restarts it.
        usdcFeed.set(0.98e8);
        mod.poke(USDC);
        usdcFeed.set(1e8);
        _pass(1 hours);
        mod.poke(USDC);
        assertFalse(mod.mintOpen(USDC), "the six hours restart after a dip");
        _pass(6 hours);
        mod.poke(USDC);
        assertTrue(mod.mintOpen(USDC));
        _mint(carol, USDC, 1_000e6);
        assertTrue(_backed(USDC));
    }

    // ------------------------------------------------------------------ P3

    /// P3: mint then exit loses, at every reserve level.
    function test_P3_roundTripAlwaysLoses() public {
        uint256[4] memory starts = [uint256(0), 5_000e6, 25_000e6, 60_000e6];
        for (uint256 i; i < 4; ++i) {
            uint256 snap = vm.snapshotState();
            if (starts[i] != 0) _mint(bob, USDC, starts[i]);
            _pass(2 days);
            uint256 had = usdc.balanceOf(alice);
            uint256 got = _mint(alice, USDC, 10_000e6);
            _redeem(alice, USDC, got);
            assertLt(usdc.balanceOf(alice), had, "a round trip returned at least what went in");
            assertEq(usd.balanceOf(alice), 0);
            vm.revertToState(snap);
        }
    }

    /// P3 / P8: the exit fee is an integral, so slicing an exit pays the same as one exit (to rounding dust), in both
    /// directions: never better by more than a unit per slice, never worse either.
    function testFuzz_P3_splittingAnExitChangesNothing(uint256 reserve, uint256 q, uint8 slices, bool six) public {
        address stable = six ? USDC : USDS;
        uint256 unit = six ? 1e6 : 1e18;
        reserve = bound(reserve, 1_000, 45_000);
        slices = uint8(bound(slices, 2, 12));
        vm.prank(governor);
        mod.lowerYield(1, 0); // idle only: this test is about the curve
        _mint(bob, stable, 12_000 * unit);
        _pass(1 days);
        if (reserve > 12_000) _mint(bob, stable, (reserve > 24_000 ? 12_000 : reserve - 12_000) * unit);
        _pass(1 days);
        if (reserve > 24_000) _mint(bob, stable, (reserve > 36_000 ? 12_000 : reserve - 24_000) * unit);
        _pass(1 days);
        if (reserve > 36_000) _mint(bob, stable, (reserve - 36_000) * unit);
        _borrow(alice, 60_000e18);
        q = bound(q, 1e18, mod.maxRedeem(stable) > 50_000e18 ? 50_000e18 : mod.maxRedeem(stable));
        uint256 snap = vm.snapshotState();
        uint256 whole = _redeem(alice, stable, q);
        vm.revertToState(snap);
        uint256 parts;
        uint256 each = q / slices;
        for (uint256 i; i < slices; ++i) {
            parts += _redeem(alice, stable, i + 1 == slices ? q - each * (slices - 1) : each);
        }
        // 18 decimals: the sqrt guess leaves at most ~1e7 wei a slice; 6 decimals: one unit a slice from flooring.
        uint256 dust = six ? uint256(slices) : uint256(slices) * 1e9;
        assertLe(parts, whole + dust, "slicing paid more out");
        assertLe(whole, parts + dust, "slicing paid less out");
    }

    /// P3: depositing first to make one's own exit cheaper buys nothing.
    function testFuzz_P3_depositingFirstBuysNothing(uint256 reserve, uint256 q, uint256 deposit) public {
        reserve = bound(reserve, 1_000e6, 12_000e6);
        deposit = bound(deposit, 1e6, 12_000e6);
        _mint(bob, USDC, reserve);
        _pass(2 days);
        _borrow(alice, 20_000e18);
        q = bound(q, 1e18, mod.maxRedeem(USDC) > 20_000e18 ? 20_000e18 : mod.maxRedeem(USDC));
        uint256 had = usdc.balanceOf(alice);
        uint256 snap = vm.snapshotState();
        _redeem(alice, USDC, q);
        uint256 plain = usdc.balanceOf(alice);
        vm.revertToState(snap);
        uint256 got = _mint(alice, USDC, deposit);
        uint256 all = q + got;
        uint256 max = mod.maxRedeem(USDC);
        _redeem(alice, USDC, all > max ? max : all);
        // Whatever imdUSD is left counts at $1 (it could not have left for more).
        uint256 left = (usd.balanceOf(alice) - (20_000e18 - q)) / 1e12;
        assertLe(usdc.balanceOf(alice) + left, plain + 1, "depositing first beat exiting directly");
        assertGe(plain, had);
    }

    /// P3: any order of mints and exits by one account, with any split, never returns more stable than it put in.
    function testFuzz_P3_noSequenceExtracts(uint256 seed, bool six) public {
        address stable = six ? USDC : USDS;
        uint256 unit = six ? 1e6 : 1e18;
        _mint(bob, stable, 12_000 * unit);
        try mod.rebalance(USDS) {} catch {}
        _pass(1 days);
        uint256 had = IERC20(stable).balanceOf(alice);
        for (uint256 i; i < 12; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            uint256 usdBal = usd.balanceOf(alice);
            if (seed % 2 == 0 || usdBal == 0) {
                uint256 x = bound(seed >> 8, 1, 3_000 * unit);
                vm.prank(alice);
                try mod.mint(stable, x, 0, alice) {} catch {}
            } else {
                uint256 y = bound(seed >> 8, 1, usdBal);
                vm.prank(alice);
                try mod.redeem(stable, y, 0, alice) {} catch {}
            }
            if (seed % 5 == 0) try mod.rebalance(USDS) {} catch {}
            if (seed % 7 == 0) _pass(6 hours);
            assertTrue(_backed(stable));
        }
        uint256 rest = usd.balanceOf(alice);
        if (rest != 0) _redeem(alice, stable, rest); // the reserve holds bob's 12,000 too: this never runs dry
        assertLe(IERC20(stable).balanceOf(alice), had, "a sequence of mints and exits returned more than it put in");
    }

    /// P3 / T14 with D6: a cheap stable does not come in at par, so minting with the weaker one and leaving in the dearer
    /// one returns fewer units than went in, at any pair of answers inside the band.
    function testFuzz_P3_crossStableCycleGainsNoUnits(uint256 pIn, uint256 x) public {
        pIn = bound(pIn, 0.99e8, 1.01e8);
        x = bound(x, 10e18, 12_000e18);
        _mint(bob, USDC, 12_000e6);
        usdsFeed.set(int256(pIn));
        uint256 got = _mint(alice, USDS, x);
        uint256 out = _redeem(alice, USDC, got);
        assertLt(out * 1e12, x, "units out >= units in across stables");
        // In dollars at the feeds: what came out (USDC at $1) is under what went in whenever USDS was at or under $1.
        if (pIn <= 1e8) assertLe(out * 1e12, x * pIn / 1e8, "the cycle gained dollars");
    }

    // ------------------------------------------------------------------ P4

    /// P4: while a leg is open, 1 + g of the stable buys 1 imdUSD, g <= 0.1%.
    function testFuzz_P4_ceiling(uint256 reserve, uint256 x) public {
        reserve = bound(reserve, 0, 12_000e6);
        x = bound(x, 1e6, 12_000e6);
        if (reserve != 0) _mint(bob, USDC, reserve);
        _pass(2 days);
        uint256 got = _mint(alice, USDC, x);
        assertGe(got, x * 1e12 * (WAD - MINT_FEE) / WAD - 1, "the ceiling is above $1.001");
        assertLe(got, x * 1e12);
        if (reserve == 0 && x <= 100e6) assertGe(got, x * 1e12 * (WAD - 2e12) / WAD, "refilling an empty leg is (nearly) free");
    }

    // ------------------------------------------------------------------ P5

    /// P5: while a leg holds liquid reserve anyone exits at 1 - f, f in [0.1%, 0.5%], whatever governance, the feed, the
    /// band or the hub say. No pause exists.
    function test_P5_floorIsOpenWhateverElseIsShut() public {
        _mint(alice, USDC, 20_000e6);
        _mint(alice, USDS, 12_000e18);
        mod.rebalance(USDS);
        _borrow(alice, 30_000e18);
        vm.startPrank(governor);
        mod.close(0);
        mod.close(1);
        mod.lowerCaps(0, 0, 0);
        mod.lowerYield(1, 0);
        hub.freeze(modRow);
        hub.lowerCap(modRow, 0);
        hub.lowerTotalCap(0);
        hub.markLoss(modRow, type(uint128).max);
        vm.stopPrank();
        usdcFeed.setBroken(true);
        usdsFeed.set(0.5e8);
        mod.poke(USDC);
        mod.poke(USDS);
        _propose(abi.encode(SET_CAPS | 0, uint128(1), uint128(1))); // a pending proposal changes nothing either
        for (uint256 i; i < 2; ++i) {
            address stable = i == 0 ? USDC : USDS;
            uint256 scale = _scale(stable);
            uint256 q = 7_000e18;
            uint256 out = _redeem(alice, stable, q);
            // price paid per unit: between 1 + feeMin and 1 + feeMax
            assertLe(out * scale * (WAD + FEE_MIN) / WAD, q + scale, "fee under f_min");
            assertGe((out + 1) * scale * (WAD + FEE_MAX) / WAD + scale, q, "fee over f_max");
        }
        // To the last unit.
        _redeem(alice, USDC, mod.maxRedeem(USDC));
        assertEq(mod.liquid(USDC), 0, "any size up to the liquid reserve");
        vm.expectRevert(abi.encodeWithSelector(StableModule.ExceedsLiquid.selector, uint256(0)));
        vm.prank(alice);
        mod.redeem(USDC, 1e18, 0, alice);
    }

    /// P7 (the module's part): the imdUSD that can leave through a leg is exactly the cost of its liquid reserve.
    function test_P7_sizeOfTheFirstFloor() public {
        _mint(alice, USDC, 25_000e6);
        uint256 liquid = mod.liquid(USDC);
        // From L = T to 0 the average fee is (0.1% + 0.5%) / 2 = 0.3%.
        assertEq(mod.maxRedeem(USDC), liquid * 1e12 * 1003 / 1000);
        _borrow(alice, 10_000e18);
        uint256 max = mod.maxRedeem(USDC);
        vm.expectRevert(abi.encodeWithSelector(StableModule.ExceedsLiquid.selector, max));
        vm.prank(alice);
        mod.redeem(USDC, max + 1, 0, alice);
    }

    // ------------------------------------------------------------------ P8

    /// P8a: exit pricing is continuous in what has left; the first and the last unit differ by f_max - f_min.
    function test_P8_noCliffFirstAndLastUnit() public {
        _mint(alice, USDC, 20_000e6);
        _pass(2 days);
        _mint(alice, USDC, 20_000e6); // 40k: above the 25k target
        _borrow(alice, 60_000e18);
        assertEq(mod.exitFeeNow(USDC), FEE_MIN);
        uint256 first = _redeem(alice, USDC, 100e18);
        assertApproxEqAbs(first, uint256(100e6) * 1000 / 1001, 1, "the first unit pays f_min");
        uint256 prev = first;
        // Walk the reserve down in 100-imdUSD steps: each step pays out a little less, never a jump.
        while (mod.maxRedeem(USDC) > 200e18) {
            uint256 out = _redeem(alice, USDC, 100e18);
            assertLe(out, prev, "the fee fell as the reserve emptied");
            assertLe(prev - out, 2_000, "a cliff: more than 0.002% between two neighbouring exits");
            prev = out;
        }
        assertApproxEqAbs(prev, uint256(100e6) * 1000 / 1005, 5_000, "the last unit pays (nearly) f_max");
        assertLe(first - prev, 100e6 * 4 / 1000, "first vs last differ by more than f_max - f_min");
    }

    // ------------------------------------------------------------------ P9

    /// P9: no mint while the answer is below 0.99, above 1.01, stale, zero, unreadable, or the balance is frozen. Exits stay.
    function test_P9_aBadStableIsNotSwappedInAtPar() public {
        _mint(alice, USDC, 5_000e6);
        int256[4] memory bad = [int256(0.9899e8), 1.0101e8, 0, -1];
        for (uint256 i; i < 4; ++i) {
            usdcFeed.set(bad[i]);
            assertFalse(mod.mintOpen(USDC));
            vm.expectRevert(StableModule.OutOfBand.selector);
            vm.prank(alice);
            mod.mint(USDC, 100e6, 0, alice);
            assertGt(_redeem(alice, USDC, 10e18), 0);
        }
        usdcFeed.set(1e8);
        usdcFeed.setAge(26 hours);
        vm.expectRevert(StableModule.OutOfBand.selector);
        vm.prank(alice);
        mod.mint(USDC, 100e6, 0, alice);
        usdcFeed.setAge(0);
        usdcFeed.setBroken(true);
        vm.expectRevert(StableModule.OutOfBand.selector);
        vm.prank(alice);
        mod.mint(USDC, 100e6, 0, alice);
        usdcFeed.setBroken(false);
        usdc.setFrozen(address(mod), true);
        vm.expectRevert(StableModule.StableFrozen.selector);
        vm.prank(alice);
        mod.mint(USDC, 100e6, 0, alice);
        usdc.setFrozen(address(mod), false);
        _mint(alice, USDC, 100e6);
    }

    /// T4: the issuer freezes the module's USDC. Mints close at once; USDC exits have nothing liquid; the other leg works;
    /// the Safe reports the loss and it lands in the hub.
    function test_T4_issuerFreeze() public {
        _mint(alice, USDC, 20_000e6);
        _mint(bob, USDS, 20_000e18);
        usdc.setFrozen(address(mod), true);
        assertEq(mod.liquid(USDC), 0, "a frozen balance is not liquid");
        vm.expectRevert(abi.encodeWithSelector(StableModule.ExceedsLiquid.selector, uint256(0)));
        vm.prank(alice);
        mod.redeem(USDC, 100e18, 0, alice);
        mod.poke(USDC);
        assertFalse(mod.mintOpen(USDC));
        assertGt(_redeem(alice, USDS, 1_000e18), 0, "one frozen stable never blocks another");
        assertGt(_mint(carol, USDS, 100e18), 0);
        uint256 minted = mod.mintedOf(USDC);
        vm.prank(governor);
        mod.reportLoss(0, type(uint256).max);
        (uint256 bad,) = hub.lossOf(address(mod));
        assertEq(bad, minted, "the loss is at most the leg's outstanding, which is under its cap");
        assertEq(mod.mintedOf(USDC), 0);
        assertEq(ledger.unbacked(), bad, "the core's brake sees it");
        // Thawed: the reserve is the leg's own now (P); exits pay out again and the imdUSD is kept, not burned.
        usdc.setFrozen(address(mod), false);
        uint256 supply = usd.totalSupply();
        _redeem(alice, USDC, 1_000e18);
        assertEq(usd.totalSupply(), supply, "nothing to burn against: the imdUSD is held");
        assertEq(usd.balanceOf(address(mod)), 1_000e18);
    }

    /// T4: with the idle balance frozen, what sits in a vault is still paid, straight from the vault to the receiver.
    function test_T4_vaultPartStaysReachableUnderAFreeze() public {
        // A freezable 18-decimal stable with a vault: build a third leg for it.
        FreezableStable fs = new FreezableStable("FUSD", 18);
        TroubleVault v = new TroubleVault(IERC20(address(fs)));
        fs.mint(address(this), 10_000_000e18);
        fs.approve(address(v), type(uint256).max);
        v.deposit(10_000_000e18, address(0xbeef));
        ERC4626Adapter ad = new ERC4626Adapter(address(mod), IERC4626(address(v)));
        IStableModule.LegConfig memory c = _legUsds(address(ad));
        (c.stable, c.freezeSelector) = (address(fs), bytes4(keccak256("isBlacklisted(address)")));
        _govern(abi.encode(ADD_LEG, c));
        fs.mint(alice, 20_000e18);
        vm.prank(alice);
        fs.approve(address(mod), type(uint256).max);
        _mint(alice, address(fs), 20_000e18);
        mod.rebalance(address(fs));
        fs.setFrozen(address(mod), true);
        assertEq(mod.liquid(address(fs)), 10_000e18, "the vault's half is liquid, the frozen half is not");
        uint256 had = fs.balanceOf(alice);
        uint256 out = _redeem(alice, address(fs), 5_000e18);
        assertEq(fs.balanceOf(alice) - had, out);
        vm.expectRevert(StableModule.StableFrozen.selector);
        mod.rebalance(address(fs)); // nothing is pulled INTO a frozen balance
    }

    // ------------------------------------------------------------------ P10

    /// P10 / T6: the vault queues withdrawals. Exits are served from idle and what the vault releases; the fee is computed
    /// on that liquid amount and reaches f_max as it empties, with no step and no revert.
    function test_P10_vaultQueue() public {
        _mint(alice, USDS, 12_000e18);
        _pass(1 days);
        _mint(alice, USDS, 12_000e18);
        _pass(1 days);
        _mint(alice, USDS, 12_000e18);
        mod.rebalance(USDS); // 36k: 27k in the vault, 9k idle... the 10k floor: 26k / 10k
        assertEq(usds.balanceOf(address(mod)), 10_000e18, "idle = max(25%, the first 10,000)");
        assertEq(mod.liquid(USDS), mod.reserve(USDS), "an instant vault: all of it is liquid");
        assertEq(mod.exitFeeNow(USDS), FEE_MIN);
        vault.setGate(2_000e18); // the vault releases 2,000 now
        assertEq(mod.liquid(USDS), 12_000e18);
        // f at L = 12k of T = 25k: 0.5% - 0.4% x 12/25 = 0.308%
        assertEq(mod.exitFeeNow(USDS), 0.00308e18, "the fee is computed on the liquid reserve");
        (uint256 quoted,) = mod.quoteRedeem(USDS, 11_000e18);
        uint256 out = _redeem(alice, USDS, 11_000e18); // idle 10k + the vault's 2k: served in one call
        assertEq(out, quoted);
        assertTrue(_backed(USDS));
        assertGt(mod.exitFeeNow(USDS), 0.0048e18, "nearly empty: nearly f_max");
        vm.expectRevert(); // ExceedsLiquid: users move to another stable or to redemption
        vm.prank(alice);
        mod.redeem(USDS, 5_000e18, 0, alice);
    }

    /// P10: the vault says it will pay and then does not. The structure pass: an exit that needs it reverts whole and nothing is
    /// recorded; an exit idle covers is paid as quoted (CONVERTED: it used to return 0 and halt the leg).
    function test_P10_vaultRefusesInsideTheExit() public {
        _mint(alice, USDS, 12_000e18);
        _pass(1 days);
        _mint(alice, USDS, 12_000e18);
        mod.rebalance(USDS);
        _borrow(alice, 5_000e18);
        vault.setStuck(true);
        uint256 idle = usds.balanceOf(address(mod));
        assertEq(idle, 10_000e18);
        // 11k asks for more than idle: the pull fails and the exit reverts whole.
        uint256 held = usd.balanceOf(alice);
        vm.prank(alice);
        vm.expectRevert(bytes("stuck"));
        mod.redeem(USDS, 11_000e18, 0, alice);
        assertEq(usd.balanceOf(alice), held);
        assertFalse(mod.leg(1).halted, "nothing is written about the refusal");
        assertEq(mod.leg(1).yieldBps, 7_500);
        // Within idle: paid as quoted, never calling the vault.
        (uint256 quoted,) = mod.quoteRedeem(USDS, 10_000e18);
        uint256 out = _redeem(alice, USDS, 10_000e18);
        assertEq(out, quoted, "an exit idle covers is paid as quoted");
        assertGt(out, uint256(10_000e18) * 1000 / 1005 - 1, "at most f_max");
        assertTrue(_backed(USDS));
    }

    /// P10 / T5: a vault loss up to P changes nothing for users; beyond it mints close and the exit fee is f_max.
    function test_P10_T5_vaultLoss() public {
        _mint(alice, USDS, 12_000e18);
        _pass(1 days);
        _mint(alice, USDS, 12_000e18);
        _redeem(alice, USDS, 4_000e18); // fees: the leg owns something
        mod.rebalance(USDS);
        uint256 owned = mod.owned(USDS);
        assertGt(owned, 0);
        // A loss smaller than what the leg owns: 1e-7 of the vault ~ 0.001 USDS of ours.
        vault.lose(usds.balanceOf(address(vault)) / 100_000_000);
        assertLt(mod.owned(USDS), owned);
        assertTrue(_backed(USDS) && mod.mintOpen(USDS));
        assertGt(_mint(alice, USDS, 10e18), 0, "a loss inside P changes nothing");
        // A 10% loss.
        vault.lose(usds.balanceOf(address(vault)) / 10);
        assertFalse(_backed(USDS));
        assertFalse(mod.mintOpen(USDS));
        vm.expectRevert(StableModule.Impaired.selector);
        vm.prank(alice);
        mod.mint(USDS, 10e18, 0, alice);
        assertEq(mod.exitFeeNow(USDS), FEE_MAX, "short: the fee is f_max");
        uint256 out = _redeem(alice, USDS, 1_005e18);
        assertApproxEqAbs(out, 1_000e18, 1e6, "1:1 less f_max until the leg is empty");
        // Unreadable vault: nothing is reported from it, mints close, idle still pays.
        vault.setBlind(true);
        (uint256 bad0,) = hub.lossOf(address(mod));
        mod.poke(USDS);
        (uint256 bad1,) = hub.lossOf(address(mod));
        assertEq(bad1, bad0, "a view that reverts is not a loss");
        assertGt(_redeem(alice, USDS, 100e18), 0);
        vault.setBlind(false);
        mod.poke(USDS);
        (uint256 bad2,) = hub.lossOf(address(mod));
        assertEq(bad2, 0, "nor is a vault that reads short (the structure pass): the Safe reports a vault loss");
        uint256 shortBy = mod.mintedOf(USDS) - mod.reserve(USDS);
        vm.prank(governor);
        mod.reportLoss(1, shortBy);
        (bad2,) = hub.lossOf(address(mod));
        assertGt(bad2, 0);
        assertTrue(_backed(USDS));
    }

    // ------------------------------------------------------------------ P12

    /// P12: what governance cannot do, what takes 48 h, what is instant.
    function test_P12_governanceBounds() public {
        _mint(alice, USDS, 12_000e18);
        mod.rebalance(USDS);
        // An exit fee above 1%, a mint fee above 1%, f_min above f_max.
        vm.startPrank(governor);
        vm.expectRevert(StableModule.BadConfig.selector);
        Gov.tlOf(address(mod)).queue(address(mod), abi.encode(SET_CURVE | 0, TARGET, FEE_MIN, uint64(0.01e18 + 1), MINT_FEE));
        vm.expectRevert(StableModule.BadConfig.selector);
        Gov.tlOf(address(mod)).queue(address(mod), abi.encode(SET_CURVE | 0, TARGET, FEE_MIN, FEE_MAX, uint64(0.01e18 + 1)));
        vm.expectRevert(StableModule.BadConfig.selector);
        Gov.tlOf(address(mod)).queue(address(mod), abi.encode(SET_CURVE | 0, TARGET, FEE_MAX + 1, FEE_MAX, MINT_FEE));
        // A vault of another stable, a vault that takes orders from someone else, more than 80% in a vault, no adapter but a share.
        ERC4626Adapter wrongAsset = new ERC4626Adapter(address(mod), IERC4626(address(vault)));
        vm.expectRevert(StableModule.BadConfig.selector);
        Gov.tlOf(address(mod)).queue(address(mod), abi.encode(SET_YIELD | 0, address(wrongAsset), uint16(5_000), uint16(2_500), uint128(0), uint16(0)));
        ERC4626Adapter notOurs = new ERC4626Adapter(address(this), IERC4626(address(vault)));
        vm.expectRevert(StableModule.BadConfig.selector);
        Gov.tlOf(address(mod)).queue(address(mod), abi.encode(SET_YIELD | 1, address(notOurs), uint16(5_000), uint16(2_500), uint128(0), uint16(0)));
        vm.expectRevert(StableModule.BadConfig.selector);
        Gov.tlOf(address(mod)).queue(address(mod), abi.encode(SET_YIELD | 1, address(adapter), uint16(8_001), uint16(2_500), uint128(0), uint16(0)));
        vm.expectRevert(StableModule.BadConfig.selector);
        Gov.tlOf(address(mod)).queue(address(mod), abi.encode(SET_YIELD | 0, address(0), uint16(1), uint16(2_500), uint128(0), uint16(0)));
        // A band wider than 2%, a feed that is not a contract, a leg that does not exist, an unknown kind.
        vm.expectRevert(StableModule.BadConfig.selector);
        Gov.tlOf(address(mod)).queue(address(mod), abi.encode(SET_BAND | 0, address(usdcFeed), uint32(1 days), uint16(201), uint32(6 hours), bytes4(0)));
        vm.expectRevert(StableModule.BadConfig.selector);
        Gov.tlOf(address(mod)).queue(address(mod), abi.encode(SET_BAND | 0, address(0x1234), uint32(1 days), uint16(100), uint32(6 hours), bytes4(0)));
        vm.expectRevert(StableModule.UnknownKind.selector);
        Gov.tlOf(address(mod)).queue(address(mod), abi.encode(SET_CAPS | 2, uint128(1), uint128(1)));
        vm.expectRevert(StableModule.UnknownKind.selector);
        Gov.tlOf(address(mod)).queue(address(mod), abi.encode(uint8(0x60)));
        // The same stable twice, the imdUSD itself.
        IStableModule.LegConfig memory c = _legUsdc();
        vm.expectRevert(StableModule.BadConfig.selector);
        Gov.tlOf(address(mod)).queue(address(mod), abi.encode(ADD_LEG, c));
        c.stable = address(usd);
        vm.expectRevert(StableModule.BadConfig.selector);
        Gov.tlOf(address(mod)).queue(address(mod), abi.encode(ADD_LEG, c));
        vm.stopPrank();

        // A raise takes 48 h.
        _propose(abi.encode(SET_CAPS | 0, uint128(2 * CAP_USDC), uint128(CAP_USDC)));
        _pass(48 hours - 1);
        vm.expectRevert();
        Gov.exec(address(mod), SET_CAPS | 0);
        _pass(1);
        Gov.execNotBy(stranger, address(mod), SET_CAPS | 0);
        assertEq(mod.leg(0).cap, 2 * CAP_USDC);

        // No function moves reserve anywhere but the leg's adapter, and nobody but the module moves the adapter.
        vm.expectRevert(ERC4626Adapter.NotModule.selector);
        vm.prank(governor);
        adapter.withdraw(1e18, governor);
        vm.expectRevert(ERC4626Adapter.NotModule.selector);
        vm.prank(governor);
        adapter.deposit(0);
        // Strangers govern nothing.
        vm.startPrank(stranger);
        vm.expectRevert(Governed.NotGovernor.selector);
        mod.close(0);
        vm.expectRevert(Governed.NotGovernor.selector);
        mod.lowerCaps(0, 0, 0);
        vm.expectRevert(Governed.NotGovernor.selector);
        mod.lowerYield(1, 0);
        vm.expectRevert(Governed.NotGovernor.selector);
        mod.reportLoss(0, 1);
        vm.expectRevert(Governed.NotGovernor.selector);
        Gov.tlOf(address(mod)).queue(address(mod), abi.encode(REOPEN | 0));
        vm.stopPrank();
    }

    /// P12: the instant acts never revert, stick, and a stranger applying a matured loosening just before cannot undo them.
    function test_P12_instantActsStickAgainstAStrangersApply() public {
        _mint(alice, USDS, 12_000e18);
        mod.rebalance(USDS);
        // Pending: a cap raise, a yield raise, a reopen (after a close).
        Gov.clear(address(mod));
        vm.prank(governor);
        mod.close(0);
        _propose(abi.encode(SET_CAPS | 0, uint128(5 * CAP_USDC), uint128(5 * CAP_USDC)));
        _propose(abi.encode(SET_YIELD | 1, address(adapter), uint16(8_000), uint16(1_000), uint128(0), uint16(2_000)));
        _propose(abi.encode(REOPEN | 0));
        _pass(48 hours);
        // Case 1: the Safe acts first: the pending loosening is gone, a stranger's apply finds nothing.
        uint256 snap = vm.snapshotState();
        // (the structure pass: the Safe's batch is [timelock.cancelAll(module), the acts]; nobody else can execute at all)
        vm.startPrank(governor);
        Gov.clear(address(mod));
        mod.lowerCaps(0, 10e18, 10e18);
        mod.lowerYield(1, 0);
        mod.close(0);
        vm.stopPrank();
        vm.expectRevert(Timelock.NothingPending.selector);
        Gov.exec(address(mod), SET_CAPS | 0);
        vm.expectRevert(Timelock.NothingPending.selector);
        Gov.exec(address(mod), SET_YIELD | 1);
        vm.expectRevert(Timelock.NothingPending.selector);
        Gov.exec(address(mod), REOPEN | 0);
        vm.revertToState(snap);
        // Case 2: the stranger applies first; the Safe's acts still go through and still hold.
        Gov.execNotBy(stranger, address(mod), SET_CAPS | 0);
        Gov.execNotBy(stranger, address(mod), SET_YIELD | 1);
        Gov.execNotBy(stranger, address(mod), REOPEN | 0);
        vm.startPrank(governor);
        Gov.clear(address(mod));
        mod.lowerCaps(0, 10e18, 10e18);
        Gov.clear(address(mod));
        mod.lowerYield(1, 0);
        Gov.clear(address(mod));
        mod.close(0);
        Gov.clear(address(mod));
        mod.close(0); // a no-op never reverts
        Gov.clear(address(mod));
        mod.lowerCaps(0, type(uint128).max, type(uint128).max);
        Gov.clear(address(mod));
        mod.lowerYield(1, 9_999);
        mod.reportLoss(0, 0);
        vm.stopPrank();
        assertEq(mod.leg(0).cap, 10e18);
        assertEq(mod.leg(0).dailyCap, 10e18);
        assertFalse(mod.mintOpen(USDC));
        // "Pull back to idle at once": anyone runs the rebalance after the Safe's lower.
        vm.prank(stranger);
        mod.rebalance(USDS);
        assertEq(usds.balanceOf(address(mod)), mod.reserve(USDS), "all idle");
        // Reopening is 48 h, and never onto a shortfall.
        _propose(abi.encode(REOPEN | 0));
        _pass(48 hours);
        Gov.exec(address(mod), REOPEN | 0);
        assertTrue(mod.mintOpen(USDC));
    }

    // ------------------------------------------------------------------ P13

    /// P13 / T12: every conversion rounds for the module; R x 10^(18 - dec) >= O in exact integers after any amounts.
    function testFuzz_P13_decimalsRoundForTheModule(uint256 a, uint256 b, uint256 c, uint256 price) public {
        price = bound(price, 0.99e8, 1.01e8);
        usdcFeed.set(int256(price));
        a = bound(a, 1, 20_000e6);
        uint256 got = _mint(alice, USDC, a);
        uint256 cap1 = a * 1e12;
        assertLe(got, price < 1e8 ? cap1 * price / 1e8 : cap1);
        assertTrue(_backed(USDC));
        b = bound(b, 1, got);
        vm.prank(alice);
        try mod.redeem(USDC, b, 0, alice) returns (uint256 out) {
            assertLt(out * 1e12, b, "an exit paid at least 1:1");
            assertGt(out, 0);
        } catch (bytes memory err) {
            assertEq(bytes4(err), StableModule.ZeroOut.selector, "an exit that would pay 0 reverts");
            assertLt(b, 1.01e12 + 1);
        }
        assertTrue(_backed(USDC));
        c = bound(c, 1, 3_000e6);
        got = _mint(bob, USDC, c);
        assertTrue(_backed(USDC));
        vm.prank(bob);
        try mod.redeem(USDC, got, 0, bob) returns (uint256 out) {
            assertLt(out, c, "the dust stayed with the module");
        } catch {}
        assertTrue(_backed(USDC));
        assertEq(mod.mintedOf(USDC) + mod.mintedOf(USDS), _hubOutstanding());
    }

    // ------------------------------------------------------------------ the rest of the threat table

    /// T11: O is a counter. A donation becomes P (the donor loses it). An inflated share price is not reserve until
    /// `harvest` recognises it, at most `maxYieldBps` a year.
    function test_T11_donationAndInflatedSharePrice() public {
        _mint(alice, USDS, 12_000e18);
        _pass(1 days);
        _mint(alice, USDS, 12_000e18);
        mod.rebalance(USDS);
        uint256 minted = mod.mintedOf(USDS);
        uint256 owned = mod.owned(USDS);
        usds.mint(address(mod), 500e18); // a donation
        assertEq(mod.mintedOf(USDS), minted);
        assertEq(mod.owned(USDS), owned + 500e18);
        // The vault's share price doubles for a block.
        uint256 r = mod.reserve(USDS);
        vault.accrue(usds.balanceOf(address(vault)));
        assertEq(mod.reserve(USDS), r, "an unrecognised gain is not reserve");
        assertEq(mod.harvest(USDS), 0, "nothing in the same block");
        _pass(365 days / 100);
        uint256 rec = mod.harvest(USDS);
        // 20% a year on 14,000 booked, for 1% of a year = 28
        assertApproxEqAbs(rec, 28e18, 1e15, "recognised under the rate cap");
        assertEq(mod.reserve(USDS), r + rec);
        // A fall counts at once.
        vault.lose(usds.balanceOf(address(vault)) * 3 / 4);
        assertLt(mod.reserve(USDS), r);
    }

    /// T11: the adapter refuses a vault it would dominate (never a first depositor).
    function test_T11_shallowVaultIsRefused() public {
        TroubleVault empty = new TroubleVault(IERC20(USDS));
        ERC4626Adapter ad = new ERC4626Adapter(address(mod), IERC4626(address(empty)));
        _mint(alice, USDS, 12_000e18);
        _govern(abi.encode(SET_YIELD | 1, address(ad), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(2_000)));
        vm.expectRevert(ERC4626Adapter.TooShallow.selector);
        mod.rebalance(USDS);
    }

    /// The buffer rule: idle >= max(25% of the reserve, the first 10,000); the vault at most its share.
    function test_idleBufferRule() public {
        vm.expectRevert(StableModule.NoAdapter.selector);
        mod.rebalance(USDC);
        _mint(alice, USDS, 8_000e18);
        vm.expectRevert(StableModule.NothingToDo.selector); // the first 10,000 stays idle
        mod.rebalance(USDS);
        _mint(alice, USDS, 4_000e18);
        assertEq(mod.rebalance(USDS), 2_000e18);
        _pass(3 days);
        _mint(alice, USDS, 12_000e18);
        _pass(1 days);
        _mint(alice, USDS, 12_000e18);
        _pass(1 days);
        _mint(alice, USDS, 12_000e18);
        // 48k: 25% idle = 12k, the vault 36k = 75%.
        assertEq(mod.rebalance(USDS), 36_000e18);
        vm.expectRevert(StableModule.NothingToDo.selector); // it cannot be spun
        mod.rebalance(USDS);
        // An exit takes idle first, then pulls in the same call; the next rebalance restores the buffer.
        _redeem(alice, USDS, 20_000e18);
        assertLt(usds.balanceOf(address(mod)), 5_000e18);
        mod.rebalance(USDS);
        assertGe(usds.balanceOf(address(mod)), 10_000e18);
        assertTrue(_backed(USDS));
    }

    /// Past its own outstanding a leg pays out reserve it owns: the imdUSD is kept (no supply term moves) and the next
    /// mints are served from it before the hub mints.
    function test_ownedReserveIsAStandingBidAndAsk() public {
        _mint(alice, USDC, 10_000e6);
        usdc.mint(address(mod), 5_000e6); // the toll, a donation
        _borrow(bob, 20_000e18);
        uint256 minted = mod.mintedOf(USDC);
        uint256 supply = usd.totalSupply();
        _redeem(bob, USDC, minted + 2_000e18);
        assertEq(mod.mintedOf(USDC), 0);
        assertEq(usd.totalSupply(), supply - minted, "only the outstanding part burned");
        assertEq(usd.balanceOf(address(mod)), 2_000e18, "the rest is held");
        assertEq(_hubOutstanding(), 0);
        // The next mint is served from the held imdUSD first.
        uint256 got = _mint(carol, USDC, 3_000e6);
        assertEq(usd.balanceOf(address(mod)), 0);
        assertEq(mod.mintedOf(USDC), got - 2_000e18, "the hub minted only the rest");
        assertTrue(_backed(USDC));
    }

    /// T13: a leg's adapter is replaced whole: everything comes back to idle first. The structure pass: by anyone's rebalance
    /// once the Safe cut the share to 0 (SET_YIELD itself calls no vault), a gain not yet recognised included.
    function test_T13_adapterSwapBringsEverythingHome() public {
        _mint(alice, USDS, 12_000e18);
        _pass(1 days);
        _mint(alice, USDS, 12_000e18);
        mod.rebalance(USDS);
        vault.accrue(usds.balanceOf(address(vault)) / 100); // 1% unrecognised gain
        uint256 r = mod.reserve(USDS);
        vm.prank(governor);
        mod.lowerYield(1, 0);
        vm.prank(stranger);
        mod.rebalance(USDS);
        _govern(abi.encode(SET_YIELD | 1, address(0), uint16(0), uint16(2_500), uint128(10_000e18), uint16(0)));
        assertEq(mod.leg(1).adapter, address(0));
        assertGt(mod.reserve(USDS), r, "the gain came home too");
        assertEq(usds.balanceOf(address(mod)), mod.reserve(USDS));
        assertLt(adapter.assets(), 1e6, "nothing left behind");
    }

    /// The module's constructor refuses bad launch legs; it has no rows at the hub until governance adds it.
    function test_launchLegsAndHubRow() public {
        IStableModule.LegConfig[] memory legs = new IStableModule.LegConfig[](2);
        legs[0] = _legUsdc();
        legs[1] = _legUsdc();
        // try/catch, not vm.expectRevert + `new`: under dynamic test linking (Solar, forge 1.9's default) a reverting `new`
        // ended the test there as a pass, so the later cases never ran (a review before wave 7).
        try new StableModule(IERC20(address(usd)), IMinterHub(address(hub)), Gov.tl(governor), legs) returns (StableModule) {
            revert("two legs of one stable built");
        } catch (bytes memory e) {
            assertEq(bytes4(e), StableModule.BadConfig.selector);
        }
        legs = new IStableModule.LegConfig[](1);
        legs[0] = _legUsdc();
        StableModule fresh = new StableModule(IERC20(address(usd)), IMinterHub(address(hub)), Gov.tl(governor), legs);
        vm.startPrank(alice);
        usdc.approve(address(fresh), type(uint256).max);
        vm.expectRevert(); // NotSpoke: not a row yet, nothing can mint
        fresh.mint(USDC, 100e6, 0, alice);
        vm.stopPrank();
        assertEq(fresh.legCount(), 1);
        assertEq(mod.legCount(), 2);
        assertEq(mod.assets(), 0);
        _mint(alice, USDC, 100e6);
        assertEq(mod.assets(), 100e18);
    }

    /// Worked numbers of the report (section "formulas").
    function test_workedNumbers() public {
        // Mint 12,000 USDC into an empty leg, T = 25,000: fee = 0.1% x 12,000^2 / (2 x 25,000) = 2.88
        assertEq(_mint(alice, USDC, 12_000e6), 12_000e18 - 2.88e18);
        _pass(1 days);
        // 13,000 more, from 12k to 25k: 0.1% x (25,000^2 - 12,000^2) / 50,000 = 9.62
        assertEq(_mint(alice, USDC, 13_000e6), 13_000e18 - 9.62e18);
        _pass(1 days);
        // 10,000 more above the target: flat 0.1% = 10
        assertEq(_mint(alice, USDC, 10_000e6), 9_990e18);
        // Exit 10,010 imdUSD from 35k: all above the target, 0.1% on top: 10,000 out.
        assertEq(_redeem(alice, USDC, 10_010e18), 10_000e6);
        // Exit 10,000 USDC from 25k to 15k: 10,000 + (0.5% x 10,000 - 0.4% x (25,000^2 - 15,000^2) / 50,000) = 10,018
        assertEq(_redeem(alice, USDC, 10_018e18), 10_000e6);
        // The rest, 15,000 to 0: 15,000 x 0.5% - 0.4% x 15,000^2 / 50,000 = 57 -> 15,057
        assertEq(mod.maxRedeem(USDC), 15_057e18);
        (uint256 q,) = mod.quoteRedeem(USDC, 1_000e18);
        // 1,000 imdUSD at L = 15k: x(1 + 0.26%) + 0.4% x^2 / 50,000 = 1,000 -> x = 997.3272...
        assertApproxEqAbs(q, 997.327375e6, 1);
    }
}

/// @notice A yield adapter whose every withdrawal loses one unit of what it holds (a vault's share rounding).
contract LossyAdapter {
    address public immutable asset;
    address public immutable module;
    uint256 public assets;

    constructor(address asset_, address module_) {
        (asset, module) = (asset_, module_);
    }

    function liquid() external view returns (uint256) {
        return assets > 0 ? assets - 1 : 0;
    }

    function deposit(uint256 amount) external {
        require(msg.sender == module);
        assets += amount;
    }

    function withdraw(uint256 amount, address to) external {
        require(msg.sender == module && amount + 1 <= assets);
        assets -= amount + 1;
        IERC20(asset).transfer(to, amount);
        IERC20(asset).transfer(address(0xdead), 1);
    }
}
