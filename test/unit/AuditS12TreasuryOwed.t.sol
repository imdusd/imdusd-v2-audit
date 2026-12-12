// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LedgerCommon} from "../../src/common/LedgerCommon.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {System} from "../utils/System.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {FreezableStable} from "../utils/StableKit.sol";
import {Backstop} from "../../src/backstop/Backstop.sol";
import {ILedgerCover, IBackstopOracle} from "../../src/backstop/IBackstop.sol";
import {PricerOracle} from "../../src/backstop/PricerOracle.sol";
import {LedgerBase} from "../../src/LedgerBase.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {_pid} from "../utils/Pid.sol";
import {Gov} from "../utils/Gov.sol";

/// An internal review (the owed rule), the regression of the review's proof inverted.
/// PROPERTY: no liquidation or redemption of a type waits on the Treasury's standing with the collateral's issuer. A Treasury
/// share the token refuses (cut, marker fallback, redemption fee) is held in the Join as `owedToTreasury[join]` and the
/// settlement goes through; the Join always holds Σ position collateral + owed; anyone pushes the owed amount to the Treasury
/// once the token sends there again, and only the Treasury's 48 h payout sends it anywhere else.
/// On the code before the fix the three settlement tests revert `Blacklisted` (the proof passes there).
contract AuditS12TreasuryOwedTest is System {
    bytes32 constant BTC = "CBBTC";
    FreezableStable cbbtc;
    MockFeed btcFeed;
    PricerOracle oracle;
    Backstop blue;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");
    address stranger = makeAddr("stranger");
    address safeDest = makeAddr("safe destination");
    address join;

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
        join = params.config(BTC).join;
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

    function _setUp(bool sleeveFunded) internal returns (uint256 id) {
        _open(bob, 10e18, 100_000e18);
        if (sleeveFunded) {
            vm.prank(bob);
            blue.deposit(100_000e18, bob);
        }
        vm.warp(vm.getBlockTimestamp() + 2 days);
        btcFeed.set(btcFeed.value());
        if (sleeveFunded) blue.realize(bob);
        _open(alice, 1e18, 60_000e18);
        _open(carol, 100e18, 200_000e18);
        btcFeed.set(85_000e18); // alice under 150%
        id = _pid(BTC, alice);
    }

    /// The Join holds exactly the type's collateral plus what is owed to the Treasury.
    function _custodyHolds() internal view {
        (, uint128 coll,,,) = ledger.ilkState(BTC);
        assertEq(cbbtc.balanceOf(join), uint256(coll) + ledger.owedToTreasury(join), "Join = positions + owed");
    }

    function test_sleevePath_liquidatesAndHoldsTheCut() public {
        uint256 id = _setUp(true);
        cbbtc.setFrozen(address(treasury), true);
        cbbtc.setFrozen(carol, true); // the marker too: its chip falls back to the Treasury, which is refused as well
        vm.prank(carol);
        (uint256 repaid,,) = liquidator.liquidate(id);
        assertGt(repaid, 0, "liquidated");
        assertGt(ledger.owedToTreasury(join), 0, "the cut and the chip are held");
        assertEq(cbbtc.balanceOf(address(treasury)), 0);
        _custodyHolds();
    }

    function test_callerPath_liquidatesAndHoldsTheCut() public {
        uint256 id = _setUp(false);
        cbbtc.setFrozen(address(treasury), true);
        vm.prank(carol);
        (uint256 repaid,,) = liquidator.liquidate(id);
        assertGt(repaid, 0, "liquidated");
        assertGt(ledger.owedToTreasury(join), 0, "the cut is held");
        _custodyHolds();
    }

    function test_redemption_goesThroughAndHoldsTheFee() public {
        _setUp(false);
        btcFeed.set(100_000e18);
        cbbtc.setFrozen(address(treasury), true);
        vm.prank(carol);
        (uint256 r,) = redeemer.redeem(BTC, 1_000e18, 0.05e18, 10, 0);
        assertEq(r, 1_000e18, "redeemed");
        assertGt(ledger.owedToTreasury(join), 0, "the fee's collateral is held");
        _custodyHolds();
    }

    /// Anyone pushes it to the Treasury (only there, all of it) once the token sends there again; a retry while it still
    /// refuses reverts and changes nothing.
    function test_anyonePushesOwedToTheTreasuryOnly() public {
        uint256 id = _setUp(false);
        cbbtc.setFrozen(address(treasury), true);
        vm.prank(carol);
        liquidator.liquidate(id);
        uint256 owed = ledger.owedToTreasury(join);
        vm.prank(stranger);
        vm.expectRevert(FreezableStable.Blacklisted.selector);
        ledger.payOwed(join, stranger, owed);
        assertEq(ledger.owedToTreasury(join), owed);
        cbbtc.setFrozen(address(treasury), false);
        vm.prank(stranger);
        ledger.payOwed(join, stranger, 1); // `to` and `amount` are ignored for anyone but the Treasury
        assertEq(cbbtc.balanceOf(stranger), 0, "never to the caller");
        assertEq(cbbtc.balanceOf(address(treasury)), owed, "all of it to the Treasury");
        assertEq(ledger.owedToTreasury(join), 0);
        _custodyHolds();
        // nothing owed: a no-op on any address (never a call to a stranger's contract)
        vm.prank(stranger);
        ledger.payOwed(address(this), stranger, 0);
    }

    /// The Treasury's 48 h payout (the Safe's choice of destination) pays owed collateral out of the Join for a Treasury the
    /// token will not pay at all; it cannot take more than is owed; a token payout of the Treasury's own balance is unchanged.
    function test_treasuryTimelockPaysOwedWhereTheSafeChose() public {
        uint256 id = _setUp(false);
        cbbtc.setFrozen(address(treasury), true);
        vm.prank(carol);
        liquidator.liquidate(id);
        uint256 owed = ledger.owedToTreasury(join);
        // only the Treasury may name another address
        vm.prank(stranger);
        vm.expectRevert(FreezableStable.Blacklisted.selector); // read as the push to the Treasury, which still refuses
        ledger.payOwed(join, stranger, owed);
        assertEq(ledger.owedToTreasury(join), owed, "unchanged");
        vm.prank(governor);
        Gov.tlOf(address(treasury)).queue(address(treasury), abi.encode(join, safeDest, owed + 1));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vm.expectRevert(LedgerCommon.ExcessRepayment.selector);
        Gov.exec(address(treasury));
        vm.prank(governor);
        Gov.cancel(address(treasury));
        vm.prank(governor);
        Gov.tlOf(address(treasury)).queue(address(treasury), abi.encode(join, safeDest, owed));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(treasury));
        assertEq(cbbtc.balanceOf(safeDest), owed, "paid where the Safe chose");
        assertEq(ledger.owedToTreasury(join), 0);
        _custodyHolds();
        // an ordinary payout still transfers the Treasury's own tokens
        vm.prank(carol);
        usd.transfer(address(treasury), 5e18);
        vm.prank(governor);
        Gov.tlOf(address(treasury)).queue(address(treasury), abi.encode(address(usd), safeDest, 5e18));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.execNotBy(governor, address(treasury));
        assertEq(usd.balanceOf(safeDest), 5e18);
    }

    /// Unblocked, the settlement pays the Treasury at once (nothing held).
    function test_control_unblockedPaysAtOnce() public {
        uint256 id = _setUp(false);
        vm.prank(carol);
        liquidator.liquidate(id);
        assertEq(ledger.owedToTreasury(join), 0);
        assertGt(cbbtc.balanceOf(address(treasury)), 0);
        _custodyHolds();
    }
}
