// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Backstop} from "../../src/backstop/Backstop.sol";
import {BackstopBase, BUSD} from "./Backstop.t.sol";

/// @dev A collateral token with an issuer blocklist and pause (cbBTC / WBTC have these).
contract BlockToken is ERC20 {
    mapping(address => bool) public blocked;
    bool public paused;

    constructor() ERC20("cbBTC", "cbBTC") {}

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }

    function setBlocked(address a, bool b) external {
        blocked[a] = b;
    }

    function setPaused(bool p) external {
        paused = p;
    }

    function _update(address from, address to, uint256 v) internal override {
        require(!paused, "paused");
        require(!blocked[from] && !blocked[to], "blocked");
        super._update(from, to, v);
    }
}

/// @dev The Liquidator harness with a BlockToken as collateral.
contract BlockLiq {
    function liquidate(Backstop bs, bytes32 ilk, BUSD usd, BlockToken coll, uint256 repaid, uint256 seized) external {
        bs.openBid(ilk);
        usd.burn(address(bs), repaid);
        coll.mint(address(bs), seized);
        bs.closeBid(ilk, repaid);
    }
}

/// Regression tests for the 2026-11 internal review's backstop findings. Each test is the review's PoC with its
/// assertion turned around: it failed before the fix and passes on it.
contract BackstopPanelTest is BackstopBase {
    address carol = makeAddr("carol");

    function setUp() public override {
        super.setUp();
        usd.mint(carol, 1_000_000e18);
        vm.startPrank(carol);
        usd.approve(address(blue), type(uint256).max);
        usd.approve(address(edgeS), type(uint256).max);
        vm.stopPrank();
    }

    function _valueOf(Backstop b, address u) internal view returns (uint256) {
        return Math.mulDiv(b.vested(), b.balanceOf(u), b.totalSupply());
    }

    // ------------------------------------------------------------------ no standing instant exit
    // (Day 1: the H2 recapitalisation and M2 first-loss cases ran on the edge sleeve's bad-debt cover; they left with it.)

    /// The reviewer's F1: a request matured 30 days ago used to be a standing instant exit. It now expires after the
    /// 2-day claim window and must be re-queued (7 more days).
    function test_M2_maturedRequestExpires() public {
        _join(edgeS, alice, 10_000e18);
        uint256 sa = edgeS.balanceOf(alice);
        vm.prank(alice);
        edgeS.requestWithdraw(sa);
        skip(30 days);
        vm.prank(alice);
        vm.expectRevert(bytes4(keccak256("Expired()")));
        edgeS.withdraw(alice);
        vm.prank(alice);
        edgeS.requestWithdraw(0); // re-queue as it stands
        skip(7 days);
        vm.prank(alice);
        (uint256 out,) = edgeS.withdraw(alice);
        assertApproxEqAbs(out, 10_000e18, 1e6);
    }

    // ------------------------------------------------------------------ a token that cannot be sent

    function _cbSleeve() internal returns (Backstop b, BlockToken cb) {
        cb = new BlockToken();
        b = new Backstop(IERC20(address(usd)), ledger, oracle, "b", "b");
        BlockLiq bl = new BlockLiq();
        b.wire(address(bl), address(this));
        b.addIlk(ETH, address(weth));
        b.addIlk("CBBTC", address(cb));
        b.seal();
        oracle.set(address(cb), 100_000e28, 100_100e28); // per 1e18 raw (8 decimals)
        vm.prank(alice);
        usd.approve(address(b), type(uint256).max);
        vm.prank(bob);
        usd.approve(address(b), type(uint256).max);
        _join(b, alice, 100_000e18);
        _join(b, bob, 100_000e18);
        bl.liquidate(b, "CBBTC", usd, cb, 10_000e18, 0.11e8); // the sleeve buys 0.11 cbBTC
    }

    /// The reviewer's F3: the sleeve is blocklisted by cbBTC's issuer. Alice's exit used to revert, imdUSD included.
    function test_M3_blockedTokenNeverBlocksTheRest() public {
        (Backstop b, BlockToken cb) = _cbSleeve();
        uint256 sa = b.balanceOf(alice);
        vm.prank(alice);
        b.requestWithdraw(sa);
        skip(7 days);
        cb.setBlocked(address(b), true);
        vm.prank(alice);
        (uint256 out, uint256[] memory collOut) = b.withdraw(alice);
        assertApproxEqAbs(out, 95_000e18, 1e18, "imdUSD part paid");
        assertApproxEqAbs(collOut[1], 0.055e8, 1); // DEAD's offset shares keep a unit
        assertEq(cb.balanceOf(alice), 0);
        assertApproxEqAbs(b.unsent(alice, address(cb)), 0.055e8, 1, "credited"); // DEAD's offset shares keep a unit
        vm.prank(alice);
        vm.expectRevert(bytes("blocked"));
        b.claim(address(cb), alice); // still blocked: the claim waits
        cb.setBlocked(address(b), false);
        vm.prank(alice);
        b.claim(address(cb), alice);
        assertApproxEqAbs(cb.balanceOf(alice), 0.055e8, 1); // DEAD's offset shares keep a unit
        assertEq(b.unsent(alice, address(cb)), 0);
        // bob's pro rata share is untouched by alice's unsent credit
        (, uint256[] memory bOut) = _exit(b, bob);
        assertApproxEqAbs(bOut[1], 0.055e8, 1); // DEAD's offset shares keep a unit
    }

    /// A paused token and a blocklisted receiver behave the same.
    function test_M3_pausedTokenAndBlockedReceiver() public {
        (Backstop b, BlockToken cb) = _cbSleeve();
        uint256 sa = b.balanceOf(alice);
        vm.prank(alice);
        b.requestWithdraw(sa);
        skip(7 days);
        cb.setBlocked(alice, true);
        vm.prank(alice);
        (uint256 out,) = b.withdraw(alice);
        assertGt(out, 94_000e18);
        assertApproxEqAbs(b.unsent(alice, address(cb)), 0.055e8, 1); // DEAD's offset shares keep a unit
        vm.prank(alice);
        b.claim(address(cb), carol); // to an address the issuer does not block
        assertApproxEqAbs(cb.balanceOf(carol), 0.055e8, 1); // DEAD's offset shares keep a unit
    }

    // ------------------------------------------------------------------ unpriced held collateral

    /// Retiring through Parameters' timelock is test_M4_retiredTokenUnblocksConversions in PanelRecheck.t.sol.

    /// Unpriced dust (under 10 imdUSD at its last good price) never stops conversions, with no governance at all.
    function test_M4_unpricedDustDoesNotStopConversions() public {
        _join(blue, alice, 10_000e18);
        _bid(blue, ETH, weth, 2e18, 0.0011e18); // the sleeve holds 0.0011 WETH (~2.2 imdUSD)
        oracle.setBad(address(weth), true);
        _join(blue, carol, 500_000e18);
        assertGt(blue.balanceOf(carol), 0);
        assertEq(blue.staged(), 0);
    }
}
