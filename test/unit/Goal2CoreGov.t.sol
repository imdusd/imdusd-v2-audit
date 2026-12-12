// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ParametersCommon} from "../../src/common/ParametersCommon.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Test} from "forge-std/Test.sol";
import {System} from "../utils/System.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {ParametersBase} from "../../src/ParametersBase.sol";
import {Governed} from "../../src/Governed.sol";
import {Treasury, ICoverable} from "../../src/Treasury.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {Gov} from "../utils/Gov.sol";
import {Timelock} from "../../src/gov/Timelock.sol";

/// Goal audit 2 fixes, core half: M1 (lowerCap vs a stranger-applied raise), LRC-1 (setGenesisTarget
/// with debt), TGE-1 (the Treasury's imdUSD payout). Every test here was run on the code before the fix: the regressions FAIL there.
contract Goal2CoreGovTest is System {
    bytes32 constant ETH = "ETH";
    MockERC20 weth;
    MockFeed feed;
    address stranger = address(0xBEEF);
    address user = makeAddr("user");

    function setUp() public {
        vm.warp(1_800_000_000);
        weth = new MockERC20("WETH", 18);
        feed = new MockFeed(2000e18);
        feed.setMaxAge(3650 days);
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        _addIlk(ETH, address(weth), feed, feed, address(0), address(0), true, _risk(1.4e18, 10_000_000e18));
    }

    // ================================================================== M1
    // PROPERTY (P1, safe-instant-acts): the Safe's instant lower lands whatever a stranger did first (a stranger cannot land
    // the queued raise: only the Safe executes), it ends at most at its own figure, and with the batch's cancelAll nothing
    // is left queued that would undo it. SIBLING ROUTES: lowerCap vs SET_CAP (the only lower with a guard relative to the value standing,
    // fixed here), lowerLine vs SET_RISK, lowerExoticMargin vs SET_EXOTIC_MARGIN, lowerUnbackedBrake vs SET_UNBACKED_BRAKE
    // (no relative guard: `>= current` is a no-op), disableSleeveIlk vs ADD_SLEEVE_ILK (cancels; the disable always lands).

    function _halted(uint256 low, uint256 raise) internal {
        vm.prank(governor);
        params.lowerCap(ETH, low);
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(21), ETH, raise));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
    }

    /// M1, converted (the structure pass): a stranger cannot land the matured raise (refused), so the Safe's repeated
    /// halt meets the cap it read and lands. The pre-raise record (`capBeforeRaise`) that made the halt land AFTER a
    /// stranger's apply is gone: nobody but the Safe can put a raise in front of it.
    function test_M1_strangerCannotRaiseInFront_lowerCapLands() public {
        params.seal();
        _halted(1e18, 2000e18);
        Gov.strangerCannotExec(address(params), 21);
        assertEq(params.cap(ETH), 1e18, "a stranger raised the cap");
        Gov.clear(address(params)); // the Safe's batch: [timelock.cancelAll(params), lowerCap]
        vm.prank(governor);
        params.lowerCap(ETH, 1e18);
        assertEq(params.cap(ETH), 1e18, "P1: the halt holds");
        (, uint256 eta) = Gov.pendingOf(address(params), 21);
        assertEq(eta, 0);
    }

    /// The property over every figure and moment: a lower the Safe built against the cap standing (>= 1/100 of it) lands
    /// whatever a stranger tried first, ends at min(figure, the cap), and nothing stays queued.
    function testFuzz_M1_lowerCapLandsWhateverAStrangerTried(uint256 low, uint256 raise, uint256 figure, bool strangerTries, uint256 late)
        public
    {
        params.seal();
        low = bound(low, 1e12, 1000e18);
        raise = bound(raise, low + 1, 2000e18); // up to the live low (2,000): always a valid raise
        figure = bound(figure, low / 100 + 1, 10_000e18);
        _halted(low, raise);
        vm.warp(vm.getBlockTimestamp() + bound(late, 0, 7 days));
        if (strangerTries) Gov.strangerCannotExec(address(params), 21);
        Gov.clear(address(params)); // the Safe's batch: [timelock.cancelAll(params), lowerCap]
        vm.prank(governor);
        params.lowerCap(ETH, figure); // must not revert
        assertEq(params.cap(ETH), figure < low ? figure : low, "ends at min(the Safe's figure, the cap standing); the raise is withdrawn");
        (, uint256 eta) = Gov.pendingOf(address(params), 21);
        assertEq(eta, 0, "nothing left queued");
        // the unit guard still refuses a figure under 1/100 of the cap standing
        uint256 c = params.cap(ETH);
        if (c >= 200) {
            vm.prank(governor);
            vm.expectRevert(ParametersCommon.OutOfBounds.selector);
            params.lowerCap(ETH, c / 100 - 1);
        }
    }

    /// Sibling: lowerLine after a stranger applied a matured SET_RISK line raise lands at its figure.
    function testFuzz_M1_lowerLineLandsAfterAStrangersRaise(uint128 raiseTo, uint128 figure, bool strangerFirst) public {
        params.seal();
        ParametersBase.Risk memory r = params.storedRisk(ETH);
        raiseTo = uint128(bound(raiseTo, r.line + 1, uint256(r.line) * 2));
        figure = uint128(bound(figure, 0, r.line));
        r.line = raiseTo;
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(1), ETH, r));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        if (strangerFirst) {
            Gov.execNotBy(stranger, address(params), 1);
        }
        vm.prank(governor);
        params.lowerLine(ETH, figure);
        assertEq(params.storedRisk(ETH).line, figure);
    }

    // ================================================================== lowerCap's unit guard (the structure pass)
    // PROPERTY: lowerCap lands iff its figure is non-zero and at least 1/100 of the cap STANDING (a lower under it is a unit
    // error); it reads nothing else (no price, no record of an older cap). Only the Safe's own execute moves the cap up.
    // REPLACES the FR2-1 tests (the pre-raise record they pinned is removed): DELETED test_FR21_guardReadsTheCapBeforeTheLastRaise,
    // test_FR21_newRaiseProposedClearsTheRecord, testFuzz_FR21_guardReadsTheCapTheSafeCouldSee.

    function _raiseApplied(uint256 to) internal {
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(21), ETH, to));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.execNotBy(stranger, address(params), 21);
    }

    /// The Safe's own order: after ITS executed raise a halt figure built against the old cap is a unit error against the
    /// cap standing (refused); the halt lands in steps of at most 100x (the operator runbook, not public), or the Safe lowers before executing.
    function test_G2_guardReadsTheCapStanding() public {
        params.seal();
        vm.prank(governor);
        params.lowerCap(ETH, 1e18);
        _raiseApplied(100e18);
        vm.warp(vm.getBlockTimestamp() + 90 days);
        _raiseApplied(2_000e18);
        vm.startPrank(governor);
        vm.expectRevert(ParametersCommon.OutOfBounds.selector);
        params.lowerCap(ETH, 1e18); // 1/2,000 of the cap standing (it landed under the removed pre-raise record)
        params.lowerCap(ETH, 20e18); // exactly 1/100: lands
        assertEq(params.cap(ETH), 20e18);
        params.lowerCap(ETH, 1e18); // and the next step
        assertEq(params.cap(ETH), 1e18);
        vm.stopPrank();
    }

    /// Over sequences of the Safe's queues, cancels, executes and lowers, a stranger's refused attempts and time: lowerCap
    /// lands iff its figure is non-zero and at least 1/100 of the cap standing, and then the cap is min(figure, cap).
    function testFuzz_G2_guardReadsOnlyTheCapStanding(uint256 seed) public {
        params.seal();
        vm.prank(governor);
        params.lowerCap(ETH, 1e18);
        uint256 lowers;
        for (uint256 i; i < 24; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 act = r % 6;
            r >>= 8;
            uint256 cur = params.cap(ETH);
            (, uint256 eta) = Gov.pendingOf(address(params), 21);
            uint256 t = vm.getBlockTimestamp();
            if (act == 0) {
                if (eta != 0) continue;
                vm.prank(governor);
                Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(21), ETH, cur + 1 + r % cur)); // (cur, 2 cur]
            } else if (act == 1) {
                vm.warp(t + r % 20 days);
            } else if (act == 2) {
                if (eta == 0 || t < eta || t > eta + 7 days) continue;
                Gov.execNotBy(stranger, address(params), 21); // the stranger is refused, then the Safe executes
            } else if (act == 3 || act == 4) {
                uint256 k = r % 4;
                uint256 f = k == 0 ? cur / 100 : k == 1 ? (cur / 100 == 0 ? 0 : cur / 100 - 1) : 1 + (r >> 8) % (2 * cur);
                bool expect = f != 0 && f >= cur / 100;
                vm.prank(governor);
                try params.lowerCap(ETH, f) {
                    assertTrue(expect, "landed under 1/100 of the cap standing");
                    assertEq(params.cap(ETH), f < cur ? f : cur);
                    ++lowers;
                    if (params.cap(ETH) == 0) return;
                } catch (bytes memory e) {
                    assertFalse(expect, "refused a lower at or over 1/100 of the cap standing");
                    assertEq(bytes4(e), ParametersCommon.OutOfBounds.selector);
                    assertEq(params.cap(ETH), cur);
                }
            } else {
                vm.prank(governor);
                Gov.cancel(address(params), 21);
            }
        }
    }


    // ================================================================== FR2-D2 (a review of the goal-2 fixes)
    // PROPERTY: a type's yield source answers highRate() (every harvest reads it via LedgerBase._freshMark); ADD_ILK and the
    // genesis addIlk refuse one that does not, so no approved source can brick its type.

    function _addWithYield(address src) internal view returns (bytes memory) {
        ParametersBase.Config memory c = params.config(ETH);
        c.yieldRate = src;
        return abi.encode(params.ADD_ILK(), bytes32("ETH-Y"), c, params.risk(ETH));
    }

    function test_D2_addIlkRefusesAYieldSourceWithoutHighRate() public {
        params.seal();
        bytes memory noHigh = _addWithYield(address(weth)); // a contract without highRate()
        vm.prank(governor);
        vm.expectRevert(ParametersCommon.BadConfig.selector);
        Gov.tlOf(address(params)).queue(address(params), noHigh);
        bytes memory eoa = _addWithYield(makeAddr("eoa"));
        vm.prank(governor);
        vm.expectRevert(ParametersCommon.BadConfig.selector);
        Gov.tlOf(address(params)).queue(address(params), eoa);
        bytes memory ok = _addWithYield(address(new D2HighRate()));
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), ok);
    }

    function test_D2_genesisAddIlkRefusesAYieldSourceWithoutHighRate() public {
        ParametersBase.Config memory c = params.config(ETH);
        c.yieldRate = address(weth);
        ParametersBase.Risk memory r = params.risk(ETH);
        vm.expectRevert(ParametersCommon.BadConfig.selector);
        params.addGenesisIlk("ETH-Y", c, r);
    }

    // ================================================================== LRC-1
    // PROPERTY (P1, liq-record-core): an open position's bound liquidation record changes only through a new version (with
    // RISK_GRACE when harsher). SIBLING ROUTES writing a version record: SET_RISK / SET_TARGET (versioned, `_version`), ADD_ILK /
    // addIlk (a new type: no positions), setGenesisTarget (in place: refused with debt, fixed here); readers: boundRisk.

    function _openPreSeal() internal returns (uint256 id) {
        params.setGenesisTarget(ETH, 0.2e18);
        weth.mint(user, 10e18);
        vm.startPrank(user);
        weth.approve(address(ledger), type(uint256).max);
        ledger.open(ETH, 0, Adjust(int256(10e18), int256(14_000e18), 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        vm.stopPrank();
        id = ledger.positionId(user, ETH, 0);
    }

    function test_LRC1_genesisTargetRefusedOnceTheTypeHasDebt() public {
        uint256 id = _openPreSeal();
        uint32 v = ledger.position(id).version;
        ParametersCommon.LiqRisk memory before = params.boundRisk(ETH, v);
        (bool ok,) = address(params).call(abi.encodeCall(params.setGenesisTarget, (ETH, uint64(0))));
        assertFalse(ok, "the wirer's in-place rewrite is refused");
        assertEq(params.boundRisk(ETH, v).buffer, before.buffer, "bound buffer unchanged (P1)");
    }

    function testFuzz_LRC1_genesisTargetLandsOnlyWithNoDebt(uint64 b1, uint64 b2, bool open) public {
        b1 = uint64(bound(b1, 0, params.MAX_TARGET_BUFFER()));
        b2 = uint64(bound(b2, 0, params.MAX_TARGET_BUFFER()));
        params.setGenesisTarget(ETH, b1);
        if (open) {
            weth.mint(user, 10e18);
            vm.startPrank(user);
            weth.approve(address(ledger), type(uint256).max);
            ledger.open(ETH, 0, Adjust(int256(10e18), int256(5_000e18), 0.05e18, 0, 0, false, type(uint256).max, address(0)));
            vm.stopPrank();
            vm.expectRevert(ParametersCommon.BadConfig.selector);
            params.setGenesisTarget(ETH, b2);
            assertEq(params.boundRisk(ETH, 0).buffer, b1);
        } else {
            params.setGenesisTarget(ETH, b2);
            assertEq(params.boundRisk(ETH, 0).buffer, b2);
        }
    }
}

// ====================================================================== TGE-1
// PROPERTY (P1, treasury-guard; intent Treasury.sol: "cover keeps first call on this balance"): no account but the governor
// chooses a moment at which Treasury imdUSD leaves other than as cover. SIBLING ROUTES (every outflow of Treasury imdUSD):
// coverBadDebt (the cover itself), the timelocked payout `_apply` (anyone applied it: fixed, governor-applied), retireReserve
// (governor since audit wave 2), payNote (the notes contract for a matured note's holder: stated, the holder's own claim),
// the house Treasury's allowance to its Ledger (pulled only from msg.sender in cover/retire). Every other asset and owed
// collateral stays appliable by anyone.

contract G2Tok is ERC20 {
    constructor() ERC20("imdUSD", "imdUSD") {}

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }

    function burn(address f, uint256 a) external {
        _burn(f, a);
    }
}

