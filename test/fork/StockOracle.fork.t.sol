// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ForkGuard} from "../utils/ForkGuard.sol";

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IMorpho, MarketParams, Id, Position, Market} from "../../src/vendor/morpho/IMorpho.sol";
import {MarketCalendar2} from "../../src/stocks/MarketCalendar2.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";
import {RobinhoodConfig, StocksConfig} from "../../script/DeployConfig.sol";
import {MockERC20} from "../utils/Mocks.sol";
import {Gov} from "../utils/Gov.sol";

interface IIssuerToken {
    function pause() external;
    function unpause() external;
    function pauseOracle() external;
    function unpauseOracle() external;
}

interface IIssuerRegistry {
    function pause() external;
    function unpause() external;
    function blockAccounts(address[] calldata) external;
    function unblockAccounts(address[] calldata) external;
}

interface IFeed {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
    function getRoundData(uint80) external view returns (uint80, int256, uint256, uint256, uint80);
}

/// @notice StockOracle (design S) on a fork of Robinhood Chain (4663), against the live stock tokens, Chainlink proxies and
/// Morpho (`ROBINHOOD_RPC_URL`; skipped without it). The public RPC keeps no archive state, so the fork is at the head block
/// and every instant is derived from the chain's own clock and the feed's own rounds (no pinned date):
///  - F1 on the real proxies (busy and quiet feeds, SESSION_ROUNDS on and off), at instants of the last regular session,
///    price() equals S's rule applied to a direct read of the same two rounds;
///  - F2 scale: a borrow at exactly Morpho's limit for `price()` succeeds and one unit more fails (ORACLE_PRICE_SCALE 1e36);
///  - F3 (O11) while the oracle reverts: borrow, withdrawCollateral with debt and liquidate revert; repay, supply, withdraw,
///    supplyCollateral, accrueInterest and a debt-free withdrawCollateral work;
///  - F4 a gap past JUMP is refused for one round, then a liquidation at the oracle's price seizes what Morpho's formula says;
///  - F5 issuer actions by the real role holders freeze the oracle (O9), and Morpho with it;
///  - F6 gas of `price()` on the real aggregators.
contract StockOracleForkTest is Test {
    IMorpho internal constant MORPHO = IMorpho(0x9D53d5E3bd5E8d4Cbfa6DB1ca238AEA02E651010);
    address internal constant IRM = 0x2BD3d5965B26B51814AC95127B2b80dD6CcC0fa1; // AdaptiveCurveIRM
    uint256 internal constant LLTV = 0.625e18;
    address internal constant PM = 0x8366a39CC670B4001A1121B8F6A443A643e40951; // Uniswap v4 PoolManager: holds stock tokens
    // the issuer's role holders (AccessControl on the registry), read 2026-10-22
    address internal constant PAUSER = 0xFCcF56B674113d9C4eb0F9B3370930ceD9E6Ab23;
    address internal constant ORACLE_PAUSER = 0x7369d100c00F28E45D779ac9d4b1c7afa61e4aBC;
    address internal constant GLOBAL_PAUSER = 0xe7BCB188254Bc6eBBfF63014DfED4cD4A024F22A;
    address internal constant BLOCKER = 0x913cA87347391218e5De2C17c5A0AEba8B0b28fD;

    address internal constant NVDA = RobinhoodConfig.NVDA;
    address internal constant CL_NVDA = RobinhoodConfig.CL_NVDA;

    address internal governor = makeAddr("safe");
    address internal lender = makeAddr("lender");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal liquidator = makeAddr("liquidator");

    MarketCalendar2 internal cal;
    MockERC20 internal imdUSD; // stands in for imdUSD on 4663 (18 decimals; not deployed there yet)
    StockOracle internal oracle; // NVDA, SESSION_ROUNDS off, JUMP 5%
    MarketParams internal mp;
    uint256 internal realNow;
    bool internal forked;

    function setUp() public {
        string memory rpc = vm.envOr("ROBINHOOD_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc);
        forked = true;
        realNow = vm.getBlockTimestamp();
        (uint32[] memory closed, uint32[] memory early) = RobinhoodConfig.nyse2026to2028();
        cal = new MarketCalendar2(Gov.tl(governor), closed, early);
        imdUSD = new MockERC20("imdUSD", 18);
        oracle = _oracle(NVDA, CL_NVDA, false, 500);
        mp = MarketParams(address(imdUSD), NVDA, address(oracle), IRM, LLTV);
        emit log_named_uint("fork block", block.number);
        emit log_named_uint("fork time", realNow);
    }

    modifier onFork() {
        if (!forked) {
            vm.skip(ForkGuard.skipOk());
            return;
        }
        _;
    }

    function _oracle(address token, address feed, bool sessionRounds, uint256 jump) internal returns (StockOracle) {
        return new StockOracle(
            StockOracle.Config({
                token: token,
                loanToken: address(imdUSD),
                feed: feed,
                calendar: address(cal),
                morpho: address(MORPHO),
                governor: governor,
                sessionRounds: sessionRounds,
                jump: jump,
                smallStep: 0.01e18,
                maxAnswer: 1e13,
                minAnswer: 1e8, // $1: far under every live answer (the answer floor's tenth is StocksConfig's; these forks test the rule)
                pulse: address(0)
            })
        );
    }

    // ------------------------------------------------------------------ helpers on the real feed

    function _latest(address feed) internal view returns (uint80 id, uint256 a, uint256 at) {
        int256 answer;
        (id, answer,, at,) = IFeed(feed).latestRoundData();
        a = uint256(answer);
    }

    function _round(address feed, uint80 id) internal view returns (uint256 a, uint256 at) {
        int256 answer;
        (, answer,, at,) = IFeed(feed).getRoundData(id);
        a = uint256(answer);
    }

    /// @dev The round the real feed held at `t` (scanning back from `from`).
    function _heldAt(address feed, uint80 from, uint256 t) internal view returns (uint80 id) {
        id = from;
        for (uint256 i; i < 5_000; ++i) {
            (, uint256 at) = _round(feed, id);
            if (at <= t) return id;
            --id;
        }
        revert("no round that old");
    }

    /// @dev Make the proxy's latest round the one it held at `t` (the later rounds stay readable by id, as on chain).
    function _rewindLatest(address feed, uint256 t) internal returns (uint80 id) {
        vm.clearMockedCalls();
        (uint80 latest,,) = _latest(feed);
        id = _heldAt(feed, latest, t);
        (uint256 a, uint256 at) = _round(feed, id);
        vm.mockCall(feed, abi.encodeWithSignature("latestRoundData()"), abi.encode(id, int256(a), at, at, id));
    }

    /// @dev 6 minutes after the next regular open, with the answer the proxy held then printed as two in-session rounds
    /// (S needs no checkpoint; F1 checks the real rounds themselves).
    function _toSession() internal returns (uint256 a) {
        uint256 ts = uint256(cal.nextOpen(vm.getBlockTimestamp())) + 6 minutes;
        vm.warp(ts);
        uint80 id = _rewindLatest(CL_NVDA, ts);
        (a,) = _round(CL_NVDA, id);
        _print(a);
    }

    /// @dev Two fresh in-session rounds of `answer` (the latest and the one before it, 60 s apart).
    function _print(uint256 answer) internal {
        (uint80 id,,) = _latest(CL_NVDA);
        uint256 t = vm.getBlockTimestamp();
        vm.mockCall(CL_NVDA, abi.encodeWithSignature("getRoundData(uint80)", id + 1), abi.encode(id + 1, int256(answer), t - 60, t - 60, id + 1));
        vm.mockCall(CL_NVDA, abi.encodeWithSignature("latestRoundData()"), abi.encode(id + 2, int256(answer), t, t, id + 2));
    }

    /// @dev One fresh round of `answer` after the standing one (which stays readable by id).
    function _printOne(uint256 answer) internal {
        (uint80 id, uint256 prev, uint256 prevAt) = _latest(CL_NVDA);
        uint256 t = vm.getBlockTimestamp();
        vm.mockCall(CL_NVDA, abi.encodeWithSignature("getRoundData(uint80)", id), abi.encode(id, int256(prev), prevAt, prevAt, id));
        vm.mockCall(CL_NVDA, abi.encodeWithSignature("latestRoundData()"), abi.encode(id + 1, int256(answer), t, t, id + 1));
    }

    function _toClosed() internal {
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i; i < 24 * 8; ++i) {
            (uint8 kind,,,) = cal.session(t);
            if (kind == 0) break;
            t += 1 hours;
        }
        vm.warp(t);
    }

    function _market() internal {
        MORPHO.createMarket(mp);
        imdUSD.mint(lender, 100_000e18);
        vm.startPrank(lender);
        imdUSD.approve(address(MORPHO), type(uint256).max);
        MORPHO.supply(mp, 50_000e18, 0, lender, "");
        vm.stopPrank();
        address[3] memory who = [alice, bob, liquidator];
        for (uint256 i; i < 3; ++i) {
            vm.prank(PM);
            IERC20(NVDA).transfer(who[i], 20e18);
            imdUSD.mint(who[i], 10_000e18);
            vm.startPrank(who[i]);
            IERC20(NVDA).approve(address(MORPHO), type(uint256).max);
            imdUSD.approve(address(MORPHO), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _id() internal view returns (Id) {
        return Id.wrap(keccak256(abi.encode(mp)));
    }

    // ------------------------------------------------------------------ F1: the real rounds

    /// At five instants of the last regular session (or of the one before, when the head is in session) on five real feeds,
    /// price() equals S's rule applied to the two rounds read directly. A ticker frozen at an instant (a multiplier step
    /// scheduled: dividends) is skipped there, logged.
    function test_fork_F1_realRoundsMatchTheRule() public onFork {
        address[5] memory tokens = [NVDA, RobinhoodConfig.SPY, RobinhoodConfig.SGOV, RobinhoodConfig.CRCL, RobinhoodConfig.MSTR];
        address[5] memory feeds =
            [CL_NVDA, RobinhoodConfig.CL_SPY, RobinhoodConfig.CL_SGOV, RobinhoodConfig.CL_CRCL, RobinhoodConfig.CL_MSTR];
        bool[5] memory sr = [false, false, false, true, true];
        uint256[5] memory jump = [uint256(500), 500, 200, 500, 500];
        uint256 lastClose = cal.lastClose(realNow);
        (,, uint256 open,) = cal.session(lastClose - 1);
        uint256[5] memory when = [open, open + 1 minutes, open + 4 minutes, lastClose - 2 hours, lastClose - 1];
        uint256 checked;
        uint256 priced;
        for (uint256 k; k < 5; ++k) {
            StockOracle o = _oracle(tokens[k], feeds[k], sr[k], jump[k]);
            for (uint256 j; j < 5; ++j) {
                vm.warp(when[j]);
                if (o.frozen()) {
                    emit log_named_address("F1: frozen at the instant (a multiplier step is scheduled): skipped", tokens[k]);
                    continue;
                }
                uint80 id = _rewindLatest(feeds[k], when[j]);
                (uint256 a0, uint256 t0) = _round(feeds[k], id);
                (uint256 a1, uint256 t1) = _round(feeds[k], id - 1);
                bytes4 want;
                if (cal.openTime(t0, when[j]) > 49 hours && when[j] - t0 > 49 hours) want = StockOracle.Stale.selector;
                else if (sr[k] && t1 < open) want = StockOracle.NotYet.selector;
                else if ((a0 > a1 ? a0 - a1 : a1 - a0) * 10_000 > a1 * jump[k]) want = StockOracle.Jump.selector;
                ++checked;
                try o.price() returns (uint256 p) {
                    assertEq(want, bytes4(0), "priced where the rule refuses");
                    assertEq(p, (a0 < a1 ? a0 : a1) * 1e28, "min of the two real rounds x 1e28");
                    ++priced;
                } catch (bytes memory err) {
                    assertEq(bytes4(err), want, "unpriced for another reason");
                }
            }
            vm.clearMockedCalls();
        }
        emit log_named_uint("F1: instants checked", checked);
        emit log_named_uint("F1: priced", priced);
        assertGt(checked, 10, "F1: too few instants checked");
        vm.warp(realNow);
    }

    function test_fork_liveStateAtTheHead() public onFork {
        // whatever the head's instant is, price() agrees with the calendar: priced only in a regular session
        (uint8 kind,,,) = cal.session(realNow);
        emit log_named_uint("session kind at the head (0 closed, 1 regular, 2 extended)", kind);
        assertEq(oracle.SCALE(), 1e28);
        assertEq(oracle.VERSION(), 2);
        assertEq(oracle.registry(), RobinhoodConfig.STOCK_REGISTRY);
        try oracle.price() returns (uint256 p) {
            assertEq(kind, 1);
            emit log_named_uint("live price (1e8)", p / 1e28);
        } catch (bytes memory err) {
            emit log_named_bytes32("live price reverts", bytes32(bytes4(err)));
            if (kind != 1 && !oracle.frozen()) assertEq(bytes4(err), StockOracle.Closed.selector);
        }
    }

    /// the answer floor: every ticker's MIN_ANSWER (StocksConfig) is far under its feed's live answer (at least 5x): the floor
    /// refuses a scale drop or a 90% fall, never today's market.
    function test_fork_minAnswerFarUnderTheLiveAnswer() public onFork {
        StocksConfig.Ticker[] memory t = StocksConfig.tickers();
        for (uint256 i; i < t.length; ++i) {
            (, uint256 a,) = _latest(t[i].feed);
            emit log_named_uint(string.concat(string(abi.encodePacked(t[i].name)), " live answer / MIN_ANSWER (x100)"), a * 100 / t[i].minAnswer);
            assertGe(a, 5 * t[i].minAnswer, "MIN_ANSWER binds today");
        }
    }

    // ------------------------------------------------------------------ F2 - F5: live Morpho

    function test_fork_F2_F3_F4_F5_morphoMarket() public onFork {
        uint256 a = _toSession();
        uint256 p = oracle.price();
        assertEq(p, a * 1e28, "in session: the feed's answer x 1e28");
        _market();

        // F2: Morpho's limit for 10 tokens = 10e18 x price / 1e36 x LLTV
        uint256 limit = 10e18 * p / 1e36 * LLTV / 1e18;
        assertEq(limit, 10 * a * 1e10 * LLTV / 1e18, "= 10 tokens x USD answer x 62.5%, in 18-decimal imdUSD");
        vm.startPrank(alice);
        MORPHO.supplyCollateral(mp, 10e18, alice, "");
        vm.expectRevert(bytes("insufficient collateral"));
        MORPHO.borrow(mp, limit + 1e6, 0, alice, alice);
        MORPHO.borrow(mp, limit, 0, alice, alice);
        assertEq(imdUSD.balanceOf(alice), 10_000e18 + limit);
        vm.expectRevert(bytes("insufficient collateral"));
        MORPHO.withdrawCollateral(mp, 1e12, alice, alice);
        vm.stopPrank();
        vm.prank(bob);
        MORPHO.supplyCollateral(mp, 5e18, bob, "");

        // F3 (O11): the market closes; the oracle reverts
        _toClosed();
        vm.expectRevert();
        oracle.price();
        vm.startPrank(alice);
        vm.expectRevert();
        MORPHO.borrow(mp, 1e18, 0, alice, alice);
        vm.expectRevert();
        MORPHO.withdrawCollateral(mp, 1e12, alice, alice);
        vm.stopPrank();
        vm.prank(liquidator);
        vm.expectRevert();
        MORPHO.liquidate(mp, alice, 1e18, 0, "");
        // what never reads the oracle still works
        MORPHO.accrueInterest(mp);
        vm.prank(bob);
        MORPHO.withdrawCollateral(mp, 5e18, bob, bob); // no debt
        assertEq(IERC20(NVDA).balanceOf(bob), 20e18);
        vm.startPrank(alice);
        MORPHO.supplyCollateral(mp, 0.1e18, alice, "");
        MORPHO.repay(mp, 1e18, 0, alice, "");
        vm.stopPrank();
        vm.startPrank(lender);
        MORPHO.supply(mp, 1_000e18, 0, lender, "");
        MORPHO.withdraw(mp, 2_000e18, 0, lender, lender);
        vm.stopPrank();

        // F4: next session, the stock opens 15% down; alice (10.1 tokens, debt at the old limit) is liquidatable. One round
        // 15% under the round before is a Jump (unpriced); once a second round confirms the level it prices.
        a = _toSession();
        vm.warp(vm.getBlockTimestamp() + 60);
        uint256 fallen = a * 85 / 100;
        _printOne(fallen);
        vm.expectRevert(StockOracle.Jump.selector);
        oracle.price();
        _print(fallen);
        p = oracle.price();
        assertEq(p, fallen * 1e28, "a gap confirmed by a second round is followed");
        uint256 lif = uint256(1e36) / (1e18 - 0.3e18 * (1e18 - LLTV) / 1e18); // 1 / (1 - 0.3 x (1 - LLTV)) = 1.1268
        uint256 before = imdUSD.balanceOf(liquidator);
        vm.prank(liquidator);
        (uint256 seized, uint256 repaid) = MORPHO.liquidate(mp, alice, 1e18, 0, "");
        assertEq(seized, 1e18);
        assertEq(IERC20(NVDA).balanceOf(liquidator), 21e18);
        assertEq(before - imdUSD.balanceOf(liquidator), repaid);
        assertApproxEqAbs(repaid, 1e18 * p / 1e36 * 1e18 / lif, 1e6, "repaid = seized x price / 1e36 / incentive");
        emit log_named_uint("liquidation: repaid imdUSD (1e18) for 1 NVDA", repaid);

        // F5 (O9): every issuer action by its real role holder freezes the oracle, and liquidation with it
        IIssuerToken t = IIssuerToken(NVDA);
        IIssuerRegistry reg = IIssuerRegistry(RobinhoodConfig.STOCK_REGISTRY);
        vm.prank(ORACLE_PAUSER);
        t.pauseOracle();
        _frozenAndNoLiquidation();
        vm.prank(ORACLE_PAUSER);
        t.unpauseOracle();
        vm.prank(PAUSER);
        t.pause();
        _frozenAndNoLiquidation();
        vm.prank(alice);
        MORPHO.repay(mp, 10e18, 0, alice, ""); // imdUSD moves; the stock token does not need to
        vm.prank(PAUSER);
        t.unpause();
        vm.prank(GLOBAL_PAUSER);
        reg.pause();
        _frozenAndNoLiquidation();
        vm.prank(GLOBAL_PAUSER);
        reg.unpause();
        address[] memory who = new address[](1);
        who[0] = address(MORPHO);
        vm.prank(BLOCKER);
        reg.blockAccounts(who);
        _frozenAndNoLiquidation();
        vm.prank(BLOCKER);
        reg.unblockAccounts(who);
        assertFalse(oracle.frozen());
        vm.prank(liquidator);
        MORPHO.liquidate(mp, alice, 1e17, 0, "");
    }

    function _frozenAndNoLiquidation() internal {
        assertTrue(oracle.frozen());
        vm.expectRevert(StockOracle.Frozen.selector);
        oracle.price();
        vm.prank(liquidator);
        vm.expectRevert();
        MORPHO.liquidate(mp, alice, 1e17, 0, "");
        vm.prank(alice);
        vm.expectRevert();
        MORPHO.borrow(mp, 1e18, 0, alice, alice);
    }

    // ------------------------------------------------------------------ F6: gas on the real aggregator

    /// Gas of the price() call frame, run as its own transaction (`isolate`: cold accounts and slots; the 21,000 base is
    /// not in the figure), on real aggregators: the latest round rewound to the one held 10 minutes before the last close,
    /// the round before it read from the real proxy and aggregator.
    function test_fork_F6_gas() public onFork {
        address[3] memory tokens = [NVDA, RobinhoodConfig.MSTR, RobinhoodConfig.SGOV];
        address[3] memory feeds = [CL_NVDA, RobinhoodConfig.CL_MSTR, RobinhoodConfig.CL_SGOV];
        uint256 t = cal.lastClose(realNow) - 10 minutes;
        uint256 measured;
        for (uint256 k; k < 3; ++k) {
            vm.warp(t);
            StockOracle o = _oracle(tokens[k], feeds[k], false, 2_000);
            if (o.frozen()) {
                emit log_named_address("F6: frozen at the instant: skipped", tokens[k]);
                continue;
            }
            _rewindLatest(feeds[k], t);
            try o.price() {
                uint256 g = vm.lastCallGas().gasTotalUsed;
                emit log_named_uint(string.concat("gas price(), real aggregator, ticker ", vm.toString(k)), g);
                assertLt(g, 120_000);
                ++measured;
            } catch (bytes memory err) {
                emit log_named_bytes("F6: unpriced at the instant", err);
            }
        }
        vm.clearMockedCalls();
        vm.warp(realNow);
        // An internal review: the bound must have been read at least once (frozen and unpriced tickers are skipped).
        assertGe(measured, 1, "F6 measured nothing");
    }
}
