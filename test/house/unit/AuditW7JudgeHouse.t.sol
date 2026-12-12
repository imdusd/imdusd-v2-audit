// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {BackstopCommon} from "../../../src/common/BackstopCommon.sol";
import {PricerOracleCommon} from "../../../src/common/PricerOracleCommon.sol";
import "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {HouseRig} from "../utils/HouseRig.sol";
import {IMinterHub} from "../../../src/hub/IMinterHub.sol";
import {Backstop} from "../../../src/house/backstop/Backstop.sol";
import {PricerOracle} from "../../../src/house/backstop/PricerOracle.sol";
import {IBackstopOracle, ILedgerCover} from "../../../src/house/backstop/IBackstop.sol";
import {Pricer} from "../../../src/house/Pricer.sol";
import {Parameters} from "../../../src/house/Parameters.sol";
import {ParametersBase} from "../../../src/house/ParametersBase.sol";
import {IFeed} from "../../../src/interfaces/IFeed.sol";
import {LivePoolPrice} from "../../../src/house/feeds/LivePoolPrice.sol";
import {ProductFeed} from "../../../src/house/feeds/ProductFeed.sol";

/// WAVE 7, panel 3 (house), judge job 4d56c477-4266-4883-bf12-a7783bc8b0c8.
/// L5  P7: the edge sleeve pays in kind at most what a cover collects (the house's hub outstanding), never collateral for
///     booked interest the report cancels.
/// L6  C7: the first-loss wait is the only exit lock: a request that matured during it is claimable after the report lands.
contract AuditW7JudgeHouseTest is HouseRig {
    function setUp() public {
        _setUpHouse();
    }

    /// The sleeve holds sIMD from a standing-bid liquidation.
    function _seed(uint256 sleeve, uint256 coll, uint256 debt) internal {
        _fund(dave, 20_000e18);
        _fund(eve, 20_000e18);
        _fund(carol, sleeve);
        vm.prank(carol);
        edge.deposit(sleeve, carol);
        _skip(3 days);
        edge.realize(carol);
        uint256 ia = _open(alice, SIMD, coll, debt, 0.05e18);
        simdFeed.set(4e18);
        vm.prank(dave);
        liquidator.liquidate(ia);
        assertGt(simd.balanceOf(address(edge)), 0);
    }

    /// The judge's case: bob is the only open position, 300 days of 100% interest, collateral falls to $1.5: the bad debt
    /// booked exceeds what any cover collects (the house's hub outstanding); the excess is interest the report cancels.
    function test_L5_inKindNeverPaysForCancelledInterest() public {
        _seed(16_000e18, 6_000e18, 15_000e18);
        simdFeed.set(5e18);
        uint256 ib = _open(bob, SIMD, 3_000e18, 6_000e18, 1e18);
        _skip(300 days);
        simdFeed.set(1.5e18);
        address tr = ledger.treasury();
        uint256 s0 = simd.balanceOf(tr);
        (uint256 h0,) = hub.lossOf(address(ledger));
        vm.recordLogs();
        vm.prank(eve);
        (,, uint256 bad) = liquidator.liquidate(ib);
        assertGt(bad, 0);
        // collected = the imdUSD the Ledger pulled from the Treasury for its cover (Transfer Treasury -> Ledger)
        uint256 collected;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 k; k < logs.length; ++k) {
            Vm.Log memory l = logs[k];
            if (l.emitter != address(usd) || l.topics.length < 3 || l.topics[0] != keccak256("Transfer(address,address,uint256)")) continue;
            if (address(uint160(uint256(l.topics[1]))) == tr && address(uint160(uint256(l.topics[2]))) == address(ledger)) {
                collected += abi.decode(l.data, (uint256));
            }
        }
        uint256 inKindValue = (simd.balanceOf(tr) - s0) * 1.5e18 / 1e18;
        (uint256 h1,) = hub.lossOf(address(ledger));
        uint256 toHub = h1 - h0;
        emit log_named_decimal_uint("in kind (value at the low)", inKindValue, 18);
        emit log_named_decimal_uint("collected from the Treasury", collected, 18);
        emit log_named_decimal_uint("left the books into the hub", toHub, 18);
        assertLe(inKindValue, collected + toHub + 2e18, "the sleeve paid collateral for interest the report cancels");
    }

    /// The judge's case: carol's request matures, a report waits (FirstLossOwed) longer than her claim window, then lands:
    /// her matured request pays out (it did not lapse during the wait).
    function test_L6_aMaturedRequestDoesNotLapseDuringTheWait() public {
        _seed(6_000e18, 2_000e18, 5_000e18);
        simdFeed.set(5e18);
        uint256 ib = _open(bob, SIMD, 3_000e18, 6_000e18, 0.05e18);
        uint256 shares = edge.balanceOf(carol);
        vm.prank(carol);
        edge.requestWithdraw(shares);
        _skip(7 days);
        simdFeed.set(1.5e18);
        vm.mockCallRevert(address(hub), abi.encodeWithSelector(IMinterHub.reportLoss.selector), "down");
        vm.prank(eve);
        liquidator.liquidate(ib);
        vm.clearMockedCalls();
        assertGt(ledger.totalBadDebt(), 0, "booked, not reported");
        // the wait proper: the one-leg-above answer (priced, refused) makes the report wait
        vm.mockCall(
            address(oracle),
            abi.encodeWithSelector(PricerOracleCommon.priceOf.selector, address(simd)),
            abi.encode(uint256(1.5e18), uint256(1.9e18), false)
        );
        vm.expectRevert(bytes4(keccak256("EdgeCoverFailed()"))); // the report waits
        ledger.reportLoss(SIMD);
        vm.prank(carol);
        vm.expectRevert(Backstop.FirstLossOwed.selector);
        edge.withdraw(carol);
        _skip(2 days); // longer than what was left of her claim window
        vm.clearMockedCalls();
        ledger.reportLoss(SIMD); // the wait ends
        assertEq(edge.owedBadDebt(), 0);
        vm.prank(carol);
        (bool ok, bytes memory err) = address(edge).call(abi.encodeCall(BackstopCommon.withdraw, (carol)));
        assertTrue(ok, string.concat("the matured request lapsed during the wait: ", vm.toString(err)));
    }

    /// L6 bound: a request that lapsed BEFORE the wait is not revived (only a wait the request was matured in extends it).
    function test_L6_aRequestThatLapsedBeforeIsNotRevived() public {
        _seed(6_000e18, 2_000e18, 5_000e18);
        uint256 shares = edge.balanceOf(carol);
        vm.prank(carol);
        edge.requestWithdraw(shares);
        _skip(7 days + 2 days + 1); // lapsed, no wait
        vm.prank(carol);
        vm.expectRevert(BackstopCommon.Expired.selector);
        edge.withdraw(carol);
    }
}

