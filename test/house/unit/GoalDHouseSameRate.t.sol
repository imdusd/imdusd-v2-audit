// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

// Goal audit CLP-1, the house twin of test_CLP1_operatorSameRateKeepsNoPremium: an operator holding SET_RATE alone
// cannot keep a charged change's top-up premium alive with same-rate calls (FAILS before the fix).
import {HouseRig} from "test/house/utils/HouseRig.sol";
import {PositionNFT} from "src/house/PositionNFT.sol";

contract GoalDHouseSameRateTest is HouseRig {
    function setUp() public {
        _setUpHouse();
    }

    function test_CLP1_houseOperatorSameRateKeepsNoPremium() public {
        address op = makeAddr("op");
        uint256 id = _open(alice, ETH, 100e18, 10_000e18, 0.30e18);
        _skip(1 days);
        vm.prank(alice);
        ledger.setRate(id, 0.02e18, 0, 0); // charged at 30%
        PositionNFT nft = PositionNFT(address(ledger.nft()));
        vm.prank(alice);
        nft.approveOperator(id, op, 4); // SET_RATE only
        for (uint256 i; i < 3; ++i) {
            _skip(6 days);
            vm.prank(op);
            ledger.setRate(id, 0.02e18, 0, 0); // same rate: no premium, and now no clock restart
        }
        ledger.accrue(ETH);
        uint256 fee = ledger.upfrontFeeFor(ETH, 1_000e18, 0.02e18);
        uint256 before = ledger.debtOf(id);
        _adjust(alice, id, 0, int256(1_000e18));
        assertEq(ledger.debtOf(id) - before - 1_000e18 - fee, 0, "P4: premium only inside the charged change's cooldown");
    }
}
