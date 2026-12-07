// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Test} from "forge-std/Test.sol";
import {System} from "../utils/System.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {ParametersBase} from "../../src/ParametersBase.sol";
import {Governed} from "../../src/Governed.sol";
import {Treasury, ICoverable} from "../../src/Treasury.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";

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
    // PROPERTY (P1, safe-instant-acts): the Safe's instant lower lands whichever side of a stranger's applyPending of the
    // pending raise it falls: it never reverts for that order, it ends at most at its own figure, and nothing is left pending
    // that would undo it. SIBLING ROUTES: lowerCap vs SET_CAP (the only lower with a guard relative to the value standing,
    // fixed here), lowerLine vs SET_RISK, lowerExoticMargin vs SET_EXOTIC_MARGIN, lowerUnbackedBrake vs SET_UNBACKED_BRAKE
    // (no relative guard: `>= current` is a no-op), disableSleeveIlk vs ADD_SLEEVE_ILK (cancels; the disable always lands).

    function _halted(uint256 low, uint256 raise) internal {
        vm.prank(governor);
        params.lowerCap(ETH, low);
        vm.prank(governor);
        params.propose(abi.encode(uint8(21), ETH, raise));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
    }

    /// M1 regression (econ F1 core): the Safe's repeated halt after a stranger applied the matured raise lands.
    function test_M1_strangerFirst_lowerCapLands() public {
        params.seal();
        _halted(1e18, 2000e18);
        vm.prank(stranger);
        params.applyPending(21);
        vm.prank(governor);
        params.lowerCap(ETH, 1e18);
        assertEq(params.cap(ETH), 1e18, "P1: the halt holds in both orders");
        (, uint256 eta) = params.pendingOf(21);
        assertEq(eta, 0);
    }

    /// The property over every order and figure: a lower the Safe built against the cap it saw (>= 1/100 of it) lands
    /// whether or not a stranger applied the raise first, at most at its figure, and nothing stays pending.
    function testFuzz_M1_lowerCapLandsInEveryOrder(uint256 low, uint256 raise, uint256 figure, bool strangerFirst, uint256 late)
        public
    {
        params.seal();
        low = bound(low, 1e12, 1000e18);
        raise = bound(raise, low + 1, 2000e18); // up to the live low (2,000): always a valid raise
        figure = bound(figure, low / 100 + 1, 10_000e18);
        _halted(low, raise);
        vm.warp(vm.getBlockTimestamp() + bound(late, 0, 14 days));
        if (strangerFirst) {
            vm.prank(stranger);
            params.applyPending(21);
        }
        vm.prank(governor);
        params.lowerCap(ETH, figure); // must not revert
        assertLe(params.cap(ETH), figure > low && !strangerFirst ? low : figure, "ends at most at the Safe's figure");
        if (!strangerFirst) assertEq(params.cap(ETH), figure < low ? figure : low, "order A: the raise is dropped");
        (, uint256 eta) = params.pendingOf(21);
        assertEq(eta, 0, "nothing left pending");
        // the unit guard still refuses a figure under 1/100 of the cap the Safe could have seen (the lower of the two)
        uint256 c = params.cap(ETH);
        if (c >= 200) {
            vm.prank(governor);
            vm.expectRevert(ParametersBase.OutOfBounds.selector);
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
        params.propose(abi.encode(uint8(1), ETH, r));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        if (strangerFirst) {
            vm.prank(stranger);
            params.applyPending(1);
        }
        vm.prank(governor);
        params.lowerLine(ETH, figure);
        assertEq(params.storedRisk(ETH).line, figure);
    }

    // ================================================================== FR2-1 (a review of the goal-2 fixes)
    // PROPERTY: lowerCap's unit guard (a lower under 1/100 of the reference is a unit error) measures against the cap the Safe
    // could see: the one that stood just before the last SET_CAP raise applied (a stranger may apply it in front of the Safe's
    // lower), or the cap standing. Never an older cap: the record is cleared when a new SET_CAP is proposed and by lowerCap.

    function _raiseApplied(uint256 to) internal {
        vm.prank(governor);
        params.propose(abi.encode(uint8(21), ETH, to));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vm.prank(stranger);
        params.applyPending(21);
    }

    /// FR2-1 regression: the review's proof inverted. Two raises with no lower between: the
    /// guard reads the cap before the LAST raise (100), not the oldest (1), so a lower to 1/200,000 of the cap is refused.
    function test_FR21_guardReadsTheCapBeforeTheLastRaise() public {
        params.seal();
        vm.prank(governor);
        params.lowerCap(ETH, 1e18);
        _raiseApplied(100e18);
        vm.warp(vm.getBlockTimestamp() + 90 days);
        _raiseApplied(2_000e18);
        assertEq(params.capBeforeRaise(ETH), 100e18, "the cap just before the last raise");
        vm.prank(governor);
        vm.expectRevert(ParametersBase.OutOfBounds.selector);
        params.lowerCap(ETH, 0.01e18);
        vm.prank(governor);
        params.lowerCap(ETH, 1e18); // 1/100 of the cap before the last raise: lands
        assertEq(params.cap(ETH), 1e18);
        assertEq(params.capBeforeRaise(ETH), 0);
    }

    /// FR2-1: a new SET_CAP proposed (alone or in a BATCH) clears the record: the Safe that proposed it saw the cap standing.
    function test_FR21_newRaiseProposedClearsTheRecord() public {
        params.seal();
        vm.prank(governor);
        params.lowerCap(ETH, 1e18);
        _raiseApplied(2e18);
        assertEq(params.capBeforeRaise(ETH), 1e18);
        vm.prank(governor);
        params.propose(abi.encode(uint8(21), ETH, uint256(4e18)));
        assertEq(params.capBeforeRaise(ETH), 0, "cleared at propose");
        vm.prank(governor);
        vm.expectRevert(ParametersBase.OutOfBounds.selector);
        params.lowerCap(ETH, 0.015e18); // under 1/100 of 2e18 (the cap the Safe saw when proposing)
        // a batch carrying a SET_CAP clears it too
        vm.prank(governor);
        params.cancel(21);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(governor);
        params.lowerCap(ETH, 1e18);
        _raiseApplied(2e18);
        bytes[] memory items = new bytes[](1);
        items[0] = abi.encode(uint8(21), ETH, uint256(4e18));
        vm.prank(governor);
        params.propose(abi.encode(uint8(17), items));
        assertEq(params.capBeforeRaise(ETH), 0, "cleared by a batched SET_CAP proposal");
    }

    /// FR2-1 over sequences of the Safe's proposals, cancels and lowers, a stranger's applies and time: the record is always the
    /// cap before the last applied raise (none since the last proposal or lower), and lowerCap lands iff its figure is non-zero
    /// and at least 1/100 of min(that cap, the cap standing).
    function testFuzz_FR21_guardReadsTheCapTheSafeCouldSee(uint256 seed) public {
        params.seal();
        vm.prank(governor);
        params.lowerCap(ETH, 1e18);
        uint256 seen; // model of capBeforeRaise
        uint256 lowers;
        for (uint256 i; i < 24; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 act = r % 6;
            r >>= 8;
            uint256 cur = params.cap(ETH);
            (, uint256 eta) = params.pendingOf(21);
            uint256 t = vm.getBlockTimestamp();
            if (act == 0) {
                if (eta != 0) continue;
                vm.prank(governor);
                params.propose(abi.encode(uint8(21), ETH, cur + 1 + r % cur)); // (cur, 2 cur]
                seen = 0;
            } else if (act == 1) {
                vm.warp(t + r % 20 days);
            } else if (act == 2) {
                if (eta == 0 || t < eta || t > eta + 14 days) continue;
                vm.prank(stranger);
                params.applyPending(21);
                seen = cur;
            } else if (act == 3 || act == 4) {
                uint256 ref = seen == 0 || cur < seen ? cur : seen;
                uint256 k = r % 4;
                uint256 f = k == 0 ? ref / 100 : k == 1 ? (ref / 100 == 0 ? 0 : ref / 100 - 1) : 1 + (r >> 8) % (2 * cur);
                bool expect = f != 0 && f >= ref / 100;
                vm.prank(governor);
                try params.lowerCap(ETH, f) {
                    assertTrue(expect, "landed under 1/100 of the cap the Safe could see");
                    seen = 0;
                    ++lowers;
                    if (params.cap(ETH) == 0) return;
                } catch (bytes memory e) {
                    assertFalse(expect, "refused a lower the Safe built against the cap it could see");
                    assertEq(bytes4(e), ParametersBase.OutOfBounds.selector);
                }
            } else {
                vm.prank(governor);
                params.cancel(21);
            }
            assertEq(params.capBeforeRaise(ETH), seen, "record = cap before the last applied raise");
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
        vm.expectRevert(ParametersBase.BadConfig.selector);
        params.propose(noHigh);
        bytes memory eoa = _addWithYield(makeAddr("eoa"));
        vm.prank(governor);
        vm.expectRevert(ParametersBase.BadConfig.selector);
        params.propose(eoa);
        bytes memory ok = _addWithYield(address(new D2HighRate()));
        vm.prank(governor);
        params.propose(ok);
    }

    function test_D2_genesisAddIlkRefusesAYieldSourceWithoutHighRate() public {
        ParametersBase.Config memory c = params.config(ETH);
        c.yieldRate = address(weth);
        ParametersBase.Risk memory r = params.risk(ETH);
        vm.expectRevert(ParametersBase.BadConfig.selector);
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
        ParametersBase.LiqRisk memory before = params.boundRisk(ETH, v);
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
            vm.expectRevert(ParametersBase.BadConfig.selector);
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
        t = new Treasury(GOV, IERC20(address(usd)), address(this));
        t.wire(ICoverable(address(l)));
        usd.mint(address(t), 600e18);
        other.mint(address(t), 600e18);
    }

    function _propose(address asset, uint256 amount) internal {
        vm.prank(GOV);
        t.propose(abi.encode(asset, TO, amount));
        vm.warp(vm.getBlockTimestamp() + 48 hours + 1);
    }

    /// TGE-1 regression (the merge's repro): the stranger's payout-first order no longer exists.
    function test_TGE1_strangerCannotApplyThePayoutAheadOfALiquidation() public {
        _propose(address(usd), 600e18);
        vm.prank(address(0xBAD));
        (bool ok,) = address(t).call(abi.encodeCall(Governed.applyPending, ()));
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
        (bool ok,) = address(t).call(abi.encodeCall(Governed.applyPending, ()));
        if (imdUSD) {
            if (actor != GOV || bookFirst) assertFalse(ok, "imdUSD left by a non-governor or over booked bad debt");
            else assertTrue(ok);
        } else {
            assertTrue(ok, "another asset stays anyone's to apply");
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
