// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {BackstopBase} from "./Backstop.t.sol";

/// An internal review: tests written for the survivors of the core mutation list (test/fixtures/core/mutants.py)
/// on the blue / edge sleeve (src/backstop/Backstop.sol).
contract AuditS12BackstopMutantsTest is BackstopBase {
    /// PROPERTY (the stream): an exit pays its share of VESTED imdUSD only. A premium that arrived a day before the exit has
    /// vested a seventh; the other six sevenths stay for the holders who remain (no sandwich of an arrival).
    function test_withdrawPaysOnlyWhatHasVested() public {
        _join(edgeS, alice, 10_000e18);
        uint256 sh = edgeS.balanceOf(alice);
        vm.prank(alice);
        edgeS.requestWithdraw(sh);
        skip(6 days);
        usd.mint(address(edgeS), 700e18); // the Ledger mints the edge premium here: streams over 7 days
        edgeS.sync();
        skip(1 days);
        vm.prank(alice);
        (uint256 out,) = edgeS.withdraw(alice);
        assertApproxEqAbs(out, 10_100e18, 1e18, "the deposit and one seventh of the premium");
    }

    /// PROPERTY (H2): once the share price falls under 1 / MAX_RATE per wei (after repeated wipes), a matured deposit WAITS
    /// unconverted (never minting shares at a price nothing can carry, never reverting); its owner can still cancel it.
    function test_conversionWaitsUnderTheMinimumSharePrice() public {
        uint256 maxRate = blue.MAX_RATE();
        for (uint256 i; i < 20 && blue.totalSupply() / _value() < maxRate; ++i) {
            _join(blue, alice, 1_000e18);
            oracle.set(address(weth), 2000e18, 2000e18);
            uint256 room = blue.bidRoom(ETH);
            _bid(blue, ETH, weth, room, room / 2000 + 1); // the sleeve spends all but the floor on collateral
            oracle.set(address(weth), 1, 1); // which is then worth (almost) nothing: a wipe
        }
        assertGe(blue.totalSupply() / _value(), maxRate, "the share price is under 1 / MAX_RATE");
        uint256 day = block.timestamp / 1 days;
        uint256 shares0 = blue.balanceOf(bob);
        _deposit(blue, bob, 1_000e18);
        skip(2 days);
        blue.realize(bob); // never reverts
        (,,, bool converted) = blue.buckets(day);
        assertFalse(converted, "the bucket waits");
        assertEq(blue.balanceOf(bob), shares0, "no shares at that price");
        vm.prank(bob);
        blue.cancelDeposit(1_000e18); // still the owner's to take back
    }

    function _value() internal view returns (uint256) {
        (uint256 v,) = blue.nav();
        return v + 1;
    }
}
