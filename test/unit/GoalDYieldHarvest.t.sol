// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
// Goal audit core-yield-harvest F1/F2, on the item's own rig: F1 negative answer = regression; F1 spike and F2 = pins
// of the stated bounds.

import {LedgerCommon} from "src/common/LedgerCommon.sol";
import {Modules} from "test/utils/Modules.sol";
import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ImdUSD} from "src/ImdUSD.sol";
import {Parameters} from "src/Parameters.sol";
import {ParametersBase} from "src/ParametersBase.sol";
import {Pricer} from "src/Pricer.sol";
import {Treasury, ICoverable} from "src/Treasury.sol";
import {PositionNFT} from "src/PositionNFT.sol";
import {Ledger} from "src/Ledger.sol";
import {IPulse} from "src/LedgerBase.sol";
import {Redeemer} from "src/Redeemer.sol";
import {Liquidator} from "src/Liquidator.sol";
import {Join} from "src/Join.sol";
import {IFeed} from "src/interfaces/IFeed.sol";
import {RateFeed} from "src/feeds/RateFeed.sol";
import {Adjust} from "src/interfaces/IPositions.sol";
import {Gov} from "../utils/Gov.sol";

contract YTok is ERC20 {
    constructor(string memory s) ERC20(s, s) {}
    function mint(address to, uint256 a) external { _mint(to, a); }
}
contract YFeed is IFeed {
    uint256 public value; bool public stale;
    constructor(uint256 v) { value = v; }
    function set(uint256 v) external { value = v; }
    function setStale(bool s) external { stale = s; }
    function latestValue() external view returns (uint256, uint64) { return (value, uint64(block.timestamp)); }
    function isStale() external view returns (bool) { return stale || value == 0; }
    function maxAge() external pure returns (uint256) { return 1 hours; }
}
contract YRate { uint256 public rate = 1e18; uint256 public constant highRate = 0; function set(uint256 r) external { rate = r; } }
/// ERC-4626-style rate source (convertToAssets); a donation lifts `r`.
contract YVault { uint256 public r = 1e18; function set(uint256 x) external { r = x; }
    function convertToAssets(uint256 s) external view returns (uint256) { return s * r / 1e18; } }
/// Chainlink rate proxy as on Base: latestAnswer() returns int256.
contract YAgg { int256 public latestAnswer; function set(int256 a) external { latestAnswer = a; } }

