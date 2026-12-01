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
import {TransientReentrancyGuard} from "../TransientReentrancyGuard.sol";

interface IDecimals {
    function decimals() external view returns (uint8);
}

/// @title PegHook (imdUSD v2, day 1: fee only)
/// @notice The imdUSD/USDC (4663: imdUSD/USDG) v4 pool's hook: a TOLL on swaps that push the price away from $1, and
/// nothing else. It does not hold the peg: the stable module is the ceiling and the first floor, redemption the hard
/// floor. The toll prices pushing the pool while those are costly, and makes the pusher, not the LPs, pay for the push.
///
/// TOLL: a swap that ends beyond ±0.25% of $1, having pushed the price there, pays a surcharge priced from where it
/// ends: rising in a straight line to 1.5% at ±1% (the soft leg). BELOW $1 a step to 5% (the wall) follows, rising to
/// 20% at -2%, capped there; ABOVE $1 it stays flat at 1.5% (no wall). A swap toward $1 pays
/// nothing extra, and nothing is charged inside ±0.25%. The toll is taken from the swap's unspecified side as ERC-6909
/// claims and `sweep` (anyone) sends it, whole, to `sink`: the stable module, where the stablecoin becomes reserve the
/// module owns and the imdUSD becomes imdUSD it holds. What a pusher pays becomes the bid against him.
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
        return IHooks.beforeInitialize.selector;
    }

    function afterSwap(address, PoolKey calldata key, SwapParams calldata p, BalanceDelta delta, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, int128)
    {
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(key.toId());
        uint256 pips = surchargeFor(sqrtPriceX96, p.zeroForOne);
        if (pips == 0) return (IHooks.afterSwap.selector, 0);
        bool specifiedIs0 = p.amountSpecified < 0 == p.zeroForOne;
        (Currency currency, int128 amount) =
            specifiedIs0 ? (key.currency1, delta.amount1()) : (key.currency0, delta.amount0());
        uint256 abs = amount < 0 ? uint256(-int256(amount)) : uint256(int256(amount));
        uint256 surcharge = abs * pips / PIPS;
        if (surcharge == 0) return (IHooks.afterSwap.selector, 0);
        poolManager.mint(address(this), currency.toId(), surcharge);
        return (IHooks.afterSwap.selector, int128(int256(surcharge)));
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

    function surchargeFor(uint160 sqrtPriceX96, bool zeroForOne) public view returns (uint256) {
        uint256 p = stablePrice(sqrtPriceX96);
        bool below = p < 1e18;
        uint256 dev = below ? 1e18 - p : p - 1e18;
        uint256 band = BAND_BPS * 1e14;
        if (dev <= band) return 0;
        bool sellsStable = stableIsToken0 == zeroForOne;
        bool away = below ? sellsStable : !sellsStable;
        if (!away) return 0;
        uint256 wall = WALL_BPS * 1e14;
        if (dev < wall) return SOFT_CAP * (dev - band) / (wall - band);
        // ABOVE $1 there is no wall (2026-10-29): past +1% the toll stays at SOFT_CAP. Buyers above the peg are mostly
        // borrowers buying imdUSD to repay in a crash (the deleveraging the system needs); the module's mint caps that side.
        if (!below) return SOFT_CAP;
        uint256 cap = CAP_AT_BPS * 1e14;
        if (dev >= cap) return MAX_SURCHARGE;
        return WALL_SURCHARGE + (MAX_SURCHARGE - WALL_SURCHARGE) * (dev - wall) / (cap - wall);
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
