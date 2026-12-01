// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {System} from "../utils/System.sol";
import {MockERC20} from "../utils/Mocks.sol";
import {StageFeeds} from "../../script/deploy/StageFeeds.sol";
import {DeployTypes, BaseConfig} from "../../script/DeployConfig.sol";
import {IFeed} from "../../src/interfaces/IFeed.sol";
import {RateFeed} from "../../src/feeds/RateFeed.sol";
import {Pricer} from "../../src/Pricer.sol";
import {ParametersBase} from "../../src/ParametersBase.sol";

/// @dev A Chainlink proxy whose answer, time, decimals and liveness the test sets. Etched at the config's addresses.
contract Agg {
    int256 public answer;
    uint256 public at;
    uint8 public decimals;
    bool public dead;

    function set(int256 a, uint8 d) external {
        (answer, at, decimals, dead) = (a, block.timestamp, d, false);
    }

    function setAt(uint256 t) external {
        at = t;
    }

    function kill() external {
        dead = true;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        require(!dead);
        return (1, answer, at, at, 1);
    }

    function latestAnswer() external view returns (int256) {
        require(!dead);
        return answer;
    }
}

contract FeedStage is StageFeeds {
    function build(DeployTypes.Config memory cfg) external returns (IFeed[] memory) {
        Deployed memory d;
        _stageFeeds(cfg, d);
        return d.feeds;
    }
}