contract YieldHarvestTest is Test {
    bytes32 constant W = "WSTETH-BASE"; // median = market leg, spot = RateFeed(latestAnswer) x ETH, yieldRate = that RateFeed
    bytes32 constant S = "S-VAULT";     // median = spot = RateFeed(convertToAssets) x USD, yieldRate = that RateFeed
    bytes32 constant R = "S-RAW";       // plain rate source, for the redemption ordering test
    uint256 constant CAP = uint256(0.001e18) / 1 days; // DeployConfig CAP
    uint256 constant R0 = 1.25e18;
    address governor = makeAddr("governor");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address keeper = makeAddr("keeper");

    ImdUSD usd; Parameters params; Treasury treasury; Ledger ledger; Redeemer redeemer;
    YTok wTok; YTok sTok; YTok rTok;
    YFeed eth; YFeed mkt; YFeed usdF; YFeed rFeed;
    YAgg agg; YVault vault; YRate rRate;
    RateFeed rfW; RateFeed rfS;

    function setUp() public {
        vm.warp(1_800_000_000);
        usd = new ImdUSD(address(this), 10_000_000e18, address(0));
        params = Modules.newParameters(governor, address(this));
        Pricer pricer = new Pricer(params);
        treasury = new Treasury(Gov.tl(governor), IERC20(address(usd)), address(this));
        PositionNFT nft = new PositionNFT(address(this));
        ledger = Modules.newLedger(usd, params, pricer, address(treasury), address(this), IPulse(address(0)), nft);
        nft.bind(address(ledger));
        redeemer = new Redeemer(ledger);
        Liquidator liquidator = new Liquidator(ledger, pricer);
        ledger.wire(address(redeemer), address(liquidator));
        usd.wire(address(ledger), address(Modules.newHub(usd, governor, address(treasury))), address(params));
        params.wire(address(ledger), address(usd));
        treasury.wire(ICoverable(address(ledger)));

        eth = new YFeed(2000e18); usdF = new YFeed(1e18); rFeed = new YFeed(1e18);
        agg = new YAgg(); agg.set(int256(R0));
        mkt = new YFeed(R0 * 2000);
        rfW = new RateFeed(address(agg), bytes4(keccak256("latestAnswer()")), false, eth, CAP);
        vault = new YVault();
        rfS = new RateFeed(address(vault), bytes4(keccak256("convertToAssets(uint256)")), true, usdF, CAP);
        rRate = new YRate();
        wTok = _add(W, mkt, rfW, address(rfW), 1.45e18, 0.01e18);
        sTok = _add(S, rfS, rfS, address(rfS), 1.08e18, 0.005e18);
        rTok = _add(R, rFeed, rFeed, address(rRate), 1.08e18, 0.005e18);
        params.seal();
        address[2] memory us = [alice, bob];
        for (uint256 i; i < 2; ++i) {
            wTok.mint(us[i], 100e18); sTok.mint(us[i], 100_000e18); rTok.mint(us[i], 100_000e18);
            vm.startPrank(us[i]);
            wTok.approve(address(ledger), type(uint256).max); sTok.approve(address(ledger), type(uint256).max);
            rTok.approve(address(ledger), type(uint256).max); usd.approve(address(ledger), type(uint256).max);
            vm.stopPrank();
            deal(address(usd), us[i], 100_000e18);
        }
        deal(address(usd), keeper, 100_000e18);
        vm.prank(keeper); usd.approve(address(ledger), type(uint256).max);
    }

    function _add(bytes32 ilk, IFeed median, IFeed spot, address yr, uint64 mat, uint64 floor) private returns (YTok tok) {
        tok = new YTok(string(abi.encodePacked(ilk)));
        Join join = new Join(address(tok), address(this));
        join.wire(address(ledger));
        params.addGenesisIlk(ilk,
            ParametersBase.Config({token: address(tok), join: address(join), median: median, spot: spot, yieldRate: yr,
                pegAggregator: address(0), redeemable: true}),
            ParametersBase.Risk({mat: mat, chop: 0.05e18, cut: 0.5e18, chip: 0.1e18, rateFloor: floor, yieldFee: 0.1e18,
                skew: 0.05e18, pegFloor: 0, line: 10_000_000e18, dust: 100e18, redeemFloor: 0.005e18, redeemDivisor: 4}));
    }
    function _ids(uint256 id) private pure returns (uint256[] memory a) { a = new uint256[](1); a[0] = id; }
    function _adj(int256 dc, int256 dd, uint64 rate) private pure returns (Adjust memory) {
        return Adjust(dc, dd, rate, 0, 0, false, type(uint256).max, address(0));
    }

    // ---------------------------------------------------------------- C3 / C2 / P1: the Base leg
    /// F1 regression (FAILS before the fix, where a negative answer read as the capped ceiling and the harvest took principal):
    /// a negative Chainlink rate answer is no rate: unpriced, so a stranger's harvest takes nothing and the mark holds.
    function testFuzz_F1_negativeAnswerIsUnpriced(uint256 daysUnpoked, uint256 neg) public {
        daysUnpoked = bound(daysUnpoked, 1, 40);
        vm.prank(alice);
        uint256 id = ledger.open(W, 0, _adj(10e18, 10_000e18, 0.02e18));
        vm.warp(vm.getBlockTimestamp() + daysUnpoked * 1 days);
        uint256 real = R0 + R0 * 1e14 * daysUnpoked / 1e18;
        mkt.set(real * 2000);
        agg.set(-int256(bound(neg, 1, 1e30)));
        assertEq(rfW.rate(), 0, "a negative answer reads unpriced");
        uint256 t0 = wTok.balanceOf(address(treasury));
        vm.prank(bob);
        ledger.harvest(W, _ids(id));
        assertEq(wTok.balanceOf(address(treasury)), t0, "nothing harvested");
        assertEq(ledger.position(id).yieldMark, R0, "the mark holds");
    }

    /// F1 (stated, trusted source): a wrong-HIGH answer within the growth cap is harvested up to the headroom grown since the
    /// mark (RateFeed NatSpec; the keeper pokes such a feed daily): the take is bounded by that headroom, never more.
    function testFuzz_F1_known_spikeBoundedByHeadroom(uint256 daysUnpoked, uint256 spike) public {
        daysUnpoked = bound(daysUnpoked, 1, 40);
        vm.prank(alice);
        uint256 id = ledger.open(W, 0, _adj(10e18, 10_000e18, 0.02e18));
        vm.warp(vm.getBlockTimestamp() + daysUnpoked * 1 days);
        uint256 real = R0 + R0 * 1e14 * daysUnpoked / 1e18;
        mkt.set(real * 2000);
        agg.set(int256(real + bound(spike, 1e15, 1e30)));
        uint256 ceiling = R0 + R0 * CAP * daysUnpoked * 1 days / 1e18;
        uint256 t0 = wTok.balanceOf(address(treasury));
        vm.prank(bob);
        ledger.harvest(W, _ids(id));
        uint256 taken = wTok.balanceOf(address(treasury)) - t0;
        assertLe(taken, uint256(10e18) * (ceiling - R0) / ceiling + 1, "at most the headroom since the mark");
    }


    // ---------------------------------------------------------------- C4: a harvest at a dipped spot leg
    function testFuzz_C4_dippedLowBounded(uint256 dip, uint256 dt) public {
        dip = bound(dip, 0, 0.05e18);
        dt = bound(dt, 1 days, 30 days);
        vm.prank(alice);
        uint256 id = ledger.open(W, 0, _adj(10e18, 10_000e18, 0.02e18));
        vm.warp(vm.getBlockTimestamp() + dt);
        uint256 real = R0 + R0 * 1e14 * (dt / 1 days) / 1e18;
        agg.set(int256(real)); mkt.set(real * 2000);
        uint256 snap = vm.snapshotState();
        uint256 rb = ledger.reserveBacked();
        ledger.harvest(W, _ids(id));
        uint256 creditMedian = ledger.reserveBacked() - rb;
        uint256 coll0 = ledger.position(id).collateral;
        vm.revertToState(snap);
        eth.set(2000e18 * (1e18 - dip) / 1e18); // spot leg dips within skew; median holds
        ledger.harvest(W, _ids(id));
        uint256 creditDip = ledger.reserveBacked() - rb;
        assertEq(ledger.position(id).collateral, coll0, "same shares taken");
        assertGe(creditDip + 2, creditMedian * (1e18 - 0.05e18) / 1e18, "loss <= skew x credit");
        assertLe(creditDip, creditMedian);
    }

    // ---------------------------------------------------------------- C2 / P1: donations, pokes, timings
    /// Random steps (warp, donation, poke, harvest by anyone) on an ERC-4626 leg: every harvest takes at most the yield
    /// since the mark at the capped rate, its credit raises reserveBacked by exactly the debt it cancels, the shares reach
    /// the Treasury, and the total taken equals C0 x (1 - mark0 / final mark) (no yield taken twice).
    function testFuzz_C2_P1_donationsAndTimings(uint256[12] memory steps) public {
        vm.prank(alice);
        uint256 id = ledger.open(S, 0, _adj(10_000e18, 8_000e18, 0.02e18));
        uint256 m0 = ledger.position(id).yieldMark;
        uint256 live = 1e18;
        uint256 start = vm.getBlockTimestamp();
        for (uint256 i; i < 12; ++i) {
            uint256 s = steps[i];
            vm.warp(vm.getBlockTimestamp() + (s % 3 == 0 ? 0 : bound(s >> 8, 0, 5 days)));
            if ((s >> 40) % 2 == 0) { live += live * bound(s >> 48, 0, 0.2e18) / 1e18; vault.set(live); } // donation
            if ((s >> 120) % 3 == 0) rfS.poke();
            uint256 rNow = rfS.rate();
            assertLe(rNow, live, "never above live");
            assertLe(rNow, 1e18 + 2 * CAP * (vm.getBlockTimestamp() - start), "within the cap");
            if ((s >> 130) % 2 == 0) {
                LedgerCommon.Position memory p = ledger.position(id);
                uint256 debt = ledger.debtOf(id);
                uint256 rb = ledger.reserveBacked();
                uint256 t0 = sTok.balanceOf(address(treasury));
                vm.prank(bob);
                ledger.harvest(S, _ids(id));
                LedgerCommon.Position memory q = ledger.position(id);
                uint256 taken = p.collateral - q.collateral;
                if (rNow > p.yieldMark) assertLe(taken, uint256(p.collateral) * (rNow - p.yieldMark) / rNow, "yield only");
                else assertEq(taken, 0);
                assertEq(sTok.balanceOf(address(treasury)) - t0, taken, "shares to the Treasury");
                assertEq(ledger.reserveBacked() - rb, debt - ledger.debtOf(id), "reserveBacked += credit");
                assertGe(q.yieldMark, p.yieldMark, "mark never falls");
            }
        }
        uint256 mf = ledger.position(id).yieldMark;
        uint256 total = 10_000e18 - ledger.position(id).collateral;
        assertLe(total, 10_000e18 * (mf - m0) / mf + 12, "no yield harvested twice");
    }

    // ---------------------------------------------------------------- P2 / C5: unpriced skip, then a debt-free period
    function testFuzz_C5_debtFreePeriodNotHarvested(uint256 d1, uint256 d2, uint256 d3) public {
        d1 = bound(d1, 1 hours, 20 days); d2 = bound(d2, 1 hours, 20 days); d3 = bound(d3, 1 hours, 20 days);
        vm.prank(alice);
        uint256 id = ledger.open(S, 0, _adj(10_000e18, 5_000e18, 0.02e18));
        vm.warp(vm.getBlockTimestamp() + d1); vault.set(1e18 + 1e18 * d1 / 1000 days); // under the cap
        usdF.setStale(true); // unpriced: the repay's harvest is skipped, the mark lags
        vm.prank(alice);
        ledger.adjust(id, _adj(0, -int256(10_000e18), 0)); // repay all
        assertEq(ledger.debtOf(id), 0);
        vm.warp(vm.getBlockTimestamp() + d2); vault.set(1e18 + 1e18 * (d1 + d2) / 1000 days);
        usdF.setStale(false);
        vm.prank(bob); ledger.harvest(S, _ids(id)); // anyone, in front
        uint256 c0 = ledger.position(id).collateral;
        assertEq(c0, 10_000e18, "debt-free period: nothing taken");
        vm.prank(alice);
        ledger.adjust(id, _adj(0, 5_000e18, 0.02e18)); // reborrow
        uint256 mark = ledger.position(id).yieldMark;
        assertEq(mark, rfS.rate(), "mark followed the rate while debt-free");
        vm.warp(vm.getBlockTimestamp() + d3); vault.set(1e18 + 1e18 * (d1 + d2 + d3) / 1000 days);
        uint256 rNow = rfS.rate();
        vm.prank(bob); ledger.harvest(S, _ids(id));
        assertLe(c0 - ledger.position(id).collateral, c0 * (rNow - mark) / rNow, "only yield since the reborrow");
    }

    // ---------------------------------------------------------------- P3: does a harvest in front change redemption?
    /// F2 (info, stated in Redeemer.redeem NatSpec): a position whose own harvest pays all its debt counts against
    /// maxPositions, so at maxPositions 1 a harvest in front changes the fill; with room for that row the fill is the same.
    function test_F2_known_harvestInFrontNeedsARowOfRoom() public {
        vm.prank(alice); uint256 a = ledger.open(R, 0, _adj(4_000e18, 1_000e18, 0.01e18));
        vm.prank(bob); ledger.open(R, 0, _adj(4_000e18, 3_000e18, 0.05e18));
        rRate.set(1.5e18);
        uint256 snap = vm.snapshotState();
        ledger.harvest(R, _ids(a));
        vm.prank(keeper);
        (uint256 redeemedHarvested,) = redeemer.redeem(R, 500e18, 1e18, 1, 0);
        assertEq(redeemedHarvested, 500e18, "harvested in front: fills from B");
        vm.revertToState(snap);
        uint256 snap2 = vm.snapshotState();
        vm.prank(keeper);
        vm.expectRevert(); // NothingRedeemed: A's own harvest pays it off and uses the one position allowed (stated)
        redeemer.redeem(R, 500e18, 1e18, 1, 0);
        vm.revertToState(snap2);
        vm.prank(keeper);
        (uint256 redeemedPlain,) = redeemer.redeem(R, 500e18, 1e18, 2, 0);
        assertEq(redeemedPlain, redeemedHarvested, "with a row of room the outcome is the same");
    }

    // ---------------------------------------------------------------- P4
    function testFuzz_P4_reserveBackedFallsOnlyByOwnBurn(uint256 amt, address who) public {
        // the fuzzer draws addresses from storage: the governor may retire (the expectRevert below), so it is excluded
        vm.assume(who != address(0) && who != address(treasury) && who != treasury.governor());
        vm.prank(alice); uint256 a = ledger.open(R, 0, _adj(4_000e18, 3_000e18, 0.01e18));
        rRate.set(1.1e18);
        ledger.harvest(R, _ids(a));
        uint256 rb = ledger.reserveBacked();
        assertGt(rb, 0);
        vm.prank(who);
        vm.expectRevert();
        treasury.retireReserve(1); // governor only
        amt = bound(amt, 0, 2 * rb);
        deal(address(usd), who, amt);
        uint256 supply = usd.totalSupply();
        vm.prank(who);
        ledger.retire(amt);
        uint256 burned = amt < rb ? amt : rb;
        assertEq(ledger.reserveBacked(), rb - burned);
        assertEq(usd.totalSupply(), supply - burned, "burned the caller's own imdUSD");
        assertEq(usd.balanceOf(who), amt - burned);
    }

    // ---------------------------------------------------------------- goal 2 FG-3 (P4)
    /// PROPERTY (P4): a return of the rate to its accepted high (`highRate`) is never harvested as yield: shares that join a
    /// position while the rate reads below that high are marked at max(rate, highRate). Every route that sets or blends a mark
    /// (`_harvest`'s first-mark branch for a new position, a debt-free position or an emptied one; `_blendMark` for a deposit
    /// into a marked position) reads it. Trade-off (stated): after a REAL loss nothing is harvested until the rate passes the
    /// old high. The dip and blend tests FAIL before the fix.

    /// The finding's sequence: opened (and borrowed) while the Chainlink rate answer reads 4% low inside skew, it returns.
    function test_FG3_openDuringDipReturnIsNotYield() public {
        agg.set(int256(R0 * 96 / 100));
        vm.prank(alice);
        uint256 id = ledger.open(W, 0, _adj(10e18, 10_000e18, 0.02e18));
        assertEq(ledger.position(id).yieldMark, R0, "first mark at the accepted high");
        vm.warp(vm.getBlockTimestamp() + 12);
        agg.set(int256(R0));
        uint256 c0 = ledger.position(id).collateral;
        vm.prank(keeper);
        ledger.harvest(W, _ids(id));
        assertEq(c0 - ledger.position(id).collateral, 0, "P4: the return to the high is not yield");
    }

    /// Sibling: a debt-free position marked during the dip (its mark follows the rate while debt-free), then it borrows.
    function test_FG3_debtFreeDuringDipThenBorrowReturnIsNotYield() public {
        agg.set(int256(R0 * 96 / 100));
        vm.prank(alice);
        uint256 id = ledger.open(W, 0, _adj(10e18, 0, 0.02e18));
        vm.prank(alice);
        ledger.adjust(id, _adj(0, 10_000e18, 0.02e18));
        vm.warp(vm.getBlockTimestamp() + 12);
        agg.set(int256(R0));
        uint256 c0 = ledger.position(id).collateral;
        ledger.harvest(W, _ids(id));
        assertEq(c0 - ledger.position(id).collateral, 0, "P4: the return to the high is not yield");
    }

    /// Sibling: a debt-free position untouched while the rate rose to a new accepted high (the mark lags at the old rate),
    /// then the rate dips BELOW that old mark and the owner borrows: the debt-free touch moves the mark to the high.
    function test_FG3_debtFreeRiseThenDipBelowMarkThenBorrow() public {
        vm.prank(alice);
        uint256 id = ledger.open(W, 0, _adj(10e18, 0, 0.02e18));
        vm.warp(vm.getBlockTimestamp() + 2 days);
        uint256 r1 = R0 + R0 * 15e14 / 1e18;
        agg.set(int256(r1));
        mkt.set(r1 * 2000);
        rfW.poke(); // highRate = r1; alice's mark still R0 (untouched)
        agg.set(int256(R0 * 97 / 100)); // dips below her mark, inside skew
        vm.prank(alice);
        ledger.adjust(id, _adj(0, 10_000e18, 0.02e18));
        assertEq(ledger.position(id).yieldMark, r1, "the debt-free touch marks at the accepted high");
        agg.set(int256(r1));
        uint256 c0 = ledger.position(id).collateral;
        ledger.harvest(W, _ids(id));
        assertEq(c0 - ledger.position(id).collateral, 0, "P4: neither the debt-free rise nor the return is harvested");
    }

    /// Sibling (`_blendMark`): a deposit into a marked position while the rate reads below the accepted high and the harvest is
    /// skipped (unpriced). Only the OLD shares' yield since their mark is harvested; the new shares' return to the high is not.
    function test_FG3_depositDuringDipBlendsAtTheHigh() public {
        vm.prank(alice);
        uint256 id = ledger.open(W, 0, _adj(10e18, 10_000e18, 0.02e18));
        vm.warp(vm.getBlockTimestamp() + 2 days);
        uint256 r1 = R0 + R0 * 15e14 / 1e18; // +0.15% over two days: inside the cap (0.2%)
        agg.set(int256(r1));
        mkt.set(r1 * 2000);
        rfW.poke(); // highRate = r1
        assertEq(rfW.highRate(), r1);
        mkt.setStale(true); // unpriced: harvests skip, alice's mark stays R0
        uint256 dip = R0 + R0 * 7e14 / 1e18; // the answer reads between the mark and the high
        agg.set(int256(dip));
        vm.prank(alice);
        ledger.adjust(id, _adj(10e18, 0, 0.02e18)); // deposit 10 more shares
        assertEq(ledger.position(id).collateral, 20e18);
        mkt.setStale(false);
        agg.set(int256(r1));
        uint256 c0 = ledger.position(id).collateral;
        vm.prank(keeper);
        ledger.harvest(W, _ids(id));
        uint256 oldYield = uint256(10e18) * (r1 - R0) / r1;
        assertApproxEqAbs(c0 - ledger.position(id).collateral, oldYield, 2, "P4: the old shares' yield only");
    }

    /// Control (stated trade-off): after a real loss the rate stays low; a position opened then harvests nothing until the
    /// rate passes the old high, and yield above it is harvested as usual.
    function test_FG3_afterARealLossYieldStartsAboveTheOldHigh() public {
        agg.set(int256(R0 * 96 / 100));
        vm.prank(alice);
        uint256 id = ledger.open(W, 0, _adj(10e18, 10_000e18, 0.02e18));
        vm.warp(vm.getBlockTimestamp() + 30 days);
        agg.set(int256(R0 * 99 / 100)); // grows, still under the old high
        ledger.harvest(W, _ids(id));
        assertEq(ledger.position(id).collateral, 10e18, "nothing under the old high");
        uint256 r2 = R0 + R0 * 1e15 / 1e18;
        agg.set(int256(r2));
        mkt.set(r2 * 2000);
        ledger.harvest(W, _ids(id));
        assertApproxEqAbs(10e18 - ledger.position(id).collateral, uint256(10e18) * (r2 - R0) / r2, 2, "above it: yield");
    }
}
