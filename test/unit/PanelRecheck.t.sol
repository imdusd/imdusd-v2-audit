// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {BackstopCommon} from "../../src/common/BackstopCommon.sol";
import {ParametersCommon} from "../../src/common/ParametersCommon.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {LiqBase} from "./panel/LiqBase.sol";
import {Backstop} from "../../src/backstop/Backstop.sol";
import {ParametersBase} from "../../src/ParametersBase.sol";
import {Governed} from "../../src/Governed.sol";
import {IFeed} from "../../src/interfaces/IFeed.sol";
import {Pricer} from "../../src/Pricer.sol";
import {MockFeed} from "../utils/Mocks.sol";
import {console2} from "forge-std/console2.sol";
import {PositionNFT} from "../../src/PositionNFT.sol";
import {Gov} from "../utils/Gov.sol";
import {Timelock} from "../../src/gov/Timelock.sol";

/// @notice Re-check regressions that need the real Ledger, Liquidator, Treasury, Pricer and sleeves together.
contract RecheckWipeTest is LiqBase {

    // ---------------------------------------------------------------- Backstop.retire through Parameters

    function _retire(address token, bool on) private {
        uint8 k = params.RETIRE_SLEEVE_TOKEN();
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, token, on));
        vm.expectPartialRevert(Timelock.TooEarly.selector);
        Gov.exec(address(params), k);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.execNotBy(makeAddr("anyone"), address(params), k);
    }

    /// The reviewer's F4 on the deployed wiring: the sleeve holds WETH from a bid and the type's feed dies. Conversions wait
    /// until the Safe retires the token through Parameters' 48h timelock, the only way there is; holders still take it in kind.
    function test_M4_retiredTokenUnblocksConversions() public {
        _fund(bob, blue, 50_000e18, true);
        _open(alice, ETH, 10e18, 14_000e18, 0.05e18);
        _fund(carol, blue, 5_000e18, false);
        ethMedian.set(1500e18);
        ethSpot.set(1500e18);
        liquidator.liquidate(_pidOf(ETH, alice));
        uint256 held = blue.coll(address(weth));
        assertGt(held, 0, "the sleeve bought");

        ethMedian.set(0); // the feed dies
        vm.warp(vm.getBlockTimestamp() + 2 days);
        blue.realize(carol);
        assertEq(blue.balanceOf(carol), 0, "fails closed while not retired");

        vm.expectRevert(BackstopCommon.Unauthorized.selector);
        blue.retire(address(weth), true); // nobody calls it directly
        vm.prank(governor);
        vm.expectRevert(BackstopCommon.Unauthorized.selector);
        blue.retire(address(weth), true);

        _retire(address(weth), true);
        assertTrue(blue.retired(address(weth)));
        blue.realize(carol);
        assertGt(blue.balanceOf(carol), 0, "converts");
        assertEq(blue.staged(), 0);

        uint256 share = Math.mulDiv(held, blue.balanceOf(bob), blue.totalSupply());
        uint256 sb = blue.balanceOf(bob);
        vm.prank(bob);
        blue.requestWithdraw(sb);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        uint256 w0 = weth.balanceOf(bob);
        vm.prank(bob);
        blue.withdraw(bob);
        assertEq(weth.balanceOf(bob) - w0, share, "bob takes his WETH share in kind");

        _retire(address(weth), false);
        assertFalse(blue.retired(address(weth)), "the same kind undoes it");
    }

    function test_retiredFlagStaysWhileUnpriced() public {
        _heldWeth();
        _open(dave, ETH, 100e18, 10_000e18, 0.05e18);
        ethMedian.set(0);
        _retire(address(weth), true);
        vm.prank(dave);
        blue.deposit(10_000e18, dave);
        assertTrue(blue.retired(address(weth)), "no good price: it stays");
    }

    function test_retireValidation() public {
        uint8 k = params.RETIRE_SLEEVE_TOKEN();
        vm.startPrank(governor);
        vm.expectRevert(ParametersCommon.BadConfig.selector);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, makeAddr("notHeld"), true)); // a token the sleeve does not hold
        vm.stopPrank();
        vm.expectRevert(Governed.NotGovernor.selector);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, address(weth), true));
        _retire(address(simd), true);
        assertTrue(blue.retired(address(simd)));
        assertFalse(blue.retired(address(weth)));
    }

    /// Second re-check: a retire is refused while the token has a price, at apply.
    function test_R2_retireRefusedWhilePriced() public {
        uint8 k = params.RETIRE_SLEEVE_TOKEN();
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, address(weth), true));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        _refresh(); // the feed came back
        vm.expectRevert(BackstopCommon.StillPriced.selector);
        Gov.exec(address(params), k);
        assertFalse(blue.retired(address(weth)));
    }

    function _heldWeth() private returns (uint256 held) {
        _fund(bob, blue, 50_000e18, true);
        _open(alice, ETH, 10e18, 14_000e18, 0.05e18);
        ethMedian.set(1500e18);
        ethSpot.set(1500e18);
        liquidator.liquidate(_pidOf(ETH, alice));
        held = blue.coll(address(weth));
        assertGt(held, 0);
    }

    /// Second re-check's PoC turned round. A retire from an outage used to stick: any later stale read priced conversions with
    /// the token at 0, dave's 10,000 turned 13,133 at bob's cost. The first conversion step that sees a good price clears
    /// the flag, so the same stale read now makes the bucket wait.
    function test_R2_stickyRetireClearedByAGoodPrice() public {
        _heldWeth();
        _retire(address(weth), true); // retired during an outage (the feed is stale after the timelock's warp)
        _refresh(); // the feed has come back
        _fund(dave, blue, 10_000e18, false); // this deposit's own step sees the good price
        assertFalse(blue.retired(address(weth)), "cleared");
        vm.warp(vm.getBlockTimestamp() + 2 days);
        ethMedian.setStale(true); // one stale read
        blue.realize(dave);
        assertEq(blue.balanceOf(dave), 0, "waits, as for a token never retired");
    }

    /// The feed recovers and goes stale again with no sleeve transaction in the gap, so no step
    /// ever saw the good price. Its legs have updated since the retire, so it is not valued at 0.
    function test_retireOvertakenByAnUpdateNobodyTransactedIn() public {
        _heldWeth();
        _fund(dave, blue, 10_000e18, false);
        ethMedian.setStale(true);
        _retire(address(weth), true);
        assertTrue(blue.retired(address(weth)));
        vm.warp(vm.getBlockTimestamp() + 1);
        ethMedian.set(ethMedian.value()); // the feed comes back; nobody calls the sleeve
        ethMedian.setStale(true); // and it goes stale again
        vm.warp(vm.getBlockTimestamp() + 2 days);
        (, bool ok) = blue.nav();
        assertFalse(ok, "fails closed, not valued at 0");
        blue.realize(dave);
        assertEq(blue.balanceOf(dave), 0, "waits, as for a token never retired");
        assertFalse(blue.retired(address(weth)), "the flag is cleared by the step");
    }

    /// `bidRoomNow` is what the next bid's room reads: a bucket `_convert` would leave waiting is not in it.
    function test_bidRoomNowLeavesOutABucketThatWouldWait() public {
        _heldWeth();
        _fund(dave, blue, 10_000e18, false);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        _refresh();
        uint256 fresh = blue.bidRoomNow(ETH);
        assertGt(fresh, blue.bidRoom(ETH), "matured and able to convert: it counts");
        ethMedian.setStale(true);
        assertEq(blue.bidRoomNow(ETH), blue.bidRoom(ETH), "the held token is unpriced: the bucket waits");
    }

    /// A batch may carry it (the Safe's usual shape) and locks it like any other kind.
    function test_retireInABatch() public {
        uint8 k = params.RETIRE_SLEEVE_TOKEN();
        bytes[] memory items = new bytes[](1);
        items[0] = abi.encode(k, address(weth), true);
        uint8 b = params.BATCH();
        vm.startPrank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(b, items));
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(params), b);
        assertTrue(blue.retired(address(weth)));
    }
}

