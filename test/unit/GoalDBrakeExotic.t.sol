// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
// Goal audit brake-exotic-margin-F1 regression: the item's proof; the fuzz FAILS before the fix (a borrow's own fee
// minted to the Treasury lifted the brake it was stopped by), passes after: the brake is checked before the fee mints.

import {LedgerCommon} from "src/common/LedgerCommon.sol";
import {stdStorage, StdStorage} from "forge-std/Test.sol";
import {HubBase} from "test/utils/HubBase.sol";
import {LedgerBase} from "src/LedgerBase.sol";
import {Adjust} from "src/interfaces/IPositions.sol";
import {Gov} from "../utils/Gov.sol";

contract BrakeExoticTest is HubBase {
    using stdStorage for StdStorage;

    uint256 constant MARGIN = 10_000e18;

    function setUp() public {
        _setUpHub();
        _borrow(alice, 100e18, 100_000e18);
        uint8 k = params.SET_EXOTIC_MARGIN();
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, MARGIN));
        _pass(48 hours + 1);
        Gov.exec(address(params), k);
        house.mint(address(house), 50_000e18);
        mod.mint(address(mod), 50_000e18);
        mod.mint(stranger, 20_000e18);
        _pass(3 hours);
    }

    // ---- the brake reading, exactly as P1 writes it
    function _reading(uint256 m) internal view returns (uint256 u) {
        uint256 bad = ledger.totalBadDebt();
        uint256 t = usd.balanceOf(ledger.treasury());
        u = bad > t ? bad - t : 0;
        uint256 h = hub.unbacked();
        uint256 e = hub.exoticUnbacked();
        uint256 me = m < e ? m : e;
        u += h > me ? h - me : 0;
    }

    function _allowed() internal view returns (uint256) {
        return usd.feeBase() * params.unbackedBrake() / 1e18;
    }

    function _open(address who, uint256 coll, uint256 debt) internal returns (bool ok) {
        (uint256 p, uint256 n) = sorted.findInsertPosition(ETH, 0.05e18);
        vm.prank(who);
        try ledger.open(ETH, uint256(keccak256(abi.encode(who, debt, gasleft()))), Adjust(int256(coll), int256(debt), 0.05e18, p, n, false, type(uint256).max, address(0))) {
            ok = true;
        } catch (bytes memory err) {
            assertEq(bytes4(err), LedgerCommon.Braked.selector, "only the brake refuses");
        }
    }

    // ================= F1: a borrow's own upfront fee, minted to the Treasury BEFORE _checkBrake, lifts the brake it is judged by
    function testFuzz_F1_feeMintedBeforeBrakeLiftsIt(uint256 over) public {
        ledger.accrue(ETH);
        uint256 debt = 120_000e18;
        uint256 fee = ledger.upfrontFeeFor(ETH, debt, 0.05e18); // all to the Treasury here (no savings split)
        uint256 small = ledger.upfrontFeeFor(ETH, 1_000e18, 0.05e18);
        over = bound(over, small + 1, fee - 1); // past what the small borrow's fee could cover, under the big one's
        uint256 t = usd.balanceOf(ledger.treasury());
        stdstore.target(address(ledger)).sig("totalBadDebt()").checked_write(t + _allowed() + over);
        uint256 before = _reading(params.exoticMargin());
        assertGt(before, _allowed(), "P1 premise: braked before the borrow");
        assertFalse(_open(carol, 1e18, 1_000e18), "a small borrow is braked");
        assertFalse(_open(bob, 200e18, debt), "P1: new core debt while braked");
    }

    // control: an excess the fee cannot cover still brakes the same borrow
    function test_F1_control_excessPastFeeBrakes() public {
        ledger.accrue(ETH);
        uint256 debt = 120_000e18;
        uint256 fee = ledger.upfrontFeeFor(ETH, debt, 0.05e18);
        uint256 t = usd.balanceOf(ledger.treasury());
        stdstore.target(address(ledger)).sig("totalBadDebt()").checked_write(t + _allowed() + fee + 1e18);
        assertFalse(_open(bob, 200e18, debt), "braked");
    }

}
