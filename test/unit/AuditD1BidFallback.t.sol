// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LiquidatorCommon} from "../../src/common/LiquidatorCommon.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {System} from "../utils/System.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {FreezableStable} from "../utils/StableKit.sol";
import {Backstop} from "../../src/backstop/Backstop.sol";
import {ILedgerCover, IBackstopOracle} from "../../src/backstop/IBackstop.sol";
import {PricerOracle} from "../../src/backstop/PricerOracle.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {_pid} from "../utils/Pid.sol";
import {Liquidator} from "../../src/Liquidator.sol";

/// Found by an internal review
/// PROPERTY: a liquidation the standing bid cannot settle, for ANY reason inside the bid (a collateral token that refuses
/// the sleeve, a sleeve that refuses to open or close), falls back to the caller path in the same call; and no caller can
/// push a liquidation the sleeve can settle onto the caller path: under every gas limit it is the sleeve's, or it reverts.
/// (M1, legs apart: no forced bid, is pinned by test/unit/panel/PanelLiquidation.t.sol and unchanged: the gate is before the try.)
contract AuditD1BidFallbackTest is System {
    bytes32 constant BTC = "CBBTC";
    FreezableStable cbbtc;
    MockFeed btcFeed;
    PricerOracle oracle;
    Backstop blue;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");

    function setUp() public {
        vm.warp(1_800_000_000);
        cbbtc = new FreezableStable("cbBTC", 18);
        btcFeed = new MockFeed(100_000e18);
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        _addIlk(BTC, address(cbbtc), btcFeed, btcFeed, address(0), address(0), true, _risk(1.5e18, 10_000_000e18));
        oracle = new PricerOracle(pricer, address(params));
        oracle.setIlk(address(cbbtc), BTC);
        oracle.seal();
        blue = new Backstop(IERC20(address(usd)), ILedgerCover(address(ledger)), IBackstopOracle(address(oracle)), "blue", "bB");
        blue.wire(address(liquidator), address(params));
        blue.addIlk(BTC, address(cbbtc));
        blue.seal();
        params.setGenesisBackstops(address(blue));
        params.seal();
        address[3] memory us = [alice, bob, carol];
        for (uint256 i; i < 3; ++i) {
            cbbtc.mint(us[i], 1_000e18);
            vm.startPrank(us[i]);
            cbbtc.approve(address(ledger), type(uint256).max);
            usd.approve(address(blue), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _open(address u, uint256 coll, uint256 debt) internal {
        (uint256 p, uint256 n) = sorted.findInsertPosition(BTC, 0.05e18);
        vm.prank(u);
        ledger.open(BTC, 0, Adjust(int256(coll), int256(debt), 0.05e18, p, n, false, type(uint256).max, address(0)));
    }

    function _setUpLiquidation() internal returns (uint256 id) {
        _open(bob, 10e18, 100_000e18);
        vm.prank(bob);
        blue.deposit(100_000e18, bob);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        btcFeed.set(btcFeed.value());
        blue.realize(bob);
        _open(alice, 1e18, 60_000e18);
        _open(carol, 100e18, 200_000e18);
        btcFeed.set(85_000e18); // alice under 150%
        id = _pid(BTC, alice);
    }

    function test_blocklistedSleeveFallsBackToTheCaller() public {
        uint256 id = _setUpLiquidation();
        cbbtc.setFrozen(address(blue), true); // the issuer blocklists the Backstop
        uint256 before = cbbtc.balanceOf(carol);
        vm.prank(carol);
        (uint256 repaid, uint256 seized,) = liquidator.liquidate(id);
        assertGt(repaid, 0, "liquidated in the same call, with no Safe act");
        assertGe((cbbtc.balanceOf(carol) - before) * 85_000, repaid, "on the caller path: the caller took the collateral");
        assertGt(seized, 0);
        assertEq(cbbtc.balanceOf(address(blue)), 0, "the bid was rolled back whole");
    }

    function test_sleeveStillBidsWhenItCan() public {
        uint256 id = _setUpLiquidation();
        uint256 before = cbbtc.balanceOf(carol);
        vm.prank(carol);
        liquidator.liquidate(id);
        assertGt(cbbtc.balanceOf(address(blue)), 0, "the sleeve took the collateral");
        assertLe(cbbtc.balanceOf(carol) - before, 1e16, "the caller got at most the marker's chip");
    }

    /// No gas limit turns a liquidation the sleeve can settle into a caller-path one.
    function test_noGasLimitForcesTheFallback() public {
        uint256 id = _setUpLiquidation();
        uint256 sleeveWins;
        for (uint256 gl = 200_000; gl < 3_000_000; gl += 25_000) {
            uint256 snap = vm.snapshotState();
            uint256 before = cbbtc.balanceOf(carol);
            vm.prank(carol);
            (bool ok,) = address(liquidator).call{gas: gl}(abi.encodeWithSignature("liquidate(uint256)", id));
            if (ok) {
                assertGt(cbbtc.balanceOf(address(blue)), 0, "a liquidation that went through went to the sleeve");
                assertLe(cbbtc.balanceOf(carol) - before, 1e16, "never the caller path while the sleeve could pay");
                ++sleeveWins;
            }
            vm.revertToState(snap);
        }
        assertGt(sleeveWins, 0);
    }

    function test_standingBidIsSelfOnly() public {
        vm.expectRevert(LiquidatorCommon.NotSelf.selector);
        liquidator.standingBid(1, BTC, 1e18, 1, address(blue), address(this));
    }
}
