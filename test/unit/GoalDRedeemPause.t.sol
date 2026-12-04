// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {System} from "test/utils/System.sol";
import {MockERC20, MockFeed} from "test/utils/Mocks.sol";
import {ParametersBase} from "src/ParametersBase.sol";
import {Redeemer} from "src/Redeemer.sol";
import {Adjust} from "src/interfaces/IPositions.sol";

contract PausableToken is MockERC20 {
    bool public paused;
    constructor() MockERC20("P", 18) {}
    function setPaused(bool p) external { paused = p; }
    function _update(address f, address t, uint256 v) internal override {
        require(!paused || f == address(0) || t == address(0), "paused");
        super._update(f, t, v);
    }
}

/// Goal audit core-redeemer F1 (info: STATED in Redeemer.redeem NatSpec, not changed). Pins the statement: while the
/// issuer pauses the collateral, a redemption reverts with the TOKEN's error (nothing moves: positions, fee and base rate are
/// unchanged), and it fills again once the pause lifts.
contract RedeemPauseTest is System {
    bytes32 constant T = "PT";
    PausableToken tok;
    MockFeed feed;
    address b = makeAddr("b");
    address dave = makeAddr("dave");

    function setUp() public {
        vm.warp(1_800_000_000);
        tok = new PausableToken();
        feed = new MockFeed(2000e18);
        feed.setMaxAge(3650 days);
        _deploySystem(IERC20(address(new MockERC20("v1", 18))));
        _addIlk(T, address(tok), feed, feed, address(0), address(0), true, _risk(1.4e18, 1e30));
        params.seal();
        tok.mint(b, 1000e18);
        vm.prank(b);
        tok.approve(address(ledger), type(uint256).max);
        vm.prank(b);
        ledger.open(T, 0, Adjust(int256(100e18), int256(50_000e18), 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        vm.prank(b);
        usd.transfer(dave, 10_000e18);
        vm.warp(vm.getBlockTimestamp() + 3 hours);
    }

    function testFuzz_F1_known_issuerPauseRevertsWithTheTokensError(uint256 amt) public {
        amt = bound(amt, 1e18, 10_000e18);
        tok.setPaused(true);
        assertTrue(pricer.quote(T).priced);
        uint256 supply = usd.totalSupply();
        vm.prank(dave);
        vm.expectRevert(bytes("paused"));
        redeemer.redeem(T, amt, 1e18, 10, 0);
        assertEq(usd.totalSupply(), supply, "nothing burned");
        tok.setPaused(false);
        vm.prank(dave);
        (uint256 redeemed,) = redeemer.redeem(T, amt, 1e18, 10, 0);
        assertEq(redeemed, amt, "fills once the pause lifts");
    }

    /// BFB-2: a fee base of 0 (a later zero supply now reads as a record) prices the redemption at the capped fee and
    /// the capped base-rate rise, never a division by zero (FAILS before the fix: Redeemer divided by it).
    function test_BFB2_zeroFeeBaseRedeemsAtTheCap() public {
        vm.mockCall(address(usd), abi.encodeWithSignature("feeBase()"), abi.encode(uint256(0)));
        uint256 cap = redeemer.FEE_CAP();
        vm.prank(dave);
        redeemer.redeem(T, 1e18, cap, 10, 0);
        (uint192 rate,) = redeemer.rates(T);
        assertEq(rate, cap, "the base rate rises to the cap");
        vm.clearMockedCalls();
    }
}
