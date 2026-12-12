// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {StableBase, StableViews, TroubleVault} from "../utils/StableKit.sol";
import {MockLiveAggregator} from "../utils/Mocks.sol";
import {StableModule} from "../../src/peg/StableModule.sol";
import {ERC4626Adapter} from "../../src/peg/ERC4626Adapter.sol";
import {Gov} from "../utils/Gov.sol";

/// @notice Goal audit (job 92cb2435), stable module: SDC-1, SRBG-1 (this contract) and SEL-1 (GoalEStableExitTest).
/// Every test here fails before the fix (the goal proofs, ported) and passes after the fix.
contract GoalEStableTest is StableBase {
    using StableViews for StableModule;

    function setUp() public {
        _setUpStable();
    }

    // ---------------------------------------------------------------- SDC-1 (P1/C2): a deposit the vault can pay back

    /// With nothing booked the vault was never read: rebalance put 30k into a vault that releases nothing.
    function test_SDC1_firstDepositIntoVaultThatCannotPayIsRefused() public {
        vault.setGate(0);
        _mint(alice, address(usds), 40_000e18);
        assertEq(mod.leg(1).booked, 0);
        vm.prank(stranger);
        vm.expectRevert(StableModule.Impaired.selector);
        mod.rebalance(address(usds));
        assertEq(mod.leg(1).booked, 0, "nothing booked");
        assertEq(adapter.liquid(), 0);
    }

    /// The same through a matured SET_YIELD applied by anyone, then anyone's rebalance, in one block.
    function test_SDC1_successorAppliedThenDepositInSameBlockIsRefused() public {
        TroubleVault v2 = new TroubleVault(IERC20(address(usds)));
        usds.mint(address(this), 100_000_000e18);
        usds.approve(address(v2), type(uint256).max);
        v2.deposit(100_000_000e18, address(0xbeef));
        ERC4626Adapter b = new ERC4626Adapter(address(mod), IERC4626(address(v2)));
        _mint(alice, address(usds), 40_000e18);
        mod.rebalance(address(usds));
        _propose(abi.encode(uint8(SET_YIELD | 1), address(b), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(2_000)));
        _pass(48 hours);
        v2.setGate(0); // the successor stops paying during the 48 h
        // the structure pass: the switch needs nothing booked in the old vault (anyone's rebalance once the share is 0)
        vm.prank(governor);
        mod.lowerYield(1, 0);
        mod.rebalance(address(usds));
        Gov.execNotBy(stranger, address(mod), SET_YIELD | 1);
        vm.startPrank(stranger);
        vm.expectRevert(StableModule.Impaired.selector);
        mod.rebalance(address(usds));
        vm.stopPrank();
        assertEq(b.liquid(), 0);
        assertEq(mod.leg(1).booked, 0);
    }

    /// A vault that releases 1 wei counted as releasing: a second deposit went in.
    function test_SDC1_vaultReleasingOneWeiTakesNoMore() public {
        _mint(alice, address(usds), 40_000e18);
        mod.rebalance(address(usds));
        vault.setGate(1);
        _pass(1 days);
        _mint(bob, address(usds), 9_000e18);
        uint256 b0 = mod.leg(1).booked;
        vm.expectRevert(StableModule.Impaired.selector);
        mod.rebalance(address(usds));
        assertEq(mod.leg(1).booked, b0);
    }

    /// A vault that takes a deposit but reads under what it holds right after (a deposit fee, a short share mint) is refused
    /// too, while it still releases the deposit: the read-back check (the release check alone does not catch it).
    function test_SDC1_vaultReadingUnderTheDepositIsRefused() public {
        _mint(alice, address(usds), 40_000e18);
        mod.rebalance(address(usds)); // 30k booked, read honestly
        _pass(1 days);
        _mint(bob, address(usds), 8_000e18);
        // From here the vault's book reads 35k: right before the deposit (over the 30k booked: fine), 1k short after it.
        vm.mockCall(address(adapter), abi.encodeWithSelector(adapter.assets.selector), abi.encode(uint256(35_000e18)));
        vm.expectRevert(StableModule.Impaired.selector);
        mod.rebalance(address(usds));
        vm.clearMockedCalls();
        assertGt(mod.rebalance(address(usds)), 30_000e18, "the honest read takes it");
    }

    /// The fix keeps the honest path: a vault that releases the whole deposit takes it (and the next one).
    function test_SDC1_honestVaultStillTakesDeposits() public {
        _mint(alice, address(usds), 40_000e18);
        uint256 inVault = mod.rebalance(address(usds));
        assertEq(inVault, 30_000e18);
        _pass(1 days);
        _mint(bob, address(usds), 9_000e18);
        assertGt(mod.rebalance(address(usds)), inVault);
    }

    /// C2 fuzzed (the goal proof's fuzz): any first mint, any gate, any delay, any caller: a deposit that goes in leaves the
    /// vault able to pay it back (within the 1 ppm rounding the guard allows).
    function testFuzz_SDC1_depositLeavesVaultAblePay(uint256 amt, uint256 gate, uint256 dt, uint256 who) public {
        amt = bound(amt, 14_000e18, 50_000e18);
        gate = bound(gate, 0, 50_000e18);
        address w = [alice, bob, carol, stranger][who % 4];
        vault.setGate(gate);
        _mint(alice, address(usds), amt);
        _pass(bound(dt, 0, 3 days));
        vm.prank(w);
        try mod.rebalance(address(usds)) returns (uint256 inVault) {
            assertGe(adapter.liquid() + inVault / 1e6, inVault, "deposit into a vault that cannot pay it back");
        } catch {}
    }

    /// The same over a second deposit into a vault that already holds part of the reserve: any gate, any later mint.
    function testFuzz_SDC1_laterDepositLeavesVaultAblePay(uint256 amt, uint256 gate) public {
        _mint(alice, address(usds), 40_000e18);
        mod.rebalance(address(usds));
        uint256 before = mod.leg(1).booked;
        _pass(1 days);
        _mint(bob, address(usds), bound(amt, 5_000e18, 9_000e18));
        vault.setGate(bound(gate, 0, 60_000e18)); // after the mint (a vault releasing nothing closes minting, P10)
        try mod.rebalance(address(usds)) returns (uint256) {
            uint256 dep = mod.leg(1).booked - before;
            if (dep != 0) assertGe(adapter.liquid() + dep / 1e6, dep, "a deposit the vault cannot release");
        } catch {}
    }

    // ---------------------------------------------------------------- SRBG-1 (P3): SET_BAND to a new feed

    /// A <=0 round on the old feed 1 h ago (reopen delay 6 h) no longer held minting once a matured SET_BAND to a new feed was
    /// applied by a stranger: the new feed's history does not hold it, and nothing recorded it.
    function test_SRBG1_setBandToANewFeedClosesUntilTheNewFeedHeldTheDelay() public {
        MockLiveAggregator nf = new MockLiveAggregator(8, 1e8);
        _propose(abi.encode(SET_BAND | 1, address(nf), uint32(25 hours), uint16(100), uint32(6 hours), bytes4(0)));
        _pass(40 hours);
        nf.push(1e8);
        usdsFeed.push(1e8);
        _pass(7 hours);
        usdsFeed.push(0); // the leg's feed answers 0
        _pass(1 hours);
        usdsFeed.push(1e8);
        assertFalse(mod.mintOpen(address(usds)), "held on the old feed");
        Gov.execNotBy(stranger, address(mod), SET_BAND | 1);
        assertFalse(mod.mintOpen(address(usds)), "P3: a <=0 round 1 h ago (delay 6 h) no longer holds minting");
        // Reopens only by poke after the new feed's reopen delay in band.
        nf.push(1e8);
        mod.poke(address(usds));
        assertFalse(mod.mintOpen(address(usds)));
        _pass(6 hours);
        nf.push(1e8);
        mod.poke(address(usds));
        assertTrue(mod.mintOpen(address(usds)), "open again after the delay on the new feed");
    }

    /// SET_BAND on the SAME feed (a band or delay change) does not close the leg: its own history is still read.
    function test_SRBG1_setBandOnTheSameFeedKeepsTheLegOpen() public {
        _propose(abi.encode(SET_BAND | 1, address(usdsFeed), uint32(25 hours), uint16(50), uint32(6 hours), bytes4(0)));
        _pass(48 hours);
        usdsFeed.push(1e8);
        mod.poke(address(usds));
        assertTrue(mod.mintOpen(address(usds)));
        Gov.exec(address(mod), SET_BAND | 1);
        assertTrue(mod.mintOpen(address(usds)), "same feed: open");
        assertFalse(mod.leg(1).bandClosed);
    }
}