/// Core Ledger stand-in (cover / retire as src/Ledger.sol), as the merge's TGE-1 repro.
contract G2Ledger {
    G2Tok public token;
    uint256 public totalBadDebt;
    uint128 public bad;
    uint256 public reserveBacked = type(uint128).max;
    mapping(address => uint256) public owedToTreasury;

    constructor(G2Tok t) {
        token = t;
    }

    function book(uint128 b) external {
        bad += b;
        totalBadDebt += b;
    }

    function ilkState(bytes32) external view returns (uint128, uint128, uint256, uint64, uint128) {
        return (0, 0, 0, 0, bad);
    }

    function cover(bytes32, uint256 a) external {
        if (a > bad) a = bad;
        bad -= uint128(a);
        totalBadDebt -= a;
        token.burn(msg.sender, a);
    }

    function retire(uint256 a) external {
        reserveBacked -= a;
        token.burn(msg.sender, a);
    }

    function payOwed(address, address, uint256) external {}
}

contract Goal2CoreTreasuryTest is Test {
    G2Tok usd;
    G2Tok other;
    G2Ledger l;
    Treasury t;
    address constant GOV = address(0x5AFE);
    address constant TO = address(0xA11CE);

    function setUp() public {
        vm.warp(1_800_000_000);
        usd = new G2Tok();
        other = new G2Tok();
        l = new G2Ledger(usd);
        t = new Treasury(Gov.tl(GOV), IERC20(address(usd)), address(this));
        t.wire(ICoverable(address(l)));
        usd.mint(address(t), 600e18);
        other.mint(address(t), 600e18);
    }

    function _propose(address asset, uint256 amount) internal {
        vm.prank(GOV);
        Gov.tlOf(address(t)).queue(address(t), abi.encode(asset, TO, amount));
        vm.warp(vm.getBlockTimestamp() + 48 hours + 1);
    }

    /// TGE-1 regression (the merge's repro): the stranger's payout-first order no longer exists.
    function test_TGE1_strangerCannotApplyThePayoutAheadOfALiquidation() public {
        _propose(address(usd), 600e18);
        vm.prank(address(0xBAD));
        (bool ok,) = address(Gov.tlOf(address(t))).call(abi.encodeCall(Timelock.execute, (Gov.idOf(address(t)))));
        l.book(500e18);
        t.coverBadDebt("A");
        assertFalse(ok, "a stranger applies no imdUSD payout");
        assertEq(l.totalBadDebt(), 0, "cover keeps first call on the Treasury's imdUSD in every order");
    }

    /// The property over orders and actors: whoever applies and whenever, Treasury imdUSD leaves (other than as cover) only
    /// when the governor applies, never while bad debt is booked; other assets stay anyone's to apply.
    function testFuzz_TGE1_onlyTheGovernorSpendsTheCover(uint8 actorSeed, bool imdUSD, bool bookFirst, uint96 bad) public {
        address asset = imdUSD ? address(usd) : address(other);
        _propose(asset, 600e18);
        address actor = actorSeed % 3 == 0 ? GOV : actorSeed % 3 == 1 ? address(0xBAD) : TO;
        if (bookFirst) l.book(uint128(bound(bad, 1, 1000e18)));
        uint256 before = usd.balanceOf(address(t));
        vm.prank(actor);
        (bool ok,) = address(Gov.tlOf(address(t))).call(abi.encodeCall(Timelock.execute, (Gov.idOf(address(t)))));
        if (imdUSD) {
            if (actor != GOV || bookFirst) assertFalse(ok, "imdUSD left by a non-governor or over booked bad debt");
            else assertTrue(ok);
        } else {
            assertEq(ok, actor == GOV, "the structure pass: every payout lands only when the governor executes it");
            assertEq(usd.balanceOf(address(t)), before);
        }
        if (!ok) assertEq(usd.balanceOf(address(t)), before);
    }
}

/// A yield source that answers highRate() (FR2-D2 tests).
contract D2HighRate {
    function highRate() external pure returns (uint256) {
        return 0;
    }
}
