// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {System} from "./System.sol";
import {MockERC20, MockFeed, MockLiveAggregator} from "./Mocks.sol";
import {StableModule} from "../../src/peg/StableModule.sol";
import {IStableModule, IYieldAdapter} from "../../src/peg/IStableModule.sol";
import {ERC4626Adapter} from "../../src/peg/ERC4626Adapter.sol";
import {IMinterHub} from "../../src/hub/IMinterHub.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {IFeed} from "../../src/interfaces/IFeed.sol";
import {Gov} from "./Gov.sol";

/// @notice A stablecoin whose issuer can freeze an account (USDC's `isBlacklisted`): a frozen account neither sends nor
/// receives.
contract FreezableStable is MockERC20 {
    mapping(address => bool) public isBlacklisted;
    bool public probeBroken;

    error Blacklisted();

    constructor(string memory n, uint8 d) MockERC20(n, d) {}

    function setFrozen(address a, bool on) external {
        isBlacklisted[a] = on;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (isBlacklisted[from] || isBlacklisted[to]) revert Blacklisted();
        super._update(from, to, value);
    }
}

/// @notice An ERC-4626 vault that can gain, lose, queue withdrawals (a cap on what leaves now), refuse them, or stop
/// answering its views.
contract TroubleVault is ERC4626 {
    uint256 public gate = type(uint256).max; // most assets that may leave now
    bool public stuck; // withdraw reverts although maxWithdraw says otherwise
    bool public blind; // views revert
    uint256 public shortBy; // withdraw pays the receiver this much less than asked (the shares for all of it burn)
    uint256 public unitMul = 1; // previewRedeem reports in the wrong units: x unitMul / unitDiv
    uint256 public unitDiv = 1;

    constructor(IERC20 asset_) ERC20("vShare", "vShare") ERC4626(asset_) {}

    function accrue(uint256 amount) external {
        MockERC20(asset()).mint(address(this), amount);
    }

    function lose(uint256 amount) external {
        IERC20(asset()).transfer(address(0xdead), amount);
    }

    function setGate(uint256 g) external {
        gate = g;
    }

    function setStuck(bool s) external {
        stuck = s;
    }

    function setBlind(bool b) external {
        blind = b;
    }

    function setShortBy(uint256 x) external {
        shortBy = x;
    }

    function setUnits(uint256 mul_, uint256 div_) external {
        (unitMul, unitDiv) = (mul_, div_);
    }

    function maxWithdraw(address owner) public view override returns (uint256) {
        uint256 m = super.maxWithdraw(owner);
        return m < gate ? m : gate;
    }

    function previewRedeem(uint256 shares) public view override returns (uint256) {
        require(!blind, "blind");
        return super.previewRedeem(shares) * unitMul / unitDiv;
    }

    function _withdraw(address caller, address receiver, address owner, uint256 assets, uint256 shares) internal override {
        require(!stuck, "stuck");
        if (gate != type(uint256).max) gate -= assets;
        if (shortBy == 0) return super._withdraw(caller, receiver, owner, assets, shares);
        if (caller != owner) _spendAllowance(owner, caller, shares);
        _burn(owner, shares);
        IERC20(asset()).transfer(receiver, assets - shortBy);
        IERC20(asset()).transfer(address(0xdead), shortBy);
    }
}

