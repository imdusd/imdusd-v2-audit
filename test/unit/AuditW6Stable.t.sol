// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StableBase, FreezableStable, StableViews} from "../utils/StableKit.sol";
import {StableModule} from "../../src/peg/StableModule.sol";
import {IStableModule, IYieldAdapter} from "../../src/peg/IStableModule.sol";
import {TransientReentrancyGuard} from "../../src/TransientReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockLiveAggregator} from "../utils/Mocks.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {Gov} from "../utils/Gov.sol";
import {Timelock} from "../../src/gov/Timelock.sol";

using StableViews for StableModule;

/// @dev An adapter that tries to apply a matured module proposal from inside `withdraw` (a review before wave 6).
contract ReenterAdapter is IYieldAdapter {
    address public immutable asset;
    address public immutable module;
    uint8 public kind;
    bool public tried;
    bool public refused;

    constructor(address asset_, address module_) {
        (asset, module) = (asset_, module_);
    }

    function arm(uint8 k) external {
        kind = k;
    }

    function assets() external view returns (uint256) {
        return IERC20(asset).balanceOf(address(this));
    }

    function liquid() external view returns (uint256) {
        return IERC20(asset).balanceOf(address(this));
    }

    function deposit(uint256) external {}

    function withdraw(uint256 amount, address to) external {
        if (kind != 0) {
            tried = true;
            // the structure pass: a vault (anyone but the Safe) cannot execute at all ...
            bool stranger;
            try Gov.tlOf(module).execute(Gov.idOf(module, kind)) {} catch (bytes memory e) {
                stranger = bytes4(e) == Timelock.NotGovernor.selector;
            }
            // ... and even the Safe's own execute, were it ever made from inside one of the module's calls, lands nothing over
            // half-written state (the module's `_entered()` guard in `_apply`, wave-6 review C1)
            Gov.asGovForce(module);
            try Gov.tlOf(module).execute(Gov.idOf(module, kind)) {} catch (bytes memory e) {
                refused = stranger && bytes4(e) == TransientReentrancyGuard.ReentrancyGuardReentrantCall.selector;
            }
        }
        IERC20(asset).transfer(to, amount);
    }
}

