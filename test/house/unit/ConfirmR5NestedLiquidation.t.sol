// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {HouseRig} from "../utils/HouseRig.sol";
import {MockERC20} from "../utils/Mocks.sol";
import {IMinterHub} from "../../../src/hub/IMinterHub.sol";

interface ILiq {
    function liquidate(uint256 id) external returns (uint256, uint256, uint256);
}

/// An sIMD stand-in whose transfer to the house Treasury (the sleeve's in-kind leg) liquidates one more sIMD position, once.
/// Storage: MockERC20's, plus one flag in a high slot (etched over the rig's sIMD).
contract LiqHookToken is MockERC20 {
    address immutable treasuryA;
    address immutable liqA;
    uint256 immutable idA;

    constructor(address t, address l, uint256 id) MockERC20("sIMD", 18) {
        (treasuryA, liqA, idA) = (t, l, id);
    }

    function transfer(address to, uint256 v) public override returns (bool) {
        bool ok = super.transfer(to, v);
        if (to == treasuryA) {
            bytes32 s = keccak256("r5.fired");
            uint256 f;
            assembly { f := sload(s) }
            if (f == 0) {
                assembly { sstore(s, 1) }
                ILiq(liqA).liquidate(idA);
            }
        }
        return ok;
    }
}

/// a review before wave 6. PROPERTY P5 / C10: an sIMD loss takes the sleeve's imdUSD, then (inside reportLoss) its collateral
/// in kind, THEN the Treasury's imdUSD, whoever moves first. Before the fix a liquidation of the SAME edge type nested inside the
/// sleeve's in-kind leg (a hooked collateral transfer) booked new bad debt that the outer report's Treasury paid ahead of the
/// sleeve and _report cleared to the hub. Fixed: no bad debt is booked while reporting() is set (liquidatePosition and
/// writeOff revert InReport). Here the hook's nested liquidation reverts, so its transfer fails and that token's in-kind part
/// is skipped (a token that cannot be sent stays: the hub carries it, as for any refusing token); the position is NOT
/// liquidated inside the report and is liquidated normally afterwards, its loss taking the sleeve first.
contract ConfirmR5NestedLiquidationTest is HouseRig {
    uint256 internal icSaved;

    function _icOf() internal view returns (uint256) {
        return icSaved;
    }

    function setUp() public {
        _setUpHouse();
    }

    function _scenario(bool nested) internal returns (uint256 inKind, uint256 spent, uint256 hubAdded, uint256 sleeveSimd) {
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
        uint256 ic = _open(dave, SIMD, 1_000e18, 2_000e18, 0.05e18);
        icSaved = ic;
        _skip(7 days);
        simdFeed.set(1.5e18);
        _fund(eve, 10_000e18);
        // ib's loss booked, its report swallowed (hub down): the state anyone's later reportLoss runs on.
        vm.mockCallRevert(address(hub), abi.encodeWithSelector(IMinterHub.reportLoss.selector), "down");
        vm.prank(eve);
        liquidator.liquidate(ib);
        if (!nested) {
            vm.prank(eve);
            liquidator.liquidate(ic); // control: ic's loss booked before the report too
        }
        vm.clearMockedCalls();
        assertGt(ledger.totalBadDebt(), 0, "booked, not reported");
        if (nested) {
            LiqHookToken h = new LiqHookToken(tr, address(liquidator), ic);
            vm.etch(address(simd), address(h).code);
            _fund(address(simd), 10_000e18);
            vm.startPrank(address(simd));
            usd.approve(address(ledger), type(uint256).max);
            usd.approve(address(liquidator), type(uint256).max);
            vm.stopPrank();
        }
        uint256 t0 = simd.balanceOf(tr);
        uint256 u0 = usd.balanceOf(tr);
        (uint256 b0, uint256 c0) = hub.lossOf(address(ledger));
        vm.prank(eve);
        ledger.reportLoss(SIMD);
        assertEq(ledger.totalBadDebt(), 0, "all reported");
        assertEq(ledger.ilkOf(ic), SIMD);
        inKind = simd.balanceOf(tr) - t0;
        spent = u0 - usd.balanceOf(tr);
        (uint256 b1, uint256 c1) = hub.lossOf(address(ledger));
        hubAdded = (b1 + c1) - (b0 + c0);
        sleeveSimd = simd.balanceOf(address(edge));
    }

    function test_noBadDebtIsBookedInsideAReport() public {
        _scenario(true);
        // the nested liquidation did not happen inside the report: the position is still open and liquidates now
        assertEq(ledger.totalBadDebt(), 0);
        vm.prank(dave);
        liquidator.liquidate(_icOf());
        assertEq(ledger.totalBadDebt(), 0, "its own loss reported in its own liquidation");
    }
}
