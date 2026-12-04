// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {FixedBase} from "../utils/FixedBase.sol";
import {FixedLoans} from "../../src/spokes/FixedLoans.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";

/// A review before wave 6.
/// Property: what fixed loans can lose is bounded by their hub cap: a loss the pooled reserve pays stays in the row's used
/// as `covered` (room falls, `open` is not refused: the cap is the brake), and shows in `lossOf` and `rows(i).covered` for
/// the keeper and the Safe's affirm. It comes back only by a repayment into the reserve (the Safe sells the Treasury's
/// unsold shares and calls `repayReserve`) or the Safe's RELEASE_COVERED (48 h). Was: proof-r1-4 test_A (three closes
/// lost 3x the cap, each one giving the whole cap back at once, nothing visible).
contract AuditW6FixedCoveredTest is FixedBase {
    function _fast() internal {
        FixedLoans.Limits memory x = _limits();
        (x.dailyLimit, x.surgeLimit) = (100_000e18, 100_000e18);
        _govApply(abi.encode(uint8(3), x));
        _pass(1 days);
        _affirm();
    }

    function test_lossIsBoundedByTheCapEvenWithAReserve() public {
        _fast();
        faucet.mint(address(faucet), 40_000e18);
        faucet.pay(40_000e18); // a reserve another row built
        _affirm();
        uint256 id = _open(alice, 9_960e18);
        assertEq(fl.openRoom(), 0, "the cap is full");
        _toForfeit(id);
        fl.forfeit(id);
        _pass(72 hours);
        uint256 debt = fl.loan(id).debt;
        vm.prank(stranger);
        fl.close(id); // nobody bought: the whole debt is reported, the reserve pays it
        MinterHub.Spoke memory s = _row();
        assertEq(s.bad, 0, "the reserve paid it");
        assertGt(s.covered, debt * 99 / 100, "and it stays counted against the row");
        assertGe(hub.usedOf(1), s.covered, "inside used");
        (uint256 owed,) = hub.lossOf(address(fl));
        assertEq(owed, s.covered, "visible to the keeper and the Safe's affirm");
        _affirm();
        assertLt(fl.openRoom(), 100e18, "no room came back: the cap bounds the loss");
        vm.expectRevert(bytes4(keccak256("OverCap()")));
        this.openAs(9_000e18);
        // The Safe sells the unsold shares the Treasury got and repays the reserve (anyone may): room is back.
        uint256 c = s.covered;
        faucet.mint(governor, c);
        vm.startPrank(governor);
        usd.approve(address(hub), c);
        hub.repayReserve(1, c);
        vm.stopPrank();
        assertGt(fl.openRoom(), 9_000e18, "repaid: lendable again");
        _assertBooks();
    }

    function openAs(uint256 amt) external {
        _open(alice, amt);
    }
}
