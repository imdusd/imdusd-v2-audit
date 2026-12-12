// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LenderBase} from "../utils/LenderBase.sol";
import {MockERC20} from "../utils/Mocks.sol";
import {MockStockOracle} from "../utils/MockMorpho.sol";
import {MarketParams} from "../../src/vendor/morpho/IMorpho.sol";
import {MorphoLender} from "../../src/morpho/MorphoLender.sol";
import {Gov} from "../utils/Gov.sol";

/// An internal review: MorphoLender's APPROVE binds the oracle's governor (who alone can force-release a split freeze),
/// its calendar (the chain's) and the config rule LLTV x LIF / (1 - JUMP) < 1 for the market's own LLTV. On the code before the fix each of the
/// three markets below was approvable.
contract AuditS12LenderApproveTest is LenderBase {
    MockERC20 tok;

    function setUp() public override {
        super.setUp();
        tok = new MockERC20("T", 18);
    }

    function _market(MockStockOracle o, uint256 lltv) internal returns (MarketParams memory p) {
        p = MarketParams(address(usd), address(tok), address(o), address(irm), lltv);
        _seed(p); // creates the market with the dead supply and borrow
    }

    function _refused(MarketParams memory p) internal {
        vm.prank(governor);
        vm.expectRevert(MorphoLender.BadMarket.selector);
        Gov.tlOf(address(lender)).queue(address(lender), abi.encode(APPROVE, p, uint128(1_000e18)));
    }

    function test_approveBindsGovernorCalendarAndTheJumpRule() public {
        MockStockOracle foreignSafe = new MockStockOracle(address(tok), address(usd), address(morpho), PX);
        foreignSafe.bind(makeAddr("another governor"), calendar, pulse);
        _refused(_market(foreignSafe, LLTV));
        MockStockOracle otherCal = new MockStockOracle(address(tok), address(usd), address(morpho), PX);
        otherCal.bind(governor, makeAddr("another calendar"), pulse);
        _refused(_market(otherCal, 0.77e18));
        // SGOV's LLTV with a 20% JUMP: 0.86 x 1.0438 / 0.8 = 1.12 >= 1
        MockStockOracle wide = _mockOracle(address(tok), address(usd));
        wide.setJump(2_000);
        _refused(_market(wide, 0.86e18));
        // the same oracle at 2% passes (0.86 x 1.0438 / 0.98 = 0.916)
        wide.setJump(200);
        MarketParams memory ok = MarketParams(address(usd), address(tok), address(wide), address(irm), 0.86e18);
        _approve(ok, 1_000e18);
        assertGt(lender.indexOf(_id(ok)), 0);
    }

    /// The rule at its edge, against the same arithmetic as StocksConfigRules._exact: refused iff LLTV x LIF / (1 - JUMP) >= 1.
    function testFuzz_jumpRuleIsTheExactBound(uint256 pick, uint256 jump) public {
        uint256[6] memory enabled = [uint256(0.385e18), 0.625e18, 0.77e18, 0.86e18, 0.915e18, 0.945e18]; // MockMorpho's
        uint256 lltv = enabled[pick % 6];
        jump = bound(jump, 1, 2_000);
        uint256 lif = 1e36 / (1e18 - 0.3e18 * (1e18 - lltv) / 1e18);
        if (lif > 1.15e18) lif = 1.15e18;
        bool clean = lltv * lif / 1e18 * 1e4 < (1e4 - jump) * 1e18;
        MockStockOracle o = _mockOracle(address(tok), address(usd));
        o.setJump(jump);
        MarketParams memory p = _market(o, lltv);
        vm.prank(governor);
        if (!clean) vm.expectRevert(MorphoLender.BadMarket.selector);
        Gov.tlOf(address(lender)).queue(address(lender), abi.encode(APPROVE, p, uint128(1_000e18)));
    }
}
