// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LenderBase} from "../utils/LenderBase.sol";

/// A REVIEW BEFORE WAVE 7 (the soft line, doubt 2; the held median) (keeper + StockLiquidator). PROPERTY: our backstop never spends the float
/// above market: the keeper (lib/morpho.mjs) skips and alerts while the oracle price exceeds the feed's latest answer x the
/// market's LIF, and it calls `StockLiquidator.liquidate` with `seizedAssets` (exact) and `maxRepaid` at most the seized
/// collateral's value at the latest answer. On chain that `maxRepaid` IS the maximum price: Morpho pulls `repaid = seized x
/// price / LIF` through the liquidator's exact allowance, so a price that moved above the operator's bound before inclusion
/// reverts the liquidation and spends nothing (no new code: StockLiquidator already approves exactly `maxRepaid`).
/// Market: LLTV 62.5%, LIF 1.1268 (Morpho's formula), latest answer $40.
contract FixReview2BackstopTest is LenderBase {
    uint256 constant LIF = 1_126_760_563_380_281_690; // WAD^2 / (WAD - 0.3 x (WAD - 0.625e18)), as Morpho rounds it

    function _setUpBadPosition() internal {
        _supply(0, 100_000e18);
        _borrow(0, 100e18, 6_000e18);
    }

    /// The keeper's bound: maxRepaid = seized x latest (market value). At an oracle price up to latest x LIF the liquidation
    /// lands and pays at most market value; above it (a held price lagging a falling answer) it reverts and the float is whole.
    function testFuzz_FR2B_maxRepaidIsTheMaximumPrice(uint256 latestUsd, uint256 overBps, uint256 seized) public {
        _setUpBadPosition();
        latestUsd = bound(latestUsd, 20, 55); // under the LLTV (6,000 / 100 / 0.625 = $96): liquidatable
        overBps = bound(overBps, 0, 6_250); // the oracle above the latest answer by up to 62.5% (CRCL/MSTR any-path bound)
        seized = bound(seized, 1e18, 20e18);
        uint256 latest = latestUsd * 1e36; // per whole token, Morpho scale
        uint256 px = latest * (10_000 + overBps) / 10_000;
        oracle[0].set(px);
        uint256 maxRepaid = seized * latest / 1e36; // the seized collateral's value at the latest answer
        uint256 floatBefore = usd.balanceOf(address(liq));
        vm.prank(operator);
        try liq.liquidate(mp[0], alice, seized, 0, maxRepaid) returns (uint256 s, uint256 repaid) {
            assertEq(s, seized);
            assertLe(repaid, maxRepaid, "paid above the collateral's market value");
            assertLe(px * 1e18, latest * LIF + latest, "landed while the price was above latest x LIF");
            assertEq(floatBefore - usd.balanceOf(address(liq)), repaid);
        } catch {
            assertGt(px * 1e18 * 10_000, latest * LIF * 9_999, "refused although the price was inside latest x LIF");
            assertEq(usd.balanceOf(address(liq)), floatBefore, "a refused liquidation spent float");
            assertEq(stock[0].balanceOf(address(liq)), 0);
        }
        assertEq(usd.allowance(address(liq), address(morpho)), 0, "no allowance left behind");
    }

    /// The reviewer's case: held price $54 over a latest answer of $44 (1.227 > LIF): refused, nothing spent.
    function test_FR2B_heldHighOverTheIncentiveIsRefused() public {
        _setUpBadPosition();
        oracle[0].set(54e36);
        uint256 floatBefore = usd.balanceOf(address(liq));
        vm.prank(operator);
        vm.expectPartialRevert(bytes4(keccak256("ERC20InsufficientAllowance(address,uint256,uint256)"))); // the price bound is the exact allowance (L7)
        liq.liquidate(mp[0], alice, 10e18, 0, 10e18 * 44); // 10 tokens at $44
        assertEq(usd.balanceOf(address(liq)), floatBefore);
    }
}
