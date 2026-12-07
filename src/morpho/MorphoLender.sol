// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {GovernedByKind} from "../GovernedByKind.sol";
import {TransientReentrancyGuard} from "../TransientReentrancyGuard.sol";
import {IMinterHub} from "../hub/IMinterHub.sol";
import {IMorpho, MarketParams, Market, Position, Id} from "../vendor/morpho/IMorpho.sol";
import {MorphoMath} from "./MorphoMath.sol";
import {IMorphoLender} from "./IMorphoLender.sol";

/// @dev The hub's public reads the lender uses beyond `IMinterHub` (MinterHub has them).
interface IHubReads {
    function token() external view returns (address);
    function indexOf(address spoke) external view returns (uint256);
    function reserve() external view returns (uint256);
}

/// @dev What `StockOracle` exposes (src/stocks/StockOracle.sol), checked at approval when `STOCK_ORACLES` (VERSION 2 = design S).
interface IStockOracleReads {
    function VERSION() external view returns (uint256);
    function token() external view returns (address);
    function loanToken() external view returns (address);
    function morpho() external view returns (address);
    function governor() external view returns (address);
    function calendar() external view returns (address);
    function JUMP() external view returns (uint256);
    function pulse() external view returns (address);
}

/// @notice The Morpho lender spoke: imdUSD minted through the MinterHub and supplied DIRECT to approved
/// Morpho Blue markets (on Robinhood Chain 4663: stock-collateral markets priced by `StockOracle`), inside a cap per
/// market. It is a hub spoke: the hub's row caps it again on top (01-HUB P1, P3).
///
/// Words. principal_m: imdUSD the hub minted for market m and that has not been burned or reported lost. claim_m: what
/// the lender's Morpho supply shares in m are worth (Morpho's own share arithmetic). Invariant kept by every function:
/// Σ principal_m == the lender's `outstanding` at the hub, and after every call principal_m <= claim_m (L4).
///
/// Properties (L1-L6):
///  - L1 cap: a supply leaves principal_m <= cap_m; nothing else raises principal_m.
///  - L2 approved only: `Morpho.supply` is called only with the exact `MarketParams` stored at approval (48 h, the Safe);
///    no function takes an address to send to; imdUSD goes only to Morpho (supply), the hub (burn, payReserve, cover)
///    and the Treasury (the interest left after the reserve share). Allowances are exact and spent in the same call.
///  - L3 exit: `pull` (anyone) withdraws principal above the cap as far as Morpho has it idle; `withdraw` (allocator /
///    Safe) down to zero; principal leaves by `hub.burn` of the lender's own balance. The settle before an exit harvests
///    interest only from idle beyond the principal that exit (or a `pull`) is owed (wave-7 judge L3). No exit calls `hub.mint` or reads the
///    oracle (a settle's `hub.restore` re-mints into the hub's OWN reserve only what that reserve burned for this spoke's
///    reported loss, then the lender burns as much).
///  - L4 loss is seen: `settle` accrues the market and reports claim < principal to the hub in that call; every entry
///    point settles first and re-checks after its own Morpho call (Morpho rounds a supply or withdraw against the
///    supplier by up to a wei: that dust is reported too, then healed by the next interest harvest through `hub.cover`).
///  - L5 loss bound: the imdUSD the lender can leave unbacked is at most Σ principal_m <= Σ caps at the supplies.
///  - L6 interest never mints: interest is withdrawn from Morpho; only `supply` calls `hub.mint`.
///  - FEE BASE (goal audit BFB-1, stated): a `withdraw` then a `supply` is a burn then a mint with no fee, so like the
///    Migrator and a fee-free bridge path it lowers `ImdUSD.feeBase` (the core brake's base, the Redeemer's divisor) by the
///    amount for 1-2 h, for gas only, bounded by Σ principal and the markets' idle liquidity. It only tightens (brakes sooner,
///    redemption fees higher), the allocator is our keeper key or the Safe, and the keeper never cycles a row (the operator runbook, not public).
///
/// Governance (`governor` = the Safe; GovernedByKind, 48 h, anyone applies): APPROVE a market with its cap, RAISE_CAP,
/// SET_ALLOCATOR. Instant and never reverting on a valid index: `lowerCap` (0 = frozen), `refuse(id)` (a pending or listed
/// market withdrawn, in either order against a stranger's apply), `revokeAllocator`, `cancel(kind)`;
/// each first drops the pending proposal that would loosen the same number, so no stranger's `applyPending` undoes it.
/// The no-argument `cancel()` (GovernedByKind's one-slot convenience) REVERTS `SeveralPending` while two or more kinds are
/// pending: an incident batch uses `cancel(kind)`, never `cancel()`.
contract MorphoLender is GovernedByKind, TransientReentrancyGuard, IMorphoLender {
    using MorphoMath for uint256;

    uint8 public constant APPROVE = 0x01; //       (uint8, MarketParams params, uint128 cap)
    uint8 public constant SET_ALLOCATOR = 0x02; // (uint8, address allocator)
    uint8 public constant RAISE_CAP = 0x40; //     + index: (uint8, uint128 cap), a raise

    uint256 public constant MAX_MARKETS = 24;
    /// @notice Morpho's guide: a market's first supply should leave at least 1e9 shares with a dead owner.
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 public constant MIN_DEAD_SHARES = 1e9;
    /// @notice Morpho warns that a market with under 1e4 raw units borrowed can have its borrow share price walked.
    uint256 public constant MIN_DEAD_BORROW = 1e4;
    /// @notice Reserve share: 50% of harvested interest while the hub's reserve is under the largest cap
    /// of this lender's markets, then 20%; never under the hub's own number for this spoke.
    uint256 public constant BOOTSTRAP_SHARE = 5_000;
    uint256 public constant TAIL_SHARE = 2_000;

    struct Row {
        MarketParams params;
        uint128 cap;
        uint128 principal;
    }

    IMorpho public immutable morpho;
    IMinterHub public immutable hub;
    IERC20 public immutable token;
    address public immutable treasury;
    /// @notice The one rate model approved markets may use (AdaptiveCurveIRM on 4663).
    address public immutable irm;
    /// @notice Approval also requires a `StockOracle` priced for this market (4663). False for a blue-chip lender.
    bool public immutable STOCK_ORACLES;
    /// @notice The chain's MarketCalendar2 every approved StockOracle must read (zero for a blue-chip lender: STOCK_ORACLES
    /// is `calendar != 0`).
    address public immutable calendar;
    /// @notice The chain's Pulse (sequencer-outage grace) every approved StockOracle must read (goal audit 2 SO-2: an oracle
    /// built without it prices through a grace). Nonzero exactly when STOCK_ORACLES.
    address public immutable pulse;
    /// @dev Morpho Blue's liquidation incentive (morpho-blue ConstantsLib): LIF = min(MAX_LIF, 1 / (1 - CURSOR x (1 - LLTV))).
    uint256 internal constant MAX_LIF = 1.15e18;
    uint256 internal constant LIF_CURSOR = 0.3e18;

    /// @notice May call `supply` and `withdraw` (besides the Safe). Set by SET_ALLOCATOR (48 h); revoked at once.
    address public allocator;

    Row[] internal _rows;
    mapping(Id id => uint256) public indexOf;

    error NotOps();
    error OverCap();
    error BadMarket();
    error BadConfig();
    error OutOfBounds();
    error ZeroAmount();

    event Approved(uint256 indexed index, Id indexed id, uint256 cap);
    event CapSet(uint256 indexed index, uint256 cap);
    event AllocatorSet(address allocator);
    event Supplied(uint256 indexed index, uint256 amount);
    event Withdrawn(uint256 indexed index, uint256 amount);
    event LossReported(uint256 indexed index, uint256 amount);
    event Harvested(uint256 indexed index, uint256 amount, uint256 covered, uint256 toReserve, uint256 toTreasury);

    constructor(
        IMorpho morpho_,
        IMinterHub hub_,
        address treasury_,
        address governor_,
        address irm_,
        address allocator_,
        address calendar_,
        address pulse_
    ) GovernedByKind(governor_) {
        if (
            address(morpho_) == address(0) || address(hub_) == address(0) || treasury_ == address(0) || irm_ == address(0)
                || (calendar_ == address(0)) != (pulse_ == address(0))
        ) {
            revert ZeroAddress();
        }
        morpho = morpho_;
        hub = hub_;
        token = IERC20(IHubReads(address(hub_)).token());
        treasury = treasury_;
        irm = irm_;
        calendar = calendar_;
        pulse = pulse_;
        STOCK_ORACLES = calendar_ != address(0);
        allocator = allocator_;
        emit AllocatorSet(allocator_);
    }

    modifier onlyOps() {
        if (msg.sender != allocator && msg.sender != governor) revert NotOps();
        _;
    }

    // ---------------------------------------------------------------- money

    /// @inheritdoc IMorphoLender
    function supply(uint256 index, uint256 amount) external onlyOps nonReentrant {
        if (amount == 0) revert ZeroAmount();
        Row storage r = _row(index);
        _settle(index, r, 0);
        uint256 p = uint256(r.principal) + amount;
        if (p > r.cap) revert OverCap(); // L1
        r.principal = uint128(p);
        hub.mint(address(this), amount); // reverts cleanly if the hub refuses (frozen, over a hub cap)
        token.approve(address(morpho), amount);
        morpho.supply(r.params, amount, 0, address(this), "");
        emit Supplied(index, amount);
        _trueUp(index, r);
    }

    /// @inheritdoc IMorphoLender
    function withdraw(uint256 index, uint256 amount) external onlyOps nonReentrant returns (uint256) {
        Row storage r = _row(index);
        _settle(index, r, amount);
        return _exit(index, r, amount);
    }

    /// @inheritdoc IMorphoLender
    function pull(uint256 index) external nonReentrant returns (uint256) {
        Row storage r = _row(index);
        _settle(index, r, 0);
        uint256 p = r.principal;
        return p > r.cap ? _exit(index, r, p - r.cap) : 0;
    }

    /// @inheritdoc IMorphoLender
    function settle(uint256 index) external nonReentrant {
        _settle(index, _row(index), 0);
    }

    // ---------------------------------------------------------------- views

    /// @inheritdoc IMorphoLender
    /// @dev Claims only: nothing the lender does leaves imdUSD at rest here, and a plain transfer to it is stuck (no sweep),
    /// so a balance backs nothing the hub can reach. Counting it let a donation hide an unreported loss from the keeper's
    /// `assets() >= outstanding` check (a review before wave 7).
    function assets() external view returns (uint256 a) {
        uint256 n = _rows.length;
        for (uint256 i; i < n; ++i) {
            a += claimOf(i);
        }
    }

    /// @inheritdoc IMorphoLender
    function claimOf(uint256 index) public view returns (uint256) {
        Row storage r = _row(index);
        Id id = _id(r.params);
        Market memory m = MorphoMath.accrued(r.params, morpho.market(id));
        return morpho.position(id, address(this)).supplyShares.toAssetsDown(m.totalSupplyAssets, m.totalSupplyShares);
    }

    /// @inheritdoc IMorphoLender
    function marketOf(uint256 index) external view returns (MarketParams memory, uint256, uint256) {
        Row storage r = _row(index);
        return (r.params, r.cap, r.principal);
    }

    /// @inheritdoc IMorphoLender
    function marketCount() external view returns (uint256) {
        return _rows.length;
    }

    /// @notice Σ principal_m: equals the lender's `outstanding` at the hub.
    function totalPrincipal() public view returns (uint256 t) {
        uint256 n = _rows.length;
        for (uint256 i; i < n; ++i) {
            t += _rows[i].principal;
        }
    }

    /// @notice The reserve share (bps) `settle` sends with `payReserve` now.
    function reserveShareNow() public view returns (uint256 bps) {
        uint256 largest;
        uint256 n = _rows.length;
        for (uint256 i; i < n; ++i) {
            if (_rows[i].cap > largest) largest = _rows[i].cap;
        }
        bps = IHubReads(address(hub)).reserve() < largest ? BOOTSTRAP_SHARE : TAIL_SHARE;
        uint256 h = hub.reserveShare(address(this));
        if (h > bps) bps = h;
    }

    // ---------------------------------------------------------------- the Safe: instant, tightening only

    /// @notice Lower market `index`'s cap at once to min(current, `cap`) (0 freezes it), dropping a pending raise.
    /// Principal above the new cap can then be taken out by anyone with `pull`.
    function lowerCap(uint256 index, uint128 cap) external onlyGovernor {
        Row storage r = _row(index);
        _clear(uint8(RAISE_CAP + index));
        if (cap < r.cap) {
            r.cap = cap;
            emit CapSet(index, cap);
        }
    }

    /// @notice Withdraw market `id` at once, whichever side of a stranger's `applyPending(APPROVE)` this lands on (goal audit
    /// GLP-4: `cancel(APPROVE)` after a stranger's apply was a silent no-op, the row then lived with its cap for good, and
    /// `lowerCap` reverts while the row does not exist, so no single Safe transaction was right in both orders). A pending
    /// APPROVE of `id` is dropped; a listed `id` is frozen (cap 0, its pending RAISE_CAP dropped; anyone's `pull` then takes
    /// its principal out). Never reverts; does nothing for an id neither pending nor listed. Rows are never removed.
    function refuse(Id id) external onlyGovernor {
        Slot storage a = _slots[APPROVE];
        if (a.eta != 0) {
            (, MarketParams memory p,) = abi.decode(a.payload, (uint8, MarketParams, uint128));
            if (Id.unwrap(_id(p)) == Id.unwrap(id)) _clear(APPROVE);
        }
        uint256 i = indexOf[id];
        if (i != 0) {
            _clear(uint8(RAISE_CAP + i - 1));
            if (_rows[i - 1].cap != 0) {
                _rows[i - 1].cap = 0;
                emit CapSet(i - 1, 0);
            }
        }
    }

    /// @notice Remove the allocator at once, dropping a pending SET_ALLOCATOR.
    function revokeAllocator() external onlyGovernor {
        _clear(SET_ALLOCATOR);
        if (allocator != address(0)) {
            allocator = address(0);
            emit AllocatorSet(address(0));
        }
    }

    // ---------------------------------------------------------------- the Safe: 48 h

    function _validate(bytes memory payload) internal view override {
        _check(payload, true);
    }

    /// @dev At apply the dead deposit and dead borrow are not re-read: anyone may repay the dead borrow on its behalf, so a
    /// re-check would let a stranger block a matured approval. They were checked at propose.
    function _validateAtApply(bytes memory payload) internal view override {
        _check(payload, false);
    }

    function _check(bytes memory payload, bool atPropose) internal view {
        uint8 kind = abi.decode(payload, (uint8));
        if (kind == APPROVE) {
            (, MarketParams memory p,) = abi.decode(payload, (uint8, MarketParams, uint128));
            if (_rows.length >= MAX_MARKETS) revert BadConfig();
            Id id = _id(p);
            if (indexOf[id] != 0) revert BadConfig();
            if (p.loanToken != address(token) || p.irm != irm || p.oracle.code.length == 0) revert BadMarket();
            Market memory m = morpho.market(id);
            if (m.lastUpdate == 0) revert BadMarket(); // not created in Morpho (createMarket checks IRM + LLTV enabled)
            if (STOCK_ORACLES) {
                IStockOracleReads o = IStockOracleReads(p.oracle);
                if (
                    o.VERSION() != 2 || o.token() != p.collateralToken || o.loanToken() != address(token)
                        || o.morpho() != address(morpho)
                ) revert BadMarket();
                // an internal review: the oracle's forced release is the Safe's, its calendar the chain's, and one
                // wrong round cannot make a liquidation at the market's LLTV realise bad debt: LLTV x LIF / (1 - JUMP) < 1
                // (StockOracle CLAIMS, LIQUIDATION AT THE ORACLE PRICE; StocksConfigRules R1b). Goal audit 2 SO-2: and its
                // sequencer grace is the chain's Pulse (F8).
                if (o.governor() != governor || o.calendar() != calendar || o.pulse() != pulse) revert BadMarket();
                uint256 lif = 1e36 / (1e18 - LIF_CURSOR * (1e18 - p.lltv) / 1e18);
                if (lif > MAX_LIF) lif = MAX_LIF;
                if (p.lltv * lif / 1e18 * 1e4 >= (1e4 - o.JUMP()) * 1e18) revert BadMarket();
            }
            if (atPropose) {
                if (
                    morpho.position(id, DEAD).supplyShares < MIN_DEAD_SHARES || m.totalBorrowAssets < MIN_DEAD_BORROW
                ) revert BadMarket();
            }
        } else if (kind == SET_ALLOCATOR) {
            (, address a) = abi.decode(payload, (uint8, address));
            if (a == address(0)) revert BadConfig();
        } else if (kind >= RAISE_CAP && kind < RAISE_CAP + MAX_MARKETS) {
            uint256 index = kind - RAISE_CAP;
            if (index >= _rows.length) revert OutOfBounds();
            (, uint128 cap) = abi.decode(payload, (uint8, uint128));
            if (cap <= _rows[index].cap) revert BadConfig();
        } else {
            revert BadConfig();
        }
    }

    function _apply(bytes memory payload) internal override {
        uint8 kind = abi.decode(payload, (uint8));
        if (kind == APPROVE) {
            (, MarketParams memory p, uint128 cap) = abi.decode(payload, (uint8, MarketParams, uint128));
            Id id = _id(p);
            _rows.push(Row(p, cap, 0));
            indexOf[id] = _rows.length;
            emit Approved(_rows.length - 1, id, cap);
        } else if (kind == SET_ALLOCATOR) {
            (, address a) = abi.decode(payload, (uint8, address));
            allocator = a;
            emit AllocatorSet(a);
        } else {
            uint256 index = kind - RAISE_CAP;
            (, uint128 cap) = abi.decode(payload, (uint8, uint128));
            _rows[index].cap = cap;
            emit CapSet(index, cap);
        }
    }

    // ---------------------------------------------------------------- internals

    function _row(uint256 index) internal view returns (Row storage) {
        if (index >= _rows.length) revert OutOfBounds();
        return _rows[index];
    }

    function _id(MarketParams memory p) internal pure returns (Id) {
        return Id.wrap(keccak256(abi.encode(p)));
    }

    /// @dev The market (accrued: called after an accrual or a Morpho call in this block) and the lender's shares.
    function _read(MarketParams memory p) internal view returns (Market memory m, uint256 shares, uint256 claim) {
        Id id = _id(p);
        m = morpho.market(id);
        shares = morpho.position(id, address(this)).supplyShares;
        claim = shares.toAssetsDown(m.totalSupplyAssets, m.totalSupplyShares);
    }

    /// @dev L4 + interest. Accrue; claim < principal -> report the shortfall; claim > principal -> withdraw the surplus
    /// that is idle (by shares, keeping exactly enough shares to cover principal) and hand it on.
    /// PRINCIPAL FIRST (wave-7 panel 4 judge L3, L3/P8): the harvest leaves idle for the principal an exit is owed: the
    /// principal above the cap (anyone's `pull`, also on a bare `settle`, so nobody's settle takes it first) or `exitWant` (the
    /// allocator's / Safe's `withdraw`), whichever is larger. Interest piled up while the market was fully borrowed is
    /// harvested only from idle beyond that; until then it stays in the market as the buffer a later loss is netted against.
    function _settle(uint256 index, Row storage r, uint256 exitWant) internal {
        MarketParams memory p = r.params;
        morpho.accrueInterest(p);
        (Market memory m, uint256 shares, uint256 v) = _read(p);
        uint256 pr = r.principal;
        if (v < pr) {
            _report(index, r, pr - v);
        } else if (v > pr) {
            uint256 keep = pr.toSharesUp(m.totalSupplyAssets, m.totalSupplyShares);
            if (keep >= shares) return;
            uint256 k = shares - keep;
            uint256 idle = uint256(m.totalSupplyAssets) - m.totalBorrowAssets;
            uint256 owed = pr > r.cap ? pr - r.cap : 0;
            if (exitWant > owed) owed = exitWant < pr ? exitWant : pr;
            idle = idle > owed ? idle - owed : 0;
            if (k.toAssetsDown(m.totalSupplyAssets, m.totalSupplyShares) > idle) {
                k = idle.toSharesDown(m.totalSupplyAssets, m.totalSupplyShares);
            }
            if (k == 0) return;
            (uint256 got,) = morpho.withdraw(p, 0, k, address(this), address(this));
            if (got != 0) _distribute(index, got);
        }
    }

    /// @dev After the lender's own Morpho call: Morpho's rounding against the supplier is a loss like any other.
    function _trueUp(uint256 index, Row storage r) internal {
        (,, uint256 v) = _read(r.params);
        uint256 pr = r.principal;
        if (v < pr) _report(index, r, pr - v);
    }

    function _report(uint256 index, Row storage r, uint256 loss) internal {
        r.principal -= uint128(loss);
        hub.reportLoss(loss); // moves all of it: the hub's outstanding for this spoke is Σ principal >= principal_m
        emit LossReported(index, loss);
    }

    /// @dev Take up to `want` of principal out (as far as idle) and burn it. A full exit takes every share, so no
    /// rounding dust is left behind; what it brings above principal is interest.
    function _exit(uint256 index, Row storage r, uint256 want) internal returns (uint256 t) {
        MarketParams memory p = r.params;
        (Market memory m, uint256 shares, uint256 v) = _read(p);
        uint256 idle = uint256(m.totalSupplyAssets) - m.totalBorrowAssets;
        uint256 pr = r.principal;
        t = want < pr ? want : pr;
        if (t > idle) t = idle;
        if (t == 0) return 0;
        if (t == pr && v <= idle) {
            (uint256 got,) = morpho.withdraw(p, 0, shares, address(this), address(this));
            r.principal = 0;
            emit Withdrawn(index, pr);
            hub.burn(pr);
            if (got > pr) _distribute(index, got - pr);
        } else {
            r.principal = uint128(pr - t);
            morpho.withdraw(p, t, 0, address(this), address(this));
            emit Withdrawn(index, t);
            hub.burn(t);
            _trueUp(index, r);
        }
    }

    /// @dev Harvested imdUSD: first against what this spoke owes at the hub for its reported losses (bad, then what the
    /// reserve paid: `restore` moves it back to outstanding, minting the covered part back into the reserve, and the burn
    /// retires it), then the reserve share, the rest to the Treasury. The lender keeps nothing.
    function _distribute(uint256 index, uint256 got) internal {
        uint256 covered;
        (uint256 owed,) = hub.lossOf(address(this));
        if (owed != 0) {
            covered = hub.restore(owed < got ? owed : got);
            hub.burn(covered);
            got -= covered;
        }
        uint256 res = got * reserveShareNow() / 10_000;
        if (res != 0) {
            token.approve(address(hub), res);
            hub.payReserve(res);
        }
        uint256 rest = got - res;
        if (rest != 0) token.transfer(treasury, rest);
        emit Harvested(index, covered + res + rest, covered, res, rest);
    }
}
