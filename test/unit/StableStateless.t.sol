// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {StableBase, StableViews} from "../utils/StableKit.sol";
import {MockERC20, MockLiveAggregator} from "../utils/Mocks.sol";
import {StableModule} from "../../src/peg/StableModule.sol";
import {IStableModule, IYieldAdapter} from "../../src/peg/IStableModule.sol";
import {TransientReentrancyGuard} from "../../src/TransientReentrancyGuard.sol";
import {Timelock} from "../../src/gov/Timelock.sol";
import {Gov} from "../utils/Gov.sol";

using StableViews for StableModule;

/// @notice A yield adapter that can do everything a vault can do wrong. It holds the stable itself (an honest read is its
/// balance). Views (`vmode`): honest, revert, answer under 32 bytes, burn all their gas, answer 0, answer 2^256 - 1.
/// `withdraw` (`wmode`): honest, revert, burn all its gas, pay one unit short, pay nothing, pay someone else, re-enter the
/// module, pay and then go blind (a flip inside the call). `deposit` (`dmode`): honest, revert, burn all its gas, lose it.
/// `withdrawals` / `deposits` count the calls that RETURNED; `cheated` counts the calls that returned without doing what
/// they were asked.
contract HostileAdapter is IYieldAdapter {
    uint8 internal constant V_HONEST = 0;
    uint8 internal constant V_REVERT = 1;
    uint8 internal constant V_SHORT = 2;
    uint8 internal constant V_BURN = 3;
    uint8 internal constant V_ZERO = 4;
    uint8 internal constant V_HUGE = 5;

    address public immutable asset;
    address public immutable module;
    uint8 public vmode;
    uint8 public wmode;
    uint8 public dmode;
    uint256 public withdrawals;
    uint256 public deposits;
    uint256 public cheated;
    uint256 public reentries; // module entry points that did NOT revert when called from inside `withdraw`
    uint256 public reentryTries;

    constructor(address asset_, address module_) {
        (asset, module) = (asset_, module_);
    }

    function set(uint8 v, uint8 w, uint8 d) external {
        (vmode, wmode, dmode) = (v, w, d);
    }

    function _read() internal view returns (uint256) {
        uint8 m = vmode;
        if (m == V_REVERT) revert("blind");
        if (m == V_SHORT) {
            assembly {
                mstore(0, 7)
                return(0, 31)
            }
        }
        if (m == V_BURN) {
            uint256 x;
            while (true) ++x;
        }
        if (m == V_ZERO) return 0;
        if (m == V_HUGE) return type(uint256).max;
        return IERC20(asset).balanceOf(address(this));
    }

    function assets() external view returns (uint256) {
        return _read();
    }

    function liquid() external view returns (uint256) {
        return _read();
    }

    function deposit(uint256 amount) external {
        require(msg.sender == module, "module");
        uint8 m = dmode;
        if (m == 1) revert("no deposits");
        if (m == 2) {
            uint256 x;
            while (true) ++x;
        }
        if (m == 3) {
            ++cheated;
            IERC20(asset).transfer(address(0xdead), amount);
        }
        ++deposits;
    }

    function withdraw(uint256 amount, address to) external {
        require(msg.sender == module, "module");
        uint8 m = wmode;
        if (m == 1) revert("stuck");
        if (m == 2) {
            uint256 x;
            while (true) ++x;
        }
        ++withdrawals;
        if (m == 3) {
            ++cheated;
            IERC20(asset).transfer(to, amount - 1);
            return;
        }
        if (m == 4) {
            ++cheated;
            return;
        }
        if (m == 5) {
            ++cheated;
            IERC20(asset).transfer(address(0xdead), amount);
            return;
        }
        if (m == 6) {
            StableModule md = StableModule(module);
            bytes[7] memory calls = [
                abi.encodeCall(md.redeem, (asset, 1e18, 0, address(this))),
                abi.encodeCall(md.mint, (asset, 1e18, 0, address(this))),
                abi.encodeCall(md.poke, (asset)),
                abi.encodeCall(md.rebalance, (asset)),
                abi.encodeCall(md.harvest, (asset)),
                abi.encodeCall(md.reportLoss, (1, 1)),
                abi.encodeCall(md.rebalance, (asset))
            ];
            for (uint256 i; i < calls.length; ++i) {
                ++reentryTries;
                (bool ok,) = module.call(calls[i]);
                if (ok) ++reentries;
            }
        }
        IERC20(asset).transfer(to, amount);
        if (m == 7) vmode = V_REVERT; // paid in full, then stops answering (the module reads it again after the pull)
    }
}