/// @notice SEL-1 (P4): quoteRedeem and redeem agree for an exit that pulls from a vault whose share rate is not 1.
contract GoalEStableExitTest is StableBase {
    using StableViews for StableModule;

    function setUp() public {
        _setUpStable();
        _mint(alice, address(usds), 40_000e18);
        _mint(alice, address(usdc), 40_000e6);
        // a share rate that is not 1 (sUSDS-like): withdraw burns ceil shares, previewRedeem floors
        vault.accrue(31_415_926_535_897_932_384_626);
        mod.rebalance(address(usds)); // 30k into the vault
        _pass(1 days);
    }

    function _amount(uint256 x) internal view returns (uint256) {
        return bound(x, usds.balanceOf(address(mod)) + 1, mod.maxRedeem(address(usds)));
    }

    /// The goal proof's concrete case: minOut = the quote reverted Slippage(q - 1).
    function test_SEL1_quoteAsMinOutPays() public {
        uint256 amt = _amount(8181);
        (uint256 q,) = mod.quoteRedeem(address(usds), amt);
        assertGt(q, 0);
        vm.prank(alice);
        uint256 out = mod.redeem(address(usds), amt, q, alice);
        assertEq(out, q, "redeem pays the quote");
    }

    /// The fuzz's first counterexample (5166) and a sweep of pull sizes: every one pays exactly its quote.
    function test_SEL1_quoteEqRedeemSweep() public {
        uint256[6] memory xs = [uint256(5166), 8181, 1, 777_777, 10 ** 21, type(uint256).max / 3];
        for (uint256 i; i < xs.length; ++i) {
            _check(_amount(xs[i]));
        }
        for (uint256 k = 1; k <= 40; ++k) {
            _check(_amount(k * 7919 * 1e17 + k));
        }
    }

    function testFuzz_SEL1_quoteEqRedeem_pull(uint256 amt) public {
        _check(_amount(amt));
    }

    function _check(uint256 amt) internal {
        (uint256 q,) = mod.quoteRedeem(address(usds), amt);
        uint256 s0 = vm.snapshotState();
        vm.prank(alice);
        try mod.redeem(address(usds), amt, q, alice) returns (uint256 out) {
            assertEq(out, q, "redeem pays the quote");
        } catch {
            assertEq(q, 0, "quoted an exit redeem refuses");
        }
        vm.revertToState(s0);
    }
}
