// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LiquidatorCommon} from "../../src/common/LiquidatorCommon.sol";
import {LedgerCommon} from "../../src/common/LedgerCommon.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {System} from "../utils/System.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {LedgerBase} from "../../src/LedgerBase.sol";
import {Liquidator} from "../../src/Liquidator.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";

/// An internal review: tests written for the survivors of the core mutation list (test/fixtures/core/mutants.py):
/// each states the property the surviving mutant broke and fails on it.
contract AuditS12CoreMutantsTest is System {
    bytes32 constant ETH = "ETH";
    MockERC20 weth;
    MockFeed median;
    MockFeed spot;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");

    function setUp() public {
        vm.warp(1_800_000_000);
        weth = new MockERC20("WETH", 18);
        median = new MockFeed(2000e18);
        spot = new MockFeed(2000e18);
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        _addIlk(ETH, address(weth), median, spot, address(0), address(0), true, _risk(1.4e18, 10_000_000e18));
        params.seal();
        address[3] memory us = [alice, bob, carol];
        for (uint256 i; i < 3; ++i) {
            weth.mint(us[i], 10_000e18);
            vm.startPrank(us[i]);
            weth.approve(address(ledger), type(uint256).max);
            usd.approve(address(redeemer), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _open(address u, uint256 coll, uint256 debt, uint64 rate) internal returns (uint256 id) {
        (uint256 p, uint256 n) = sorted.findInsertPosition(ETH, rate);
        vm.prank(u);
        id = ledger.open(ETH, 0, Adjust(int256(coll), int256(debt), rate, p, n, false, type(uint256).max, address(0)));
    }

    function _price(uint256 v) internal {
        median.set(v);
        spot.set(v);
    }

    /// PROPERTY: a withdrawal of more collateral than the position holds is refused by name (InsufficientCollateral), not by
    /// an arithmetic panic deeper down.
    function test_withdrawPastTheCollateralIsRefusedByName() public {
        uint256 id = _open(alice, 10e18, 0, 0.02e18);
        vm.prank(alice);
        vm.expectRevert(LedgerCommon.InsufficientCollateral.selector);
        ledger.adjust(id, Adjust(-11e18, 0, 0, 0, 0, false, type(uint256).max, address(0)));
    }

    /// PROPERTY (F3, `unbacked()`): the Treasury's imdUSD offsets this Ledger's own bad debt in the brake. Bad debt the
    /// Treasury could burn now does not stop new debt; the same bad debt with an empty Treasury does.
    function test_brakeCountsTheTreasurysImdUSDAgainstBadDebt() public {
        _open(bob, 1_000e18, 1_000_000e18, 0.02e18); // supply for the brake's base and the Treasury's gift
        uint256 id = _open(alice, 100e18, 140_000e18, 0.02e18);
        _price(1_000e18); // worth 100,000 against 140,000+: bad debt past the 1% brake
        vm.prank(carol);
        liquidator.bark(id);
        vm.prank(bob);
        liquidator.bite(id); // bob pays what the collateral covers; the rest is bad debt (the Treasury holds no imdUSD yet)
        uint256 bad = ledger.totalBadDebt();
        assertGt(bad, usd.totalSupply() / 100, "bad debt past the brake");
        _price(2_000e18);
        vm.prank(bob);
        usd.transfer(address(treasury), bad); // the Treasury now holds what would cover it
        assertEq(ledger.unbacked() - IHubU(usd.hub()).unbacked(), 0, "nothing unbacked by this Ledger");
        _open(carol, 10e18, 1_000e18, 0.02e18); // new debt goes through
        vm.prank(address(treasury));
        usd.transfer(bob, bad);
        vm.expectPartialRevert(LedgerCommon.Braked.selector); // the same bad debt, nothing to cover it
        this.openAs(carol, 10e18, 1_000e18);
    }

    /// PROPERTY (health): the debt side of the health check rounds UP: a position whose collateral is worth one wei less than
    /// debt x mat (unrounded) is unhealthy.
    function test_healthRoundsTheDebtSideUp() public {
        uint256 id = _open(alice, 1e18, 1_000e18, 0.02e18);
        uint256 debt = ledger.debtOf(id);
        uint256 need = debt * 1.4e18;
        assertTrue(need % 1e18 != 0, "the case needs debt x mat with a fraction of a wei");
        _price(need / 1e18); // 1 WETH worth floor(debt x mat): under it by a fraction of a wei
        (bool ok, bool priced) = ledger.healthy(id);
        assertTrue(priced);
        assertFalse(ok, "under debt x mat by a fraction: unhealthy");
        _price(need / 1e18 + 1);
        (ok,) = ledger.healthy(id);
        assertTrue(ok, "at the rounded-up figure: healthy");
    }

    /// PROPERTY (redemption dust rule): a redemption never leaves a position with a debt under the type's dust; it takes less
    /// instead (debt - dust), so the position stays repayable and liquidatable.
    function test_redemptionNeverLeavesDust() public {
        uint256 id = _open(alice, 10e18, 1_000e18, 0.02e18);
        _open(bob, 100e18, 5_000e18, 0.2e18); // the redeemer's imdUSD; a higher rate, redeemed after alice
        uint256 debt = ledger.debtOf(id);
        uint256 dust = params.storedRisk(ETH).dust;
        vm.prank(bob);
        redeemer.redeem(ETH, debt - dust / 2, 0.05e18, 1, 0); // would leave dust / 2
        assertEq(ledger.debtOf(id), dust, "left exactly the dust, never under it");
    }

    /// PROPERTY (bad-debt liquidation): a liquidation that books bad debt pays the Treasury no cut: the cut would be collateral
    /// the Treasury takes while the hole it covers grows.
    function test_badDebtLiquidationPaysTheTreasuryNoCut() public {
        _open(bob, 1_000e18, 1_000_000e18, 0.02e18);
        uint256 id = _open(alice, 100e18, 140_000e18, 0.02e18);
        _price(1_000e18);
        vm.prank(carol);
        liquidator.bark(id);
        uint256 t0 = weth.balanceOf(address(treasury));
        vm.prank(bob);
        (,, uint256 bad) = liquidator.bite(id);
        assertGt(bad, 0, "bad debt booked");
        assertEq(weth.balanceOf(address(treasury)), t0, "no collateral cut to the Treasury");
        assertEq(ledger.owedToTreasury(params.config(ETH).join), 0, "nor held for it");
    }

    /// PROPERTY (marks): a live mark is the marker's until it expires: a second bark is refused (AlreadyMarked), so nobody
    /// takes the marker's chip by marking again.
    function test_aLiveMarkCannotBeTaken() public {
        _open(bob, 1_000e18, 1_000_000e18, 0.02e18);
        uint256 id = _open(alice, 100e18, 140_000e18, 0.02e18);
        _price(1_500e18);
        vm.prank(carol);
        liquidator.bark(id);
        vm.prank(bob);
        vm.expectRevert(LiquidatorCommon.AlreadyMarked.selector);
        liquidator.bark(id);
        (, address marker) = liquidator.marks(id);
        assertEq(marker, carol, "the first marker keeps the mark");
    }

    /// PROPERTY (caller's bounds, goal audit GLP-3): `bite(id, minPaid, maxRepaid)` reverts PaidTooLow when the collateral the
    /// payer leg would receive is under the caller's floor, and RepaidTooHigh when it would repay more than the caller's cap
    /// (a front-run partial, a governed change or a price move cannot hand the caller less, or charge it more, than it accepted).
    function test_minPaidIsTheCallersFloor() public {
        _open(bob, 1_000e18, 1_000_000e18, 0.02e18);
        uint256 id = _open(alice, 100e18, 140_000e18, 0.02e18);
        _price(1_350e18);
        vm.prank(carol);
        liquidator.bark(id);
        uint256 snap = vm.snapshotState();
        vm.prank(bob);
        vm.expectPartialRevert(LiquidatorCommon.PaidTooLow.selector);
        liquidator.bite(id, 100e18 + 1, type(uint256).max); // more than the whole collateral
        vm.revertToState(snap);
        vm.prank(bob);
        vm.expectPartialRevert(LiquidatorCommon.RepaidTooHigh.selector);
        liquidator.bite(id, 0, 1); // one wei of imdUSD
        vm.prank(bob);
        (uint256 repaid,,, uint256 paid) = liquidator.bite(id, 1, 140_001e18);
        assertGt(paid, 0);
        assertGt(repaid, 0);
    }

    /// PROPERTY (the marker's chip): the chip of the penalty goes to whoever MARKED the position, not to whoever bites it.
    function test_theChipGoesToTheMarkerNotTheBiter() public {
        _open(bob, 1_000e18, 1_000_000e18, 0.02e18);
        uint256 id = _open(alice, 100e18, 140_000e18, 0.02e18);
        _price(1_600e18); // unhealthy (under 1.4), the collateral still covers the debt and the 10% penalty
        vm.prank(carol);
        liquidator.bark(id);
        uint256 c0 = weth.balanceOf(carol);
        vm.prank(bob);
        liquidator.bite(id);
        assertGt(weth.balanceOf(carol), c0, "the marker received the chip");
    }

    /// PROPERTY (marks): `clear` drops a mark only on a position that is healthy again; on one still unhealthy it reverts
    /// (StillUnhealthy), so nobody can wipe the marker's mark and its chip.
    function test_clearRefusesAnUnhealthyMark() public {
        _open(bob, 1_000e18, 1_000_000e18, 0.02e18);
        uint256 id = _open(alice, 100e18, 140_000e18, 0.02e18);
        _price(1_500e18);
        vm.prank(carol);
        liquidator.bark(id);
        vm.prank(bob);
        vm.expectRevert(LiquidatorCommon.StillUnhealthy.selector);
        liquidator.clear(id);
        (, address marker) = liquidator.marks(id);
        assertEq(marker, carol, "the mark stands");
    }

    function openAs(address u, uint256 coll, uint256 debt) external {
        (uint256 p, uint256 n) = sorted.findInsertPosition(ETH, 0.02e18);
        vm.prank(u);
        ledger.open(ETH, 1, Adjust(int256(coll), int256(debt), 0.02e18, p, n, false, type(uint256).max, address(0)));
    }
}

interface IHubU {
    function unbacked() external view returns (uint256);
}
