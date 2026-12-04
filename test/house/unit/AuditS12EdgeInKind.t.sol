// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Vm} from "forge-std/Vm.sol";
import {HouseRig} from "../utils/HouseRig.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {ParametersBase} from "../../../src/house/ParametersBase.sol";
import {Backstop} from "../../../src/house/backstop/Backstop.sol";
import {ILedgerCover, IBackstopOracle} from "../../../src/house/backstop/IBackstop.sol";
import {PricerOracle} from "../../../src/house/backstop/PricerOracle.sol";
import {IFeed} from "../../../src/house/interfaces/IFeed.sol";

/// An internal review: tests written for the survivors of the house Backstop mutation list
/// (test/fixtures/house-backstop/mutants.py): the edge sleeve's in-kind first loss (Backstop.coverBadDebt, inside
/// Ledger.reportLoss) on a sleeve that holds TWO collateral tokens (the house rig's edge holds one).
/// PROPERTY (wave-6 D1, wave-7 L5): the sleeve pays the rest of a first loss in kind worth AT LEAST that rest at
/// the oracle's low (rounded up for the protocol), and no more: once the rest is paid, no further token leaves.
contract AuditS12EdgeInKindTest is HouseRig {
    function setUp() public {
        vm.warp(1_800_000_000);
        weth = new MockERC20("WETH", 18);
        simd = new MockERC20("sIMD", 18);
        ethFeed = new MockFeed(2000e18);
        simdFeed = new MockFeed(5e18);
        ethFeed.setMaxAge(3650 days);
        simdFeed.setMaxAge(3650 days);
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        _addIlk(ETH, address(weth), ethFeed, ethFeed, IFeed(address(0)), address(0), address(0), false, _risk(1.4e18, 100_000_000e18));
        ParametersBase.Risk memory ir = _risk(1.7e18, 100_000_000e18);
        ir.chop = 0.2e18;
        _addIlk(SIMD, address(simd), simdFeed, simdFeed, IFeed(address(0)), address(0), address(0), false, ir);
        oracle = new PricerOracle(pricer, address(params));
        oracle.setIlk(address(simd), SIMD);
        oracle.setIlk(address(weth), ETH);
        oracle.seal();
        edge = new Backstop(IERC20(address(usd)), ILedgerCover(address(ledger)), IBackstopOracle(address(oracle)), true, "edge", "eBACK");
        edge.wire(address(liquidator), address(params), address(0));
        edge.addIlk(SIMD, address(simd), 50_000_000e18, type(uint128).max, 0); // tokens[0]: sIMD pays first
        edge.addIlk(ETH, address(weth), 50_000_000e18, type(uint128).max, 0); // tokens[1]: WETH
        edge.seal();
        params.setGenesisBackstops(address(0), address(edge), 0.2e18);
        params.setGenesisEdgeIlk(SIMD);
        params.setGenesisEdgeIlk(ETH);
        params.seal();
        address[6] memory us = [alice, bob, carol, dave, eve, stranger];
        for (uint256 i; i < us.length; ++i) {
            weth.mint(us[i], 1_000_000e18);
            simd.mint(us[i], 100_000_000e18);
            vm.startPrank(us[i]);
            weth.approve(address(ledger), type(uint256).max);
            simd.approve(address(ledger), type(uint256).max);
            usd.approve(address(edge), type(uint256).max);
            vm.stopPrank();
        }
    }

    /// The sleeve buys sIMD and WETH by its standing bids, then a sIMD loss past its cash: the in-kind leg pays from sIMD,
    /// worth at least the rest at the low; WETH stays (sIMD alone covers it).
    function test_inKindCoversTheRestAtTheLowAndStopsOncePaid() public {
        _fund(carol, 8_000e18);
        vm.prank(carol);
        edge.deposit(8_000e18, carol);
        _skip(3 days);
        edge.realize(carol);
        // standing bids: sIMD (alice) and WETH (dave)
        uint256 ia = _open(alice, SIMD, 2_000e18, 4_400e18, 0.05e18);
        uint256 id_ = _open(dave, ETH, 2e18, 2_600e18, 0.05e18);
        simdFeed.set(3.5e18);
        ethFeed.set(1_700e18);
        _fund(stranger, 20_000e18);
        _fund(eve, 20_000e18);
        vm.prank(stranger);
        liquidator.liquidate(ia);
        vm.prank(stranger);
        liquidator.liquidate(id_);
        uint256 heldS = simd.balanceOf(address(edge));
        uint256 heldW = weth.balanceOf(address(edge));
        assertGt(heldS, 0, "the sleeve holds sIMD");
        assertGt(heldW, 0, "and WETH");

        // a sIMD loss past the sleeve's cash, at a low that does not divide the rest (1.7 per share)
        simdFeed.set(5e18);
        uint256 ib = _open(bob, SIMD, 3_000e18, 7_000e18, 0.05e18);
        simdFeed.set(1.7e18);
        ethFeed.set(1_700e18);
        (uint256 low,, bool ok) = oracle.priceOf(address(simd));
        assertTrue(ok);
        address tr = ledger.treasury();
        uint256 s0 = simd.balanceOf(tr);
        uint256 w0 = weth.balanceOf(tr);
        vm.recordLogs();
        vm.prank(eve);
        (,, uint256 bad) = liquidator.liquidate(ib);
        uint256 inKind = simd.balanceOf(tr) - s0;
        // the rest the in-kind leg pays for: the type's bad debt after the sleeve's imdUSD cover (BadDebtCovered), under the
        // hub outstanding (a large house here)
        uint256 covered;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 k; k < logs.length; ++k) {
            if (logs[k].emitter == address(edge) && logs[k].topics[0] == keccak256("BadDebtCovered(bytes32,uint256)")) {
                covered += abi.decode(logs[k].data, (uint256));
            }
        }
        uint256 rest = bad - covered;
        assertGt(inKind, 0, "paid in kind");
        assertLt(inKind, heldS, "sIMD alone covers it");
        assertEq(inKind, Math.mulDiv(rest, 1e18, low, Math.Rounding.Ceil), "the rest at the low, rounded up for the protocol");
        assertGe(Math.mulDiv(inKind, low, 1e18), rest, "worth at least the rest at the low");
        assertEq(weth.balanceOf(tr), w0, "no WETH once the rest is paid");
        assertEq(weth.balanceOf(address(edge)), heldW, "the WETH stays with the sleeve");
    }
}