/// @notice THE STRUCTURE PASS: the stable module's vault path is stateless. The properties, each on every
/// route (mint, redeem inside idle, redeem past idle, poke, rebalance, harvest; the Safe's instant acts close, lowerCaps,
/// lowerYield, reportLoss; the governed kinds SET_CAPS, SET_CURVE, SET_BAND, REOPEN, SET_YIELD with new numbers, SET_YIELD
/// to no adapter, ADD_LEG), against HostileAdapter:
///  P1 no storage write of the module differs between "a vault call failed" and "that call was never made", other than the
///     transaction reverting. Stated so it can be tested:
///     (a) a failing withdraw / deposit: if the honest run of the same call uses it, the hostile run reverts and leaves
///         every stored word as it was; if the honest run does not use it, the hostile run is the honest run, word for word;
///     (b) a failing view (reverts, short answer, burns its gas) is the same as a view that answers 0, word for word;
///     (c) a call that returned never accepted a short, missing or misdirected payment (`cheated` stays 0).
///  P2 an exit the idle balance covers always lands, whatever the vault does, and never calls the vault.
///  P3 an exit takes exactly `amountIn` imdUSD, burns min(amountIn, minted), and pays at most amountIn / (1 + feeMin) of the
///     stable (and at least amountIn / (1 + feeMax) less rounding when the vault is honest); the vault never hands out more
///     than is booked; with an honest read R >= minted holds after every call that held before.
///  P4 a vault that works again needs no act of anyone: the leg's flags and vault settings are untouched by any number of
///     failed calls, nothing is queued or executed, and the same calls land.
///  P5 (gas limits) is test/unit/FixReviewD2StableGas.t.sol.
/// Reentrancy: every entry point called from inside the vault's withdraw reverts.
contract StableStatelessTest is StableBase {
    HostileAdapter h;
    address USDS;
    MockERC20 dai;
    uint256[7] ids; // matured operations: SET_CAPS, SET_CURVE, SET_BAND, REOPEN, SET_YIELD numbers, SET_YIELD none, ADD_LEG
    uint256 constant ROUTES = 18;
    uint256 queuedAtSetUp;

    function setUp() public {
        _setUpStable();
        USDS = address(usds);
        h = new HostileAdapter(USDS, address(mod));
        _govern(abi.encode(SET_YIELD | 1, address(h), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(2_000)));
        _mint(alice, USDS, 40_000e18);
        mod.rebalance(USDS); // idle 10,000, the adapter 30,000
        assertEq(usds.balanceOf(address(h)), 30_000e18);
        usds.mint(address(h), 300e18); // a gain to harvest
        // every governed kind queued and matured, so executing it is one call
        dai = new MockERC20("DAI", 18);
        MockLiveAggregator daiFeed = new MockLiveAggregator(8, 1e8);
        IStableModule.LegConfig memory c = _legUsds(address(0));
        (c.stable, c.feed, c.yieldBps) = (address(dai), address(daiFeed), 0);
        Timelock tl = Gov.tlOf(address(mod));
        vm.startPrank(governor);
        ids[0] = tl.queue(address(mod), abi.encode(SET_CAPS | 1, uint128(200_000e18), uint128(200_000e18)));
        ids[1] = tl.queue(address(mod), abi.encode(SET_CURVE | 1, uint128(30_000e18), uint64(0.002e18), uint64(0.006e18), uint64(0.002e18)));
        ids[2] = tl.queue(address(mod), abi.encode(SET_BAND | 1, address(usdsFeed), uint32(26 hours), uint16(150), uint32(3 hours), bytes4(0)));
        ids[3] = tl.queue(address(mod), abi.encode(REOPEN | 1));
        ids[4] = tl.queue(address(mod), abi.encode(SET_YIELD | 1, address(h), uint16(5_000), uint16(3_000), uint128(8_000e18), uint16(1_000)));
        ids[5] = tl.queue(address(mod), abi.encode(SET_YIELD | 1, address(0), uint16(0), uint16(2_500), uint128(10_000e18), uint16(0)));
        ids[6] = tl.queue(address(mod), abi.encode(ADD_LEG, c));
        vm.stopPrank();
        _pass(3 days);
        usdsFeed.set(1e8);
        usdcFeed.set(1e8);
        queuedAtSetUp = Gov.countOf(address(mod));
    }

    // ---------------------------------------------------------------- the routes

    function _route(uint256 r, uint256 x) internal view returns (address who, address target, bytes memory data) {
        r %= ROUTES;
        target = address(mod);
        if (r == 0) return (bob, target, abi.encodeCall(mod.mint, (USDS, bound(x, 1e18, 9_000e18), 0, bob)));
        if (r == 1) {
            uint256 idle = usds.balanceOf(address(mod));
            return (alice, target, abi.encodeCall(mod.redeem, (USDS, bound(x, 1e15, idle < 1e15 ? 1e15 : idle), 0, alice)));
        }
        if (r == 2) return (alice, target, abi.encodeCall(mod.redeem, (USDS, bound(x, 11_000e18, 35_000e18), 0, alice)));
        if (r == 3) return (stranger, target, abi.encodeCall(mod.poke, (USDS)));
        if (r == 4) return (stranger, target, abi.encodeCall(mod.rebalance, (USDS)));
        if (r == 5) return (stranger, target, abi.encodeCall(mod.harvest, (USDS)));
        if (r == 6) return (governor, target, abi.encodeCall(mod.close, (1)));
        if (r == 7) return (governor, target, abi.encodeCall(mod.lowerCaps, (1, uint128(bound(x, 0, 60_000e18)), uint128(bound(x >> 128, 0, 60_000e18)))));
        if (r == 8) return (governor, target, abi.encodeCall(mod.lowerYield, (1, uint16(bound(x, 0, 8_000)))));
        if (r == 9) return (governor, target, abi.encodeCall(mod.reportLoss, (1, bound(x, 0, 50_000e18))));
        if (r == 17) return (stranger, target, abi.encodeCall(mod.poke, (address(usdc))));
        // 10..16: a governed kind, executed by the Safe
        return (governor, address(Gov.tlOf(address(mod))), abi.encodeCall(Timelock.execute, (ids[r - 10])));
    }

    /// @dev Make the route's interesting branch reachable: the drop needs the share at 0; a deposit-branch rebalance needs
    /// idle above its buffer.
    function _prep(uint256 r, uint256 x) internal {
        r %= ROUTES;
        if (r == 15 || (r == 4 && x & 1 == 0)) {
            vm.prank(governor);
            mod.lowerYield(1, 0);
        } else if (r == 4) {
            _mint(bob, USDS, 9_000e18);
        }
    }

    function _run(uint256 r, uint256 x) internal returns (bool ok) {
        (address who, address target, bytes memory data) = _route(r, x);
        vm.prank(who);
        (ok,) = target.call{gas: 9_000_000}(data);
    }

    /// @dev Every word the module stores and every balance a route can move.
    function _state() internal view returns (bytes32) {
        (uint256 bad,) = hub.lossOf(address(mod));
        uint256 n = mod.legCount();
        bytes memory legs_;
        for (uint256 i; i < n; ++i) legs_ = abi.encode(legs_, mod.leg(i));
        return keccak256(
            abi.encode(
                legs_, bad, _hubOutstanding(), usd.totalSupply(), usd.balanceOf(address(mod)), usds.balanceOf(address(mod)),
                usds.balanceOf(address(h)), usd.balanceOf(alice), usds.balanceOf(alice), usd.balanceOf(bob), usds.balanceOf(bob),
                mod.legIndex(USDS), mod.legIndex(address(dai)), Gov.countOf(address(mod))
            )
        );
    }

    // ---------------------------------------------------------------- P1 (a), (c)

    /// A failing withdraw / deposit, every route. `wm` in 1..5 (revert, burn gas, one unit short, nothing, to someone else),
    /// `dm` in 1..3 (revert, burn gas, lose it).
    function testFuzz_P1_aFailingVaultCallRevertsOrWasNeverMade(uint256 r, uint256 x, uint8 wm, uint8 dm) public {
        wm = uint8(bound(wm, 1, 5));
        dm = uint8(bound(dm, 1, 3));
        _prep(r, x);
        bytes32 before = _state();
        // the honest twin: does this call use the vault's withdraw or deposit, and where does it end
        uint256 snap = vm.snapshotState();
        bool okH = _run(r, x);
        bytes32 stateH = _state();
        bool usedW = h.withdrawals() != 0;
        bool usedD = h.deposits() != 1; // one deposit was made in setUp
        vm.revertToState(snap);
        h.set(0, wm, dm);
        bool ok = _run(r, x);
        assertEq(h.cheated(), 0, "P1c: a call returned having accepted a short, missing or misdirected payment");
        if (usedW || usedD) {
            assertFalse(ok, "P1a: the call needed the failing vault call and did not revert");
            assertEq(_state(), before, "P1a: a reverted call wrote something");
        } else {
            assertEq(ok, okH, "P1a: a vault call that was never made changed whether the call lands");
            assertEq(_state(), stateH, "P1a: a vault call that was never made changed what the call writes");
        }
    }

    /// Not hollow: the routes that use the withdraw and the deposit exist, and so do routes that never touch the vault.
    function test_P1_routesAreNotHollow() public {
        uint256 usedW;
        uint256 usedD;
        uint256 landedNoVault;
        for (uint256 r; r < ROUTES; ++r) {
            for (uint256 x; x < 2; ++x) {
                uint256 snap = vm.snapshotState();
                _prep(r, x);
                bool ok = _run(r, x == 0 ? 20_000e18 : 20_000e18 + 1);
                if (h.withdrawals() != 0) ++usedW;
                else if (h.deposits() != 1) ++usedD;
                else if (ok) ++landedNoVault;
                vm.revertToState(snap);
            }
        }
        assertGe(usedW, 3, "redeem past idle and the withdraw branch of rebalance use the vault's withdraw");
        assertGe(usedD, 1, "the deposit branch of rebalance uses the vault's deposit");
        assertGe(landedNoVault, 20, "the other routes land without it");
    }

    // ---------------------------------------------------------------- P1 (b)

    /// A failing view is a view that answers 0: every route ends in the same place, word for word. `vm_` in 1..3.
    function testFuzz_P1_aFailingViewIsAViewAnsweringZero(uint256 r, uint256 x, uint8 vm_) public {
        vm_ = uint8(bound(vm_, 1, 3));
        _prep(r, x);
        uint256 snap = vm.snapshotState();
        h.set(4, 0, 0);
        bool ok0 = _run(r, x);
        bytes32 s0 = _state();
        vm.revertToState(snap);
        h.set(vm_, 0, 0);
        bool ok = _run(r, x);
        assertEq(ok, ok0, "P1b: a failing view and a view answering 0 differ in whether the call lands");
        assertEq(_state(), s0, "P1b: a failing view and a view answering 0 differ in what the call writes");
    }

    /// And a vault that cannot be read is never written about: no call under any view mode closes the leg, cuts the share,
    /// reports a loss or moves the leg's books, unless the same call does so with the vault never asked (the Safe's acts).
    function testFuzz_P1_nothingIsRecordedAboutAVaultThatDoesNotAnswer(uint256 seed, uint8 vm_) public {
        vm_ = uint8(bound(vm_, 1, 5));
        h.set(vm_, 0, 0);
        StableModule.Leg memory l0 = mod.leg(1);
        (uint256 bad0,) = hub.lossOf(address(mod));
        for (uint256 i; i < 12; ++i) {
            uint256 x = uint256(keccak256(abi.encode(seed, i)));
            uint256 r = x % 6; // the routes anyone can call on the vault leg
            _run(r, x >> 8);
        }
        StableModule.Leg memory l1 = mod.leg(1);
        (uint256 bad1,) = hub.lossOf(address(mod));
        assertEq(l1.halted, l0.halted, "closed by a call of anyone");
        assertEq(l1.yieldBps, l0.yieldBps, "the share was cut");
        assertEq(l1.adapter, l0.adapter);
        assertEq(bad1, bad0, "a loss was reported from a vault's read");
        if (vm_ != 5) assertEq(l1.booked, l0.booked, "the books moved while the vault answered nothing");
    }

    // ---------------------------------------------------------------- P2, P3

    /// P2 + P3: under every view mode and every withdraw mode, an exit the idle balance covers lands, never calls the
    /// vault's withdraw, takes exactly amountIn, burns min(amountIn, minted) and pays inside the fee curve's bounds.
    function testFuzz_P2_idleExitsAlwaysLand(uint256 x, uint8 vm_, uint8 wm) public {
        vm_ = uint8(bound(vm_, 0, 5));
        wm = uint8(bound(wm, 0, 7));
        h.set(vm_, wm, 0);
        uint256 idle = usds.balanceOf(address(mod));
        uint256 amountIn = bound(x, 1e15, idle);
        uint256 minted = mod.mintedOf(USDS);
        (uint256 usd0, uint256 got0, uint256 supply0) = (usd.balanceOf(alice), usds.balanceOf(alice), usd.totalSupply());
        vm.prank(alice);
        uint256 out = mod.redeem(USDS, amountIn, 0, alice); // must not revert
        assertEq(h.withdrawals(), 0, "P2: an exit idle covers called the vault");
        assertGt(out, 0);
        assertEq(usds.balanceOf(alice) - got0, out);
        assertEq(usd0 - usd.balanceOf(alice), amountIn, "P3: imdUSD taken != amountIn");
        uint256 burn = amountIn < minted ? amountIn : minted;
        assertEq(supply0 - usd.totalSupply(), burn, "P3: burned != min(amountIn, minted)");
        assertEq(mod.mintedOf(USDS), minted - burn);
        assertLe(out * (WAD + FEE_MIN) / WAD, amountIn + 1, "P3: paid more than amountIn / (1 + feeMin)");
        assertGe((out + 2) * (WAD + FEE_MAX) / WAD + 1, amountIn, "P3: paid less than amountIn / (1 + feeMax)");
        assertEq(usds.balanceOf(address(mod)), idle - out);
    }

    /// P3 over sequences: any routes under any modes, re-drawn before every call (a vault that flips between good and bad).
    /// After every call: nothing cheated was accepted; the vault never handed out more than was booked; read honestly,
    /// R >= minted; every exit that landed is inside the curve.
    function testFuzz_P3_sequencesUnderAFlippingVault(uint256 seed) public {
        for (uint256 i; i < 24; ++i) {
            uint256 x = uint256(keccak256(abi.encode(seed, i)));
            // deposit mode 3 (the vault loses the deposit) is a real outside loss: left out here (R >= minted is asserted)
            h.set(uint8(x % 6), uint8((x >> 8) % 8), uint8((x >> 16) % 3));
            uint256 r = (x >> 24) % ROUTES;
            if (r == 9 || r == 15) r = 3; // the Safe's loss report and the drop change what is owed by decision, not by a vault
            uint256 arg = x >> 32;
            uint256 booked0 = mod.leg(1).booked;
            uint256 inVault0 = usds.balanceOf(address(h));
            (uint256 usd0, uint256 got0) = (usd.balanceOf(alice), usds.balanceOf(alice));
            bool ok = _run(r, arg);
            assertEq(h.cheated(), 0, "a short, missing or misdirected payment was accepted");
            uint256 inVault1 = usds.balanceOf(address(h));
            if (inVault1 < inVault0) {
                // an EXIT never draws more than is booked; only a rebalance that leaves the vault brings home what it holds
                // beyond the books (a gain not yet recognised), into the module's own idle balance
                if (r != 4) {
                    assertLe(inVault0 - inVault1, booked0, "P3: an exit drew more from the vault than was booked");
                    assertEq(booked0 - mod.leg(1).booked, inVault0 - inVault1, "the books follow what came out");
                }
            }
            if (ok && (r == 1 || r == 2)) {
                uint256 paid = usd0 - usd.balanceOf(alice);
                uint256 out = usds.balanceOf(alice) - got0;
                assertGt(out, 0);
                assertLe(out * (WAD + FEE_MIN) / WAD, paid + 1, "P3: an exit paid more than its imdUSD buys");
                assertGe((out + 2) * (WAD + mod.leg(1).feeMax) / WAD + 1, paid, "P3: an exit paid less than amountIn / (1 + feeMax): a vault's flip was charged to the exiter");
            }
            // read honestly
            uint8 vmNow = h.vmode();
            h.set(0, h.wmode(), h.dmode());
            assertGe(mod.reserve(USDS), mod.mintedOf(USDS), "P1/P3: R < minted after a call");
            h.set(vmNow, h.wmode(), h.dmode());
        }
        assertEq(h.reentries(), 0, "an entry point was re-entered from the vault");
    }

    // ---------------------------------------------------------------- P4

    /// P4: any number of calls against a vault failing in any way, then it works again: the leg's flags and vault settings
    /// are what they were, nothing was queued or executed, and the calls that failed now land.
    function testFuzz_P4_aVaultThatRecoversNeedsNoAct(uint256 seed, uint8 vm_, uint8 wm, uint8 dm) public {
        vm_ = uint8(bound(vm_, 0, 5));
        wm = uint8(bound(wm, 1, 5));
        dm = uint8(bound(dm, 1, 2));
        h.set(vm_, wm, dm);
        StableModule.Leg memory l0 = mod.leg(1);
        for (uint256 i; i < 16; ++i) {
            uint256 x = uint256(keccak256(abi.encode(seed, i)));
            _run(x % 6, x >> 8); // mint, redeem inside idle, redeem past idle, poke, rebalance, harvest
        }
        h.set(0, 0, 0); // it works again
        StableModule.Leg memory l1 = mod.leg(1);
        assertEq(l1.halted, l0.halted, "P4: a failed vault call closed the leg");
        assertEq(l1.bandClosed, l0.bandClosed);
        assertEq(l1.yieldBps, l0.yieldBps, "P4: a failed vault call cut the share");
        assertEq(l1.adapter, l0.adapter);
        assertEq(Gov.countOf(address(mod)), queuedAtSetUp, "P4: governance acted");
        assertEq(h.cheated(), 0);
        assertTrue(mod.mintOpen(USDS), "P4: minting is not open again by itself");
        uint256 room = CAP_USDS - mod.mintedOf(USDS);
        if (room > 1_100e18) assertGt(_mint(bob, USDS, 1_000e18), 0);
        if (usd.balanceOf(alice) < 20_000e18) {
            uint256 bobHas = usd.balanceOf(bob);
            vm.prank(bob);
            usd.transfer(alice, bobHas);
            room = CAP_USDS - mod.mintedOf(USDS);
            if (room > 1e18) _mint(alice, USDS, room > 9_000e18 ? 9_000e18 : room - 1e18);
        }
        if (usd.balanceOf(alice) < 6_000e18) return; // the hostile phase's own exits used her imdUSD up: nothing left to exit with
        uint256 w0 = h.withdrawals();
        uint256 idle = usds.balanceOf(address(mod));
        if (idle + 5_000e18 > usd.balanceOf(alice)) idle = usd.balanceOf(alice) - 5_000e18;
        uint256 realIdle = usds.balanceOf(address(mod));
        uint256 out = _redeem(alice, USDS, idle + 5_000e18);
        if (out > realIdle) assertEq(h.withdrawals(), w0 + 1, "P4: an exit past idle does not draw on the vault again");
        else assertGt(out, 0);
        uint256 rest = usds.balanceOf(address(mod)) + 2_000e18; // past idle for sure: the vault is drawn on
        if (usd.balanceOf(alice) >= rest && usds.balanceOf(address(h)) > 3_000e18) {
            w0 = h.withdrawals();
            _redeem(alice, USDS, rest);
            assertEq(h.withdrawals(), w0 + 1, "P4: an exit past idle does not draw on the vault again");
        }
        try mod.rebalance(USDS) {} catch (bytes memory e) {
            assertEq(bytes4(e), StableModule.NothingToDo.selector, "P4: rebalance does not work again");
        }
        assertGe(mod.reserve(USDS), mod.mintedOf(USDS));
    }

    // ---------------------------------------------------------------- a flip inside one call

    /// The vault pays an exit in full and stops answering before the module reads it again (inside the same call). The
    /// exit is not paid less than its imdUSD buys: it reverts (WouldShort) or pays inside the curve. Nothing is recorded.
    function testFuzz_flipInsideAnExitIsNeverChargedToTheExiter(uint256 x) public {
        h.set(0, 7, 0);
        uint256 amountIn = bound(x, 11_000e18, 39_000e18);
        bytes32 before = _state();
        (uint256 usd0, uint256 got0) = (usd.balanceOf(alice), usds.balanceOf(alice));
        vm.prank(alice);
        (bool ok,) = address(mod).call(abi.encodeCall(mod.redeem, (USDS, amountIn, 0, alice)));
        if (!ok) {
            assertEq(_state(), before);
            return;
        }
        uint256 out = usds.balanceOf(alice) - got0;
        assertEq(usd0 - usd.balanceOf(alice), amountIn);
        assertGe((out + 2) * (WAD + FEE_MAX) / WAD + 1, amountIn, "the exiter paid for the vault's flip");
    }

    // ---------------------------------------------------------------- reentrancy

    function test_everyEntryPointIsClosedToTheVaultMidCall() public {
        h.set(0, 6, 0);
        usds.mint(address(h), 10e18);
        vm.prank(address(h));
        usds.approve(address(mod), type(uint256).max);
        uint256 out = _redeem(alice, USDS, 20_000e18); // pulls from the vault, which calls back into every entry point
        assertGt(out, 19_800e18, "the exit itself lands");
        assertEq(h.reentryTries(), 7);
        assertEq(h.reentries(), 0, "an entry point ran inside the vault's withdraw");
        vm.prank(governor);
        mod.lowerYield(1, 0);
        mod.rebalance(USDS); // the withdraw branch
        assertEq(h.reentryTries(), 14);
        assertEq(h.reentries(), 0);
    }

    // ---------------------------------------------------------------- the Safe's acts and the governed kinds

    /// The Safe's instant acts and every governed kind but SET_YIELD-with-new-numbers land identically whatever the vault
    /// does, and call neither its withdraw nor its deposit; SET_YIELD with new numbers only reads it (a failing read = 0).
    function testFuzz_safeActsAndGovernedKindsDoNotDependOnTheVault(uint256 r, uint256 x, uint8 vm_, uint8 wm, uint8 dm) public {
        r = 6 + r % 11; // routes 6..16
        vm_ = uint8(bound(vm_, 1, 5));
        wm = uint8(bound(wm, 1, 5));
        dm = uint8(bound(dm, 1, 3));
        _prep(r, x);
        uint256 snap = vm.snapshotState();
        if (r == 14) h.set(vm_ == 5 ? 5 : 4, 0, 0); // the twin of the one kind that reads: the same answer class
        bool okH = _run(r, x);
        bytes32 sH = _state();
        vm.revertToState(snap);
        h.set(vm_, wm, dm);
        bool ok = _run(r, x);
        assertEq(h.withdrawals(), 0, "a Safe act or a governed kind called the vault's withdraw");
        assertEq(h.deposits(), 1, "a Safe act or a governed kind called the vault's deposit");
        assertEq(ok, okH, "the vault changed whether a Safe act or a governed kind lands");
        assertTrue(ok || r >= 10, "an instant act of the Safe reverted");
        assertEq(_state(), sH, "the vault changed what a Safe act or a governed kind writes");
    }
}
