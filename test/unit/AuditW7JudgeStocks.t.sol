// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StockOracleBase} from "../utils/StockOracleBase.sol";
import {Gov} from "../utils/Gov.sol";

/// WAVE 7, panel 4 (stock oracle + calendar), judge job 94f14292-18e2-4c65-8397-abb29b502d09.
/// L5  instant acts: after closeDay(D) no call by a non-governor makes D a trading day.
/// (M2, L4 and L6 were rules of the median-close oracle that design S deleted, design S: their tests went with them.)
contract AuditW7JudgeStocksTest is StockOracleBase {
    function setUp() public {
        _deploy();
    }

    // ---------------------------------------------------------------- L5

    function test_L5_closeDayIsNotUndoneByAStrangersApply() public {
        uint256 tue = cal.daysFromCivil(2026, 12, 1);
        uint32 fri = uint32(tue + 3);
        vm.warp(tue * 1 days + 12 hours);
        uint32[] memory list = new uint32[](1);
        list[0] = fri;
        vm.prank(governor);
        Gov.tlOf(address(cal)).queue(address(cal), abi.encode(uint8(1), uint8(2), list)); // SET_DAYS EARLY_CLOSE Friday
        vm.warp((tue + 1) * 1 days + 12 hours);
        Gov.clear(address(cal));
        vm.prank(governor);
        cal.closeDay(fri);
        vm.warp((tue + 2) * 1 days + 12 hours + 1);
        Gov.asGov(address(cal)); try Gov.tlOf(address(cal)).execute(Gov.idOf(address(cal))) {} catch {}
        (uint8 kind,,,) = cal.session(uint256(fri) * 1 days + 15 hours);
        assertEq(kind, 0, "the Safe's instant closeDay was undone by a stranger's applyPending");
    }

    /// L5: an unrelated pending proposal (another day, or SET_OFFSETS) is kept.
    function test_L5_unrelatedProposalIsKept() public {
        uint256 tue = cal.daysFromCivil(2026, 12, 1);
        vm.warp(tue * 1 days + 12 hours);
        uint32[] memory list = new uint32[](1);
        list[0] = uint32(tue + 7);
        vm.prank(governor);
        Gov.tlOf(address(cal)).queue(address(cal), abi.encode(uint8(1), uint8(2), list));
        vm.prank(governor);
        cal.closeDay(uint32(tue + 3));
        assertGt(Gov.eta(address(cal)), 0, "an unrelated proposal was dropped");
    }
}