/// @notice What a SET_RATE operator can and cannot do with the rate cooldown.
contract RecheckOperatorRateTest is LiqBase {
    /// Accepted: SET_RATE is the owner's own grant. An operator's change, even of 1 wei or none, restarts the cooldown,
    /// and the owner's next change then pays the premium. Stated here so the behaviour is on record.
    function test_M13_setRateGrantCanRestartTheCooldown() public {
        _open(alice, ETH, 100e18, 10_000e18, 0.05e18);
        uint256 id = _pidOf(ETH, alice);
        vm.warp(vm.getBlockTimestamp() + 8 days);
        _refresh();
        PositionNFT nft = ledger.nft();
        vm.prank(alice);
        nft.approveOperator(id, dave, 4); // SET_RATE only
        (uint256 p, uint256 n) = sorted.findInsertPosition(ETH, 0.05e18 + 1);
        vm.prank(dave);
        ledger.setRate(id, 0.05e18 + 1, p, n);
        uint256 d0 = ledger.debtOf(id);
        (p, n) = sorted.findInsertPosition(ETH, 0.06e18);
        vm.prank(alice);
        ledger.setRate(id, 0.06e18, p, n);
        assertGt(ledger.debtOf(id), d0, "the owner pays the premium");
    }

    function test_M13_operatorRealChangeOutsideCooldownStillWorks() public {
        _open(alice, ETH, 100e18, 10_000e18, 0.05e18);
        uint256 id = _pidOf(ETH, alice);
        vm.warp(vm.getBlockTimestamp() + 8 days);
        _refresh();
        PositionNFT nft = ledger.nft();
        vm.prank(alice);
        nft.approveOperator(id, dave, 4);
        (uint256 p, uint256 n) = sorted.findInsertPosition(ETH, 0.06e18);
        uint256 d0 = ledger.debtOf(id);
        vm.prank(dave);
        ledger.setRate(id, 0.06e18, p, n);
        assertEq(ledger.position(id).rate, 0.06e18);
        assertEq(ledger.debtOf(id), d0);
    }

    function test_M13_ownerSameRateStillAllowed() public {
        _open(alice, ETH, 100e18, 10_000e18, 0.05e18);
        uint256 id = _pidOf(ETH, alice);
        vm.prank(alice);
        ledger.setRate(id, 0.05e18, 0, 0);
        assertEq(ledger.position(id).rate, 0.05e18);
    }
}
