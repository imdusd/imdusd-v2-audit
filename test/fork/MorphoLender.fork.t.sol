// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ForkGuard} from "../utils/ForkGuard.sol";

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IMorpho, MarketParams, Market, Position, Id} from "../../src/vendor/morpho/IMorpho.sol";
import {MarketCalendar2} from "../../src/stocks/MarketCalendar2.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {IMinterHub} from "../../src/hub/IMinterHub.sol";
import {MorphoLender} from "../../src/morpho/MorphoLender.sol";
import {IMorphoLender} from "../../src/morpho/IMorphoLender.sol";
import {StockMarketSeeder} from "../../src/morpho/StockMarketSeeder.sol";
import {StockLiquidator} from "../../src/morpho/StockLiquidator.sol";
import {RobinhoodConfig} from "../../script/DeployConfig.sol";
import {TestSpoke} from "../utils/HubKit.sol";
import {HasCode, QuietPulse} from "../utils/LenderBase.sol";
import {Gov} from "../utils/Gov.sol";

interface IFeedF {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
    function getRoundData(uint80) external view returns (uint80, int256, uint256, uint256, uint80);
}

/// @notice The lender on a fork of Robinhood Chain (4663) against LIVE Morpho Blue, the live AdaptiveCurveIRM, the real
/// NVDA token and Chainlink feed, and the real `StockOracle` + `MarketCalendar2` (`ROBINHOOD_RPC_URL`; skipped without).
/// imdUSD and the hub are deployed locally (not on 4663 yet). The public RPC has no archive: the fork is at the head and
/// every instant is derived from the calendar; an in-session price is a mocked pair of latest rounds (as D1's fork test: real
/// rounds cannot be made to fall).
contract MorphoLenderForkTest is Test {
    IMorpho internal constant MORPHO = IMorpho(0x9D53d5E3bd5E8d4Cbfa6DB1ca238AEA02E651010);
    address internal constant IRM = 0x2BD3d5965B26B51814AC95127B2b80dD6CcC0fa1; // AdaptiveCurveIRM
    uint256 internal constant LLTV = 0.625e18;
    address internal constant PM = 0x8366a39CC670B4001A1121B8F6A443A643e40951; // Uniswap v4 PoolManager: holds NVDA
    address internal constant NVDA = RobinhoodConfig.NVDA;
    address internal constant CL = RobinhoodConfig.CL_NVDA;

    address internal safe = makeAddr("safe");
    address internal treasury = makeAddr("treasury");
    address internal allocator = makeAddr("allocator");
    address internal operator = makeAddr("operator");
    address internal stranger = makeAddr("stranger");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal outsider = makeAddr("outsider");

    bool internal forked;
    MarketCalendar2 internal cal;
    ImdUSD internal usd;
    MinterHub internal hub;
    TestSpoke internal faucet;
    MorphoLender internal lender;
    StockMarketSeeder internal seeder;
    StockLiquidator internal liq;
    StockOracle internal oracle;
    MarketParams internal mp;
    uint80 internal lastId;

    function setUp() public {
        string memory rpc = vm.envOr("ROBINHOOD_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc);
        forked = true;
        emit log_named_uint("fork block", block.number);
        emit log_named_uint("fork time", vm.getBlockTimestamp());
        (uint32[] memory closed, uint32[] memory early) = RobinhoodConfig.nyse2026to2028();
        cal = new MarketCalendar2(Gov.tl(safe), closed, early);
        usd = new ImdUSD(address(this), 0, address(0));
        hub = new MinterHub(usd, Gov.tl(safe), treasury, 1_000_000e18, 100_000e18, 100_000e18, 3);
        usd.wire(address(new HasCode()), address(hub), address(new HasCode()));
        faucet = new TestSpoke(hub);
        address quiet = address(new QuietPulse());
        lender = new MorphoLender(MORPHO, IMinterHub(address(hub)), treasury, Gov.tl(safe), IRM, allocator, address(cal), quiet);
        MinterHub.NewSpoke[] memory list = new MinterHub.NewSpoke[](2);
        list[0] = MinterHub.NewSpoke(address(faucet), 500_000e18, false, 0);
        list[1] = MinterHub.NewSpoke(address(lender), 50_000e18, true, 2_000);
        vm.prank(safe);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x10), list));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(hub), 0x10);
        seeder = new StockMarketSeeder(MORPHO);
        liq = new StockLiquidator(MORPHO, IMorphoLender(address(lender)), usd, operator, safe, treasury);
        faucet.mint(address(liq), 20_000e18);
        oracle = new StockOracle(
            StockOracle.Config({
                token: NVDA,
                loanToken: address(usd),
                feed: CL,
                calendar: address(cal),
                morpho: address(MORPHO),
                governor: safe,
                sessionRounds: false,
                jump: 500,
                smallStep: 0.01e18,
                maxAnswer: 1e13,
                minAnswer: 1e8, // $1: far under every live answer (the answer floor's tenth is StocksConfig's; these forks test the rule)
                pulse: quiet // the lender's Pulse (goal audit 2 SO-2: APPROVE binds it)
            })
        );
        mp = MarketParams(address(usd), NVDA, address(oracle), IRM, LLTV);
        address[3] memory who = [alice, bob, outsider];
        uint256[3] memory stock = [uint256(20e18), 10e18, 0];
        for (uint256 i; i < 3; ++i) {
            faucet.mint(who[i], 50_000e18);
            if (stock[i] != 0) {
                vm.prank(PM);
                IERC20(NVDA).transfer(who[i], stock[i]);
            }
            vm.startPrank(who[i]);
            IERC20(NVDA).approve(address(MORPHO), type(uint256).max);
            usd.approve(address(MORPHO), type(uint256).max);
            vm.stopPrank();
        }
        vm.prank(PM);
        IERC20(NVDA).transfer(address(this), 2e18);
    }

    modifier onFork() {
        if (!forked) {
            vm.skip(ForkGuard.skipOk());
            return;
        }
        _;
    }

    // ------------------------------------------------------------------ helpers

    /// @dev To 6 minutes after the next regular open (design S keeps no close: nothing to checkpoint); then a fresh print.
    function _session(uint256 answerBps) internal returns (uint256 a) {
        vm.clearMockedCalls();
        vm.warp(uint256(cal.nextOpen(vm.getBlockTimestamp())) + 6 minutes);
        vm.roll(block.number + 1);
        (uint80 id, int256 ans,,,) = IFeedF(CL).latestRoundData();
        lastId = id;
        a = uint256(ans) * answerBps / 10_000;
        _print(id, a);
    }

    /// @dev Two fresh in-session rounds agreeing on `answer` (design S prices min of the last two, within JUMP): the mocked
    /// round `id` 60 s ago and the latest `id + 1` now. A fall is a run of such rounds, each within JUMP of the one before.
    function _print(uint80 id, uint256 answer) internal {
        uint256 t = vm.getBlockTimestamp();
        vm.mockCall(CL, abi.encodeWithSignature("getRoundData(uint80)", id), abi.encode(id, int256(answer), t - 60, t - 60, id));
        vm.mockCall(CL, abi.encodeWithSignature("latestRoundData()"), abi.encode(id + 1, int256(answer), t, t, id + 1));
    }

    function _id() internal view returns (Id) {
        return Id.wrap(keccak256(abi.encode(mp)));
    }

    function _principal() internal view returns (uint256 p) {
        (,, p) = lender.marketOf(0);
    }

    function _claim() internal view returns (uint256) {
        Market memory m = MORPHO.market(_id());
        uint256 s = MORPHO.position(_id(), address(lender)).supplyShares;
        return s * (uint256(m.totalSupplyAssets) + 1) / (uint256(m.totalSupplyShares) + 1e6);
    }

    function _bad() internal view returns (uint256 b) {
        (b,) = hub.lossOf(address(lender));
    }

    function _outstanding() internal view returns (uint256 o) {
        (,,,,, uint128 out,,,) = hub.rows(1);
        o = out;
    }

    /// @dev `who` supplies `coll` NVDA and borrows `bps` of Morpho's limit at today's oracle price.
    function _borrowAt(address who, uint256 coll, uint256 bps) internal returns (uint256 debt) {
        uint256 limit = coll * oracle.price() / 1e36 * LLTV / 1e18;
        debt = limit * bps / 10_000;
        vm.startPrank(who);
        MORPHO.supplyCollateral(mp, coll, who, "");
        MORPHO.borrow(mp, debt, 0, who, who);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ the whole life of a market

    /// Create (dead deposit + dead borrow, in session), approve (48 h), supply through the hub, borrow, interest (real IRM,
    /// `assets()` exact before accrual), a 34% session fall, an outside liquidation with bad debt reported at the next
    /// settle, our liquidator reporting in its own transaction, then exit: cap to 0, pull by a stranger off-session (no
    /// oracle), withdraw the rest; hub outstanding == principal at every step.
    function test_fork_lenderLifecycle() public onFork {
        // 1. creation in a regular session with the oracle priced
        uint256 a = _session(10_000);
        emit log_named_uint("NVDA answer (1e8)", a);
        faucet.mint(address(this), 1e18);
        usd.approve(address(seeder), 1e18);
        IERC20(NVDA).approve(address(seeder), 2e18);
        address dead = seeder.create(mp, 1e18, 2e18, 1e18);
        emit log_named_uint("gas seeder.create", vm.lastCallGas().gasTotalUsed);
        Market memory m = MORPHO.market(_id());
        assertEq(MORPHO.position(_id(), lender.DEAD()).supplyShares, 1e24, "dead deposit: 1e24 shares");
        assertEq(MORPHO.position(_id(), dead).collateral, 2e18);
        assertGe(m.totalBorrowAssets, 1e18, "dead borrow above Morpho's 1e4 floor");
        vm.prank(safe);
        Gov.tlOf(address(lender)).queue(address(lender), abi.encode(uint8(0x01), mp, uint128(30_000e18)));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.execNotBy(stranger, address(lender), 0x01);
        assertEq(lender.indexOf(_id()), 1);

        // 2. supply through the hub; borrowers at 95% of the limit
        a = _session(10_000);
        vm.prank(allocator);
        lender.supply(0, 20_000e18);
        emit log_named_uint("gas lender.supply", vm.lastCallGas().gasTotalUsed);
        assertEq(_outstanding(), _principal());
        assertLe(_principal(), _claim());
        uint256 debtA = _borrowAt(alice, 20e18, 9_500);
        _borrowAt(bob, 10e18, 9_500);
        emit log_named_uint("alice debt", debtA);

        // 3. interest on the live IRM: assets() before accrual == the claim after it; settle harvests it
        vm.warp(vm.getBlockTimestamp() + 3 hours);
        _print(lastId, a); // a fresh answer at the new instant
        uint256 seen = lender.assets();
        MORPHO.accrueInterest(mp);
        assertEq(seen, _claim(), "assets() == Morpho's claim after accrueInterest (real AdaptiveCurveIRM)");
        assertGt(seen, _principal(), "interest earned");
        uint256 t0 = usd.balanceOf(treasury);
        vm.prank(stranger);
        lender.settle(0);
        emit log_named_uint("gas lender.settle (harvest)", vm.lastCallGas().gasTotalUsed);
        assertGt(usd.balanceOf(treasury), t0, "interest to the Treasury");
        assertGt(hub.reserve(), 0, "and the reserve share to the hub");
        assertLe(_principal(), _claim());

        // 4. the stock falls 34% in session, round by round (each within JUMP): both borrowers are under water past the
        // incentive; one round that falls 34% at once is refused (Jump)
        uint256 t4 = vm.getBlockTimestamp();
        vm.mockCall(CL, abi.encodeWithSignature("latestRoundData()"), abi.encode(lastId + 1, int256(a * 66 / 100), t4, t4, lastId + 1));
        vm.mockCall(CL, abi.encodeWithSignature("getRoundData(uint80)", lastId), abi.encode(lastId, int256(a), t4 - 60, t4 - 60, lastId));
        vm.expectRevert(StockOracle.Jump.selector);
        oracle.price();
        _print(lastId, a * 66 / 100);
        assertEq(oracle.price(), a * 66 / 100 * 1e28, "an honest fall printed round by round is followed");
        uint256 before = lender.assets();
        uint256 bad0 = _bad();
        uint256 out0 = _outstanding();
        uint256 coll = MORPHO.position(_id(), alice).collateral;
        vm.prank(outsider);
        MORPHO.liquidate(mp, alice, coll, 0, "");
        assertEq(MORPHO.position(_id(), alice).borrowShares, 0, "bad debt realised: alice's rest written off");
        uint256 lost = before - lender.assets();
        assertGt(lost, 0, "live Morpho wrote the bad debt off against suppliers");
        assertEq(_bad(), bad0, "a third party's liquidation is not seen by the hub until a settle (D10)");
        vm.prank(stranger);
        lender.settle(0);
        emit log_named_uint("gas lender.settle (report loss)", vm.lastCallGas().gasTotalUsed);
        assertEq(out0 - _outstanding(), lost, "reported at the next settle: exactly the drop assets() showed");
        assertLe(_principal(), _claim());
        emit log_named_uint("loss reported (outside liquidation)", lost);

        // our liquidator: float pays, settle in the same transaction
        out0 = _outstanding();
        coll = MORPHO.position(_id(), bob).collateral;
        uint256 float0 = usd.balanceOf(address(liq));
        vm.prank(operator);
        (, uint256 repaid) = liq.liquidate(mp, bob, coll, 0, 20_000e18);
        emit log_named_uint("gas liquidator.liquidate (+ settle reporting)", vm.lastCallGas().gasTotalUsed);
        assertEq(float0 - usd.balanceOf(address(liq)), repaid, "paid from the float");
        assertEq(IERC20(NVDA).balanceOf(address(liq)), coll, "seized NVDA held by the liquidator");
        assertLt(_outstanding(), out0, "our liquidation's loss reported in its own transaction");
        assertLe(_principal(), _claim());
        assertEq(_outstanding(), _principal());

        // 5. exit: the Safe lowers the cap to 0; off-session (oracle closed) a stranger pulls what is idle
        vm.prank(safe);
        lender.lowerCap(0, 0);
        vm.clearMockedCalls();
        for (uint256 i; i < 24 * 8; ++i) {
            (uint8 kind,,,) = cal.session(vm.getBlockTimestamp());
            if (kind == 0) break;
            vm.warp(vm.getBlockTimestamp() + 1 hours);
        }
        vm.expectRevert();
        oracle.price();
        vm.prank(stranger);
        uint256 burned = lender.pull(0);
        emit log_named_uint("gas lender.pull", vm.lastCallGas().gasTotalUsed);
        emit log_named_uint("pulled and burned", burned);
        m = MORPHO.market(_id());
        assertTrue(_principal() == 0 || m.totalSupplyAssets == m.totalBorrowAssets, "all idle taken");
        assertEq(_outstanding(), _principal());
        if (_principal() != 0) {
            vm.prank(allocator);
            lender.withdraw(0, type(uint256).max);
        }
        m = MORPHO.market(_id());
        assertEq(m.totalSupplyAssets, m.totalBorrowAssets, "everything idle is out");
        assertLe(_principal(), m.totalBorrowAssets, "what stays is lent to the permanent dead borrow (+ its interest)");
        assertLt(_principal(), 0.01e18);
        assertEq(_outstanding(), _principal(), "the rest burned at the hub");
        assertEq(usd.balanceOf(address(lender)), 0);
        assertEq(usd.allowance(address(lender), address(MORPHO)), 0);
    }
}
