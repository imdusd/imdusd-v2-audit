// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {GovernedByKind} from "../GovernedByKind.sol";
import {TransientReentrancyGuard} from "../TransientReentrancyGuard.sol";
import {IMinterHub} from "../hub/IMinterHub.sol";
import {IStableModule, IYieldAdapter} from "./IStableModule.sol";

interface IDecimals8 {
    function decimals() external view returns (uint8);
}

/// @title StableModule (imdUSD v2 day 1)
/// @notice The peg's ceiling and first floor: a spoke of the minter hub that mints imdUSD 1:1 for a listed stablecoin and
/// pays the stablecoin back 1:1 for imdUSD, less a fee. One LEG per stable (Ethereum: USDC, USDS; 4663: USDG).
///
/// WORDS, per leg. minted = imdUSD outstanding through the leg (a counter, never a balance). reserve R = the stable this
/// contract holds idle plus the vault at its recognised value, never above what the shares redeem for now. liquid L = idle
/// plus what the vault releases in this block. owned P = R - minted, in 18 decimals: fees, the toll, yield, donations. It
/// has no way out except as the stable side of an exit (there is no withdraw function for anyone).
///
/// MINT. Only while the leg is open: not closed by the Safe or a loss, the Chainlink answer fresh and inside the band,
/// this contract's balance not frozen by the issuer, R >= minted. Price = min($1, the answer). The fee is the integral of
/// g(l) = mintFeeMax x min(1, l / T) along the liquid reserve from L to L + in (free while empty: refilling costs nothing).
/// Limits: the leg's cap on `minted`, its daily bucket, the hub's room.
/// SEQUENCER GAP (an internal review, the sequencer grace: stated, not built): "fresh" is the answer's `updatedAt`,
/// which on an L2 is when it landed. The module reads no Pulse: after a Base or 4663 sequencer halt, a pre-halt answer (or
/// one observed during the halt that lands dated after it) still reads fresh, so a depeg of the leg's stable during the halt
/// can be minted at about $1 until the feed prints, up to the leg's daily bucket and inside its cap (the pass-through P2
/// already bounds). The core and the stock oracles wait out the chain's Pulse grace; the module does not.
///
/// REDEEM. Never paused, reads no feed and no governance flag. Paying x of the stable out of a liquid reserve L costs
///     x + integral of f(l) from L - x to L,      f(l) = feeMax - (feeMax - feeMin) x min(1, l / T)
/// imdUSD. The cost depends only on where the reserve starts and ends, so one exit or a hundred slices pay the same, and
/// depositing first buys nothing: the deposit sits on the cheap end and its own exit pays for it. The imdUSD is burned
/// through the hub up to `minted`; beyond that the leg is paying out reserve it owns, so the imdUSD is KEPT here (no
/// supply term changes) and the next mints are served from it before the hub mints.
///
/// ROUNDING is always for this contract: the mint fee and the exit cost round up, amounts out round down, and an exit
/// that would leave R x 10^(18 - dec) under `minted` by vault rounding is trimmed by that dust (P13, P1).
///
/// BAND. `poke` (anyone) closes minting when it sees the answer out of band, stale or unreadable, or the balance frozen;
/// it reopens only after `poke` has seen it good for `reopenDelay`. A mint also checks the answer itself.
///
/// YIELD. `rebalance` (anyone) moves idle <-> the leg's adapter toward: in the vault at most `yieldBps` of R, idle at
/// least max(`idleBps` of R, the first `idleFloor`). An exit takes idle first and pulls from the vault in the same call;
/// if the vault does not release, the exit is priced on what is liquid (the fee reaches feeMax as that empties). A gain
/// is recognised by `harvest` under a rate cap; a fall counts at once. If R < minted (vault loss), mints close, the exit
/// fee is feeMax, and `poke` reports the shortfall to the hub. A freeze cannot be measured on chain: the Safe reports it.
///
/// GOVERNANCE (GovernedByKind: 48 h, one slot per kind and leg). 48 h: a new leg, caps, the curve, the vault and its
/// shares, the band and its feed, reopening, relisting a stable over a dead leg. At once, never reverting, each dropping
/// the pending change it would fight: `close`, `lowerCaps`, `lowerYield`, `reportLoss`, `abandonVault` (drop the vault it
/// names, one that will not answer or pay, without calling it). A vault that breaks its word has its share cut to 0. Anyone: `recover` (pull what an abandoned vault releases back to idle). Not possible for anyone: pausing exits, an exit fee above 1%, moving
/// reserve anywhere but the leg's listed adapter, taking P out.
contract StableModule is GovernedByKind, TransientReentrancyGuard, IStableModule {
    using SafeERC20 for IERC20;

    uint256 private constant WAD = 1e18;
    uint256 private constant BPS = 10_000;
    uint256 internal constant MAX_LEGS = 16;
    uint256 public constant MAX_EXIT_FEE = 0.01e18; // P12
    uint256 public constant MAX_MINT_FEE = 0.01e18;
    uint256 internal constant MAX_BAND_BPS = 200;
    uint256 internal constant MAX_YIELD_BPS = 8_000;
    uint256 internal constant MAX_YIELD_RATE_BPS = 5_000;
    uint256 internal constant MAX_FEED_AGE = 3 days;
    uint256 internal constant MAX_REOPEN_DELAY = 7 days;
    /// @notice Most feed rounds `mint` reads back over the reopen delay; a window holding more is read as out of band.
    uint256 internal constant MAX_ROUNDS = 24;
    /// @notice `rebalance` moves at least this share of the reserve (or empties the vault), so it cannot be spun for dust.
    uint256 internal constant MIN_MOVE_BPS = 100;
    /// @dev Gas each adapter view read by `_snap` gets (wave-6 stable J7).
    uint256 internal constant VIEW_GAS = 1_000_000;
    /// @notice A vault pull that fails is read as the vault's refusal (the leg halts) only when the call had at least this
    /// much gas left to give it (a review before wave 7): below it the pull reverts `PullGas`, so a caller who picks the gas limit
    /// cannot starve an honest withdraw into a fake refusal. EIP-150 keeps 1/64 at EVERY call level, and the heavy work is
    /// two levels below this contract (adapter -> vault) or three behind a proxy (wave-7 judge L5: at 5,000,000 a withdraw
    /// measured at 4.88M at the adapter was starved). 5,250,000 x (63/64)^3 = 5.007M, so SET_YIELD lists only adapters whose
    /// honest withdraw, measured at the adapter with ample gas, is under 4.9M (the listing rule of the operator runbook, not public).
    uint256 internal constant PULL_GAS = 5_250_000;

    // Kinds: `class << 4 | leg index` (as the hub).
    uint8 internal constant ADD_LEG = 0x00; //   (uint8, LegConfig)
    uint8 internal constant SET_CAPS = 0x10; //  | i: (uint8, uint128 cap, uint128 dailyCap)
    uint8 internal constant SET_CURVE = 0x20; // | i: (uint8, uint128 target, uint64 feeMin, uint64 feeMax, uint64 mintFeeMax)
    uint8 internal constant SET_YIELD = 0x30; // | i: (uint8, address adapter, uint16 yieldBps, uint16 idleBps, uint128 idleFloor, uint16 maxYieldBps)
    // SET_BAND's bytes4 is IGNORED (a review before wave 6): a leg's freeze selector is fixed for life at listing, so no 48 h act can make
    // `_freeze` read a non-flag answer and pause exits.
    uint8 internal constant SET_BAND = 0x40; //  | i: (uint8, address feed, uint32 maxAge, uint16 bandBps, uint32 reopenDelay, bytes4 ignored)
    uint8 internal constant REOPEN = 0x50; //    | i: (uint8)

    struct Leg {
        address stable;
        uint8 exp; // 18 - decimals
        uint8 feedDec;
        bool halted; // closed by the Safe or by a reported loss; REOPEN (48 h) clears it
        bool bandClosed; // closed by `poke`; `poke` reopens it after `reopenDelay` in band
        bytes4 freezeSelector;
        address feed;
        uint32 maxAge;
        uint16 bandBps;
        uint32 reopenDelay;
        address adapter;
        uint16 yieldBps;
        uint16 idleBps;
        uint16 maxYieldBps;
        uint40 harvestedAt;
        uint128 cap;
        uint128 dailyCap;
        uint128 target;
        uint128 idleFloor;
        uint64 feeMin;
        uint64 feeMax;
        uint64 mintFeeMax;
        uint40 goodSince; // while bandClosed: when `poke` first saw the leg good again (0 = not yet)
        uint128 minted;
        uint128 dayUsed; // the daily bucket's level at `dayAt`
        uint128 booked; // stable units in the vault as recognised: deposits + harvested yield - withdrawals
        uint40 dayAt;
    }

    struct Snap {
        uint256 idle;
        uint256 vault; // min(booked, what the shares redeem for now)
        uint256 vaultLiquid;
        bool readable; // false: the adapter's read reverted (the vault counts 0 here and nothing is reported from it)
    }

    IERC20 public immutable usd;
    IMinterHub public immutable hub;

    Leg[] internal legs;
    /// @notice A stable's leg index + 1 (0 = not listed).
    mapping(address stable => uint256) public legIndex;
    /// @notice An adapter the Safe dropped with `abandonVault`: its leg's index + 1 (0 = none). `recover` pulls from it.
    mapping(address adapter => uint256) public strandedOf;

    uint8 private constant CLEAR = 0;
    uint8 private constant FROZEN = 1;
    uint8 private constant UNREADABLE = 2;

    error UnknownStable();
    error UnknownKind();
    error BadConfig();
    error ZeroAmount();
    error ZeroOut();
    error Slippage(uint256 out);
    error MintClosed();
    error OutOfBand();
    error StableFrozen();
    error Impaired();
    error OverCap();
    error OverDaily();
    error ExceedsLiquid(uint256 maxIn);
    error NoAdapter();
    error NothingToDo();
    error VaultStuck();
    error WouldShort();
    error PullGas();

    event LegAdded(uint256 indexed index, address indexed stable);
    event Minted(address indexed stable, address indexed from, address indexed to, uint256 amountIn, uint256 out, uint256 fee);
    event Redeemed(address indexed stable, address indexed from, address indexed to, uint256 amountIn, uint256 out, uint256 burned);
    event BandClosed(uint256 indexed index);
    event BandOpened(uint256 indexed index);
    event Halted(uint256 indexed index);
    event Reopened(uint256 indexed index);
    event LossReported(uint256 indexed index, uint256 amount);
    event Rebalanced(uint256 indexed index, uint256 inVault, uint256 idle);
    event Harvested(uint256 indexed index, uint256 amount);
    event CapsSet(uint256 indexed index, uint128 cap, uint128 dailyCap);
    event CurveSet(uint256 indexed index, uint128 target, uint64 feeMin, uint64 feeMax, uint64 mintFeeMax);
    event YieldSet(uint256 indexed index, address adapter, uint16 yieldBps, uint16 idleBps, uint128 idleFloor, uint16 maxYieldBps);
    event BandSet(uint256 indexed index, address feed, uint32 maxAge, uint16 bandBps, uint32 reopenDelay, bytes4 freezeSelector);
    event VaultAbandoned(uint256 indexed index, address indexed adapter, uint256 booked);
    event Recovered(uint256 indexed index, address indexed adapter, uint256 amount);

    /// @param launchLegs The chain's legs at launch. A leg's adapter, if any, is deployed first for this
    /// contract's (predicted) address.
    constructor(IERC20 usd_, IMinterHub hub_, address governor_, LegConfig[] memory launchLegs) GovernedByKind(governor_) {
        if (address(usd_) == address(0) || address(hub_) == address(0)) revert ZeroAddress();
        (usd, hub) = (usd_, hub_);
        if (launchLegs.length > MAX_LEGS) revert BadConfig();
        for (uint256 i; i < launchLegs.length; ++i) {
            _checkLeg(launchLegs[i]);
            _addLeg(launchLegs[i]);
        }
    }

    // ---------------------------------------------------------------- users

    /// @inheritdoc IStableModule
    function mint(address stable, uint256 amountIn, uint256 minOut, address to) external nonReentrant returns (uint256 out) {
        Leg storage l = _legOf(stable);
        if (to == address(0)) revert ZeroAddress();
        (uint256 scale, uint256 liquidWad, uint256 price) = _mintState(l);
        // The row's reported loss is settled first (held imdUSD, then owned value: `_settle`), BEFORE the deposit arrives, so
        // no deposit is ever counted as value the leg owns.
        _settle();
        // Balance-delta accounting: USDC and USDG are upgradeable, so what arrived is what counts (T12).
        uint256 before = IERC20(stable).balanceOf(address(this));
        IERC20(stable).safeTransferFrom(msg.sender, address(this), amountIn);
        uint256 got = IERC20(stable).balanceOf(address(this)) - before;
        uint256 fee;
        (out, fee) = _mintOut(l, liquidWad, got * scale, price);
        if (out == 0) revert ZeroOut();
        if (out < minOut) revert Slippage(out);
        _spendDaily(l, out);
        // Held imdUSD (left after `_settle` paid the row's loss with it) serves the mint; the hub mints the rest.
        uint256 held = usd.balanceOf(address(this));
        uint256 fromHeld = held < out ? held : out;
        uint256 fresh = out - fromHeld;
        if (fresh != 0) {
            uint256 m = l.minted + fresh;
            if (m > l.cap) revert OverCap();
            l.minted = uint128(m);
            hub.mint(to, fresh);
        }
        if (fromHeld != 0) usd.safeTransfer(to, fromHeld);
        emit Minted(stable, msg.sender, to, got, out, fee);
    }

    /// @inheritdoc IStableModule
    /// @dev Reads no feed, no flag set by governance and no hub number but the burn, which the hub never blocks.
    function redeem(address stable, uint256 amountIn, uint256 minOut, address to) external nonReentrant returns (uint256 out) {
        Leg storage l = _legOf(stable);
        if (amountIn == 0) revert ZeroAmount();
        if (to == address(0)) revert ZeroAddress();
        uint256 scale = 10 ** l.exp;
        // A frozen balance cannot be sent: it is not liquid. What the vault holds still is, and is paid straight out (T4).
        bool frozen = _freeze(l) == FROZEN;
        Snap memory s = _snap(l);
        uint256 minted = l.minted;
        bool short = (s.idle + s.vault) * scale < minted;
        bool refused;
        // Goal audit SEL-1 (P4): the exit is priced on the liquidity as it stood BEFORE the pull, as `quoteRedeem` prices it:
        // the vault's withdraw rounding (shares up, assets down) takes a unit of liquid that the quote never saw. The caps
        // (idle paid, the P1 trim) still read the post-pull state, so the rounding unit is the exiter's, never the leg's.
        uint256 liquidWad = ((frozen ? 0 : s.idle) + s.vaultLiquid) * scale;
        if (!frozen && s.vaultLiquid != 0) {
            // Pull what this exit can need from the vault BEFORE pricing. If the vault does not release it, the exit is
            // priced on the idle part alone (P10): a stuck vault raises the fee, it never blocks the idle buffer.
            uint256 upper = amountIn / scale;
            if (upper > s.idle) {
                uint256 need = upper - s.idle;
                if (need > s.vaultLiquid) need = s.vaultLiquid;
                // Wave-7 judge L6: a vault that broke its word had its share cut to 0 (`_pull`): exits stop calling it.
                bool pulled = l.yieldBps != 0 && _pull(l, need, address(this));
                s = _snap(l);
                // A refusal prices on idle alone (P10), as before.
                if (!pulled) (liquidWad, refused) = (s.idle * scale, true);
            }
        }
        (uint256 target, uint256 f1) = (l.target, l.feeMax);
        uint256 f0 = short ? f1 : l.feeMin; // R < minted: the fee is feeMax (T5)
        uint256 maxIn = liquidWad + _exitFee(liquidWad, liquidWad, target, f0, f1);
        // Wave-6 stable J0: once the vault refused, the exit never reverts for its size or its price, or the revert would
        // undo the halt `_pull` wrote. An exit idle cannot serve as asked returns 0 with nothing moved; the halt (and the
        // dropped REOPEN) stand. Anyone can make a refusal stick this way, with no imdUSD.
        // Nothing liquid reads ExceedsLiquid(0): maxIn is 0 then and amountIn is not (was the `Empty` error; wave-6 size).
        if (amountIn > maxIn) {
            if (refused) return 0;
            revert ExceedsLiquid(maxIn);
        }
        out = _exitOut(liquidWad, amountIn, target, f0, f1) / scale;
        if (!frozen && out > s.idle) out = s.idle;
        uint256 burn = amountIn < minted ? amountIn : minted;
        // P1 in exact integers: vault rounding on the pull may have cost a unit; the exit carries it, not the leg.
        if (!short) {
            uint256 most = _most(s.idle + s.vault, minted, amountIn, scale);
            if (out > most) out = most;
        }
        if (out == 0 || out < minOut) {
            if (refused) return 0;
            if (out == 0) revert ZeroOut();
            revert Slippage(out);
        }
        usd.safeTransferFrom(msg.sender, address(this), amountIn);
        if (burn != 0) {
            l.minted = uint128(minted - burn);
            hub.burn(burn);
        }
        if (frozen) {
            if (!_pull(l, out, to)) revert VaultStuck();
            // Goal audit 2 SM-M1: the trim above read the PRE-pull reserve and this pull pays the exiter straight from the
            // vault, so its withdraw rounding is checked here: an exit never opens R < minted (the exiter asks less).
            s = _snap(l);
            if (!short && (s.idle + s.vault) * scale < l.minted) revert WouldShort();
        } else {
            IERC20(stable).safeTransfer(to, out);
        }
        emit Redeemed(stable, msg.sender, to, amountIn, out, burn);
    }

    /// @inheritdoc IStableModule
    function poke(address stable) external nonReentrant {
        (uint256 n, Leg storage l) = _legN(stable);
        (, bool good) = _price(l, false);
        good = good && _freeze(l) == CLEAR;
        if (!good) {
            if (!l.bandClosed) emit BandClosed(n - 1);
            (l.bandClosed, l.goodSince) = (true, 0);
        } else if (l.bandClosed) {
            uint40 since = l.goodSince;
            if (since == 0) l.goodSince = since = uint40(block.timestamp);
            if (block.timestamp - since >= l.reopenDelay) {
                (l.bandClosed, l.goodSince) = (false, 0);
                emit BandOpened(n - 1);
            }
        }
        // P1: a shortfall is reported to the hub (its brake reads it), never left to grow. Not from an unreadable vault.
        Snap memory s = _snap(l);
        uint256 backed = (s.idle + s.vault) * 10 ** l.exp;
        if (s.readable && backed < l.minted) _report(n - 1, l, l.minted - backed);
        uint256 owed = _settle();
        // a review before wave 6: what the row still owes after the held imdUSD is turned back into outstanding from the value
        // THIS leg owns (R - minted), when the leg is priced in band, unfrozen and sound: `hub.restore` (bad back to outstanding;
        // reserve-paid loss minted back into the hub's reserve), and `minted` rises by it, so R >= minted holds and no imdUSD
        // that backs a leg is burned. A loss reported in a freeze that lifts is settled by the next poke of the leg, with the leg
        // open and outstanding. A leg's fees and toll (owned value) pay the row's loss the same way.
        // Wave-6 stable J2 (P2: minted <= cap): the restore also stops at the leg's cap, so `lowerCaps` is the Safe's instant
        // stop on it.
        uint256 m = l.minted;
        uint256 c = l.cap;
        if (owed != 0 && good && _sound(l, s, 10 ** l.exp) && backed > m && c > m) {
            uint256 own = backed - m;
            if (own > owed) own = owed;
            if (own > c - m) own = c - m;
            l.minted += uint128(hub.restore(own));
        }
    }

    /// @inheritdoc IStableModule
    function rebalance(address stable) external nonReentrant returns (uint256 inVault) {
        (uint256 n, Leg storage l) = _legN(stable);
        address a = l.adapter;
        if (a == address(0)) revert NoAdapter();
        if (_freeze(l) == FROZEN) revert StableFrozen(); // nothing is pulled into a frozen balance
        _harvest(n - 1, l);
        Snap memory s = _snap(l);
        if (!s.readable) revert Impaired();
        uint256 scale = 10 ** l.exp;
        uint256 r = s.idle + s.vault;
        bool healthy = r * scale >= l.minted;
        uint256 want = _vaultTarget(l, r, scale);
        if (s.vault < want) {
            // Wave-6 stable J1 (P1, the 80% bound): never deposit into a vault that reads short or whose leg is halted (a
            // loss or a refusal); the withdraw branch stays open. Wave-7 judge M1 (P4): the VAULT, not only the leg: never
            // into a vault that releases nothing now, or reads under what was put in (beyond 1 ppm of rounding) while the
            // leg's owned value hides it from R >= minted (`_sound` = R >= minted and, if the vault holds any, it releases some).
            if (l.halted || !_sound(l, s, scale) || (l.booked - s.vault) * 1e6 > l.booked) revert Impaired();
            uint256 dep = want - s.vault;
            if (dep * BPS < r * MIN_MOVE_BPS) revert NothingToDo();
            IERC20(stable).safeTransfer(a, dep);
            IYieldAdapter(a).deposit(dep);
            l.booked += uint128(dep);
            // Goal audit SDC-1 (P1/C2, the wave-7 M1 guard made whole): the vault is read AFTER the deposit, also when
            // nothing was booked before it (a fresh or successor vault, which the check above cannot read): it must read
            // what it was given and release this deposit now (both within 1 ppm of rounding), or the deposit is undone.
            s = _snap(l);
            uint256 b = l.booked;
            if (!s.readable || (b - s.vault) * 1e6 > b || dep > s.vaultLiquid + dep / 1e6) revert Impaired();
        } else {
            uint256 wd = s.vault - want;
            if (wd > s.vaultLiquid) wd = s.vaultLiquid;
            if (wd == 0 || (want != 0 && wd * BPS < r * MIN_MOVE_BPS)) revert NothingToDo();
            // A vault that does not pay what it says it releases: the leg is halted (kept), `poke` reports what it lost.
            if (!_pull(l, wd, address(this))) return 0;
        }
        s = _snap(l);
        // Vault rounding is never allowed to open a shortfall (P1): with nothing owned yet, the move waits for a fee.
        if (healthy && (s.idle + s.vault) * scale < l.minted) revert WouldShort();
        inVault = s.vault;
        emit Rebalanced(n - 1, inVault, s.idle);
    }

    /// @inheritdoc IStableModule
    function harvest(address stable) external nonReentrant returns (uint256 recognised) {
        (uint256 n, Leg storage l) = _legN(stable);
        return _harvest(n - 1, l);
    }

    // ---------------------------------------------------------------- the Safe: instant, tightening only

    /// @notice Close a leg's minting at once. Exits stay open. Reopening takes REOPEN (48 h).
    function close(uint256 index) external onlyGovernor {
        _report(index, _leg(index), 0); // the halt alone (a pending REOPEN dies with it)
    }

    /// @notice Lower a leg's cap and daily cap at once (each to min(current, given)).
    function lowerCaps(uint256 index, uint128 cap, uint128 dailyCap) external onlyGovernor {
        Leg storage l = _leg(index);
        _clear(SET_CAPS | uint8(index));
        if (cap < l.cap || dailyCap < l.dailyCap) {
            if (cap < l.cap) l.cap = cap;
            if (dailyCap < l.dailyCap) l.dailyCap = dailyCap;
            emit CapsSet(index, l.cap, l.dailyCap);
        }
    }

    /// @notice Lower the share of a leg's reserve its vault may hold, at once (0 = all back to idle at the next
    /// `rebalance`, which anyone may call). After `lowerYield(i, 0)` (or the automatic cut in `_pull`), an exit larger than
    /// the idle reserve no longer calls the vault: it is priced on idle alone and returns 0 (nothing moved, no revert) instead
    /// of ExceedsLiquid, until someone's `rebalance` brings the vault's part home (a review before this snapshot; wave-7 2-L6 info).
    function lowerYield(uint256 index, uint16 yieldBps) external onlyGovernor {
        Leg storage l = _leg(index);
        _clear(SET_YIELD | uint8(index));
        if (yieldBps < l.yieldBps) {
            l.yieldBps = yieldBps;
            emit YieldSet(index, l.adapter, yieldBps, l.idleBps, l.idleFloor, l.maxYieldBps);
        }
    }

    /// @notice Declare up to `amount` of a leg's outstanding lost (an issuer freeze, a vault that will not pay): it moves
    /// to the hub's loss counter and the leg's minting closes. Clamped to the leg's outstanding.
    function reportLoss(uint256 index, uint256 amount) external onlyGovernor nonReentrant {
        Leg storage l = _leg(index);
        if (amount > l.minted) amount = l.minted;
        _report(index, l, amount);
    }

    /// @notice Drop a leg's vault at once WITHOUT calling it (a vault whose views or withdrawals revert would
    /// otherwise hold the leg for good, since SET_YIELD empties the old vault first). The leg then counts idle only, its
    /// minting closes (REOPEN, 48 h), and a shortfall this opens is reported to the hub now. The shares stay with the old
    /// adapter: anyone may `recover` what it releases later, into this leg's idle reserve. A new vault is SET_YIELD (48 h).
    /// Never reverts on a leg with no vault. Wave-7 judge M2: names the adapter it drops; any other (a matured SET_YIELD
    /// applied by anyone in front switched the leg to a successor) is left as it is, without a revert.
    function abandonVault(uint256 index, address adapter) external onlyGovernor nonReentrant {
        Leg storage l = _leg(index);
        _clear(SET_YIELD | uint8(index));
        address a = l.adapter;
        if (a == address(0) || a != adapter) return;
        strandedOf[a] = index + 1;
        emit VaultAbandoned(index, a, l.booked);
        (l.adapter, l.booked, l.yieldBps) = (address(0), 0, 0);
        uint256 backed = IERC20(l.stable).balanceOf(address(this)) * 10 ** l.exp;
        _report(index, l, backed < l.minted ? l.minted - backed : 0);
    }

    /// @notice Pull what an abandoned adapter releases now back into its leg's idle reserve (anyone). What arrives backs the
    /// leg's outstanding first; past it, it is reserve the leg owns (and the exits it pays bring in the imdUSD that `poke`
    /// burns against the hub loss reported when the vault was dropped).
    function recover(address adapter) external nonReentrant returns (uint256 got) {
        uint256 n = strandedOf[adapter];
        if (n == 0) revert NoAdapter();
        IERC20 t = IERC20(legs[n - 1].stable);
        uint256 before = t.balanceOf(address(this));
        IYieldAdapter(adapter).withdraw(IYieldAdapter(adapter).liquid(), address(this));
        got = t.balanceOf(address(this)) - before;
        emit Recovered(n - 1, adapter, got);
    }

    // ---------------------------------------------------------------- views

    function legCount() external view returns (uint256) {
        return legs.length;
    }

    /// @notice Everything stored for leg `index`.
    function leg(uint256 index) external view returns (Leg memory) {
        return _leg(index);
    }

    /// @notice Whether `mint` would pass its state checks now (not the cap, the daily bucket or the hub's room).
    function mintOpen(address stable) public view returns (bool) {
        Leg storage l = _legOf(stable);
        if (l.halted || l.bandClosed) return false;
        (, bool inBand) = _price(l, true);
        if (!inBand || _freeze(l) != CLEAR) return false;
        return _sound(l, _snap(l), 10 ** l.exp);
    }

    /// @inheritdoc IStableModule
    function quoteMint(address stable, uint256 amountIn) external view returns (uint256 out, uint256 fee) {
        Leg storage l = _legOf(stable);
        if (!mintOpen(stable)) return (0, 0);
        (uint256 scale, uint256 liquidWad, uint256 price) = _mintState(l);
        return _mintOut(l, liquidWad, amountIn * scale, price);
    }

    /// @inheritdoc IStableModule
    function quoteRedeem(address stable, uint256 amountIn) external view returns (uint256 out, uint256 fee) {
        Leg storage l = _legOf(stable);
        (uint256 scale, uint256 liquidWad, uint256 f0, uint256 f1, uint256 most) = _exitState(l, amountIn);
        if (liquidWad == 0 || amountIn > liquidWad + _exitFee(liquidWad, liquidWad, l.target, f0, f1)) return (0, 0);
        out = _exitOut(liquidWad, amountIn, l.target, f0, f1) / scale;
        if (out > most) out = most;
        fee = amountIn - out * scale;
    }

    /// @inheritdoc IStableModule
    function maxRedeem(address stable) external view returns (uint256) {
        Leg storage l = _legOf(stable);
        (, uint256 liquidWad, uint256 f0, uint256 f1,) = _exitState(l, type(uint256).max); // the largest exit: as `redeem` prices it
        return liquidWad + _exitFee(liquidWad, liquidWad, l.target, f0, f1);
    }


    /// @inheritdoc IStableModule
    function assets() external view returns (uint256 total) {
        total = usd.balanceOf(address(this));
        uint256 n = legs.length;
        for (uint256 i; i < n; ++i) {
            Leg storage l = legs[i];
            if (legIndex[l.stable] != i + 1) continue; // a leg replaced by a relisting: its balance is the new leg's
            Snap memory s = _snap(l);
            total += (s.idle + s.vault) * 10 ** l.exp;
        }
    }

    // ---------------------------------------------------------------- pricing (pure)

    /// @dev The integral of f from `liq - x` to `liq`, rounded up. All in 18 decimals; `f0` at or above `target`, `f1` empty.
    function _exitFee(uint256 liq, uint256 x, uint256 target, uint256 f0, uint256 f1) internal pure returns (uint256 fee) {
        uint256 lo = liq - x;
        if (liq > target) fee = Math.mulDiv(liq - (lo > target ? lo : target), f0, WAD, Math.Rounding.Ceil);
        if (lo < target) {
            uint256 hi = liq < target ? liq : target;
            uint256 w = hi - lo;
            // w x f1 - (f1 - f0) x (hi^2 - lo^2) / (2 x target)
            fee += Math.mulDiv(w, f1, WAD, Math.Rounding.Ceil) - Math.mulDiv((f1 - f0) * w, hi + lo, 2 * target * WAD);
        }
    }

    /// @dev The integral of g from `liq` to `liq + x`, rounded up. g(l) = g1 x min(1, l / target).
    function _mintFee(uint256 liq, uint256 x, uint256 target, uint256 g1) internal pure returns (uint256 fee) {
        uint256 top = liq + x;
        if (top > target) fee = Math.mulDiv(top - (liq > target ? liq : target), g1, WAD, Math.Rounding.Ceil);
        if (liq < target) {
            uint256 hi = top < target ? top : target;
            fee += Math.mulDiv(g1 * (hi - liq), hi + liq, 2 * target * WAD, Math.Rounding.Ceil);
        }
    }

    /// @dev The most stable (18 decimals) `q` imdUSD buys out of a liquid reserve `liq`: the largest x found with
    /// x + _exitFee(liq, x) <= q. The caller has checked q <= liq + _exitFee(liq, liq). The closed form (flat above the
    /// target, a quadratic below) is only a first guess: the result is whatever passes the exact, rounded-up cost, so an
    /// error in the guess can only cost the user dust, never the leg.
    function _exitOut(uint256 liq, uint256 q, uint256 target, uint256 f0, uint256 f1) internal pure returns (uint256 x) {
        uint256 y;
        if (liq > target) {
            uint256 a = liq - target;
            uint256 ca = a + Math.mulDiv(a, f0, WAD, Math.Rounding.Ceil);
            if (q <= ca) return Math.mulDiv(q, WAD, WAD + f0);
            y = a;
            uint256 rem = q - ca;
            uint256 d = f1 - f0;
            if (d == 0) {
                y += Math.mulDiv(rem, WAD, WAD + f1);
            } else {
                uint256 b = WAD + f0; // 1 + f(target)
                y += Math.mulDiv(target, Math.sqrt(b * b + Math.mulDiv(2 * rem * d, WAD, target)) - b, d);
            }
        } else {
            uint256 d = f1 - f0;
            if (d == 0) {
                y = Math.mulDiv(q, WAD, WAD + f1);
            } else {
                uint256 b = WAD + f1 - d * liq / target; // 1 + f(liq), rounded up
                y = Math.mulDiv(target, Math.sqrt(b * b + Math.mulDiv(2 * q * d, WAD, target)) - b, d);
            }
        }
        if (y > liq) y = liq;
        bool lifted;
        for (;;) {
            uint256 c = y + _exitFee(liq, y, target, f0, f1);
            if (c > q) {
                uint256 over = c - q; // the cost falls by at least 1 per unit of y
                y = y > over ? y - over : 0;
                continue;
            }
            if (lifted) break;
            lifted = true;
            uint256 up = Math.mulDiv(q - c, WAD, WAD + f1); // the cost rises by at most 1 + f1 per unit of y
            if (up == 0) break;
            y = y + up > liq ? liq : y + up;
        }
        return y;
    }

    // ---------------------------------------------------------------- internals

    function _legOf(address stable) internal view returns (Leg storage l) {
        (, l) = _legN(stable);
    }

    /// @dev A stable's leg and its index + 1.
    function _legN(address stable) internal view returns (uint256 n, Leg storage) {
        n = legIndex[stable];
        if (n == 0) revert UnknownStable();
        return (n, legs[n - 1]);
    }

    function _leg(uint256 index) internal view returns (Leg storage) {
        if (index >= legs.length) revert UnknownStable();
        return legs[index];
    }

    function _snap(Leg storage l) internal view returns (Snap memory s) {
        s.idle = IERC20(l.stable).balanceOf(address(this));
        s.readable = true;
        uint256 b = l.booked;
        if (b != 0) {
            address a = l.adapter;
            // Wave-6 stable J7: a fixed stipend, so a view that burns its gas costs an exit at most VIEW_GAS, not 63/64 of it.
            // Wave-7 judge info (P8): read raw, so an answer under 32 bytes (or no code) is unreadable here, never a revert
            // of the caller's decode (which no `catch` covers).
            uint256 v;
            (s.readable, v) = _view(a, IYieldAdapter.assets.selector);
            if (s.readable) {
                s.vault = v < b ? v : b;
                if (s.vault != 0) {
                    (bool ok, uint256 q) = _view(a, IYieldAdapter.liquid.selector);
                    if (ok) s.vaultLiquid = q < s.vault ? q : s.vault;
                }
            }
        }
    }

    /// @dev One uint256 view of an adapter with VIEW_GAS: false if it reverts or answers under 32 bytes.
    function _view(address a, bytes4 sel) private view returns (bool ok, uint256 v) {
        assembly ("memory-safe") {
            mstore(0, sel)
            ok := staticcall(VIEW_GAS, a, 0, 4, 0, 0x20)
            ok := and(ok, gt(returndatasize(), 31)) // after the call (Yul evaluates arguments right to left)
            v := mload(0)
        }
    }

    /// @dev The answer in 18 decimals and whether it is fresh and inside the band. Anything unreadable is out of band.
    /// With `held` (mint), also every answer of the feed over the last `reopenDelay` was in band, read from the
    /// feed's own round history, so a depeg that began and ended between two pokes still holds minting shut for the delay.
    /// The walk goes back from the latest round: each older round read was the answer for part of the window, and it ends
    /// at the first round published at or before the window's start. A round that cannot be read ends the history (a new
    /// aggregator phase, or a feed that keeps none): nothing before it is visible here. More than MAX_ROUNDS rounds inside
    /// the window reads as out of band.
    function _price(Leg storage l, bool held) internal view returns (uint256 p, bool inBand) {
        (uint256 id, uint256 at) = (type(uint256).max, 0);
        (p, at, id) = _round(l, id);
        if (p == 0 || at > block.timestamp || block.timestamp - at > l.maxAge) return (0, false);
        inBand = _inBand(l, p);
        if (!inBand || !held) return (p, inBand);
        uint256 cut = block.timestamp - l.reopenDelay;
        for (uint256 k; at > cut; ++k) {
            if (k == MAX_ROUNDS || id == 0) return (p, false);
            uint256 a;
            (a, at,) = _round(l, --id);
            // No older round readable (the call failed or the round has no time): the history this check can see starts here.
            // Wave-6 stable J8: a round that WAS read with an answer <= 0 or absurd (a == 0, at != 0) is out of band.
            if (at == 0) break;
            if (!_inBand(l, a)) return (p, false);
        }
    }

    /// @dev One round of the leg's feed (`id` = max: the latest): its answer in 18 decimals (0 if the call fails or the
    /// answer is not positive, absurd or has no time), when it was published, and its round id.
    function _round(Leg storage l, uint256 id) internal view returns (uint256 p, uint256 at, uint256 rid) {
        address feed = l.feed;
        int256 a;
        bool ok;
        assembly ("memory-safe") {
            let m := mload(0x40)
            switch id
            case 0xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff { mstore(m, shl(224, 0xfeaf968c)) } // latestRoundData()
            default {
                mstore(m, shl(224, 0x9a6fc8f5)) // getRoundData(uint80)
                mstore(add(m, 4), id)
            }
            ok := staticcall(gas(), feed, m, 0x24, m, 0xa0)
            ok := and(ok, gt(returndatasize(), 159)) // after the call (Yul evaluates arguments right to left)
            if ok {
                rid := mload(m)
                a := mload(add(m, 0x20))
                at := mload(add(m, 0x60))
            }
        }
        if (ok && a > 0 && a <= 1e30 && at != 0) p = uint256(a) * 10 ** (18 - l.feedDec);
    }

    function _inBand(Leg storage l, uint256 p) internal view returns (bool) {
        uint256 band = uint256(l.bandBps) * 1e14;
        return p >= WAD - band && p <= WAD + band;
    }

    /// @dev Is this contract's balance of the leg's stable frozen by its issuer. An unreadable flag closes minting
    /// (UNREADABLE) but does not stop an exit from trying the idle balance.
    function _freeze(Leg storage l) internal view returns (uint8) {
        bytes4 sel = l.freezeSelector;
        if (sel == bytes4(0)) return CLEAR;
        (bool ok, bytes memory data) = l.stable.staticcall(abi.encodeWithSelector(sel, address(this)));
        if (!ok || data.length < 32) return UNREADABLE;
        uint256 v = abi.decode(data, (uint256));
        // a review before wave 6: only a bool `true` (exactly 1) is a freeze; any other word (a balance, an address) is not a flag this
        // contract understands, so it closes minting but never stops an exit.
        return v == 0 ? CLEAR : v == 1 ? FROZEN : UNREADABLE;
    }

    /// @dev The checks of a mint (reverting) and the numbers its price needs.
    function _mintState(Leg storage l) internal view returns (uint256 scale, uint256 liquidWad, uint256 price) {
        if (l.halted || l.bandClosed) revert MintClosed();
        bool inBand;
        (price, inBand) = _price(l, true);
        if (!inBand) revert OutOfBand();
        if (_freeze(l) != CLEAR) revert StableFrozen();
        Snap memory s = _snap(l);
        scale = 10 ** l.exp;
        if (!_sound(l, s, scale)) revert Impaired();
        liquidWad = (s.idle + s.vaultLiquid) * scale;
    }

    /// @dev May the leg mint on this reserve: the vault readable, the reserve >= the outstanding, and a vault holding part
    /// of it releasing something now (a vault that releases nothing, as ERC-4626 says a paused one must report, closes
    /// minting while it lasts; exits are still priced on what is liquid, P10).
    function _sound(Leg storage l, Snap memory s, uint256 scale) internal view returns (bool) {
        return s.readable && (s.idle + s.vault) * scale >= l.minted && (s.vault == 0 || s.vaultLiquid != 0);
    }

    function _mintOut(Leg storage l, uint256 liquidWad, uint256 inWad, uint256 price) internal view returns (uint256 out, uint256 fee) {
        fee = _mintFee(liquidWad, inWad, l.target, l.mintFeeMax);
        out = (inWad - fee) * (price < WAD ? price : WAD) / WAD;
    }

    /// @dev What `redeem` prices on, without its vault pull (a view cannot pull): the quote assumes the vault releases
    /// what it says it does. `most` = the P1 trim of an exit of `amountIn`, in stable units, as `redeem` computes it.
    /// A leg whose vault share is 0 (`yieldBps`, cut by the Safe or after a refusal) never calls its vault from `redeem`:
    /// an exit larger than idle is priced on idle alone, so the views count the vault's liquid part only for an exit idle
    /// covers (an internal review: the views promised an exit `redeem` returned 0 for). Under an issuer freeze
    /// `redeem` pays straight out of the vault whatever the share (a review): the vault counts then.
    function _exitState(Leg storage l, uint256 amountIn)
        internal
        view
        returns (uint256 scale, uint256 liquidWad, uint256 f0, uint256 f1, uint256 most)
    {
        scale = 10 ** l.exp;
        Snap memory s = _snap(l);
        bool frozen = _freeze(l) == FROZEN;
        if (!frozen && l.yieldBps == 0 && amountIn / scale > s.idle) s.vaultLiquid = 0;
        liquidWad = ((frozen ? 0 : s.idle) + s.vaultLiquid) * scale;
        f1 = l.feeMax;
        uint256 minted = l.minted;
        uint256 r = s.idle + s.vault;
        bool short = r * scale < minted;
        f0 = short ? f1 : l.feeMin;
        most = short ? type(uint256).max : _most(r, minted, amountIn, scale);
    }

    /// @dev The P1 trim: the most stable (its units) an exit of `amountIn` may pay out of a reserve `r` and leave R x scale >=
    /// what stays outstanding.
    function _most(uint256 r, uint256 minted, uint256 amountIn, uint256 scale) internal pure returns (uint256) {
        uint256 keep = Math.ceilDiv(minted - (amountIn < minted ? amountIn : minted), scale);
        return r > keep ? r - keep : 0;
    }

    function _dayUsed(Leg storage l) internal view returns (uint256 used) {
        used = l.dayUsed;
        uint256 refill = uint256(l.dailyCap) * (block.timestamp - l.dayAt) / 1 days;
        used = used > refill ? used - refill : 0;
    }

    /// @dev The daily bucket: it empties in a straight line at `dailyCap` a day, so any window of w days mints at most
    /// dailyCap x (1 + w). No boundary to straddle.
    function _spendDaily(Leg storage l, uint256 out) internal {
        uint256 used = _dayUsed(l) + out;
        if (used > l.dailyCap) revert OverDaily();
        (l.dayUsed, l.dayAt) = (uint128(used), uint40(block.timestamp));
    }

    /// @dev Take `amount` out of the leg's vault to `to`. False if the vault refuses or pays `to` less than `amount`; either
    /// way the vault broke its word (it was asked for no more than it said it releases), so the leg's minting is halted
    /// (REOPEN, 48 h). A short payment's shares are gone: `booked` drops by `amount` and the reserve reads what is left.
    /// A review before wave 7: a failure is a refusal only if the call could give the vault ~PULL_GAS; with less the caller may have
    /// starved it (EIP-150 keeps 1/64 to finish the exit), so it reverts and the halt is not written.
    function _pull(Leg storage l, uint256 amount, address to) internal returns (bool ok) {
        IERC20 t = IERC20(l.stable);
        uint256 before = t.balanceOf(to);
        uint256 g = gasleft();
        try IYieldAdapter(l.adapter).withdraw(amount, to) {
            uint256 b = l.booked;
            l.booked = uint128(b > amount ? b - amount : 0);
            ok = t.balanceOf(to) - before >= amount;
        } catch {}
        if (!ok) {
            if (g < PULL_GAS) revert PullGas();
            // Wave-7 judge L3: the stable itself refusing to move (an issuer pause, this contract frozen under a flag the
            // leg does not read as 1) is not the vault's word: nothing is written (as VaultStuck / StableFrozen).
            t.safeTransfer(address(this), 0);
            // Wave-7 judge L6: the vault broke its word: its share is cut to 0 (as `lowerYield(i, 0)`), so exits stop calling
            // it (a stranger could repeat a refused exit for free and charge the leg a short pay each time) and anyone's
            // `rebalance` brings the rest home in ONE pull. Restoring the share is SET_YIELD (48 h), beside REOPEN.
            // A review (FR3): as `lowerYield(i, 0)`, a pending SET_YIELD of the leg dies with the cut (one proposed before
            // the refusal, applied by anyone after it, would restore the share and the free repeat with it); the cut is
            // announced as YieldSet, like every other change of the share.
            uint256 i = legIndex[l.stable] - 1;
            l.yieldBps = 0;
            _clear(SET_YIELD | uint8(i));
            emit YieldSet(i, l.adapter, 0, l.idleBps, l.idleFloor, l.maxYieldBps);
            _report(i, l, 0); // the halt alone; wave-6 D5: a pending REOPEN dies with it
        }
    }

    /// @dev Recognise the vault's gain since the last call, at most `maxYieldBps` a year on the amount booked (T11: a share
    /// price pushed up for a block is not reserve). A fall needs no call: the reserve reads min(booked, redeemable).
    function _harvest(uint256 index, Leg storage l) internal returns (uint256 rec) {
        uint256 b = l.booked;
        uint256 dt = block.timestamp - l.harvestedAt;
        if (b == 0 || dt == 0) {
            l.harvestedAt = uint40(block.timestamp);
            return 0;
        }
        // Wave-6 stable J3: the clock moves only on a read that answered, so a short-gassed call (or any failed read) never
        // throws the elapsed allowance away.
        // Wave-7 judge L8: ... and only on a read above booked, so a harvest at a one-block dip keeps the allowance. Read raw
        // (`_view`, wave-7 info class): an answer under 32 bytes is no answer here either.
        (bool ok, uint256 v) = _view(l.adapter, IYieldAdapter.assets.selector);
        if (ok && v > b) {
            l.harvestedAt = uint40(block.timestamp);
            rec = v - b;
            uint256 allow = b * l.maxYieldBps * dt / (BPS * 365 days);
            if (rec > allow) rec = allow;
            if (rec != 0) {
                l.booked = uint128(b + rec);
                emit Harvested(index, rec);
            }
        }
    }

    /// @dev Stable units the vault should hold: at most `yieldBps` of the reserve, leaving idle at least
    /// max(`idleBps` of it, the first `idleFloor`).
    function _vaultTarget(Leg storage l, uint256 r, uint256 scale) internal view returns (uint256 want) {
        uint256 idleMin = Math.mulDiv(r, l.idleBps, BPS, Math.Rounding.Ceil);
        uint256 floor_ = l.idleFloor / scale;
        if (floor_ > r) floor_ = r;
        if (floor_ > idleMin) idleMin = floor_;
        want = r * l.yieldBps / BPS;
        if (want > r - idleMin) want = r - idleMin;
    }

    /// @dev Pay what the row owes (`hub.lossOf`: bad + reserve-covered) with the imdUSD this contract holds: `hub.restore` moves
    /// it back to outstanding and `hub.burn` retires it (bad burns; reserve-covered is minted back into the hub's reserve).
    /// Returns what is still owed.
    function _settle() internal returns (uint256 owed) {
        (owed,) = hub.lossOf(address(this));
        uint256 held = usd.balanceOf(address(this));
        if (owed != 0 && held != 0) {
            uint256 paid = hub.restore(held < owed ? held : owed);
            hub.burn(paid);
            owed -= paid;
        }
    }

    /// @dev Move `amount` of the leg's outstanding to the hub's loss counter and close its minting.
    function _report(uint256 index, Leg storage l, uint256 amount) internal {
        _clear(REOPEN | uint8(index));
        if (!l.halted) {
            l.halted = true;
            emit Halted(index);
        }
        if (amount == 0) return;
        uint256 moved = hub.reportLoss(amount);
        l.minted -= uint128(moved);
        emit LossReported(index, moved);
    }

    // ---------------------------------------------------------------- governance (48 h)

    function _checkCurve(uint256 f0, uint256 f1, uint256 g1) internal pure {
        if (f0 > f1 || f1 > MAX_EXIT_FEE || g1 > MAX_MINT_FEE) revert BadConfig();
    }

    function _checkYield(address stable, address adapter, uint256 yieldBps, uint256 idleBps, uint256 rateBps) internal view {
        if (yieldBps > MAX_YIELD_BPS || idleBps > BPS || rateBps > MAX_YIELD_RATE_BPS) revert BadConfig();
        if (adapter == address(0)) {
            if (yieldBps != 0) revert BadConfig();
        } else if (
            adapter.code.length == 0 || strandedOf[adapter] != 0 || IYieldAdapter(adapter).asset() != stable
                || IYieldAdapter(adapter).module() != address(this)
        ) {
            // a review before wave 6: an abandoned adapter stays abandoned (`recover` is open on it for good), so it is never listed again
            revert BadConfig(); // T13: the adapter must be for this stable and take orders from this contract only
        }
    }

    function _checkBand(address feed, uint256 maxAge, uint256 bandBps, uint256 reopenDelay) internal view returns (uint8 dec) {
        if (feed.code.length == 0 || maxAge == 0 || maxAge > MAX_FEED_AGE || bandBps == 0 || bandBps > MAX_BAND_BPS) revert BadConfig();
        if (reopenDelay > MAX_REOPEN_DELAY) revert BadConfig();
        dec = IDecimals8(feed).decimals();
        if (dec > 18) revert BadConfig();
    }

    function _checkLeg(LegConfig memory c) internal view {
        if (c.stable.code.length == 0 || c.stable == address(usd)) revert BadConfig();
        uint256 old = legIndex[c.stable];
        if (old != 0) {
            // Relisting: only over a leg that is halted, owes nothing and holds no vault (`abandonVault`, a full
            // `reportLoss`). Its idle balance is the same token's, so it becomes the new leg's reserve as it stands.
            Leg storage o = legs[old - 1];
            if (!o.halted || o.minted != 0 || o.adapter != address(0)) revert BadConfig();
        }
        if (IDecimals8(c.stable).decimals() > 18) revert BadConfig();
        _checkBand(c.feed, c.maxAge, c.bandBps, c.reopenDelay);
        _checkCurve(c.feeMin, c.feeMax, c.mintFeeMax);
        _checkYield(c.stable, c.adapter, c.yieldBps, c.idleBps, c.maxYieldBps);
    }

    function _addLeg(LegConfig memory c) internal {
        uint256 index = legs.length;
        Leg storage l = legs.push();
        (l.stable, l.exp, l.freezeSelector) = (c.stable, 18 - IDecimals8(c.stable).decimals(), c.freezeSelector);
        (l.feed, l.maxAge, l.bandBps, l.reopenDelay) = (c.feed, c.maxAge, c.bandBps, c.reopenDelay);
        l.feedDec = IDecimals8(c.feed).decimals();
        (l.adapter, l.yieldBps, l.idleBps, l.maxYieldBps) = (c.adapter, c.yieldBps, c.idleBps, c.maxYieldBps);
        (l.cap, l.dailyCap, l.target, l.idleFloor) = (c.cap, c.dailyCap, c.target, c.idleFloor);
        (l.feeMin, l.feeMax, l.mintFeeMax) = (c.feeMin, c.feeMax, c.mintFeeMax);
        (l.harvestedAt, l.dayAt) = (uint40(block.timestamp), uint40(block.timestamp));
        // Wave-6 stable J5: a relisted stable (over a dead leg) starts halted: it opens only through REOPEN, whose apply needs
        // the row to owe nothing, so the old leg's loss is paid back or released before the stable mints again.
        if (legIndex[c.stable] != 0) l.halted = true;
        legIndex[c.stable] = index + 1;
        emit LegAdded(index, c.stable);
    }

    function _validate(bytes memory payload) internal view override {
        uint8 kind = abi.decode(payload, (uint8));
        if (kind == ADD_LEG) {
            (, LegConfig memory c) = abi.decode(payload, (uint8, LegConfig));
            if (legs.length == MAX_LEGS) revert BadConfig();
            return _checkLeg(c);
        }
        uint256 class = kind >> 4;
        uint256 i = kind & 0x0f;
        // Wave-6 stable J6: a leg replaced by a relisting is gone for governance too (its stable belongs to the live leg).
        if (class == 0 || class > 5 || i >= legs.length || legIndex[legs[i].stable] != i + 1) revert UnknownKind();
        Leg storage l = legs[i];
        if (class == 1) {
            abi.decode(payload, (uint8, uint128, uint128));
        } else if (class == 2) {
            (,, uint64 f0, uint64 f1, uint64 g1) = abi.decode(payload, (uint8, uint128, uint64, uint64, uint64));
            _checkCurve(f0, f1, g1);
        } else if (class == 3) {
            (, address a, uint16 y, uint16 idle,, uint16 rate) = abi.decode(payload, (uint8, address, uint16, uint16, uint128, uint16));
            _checkYield(l.stable, a, y, idle, rate);
        } else if (class == 4) {
            (, address feed, uint32 maxAge, uint16 band, uint32 delay,) = abi.decode(payload, (uint8, address, uint32, uint16, uint32, bytes4));
            _checkBand(feed, maxAge, band, delay);
        } else {
            // REOPEN: never onto a shortfall or an unreadable vault.
            Snap memory s = _snap(l);
            if (!s.readable || (s.idle + s.vault) * 10 ** l.exp < l.minted) revert BadConfig();
        }
    }

    function _apply(bytes memory payload) internal override {
        // `applyPending` is open to anyone and unguarded in GovernedByKind: never inside one of this contract's own calls
        // (a vault or a stable re-entering mid-exit would apply a change over half-written state; a review before wave 6).
        if (_entered()) revert ReentrancyGuardReentrantCall();
        uint8 kind = abi.decode(payload, (uint8));
        if (kind == ADD_LEG) {
            (, LegConfig memory c) = abi.decode(payload, (uint8, LegConfig));
            return _addLeg(c);
        }
        uint256 class = kind >> 4;
        uint256 i = kind & 0x0f;
        Leg storage l = legs[i];
        if (class == 1) {
            (, uint128 cap, uint128 daily) = abi.decode(payload, (uint8, uint128, uint128));
            (l.cap, l.dailyCap) = (cap, daily);
            emit CapsSet(i, cap, daily);
        } else if (class == 2) {
            (, uint128 t, uint64 f0, uint64 f1, uint64 g1) = abi.decode(payload, (uint8, uint128, uint64, uint64, uint64));
            (l.target, l.feeMin, l.feeMax, l.mintFeeMax) = (t, f0, f1, g1);
            emit CurveSet(i, t, f0, f1, g1);
        } else if (class == 3) {
            (, address a, uint16 y, uint16 idle, uint128 floor_, uint16 rate) =
                abi.decode(payload, (uint8, address, uint16, uint16, uint128, uint16));
            // Wave-7 judge L7: the stretch since the last harvest closes at the rate in force while it accrued, never at the
            // new one (an apply is anyone's: a raise would otherwise be retroactive).
            _harvest(i, l);
            l.harvestedAt = uint40(block.timestamp);
            address old = l.adapter;
            if (a != old) {
                // A vault is left whole or not at all: everything it holds comes back to idle first (reverts if stuck).
                if (old != address(0)) {
                    uint256 all = IYieldAdapter(old).assets();
                    // A review before wave 7 (D1): never below what the leg booked. A one-block dip of the old vault read here (an
                    // apply is anyone's, in a block they pick) would bring part home and strand the rest in a dropped adapter
                    // (not `recover`able), booked later as a loss. A real loss leaves by abandonVault + recover instead.
                    if (all < l.booked) revert Impaired();
                    // Wave-6 stable J4: the module is locked while the old vault runs, so a vault that calls back cannot
                    // re-enter any guarded entry point over a half-switched leg.
                    _nonReentrantBefore();
                    if (all != 0) IYieldAdapter(old).withdraw(all, address(this));
                    _nonReentrantAfter();
                }
                (l.adapter, l.booked) = (a, 0);
            }
            (l.yieldBps, l.idleBps, l.idleFloor, l.maxYieldBps) = (y, idle, floor_, rate);
            emit YieldSet(i, a, y, idle, floor_, rate);
        } else if (class == 4) {
            (, address feed, uint32 maxAge, uint16 band, uint32 delay, bytes4 sel) =
                abi.decode(payload, (uint8, address, uint32, uint16, uint32, bytes4));
            // Goal audit SRBG-1 (P3): a NEW feed's history says nothing of the old one's last rounds (a depeg poked or not):
            // the leg's minting closes and reopens only through `poke` after `reopenDelay` in band on the new feed.
            if (feed != l.feed) (l.bandClosed, l.goodSince) = (true, 0);
            (l.feed, l.maxAge, l.bandBps, l.reopenDelay) = (feed, maxAge, band, delay);
            l.feedDec = IDecimals8(feed).decimals();
            emit BandSet(i, feed, maxAge, band, delay, sel);
        } else {
            // a leg's minting reopens only once the row owes nothing: its reported loss settled here first (held
            // imdUSD, owned value: `_settle`), else paid back or released by the hub's RELEASE_COVERED. Checked at apply
            // only, so the Safe can propose both together.
            if (_settle() != 0) revert Impaired();
            l.halted = false;
            emit Reopened(i);
        }
    }
}
