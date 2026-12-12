// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LedgerCommon} from "../../src/common/LedgerCommon.sol";
import {ParametersCommon} from "../../src/common/ParametersCommon.sol";
import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {System} from "../utils/System.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {ParametersBase} from "../../src/ParametersBase.sol";
import {Parameters} from "../../src/Parameters.sol";
import {Ledger} from "../../src/Ledger.sol";
import {LedgerBase} from "../../src/LedgerBase.sol";
import {Liquidator} from "../../src/Liquidator.sol";
import {Pricer} from "../../src/Pricer.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {Gov} from "../utils/Gov.sol";

contract GovGraceYRate {
    uint256 public rate = 1e18;
    uint256 public constant highRate = 0; // no accepted high: marks follow the rate

    function set(uint256 r) external {
        rate = r;
    }
}

/// @notice Goal audit fixes, the stateful campaign: random matured governed changes (SET_RISK over mat, chop, skew, yieldFee,
/// dust; SET_TARGET) applied by a STRANGER at random times, interleaved with borrows, repays, price and yield moves and
/// liquidation attempts. Ghosts: for each position, the record it took on risk under (`rec`, read at its last borrow) and when
/// a change harsher than `rec` in any field was first applied after that (`harsherAt`).
/// I1: a position healthy under `rec` (the handler's own arithmetic, mirroring Ledger._afterHarvest and _healthy at the
///     quote for `rec.skew`) is never liquidated while no harsher change was applied, or within RISK_GRACE of the first one.
/// I2: an applyPending never turns a healthy position unhealthy in its own block.
/// I3: no touch by a stranger (anyone's harvest, addFor, repayFor, a redemption) turns a healthy position
///     unhealthy: such a touch settles the pending harvest at the position's BOUND quote, exactly as liquidation health
///     simulates it (YLD is priced by two legs, so a skew change between the stored and the bound record matters).
contract GovGraceHandler is Test {
    bytes32 internal constant ETH = "ETH";
    bytes32 internal constant YLD = "YLD";
    Parameters internal params;
    Ledger internal ledger;
    Liquidator internal liquidator;
    Pricer internal pricer;
    MockFeed internal med;
    MockFeed internal spot;
    MockFeed internal yfeed;
    MockFeed internal yspot;
    Redeemer internal redeemer;
    GovGraceYRate internal yrate;
    address internal governor;
    address internal stranger = makeAddr("stranger");
    address internal keeper;
    address[3] internal users;

    struct Ghost {
        ParametersCommon.LiqRisk rec;
        uint256 harsherAt;
        bool set;
    }

    mapping(uint256 => Ghost) internal ghosts;
    uint256[] internal ids;
    uint256 public gracedLiquidations;
    uint256 public applyFlips;
    uint256 public applies;
    uint256 public liquidations;
    uint256 public gracedChecks;
    uint256 public borrows;
    uint256 public touches;
    uint256 public touchFlips;
    uint256 public touchHarvests;
    uint256 public touchMismatches;
    uint256 public gapTouches;

    constructor(
        Parameters p,
        Ledger l,
        Liquidator q,
        Pricer pr,
        MockFeed m,
        MockFeed s,
        MockFeed y,
        GovGraceYRate yr,
        address gov,
        address kp,
        address[3] memory us
    ) {
        (params, ledger, liquidator, pricer, med, spot, yfeed, yrate, governor, keeper, users) =
            (p, l, q, pr, m, s, y, yr, gov, kp, us);
        for (uint256 i; i < 3; ++i) {
            ids.push(ledger.positionId(us[i], ETH, 0));
            ids.push(ledger.positionId(us[i], YLD, 0));
        }
    }

    /// Set once by the test's setUp (a later fuzzed call is a no-op).
    function wire2(MockFeed ys, Redeemer rd) external {
        if (address(yspot) != address(0)) return;
        yspot = ys;
        redeemer = rd;
    }

    // ------------------------------------------------------------------ borrower actions

    /// Borrow close to the line: 90-100% of what the borrow price allows (positions that a harsher number would flip).
    function borrow(uint256 who, bool yld, uint256 frac) external {
        address u = users[who % 3];
        bytes32 ilk = yld ? YLD : ETH;
        uint256 id = ledger.positionId(u, ilk, 0);
        uint256 coll = yld ? 100e18 : 10e18;
        Pricer.Quote memory q = pricer.quote(ilk);
        if (!q.borrowable) return;
        uint256 total = (ledger.position(id).collateral + coll) * q.borrow / 1e18 * 1e18 / params.storedRisk(ilk).mat;
        total = total * bound(frac, 9_000, 9_950) / 10_000;
        uint256 d = ledger.debtOf(id);
        if (total <= d + 200e18) return;
        Adjust memory a = Adjust(int256(coll), int256(total - d - 100e18), 0.05e18, 0, 0, false, type(uint256).max, address(0));
        vm.prank(u);
        try ledger.open(ilk, 0, a) {
            uint32 v = ledger.position(id).version;
            ghosts[id] = Ghost(params.boundRisk(ilk, v), 0, true);
            ++borrows;
        } catch {}
    }

    function repay(uint256 who, bool yld, uint256 frac) external {
        address u = users[who % 3];
        uint256 id = ledger.positionId(u, yld ? YLD : ETH, 0);
        uint256 d = ledger.debtOf(id);
        if (d == 0) return;
        uint256 amount = d * bound(frac, 1, 100) / 100;
        vm.prank(u);
        try ledger.repayFor(id, amount) {} catch {}
    }

    // ------------------------------------------------------------------ the market

    function price(uint256 m, uint256 gapBps, bool below) external {
        m = bound(m, 1_700e18, 2_300e18);
        uint256 g = m * (gapBps % 4 == 0 ? 0 : bound(gapBps, 0, 2500)) / 10_000; // a quarter of moves agree exactly
        med.set(m);
        spot.set(below ? m - g : m + g);
        uint256 y = bound(m / 20, 75e18, 125e18);
        yfeed.set(y);
        uint256 gy = Math.mulDiv(y, g, m);
        yspot.set(below ? y - gy : y + gy); // YLD's legs sit as far apart as ETH's
    }

    function yieldUp(uint256 bps) external {
        yrate.set(yrate.rate() * (10_000 + bound(bps, 0, 500)) / 10_000);
    }

    function warp(uint256 dt) external {
        vm.warp(vm.getBlockTimestamp() + bound(dt, 1, 3 days));
        med.set(med.value());
        spot.set(spot.value());
        yfeed.set(yfeed.value());
        yspot.set(yspot.value());
    }

    // ------------------------------------------------------------------ governance

    /// One field moved per proposal, either way, inside its bounds (the rules refuse what they refuse: caught).
    function proposeRisk(bool yld, uint256 field, uint256 value) external {
        bytes32 ilk = yld ? YLD : ETH;
        ParametersBase.Risk memory r = params.storedRisk(ilk);
        field = field % (yld ? 5 : 4);
        if (field == 0) r.skew = uint64(bound(value, 0.005e18, 0.25e18));
        else if (field == 1) r.mat = uint64(bound(value, uint256(r.chop) + 1e18, 1.8e18));
        else if (field == 2) r.chop = uint64(bound(value, 0.02e18, Math.min(0.25e18, r.mat - 1e18)));
        else if (field == 3) r.dust = uint128(bound(value, 50e18, 2 * uint256(r.dust)));
        else r.yieldFee = uint64(bound(value, 0, 0.25e18));
        bytes memory pl = abi.encode(params.SET_RISK(), ilk, r);
        vm.prank(governor);
        try Gov.tlOf(address(params)).queue(address(params), pl) {} catch {}
    }

    /// A skew RAISE on either type (the change whose bound and stored quotes differ for a week: the case I3/I4 look at).
    function proposeSkewRaise(bool yld, uint256 value) external {
        bytes32 ilk = yld ? YLD : ETH;
        ParametersBase.Risk memory r = params.storedRisk(ilk);
        if (r.skew >= 0.24e18) return;
        r.skew = uint64(bound(value, uint256(r.skew) + 0.01e18, 0.25e18));
        bytes memory pl = abi.encode(params.SET_RISK(), ilk, r);
        vm.prank(governor);
        try Gov.tlOf(address(params)).queue(address(params), pl) {} catch {}
    }

    function proposeTarget(uint256 seed) external {
        uint64 b = seed % 4 == 0 ? 0 : uint64(bound(seed, 0.05e18, 0.5e18));
        bytes memory pl = abi.encode(params.SET_TARGET(), ETH, b);
        vm.prank(governor);
        try Gov.tlOf(address(params)).queue(address(params), pl) {} catch {}
    }

    /// A stranger applies a matured change at a moment of its choosing (I2 checked in the same block).
    function apply_(bool target) external {
        uint8 kind = target ? 22 : 1;
        bool[] memory was = new bool[](ids.length);
        for (uint256 i; i < ids.length; ++i) {
            (bool ok, bool priced) = ledger.healthy(ids[i]);
            was[i] = ok && priced && ledger.debtOf(ids[i]) != 0;
        }
        Gov.asGov(address(params)); try Gov.tlOf(address(params)).execute(Gov.idOf(address(params), kind)) {
            ++applies;
            for (uint256 i; i < ids.length; ++i) {
                (bool ok,) = ledger.healthy(ids[i]);
                if (was[i] && !ok) ++applyFlips;
                Ghost storage g = ghosts[ids[i]];
                if (!g.set || g.harsherAt != 0) continue;
                bytes32 ilk = i % 2 == 0 ? ETH : YLD;
                ParametersCommon.LiqRisk memory n = params.boundRisk(ilk, params.riskVersion(ilk));
                if (_harsher(n, g.rec)) g.harsherAt = block.timestamp;
            }
        } catch {}
    }

    // ------------------------------------------------------------------ a stranger's touches (I3)

    /// A stranger settles positions it does not own: harvest (YLD), repayFor 1 wei, addFor 1 wei, or a redemption of
    /// 1 imdUSD by the keeper (which harvests the positions it visits). Health of every position is read before and after.
    function strangerTouch(uint256 who, uint256 kind) external {
        uint256 i = bound(who, 0, ids.length - 1);
        uint256 id = ids[i];
        bytes32 ilk = i % 2 == 0 ? ETH : YLD;
        bool[] memory was = new bool[](ids.length);
        for (uint256 j; j < ids.length; ++j) {
            (bool ok, bool priced) = ledger.healthy(ids[j]);
            was[j] = ok && priced && ledger.debtOf(ids[j]) != 0;
        }
        (uint256 dExp, bool gap) = _boundView(i % 2 == 0 ? ETH : YLD, id);
        kind = kind % 4;
        bool done;
        if (kind == 0) {
            uint256[] memory one = new uint256[](1);
            one[0] = id;
            vm.prank(stranger);
            try ledger.harvest(YLD, one) {
                done = true;
                ++touchHarvests;
            } catch {}
        } else if (kind == 1) {
            vm.prank(keeper);
            try ledger.repayFor(id, 1) {
                done = true;
            } catch {}
        } else if (kind == 2) {
            vm.prank(stranger);
            try ledger.addFor(id, 1, false) {
                done = true;
            } catch {}
        } else {
            vm.prank(keeper);
            try redeemer.redeem(ilk, 1e18, 1e18, 6, 0) {
                done = true;
            } catch {}
        }
        if (!done) return;
        ++touches;
        if (gap) ++gapTouches;
        if (kind < 3) {
            // I4: the touch's harvest lands exactly on the bound view (repayFor also takes its 1 wei)
            uint256 want = kind == 1 && dExp != 0 ? dExp - 1 : dExp;
            uint256 got = ledger.debtOf(id);
            if (got > want + 2 || want > got + 2) ++touchMismatches;
        }
        for (uint256 j; j < ids.length; ++j) {
            (bool ok,) = ledger.healthy(ids[j]);
            if (was[j] && !ok) ++touchFlips;
        }
    }

    // ------------------------------------------------------------------ liquidation

    /// A keeper tries every position (the reach of one call is the whole book).
    function liquidate() external {
        for (uint256 i; i < ids.length; ++i) _liquidate(i);
    }

    function _liquidate(uint256 i) internal {
        uint256 id = ids[i];
        bytes32 ilk = i % 2 == 0 ? ETH : YLD;
        if (ledger.debtOf(id) == 0) return;
        Ghost storage g = ghosts[id];
        bool graced = g.set && (g.harsherAt == 0 || block.timestamp < g.harsherAt + params.RISK_GRACE())
            && _healthyUnder(ilk, id, g.rec);
        if (graced) ++gracedChecks;
        vm.prank(keeper);
        try liquidator.liquidate(id) {
            ++liquidations;
            if (graced) ++gracedLiquidations;
        } catch {}
    }

    // ------------------------------------------------------------------ the handler's own arithmetic

    /// The debt the position's pending harvest leaves at its BOUND record (the quote at the bound skew, the bound yieldFee),
    /// and whether the STORED quote prices that harvest differently right now (a skew gap with yield pending).
    function _boundView(bytes32 ilk, uint256 id) internal view returns (uint256 debt, bool gap) {
        LedgerCommon.Position memory p = ledger.position(id);
        debt = ledger.debtOf(id);
        if (ilk != YLD || debt == 0 || p.collateral == 0) return (debt, false);
        ParametersCommon.LiqRisk memory rec = params.boundRisk(ilk, p.version);
        Pricer.Quote memory q = pricer.quoteAt(ilk, rec.skew);
        uint256 rateNow = yrate.rate();
        uint256 mark = p.yieldMark;
        if (!q.priced || mark == 0 || rateNow <= mark) return (debt, false);
        gap = pricer.quote(ilk).low != q.low;
        uint256 ys = Math.mulDiv(p.collateral, rateNow - mark, rateNow);
        uint256 net = Math.mulDiv(Math.mulDiv(ys, q.low, 1e18), 1e18 - rec.yieldFee, 1e18);
        debt -= Math.min(net, debt);
    }

    function _harsher(ParametersCommon.LiqRisk memory n, ParametersCommon.LiqRisk memory v) internal pure returns (bool) {
        return n.mat > v.mat || n.chop > v.chop || n.skew > v.skew || n.yieldFee > v.yieldFee || n.dust > v.dust
            || (v.buffer != 0 && (n.buffer == 0 || n.buffer > v.buffer));
    }

    /// Health under `rec` after the pending harvest at rec.yieldFee, priced at the quote for rec.skew (Ledger._afterHarvest,
    /// _yieldTake and _healthy, written out).
    function _healthyUnder(bytes32 ilk, uint256 id, ParametersCommon.LiqRisk memory rec) internal view returns (bool) {
        Pricer.Quote memory q = pricer.quoteAt(ilk, rec.skew);
        if (!q.priced) return false;
        LedgerCommon.Position memory p = ledger.position(id);
        uint256 coll = p.collateral;
        uint256 debt = ledger.debtOf(id);
        if (ilk == YLD && debt != 0 && coll != 0) {
            uint256 rateNow = yrate.rate();
            uint256 mark = p.yieldMark;
            if (mark != 0 && rateNow > mark) {
                uint256 ys = Math.mulDiv(coll, rateNow - mark, rateNow);
                uint256 net = Math.mulDiv(Math.mulDiv(ys, q.low, 1e18), 1e18 - rec.yieldFee, 1e18);
                uint256 credit = Math.min(net, debt);
                uint256 taken = credit == net ? ys : Math.mulDiv(ys, credit, net, Math.Rounding.Ceil);
                if (credit != 0) (coll, debt) = (coll - taken, debt - credit);
            }
        }
        if (debt == 0) return true;
        return Math.mulDiv(coll, q.low, 1e18) >= Math.mulDiv(debt, rec.mat, 1e18, Math.Rounding.Ceil);
    }
}