contract W7Tok is ERC20 {
    constructor() ERC20("T", "T") {}

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }
}

contract W7FixedFeed is IFeed {
    uint256 internal immutable v;

    constructor(uint256 v_) {
        v = v_;
    }

    function latestValue() external view returns (uint256, uint64) {
        return (v, uint64(block.timestamp));
    }

    function isStale() external pure returns (bool) {
        return false;
    }

    function maxAge() external pure returns (uint256) {
        return 1 days;
    }
}

contract W7Manager {
    uint160 public sqrtP;

    function set(uint160 p) external {
        sqrtP = p;
    }

    function extsload(bytes32) external view returns (bytes32) {
        return bytes32(uint256(sqrtP));
    }
}

contract W7Params {
    ParametersBase.Config internal c;

    function set(address token, IFeed median, IFeed live) external {
        c.token = token;
        c.median = median;
        c.spot = median;
        c.liveSpot = live;
    }

    function config(bytes32) external view returns (ParametersBase.Config memory) {
        return c;
    }

    function storedRisk(bytes32) external pure returns (ParametersBase.Risk memory r) {
        r.mat = 1.7e18;
        r.skew = 0.05e18;
    }

    function cap(bytes32) external pure returns (uint256) {
        return 0;
    }

    function maxLull() external pure returns (uint256) {
        return 0;
    }
}