/// @notice wstETH ON BASE, from the real config's nodes (BaseConfig, StageFeeds, Pricer). The token has no rate on Base, so
/// median = Chainlink WSTETH/ETH (market) x ETH/USD and spot = yieldRate = RateFeed(Chainlink rate, growth-capped) x ETH/USD.
/// PROPERTIES (for ANY answer of the rate feed: any int256, any age, reverting):
///   W1 what new debt is measured at, when anything is borrowable at all, is at most capped rate x ETH/USD, the capped rate being
///      max(checkpoint grown 0.1% a day, highest accepted).
///   W2 liquidation's `low` is never under (1 - skew) x the market leg: the rate feed alone liquidates nobody else.
///   W3 a market fall lowers `low` at once (within the skew the lower leg, past it the market leg itself).
///   W4 a rate that is dead, zero or > 5% off closes borrowing and leaves liquidation priced at the market leg.
///   W5 a stale market or ETH/USD leg leaves the type unpriced (repay and deposit only), as on mainnet.
contract BaseWstethTest is System {
    Agg eth = Agg(BaseConfig.CL_ETH_USD);
    Agg mkt = Agg(BaseConfig.CL_WSTETH_ETH);
    Agg rate = Agg(BaseConfig.CL_WSTETH_RATE);
    RateFeed rf;
    IFeed[] f;
    uint256 constant R0 = 1.25e18;
    uint256 constant ETH_USD = 1_654e18;

    function setUp() public {
        vm.warp(1_795_585_000);
        bytes memory code = address(new Agg()).code;
        address[6] memory a = [
            BaseConfig.CL_ETH_USD, BaseConfig.CL_CBBTC_USD, BaseConfig.CL_BTC_USD, BaseConfig.CL_WSTETH_ETH,
            BaseConfig.CL_WSTETH_RATE, BaseConfig.CL_USDC_USD
        ];
        for (uint256 i; i < 6; ++i) vm.etch(a[i], code);
        eth.set(int256(ETH_USD / 1e10), 8);
        Agg(BaseConfig.CL_CBBTC_USD).set(59_000e8, 8);
        Agg(BaseConfig.CL_BTC_USD).set(59_000e8, 8);
        mkt.set(int256(R0), 18);
        rate.set(int256(R0), 18);
        DeployTypes.Config memory c = BaseConfig.get();
        f = new FeedStage().build(c);
        rf = RateFeed(address(f[BaseConfig.F_WSTETH_RATE]));
        _deploySystem(IERC20(address(0)));
        MockERC20 tok = new MockERC20("wstETH", 18);
        DeployTypes.IlkSpec memory s = c.ilks[1];
        assertEq(s.ilk, bytes32("WSTETH"));
        _addIlk("WSTETH", address(tok), f[s.median], f[s.spot], address(f[s.yieldRate]), address(0), true, s.risk);
    }

    function _quote() internal view returns (Pricer.Quote memory) {
        return pricer.quote("WSTETH");
    }

    /// The config as built: which node is what.
    function test_wiring() public view {
        DeployTypes.Config memory c = BaseConfig.get();
        assertEq(c.ilks[1].median, BaseConfig.F_WSTETH);
        assertEq(c.ilks[1].spot, BaseConfig.F_WSTETH_RATE);
        assertEq(c.ilks[1].yieldRate, BaseConfig.F_WSTETH_RATE);
        assertEq(address(rf.underlying()), address(f[BaseConfig.F_ETH]));
        assertEq(rf.rateSource(), BaseConfig.CL_WSTETH_RATE);
        assertEq(rf.rate(), R0);
        (uint256 m,) = f[BaseConfig.F_WSTETH].latestValue();
        assertEq(m, R0 * ETH_USD / 1e18);
        Pricer.Quote memory q = _quote();
        assertTrue(q.priced && q.borrowable && q.agree);
        assertEq(q.low, m);
    }

    /// W1 + W2 + W4 over every answer of the rate feed, every age of it, any growth of time since the checkpoint.
    function testFuzz_noRateAnswerRaisesBorrowOrLiquidatesPastSkew(int256 answer, uint32 elapsed, uint32 age, bool dead, bool poke) public {
        if (poke) rf.poke();
        vm.warp(vm.getBlockTimestamp() + elapsed);
        eth.set(int256(ETH_USD / 1e10), 8);
        mkt.set(int256(R0), 18);
        rate.set(answer, 18);
        rate.setAt(block.timestamp - (age > block.timestamp ? block.timestamp : age));
        if (dead) rate.kill();
        uint256 capped = uint256(rf.checkpointRate()) * (1e18 + rf.maxGrowthPerSecond() * (block.timestamp - rf.checkpointAt())) / 1e18;
        if (rf.highRate() > capped) capped = rf.highRate();
        uint256 market = R0 * ETH_USD / 1e18;
        Pricer.Quote memory q = _quote();
        assertTrue(q.priced, "the market leg alone prices it");
        assertGe(q.low, market * 95 / 100 - 1, "W2");
        assertLe(q.low, market, "never above the market leg");
        if (q.borrowable) assertLe(q.borrow, capped * ETH_USD / 1e18, "W1");
        // W4: far off, or no answer
        uint256 u = rf.rate();
        if (dead || u == 0 || u < R0 * 94 / 100 || u > R0 * 106 / 100) {
            assertFalse(q.borrowable, "W4");
            assertEq(q.low, market, "W4: liquidation at the market leg");
        }
    }

    /// W1 against the MARKET leg too: a market answer above the capped rate by up to the skew borrows nothing extra; past it,
    /// nothing at all.
    function testFuzz_marketUpNeverBorrowsPastTheCappedRate(uint64 up) public {
        uint256 m = R0 + uint256(up); // up to +18 ETH per wstETH
        mkt.set(int256(m), 18);
        Pricer.Quote memory q = _quote();
        if (m <= R0 * 105 / 100) {
            assertTrue(q.borrowable);
            assertEq(q.borrow, R0 * ETH_USD / 1e18);
        } else if (m > R0 * 10527 / 10000) {
            assertFalse(q.borrowable);
        }
    }

    /// W3: a market fall (a stETH depeg, a slashing the rate feed has not shown) counts at once, at any size, rate fresh or stale.
    function testFuzz_marketFallCountsAtOnce(uint256 fall, uint32 age) public {
        fall = bound(fall, 0, 1.2e18);
        mkt.set(int256(R0 - fall), 18);
        rate.setAt(block.timestamp - (age % 1e9));
        Pricer.Quote memory q = _quote();
        assertEq(q.low, (R0 - fall) * ETH_USD / 1e18, "W3");
        if (fall > R0 * 6 / 100) assertFalse(q.borrowable);
    }

    /// W5: the two legs the median needs.
    function test_staleMarketOrEthUnpriced() public {
        vm.warp(vm.getBlockTimestamp() + BaseConfig.MAX_AGE_FAST + 1);
        mkt.set(int256(R0), 18);
        assertFalse(_quote().priced, "ETH/USD past 30 min");
        eth.set(int256(ETH_USD / 1e10), 8);
        assertTrue(_quote().priced);
        vm.warp(vm.getBlockTimestamp() + BaseConfig.MAX_AGE_DAY + 1);
        eth.set(int256(ETH_USD / 1e10), 8);
        assertFalse(_quote().priced, "WSTETH/ETH past 25 h");
        mkt.set(int256(R0), 18);
        assertTrue(_quote().priced);
    }

    /// The rate feed dead for a month: borrowing is closed, liquidation goes on; back again: at most 0.1% a day of growth counts.
    function test_rateDeadForAMonthThenBackHigh() public {
        rate.kill();
        for (uint256 i; i < 30; ++i) {
            vm.warp(vm.getBlockTimestamp() + 1 days);
            eth.set(int256(ETH_USD / 1e10), 8);
            mkt.set(int256(R0), 18);
            Pricer.Quote memory q = _quote();
            assertTrue(q.priced && !q.borrowable);
        }
        rate.set(int256(R0 * 104 / 100), 18); // a wrong-high answer inside the skew
        mkt.set(int256(R0 * 104 / 100), 18); // and the market with it
        Pricer.Quote memory q2 = _quote();
        assertTrue(q2.borrowable);
        assertLe(q2.borrow, R0 * 10301 / 10000 * ETH_USD / 1e18, "30 days x 0.1%");
    }

    /// The decimals of the rate feed change (Robinhood's SPY and USO feeds went 18 -> 8 once): closed, nobody liquidated.
    function test_rateDecimalsChange() public {
        rate.set(int256(R0 / 1e10), 8);
        Pricer.Quote memory q = _quote();
        assertFalse(q.borrowable);
        assertEq(q.low, R0 * ETH_USD / 1e18);
    }

    /// The harvest mark never moves past the capped rate either (yieldRate = the same RateFeed): a wrong-high answer held a day
    /// harvests at most 0.1% of growth.
    function test_yieldRateIsCapped() public {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        rate.set(int256(R0 * 2), 18);
        assertLe(rf.rate(), R0 * 10011 / 10000);
    }
}
