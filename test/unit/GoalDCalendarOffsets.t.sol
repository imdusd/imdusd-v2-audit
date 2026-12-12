// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

// Goal audit GLP-5 regression, the item's proof: FAILS before the fix (applied late, the same SET_OFFSETS kept the wrong
// entry for good), passes after: SET_OFFSETS carries `kept` (keptOffsets() at propose); applied after a stored future entry's
// day has come it reverts BadOffset, so whenever it applies it gives the same table.
import {Test} from "forge-std/Test.sol";
import {MarketCalendar2} from "src/stocks/MarketCalendar2.sol";
import {RobinhoodConfig} from "script/DeployConfig.sol";
import {Gov} from "../utils/Gov.sol";

contract GovLiveCal is Test {
 address governor = makeAddr("safe");
 MarketCalendar2 cal;
 uint256 T; // 2026-10-19, a Monday (EDT)

 function setUp() public {
  (uint32[] memory closed, uint32[] memory early) = RobinhoodConfig.nyse2026to2028();
  cal = new MarketCalendar2(Gov.tl(governor), closed, early);
  T = cal.daysFromCivil(2026, 10, 19);
  vm.warp(T * 1 days + 14 hours);
 }

 function _offsets(uint256 day, uint256 west) internal {
  uint64[] memory e = new uint64[](1);
  e[0] = uint64(day << 32 | west);
  uint256 kept = cal.keptOffsets();
  vm.prank(governor);
  Gov.tlOf(address(cal)).queue(address(cal), abi.encode(uint8(2), kept, e));
 }

 // F6: what a matured SET_OFFSETS does depends on the UTC day it is applied: the entries it was written to replace
 // become permanent at their fromDay. Property: applied at any moment of its window, a proposal gives the same table.
 function testFuzz_F6_offsetsApplyDate(uint256 late) public {
  late = bound(late, 0, 7 days);
  _offsets(T + 5, 5 hours); // a wrong entry: EST from Saturday, a week before DST ends
  vm.warp(vm.getBlockTimestamp() + 48 hours);
  Gov.exec(address(cal));
  _offsets(T + 12, 0); // the correction, proposed at once: "the future part of the table is: computed rule from T+12"
  vm.warp(vm.getBlockTimestamp() + 48 hours); // day T+4, 14:00 UTC
  uint256 snap = vm.snapshotState();
  Gov.exec(address(cal));
  uint256 atEta = cal.offsetOf(T + 7);
  assertEq(atEta, 4 hours);
  vm.revertToState(snap);
  vm.warp(vm.getBlockTimestamp() + late);
  if (vm.getBlockTimestamp() / 1 days >= T + 5) {
   // the wrong entry's day has come: the table the proposal was written against is gone, so the apply is refused
   vm.expectRevert(abi.encodeWithSelector(MarketCalendar2.BadOffset.selector, uint256(0)));
   Gov.exec(address(cal));
   assertEq(cal.offsetOf(T + 7), 5 hours, "nothing applied; the Safe re-proposes knowingly");
   return;
  }
  Gov.exec(address(cal));
  assertEq(cal.offsetOf(T + 7), atEta, "P1: the same proposal, applied later, leaves the wrong offset in force for good");
 }

 // testFuzz_H3_applyNeverMovesToday: a passing holds test, omitted here for size
}