/// a review before wave 6: D1-D5, maxMint, quoteRedeem, applyPending inside a module call, and
/// a governance decision for the module's row. Every test here failed on the code before the fix.
contract AuditW6StableTest is StableBase {
    address USDC;
    address USDS;

    function setUp() public {
        _setUpStable();
        (USDC, USDS) = (address(usdc), address(usds));
    }

    function _owed() internal view returns (uint256 b) {
        (b,) = hub.lossOf(address(mod));
    }

    function _bad() internal view returns (uint256 b) {
        (,,,,,, b,,) = hub.rows(modRow);
    }

    function _covered() internal view returns (uint256 c) {
        (,,,,,,,, c) = hub.rows(modRow);
    }

    function _borrow(address who, uint256 amount, uint256 salt) internal {
        ethFeed.set(2000e18);
        (uint256 p, uint256 n) = ledger.sorted().findInsertPosition(ETH, 0.05e18);
        vm.prank(who);
        ledger.open(
            ETH, salt, Adjust(int256(amount / 500), int256(amount), 0.05e18, p, n, false, type(uint256).max, address(0))
        );
    }

    function _reopenBand() internal {
        mod.poke(USDC);
        _pass(6 hours);
        mod.poke(USDC);
    }

    // ------------------------------------------------------------------ D1: governance cannot pause exits

    /// SET_BAND can no longer change a leg's freeze flag (fixed for life at listing; its bytes4 field is ignored). Was
    /// test_D1_setBandSelectorPausesExits: balanceOf(address) read the module's own balance as frozen.
    function test_D1_setBandCannotChangeTheFreezeSelector() public {
        _mint(alice, USDC, 20_000e6);
        bytes4 sel = mod.leg(0).freezeSelector;
        _govern(
            abi.encode(SET_BAND | 0, address(usdcFeed), uint32(25 hours), uint16(50), uint32(6 hours), IERC20.balanceOf.selector)
        );
        assertEq(mod.leg(0).bandBps, 50, "the band itself changed");
        assertEq(mod.leg(0).freezeSelector, sel, "the freeze flag did not");
        assertGt(mod.liquid(USDC), 19_000e6, "the idle balance is liquid");
        assertGt(_redeem(alice, USDC, 1_000e18), 0, "exits work");
    }

    /// The worst selector a new leg could be listed with (balanceOf: a non-zero word for the module) is not a freeze flag:
    /// only an answer of exactly 1 is. It closes minting (unreadable), never exits.
    function test_D1_aNonFlagAnswerClosesMintingButNeverExits() public {
        FreezableStable dai = new FreezableStable("DAI", 18);
        MockLiveAggregator f = new MockLiveAggregator(8, 1e8);
        IStableModule.LegConfig memory c = _legUsds(address(0));
        (c.stable, c.feed, c.freezeSelector, c.yieldBps, c.maxYieldBps) = (address(dai), address(f), IERC20.balanceOf.selector, 0, 0);
        _govern(abi.encode(ADD_LEG, c));
        dai.mint(alice, 100_000e18);
        vm.prank(alice);
        dai.approve(address(mod), type(uint256).max);
        _mint(alice, address(dai), 20_000e18);
        assertFalse(mod.mintOpen(address(dai)), "a balance is not a flag: minting closes");
        assertGt(mod.liquid(address(dai)), 19_000e18, "the idle balance stays liquid");
        assertGt(_redeem(alice, address(dai), 5_000e18), 4_900e18, "exits pay");
    }

    // ------------------------------------------------------------------ D2 / D3 + the covered loss

    /// Was test_D2_recoveredLossNeverRefillsTheHubReserve.
    function test_D2_recoveredLossRefillsTheHubReserve() public {
        _borrow(carol, 100_000e18, 1);
        vm.prank(carol);
        usd.transfer(address(hub), 30_000e18); // the pooled first-loss reserve
        _mint(alice, USDC, 20_000e6);
        uint256 reserve0 = hub.reserve();
        uint256 used0 = hub.usedOf(modRow);
        usdc.setFrozen(address(mod), true);
        mod.poke(USDC);
        vm.prank(governor);
        mod.reportLoss(0, type(uint256).max);
        uint256 spent = reserve0 - hub.reserve();
        assertGt(spent, 19_000e18, "the reserve pays the frozen leg's loss at once");
        assertEq(_covered(), spent, "and it stays counted against the module's row");
        assertEq(hub.usedOf(modRow), used0, "no room came back");
        assertEq(hub.unbacked(), 0, "not unbacked supply");
        // A REOPEN cannot apply while the row owes (the module's own brake).
        _propose(abi.encode(REOPEN | 0));
        _pass(48 hours);
        vm.expectRevert(StableModule.Impaired.selector);
        Gov.exec(address(mod), REOPEN | 0);
        // The freeze lifts: the value is back.
        usdc.setFrozen(address(mod), false);
        _redeem(alice, USDC, 19_000e18); // paid from reserve the leg owns: the imdUSD is kept
        mod.settleLoss(); // the kept imdUSD pays back 19k
        mod.poke(USDC); // the rest from the value the leg owns
        assertEq(_owed(), 0, "settled");
        assertEq(_bad() + _covered(), 0);
        assertEq(hub.reserve(), reserve0, "the reserve is whole again");
        assertTrue(_backed(USDC), "P1");
        assertEq(mod.mintedOf(USDC) + mod.mintedOf(USDS), _hubOutstanding(), "the legs' counters are the hub's");
        Gov.exec(address(mod), REOPEN | 0);
        _reopenBand();
        assertGt(_mint(bob, USDC, 1_000e6), 0, "minting is back");
    }

    /// Was test_D3_recoveredPartialLossStaysBookedWhileTheLegIsOutstanding.
    function test_D3_partialLossClearsWithTheLegOpen() public {
        _borrow(carol, 100_000e18, 1);
        _mint(alice, USDC, 20_000e6);
        uint256 minted0 = mod.mintedOf(USDC);
        usdc.setFrozen(address(mod), true);
        mod.poke(USDC);
        vm.prank(governor);
        mod.reportLoss(0, 10_000e18);
        assertEq(_bad(), 10_000e18, "no reserve: bad");
        usdc.setFrozen(address(mod), false); // all 20k came back
        mod.poke(USDC); // anyone's poke settles: the owned value turns the loss back into outstanding
        assertEq(_owed(), 0, "cleared with the leg open and outstanding");
        assertEq(ledger.unbacked(), 0, "the core brake is off");
        assertEq(mod.mintedOf(USDC), minted0, "the leg's outstanding is whole again");
        assertTrue(_backed(USDC));
    }

    /// A frozen balance is not value: a poke while the issuer still freezes the leg restores nothing (the loss stays owed).
    function test_D2_aPokeWhileFrozenRestoresNothing() public {
        _mint(alice, USDC, 20_000e6);
        usdc.setFrozen(address(mod), true);
        mod.poke(USDC);
        vm.prank(governor);
        mod.reportLoss(0, 10_000e18);
        uint256 owed = _owed();
        assertGt(owed, 0);
        mod.poke(USDC);
        assertEq(_owed(), owed, "still owed while frozen");
        usdc.setFrozen(address(mod), false);
        mod.poke(USDC);
        assertEq(_owed(), 0, "restored once the freeze lifts");
    }

    /// The property over orderings: whatever the reserve, the share reported, and the exits, mints, pokes and settles
    /// around the recovery (several per block), a loss reported in a freeze and later recovered in full ends with hub bad
    /// 0, covered 0, the hub reserve exactly where it was, and every leg backed (P1).
    function testFuzz_recoveredLossEndsWhole(uint256 reserve, uint256 share, uint256 seed) public {
        _borrow(carol, 200_000e18, 1);
        reserve = bound(reserve, 0, 60_000e18);
        if (reserve != 0) {
            vm.prank(carol);
            usd.transfer(address(hub), reserve);
        }
        _mint(alice, USDC, 30_000e6);
        _mint(bob, USDS, 20_000e18);
        mod.rebalance(USDS);
        uint256 reserve0 = hub.reserve();
        usdc.setFrozen(address(mod), true);
        mod.poke(USDC);
        share = bound(share, 1, 10_000);
        uint256 amount = mod.mintedOf(USDC) * share / 10_000;
        vm.prank(governor);
        mod.reportLoss(0, amount);
        assertGt(_owed(), 0);
        // During the freeze: the other leg keeps working.
        for (uint256 k; k < 4; ++k) _step(uint256(keccak256(abi.encode(seed, "frozen", k))), false);
        usdc.setFrozen(address(mod), false);
        for (uint256 k; k < 8; ++k) _step(uint256(keccak256(abi.encode(seed, "free", k))), true);
        mod.settleLoss();
        mod.poke(USDC);
        assertEq(_owed(), 0, "settled in full");
        assertEq(hub.reserve(), reserve0, "the reserve is exactly where it was");
        assertTrue(_backed(USDC) && _backed(USDS), "P1 on both legs");
        assertEq(mod.mintedOf(USDC) + mod.mintedOf(USDS), _hubOutstanding(), "the legs' counters are the hub's");
    }

    function _step(uint256 r, bool unfrozen) internal {
        uint256 pick = r % 6;
        if (r & 0x100 != 0) vm.roll(vm.getBlockNumber() + 1); // otherwise several in one block
        if (pick == 0) {
            uint256 have = usd.balanceOf(alice);
            uint256 max = mod.maxRedeem(USDC);
            uint256 a = bound(r >> 16, 1, 9_000e18);
            if (unfrozen && have >= a && max >= a) _redeem(alice, USDC, a);
        } else if (pick == 1) {
            uint256 max = mod.maxRedeem(USDS);
            uint256 a = bound(r >> 16, 1, 5_000e18);
            if (usd.balanceOf(bob) >= a && max >= a) _redeem(bob, USDS, a);
        } else if (pick == 2) {
            try mod.mint(USDS, bound(r >> 16, 1e18, 3_000e18), 0, bob) {} catch {}
        } else if (pick == 3) {
            mod.poke(r & 1 == 0 ? USDC : USDS);
        } else if (pick == 4) {
            mod.settleLoss();
        } else {
            try mod.rebalance(USDS) {} catch {}
        }
        if (r & 0x200 != 0) _pass(1 hours);
    }

    // ------------------------------------------------------------------ D4

    /// History: wave-6 D4 (a relisted abandoned adapter kept `recover` open and bypassed the rate cap) was answered by never
    /// listing an abandoned adapter again. The structure pass removed abandonVault and recover: there is no door left open on
    /// a dropped adapter, so it MAY be listed again, and the PROPERTY that mattered is kept: shares it still holds from before
    /// the drop come back into the reserve only as `harvest` recognises them, under the rate cap on what is booked now.
    /// CONVERTED from test_D4_anAbandonedAdapterIsNeverListedAgain.
    function test_D4_aDroppedAdapterListedAgainStaysUnderTheRateCap() public {
        _mint(alice, USDS, 12_000e18);
        mod.rebalance(USDS); // 2,000 into the vault (idle floor 10,000)
        uint256 stranded = adapter.assets();
        assertGt(stranded, 0);
        _dropVault(1);
        assertEq(mod.reserve(USDS), usds.balanceOf(address(mod)), "dropped: not counted");
        usds.mint(address(mod), stranded); // the leg is made whole some other way (owned value)
        vm.prank(governor);
        Gov.tlOf(address(mod)).queue(address(mod), abi.encode(SET_YIELD | 1, address(adapter), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(2_000)));
        _pass(48 hours);
        Gov.exec(address(mod), SET_YIELD | 1);
        assertEq(mod.leg(1).booked, 0, "listed again with nothing booked");
        uint256 r0 = mod.reserve(USDS);
        assertEq(r0, usds.balanceOf(address(mod)), "the old shares are not reserve");
        mod.rebalance(USDS);
        uint256 b0 = mod.leg(1).booked;
        assertEq(mod.reserve(USDS), r0, "a deposit beside the old shares recognises none of them");
        _pass(365 days);
        mod.harvest(USDS);
        assertLe(mod.leg(1).booked - b0, b0 * 2_000 / 10_000 + 1, "recognised past the rate cap");
        assertGt(mod.leg(1).booked, b0, "and they do come back, at the cap");
    }

    // ------------------------------------------------------------------ D5

    /// History: wave-6 D5 (a pending REOPEN outlived a vault refusal). The structure pass: a refusal writes nothing, so it has
    /// nothing to do with what is queued; REOPEN reads no vault. CONVERTED from test_D5_aVaultRefusalDropsAPendingReopen:
    /// the Safe's REOPEN lands whatever the vault does at that moment, a stranger cannot land it, and the leg it opens still
    /// mints only while its reserve reads whole (per call).
    function test_D5_reopenReadsNoVault() public {
        _mint(alice, USDS, 12_000e18);
        _pass(1 days);
        _mint(alice, USDS, 12_000e18);
        _pass(1 days);
        _mint(alice, USDS, 12_000e18);
        mod.rebalance(USDS);
        vm.prank(governor);
        mod.close(1);
        _propose(abi.encode(REOPEN | 1));
        _pass(47 hours);
        vault.setStuck(true);
        vm.prank(alice);
        vm.expectRevert(bytes("stuck"));
        mod.redeem(USDS, 12_000e18, 0, alice); // the pull is refused inside an exit: reverts, writes nothing
        _pass(1 hours);
        Gov.strangerCannotExec(address(mod), REOPEN | 1);
        vault.setBlind(true);
        Gov.exec(address(mod), REOPEN | 1); // lands although the vault neither answers nor pays
        assertFalse(mod.leg(1).halted);
        assertFalse(mod.mintOpen(USDS), "open by flag, closed per call: the reserve cannot be shown whole");
        vault.setBlind(false);
        assertTrue(mod.mintOpen(USDS));
    }

    // ------------------------------------------------------------------ maxMint, quoteRedeem

    /// Was test_W_maxMintOverstatesWhileALossStands: any mint inside maxMint goes through, also while the row owes.
    function testFuzz_W_maxMintNeverOverstates(uint256 amt, uint256 held) public {
        _mint(alice, USDC, 20_000e6);
        usdc.setFrozen(address(mod), true);
        vm.prank(governor);
        mod.reportLoss(0, type(uint256).max);
        usdc.setFrozen(address(mod), false);
        held = bound(held, 1_000e18, 9_000e18);
        // Exits first (they pay from what the leg owns), then the cap the binding constraint.
        vm.mockCallRevert(address(hub), abi.encodeWithSignature("restore(uint256)"), "later"); // keep the loss standing
        _redeem(alice, USDC, held);
        vm.clearMockedCalls();
        vm.prank(governor);
        mod.lowerCaps(1, 30_000e18, type(uint128).max);
        uint256 room = mod.maxMint(USDS);
        amt = bound(amt, 1e18, room);
        (uint256 out,) = mod.quoteMint(USDS, amt);
        if (out > room) amt = amt * room / out;
        vm.prank(bob);
        mod.mint(USDS, amt, 0, bob);
    }

    /// quoteRedeem == redeem when the vault pays what it says (the P1 trim included), on a fee-free leg holding nothing
    /// of its own (where the trim bites).
    function testFuzz_quoteRedeemIsRedeem(uint256 a, uint256 m) public {
        _mint(alice, USDS, bound(m, 1_000e18, 30_000e18));
        try mod.rebalance(USDS) {} catch {}
        uint256 max = mod.maxRedeem(USDS);
        uint256 have = usd.balanceOf(alice);
        a = bound(a, 1, max < have ? max : have);
        (uint256 q,) = mod.quoteRedeem(USDS, a);
        if (q == 0) return;
        assertEq(_redeem(alice, USDS, a), q);
    }

    // ------------------------------------------------------------------ applyPending inside a module call

    function test_applyPendingRefusedInsideAModuleCall() public {
        ReenterAdapter ra = new ReenterAdapter(USDS, address(mod));
        _govern(abi.encode(SET_YIELD | 1, address(ra), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(2_000)));
        _mint(alice, USDS, 30_000e18);
        mod.rebalance(USDS);
        _propose(abi.encode(SET_CAPS | 1, uint128(1), uint128(1)));
        _pass(48 hours);
        ra.arm(SET_CAPS | 1);
        _redeem(alice, USDS, 20_000e18); // pulls from the adapter, which tries to apply the matured change mid-exit
        assertTrue(ra.tried() && ra.refused(), "applied only outside the module's own calls");
        Gov.exec(address(mod), SET_CAPS | 1); // and still applies afterwards
        assertEq(mod.leg(1).cap, 1);
    }
}
