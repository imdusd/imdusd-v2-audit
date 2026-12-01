// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {HouseRig} from "../utils/HouseRig.sol";
import {MockERC20} from "../utils/Mocks.sol";

interface IReport {
    function reportLoss(bytes32 ilk) external;
}

/// An sIMD stand-in whose transfer to the house Treasury re-enters Ledger.reportLoss(ETH) (a non-edge type, no bad debt).
/// Same storage layout as MockERC20 (no new state), so it is etched over the rig's sIMD.
contract HookedToken is MockERC20 {
    address immutable ledgerA;
    address immutable treasuryA;

    constructor(address l, address t) MockERC20("sIMD", 18) {
        (ledgerA, treasuryA) = (l, t);
    }

    function transfer(address to, uint256 v) public override returns (bool) {
        bool ok = super.transfer(to, v);
        if (to == treasuryA) IReport(ledgerA).reportLoss("ETH");
        return ok;
    }
}

/// a review before wave 6: the Treasury reads `reporting()` AFTER the sleeve's in-kind transfers, and before the fix a nested
/// reportLoss (a hooked collateral token re-entering for another, non-edge type) wrote the flag to 0 on exit, so the Treasury
/// skipped its imdUSD and the hub took the rest. Fixed: reportLoss restores the value found on entry. Regression: the
/// hooked run pays exactly as the plain one. (Day 1 lists only sIMD, which has no hooks; a hooked token needs a 48 h listing.)
contract ConfirmR4FlagClearTest is HouseRig {
    function setUp() public {
        _setUpHouse();
    }

    function _scenario(bool hooked) internal returns (int256 spent, uint256 hubBad) {
        _fund(carol, 6_000e18);
        vm.prank(carol);
        edge.deposit(6_000e18, carol);
        _skip(3 days);
        edge.realize(carol);
        uint256 ia = _open(alice, SIMD, 2_000e18, 5_000e18, 0.05e18);
        simdFeed.set(4e18);
        vm.prank(dave);
        liquidator.liquidate(ia);
        address tr = ledger.treasury();
        _fund(tr, 200e18);
        uint256 ib = _open(bob, SIMD, 3_000e18, 6_000e18, 0.05e18);
        _skip(7 days);
        simdFeed.set(1.5e18);
        _fund(eve, 10_000e18);
        if (hooked) {
            HookedToken h = new HookedToken(address(ledger), tr);
            vm.etch(address(simd), address(h).code);
        }
        uint256 u0 = usd.balanceOf(tr);
        (uint256 b0,) = hub.lossOf(address(ledger));
        vm.prank(eve);
        liquidator.liquidate(ib);
        spent = int256(u0) - int256(usd.balanceOf(tr));
        (uint256 b1,) = hub.lossOf(address(ledger));
        hubBad = b1 - b0;
        assertEq(ledger.totalBadDebt(), 0, "reported");
    }

    function test_nestedReportKeepsTheOuterFlag() public {
        uint256 snap = vm.snapshotState();
        (int256 s0, uint256 h0) = _scenario(false);
        vm.revertToState(snap);
        (int256 s1, uint256 h1) = _scenario(true);
        emit log_named_decimal_int("plain:  Treasury imdUSD spent (net)", s0, 18);
        emit log_named_decimal_uint("plain:  hub loss (bad + covered) added", h0, 18);
        emit log_named_decimal_int("hooked: Treasury imdUSD spent (net)", s1, 18);
        emit log_named_decimal_uint("hooked: hub loss (bad + covered) added", h1, 18);
        assertGt(s0, 0);
        assertEq(s1, s0, "the Treasury pays its share even when a hooked transfer nests a report");
        assertEq(h1, h0, "and the hub takes no more");
    }
}
