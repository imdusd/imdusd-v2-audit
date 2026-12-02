// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ForkGuard} from "../utils/ForkGuard.sol";

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IMorpho, MarketParams, Id, Position, Market} from "../../src/vendor/morpho/IMorpho.sol";
import {MarketCalendar2} from "../../src/stocks/MarketCalendar2.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";
import {RobinhoodConfig} from "../../script/DeployConfig.sol";
import {MockERC20} from "../utils/Mocks.sol";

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

/// @notice StockOracle on a fork of Robinhood Chain (4663), against the live stock tokens, Chainlink proxies and Morpho
/// (`ROBINHOOD_RPC_URL`; skipped without it). The public RPC keeps no archive state, so the fork is at the head block and
/// every instant is derived from the chain's own clock and the feed's own rounds (no pinned date):
///  - F1 the walk on the real aggregator equals a brute-force read of the same rounds;
///  - F2 scale: a borrow at exactly Morpho's limit for `price()` succeeds and one unit more fails (ORACLE_PRICE_SCALE 1e36);
///  - F3 (O11) while the oracle reverts: borrow, withdrawCollateral with debt and liquidate revert; repay, supply, withdraw,
///    supplyCollateral, accrueInterest and a debt-free withdrawCollateral work;
///  - F4 a liquidation in session at the oracle's price seizes what Morpho's formula says;
///  - F5 issuer actions by the real role holders freeze the oracle (O9), and Morpho with it;
///  - F6 gas of `price()` on the real aggregator at walk lengths 1, 16, 64, 128 and the typical paths.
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
    StockOracle internal oracle; // NVDA, 24-hour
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
        cal = new MarketCalendar2(governor, closed, early);
        imdUSD = new MockERC20("imdUSD", 18);
        oracle = _oracle(NVDA, CL_NVDA, true, 60 minutes, 1_000);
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

    function _oracle(address token, address feed, bool h24, uint256 hold, uint256 bound) internal returns (StockOracle) {
        return new StockOracle(
            StockOracle.Config({
                token: token,
                loanToken: address(imdUSD),
                feed: feed,
                calendar: address(cal),
                morpho: address(MORPHO),
                governor: governor,
                hours24: h24,
                hold: hold,
                bound: bound,
                up: 2_000,
                down: 3_500,
                soft: 3_500,
                smallStep: 0.01e18,
                maxAnswer: 1e13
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
        for (uint256 i; i < 2_000; ++i) {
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

    /// @dev An in-session instant, 6 minutes after the next regular open, with the standing answer the proxy held then and the
    /// median close stored. Time-independent: when that instant is earlier than the fork's head (the head is in session or
    /// later the same day), `latestRoundData` is rewound to the round held then, so no round is dated in the future.
    function _toSession() internal returns (uint256 a) {
        uint256 ts = uint256(cal.nextOpen(vm.getBlockTimestamp())) + 6 minutes;
        vm.warp(ts);
        uint80 id = _rewindLatest(CL_NVDA, ts);
        (a,) = _round(CL_NVDA, id);
        oracle.checkpoint(_heldAt(CL_NVDA, id, cal.lastClose(ts) - 30 minutes));
    }

    /// @dev Brute force: the median of the answers the real feed held at the 7 instants 5 min apart ending at `close`.
    function _medianClose(address feed, uint80 from, uint256 close) internal view returns (uint256) {
        uint256[7] memory v;
        for (uint256 j; j < 7; ++j) (v[j],) = _round(feed, _heldAt(feed, from, close - (6 - j) * 5 minutes));
        for (uint256 i = 1; i < 7; ++i) {
            for (uint256 k = i; k > 0 && v[k - 1] > v[k]; --k) (v[k - 1], v[k]) = (v[k], v[k - 1]);
        }
        return v[3];
    }

    /// @dev A fresh in-session print (the answer is the scenario's; a real round would carry it the same way), after the
    /// previous answer stood in session for the last 300 s (the open rule: once an in-session round prints, the price waits until
    /// in-session rounds hold all 5 sample instants; the mocked previous round is that history).
    function _print(uint256 answer) internal {
        (uint80 id, uint256 prev,) = _latest(CL_NVDA);
        uint256 t = vm.getBlockTimestamp();
        vm.mockCall(CL_NVDA, abi.encodeWithSignature("getRoundData(uint80)", id), abi.encode(id, int256(prev), t - 300, t - 300, id));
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

    // ------------------------------------------------------------------ F1: the real walk

    /// The oracle at the instant of the feed's latest real round, and at the evening after the last close, against a
    /// brute-force read of the same rounds.
    /// HARNESS (a review before wave 7): the oracle is built at the head and the test warps BACK into last evening.
    /// For about a day after an issuer multiplier step is scheduled on a ticker (dividends: NVDA, SPY, TSLA), those instants
    /// lie inside the scheduled window, where `frozen()` is true by design (the token reads two multipliers), so every
    /// price() reverts Frozen(). Such a ticker is skipped (logged) and the next candidate taken: three tickers are checked
    /// whenever three of the five have no pending step, and at least one always (else the run fails, saying why).
    function test_fork_F1_walkOnTheRealAggregatorMatchesBruteForce() public onFork {
        address[5] memory tokens = [NVDA, RobinhoodConfig.TSLA, RobinhoodConfig.SPY, RobinhoodConfig.AAPL, RobinhoodConfig.USO];
        address[5] memory feeds =
            [CL_NVDA, RobinhoodConfig.CL_TSLA, RobinhoodConfig.CL_SPY, RobinhoodConfig.CL_AAPL, RobinhoodConfig.CL_USO];
        uint256 lastClose = cal.lastClose(realNow);
        uint256[3] memory when = [lastClose + 30 minutes, lastClose + 2 hours, lastClose + 3 hours + 59 minutes];
        uint256 checked;
        for (uint256 k; k < 5 && checked < 3; ++k) {
            StockOracle o = _oracle(tokens[k], feeds[k], true, 60 minutes, 1_000);
            if (_frozenAtAny(o, when)) {
                emit log_named_address("F1: skipped (a multiplier step is scheduled at the tested instants: frozen)", tokens[k]);
                continue;
            }
            ++checked;
            for (uint256 j; j < 3; ++j) {
                uint256 t = when[j] > realNow ? realNow : when[j];
                vm.warp(t);
                uint80 id = _rewindLatest(feeds[k], t);
                (uint256 a,) = _round(feeds[k], id);
                // brute force: C = the median close; H = the highest held in [t - 60 min, t]
                uint256 c = _medianClose(feeds[k], id, lastClose);
                uint256 h;
                for (uint80 r = id;; --r) {
                    (uint256 ra, uint256 rat) = _round(feeds[k], r);
                    if (ra > h) h = ra;
                    if (rat <= t - 60 minutes) break;
                }
                bool inBound = (a > c ? a - c : c - a) * 10_000 <= c * 1_000;
                try o.price() returns (uint256 p) {
                    assertTrue(inBound, "priced beyond BOUND");
                    assertEq(p, (h < c ? h : c) * 1e28, "min(highest held in HOLD, close answer) x 1e28");
                    emit log_named_uint("off-session price (1e8)", p / 1e28);
                } catch (bytes memory err) {
                    assertEq(bytes4(err), StockOracle.OutOfBound.selector, "unpriced for another reason");
                    assertFalse(inBound);
                }
            }
            vm.clearMockedCalls();
        }
        emit log_named_uint("F1: tickers checked", checked);
        assertGt(checked, 0, "F1: every candidate ticker has a multiplier step scheduled at the tested instants");
        vm.warp(realNow);
    }

    /// @dev True if `o` is frozen at any of the instants (each clamped to the head), as price() would see it there.
    function _frozenAtAny(StockOracle o, uint256[3] memory when) internal returns (bool f) {
        for (uint256 j; j < 3 && !f; ++j) {
            vm.warp(when[j] > realNow ? realNow : when[j]);
            f = o.frozen();
        }
        vm.warp(realNow);
    }

    function test_fork_liveStateAtTheHead() public onFork {
        // whatever the head's instant is, price() agrees with the calendar: priced only in a window
        (uint8 kind,,,) = cal.session(realNow);
        emit log_named_uint("session kind at the head (0 closed, 1 regular, 2 extended)", kind);
        assertFalse(oracle.frozen(), "NVDA: nothing holds it");
        assertEq(oracle.SCALE(), 1e28);
        assertEq(oracle.registry(), RobinhoodConfig.STOCK_REGISTRY);
        try oracle.price() returns (uint256 p) {
            assertTrue(kind != 0);
            emit log_named_uint("live price (1e8)", p / 1e28);
        } catch (bytes memory err) {
            emit log_named_bytes32("live price reverts", bytes32(bytes4(err)));
            if (kind == 0) assertEq(bytes4(err), StockOracle.Closed.selector);
        }
    }

    // ------------------------------------------------------------------ F2 - F5: live Morpho

    function test_fork_F2_F3_F4_F5_morphoMarket() public onFork {
        uint256 a = _toSession();
        uint256 p = oracle.price();
        assertEq(p, a * 1e28, "in session, in range: the feed's answer x 1e28");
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

        // F4: next session, the stock opens 15% down; alice (10.1 tokens, debt at the old limit) is liquidatable
        a = _toSession();
        vm.warp(vm.getBlockTimestamp() + 60);
        uint256 fallen = a * 85 / 100;
        _print(fallen);
        p = oracle.price();
        assertEq(p, fallen * 1e28, "an honest fall inside DOWN is followed at once");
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

    function _gas(StockOracle o) internal returns (uint256) {
        o.price();
        return vm.lastCallGas().gasTotalUsed;
    }

    /// Gas of the price() call frame, run as its own transaction (`isolate`: cold accounts and slots; the 21,000 base is
    /// not in the figure), on real aggregators. The
    /// instant is 19:59 New York on the last trading day (or the head if earlier); `latestRoundData` is answered by a
    /// cheatcode with the round the proxy held then, every `getRoundData` is the real proxy and aggregator.
    /// HARNESS: as F1, a ticker with a multiplier step scheduled at the warped instant is frozen there by design; its part is
    /// skipped (logged), NVDA's part takes the first of NVDA, TSLA, SPY, AAPL with none pending.
    function test_fork_F6_gas() public onFork {
        address feed = RobinhoodConfig.CL_MSTR; // the busiest feed
        uint256 lastClose = cal.lastClose(realNow);
        uint256 t = lastClose + 3 hours + 59 minutes;
        if (t > realNow) t = realNow;
        vm.warp(t);
        if (_oracle(RobinhoodConfig.MSTR, feed, true, 60 minutes, 5_000).frozen()) {
            emit log("F6: MSTR frozen at the tested instant (a multiplier step is scheduled): its walks are skipped");
        } else {
            _gasMstrWalks(feed, t, lastClose);
        }
        _gasTypical(feed, t, lastClose);
        // in session (the next open + 6 minutes, the real standing answer, close stored): no round read beyond the latest
        vm.clearMockedCalls();
        vm.warp(uint256(cal.nextOpen(realNow)) + 6 minutes);
        if (oracle.frozen()) {
            emit log("F6: NVDA frozen at the next open (a multiplier step is scheduled): the in-session figure is skipped");
            return;
        }
        vm.warp(realNow); // _toSession takes the next open from the clock
        _toSession();
        emit log_named_uint("gas price(), NVDA in session, close stored, real latestRoundData", _gas(oracle));
    }

    function _gasMstrWalks(address feed, uint256 t, uint256 lastClose) internal {
        uint80 id = _rewindLatest(feed, t);
        uint80 closeId = _heldAt(feed, id, lastClose - 30 minutes); // the median close's first sample
        uint256[5] memory walks = [uint256(1), 16, 64, 127, 128];
        for (uint256 i; i < 5; ++i) {
            (, uint256 at) = _round(feed, id - uint80(walks[i]));
            if (t - at > 7 days) continue;
            StockOracle o = _oracle(RobinhoodConfig.MSTR, feed, true, t - at, 5_000);
            o.checkpoint(closeId);
            uint256 g = _gas(o);
            emit log_named_uint(string.concat("gas price(), off-session, real walk of ", vm.toString(walks[i]), " rounds"), g);
            assertLt(g, 1_500_000);
            if (i == 4) {
                // one more round in the window: fail closed
                (, at) = _round(feed, id - 129);
                o = _oracle(RobinhoodConfig.MSTR, feed, true, t - at, 5_000);
                o.checkpoint(closeId);
                vm.expectRevert(StockOracle.TooManyRounds.selector);
                o.price();
            }
        }
    }

    function _gasTypical(address feed, uint256 t, uint256 lastClose) internal {
        // typical: NVDA (or the first of TSLA, SPY, AAPL with no step pending), 60-minute hold, close stored / not stored
        address[4] memory tk = [NVDA, RobinhoodConfig.TSLA, RobinhoodConfig.SPY, RobinhoodConfig.AAPL];
        address[4] memory fd = [CL_NVDA, RobinhoodConfig.CL_TSLA, RobinhoodConfig.CL_SPY, RobinhoodConfig.CL_AAPL];
        vm.clearMockedCalls();
        vm.warp(t);
        for (uint256 i; i < 4; ++i) {
            StockOracle n = _oracle(tk[i], fd[i], true, 60 minutes, 5_000);
            if (n.frozen()) {
                emit log_named_address("F6: skipped (a multiplier step is scheduled: frozen)", tk[i]);
                continue;
            }
            uint80 id = _rewindLatest(fd[i], t);
            emit log_named_address("F6: typical ticker", tk[i]);
            emit log_named_uint("gas price(), off-session 60 min, close found by the walk", _gas(n));
            emit log_named_uint("gas checkpoint() (median close, real rounds)", _gasCheckpoint(n, _heldAt(fd[i], id, lastClose - 30 minutes)));
            emit log_named_uint("gas price(), off-session 60 min, close stored", _gas(n));
            break;
        }
        // the busiest feed: the median close found by price()'s walk, and stored
        StockOracle m = _oracle(RobinhoodConfig.MSTR, feed, true, 60 minutes, 5_000);
        vm.clearMockedCalls();
        vm.warp(t);
        if (m.frozen()) return; // logged above
        uint80 mid = _rewindLatest(feed, t);
        try m.price() {
            emit log_named_uint("gas price(), MSTR off-session 60 min, median close found by the walk", vm.lastCallGas().gasTotalUsed);
        } catch (bytes memory err) {
            emit log_named_bytes("MSTR walk to the median close reverts (more than 128 rounds since 15:30)", err);
        }
        emit log_named_uint("gas checkpoint(), MSTR (busiest feed)", _gasCheckpoint(m, _heldAt(feed, mid, lastClose - 30 minutes)));
    }

    function _gasCheckpoint(StockOracle o, uint80 id) internal returns (uint256) {
        o.checkpoint(id);
        return vm.lastCallGas().gasTotalUsed;
    }
}
