// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC3156FlashBorrower} from "@openzeppelin/contracts/interfaces/IERC3156FlashBorrower.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PegRouter} from "./PegSystem.sol";
import {FreezableStable, TroubleVault, StableViews} from "./StableKit.sol";
import {MockERC20, MockFeed, MockLiveAggregator} from "./Mocks.sol";
import {StableModule} from "../../src/peg/StableModule.sol";
import {PegHook} from "../../src/peg/PegHook.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {Ledger} from "../../src/Ledger.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {Gov} from "./Gov.sol";

using StableViews for StableModule;

/// @notice The flash-loan actor: borrows imdUSD for one transaction and cycles it module -> stable -> (module | pool) ->
/// imdUSD, optionally through a core redemption, then repays. It keeps its own tally of what it paid the module and what
/// the module paid it.
contract FlashCycler is IERC3156FlashBorrower {
    ImdUSD immutable usd;
    StableModule immutable mod;
    PegRouter immutable router;
    Redeemer immutable redeemer;
    address immutable handler;
    PoolKey key;
    bool stableIsToken0;

    /// @dev Value the cycler paid into the module and got out of it, in 18 decimals with every unit at 1.
    uint256 public paidIn;
    uint256 public gotOut;

    constructor(ImdUSD usd_, StableModule mod_, PegRouter router_, Redeemer redeemer_, PoolKey memory key_, bool s0) {
        (usd, mod, router, redeemer, handler) = (usd_, mod_, router_, redeemer_, msg.sender);
        (key, stableIsToken0) = (key_, s0);
    }

    function approve(address token) external {
        IERC20(token).approve(address(mod), type(uint256).max);
        IERC20(token).approve(address(router), type(uint256).max);
        usd.approve(address(mod), type(uint256).max);
    }

    function go(uint256 amount, address stable, uint256 scale, uint8 route) external {
        require(msg.sender == handler);
        usd.flashLoan(this, address(usd), amount, abi.encode(stable, scale, route));
    }

    function onFlashLoan(address, address, uint256 amount, uint256, bytes calldata data) external returns (bytes32) {
        (address stable, uint256 scale, uint8 route) = abi.decode(data, (address, uint256, uint8));
        // 1. imdUSD -> stable through the module.
        try mod.redeem(stable, amount, 0, address(this)) returns (uint256 out) {
            paidIn += amount;
            gotOut += out * scale;
            // 2. back to imdUSD: the module again, or the pool (the quote token only), in two slices.
            if (route % 3 == 0 || scale == 1) {
                _mint(stable, out / 2, scale);
                _mint(stable, out - out / 2, scale);
            } else if (route % 3 == 1) {
                IERC20(stable).transfer(address(router), out);
                bool zeroForOne = !stableIsToken0; // quote in, imdUSD out
                try router.swap(
                    key, SwapParams(zeroForOne, -int256(out), zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1)
                ) {} catch {}
            } else {
                _mint(stable, out, scale);
                // 3. and a core redemption with part of it (the second floor), inside the same transaction.
                try redeemer.redeem("ETH", amount / 10, type(uint256).max, 5, 0) {} catch {}
            }
        } catch {
            // No exit: try the other direction (mint with the stable it holds, exit at once).
            uint256 x = IERC20(stable).balanceOf(address(this)) / 4;
            uint256 got = _mint(stable, x, scale);
            if (got != 0) {
                try mod.redeem(stable, got, 0, address(this)) returns (uint256 out) {
                    paidIn += got;
                    gotOut += out * scale;
                } catch {}
            }
        }
        usd.approve(msg.sender, amount);
        return keccak256("ERC3156FlashBorrower.onFlashLoan");
    }

    function _mint(address stable, uint256 x, uint256 scale) internal returns (uint256 got) {
        if (x == 0) return 0;
        try mod.mint(stable, x, 0, address(this)) returns (uint256 g) {
            paidIn += x * scale;
            gotOut += g;
            return g;
        } catch {
            return 0;
        }
    }
}