/// @notice The whole system plus a stable module with two legs: `usdc` (6 decimals, freezable, idle only) and `usds`
/// (18 decimals, a vault behind an ERC4626Adapter), at the spec's launch numbers. The module is row `MOD` of the hub.
abstract contract StableBase is System {
    using StableViews for StableModule;

    bytes32 constant ETH = "ETH";
    uint256 constant WAD = 1e18;
    uint128 constant CAP_USDC = 100_000e18;
    uint128 constant CAP_USDS = 50_000e18;
    uint128 constant TARGET = 25_000e18;
    uint64 constant FEE_MIN = 0.001e18;
    uint64 constant FEE_MAX = 0.005e18;
    uint64 constant MINT_FEE = 0.001e18;
    uint8 constant ADD_LEG = 0x00;
    uint8 constant SET_CAPS = 0x10;
    uint8 constant SET_CURVE = 0x20;
    uint8 constant SET_YIELD = 0x30;
    uint8 constant SET_BAND = 0x40;
    uint8 constant REOPEN = 0x50;

    FreezableStable usdc;
    MockERC20 usds;
    MockERC20 weth;
    MockFeed ethFeed;
    MockLiveAggregator usdcFeed;
    MockLiveAggregator usdsFeed;
    TroubleVault vault;
    ERC4626Adapter adapter;
    StableModule mod;
    uint256 modRow;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");
    address stranger = makeAddr("a stranger");

    function _legUsdc() internal view returns (IStableModule.LegConfig memory c) {
        c.stable = address(usdc);
        c.feed = address(usdcFeed);
        (c.maxAge, c.bandBps, c.reopenDelay) = (25 hours, 100, 6 hours);
        c.freezeSelector = bytes4(keccak256("isBlacklisted(address)"));
        (c.cap, c.dailyCap, c.target) = (CAP_USDC, CAP_USDC, TARGET);
        (c.feeMin, c.feeMax, c.mintFeeMax) = (FEE_MIN, FEE_MAX, MINT_FEE);
        (c.idleBps, c.idleFloor) = (2_500, 10_000e18);
    }

    function _legUsds(address adapter_) internal view returns (IStableModule.LegConfig memory c) {
        c.stable = address(usds);
        c.feed = address(usdsFeed);
        (c.maxAge, c.bandBps, c.reopenDelay) = (25 hours, 100, 6 hours);
        (c.cap, c.dailyCap, c.target) = (CAP_USDS, CAP_USDS, TARGET);
        (c.feeMin, c.feeMax, c.mintFeeMax) = (FEE_MIN, FEE_MAX, MINT_FEE);
        (c.adapter, c.yieldBps, c.idleBps, c.idleFloor, c.maxYieldBps) = (adapter_, 7_500, 2_500, 10_000e18, 2_000);
    }

    function _setUpStable() internal {
        vm.warp(1_800_000_000);
        weth = new MockERC20("WETH", 18);
        ethFeed = new MockFeed(2000e18);
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        _addIlk(ETH, address(weth), ethFeed, ethFeed, address(0), address(0), true, _risk(1.4e18, 10_000_000e18));
        params.seal();
        usdc = new FreezableStable("USDC", 6);
        usds = new MockERC20("USDS", 18);
        usdcFeed = new MockLiveAggregator(8, 1e8);
        usdsFeed = new MockLiveAggregator(8, 1e8);
        vault = new TroubleVault(IERC20(address(usds)));
        // The vault has other depositors (the adapter refuses a shallow vault, T11).
        usds.mint(address(this), 100_000_000e18);
        usds.approve(address(vault), type(uint256).max);
        vault.deposit(100_000_000e18, address(0xbeef));
        // The adapter is deployed first, for the module's predicted address (as the launch does).
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        adapter = new ERC4626Adapter(predicted, IERC4626(address(vault)));
        IStableModule.LegConfig[] memory legs = new IStableModule.LegConfig[](2);
        legs[0] = _legUsdc();
        legs[1] = _legUsds(address(adapter));
        mod = new StableModule(IERC20(address(usd)), IMinterHub(address(hub)), Gov.tl(governor), legs);
        require(address(mod) == predicted, "module address");
        modRow = _addSpoke(address(mod), 1_000_000e18, false);
        address[3] memory users = [alice, bob, carol];
        for (uint256 i; i < 3; ++i) {
            _fund(users[i]);
        }
    }

    function _fund(address who) internal {
        usdc.mint(who, 10_000_000e6);
        usds.mint(who, 10_000_000e18);
        weth.mint(who, 1_000_000e18);
        vm.startPrank(who);
        usdc.approve(address(mod), type(uint256).max);
        usds.approve(address(mod), type(uint256).max);
        usd.approve(address(mod), type(uint256).max);
        weth.approve(address(ledger), type(uint256).max);
        vm.stopPrank();
    }

    function _mint(address who, address stable, uint256 amountIn) internal returns (uint256 out) {
        vm.prank(who);
        return mod.mint(stable, amountIn, 0, who);
    }

    function _redeem(address who, address stable, uint256 amountIn) internal returns (uint256 out) {
        vm.prank(who);
        return mod.redeem(stable, amountIn, 0, who);
    }

    function _pass(uint256 dt) internal {
        vm.warp(vm.getBlockTimestamp() + dt);
    }

    function _propose(bytes memory payload) internal {
        vm.prank(governor);
        Gov.tlOf(address(mod)).queue(address(mod), payload);
    }

    function _govern(bytes memory payload) internal {
        _propose(payload);
        _pass(48 hours);
        Gov.exec(address(mod), abi.decode(payload, (uint8)));
    }

    /// @dev The Safe's route out of a vault that will not pay (the structure pass): cut the share at once, then SET_YIELD to
    /// NO adapter (48 h), which drops the record of whatever is still booked without calling the vault.
    function _dropVault(uint256 i) internal {
        StableModule.Leg memory l = mod.leg(i);
        vm.prank(governor);
        mod.lowerYield(i, 0);
        _govern(abi.encode(uint8(SET_YIELD | i), address(0), uint16(0), l.idleBps, l.idleFloor, l.maxYieldBps));
    }

    function _scale(address stable) internal view returns (uint256) {
        return stable == address(usdc) ? 1e12 : 1;
    }

    /// @dev P1 / P13 for one leg, in exact integers.
    function _backed(address stable) internal view returns (bool) {
        return mod.reserve(stable) * _scale(stable) >= mod.mintedOf(stable);
    }

    function _hubOutstanding() internal view returns (uint256 o) {
        (,,,,, o,,,) = hub.rows(modRow);
    }
}

