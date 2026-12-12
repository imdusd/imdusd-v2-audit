// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StableBase, StableViews} from "../utils/StableKit.sol";
import {StableModule} from "../../src/peg/StableModule.sol";
import {IYieldAdapter} from "../../src/peg/IStableModule.sol";
import {TransientReentrancyGuard} from "../../src/TransientReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {ERC4626Adapter} from "../../src/peg/ERC4626Adapter.sol";
import {Gov} from "../utils/Gov.sol";

using StableViews for StableModule;

/// An adapter with its own books (as a vault with a callback between paying out and burning shares): withdraw pays `to`,
/// then tries to re-enter the module, then lowers its books (wave-6 stable J4).
contract HookAdapter is IYieldAdapter {
    address public immutable asset;
    address public immutable module;
    uint256 public books;
    bool public reentered;

    constructor(address asset_, address module_) {
        (asset, module) = (asset_, module_);
    }

    function assets() external view returns (uint256) {
        return books;
    }

    function liquid() external view returns (uint256) {
        return books;
    }

    function deposit(uint256 amount) external {
        books += amount;
    }

    function withdraw(uint256 amount, address to) external {
        IERC20(asset).transfer(to, amount);
        try StableModule(module).rebalance(asset) {
            reentered = true;
        } catch {}
        books -= amount;
    }
}

/// An adapter whose views burn all the gas they get once armed (wave-6 stable J7).
contract GasBombAdapter is IYieldAdapter {
    address public immutable asset;
    address public immutable module;
    uint256 public books;
    bool public armed;

    constructor(address asset_, address module_) {
        (asset, module) = (asset_, module_);
    }

    function arm() external {
        armed = true;
    }

    function assets() external view returns (uint256) {
        if (armed) {
            uint256 x;
            while (true) {
                x++;
            }
        }
        return books;
    }

    function liquid() external view returns (uint256) {
        return books;
    }

    function deposit(uint256 amount) external {
        books += amount;
    }

    function withdraw(uint256 amount, address to) external {
        books -= amount;
        IERC20(asset).transfer(to, amount);
    }
}