contract W7Led {
    uint128 public bad;
    address public treasury;
    bool public reporting = true;

    constructor(address t) {
        treasury = t;
    }

    function setBad(uint128 b) external {
        bad = b;
    }

    function cover(bytes32, uint256) external {}

    /// @dev HEFL-1: when the type's bad debt last rose from 0 (an earlier block here: a report that ends a wait).
    function badSince(bytes32) external pure returns (uint256) {
        return 1;
    }

    function collectable() external pure returns (uint256) {
        return type(uint256).max; // the wave-7 L5 cap, unbounded here
    }

    function ilkState(bytes32) external view returns (uint128, uint128, uint256, uint64, uint128) {
        return (0, 0, 0, 0, bad);
    }
}

contract W7Liq {
    function buy(Backstop s, bytes32 ilk, W7Tok t, uint256 amount) external {
        s.openBid(ilk);
        t.mint(address(s), amount);
        s.closeBid(ilk, 0);
    }
}

/// L1  P7 / C9: the judge's proof (QuoteOverflowSkip.t.sol): a pushed live pool overflowed the composite leg, Pricer.quote
///     reverted, and the sleeve read "no price" and skipped its in-kind first loss for good. Now the composite reads no value
///     (fail closed): the type is priced at its median and the first loss is paid in kind (or waits), never skipped.
contract AuditW7JudgeHouseQuoteOverflowTest is Test {
    bytes32 constant ILK = "SIMD";
    address constant TREASURY = address(0x7EA5);
    uint256 constant ETH_USD = 2303.66e18;
    uint160 constant PARITY = 79228162514264337593543950336;
    uint160 constant PUSHED = 4295128740; // TickMath.MIN_SQRT_PRICE + 1

    W7Tok usd;
    W7Tok simd;
    W7Manager mgr;
    ProductFeed liveUsd;
    PricerOracle oracle;
    Backstop edge;
    W7Led led;

    function setUp() public {
        usd = new W7Tok();
        simd = new W7Tok();
        mgr = new W7Manager();
        mgr.set(PARITY);
        LivePoolPrice live = new LivePoolPrice(IPoolManager(address(mgr)), bytes32(uint256(1)), false);
        liveUsd = new ProductFeed(IFeed(address(live)), new W7FixedFeed(ETH_USD));
        W7Params params = new W7Params();
        params.set(address(simd), new W7FixedFeed(ETH_USD), IFeed(address(liveUsd)));
        Pricer pricer = new Pricer(Parameters(payable(address(params))));
        oracle = new PricerOracle(pricer, address(params));
        oracle.setIlk(address(simd), ILK);
        led = new W7Led(TREASURY);
        edge = new Backstop(IERC20(address(usd)), ILedgerCover(address(led)), IBackstopOracle(address(oracle)), true, "edge", "E");
        W7Liq liq = new W7Liq();
        edge.wire(address(liq), address(this), address(0));
        edge.addIlk(ILK, address(simd), 0, 0, 0);
        liq.buy(edge, ILK, simd, 100e18);
        led.setBad(1000e18);
    }

    function test_L1_control_inKindPaysAtAnOrdinaryPoolPrice() public {
        edge.coverBadDebt(ILK);
        assertGt(simd.balanceOf(TREASURY), 0, "paid in kind");
    }

    function test_L1_pushedLivePoolNeverSkipsTheInKindFirstLoss() public {
        mgr.set(PUSHED);
        (bool ok,) = address(edge).call(abi.encodeCall(edge.coverBadDebt, (ILK)));
        bool paid = simd.balanceOf(TREASURY) != 0;
        assertTrue(!ok || paid, "in-kind first loss SKIPPED: Pricer.quote reverted (live leg overflow), read as 'no price'");
    }

    /// The composite reads no value instead of reverting (the class: ProductFeed and RateFeed, value and attested).
    function test_L1_compositeReadsNoValueInsteadOfReverting() public {
        mgr.set(PUSHED);
        (uint256 v, uint64 t) = liveUsd.latestValue();
        assertEq(v, 0);
        assertEq(t, 0);
        assertEq(liveUsd.attested(), 0);
    }
}
