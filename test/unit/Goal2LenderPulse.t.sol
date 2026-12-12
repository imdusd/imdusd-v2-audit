// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LenderBase, QuietPulse} from "../utils/LenderBase.sol";
import {MockERC20} from "../utils/Mocks.sol";
import {MockStockOracle} from "../utils/MockMorpho.sol";
import {MarketParams, IMorpho} from "../../src/vendor/morpho/IMorpho.sol";
import {IMinterHub} from "../../src/hub/IMinterHub.sol";
import {MorphoLender} from "../../src/morpho/MorphoLender.sol";
import {Governed} from "../../src/Governed.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";
import {MarketCalendar2} from "../../src/stocks/MarketCalendar2.sol";
import {MockStockRegistry, MockStockToken} from "../utils/StockMocks.sol";
import {MockPhasedFeed} from "../utils/StockOracleMocks.sol";
import {Gov} from "../utils/Gov.sol";

/// @notice Goal audit 2 SO-2. PROPERTY (P4 of the stock-oracle sheet, F8): every market a stock
/// lender lists is priced by an oracle that reads the chain's Pulse, so nothing prices through a sequencer grace. Routes that
/// can list a market or set the Pulse it is checked against: APPROVE at propose, APPROVE at apply (`_validateAtApply`,
/// applied by anyone), the lender's constructor (STOCK_ORACLES <=> a Pulse), the deploy stage (StageChain gives the lender
/// and every StockOracle the same `d.pulse`). The oracle's `pulse` is immutable in StockOracle (only the mock rebinds).
/// The regression fails on 619ffff (approved with pulse() == 0).
contract Goal2LenderPulseTest is LenderBase {
    MockERC20 tok;

    function setUp() public override {
        super.setUp();
        tok = new MockERC20("T", 18);
    }

    /// The delivered proof (SoApprovePulseTest), refused now at propose.
    function test_SO2_approveRefusesAStockOracleWithoutThePulse() public {
        uint32[] memory none = new uint32[](0);
        MarketCalendar2 real = new MarketCalendar2(Gov.tl(governor), none, none);
        vm.etch(calendar, address(real).code);
        MockStockRegistry reg = new MockStockRegistry();
        MockStockToken stk = new MockStockToken("STK", reg);
        MockPhasedFeed feed = new MockPhasedFeed(8);
        uint256 d = vm.getBlockTimestamp() / 1 days + 1; // a regular session: next weekday 15:00 UTC
        while ((d + 4) % 7 == 0 || (d + 4) % 7 == 6) ++d;
        vm.warp(d * 1 days + 15 hours);
        feed.pushAt(100e8, vm.getBlockTimestamp() - 2 minutes);
        feed.pushAt(100e8, vm.getBlockTimestamp() - 1 minutes);
        StockOracle.Config memory c = StockOracle.Config({
            token: address(stk), loanToken: address(usd), feed: address(feed), calendar: calendar, morpho: address(morpho),
            governor: governor, sessionRounds: false, jump: 500, smallStep: 0.01e18, maxAnswer: 1e13, minAnswer: 10e8,
            pulse: address(0)
        });
        StockOracle bad = new StockOracle(c);
        MarketParams memory p = MarketParams(address(usd), address(stk), address(bad), address(irm), LLTV);
        faucet.mint(address(this), 1e18);
        stk.mint(address(this), 10e18);
        usd.approve(address(seeder), 1e18);
        stk.approve(address(seeder), 10e18);
        seeder.create(p, 1e18, 10e18, 1e18);
        vm.prank(governor);
        vm.expectRevert(MorphoLender.BadMarket.selector);
        Gov.tlOf(address(lender)).queue(address(lender), abi.encode(APPROVE, p, uint128(100_000e18)));
        // the same oracle built with the chain's Pulse is approvable
        vm.etch(pulse, address(new QuietPulse()).code);
        c.pulse = pulse;
        StockOracle good = new StockOracle(c);
        MarketParams memory q = MarketParams(address(usd), address(stk), address(good), address(irm), LLTV);
        stk.mint(address(this), 10e18);
        faucet.mint(address(this), 1e18);
        usd.approve(address(seeder), 1e18);
        stk.approve(address(seeder), 10e18);
        seeder.create(q, 1e18, 10e18, 1e18);
        vm.prank(governor);
        Gov.tlOf(address(lender)).queue(address(lender), abi.encode(APPROVE, q, uint128(100_000e18)));
    }

    /// Propose AND apply, any Pulse the oracle reads, a rebind in between (a mis-built or swapped oracle): a market is
    /// listed only if its oracle reads the lender's Pulse at apply; a refused apply keeps nothing listed.
    function testFuzz_SO2_listedOnlyWithTheLendersPulse(address atPropose, address atApply, bool sameAtPropose) public {
        if (sameAtPropose) atPropose = pulse;
        MockStockOracle o = _mockOracle(address(tok), address(usd));
        o.bind(governor, calendar, atPropose);
        MarketParams memory p = MarketParams(address(usd), address(tok), address(o), address(irm), LLTV);
        _seed(p);
        vm.prank(governor);
        if (atPropose != pulse) {
            vm.expectRevert(MorphoLender.BadMarket.selector);
            Gov.tlOf(address(lender)).queue(address(lender), abi.encode(APPROVE, p, uint128(1_000e18)));
            return;
        }
        Gov.tlOf(address(lender)).queue(address(lender), abi.encode(APPROVE, p, uint128(1_000e18)));
        o.bind(governor, calendar, atApply);
        _pass(48 hours);
        vm.prank(governor);
        (address to_, bytes memory data_) = Gov.route(address(lender), abi.encodeWithSignature("applyPending(uint8)", APPROVE));
        (bool ok,) = to_.call(data_);
        assertEq(ok, atApply == pulse, "applies iff the oracle reads the lender's Pulse");
        assertEq(lender.indexOf(_id(p)) != 0, atApply == pulse, "listed iff it reads the Pulse");
    }

    /// The constructor: a stock lender (calendar) needs a Pulse, a blue-chip lender (no calendar) takes none.
    function testFuzz_SO2_constructorPairsCalendarAndPulse(address cal, address pul) public {
        bool ok = (cal == address(0)) == (pul == address(0));
        if (!ok) vm.expectRevert(Governed.ZeroAddress.selector);
        MorphoLender l = new MorphoLender(morpho, IMinterHub(address(hub)), treasury, Gov.tl(governor), address(irm), allocator, cal, pul);
        if (ok) {
            assertEq(l.pulse(), pul);
            assertEq(l.STOCK_ORACLES(), cal != address(0));
        }
    }
}