/// Wave-6 swarm audit, panel 2 (stable module), judge findings J0-J8 (job 21f26e7b). Every test here FAILS before the wave-6 fixes.
contract AuditW6JudgeStableTest is StableBase {
    address USDC;
    address USDS;

    function setUp() public {
        _setUpStable();
        (USDC, USDS) = (address(usdc), address(usds));
    }

    function _leg(uint256 i) internal view returns (StableModule.Leg memory) {
        return mod.leg(i);
    }

    function _list(address a) internal {
        _govern(abi.encode(SET_YIELD | 1, a, uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(2_000)));
    }

    // ------------------------------------------------------------------ J0 (medium)

    /// History: J0 (C1, P7): a vault refusal met by an exit halted the leg, and an exit that then reverted for its size or
    /// price undid that halt; the fix made such an exit return 0 with nothing moved so the halt stood.
    /// THE STRUCTURE PASS: there is no halt to keep. PROPERTY now: an exit the vault will not serve reverts WHOLE, in every
    /// shape (past idle; sized from maxRedeem; with a minOut it would miss), and nothing is written: the leg is not marked,
    /// what is queued is untouched, and an exit idle can serve is still served. CONVERTED from
    /// test_J0_aRefusalMetByAnExitHaltsTheLegForGood, test_J0_maxRedeemExitMakesTheHaltStick,
    /// test_J0_slippedExitAfterARefusalKeepsTheHalt.
    function test_J0_anExitTheVaultRefusesRevertsWholeInEveryShape() public {
        _mint(alice, USDS, 40_000e18);
        mod.rebalance(USDS); // idle 10,000, vault 30,000
        _propose(abi.encode(REOPEN | 1)); // something queued, to see it untouched
        vault.setStuck(true); // withdraw reverts while maxWithdraw / previewRedeem still answer
        bytes32 leg0 = keccak256(abi.encode(_leg(1)));
        uint256 bal = usd.balanceOf(alice);
        uint256[3] memory amounts = [uint256(20_000e18), mod.maxRedeem(USDS), 12_000e18];
        uint256[3] memory minOuts = [uint256(0), 0, 12_000e18];
        for (uint256 i; i < 3; ++i) {
            vm.prank(alice);
            vm.expectRevert(bytes("stuck"));
            mod.redeem(USDS, amounts[i], minOuts[i], alice);
        }
        assertEq(usd.balanceOf(alice), bal, "nothing moved");
        assertEq(keccak256(abi.encode(_leg(1))), leg0, "a refused exit wrote to the leg");
        assertFalse(_leg(1).halted);
        assertEq(Gov.countOf(address(mod)), 1, "what is queued is untouched");
        // An exit idle can serve is still served (P10: a stuck vault never blocks the idle buffer).
        assertGt(_redeem(alice, USDS, 5_000e18), 4_900e18);
        // and one inside idle with a minOut it misses is the caller's own Slippage, as ever
        vm.prank(alice);
        vm.expectRevert();
        mod.redeem(USDS, 1_000e18, 1_000e18, alice);
    }

    // ------------------------------------------------------------------ J1 (medium)

    /// PROPERTY (P1, the 80% bound): rebalance never deposits into a vault that reads short (the leg's R < minted).
    function test_J1_rebalanceNeverFeedsAVaultThatReadsShort() public {
        _mint(alice, USDS, 48_000e18);
        mod.rebalance(USDS); // idle 12,000, vault 36,000
        vault.setUnits(1, 2); // the vault now reports half (wrong units)
        assertFalse(_leg(1).halted);
        uint256 idle0 = usds.balanceOf(address(mod));
        vm.prank(stranger);
        try mod.rebalance(USDS) {} catch {}
        assertEq(usds.balanceOf(address(mod)), idle0, "P1: a module call moved idle into a vault that reads short");
    }

    /// The closed variant: a real vault loss, reported by the Safe (the structure pass: `poke` reports no loss from a vault's
    /// read; the leg closes with the Safe's report); a stranger's rebalance adds nothing to that vault.
    function test_J1_rebalanceNeverFeedsTheVaultOfAHaltedLeg() public {
        _mint(alice, USDS, 48_000e18);
        mod.rebalance(USDS); // idle 12,000, vault 36,000
        vault.lose(IERC20(USDS).balanceOf(address(vault)) / 2); // a real loss: every share is worth half
        mod.poke(USDS);
        assertFalse(_leg(1).halted, "poke writes nothing from the vault's read");
        vm.prank(governor);
        mod.reportLoss(1, 18_000e18); // the Safe reports it: the leg closes (minted now about equals the reserve)
        assertTrue(_leg(1).halted);
        usds.mint(address(mod), 1e18); // a little owned value (a fee), so the vault's rounding on a deposit opens no shortfall
        uint256 idle0 = usds.balanceOf(address(mod));
        vm.prank(stranger);
        try mod.rebalance(USDS) {} catch {}
        assertEq(usds.balanceOf(address(mod)), idle0, "P5: a halted leg serves idle; nothing more goes into the vault that lost");
    }

    // ------------------------------------------------------------------ J2

    /// PROPERTY (P2): minted_i <= cap_i after every call, poke's restore included (another leg's loss restored from this
    /// leg's owned value stops at this leg's cap; lowerCaps is the Safe's instant stop on it).
    function test_J2_pokeRestoreNeverLiftsMintedOverTheCap() public {
        _mint(alice, USDC, 50_000e6); // leg 0 (A)
        _mint(alice, USDS, 20_000e18); // leg 1 (B)
        uint128 m1 = _leg(1).minted;
        vm.prank(governor);
        mod.lowerCaps(1, m1, type(uint128).max); // B at its cap
        usds.mint(address(mod), 10e18); // owned value on B (a toll sweep, a donation)
        vm.prank(governor);
        mod.reportLoss(0, 20e18); // a loss on A
        vm.prank(stranger);
        mod.poke(USDS);
        assertLe(_leg(1).minted, _leg(1).cap, "P2: O_B <= cap_B");
    }

    /// J2 below the cap: the restore takes the leg exactly to its cap, no further.
    function test_J2_pokeRestoreStopsAtTheCapRoom() public {
        _mint(alice, USDC, 50_000e6);
        _mint(alice, USDS, 20_000e18);
        uint128 m1 = _leg(1).minted;
        vm.prank(governor);
        mod.lowerCaps(1, m1 + 5e18, type(uint128).max); // 5 of room
        usds.mint(address(mod), 10e18); // 10 owned
        vm.prank(governor);
        mod.reportLoss(0, 20e18);
        vm.prank(stranger);
        mod.poke(USDS);
        assertEq(_leg(1).minted, m1 + 5e18, "restored up to the cap room, no further");
    }

    // ------------------------------------------------------------------ J3

    /// PROPERTY: harvest either recognises the elapsed allowance or leaves the clock where it was; a short-gassed call (the
    /// vault read runs out of gas and is caught) never advances harvestedAt with nothing recognised.
    function test_J3_shortGasHarvestNeverResetsTheClock() public {
        _mint(alice, USDS, 40_000e18);
        mod.rebalance(USDS);
        vault.accrue(1_000_300e18); // ~1% on every share
        _pass(1 days);
        uint40 at0 = _leg(1).harvestedAt;
        uint128 b0 = _leg(1).booked;
        for (uint256 g = 22_000; g < 80_000; g += 40) {
            uint256 snap = vm.snapshotState();
            vm.prank(stranger);
            (bool ok,) = address(mod).call{gas: g}(abi.encodeCall(StableModule.harvest, (USDS)));
            if (ok) {
                bool recognised = _leg(1).booked > b0;
                assertTrue(recognised || _leg(1).harvestedAt == at0, "a short-gassed harvest advanced harvestedAt and recognised nothing");
            }
            vm.revertToState(snap);
        }
        assertGt(mod.harvest(USDS), 0, "a full-gas harvest recognises the day's allowance");
    }

    // ------------------------------------------------------------------ J4

    /// History: J4 (C1 reentry): the old vault, called by SET_YIELD's apply to empty it, re-entered the module.
    /// THE STRUCTURE PASS: SET_YIELD never calls the old vault, so there is nothing to re-enter from; the vault is brought home
    /// by anyone's `rebalance` (a guarded call: the hook's re-entry is refused there). CONVERTED from
    /// test_J4_noReentryWhileSetYieldEmptiesTheOldVault.
    function test_J4_setYieldNeverCallsTheOldVault_andRebalanceIsGuarded() public {
        HookAdapter h = new HookAdapter(USDS, address(mod));
        _list(address(h));
        _mint(alice, USDS, 40_000e18);
        mod.rebalance(USDS); // 30,000 into h
        assertEq(h.books(), 30_000e18);
        vm.prank(governor);
        mod.lowerYield(1, 0);
        _propose(abi.encode(SET_YIELD | 1, address(0), uint16(0), uint16(2_500), uint128(10_000e18), uint16(0)));
        _pass(48 hours);
        uint256 s = vm.snapshotState();
        Gov.execNotBy(stranger, address(mod), SET_YIELD | 1); // the drop, with the vault still full
        assertEq(h.books(), 30_000e18, "the drop called the old vault");
        assertFalse(h.reentered());
        assertEq(usds.balanceOf(address(mod)), 10_000e18);
        vm.revertToState(s);
        mod.rebalance(USDS); // the honest order: anyone brings it home first
        assertFalse(h.reentered(), "re-entered rebalance inside the vault's withdraw");
        assertEq(usds.balanceOf(address(mod)), 40_000e18, "the whole vault came back to idle");
        assertEq(h.books(), 0);
        Gov.exec(address(mod), SET_YIELD | 1);
        assertEq(_leg(1).adapter, address(0));
    }

    // ------------------------------------------------------------------ J5

    /// PROPERTY (P5, P6): a stable mints again only once the row owes nothing: a relisting over a dead leg starts halted
    /// (REOPEN, whose apply needs the row to owe nothing, opens it).
    function test_J5_relistedStableWaitsForTheRowToBeWhole() public {
        _mint(alice, USDC, 20_000e6);
        vm.prank(governor);
        mod.reportLoss(0, type(uint256).max); // leg 0 halted, minted 0, the row owes
        _govern(abi.encode(ADD_LEG, _legUsdc()));
        assertEq(mod.legIndex(USDC), 3);
        (uint256 owed,) = hub.lossOf(address(mod));
        assertGt(owed, 0);
        vm.prank(bob);
        try mod.mint(USDC, 1_000e6, 0, bob) {} catch {}
        assertEq(_leg(2).minted, 0, "P6: a stable's minting reopened while the row owes");
        assertTrue(_leg(2).halted, "the relisted leg starts halted");
        _propose(abi.encode(REOPEN | 2));
        _pass(48 hours);
        vm.expectRevert(StableModule.Impaired.selector);
        Gov.exec(address(mod), REOPEN | 2); // still owed: refused
    }

    // ------------------------------------------------------------------ J6

    /// PROPERTY (C7): after a relisting, no index mixes the two legs: every 48 h kind on the replaced index is refused, at
    /// propose and at apply.
    function test_J6_aReplacedIndexIsNotGovernable() public {
        _mint(alice, USDC, 20_000e6);
        vm.prank(governor);
        mod.reportLoss(0, type(uint256).max);
        _propose(abi.encode(SET_CAPS | 0, uint128(1), uint128(1))); // proposed while leg 0 is still the live leg
        _govern(abi.encode(ADD_LEG, _legUsdc()));
        vm.expectRevert(StableModule.UnknownKind.selector);
        Gov.exec(address(mod), SET_CAPS | 0);
        vm.prank(governor);
        vm.expectRevert(StableModule.UnknownKind.selector);
        Gov.tlOf(address(mod)).queue(address(mod), abi.encode(SET_YIELD | 0, address(0), uint16(0), uint16(2_500), uint128(10_000e18), uint16(0)));
    }

    /// The reviewer's chain: SET_YIELD on the dead index listing the live leg's adapter (then, before the structure pass,
    /// abandonVault(dead) to open recover() on the live vault). The first step is refused, so the live vault is untouched.
    function test_J6_deadIndexCannotListTheLiveAdapter() public {
        _mint(alice, USDS, 40_000e18);
        mod.rebalance(USDS);
        _dropVault(1); // the structure pass: the leg leaves its vault by SET_YIELD to no adapter (was abandonVault)
        vm.prank(governor);
        mod.reportLoss(1, type(uint256).max);
        ERC4626Adapter a2 = new ERC4626Adapter(address(mod), IERC4626(address(vault)));
        _govern(abi.encode(ADD_LEG, _legUsds(address(a2))));
        vm.prank(governor);
        vm.expectRevert(StableModule.UnknownKind.selector);
        Gov.tlOf(address(mod)).queue(address(mod), abi.encode(SET_YIELD | 1, address(a2), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(2_000)));
    }

    // ------------------------------------------------------------------ J7

    /// PROPERTY (C1, P5: the leg serves idle): a vault view that burns its gas costs an exit at most the fixed stipend, so
    /// an exit against idle fits in 1.5M gas (it needed about 8M: 64x its gas).
    function test_J7_aGasBurningViewDoesNotPriceExitsOutOfABlock() public {
        GasBombAdapter g = new GasBombAdapter(USDS, address(mod));
        _list(address(g));
        _mint(alice, USDS, 40_000e18);
        mod.rebalance(USDS);
        g.arm();
        vm.prank(alice);
        (bool ok,) = address(mod).call{gas: 1_500_000}(abi.encodeCall(StableModule.redeem, (USDS, 100e18, 0, alice)));
        assertTrue(ok, "an exit against idle fits in 1.5M gas while the vault's view burns gas");
    }

    // ------------------------------------------------------------------ J8 (info)

    /// PROPERTY (C2): only an UNREADABLE round ends the history the reopen delay reads; a round read with an answer <= 0 is
    /// out of band.
    function test_J8_aZeroRoundInsideTheDelayHoldsMinting() public {
        usdsFeed.push(1e8);
        _pass(4 hours);
        usdsFeed.push(0); // read, answered 0
        _pass(1 hours);
        usdsFeed.push(1e8);
        assertFalse(mod.mintOpen(USDS), "a round answering 0 inside the delay reads as the end of the history");
        _pass(6 hours);
        usdsFeed.push(1e8);
        assertTrue(mod.mintOpen(USDS), "past the delay it opens");
    }

    function test_J8_control_halfPegRoundHolds() public {
        usdsFeed.push(1e8);
        _pass(4 hours);
        usdsFeed.push(0.5e8);
        _pass(1 hours);
        usdsFeed.push(1e8);
        assertFalse(mod.mintOpen(USDS));
    }
}