contract GovGraceInvariants is System {
    bytes32 internal constant ETH = "ETH";
    bytes32 internal constant YLD = "YLD";
    bytes32 internal constant FND = "FND";
    GovGraceHandler internal handler;

    function setUp() public {
        vm.warp(1_800_000_000);
        MockERC20 weth = new MockERC20("WETH", 18);
        MockERC20 ytok = new MockERC20("YLD", 18);
        MockERC20 ftok = new MockERC20("FND", 18);
        MockFeed med = new MockFeed(2000e18);
        MockFeed spot = new MockFeed(2000e18);
        MockFeed yfeed = new MockFeed(100e18);
        MockFeed yspot = new MockFeed(100e18);
        MockFeed ffeed = new MockFeed(1e18);
        med.setMaxAge(3650 days);
        spot.setMaxAge(3650 days);
        yfeed.setMaxAge(3650 days);
        yspot.setMaxAge(3650 days);
        ffeed.setMaxAge(3650 days);
        GovGraceYRate yrate = new GovGraceYRate();
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        _addIlk(ETH, address(weth), med, spot, address(0), address(0), true, _risk(1.4e18, 10_000_000e18));
        _addIlk(YLD, address(ytok), yfeed, yspot, address(yrate), address(0), true, _risk(1.4e18, 10_000_000e18));
        _addIlk(FND, address(ftok), ffeed, ffeed, address(0), address(0), true, _risk(1.4e18, 100_000_000e18));
        params.setGenesisTarget(ETH, 0.2e18);
        params.seal();
        address[3] memory us = [makeAddr("u0"), makeAddr("u1"), makeAddr("u2")];
        for (uint256 i; i < 3; ++i) {
            weth.mint(us[i], 1_000_000e18);
            ytok.mint(us[i], 1_000_000e18);
            vm.startPrank(us[i]);
            weth.approve(address(ledger), type(uint256).max);
            ytok.approve(address(ledger), type(uint256).max);
            vm.stopPrank();
        }
        // the keeper holds imdUSD borrowed against a type nothing moves
        address keeper = makeAddr("keeper");
        ftok.mint(keeper, 100_000_000e18);
        vm.startPrank(keeper);
        ftok.approve(address(ledger), type(uint256).max);
        ledger.open(FND, 0, Adjust(int256(100_000_000e18), int256(5_000_000e18), 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        vm.stopPrank();
        handler = new GovGraceHandler(params, ledger, liquidator, pricer, med, spot, yfeed, yrate, governor, keeper, us);
        handler.wire2(yspot, redeemer);
        // the stranger's addFor needs a few YLD wei
        address stranger = makeAddr("stranger");
        ytok.mint(stranger, 1_000_000);
        vm.prank(stranger);
        ytok.approve(address(ledger), type(uint256).max);
        targetContract(address(handler));
    }

    /// I1: no position healthy under the record it is graced on was liquidated inside its grace.
    /// forge-config: default.invariant.runs = 384
    /// forge-config: default.invariant.depth = 96
    function invariant_I1_noGracedLiquidation() public view {
        assertEq(handler.gracedLiquidations(), 0);
    }

    /// I2: no applyPending turned a healthy position unhealthy in its own block.
    /// forge-config: default.invariant.runs = 384
    /// forge-config: default.invariant.depth = 96
    function invariant_I2_applyNeverFlipsHealth() public view {
        assertEq(handler.applyFlips(), 0);
    }

    /// I3: no stranger's touch turned a healthy position unhealthy.
    /// forge-config: default.invariant.runs = 384
    /// forge-config: default.invariant.depth = 96
    function invariant_I3_strangerTouchNeverFlipsHealth() public view {
        assertEq(handler.touchFlips(), 0);
    }

    /// I4: every stranger's harvest, addFor and repayFor settled the pending yield exactly where the bound view put it.
    /// forge-config: default.invariant.runs = 384
    /// forge-config: default.invariant.depth = 96
    function invariant_I4_strangerHarvestLandsOnTheBoundView() public view {
        assertEq(handler.touchMismatches(), 0);
    }

    /// Reach, per run (read with -vv): applies by the stranger, liquidations that landed, liquidation attempts on graced
    /// positions (each one refused, or I1 fails).
    function afterInvariant() public {
        emit log_named_uint("borrows", handler.borrows());
        emit log_named_uint("applies", handler.applies());
        emit log_named_uint("liquidations", handler.liquidations());
        emit log_named_uint("graced attempts", handler.gracedChecks());
        emit log_named_uint("stranger touches", handler.touches());
        emit log_named_uint("stranger harvests", handler.touchHarvests());
        emit log_named_uint("touches inside a skew gap", handler.gapTouches());
    }
}