/// @notice Views StableModule dropped to fit under EIP-170 after the wave-6 fixes (mintedOf, owned, exitFeeNow; then, after the
/// wave-6 swarm audit's fixes, reserve, liquid and settleLoss), recomputed from its remaining views for the tests:
/// `using StableViews for StableModule;` keeps `mod.mintedOf(s)`, `mod.reserve(s)`, `mod.liquid(s)` reading as before.
/// `reserve` / `liquid` mirror `_snap` (idle; the vault at min(booked, assets()); liquid min(liquid(), vault); a frozen idle
/// balance is not liquid); `settleLoss` pokes the first leg (poke settles the row with held imdUSD, then that leg's owned value).
library StableViews {
    function _snapV(StableModule m, address stable) private view returns (uint256 idle, uint256 vault, uint256 vl) {
        StableModule.Leg memory l = m.leg(m.legIndex(stable) - 1);
        idle = IERC20(stable).balanceOf(address(m));
        if (l.booked != 0) {
            try IYieldAdapter(l.adapter).assets() returns (uint256 v) {
                vault = v < l.booked ? v : l.booked;
                if (vault != 0) {
                    try IYieldAdapter(l.adapter).liquid() returns (uint256 q) {
                        vl = q < vault ? q : vault;
                    } catch {}
                }
            } catch {}
        }
    }

    function reserve(StableModule m, address stable) internal view returns (uint256) {
        (uint256 idle, uint256 vault,) = _snapV(m, stable);
        return idle + vault;
    }

    function liquid(StableModule m, address stable) internal view returns (uint256) {
        (uint256 idle,, uint256 vl) = _snapV(m, stable);
        bytes4 sel = m.leg(m.legIndex(stable) - 1).freezeSelector;
        if (sel != bytes4(0)) {
            (bool ok, bytes memory d) = stable.staticcall(abi.encodeWithSelector(sel, address(m)));
            if (ok && d.length >= 32 && abi.decode(d, (uint256)) == 1) idle = 0;
        }
        return idle + vl;
    }

    function settleLoss(StableModule m) internal returns (uint256 owed) {
        m.poke(m.leg(0).stable);
        (owed,) = m.hub().lossOf(address(m));
    }

    /// @dev `maxMint`, removed from the module for size (wave-7 panel-2 fixes), as it was.
    function maxMint(StableModule m, address stable) internal view returns (uint256 room) {
        if (!m.mintOpen(stable)) return 0;
        StableModule.Leg memory l = m.leg(m.legIndex(stable) - 1);
        room = m.hub().room(address(m));
        uint256 capRoom = l.cap > l.minted ? l.cap - l.minted : 0;
        if (capRoom < room) room = capRoom;
        (uint256 owed,) = m.hub().lossOf(address(m));
        uint256 held = m.usd().balanceOf(address(m));
        if (held > owed) room += held - owed;
        uint256 used = l.dayUsed;
        uint256 refill = uint256(l.dailyCap) * (block.timestamp - l.dayAt) / 1 days;
        used = used > refill ? used - refill : 0;
        uint256 dayRoom = l.dailyCap > used ? l.dailyCap - used : 0;
        if (dayRoom < room) room = dayRoom;
    }

    function mintedOf(StableModule m, address stable) internal view returns (uint256) {
        return m.leg(m.legIndex(stable) - 1).minted;
    }

    function owned(StableModule m, address stable) internal view returns (uint256) {
        StableModule.Leg memory l = m.leg(m.legIndex(stable) - 1);
        uint256 backed = reserve(m, stable) * 10 ** l.exp;
        return backed > l.minted ? backed - l.minted : 0;
    }

    function exitFeeNow(StableModule m, address stable) internal view returns (uint256) {
        StableModule.Leg memory l = m.leg(m.legIndex(stable) - 1);
        uint256 scale = 10 ** l.exp;
        uint256 liquidWad = liquid(m, stable) * scale;
        uint256 f1 = l.feeMax;
        uint256 f0 = reserve(m, stable) * scale < l.minted ? f1 : l.feeMin;
        uint256 t = l.target;
        return liquidWad >= t ? f0 : f1 - (f1 - f0) * liquidWad / t;
    }
}
