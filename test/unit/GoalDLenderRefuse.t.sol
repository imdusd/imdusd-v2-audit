// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

// Goal audit GLP-4 regression, on the item's proof: the Safe withdrawing a matured APPROVE. FAILS before the fix
// (`refuse` does not exist; `cancel(APPROVE)` after a stranger's apply was a silent no-op and the allocator lent into the
// market), passes after: MorphoLender.refuse(id) is one Safe act that leaves the market unlendable in either order.
import {LenderBase} from "test/utils/LenderBase.sol";
import {MockERC20} from "test/utils/Mocks.sol";
import {MockStockOracle} from "test/utils/MockMorpho.sol";
import {MarketParams, Id} from "src/vendor/morpho/IMorpho.sol";

contract GovLiveLender is LenderBase {
 MarketParams p;

 function _pend() internal {
  MockERC20 s = new MockERC20("NEW", 18);
  MockStockOracle o = _mockOracle(address(s), address(usd));
  p = MarketParams(address(usd), address(s), address(o), address(irm), LLTV);
  _seed(p);
  vm.prank(governor);
  lender.propose(abi.encode(APPROVE, p, uint128(100_000e18)));
  _pass(48 hours);
 }

 function _idOf(MarketParams memory m) internal pure returns (Id) {
  return Id.wrap(keccak256(abi.encode(m)));
 }

 // P1: ONE Safe transaction leaves the market unlendable whether or not a stranger applied the proposal in front.
 function testFuzz_GLP4_refuseIsOrderIndependent(bool strangerFirst, uint256 amount) public {
  amount = bound(amount, 1e18, 100_000e18);
  _pend();
  if (strangerFirst) { vm.prank(stranger); lender.applyPending(APPROVE); }
  vm.prank(governor);
  lender.refuse(_idOf(p)); // never reverts, in either order
  (, uint256 eta) = lender.pendingOf(APPROVE);
  assertEq(eta, 0, "no APPROVE of the market stays pending");
  if (strangerFirst) {
   assertEq(lender.marketCount(), 4, "rows are never removed");
   vm.prank(allocator);
   vm.expectRevert(); // OverCap: the row's cap is 0
   lender.supply(3, amount);
  } else {
   assertEq(lender.marketCount(), 3, "never listed");
   vm.prank(stranger);
   vm.expectRevert(); // nothing to apply
   lender.applyPending(APPROVE);
  }
 }

 // A refuse also drops a pending raise of the listed row, and is a no-op for an id neither pending nor listed.
 function test_GLP4_refuseDropsTheRaiseAndIgnoresUnknownIds() public {
  _pend();
  vm.prank(stranger); lender.applyPending(APPROVE);
  vm.prank(governor);
  lender.propose(abi.encode(uint8(RAISE_CAP + 3), uint128(200_000e18)));
  vm.prank(governor);
  lender.refuse(_idOf(p));
  (, uint256 eta) = lender.pendingOf(uint8(RAISE_CAP + 3));
  assertEq(eta, 0, "the raise that would re-open it is dropped");
  vm.prank(governor);
  lender.refuse(Id.wrap(bytes32(uint256(0xdead)))); // unknown: nothing happens, no revert
  vm.prank(stranger);
  vm.expectRevert();
  lender.refuse(_idOf(p)); // the Safe's act only
 }
}