/// @notice Every actor of the threat model against the stable module, one action per call: holders, a borrower, a
/// flash-loan bot, a pool pusher, the issuer (freeze), the vault (gain, loss, queue), Chainlink (depeg to $0.88 and back,
/// staleness), the Safe (every instant act, raises through the timelock), strangers (poke, rebalance, harvest, sweep,
/// applyPending). A property broken by an action is RECORDED (`broken`), so `fail_on_revert = false` cannot hide it.
contract StableHandler is Test {
    uint256 constant WAD = 1e18;

    StableModule mod;
    ImdUSD usd;
    MinterHub hub;
    Ledger ledger;
    Redeemer redeemer;
    PegHook hook;
    PegRouter router;
    PoolKey key;
    FreezableStable usdc;
    MockERC20 usds;
    MockERC20 weth;
    MockFeed ethFeed;
    MockLiveAggregator[2] feeds;
    TroubleVault vault;
    FlashCycler public cycler;
    address governor;
    address[] users;
    uint256 modRow;

    string public broken;
    /// @dev Per user: value paid into the module and received from it (18 decimals, every unit at 1).
    mapping(address => uint256) public paidIn;
    mapping(address => uint256) public gotOut;
    /// @dev Per leg: reserve lost to the outside (vault loss), in 18 decimals, and what `poke` has reported of it.
    uint256[2] public lost;
    uint256[2] public reported;
    bool public frozen;
    uint256 public mints;
    uint256 public redeems;
    uint256 public cycles;
    uint256 public swaps;
    uint256 public coreRedeems;
    uint256 public reports;
    uint256 public applied;
    uint256 public closedMintAttempts;

    constructor(
        StableModule mod_,
        MinterHub hub_,
        Ledger ledger_,
        Redeemer redeemer_,
        PegHook hook_,
        PegRouter router_,
        PoolKey memory key_,
        address[4] memory tokens, // usdc, usds, weth, vault
        address[3] memory feeds_, // usdc, usds, eth
        address[] memory users_,
        uint256 modRow_
    ) {
        (mod, hub, ledger, redeemer, hook, router, key) = (mod_, hub_, ledger_, redeemer_, hook_, router_, key_);
        usd = ImdUSD(address(mod_.usd()));
        (usdc, usds, weth, vault) = (FreezableStable(tokens[0]), MockERC20(tokens[1]), MockERC20(tokens[2]), TroubleVault(tokens[3]));
        (feeds[0], feeds[1], ethFeed) = (MockLiveAggregator(feeds_[0]), MockLiveAggregator(feeds_[1]), MockFeed(feeds_[2]));
        (governor, users, modRow) = (mod_.governor(), users_, modRow_);
        cycler = new FlashCycler(usd, mod_, router_, redeemer_, key_, hook_.stableIsToken0());
        cycler.approve(tokens[0]);
        cycler.approve(tokens[1]);
    }

    // ------------------------------------------------------------------ helpers

    function _fail(string memory why) internal {
        if (bytes(broken).length == 0) broken = why;
    }

    function _stable(uint256 leg) internal view returns (address stable, uint256 scale) {
        return leg % 2 == 0 ? (address(usdc), uint256(1e12)) : (address(usds), uint256(1));
    }

    function _user(uint256 i) internal view returns (address) {
        return users[i % users.length];
    }

    /// @dev After every action: P1 short of an external loss, the counters, P12's bounds, the hook's emptiness.
    function _check() internal {
        uint256 sum;
        for (uint256 i; i < 2; ++i) {
            (address stable, uint256 scale) = _stable(i);
            uint256 minted = mod.mintedOf(stable);
            uint256 backed = mod.reserve(stable) * scale;
            sum += minted;
            uint256 open = lost[i] > reported[i] ? lost[i] - reported[i] : 0;
            if (backed + open + 2 * scale < minted) _fail("P1: a leg is short by more than its unreported external loss");
            StableModule.Leg memory l = mod.leg(i);
            if (l.feeMax > 0.01e18 || l.feeMin > l.feeMax || l.mintFeeMax > 0.01e18) _fail("P12: a fee outside its constants");
            if (l.yieldBps > 8_000) _fail("P12: more than 80% in a vault");
        }
        (,,,,, uint128 outstanding,,,) = hub.rows(modRow);
        if (sum != outstanding) _fail("the legs' counters differ from the hub's");
        if (usdc.balanceOf(address(hook)) + usd.balanceOf(address(hook)) != 0) _fail("P11: the hook holds a token");
        if (usd.isMinter(address(hook)) || usd.isMinter(address(mod))) _fail("the hook or the module is a minter");
    }

    // ------------------------------------------------------------------ users

    function mint(uint256 who, uint256 leg, uint256 amount) external {
        address u = _user(who);
        (address stable, uint256 scale) = _stable(leg);
        amount = bound(amount, 1, 30_000e18 / scale);
        bool open = mod.mintOpen(stable);
        (, int256 answer,,,) = feeds[leg % 2].latestRoundData();
        vm.prank(u);
        try mod.mint(stable, amount, 0, u) returns (uint256 out) {
            ++mints;
            paidIn[u] += amount * scale;
            gotOut[u] += out;
            if (mod.mintedOf(stable) > mod.leg(leg % 2).cap) _fail("P2: a mint took the leg over its cap");
            if (!open) _fail("P9: a mint went through a closed leg");
            if (answer < 0.99e8 || answer > 1.01e8) _fail("P2: a mint outside the band");
            uint256 par = amount * scale;
            if (answer < 1e8) par = par * uint256(answer) / 1e8;
            if (out > par) _fail("P13: a mint paid out more than it took in at min(1, feed)");
            if (out + 1 < par * (WAD - mod.leg(leg % 2).mintFeeMax) / WAD) _fail("P4: a mint cost more than 1 + g_max");
            if (leg % 2 == 0 && frozen) _fail("P9: a mint into a frozen balance");
        } catch {
            if (!open) ++closedMintAttempts;
        }
        _check();
    }

    function redeem(uint256 who, uint256 leg, uint256 amount) external {
        address u = _user(who);
        (address stable, uint256 scale) = _stable(leg);
        uint256 have = usd.balanceOf(u);
        uint256 max = mod.maxRedeem(stable);
        if (have == 0 || max == 0) return;
        amount = bound(amount, 1, have < max ? have : max);
        (uint256 quoted,) = mod.quoteRedeem(stable, amount);
        StableModule.Leg memory l = mod.leg(leg % 2);
        vm.prank(u);
        try mod.redeem(stable, amount, 0, u) returns (uint256 out) {
            // The structure pass: an exit pays or reverts; it never returns 0 (the wave-6 J0 "returned 0, leg halted" outcome and
            // the share cut after a refusal are gone).
            if (out == 0) _fail("S: an exit returned 0");
            ++redeems;
            paidIn[u] += amount;
            gotOut[u] += out * scale;
            if (out * scale >= amount && l.feeMin != 0) _fail("P3: an exit paid 1:1 or better");
            // P5 / P8: the price paid per unit is between 1 + f_min and 1 + f_max (2 units of rounding and trim).
            if (out * scale * (WAD + l.feeMin) / WAD > amount + scale) _fail("P5: an exit paid less than f_min");
            if ((out + 2) * scale * (WAD + l.feeMax) / WAD + scale < amount) _fail("P5: an exit paid more than f_max");
        } catch {
            // P5: it is never refused while the quote says it can be paid, unless the outside broke it in this call
            // (a vault that refuses after promising, a frozen balance).
            bool outside = (leg % 2 == 1 && vault.stuck()) || (leg % 2 == 0 && frozen);
            if (quoted != 0 && !outside) _fail("P5: an exit the quote accepted was refused");
            // S P2: an exit the idle balance covers is never refused for anything a vault does
            if (!(leg % 2 == 0 && frozen) && amount / scale <= IERC20(stable).balanceOf(address(mod)) && amount / scale != 0 && quoted != 0) {
                _fail("S P2: an exit idle covers was refused");
            }
        }
        _marks(l, leg);
        _check();
    }

    /// @dev The structure pass: no call of a user or a stranger writes anything about a vault: the leg's closed flag and its
    /// vault share are the Safe's (and `poke`'s own-books loss report), whatever the vault did in the call.
    function _marks(StableModule.Leg memory before, uint256 leg) internal {
        StableModule.Leg memory a = mod.leg(leg % 2);
        if (a.halted != before.halted) _fail("S P1: a user's call closed or opened a leg");
        if (a.yieldBps != before.yieldBps || a.adapter != before.adapter) _fail("S P1: a user's call changed the vault settings");
    }

    function borrow(uint256 who, uint256 amount) external {
        address u = _user(who);
        amount = bound(amount, 200e18, 20_000e18);
        ethFeed.set(2000e18);
        uint256 id = ledger.positionId(u, "ETH", 0);
        (uint256 p, uint256 n) = ledger.sorted().findInsertPosition("ETH", 0.05e18);
        vm.prank(u);
        try ledger.open("ETH", 0, Adjust(int256(amount / 400), int256(amount), 0.05e18, p, n, false, type(uint256).max, address(0))) {}
        catch {
            vm.prank(u);
            try ledger.adjust(id, Adjust(int256(amount / 400), int256(amount), 0, 0, 0, false, type(uint256).max, address(0))) {} catch {}
        }
        _check();
    }

    /// @dev The second floor: a core redemption against ETH loans.
    function redeemCore(uint256 who, uint256 amount) external {
        address u = _user(who);
        uint256 have = usd.balanceOf(u);
        if (have < 1e18) return;
        amount = bound(amount, 1e18, have);
        ethFeed.set(2000e18);
        vm.prank(u);
        try redeemer.redeem("ETH", amount, type(uint256).max, 5, 0) {
            ++coreRedeems;
        } catch {}
        _check();
    }

    function poolSwap(uint256 who, bool sellStable, uint256 amount) external {
        address u = _user(who);
        amount = bound(amount, 1e6, 60_000e6);
        bool zeroForOne = sellStable == hook.stableIsToken0();
        address tokenIn = sellStable ? address(usd) : address(usdc);
        uint256 x = sellStable ? amount * 1e12 : amount;
        if (IERC20(tokenIn).balanceOf(u) < x) return;
        vm.prank(u);
        IERC20(tokenIn).transfer(address(router), x);
        try router.swap(key, SwapParams(zeroForOne, -int256(x), zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1)) {
            ++swaps;
        } catch {}
        _check();
    }

    function flashCycle(uint256 amount, uint256 leg, uint8 route) external {
        (address stable, uint256 scale) = _stable(leg);
        amount = bound(amount, 10e18, 200_000e18);
        try cycler.go(amount, stable, scale, route) {
            ++cycles;
        } catch {}
        if (cycler.gotOut() > cycler.paidIn()) _fail("P3: the flash-loan actor took more out of the module than it put in");
        _check();
    }

    // ------------------------------------------------------------------ strangers

    function poke(uint256 leg) external {
        (address stable,) = _stable(leg);
        // What poke reported = what left the leg's outstanding (the hub's bad also falls when poke settles held imdUSD).
        uint256 m = mod.mintedOf(stable);
        mod.poke(stable);
        uint256 after_ = mod.mintedOf(stable);
        // (it can also RISE: `_settle` restores a reported loss from value the leg owns, a review before wave 6)
        uint256 moved = m > after_ ? m - after_ : 0;
        if (moved != 0) {
            ++reports;
            reported[leg % 2] += moved;
        }
        _check();
    }

    function rebalance() external {
        StableModule.Leg memory l = mod.leg(1);
        try mod.rebalance(address(usds)) {} catch {}
        _marks(l, 1);
        _check();
    }

    function harvest() external {
        uint256 r = mod.reserve(address(usds));
        uint256 dt = block.timestamp - mod.leg(1).harvestedAt;
        uint256 rec = mod.harvest(address(usds));
        if (rec > r * 2_000 * dt / (10_000 * 365 days) + 1) _fail("T11: yield recognised faster than the rate cap");
        _check();
    }

    /// @dev While the issuer freezes the module's USDC the USDC sweep reverts and the claim stays in the PoolManager (swept
    /// after the unfreeze); the imdUSD side is independent. Any other sweep revert is a broken P11.
    function sweep() external {
        bool usdIs0 = Currency.unwrap(key.currency0) == address(usd);
        hook.sweep(usdIs0 ? key.currency0 : key.currency1);
        Currency cU = usdIs0 ? key.currency1 : key.currency0;
        try hook.sweep(cU) {}
        catch {
            if (!frozen) _fail("P11: the toll sweep reverted with the module not frozen");
        }
        _check();
    }

    function applyAny(uint8 kind) external {
        uint8[6] memory kinds = [0x10, 0x11, 0x20, 0x31, 0x50, 0x51];
        Gov.asGov(address(mod)); try Gov.tlOf(address(mod)).execute(Gov.idOf(address(mod), kinds[kind % 6])) {
            ++applied;
        } catch {}
        _check();
    }

    function pass(uint256 dt) external {
        vm.warp(vm.getBlockTimestamp() + bound(dt, 1, 2 days));
        _check();
    }

    // ------------------------------------------------------------------ the outside

    /// @dev Chainlink: in band, at the edges, out of it ($0.88 and above $1.01), stale, broken.
    function feed(uint256 leg, uint256 what) external {
        MockLiveAggregator f = feeds[leg % 2];
        int256[8] memory answers = [int256(1e8), 1e8, 0.9995e8, 0.99e8, 1.01e8, 0.88e8, 1.02e8, 0.9899e8];
        f.set(answers[what % 8]);
        f.setAge(what % 11 == 0 ? 2 days : 0);
        _check();
    }

    function vaultGain(uint256 bps) external {
        vault.accrue(usds.balanceOf(address(vault)) * bound(bps, 1, 50) / 10_000);
        _check();
    }

    function vaultLoss(uint256 bps) external {
        uint256 before = mod.reserve(address(usds));
        vault.lose(usds.balanceOf(address(vault)) * bound(bps, 1, 3_000) / 10_000);
        lost[1] += before - mod.reserve(address(usds));
        _check();
    }

    function vaultQueue(uint256 gate, bool stuck) external {
        vault.setGate(gate % 3 == 0 ? type(uint256).max : bound(gate, 0, 20_000e18));
        vault.setStuck(stuck && gate % 5 == 0);
        _check();
    }

    function issuerFreeze(bool on) external {
        frozen = on;
        usdc.setFrozen(address(mod), on);
        _check();
    }

    // ------------------------------------------------------------------ the Safe

    function safeTighten(uint256 what, uint256 leg, uint256 x) external {
        vm.startPrank(governor);
        if (what % 5 == 0) mod.close(leg % 2);
        else if (what % 5 == 1) mod.lowerCaps(leg % 2, uint128(bound(x, 0, 200_000e18)), uint128(bound(x >> 64, 0, 200_000e18)));
        else if (what % 5 == 2) mod.lowerYield(1, uint16(bound(x, 0, 8_000)));
        else if (what % 5 == 3) {
            if (frozen) mod.reportLoss(0, bound(x, 0, 50_000e18));
        } else {
            // The structure pass: a VAULT loss is the Safe's to report (poke reports nothing from a vault's read): the shortfall
            // the leg reads now, if any.
            uint256 m = mod.mintedOf(address(usds));
            uint256 r = mod.reserve(address(usds));
            if (r < m && !vault.blind()) {
                mod.reportLoss(1, m - r);
                ++reports;
                reported[1] += m - mod.mintedOf(address(usds));
            }
        }
        vm.stopPrank();
        // An instant act holds: nothing pending can loosen what it tightened.
        if (what % 5 == 0 && mod.mintOpen(leg % 2 == 0 ? address(usdc) : address(usds))) _fail("P12: close did not close");
        _check();
    }

    function safeLoosen(uint256 what, uint256 leg, uint256 x) external {
        bytes memory payload;
        uint8 i = uint8(leg % 2);
        if (what % 4 == 0) payload = abi.encode(uint8(0x10 | i), uint128(100_000e18), uint128(100_000e18));
        else if (what % 4 == 1) payload = abi.encode(uint8(0x50 | i));
        else if (what % 4 == 2) payload = abi.encode(uint8(0x31), mod.leg(1).adapter, uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(2_000));
        else payload = abi.encode(uint8(0x20 | i), uint128(bound(x, 1e18, 100_000e18)), uint64(bound(x >> 128, 0, 0.004e18)), uint64(bound(x >> 64, 0.004e18, 0.01e18)), uint64(bound(x, 0, 0.01e18)));
        vm.prank(governor);
        try Gov.tlOf(address(mod)).queue(address(mod), payload) {} catch {}
        _check();
    }
}
