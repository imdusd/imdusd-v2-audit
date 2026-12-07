// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {GovernedByKind} from "./GovernedByKind.sol";
import {IFeed} from "./interfaces/IFeed.sol";

interface IJoinView {
    function token() external view returns (address);
    function ledger() external view returns (address);
}

interface IAssetView {
    function asset() external view returns (address);
}

interface IBridgeSettable {
    function setBridge(address bridge) external;
    function bridge() external view returns (address);
    function checkBridge(address bridge) external view returns (address);
}

interface INoteSeries {
    function token() external view returns (address);
    function params() external view returns (address);
    function open(uint64 tenor, uint32 discountBps, uint128 cap) external returns (uint256);
}

interface ISleeve {
    function oracle() external view returns (address);
    function ilks(bytes32 ilk) external view returns (address token, uint64 listedAt, bool on);
    function addIlk(bytes32 ilk, address token) external;
    function disableIlk(bytes32 ilk) external;
    function isToken(address token) external view returns (bool);
    function tokenCount() external view returns (uint256);
    function ilkCount() external view returns (uint256);
    function retire(address token, bool on) external;
}

interface ISleeveOracle {
    function ilkOf(address token) external view returns (bytes32);
    function setIlk(address token, bytes32 ilk) external;
}

/// @notice Parameters' storage, events, errors and the helpers both Parameters and ParametersRules use (an EIP-170 size split,
/// the LedgerBase pattern). Parameters holds the public surface; ParametersRules holds the per-kind validate/apply, run ONLY
/// by delegatecall from Parameters on Parameters' storage.
abstract contract ParametersBase is GovernedByKind {
    struct Config {
        address token; // collateral token (for yield types: the ERC-4626 share)
        address join; // custody
        IFeed median; // slow price leg
        IFeed spot; // fast price leg (same as median for Chainlink types)
        address yieldRate; // RateFeed whose capped rate the Ledger harvests against; zero = no yield harvest
        address pegAggregator; // Chainlink X/USD for a stablecoin type's depeg breaker; zero = none
        bool redeemable;
    }

    struct Risk {
        uint64 mat; // liquidation ratio, 1e18 (1.4e18 = 140%)
        uint64 chop; // liquidation penalty, 1e18
        uint64 cut; // Treasury share of the penalty, 1e18
        uint64 chip; // marker share of the penalty, 1e18
        uint64 rateFloor; // lowest borrower-set annual rate, 1e18
        uint64 yieldFee; // protocol share of harvested yield, 1e18
        uint64 skew; // max median/spot divergence before the type freezes, 1e18
        uint64 pegFloor; // depeg breaker on pegAggregator's answer, 1e18 ($0.98 = 0.98e18); 0 = none
        uint128 line; // debt ceiling
        uint128 dust; // minimum non-zero debt
        uint64 redeemFloor; // redemption fee floor, 1e18
        uint64 redeemDivisor; // base-rate increase = redeemed share of supply / divisor
    }

    // ---- bounds ----
    uint256 public constant MIN_MAT = 1.01e18;
    uint256 public constant MAX_MAT = 3e18;
    uint256 public constant MIN_CHOP = 0.02e18;
    uint256 public constant MAX_CHOP = 0.25e18;
    uint256 public constant MAX_RATE_FLOOR = 0.5e18;
    uint256 public constant MAX_YIELD_FEE = 0.25e18;
    uint256 public constant MIN_SKEW = 0.005e18;
    uint256 public constant MAX_SKEW = 0.25e18;
    uint256 public constant MIN_PEG_FLOOR = 0.9e18;
    /// @notice Redemption fee bounds per type. The cap (5%) is the Redeemer's, and fixed.
    uint256 public constant MIN_REDEEM_FLOOR = 0.001e18;
    uint256 public constant MAX_REDEEM_FLOOR = 0.05e18;
    uint256 public constant MAX_REDEEM_DIVISOR = 16;
    /// @notice Most of borrower interest that may go to sImdUSD savers (50% since 2026-10-29).
    uint256 public constant MAX_SAVINGS_SHARE = 0.5e18;
    /// @notice Most a governed change may move `savingsShare`, either way (10 points). The genesis start value is exempt:
    /// it is a one-off choice before `seal`, not a change to a live rate savers rely on.
    uint256 public constant MAX_SAVINGS_STEP = 0.1e18;
    /// @notice `dust` (the minimum non-zero debt) decides whether a liquidation is partial or a full close and
    /// whether a partial repayment is allowed. So it is bounded in source, whatever the line, and a governed raise may at most
    /// double it (or lift it to DUST_STEP from below). Since the goal audit (GLP-3) the liquidation reads it from the versioned
    /// record (`LiqRisk.dust`): a raise reaches an open position's liquidation size only after RISK_GRACE; the repayment rule
    /// (a partial repay may not leave less than dust) reads the stored value at once.
    uint256 public constant MAX_DUST = 5_000e18;
    uint256 public constant DUST_STEP = 100e18;

    uint8 public constant SET_RISK = 1;
    uint8 public constant ADD_ILK = 2;
    // Kind 3 (SET_MIGRATOR_LINE) is RETIRED (day 1): the Migrator is a spoke of the minter hub, its cap is the hub's.
    uint8 public constant SET_BRIDGE = 4;
    uint8 public constant SET_SAVINGS_SHARE = 5;
    // Kinds 6 (SET_KEEPER) and 7 (SET_KEEPER_CAP) are RETIRED (day 1): the token's keeper slot became the hub.
    // Retired numbers are never reused: a payload of kind 3, 6 or 7 is refused at propose (`UnknownKind`).
    uint8 public constant OPEN_NOTE_SERIES = 8;
    // Kind 9 (SET_SEAT_LIMITS) is RETIRED (day 1): the seat type left the core. Never reused.
    // Kind 10 (SET_SEAT_CLAIM) is RETIRED (day 1): the seat type left the core. Never reused.
    /// @notice The chain's global debt cap, on chains whose genesis capped it (`setGenesisChainLine`): every day-1
    /// chain (Ethereum, 4663, Base). Only the older full MainnetConfig is
    /// uncapped. A capped chain stays capped; this moves the line both ways through the timelock (48 h; the instant way
    /// down is every type's `lowerLine`).
    uint8 public constant SET_CHAIN_LINE = 11;
    uint256 public constant MAX_CHAIN_LINE = 50_000_000e18;
    // Kind 12 (SET_GROUP) is RETIRED (day 1): debt-cap groups left with the stock types. Never reused.
    // Kind 13 (SET_GROUP_LINE) is RETIRED (day 1): debt-cap groups left with the stock types. Never reused.
    // Kind 14 (SET_BUFFER_TARGET) is RETIRED (day 1): the toll hook is fee-only and reads no buffer. Never reused.

    // Kind 15 (SET_DEPTH_K) is RETIRED (day 1): the depth rule left the core with the sIMD type. Never reused.
    // Kind 16 (SET_DEPTH) is RETIRED (day 1): the depth rule left the core with the sIMD type. Never reused.
    /// @notice Several governed changes as ONE proposal: acts
    /// that must land together share it. Every item is validated with the batch at propose and again, in order, just before
    /// it applies; no nested batches. A batch holds the BATCH slot and locks every kind it carries (GovernedByKind): it
    /// cannot be proposed while one of those kinds is pending alone, nor can such a kind be proposed alone while it waits.
    uint8 public constant BATCH = 17;
    uint256 public constant MAX_BATCH = 8;
    // Kind 18 (SET_OTHER_IMD) is RETIRED (day 1): the depth rule left the core with the sIMD type. Never reused.
    /// @notice F3's brake: while the Ledger's `unbacked()` (Σ bad debt less Treasury imdUSD) exceeds
    /// this fraction of the circulating supply, no type lends. Raised only through the timelock and never past
    /// MAX_UNBACKED_BRAKE; lowered at once by the governor (`lowerUnbackedBrake`). Genesis 1%.
    uint8 public constant SET_UNBACKED_BRAKE = 19;
    uint256 public constant MAX_UNBACKED_BRAKE = 0.05e18;
    // Kind 20 (SET_MAX_LULL) is RETIRED (day 1): the NHI-linked mat and lull left the core. Never reused.
    /// @notice A type's BORROW price ceiling (Sky's capped OSM): borrowing and withdrawing (every adjust but a
    /// de-risking repay-and-withdraw) are measured at min(low, cap) (`Pricer.Quote.borrow`); a charged rate change is
    /// measured at `low` (it is not a borrow); liquidation health, liquidation prices and redemption payouts
    /// never see the cap, so it can only make borrowing harder and never shelters or condemns an open position. 0 = none.
    /// In the Pricer's price units (USD, 1e18, per 1e18 collateral units). Setting one where there is none, or lowering
    /// it, is instant by the governor (`lowerCap`); raising goes through SET_CAP (48h), at most x2 of the cap in force when
    /// it applies, or up to the live `low` when that is higher (a cap below the market shelters nothing, so a mistaken
    /// one is lifted to the market in one 48h step); it is never removed once set. `lowerCap` refuses a cap below 1/100 of
    /// the live `low` (a unit error: prices are per 1e18 RAW units, so an 8-decimal token reads ~1e10 x its per-token price).
    uint8 public constant SET_CAP = 21;
    /// @notice Liquidation size (Aave v4 target health factor): a fungible type's liquidation repays only what
    /// brings the position back to `mat + targetBuffer[ilk]` (plus the dust rule), not the whole debt. 0 = close in full
    /// (the v1/v2 rule). Set at genesis or through SET_TARGET (48h): it changes how much of a borrower's collateral one
    /// liquidation takes, in either direction, so neither way is instant. It is versioned (`LiqRisk.buffer`, goal audit
    /// GLP-3): a change that takes more (a larger buffer, or 0) reaches open positions only after RISK_GRACE.
    uint8 public constant SET_TARGET = 22;
    uint256 public constant MAX_TARGET_BUFFER = 1e18;
    // Kind 23 (SET_EDGE_PREMIUM) is RETIRED (day 1): the edge sleeve left the core. Never reused.
    // Kind 24 (ADD_DEPTH_SAMPLER) is RETIRED (day 1): the depth rule left the core with the sIMD type. Never reused.
    /// @notice Cover a type listed after launch with the Backstop sleeve. payload = (kind, ilk).
    /// Maps the type's token in the sleeve's PricerOracle (new tokens only) and lists the type in the
    /// sleeve. Uncovering is instant (`disableSleeveIlk`).
    uint8 public constant ADD_SLEEVE_ILK = 26;
    // Kind 25 (SET_DEPTH_LEG) is RETIRED (day 1): the depth rule left the core with the sIMD type. Never reused.
    /// @notice Value a sleeve's held token at 0 for deposit conversions while it has no price (a dead feed),
    /// or undo that. payload = (kind, token, on). Exits still pay it in kind (`Backstop.retire`).
    uint8 public constant RETIRE_SLEEVE_TOKEN = 27;
    /// @notice The EXOTIC MARGIN: how much of the minter hub's unbacked
    /// supply that comes from EXOTIC rows (the house, fixed loans, the stock lender: losses already bounded by the hub's
    /// exotic cap) the core's unbacked brake ignores, past the hub reserve the hub already nets. payload = (kind, uint256
    /// margin), at most MAX_EXOTIC_MARGIN; raising is 48 h, lowering instant (`lowerExoticMargin`). Core bad debt and
    /// non-exotic hub losses (the stable module) brake exactly as before; the house's own brake and the hub's per-row freeze
    /// are untouched. The Migrator is an EXOTIC row (file H4 adds it with `exotic = true`; the margin rule): a v1 depeg
    /// under its 1:1 is an exotic loss, inside the margin like the house's. Size the margin against the exotic rows IN FORCE
    /// (an internal review), never above their sum.
    uint8 public constant SET_EXOTIC_MARGIN = 28;
    uint256 public constant MAX_EXOTIC_MARGIN = 1_000_000e18;

    /// @notice Largest discount a fee-note series may be sold at ("a fixed, small cost of capital").
    uint256 public constant MAX_NOTE_DISCOUNT_BPS = 1000;

    address public immutable wirer;
    address public ledger;
    address public token;
    bool public sealed_;
    /// @notice When `seal` ran (genesis types' launch time) and when each type was added: see `listedAt`.
    uint64 public sealedAt;
    mapping(bytes32 ilk => uint64) internal _addedAt;

    mapping(bytes32 ilk => Config) internal _config;
    mapping(bytes32 ilk => Risk) internal _risk;
    bytes32[] public ilks;

    /// @notice The sImdUSD vault, set once at genesis (zero = no savings rate), and the share of every
    /// interest accrual the Ledger mints to it instead of to the Treasury.
    address public savings;
    uint64 public savingsShare;

    /// @notice The fee-notes contract, set once at genesis; a series is opened only through the timelock.
    address public notes;

    /// @notice Most debt (Σ recorded debt + bad debt, every type) the Ledger may carry on this chain, when `chainCapped`.
    /// Capped only at genesis and never uncapped: the timelock can move the number, inside MAX_CHAIN_LINE, but not remove it.
    uint128 public chainLine;
    bool public chainCapped;

    /// @notice The unbacked-supply fraction past which the Ledger refuses new debt (SET_UNBACKED_BRAKE, 1e18).
    uint64 public unbackedBrake = 0.01e18;

    /// @notice Per type liquidation target buffer over `mat` (SET_TARGET). 0 = liquidations close in full.
    mapping(bytes32 ilk => uint64) public targetBuffer;
    /// @notice The Backstop sleeve: it bids on the types it lists. Zero = no standing bid on this chain. Set
    /// once, before the seal.
    address public blueBackstop;

    /// @notice Per type borrow price ceiling (SET_CAP). 0 = none.
    mapping(bytes32 ilk => uint256) public cap;
    /// @notice Goal-2 M1 / FR2-1: the cap that stood just before the last SET_CAP raise applied (0: none). Cleared when a new
    /// SET_CAP is proposed and by `lowerCap`. `lowerCap`'s unit guard reads min(it, cap), so a raise anyone applied in front
    /// of the Safe's lower (built against the cap it saw) cannot make it revert, and it never reads a cap older than that.
    mapping(bytes32 ilk => uint256) public capBeforeRaise;

    /// @notice Versioned liquidation risk (goal audit GLP-1/2/3). EVERY number a liquidation
    /// reads is kept per version: `mat` and `chop`, the `skew` that decides the liquidation price (`Pricer.quoteAt`), the
    /// `yieldFee` a harvest charges (health is measured after the pending harvest), and the liquidation size (`buffer` =
    /// targetBuffer, `dust`). A position stays on the version it last took on risk under, until a newer version reaches its
    /// `bindAt`. A change that is no harsher in ANY of these fields (kinder or equal to borrowers) binds at once; any other
    /// change binds RISK_GRACE later, so open positions are never made liquidatable, nor liquidated harder, by a governance
    /// change, whoever applies it and whenever, without a week to repair. Harsher means: a higher mat, chop, skew, yieldFee
    /// or dust, or a liquidation size that takes more (a larger non-zero buffer, or a buffer to 0 = close in full).
    /// What a liquidation reads that is NOT here: `cut` and `chip` (they split the penalty between the Treasury, the marker
    /// and the payer; the borrower gives up the same collateral either way, and the payer bounds its own receipt through
    /// `Liquidator.liquidate(id, minPaid, maxRepaid)`), and the borrow-side numbers (`line`, `rateFloor`, `cap`, `pegFloor`).
    struct LiqRisk {
        uint64 mat;
        uint64 chop;
        uint64 bindAt;
        uint64 skew;
        uint64 yieldFee;
        uint64 buffer;
        uint128 dust;
    }

    uint256 public constant RISK_GRACE = 7 days;
    mapping(bytes32 ilk => LiqRisk[]) internal _versions;

    /// @notice The exotic margin in force (SET_EXOTIC_MARGIN), imdUSD.
    uint256 public exoticMargin;

    event RiskVersioned(bytes32 indexed ilk, uint256 version, uint256 mat, uint256 chop, uint256 bindAt);

    error Unauthorized();
    error AlreadyWired();
    error Sealed();
    error UnknownKind();
    error IlkExists();
    error UnknownIlk();
    error BadConfig();
    error OutOfBounds();
    /// @dev The end of a BATCH's dry run at propose (`Parameters.dryRun`): every item applied in order.
    error DryRunDone(uint256 failed);

    event IlkAdded(bytes32 indexed ilk, Config config);
    event RiskSet(bytes32 indexed ilk, Risk risk);
    event SavingsSet(address vault, uint256 share);
    event NotesSet(address notes);
    event NoteSeriesOpened(uint256 indexed id, uint64 tenor, uint32 discountBps, uint128 cap);
    event ChainLineSet(uint256 line);
    event UnbackedBrakeSet(uint256 brake);
    event ExoticMarginSet(uint256 margin);
    event CapSet(bytes32 indexed ilk, uint256 cap);
    event BackstopsSet(address blue);
    event SleeveIlkAdded(bytes32 indexed ilk);
    event SleeveIlkDisabled(bytes32 indexed ilk);
    event TargetSet(bytes32 indexed ilk, uint256 buffer);

    constructor(address governor_, address wirer_) GovernedByKind(governor_) {
        if (wirer_ == address(0)) revert ZeroAddress();
        wirer = wirer_;
    }

    /// @dev A batch locks BATCH and each item's kind (items are validated, and nested batches refused, in `_validate`).
    function _kindsOf(bytes memory payload) internal pure override returns (uint256 locks) {
        uint8 kind = abi.decode(payload, (uint8));
        locks = uint256(1) << kind;
        if (kind == BATCH) {
            (, bytes[] memory items) = abi.decode(payload, (uint8, bytes[]));
            for (uint256 i; i < items.length; ++i) locks |= uint256(1) << abi.decode(items[i], (uint8));
        }
    }
    function _pushVersion(bytes32 ilk, LiqRisk memory v) internal {
        _versions[ilk].push(v);
        emit RiskVersioned(ilk, _versions[ilk].length - 1, v.mat, v.chop, v.bindAt);
    }

    /// @dev The version record of `r` with the type's target buffer, binding at `bindAt`.
    function _liqOf(bytes32 ilk, Risk memory r, uint256 bindAt) internal view returns (LiqRisk memory) {
        return LiqRisk(r.mat, r.chop, uint64(bindAt), r.skew, r.yieldFee, targetBuffer[ilk], r.dust);
    }

    function _addIlk(bytes32 ilk, Config memory c, Risk memory r) internal {
        _config[ilk] = c;
        _risk[ilk] = r;
        _pushVersion(ilk, _liqOf(ilk, r, 0));
        ilks.push(ilk);
        _addedAt[ilk] = uint64(block.timestamp);
        emit IlkAdded(ilk, c);
        emit RiskSet(ilk, r);
    }
    function _checkIlk(bytes32 ilk, Config memory c, Risk memory r) internal view {
        if (ledger == address(0)) revert BadConfig();
        if (ilk == bytes32(0) || exists(ilk)) revert IlkExists();
        if (c.token.code.length == 0 || c.join.code.length == 0) revert BadConfig();
        if (IJoinView(c.join).token() != c.token || IJoinView(c.join).ledger() != ledger) revert BadConfig();
        if (address(c.median).code.length == 0 || address(c.spot).code.length == 0) revert BadConfig();
        if (c.yieldRate != address(0)) {
            // Goal-2 FR2-D2: the yield source must answer highRate() (LedgerBase._freshMark reads it on every harvest; one without
            // it would revert deposit, repay, borrow and liquidation of the type). A static read here, at propose and at apply.
            (bool ok, bytes memory ret) = c.yieldRate.staticcall(abi.encodeWithSelector(bytes4(keccak256("highRate()"))));
            if (!ok || ret.length < 32) revert BadConfig();
        }
        if (c.pegAggregator != address(0) && c.pegAggregator.code.length == 0) revert BadConfig();
        _checkRisk(c, r);
    }
    function _checkRisk(Config memory c, Risk memory r) internal pure {
        if (r.chop < MIN_CHOP || r.chop > MAX_CHOP) revert OutOfBounds();
        if (uint256(r.cut) + r.chip > 1e18) revert OutOfBounds();
        if (r.rateFloor > MAX_RATE_FLOOR || r.yieldFee > MAX_YIELD_FEE) revert OutOfBounds();
        if (r.skew < MIN_SKEW || r.skew > MAX_SKEW) revert OutOfBounds();
        if (r.pegFloor != 0 && (r.pegFloor < MIN_PEG_FLOOR || r.pegFloor > 1e18)) revert OutOfBounds();
        if (r.dust > MAX_DUST || (r.line != 0 && r.dust > r.line)) revert OutOfBounds();
            if (r.mat < MIN_MAT || r.mat > MAX_MAT) revert OutOfBounds();
            // A position liquidated right at `mat` must be able to pay the whole penalty from collateral,
            // or every liquidation at the line becomes bad debt.
            if (r.mat < 1e18 + uint256(r.chop)) revert OutOfBounds();
        // The fee on yield needs something to harvest: a capped share rate.
        if (r.yieldFee != 0 && c.yieldRate == address(0)) revert OutOfBounds();
        if (r.redeemFloor < MIN_REDEEM_FLOOR || r.redeemFloor > MAX_REDEEM_FLOOR) revert OutOfBounds();
        if (r.redeemDivisor == 0 || r.redeemDivisor > MAX_REDEEM_DIVISOR) revert OutOfBounds();
    }
    /// @dev The type's live `low` as the Pricer computes it (fresh median; min with a fresh spot that agrees within skew),
    /// 0 while the median is stale, zero or unreadable. What SET_CAP may raise a cap to, and lowerCap's unit-error
    /// floor. A reverting feed must not block the instant cap (read 0: the floor does not apply), as the Ledger's quote read
    /// tolerates one.
    function _liveLow(bytes32 ilk) internal view returns (uint256) {
        Config storage c = _config[ilk];
        uint256 m = _freshValue(c.median);
        uint256 s = m == 0 ? 0 : _freshValue(c.spot);
        return s != 0 && s < m && (m - s) * 1e18 / m <= _risk[ilk].skew ? s : m;
    }
    /// @dev The feed's value, 0 if it is stale, zero or reverts.
    function _freshValue(IFeed f) private view returns (uint256 v) {
        try f.latestValue() returns (uint256 x, uint64) {
            try f.isStale() returns (bool stale) {
                if (!stale) v = x;
            } catch {}
        } catch {}
    }
    function _setCap(bytes32 ilk, uint256 cap_) internal {
        cap[ilk] = cap_;
        emit CapSet(ilk, cap_);
    }
    function exists(bytes32 ilk) public view returns (bool) {
        return _config[ilk].token != address(0);
    }
}
