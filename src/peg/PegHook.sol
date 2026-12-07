// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta} from "v4-core/src/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "v4-core/src/libraries/SqrtPriceMath.sol";
import {BitMath} from "v4-core/src/libraries/BitMath.sol";
import {TransientReentrancyGuard} from "../TransientReentrancyGuard.sol";

interface IDecimals {
    function decimals() external view returns (uint8);
}

/// @title PegHook (imdUSD v2, day 1: fee only)
/// @notice The imdUSD/USDC (4663: imdUSD/USDG) v4 pool's hook: a TOLL on swaps that push the price away from $1, and
/// nothing else. It does not hold the peg: the stable module is the ceiling and the first floor, redemption the hard
/// floor. The toll prices pushing the pool while those are costly, and makes the pusher, not the LPs, pay for the push.
///
/// TOLL: the RATE at a price, for a move away from $1: 0 inside ±0.25%, rising in a straight line to 1.5% at ±1% (the soft
/// leg). BELOW $1 a step to 5% (the wall) follows, rising to 20% at -2%, capped there; ABOVE $1 it stays flat at 1.5% (no
/// wall). A move toward $1 is never tolled.
/// PRICED ON THE PATH (goal audit peg-toll-hook F1): each slice of a swap pays the rate at the price
/// where the pool traded that slice, so a swap pays the rate's average over its own path, weighted by the amount the pool
/// traded at each price (the liquidity the swap crossed, read back tick by tick). The toll of a path is the sum of its
/// slices', so a push split into any number of swaps, in one transaction or over several blocks, pays what the one swap
/// would (within rounding), as long as nothing moves the price back between the pieces. (Before: the whole swap paid the
/// rate where it ENDED, and a push split at the -1% wall paid about 1/7 of the toll.) The path starts where the pool stood
/// after the previous swap: only a swap moves a v4 price, and every swap of this pool runs `afterSwap`.
/// The toll is taken from the swap's unspecified side as ERC-6909 claims and `sweep` (anyone) sends it, whole, to `sink`:
/// the stable module, where the stablecoin becomes reserve the module owns and the imdUSD becomes imdUSD it holds. What a
/// pusher pays becomes the bid against him.
///
/// WHAT IT IS NOT (P11). It has no mint right, no pause, no owner, no governance and no parameter; it holds no user
/// funds (only its own toll claims between sweeps); it cannot touch a mint, an exit or a redemption, which never pass
/// through the pool. A user who never swaps in this pool never pays it. The keeper, its buffer, the TWAP ring and the
/// quote gate of the earlier design are gone with the keeper's mint.
///
/// It attaches to exactly one pool: (imdUSD, quote), fee BASE_FEE, TICK_SPACING, this hook, opening at exactly $1.
contract PegHook is IHooks, IUnlockCallback, TransientReentrancyGuard {
    using StateLibrary for IPoolManager;

    // ---- toll ----
    uint24 public constant BASE_FEE = 100; // 0.01%
    uint256 public constant BAND_BPS = 25; // ±0.25%: free inside
    uint256 public constant WALL_BPS = 100; // ±1%: the soft leg ends and the wall begins
    uint256 public constant CAP_AT_BPS = 200; // ±2%: the surcharge reaches MAX_SURCHARGE
    uint256 public constant SOFT_CAP = 15_000; // 1.5% at the wall, approached from inside
    uint256 public constant WALL_SURCHARGE = 50_000; // 5% from the wall
    uint256 public constant MAX_SURCHARGE = 200_000; // 20% from ±2%
    int24 public constant TICK_SPACING = 1;
    uint256 private constant PIPS = 1_000_000;
    uint256 private constant FINE = 1e12;

    uint160 public constant FLAGS =
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;

    IPoolManager public immutable poolManager;
    address public immutable stable; // imdUSD v2
    address public immutable quote; // USDC (4663: USDG)
    /// @notice Where the whole toll goes: the stable module.
    address public immutable sink;
    bool public immutable stableIsToken0;
    uint160 public immutable pegSqrtPriceX96;
    int24 public immutable pegTick;

    PoolKey internal _key;
    bool public initialized;
    /// @notice The pool's price after its last swap: where the next swap's path starts.
    uint160 public lastSqrtPriceX96;

    /// @dev The rate's breakpoints as pool sqrt prices, ascending (stable price -2%, -1%, -0.25%, +0.25%, +1% in the
    /// pool's order): between them the rate is linear in the stable price, outside B0..B4 it is constant.
    uint160 internal immutable B0;
    uint160 internal immutable B1;
    uint160 internal immutable B2;
    uint160 internal immutable B3;
    uint160 internal immutable B4;

    error NotPoolManager();
    error WrongPool();
    error NotAtPeg();
    error HookAddressMismatch();
    error OddDecimalGap();
    error ZeroAddress();
    error NotImplemented();
    error NotInitialized();

    event Swept(Currency indexed currency, uint256 amount);

    constructor(IPoolManager poolManager_, address stable_, address quote_, address sink_) {
        if (stable_ == address(0) || quote_ == address(0) || sink_ == address(0)) revert ZeroAddress();
        if (uint160(address(this)) & Hooks.ALL_HOOK_MASK != FLAGS) revert HookAddressMismatch();
        poolManager = poolManager_;
        (stable, quote, sink) = (stable_, quote_, sink_);
        stableIsToken0 = stable_ < quote_;
        (uint8 sd, uint8 qd) = (IDecimals(stable_).decimals(), IDecimals(quote_).decimals());
        (uint8 d0, uint8 d1) = stableIsToken0 ? (sd, qd) : (qd, sd);
        uint256 gap = d0 > d1 ? d0 - d1 : d1 - d0;
        if (gap % 2 != 0) revert OddDecimalGap();
        uint256 root = 10 ** (gap / 2);
        uint160 peg = uint160(d1 >= d0 ? (uint256(1) << 96) * root : (uint256(1) << 96) / root);
        pegSqrtPriceX96 = peg;
        // The tick NEAREST the peg (for 18 vs 6 decimals the peg sits 0.03 tick from one).
        int24 t = TickMath.getTickAtSqrtPrice(peg);
        if (TickMath.getSqrtPriceAtTick(t + 1) - peg < peg - TickMath.getSqrtPriceAtTick(t)) ++t;
        pegTick = t;
        // sqrt of the stable price at -2%, -1%, -0.25%, +0.25%, +1% (1e18 = $1).
        uint256[5] memory r =
            [uint256(989949493661166534), 994987437106619955, 998749217771908946, 1001249219725039286, 1004987562112089027];
        uint160[5] memory b;
        for (uint256 i; i < 5; ++i) {
            b[i] = stableIsToken0
                ? uint160(FullMath.mulDiv(peg, r[i], 1e18))
                : uint160(FullMath.mulDiv(peg, 1e18, r[4 - i]));
        }
        (B0, B1, B2, B3, B4) = (b[0], b[1], b[2], b[3], b[4]);
    }

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        _;
    }

    function getHookPermissions() external pure returns (Hooks.Permissions memory p) {
        p.beforeInitialize = true;
        p.afterSwap = true;
        p.afterSwapReturnDelta = true;
    }

    // ---------------------------------------------------------------- hooks

    function beforeInitialize(address, PoolKey calldata key, uint160 sqrtPriceX96)
        external
        onlyPoolManager
        returns (bytes4)
    {
        (address c0, address c1) = stableIsToken0 ? (stable, quote) : (quote, stable);
        if (
            Currency.unwrap(key.currency0) != c0 || Currency.unwrap(key.currency1) != c1 || key.fee != BASE_FEE
                || key.tickSpacing != TICK_SPACING || address(key.hooks) != address(this)
        ) revert WrongPool();
        if (sqrtPriceX96 != pegSqrtPriceX96) revert NotAtPeg();
        // The PoolManager refuses a second initialize of the same key, and any other key is refused above.
        _key = key;
        initialized = true;
        lastSqrtPriceX96 = sqrtPriceX96;
        return IHooks.beforeInitialize.selector;
    }

    function afterSwap(address, PoolKey calldata key, SwapParams calldata p, BalanceDelta delta, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, int128)
    {
        PoolId id = key.toId();
        (uint160 end, int24 endTick,,) = poolManager.getSlot0(id);
        uint160 start = lastSqrtPriceX96;
        lastSqrtPriceX96 = end;
        // The rate never falls along a move away from $1, so the end's rate is the path's highest: 0 there, 0 all along.
        // Goal audit 2 F1: tested in FINE units, the path's own unit (the whole-pip `surchargeFor` rounds a sub-pip rate to
        // 0, so a piece ending in that sliver past +-0.25% paid nothing for it and moved the next piece's start past it).
        if (_rate(stablePrice(end), stableIsToken0 == p.zeroForOne) == 0) return (IHooks.afterSwap.selector, 0);
        bool specifiedIs0 = p.amountSpecified < 0 == p.zeroForOne;
        (Currency currency, int128 amount) =
            specifiedIs0 ? (key.currency1, delta.amount1()) : (key.currency0, delta.amount0());
        uint256 abs = amount < 0 ? uint256(-int256(amount)) : uint256(int256(amount));
        (uint256 n, uint256 d) = _path(id, start, end, endTick, p.zeroForOne, specifiedIs0);
        if (d == 0) return (IHooks.afterSwap.selector, 0);
        // The path's average rate (pips) on the unspecified side as the pool settled it (fee included for an exact output).
        uint256 surcharge = FullMath.mulDiv(abs, n, d * (PIPS * FINE));
        if (surcharge == 0) return (IHooks.afterSwap.selector, 0);
        poolManager.mint(address(this), currency.toId(), surcharge);
        return (IHooks.afterSwap.selector, int128(int256(surcharge)));
    }

    // ---------------------------------------------------------------- the path

    /// @dev Walk the swap's path from its end back to its start across the initialized ticks it crossed (the liquidity of
    /// each stretch is the pool's, read back from liquidityNet), and sum, in the unspecified token: `d` the amount the pool
    /// traded on each stretch and `n` that amount times the rate (pips) over it. The walk reads one bitmap word per 256 ticks
    /// crossed and one tick per initialized tick crossed: never more than the swap itself did.
    function _path(PoolId id, uint160 start, uint160 end, int24 endTick, bool zeroForOne, bool unspec1)
        internal
        view
        returns (uint256 n, uint256 d)
    {
        Walk memory w;
        (w.unspec1, w.sells, w.liq) = (unspec1, stableIsToken0 == zeroForOne, int256(uint256(poolManager.getLiquidity(id))));
        int24 startTick = TickMath.getTickAtSqrtPrice(start);
        uint160 cur = end;
        int24 t = endTick;
        if (zeroForOne) {
            // The price fell from `start` to `end`: walk up. Crossing tick k upward adds its liquidityNet.
            while (t < startTick) {
                (int24 k, bool found) = _nextUp(id, t);
                if (k > startTick) break;
                t = k;
                if (!found) continue;
                uint160 at = TickMath.getSqrtPriceAtTick(k);
                if (at >= start) break;
                _segment(w, cur, at);
                (, int128 net) = StateLibrary.getTickLiquidity(poolManager, id, k);
                w.liq += net;
                cur = at;
            }
            _segment(w, cur, start);
        } else {
            // The price rose from `start` to `end`: walk down. Crossing tick k downward takes its liquidityNet off.
            while (t > startTick) {
                (int24 k, bool found) = _nextDown(id, t);
                if (k <= startTick) break;
                t = k - 1;
                if (!found) continue;
                uint160 at = TickMath.getSqrtPriceAtTick(k);
                _segment(w, at, cur);
                (, int128 net) = StateLibrary.getTickLiquidity(poolManager, id, k);
                w.liq -= net;
                cur = at;
            }
            _segment(w, start, cur);
        }
        return (w.n, w.d);
    }

    struct Walk {
        bool unspec1;
        bool sells;
        int256 liq;
        uint256 n;
        uint256 d;
    }

    /// @dev One stretch [lo, hi] at the walk's liquidity, split where the rate's formula changes.
    function _segment(Walk memory w, uint160 lo, uint160 hi) internal view {
        if (hi <= lo || w.liq <= 0) return;
        uint160[5] memory b = [B0, B1, B2, B3, B4];
        for (uint256 i; i < 5; ++i) {
            if (b[i] > lo && b[i] < hi) {
                _piece(w, lo, b[i]);
                lo = b[i];
            }
        }
        _piece(w, lo, hi);
    }

    /// @dev One piece inside one formula of the rate: its amount, and the rate at the amount-weighted average stable price
    /// over it (exact, as the rate is linear in the price there): q = sqrt of the stable price; a quote amount is linear in q,
    /// so the average price is (qa² + qa qb + qb²) / 3; a stable amount is linear in 1/q, so it is qa qb.
    function _piece(Walk memory w, uint160 lo, uint160 hi) internal view {
        uint128 l = uint128(uint256(w.liq));
        uint256 amt = w.unspec1 ? SqrtPriceMath.getAmount1Delta(lo, hi, l, false) : SqrtPriceMath.getAmount0Delta(lo, hi, l, false);
        if (amt == 0) return;
        uint256 p;
        if (lo >= B0 && hi <= B4) {
            (uint256 qa, uint256 qb) = (_q(lo), _q(hi));
            p = (w.unspec1 == stableIsToken0) ? (qa * qa + qa * qb + qb * qb) / 3e18 : qa * qb / 1e18;
        } else {
            p = stablePrice((lo >> 1) + (hi >> 1)); // the rate is constant out here
        }
        w.d += amt;
        w.n += amt * _rate(p, w.sells);
    }

    function _q(uint160 x) internal view returns (uint256) {
        return stableIsToken0 ? FullMath.mulDiv(x, 1e18, pegSqrtPriceX96) : FullMath.mulDiv(pegSqrtPriceX96, 1e18, x);
    }

    /// @dev The next initialized tick above `t` in `t + 1`'s bitmap word, or the word's last tick (found = false).
    function _nextUp(PoolId id, int24 t) internal view returns (int24 k, bool found) {
        int24 c = t + 1;
        int16 word = int16(c >> 8);
        uint8 bit = uint8(uint24(c) & 0xff);
        uint256 m = StateLibrary.getTickBitmap(poolManager, id, word) & ~((uint256(1) << bit) - 1);
        found = m != 0;
        k = (int24(word) << 8) + int24(uint24(found ? BitMath.leastSignificantBit(m) : 255));
    }

    /// @dev The highest initialized tick at or below `t` in `t`'s bitmap word, or the word's first tick (found = false).
    function _nextDown(PoolId id, int24 t) internal view returns (int24 k, bool found) {
        int16 word = int16(t >> 8);
        uint8 bit = uint8(uint24(t) & 0xff);
        uint256 m = StateLibrary.getTickBitmap(poolManager, id, word) & (((uint256(1) << bit) - 1) | (uint256(1) << bit));
        found = m != 0;
        k = (int24(word) << 8) + int24(uint24(found ? BitMath.mostSignificantBit(m) : 0));
    }

    // ---------------------------------------------------------------- the toll's way out

    /// @notice Send every toll claim in `currency` to the stable module. Anyone may call.
    function sweep(Currency currency) external nonReentrant returns (uint256 amount) {
        amount = poolManager.balanceOf(address(this), currency.toId());
        if (amount == 0) return 0;
        poolManager.unlock(abi.encode(currency, amount));
        emit Swept(currency, amount);
    }

    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        (Currency currency, uint256 amount) = abi.decode(data, (Currency, uint256));
        poolManager.burn(address(this), currency.toId(), amount);
        poolManager.take(currency, sink, amount);
        return "";
    }

    /// @notice The spot price as ticks of the stable's price from the peg (positive = imdUSD above $1).
    function spotTicks() public view returns (int24) {
        if (!initialized) revert NotInitialized();
        (, int24 tick,,) = poolManager.getSlot0(_key.toId());
        return stableIsToken0 ? tick - pegTick : pegTick - tick;
    }

    // ---------------------------------------------------------------- views (v1)

    function poolKey() external view returns (PoolKey memory) {
        return _key;
    }

    function stablePrice(uint160 sqrtPriceX96) public view returns (uint256) {
        uint256 ratioX96 = FullMath.mulDiv(sqrtPriceX96, 1 << 96, pegSqrtPriceX96);
        if (ratioX96 >= 1 << 140) return stableIsToken0 ? type(uint256).max : 0;
        uint256 r = FullMath.mulDiv(FullMath.mulDiv(ratioX96, ratioX96, 1 << 96), 1e18, 1 << 96);
        return stableIsToken0 ? r : (r == 0 ? type(uint256).max : 1e36 / r);
    }

    function feeFor(uint160 sqrtPriceX96, bool zeroForOne) public view returns (uint24) {
        return uint24(BASE_FEE + surchargeFor(sqrtPriceX96, zeroForOne));
    }

    /// @notice The toll's RATE (pips) at a price, for a swap in direction `zeroForOne`: what the slice of a swap traded at
    /// that price pays. A swap pays this rate's average over its path (`afterSwap`), not the rate where it ends.
    function surchargeFor(uint160 sqrtPriceX96, bool zeroForOne) public view returns (uint256) {
        return _rate(stablePrice(sqrtPriceX96), stableIsToken0 == zeroForOne) / FINE;
    }

    /// @dev The rate in FINE-th of a pip (the path sums it unrounded, so cutting a path never rounds it differently) at stable
    /// price `p` (1e18 = $1) for a swap that sells the stable (price falling) or buys it.
    function _rate(uint256 p, bool sellsStable) internal pure returns (uint256) {
        bool below = p < 1e18;
        uint256 dev = below ? 1e18 - p : p - 1e18;
        uint256 band = BAND_BPS * 1e14;
        if (dev <= band) return 0;
        bool away = below ? sellsStable : !sellsStable;
        if (!away) return 0;
        uint256 wall = WALL_BPS * 1e14;
        if (dev < wall) return SOFT_CAP * FINE * (dev - band) / (wall - band);
        // ABOVE $1 there is no wall (2026-10-29): past +1% the toll stays at SOFT_CAP. Buyers above the peg are mostly
        // borrowers buying imdUSD to repay in a crash (the deleveraging the system needs); the module's mint caps that side.
        if (!below) return SOFT_CAP * FINE;
        uint256 cap = CAP_AT_BPS * 1e14;
        if (dev >= cap) return MAX_SURCHARGE * FINE;
        return WALL_SURCHARGE * FINE + (MAX_SURCHARGE - WALL_SURCHARGE) * FINE * (dev - wall) / (cap - wall);
    }

    // ---------------------------------------------------------------- unused

    function afterInitialize(address, PoolKey calldata, uint160, int24) external pure returns (bytes4) {
        revert NotImplemented();
    }

    function beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert NotImplemented();
    }

    function afterAddLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert NotImplemented();
    }

    function beforeRemoveLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert NotImplemented();
    }

    function afterRemoveLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert NotImplemented();
    }

    function beforeSwap(address, PoolKey calldata, SwapParams calldata, bytes calldata)
        external
        pure
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        revert NotImplemented();
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        revert NotImplemented();
    }

    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        revert NotImplemented();
    }
}
