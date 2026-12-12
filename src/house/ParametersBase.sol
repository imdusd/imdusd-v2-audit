// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "../common/ParametersCommon.sol";

interface IImdDepth {
    function params() external view returns (address);
    function depth() external view returns (uint256);
    function addSampler(address sampler) external;
    function canAdd(address sampler) external view returns (bool);
    function removeSampler(address sampler) external;
    function setLeg(address leg, address price) external;
}

interface ISleeve {
    function oracle() external view returns (address);
    function ilks(bytes32 ilk) external view returns (address token, uint64 listedAt, uint128 genesisLine, bool on);
    function addIlk(bytes32 ilk, address token, uint128 genesisLine, uint128 saleMax, uint128 saleSlope) external;
    function disableIlk(bytes32 ilk) external;
    function isToken(address token) external view returns (bool);
    function tokenCount() external view returns (uint256);
    function ilkCount() external view returns (uint256);
    function EDGE_MULTIPLE() external view returns (uint256);
    function netVested() external view returns (uint256);
    function edgeCapacity(bytes32 ilk, uint256 inAuction) external view returns (uint256);
    function retire(address token, bool on) external;
}

interface ILedgerEdgeView {
    function ilkState(bytes32 ilk)
        external
        view
        returns (uint128 debt, uint128 collateral, uint256 weighted, uint64 lastAccrual, uint128 badDebt);
    function liquidator() external view returns (address);
}

interface IEdgeInAuction {
    function edgeInAuction() external view returns (uint256);
}

interface ISeatGoverned {
    function setLimits(uint256 maxSeats, uint256 perBorrower) external;
    function setClaimRule(address target, bytes4 selector, uint8 rule) external;
}

/// @notice The house's Parameters storage (ParametersCommon) with its own type records and kinds: seats (auction types), the
/// NHI-linked mat and lull, the live payout leg, the IMD depth rule, debt-cap groups and the edge sleeve (first loss). Shared by
/// Parameters (the public surface) and ParametersRules (the per-kind validate/apply, run ONLY by delegatecall from Parameters on
/// Parameters' storage).
abstract contract ParametersBase is ParametersCommon {
    struct Config {
        address token; // collateral token (for yield types: the ERC-4626 share)
        address join; // custody
        IFeed median; // slow price leg
        IFeed spot; // fast price leg (same as median for Chainlink types)
        IFeed nhi; // non-zero only for NHI-linked types (sIMD): mat and lull then follow NHI as in v1
        address yieldRate; // RateFeed whose capped rate the Ledger harvests against; zero = no yield harvest
        address pegAggregator; // Chainlink X/USD for a stablecoin type's depeg breaker; zero = none
        IFeed liveSpot; // live pool price, redemption payout leg only; zero for Chainlink types
        bool redeemable;
        bool auction; // non-fungible: liquidation seizes the WHOLE position and the join sells it by Dutch auction
    }

    struct Risk {
        uint64 mat; // liquidation ratio, 1e18 (1.4e18 = 140%); ignored when nhi is set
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
        uint128 redeemCap; // most imdUSD redeemed against the type per rolling 2h window; 0 = no cap
    }

    /// @notice Seat type knobs, applied on the seat join: how many seats the type admits and per
    /// borrower, and which reward distributors a SeatAccount may call.
    uint8 public constant SET_SEAT_LIMITS = 9;
    uint8 public constant SET_SEAT_CLAIM = 10;
    uint256 public constant MAX_SEATS = 2000; // the collection's supply
    uint256 public constant MAX_SEATS_PER_BORROWER = 50;
    uint8 public constant MAX_CLAIM_RULE = 2;
    /// @notice Debt-cap groups (stock + SGOV types together within 25% of the chain): a type's group and a group's
    /// line (Σ debt + bad debt of its types), checked where debt is created. Group 0 = none. Lines are bounded like the chain's.
    uint8 public constant SET_GROUP = 12;
    uint8 public constant SET_GROUP_LINE = 13;
    /// @notice The peg hook's buffer target: keeper profit is kept as a below-peg buyer up to it, in the quote
    /// token's units (USDC: 6 decimals). Bounded by MAX_BUFFER_TARGET.
    uint8 public constant SET_BUFFER_TARGET = 14;
    uint256 public constant MAX_BUFFER_TARGET = 50_000e6;
    uint8 public constant MAX_GROUP = 7;

    /// @notice D1 (the depth rule): the IMD-collateral type's line is tied to IMD's market depth.
    ///   line x (1 + chop) + redeemCap  <=  k x depthIMD
    /// `depthIMD()` is MEASURED: `ImdDepth.depth()` = the 7-day low of Σ on-chain DepthSampler readings of
    /// the IMD exit pools to -15% (min'd with the swarm's attested depth once configured), capped by a POSTED ceiling
    /// `depthCap` (USD, 1e18; 0 = none) that the governor lowers at once (`postLowerDepth`) and raises or clears only
    /// through SET_DEPTH (48h). Chains without an ImdDepth fall back to the posted figure alone. `redeemCap` is the
    /// type's own `Risk.redeemCap`, the figure the Redeemer enforces per 2h window. Raising the line, chop or redeemCap
    /// (SET_RISK), raising k (SET_DEPTH_K) or posting a depth (SET_DEPTH) goes through the 48h timelock, and a raise of the
    /// line, chop, redeemCap or k applies only if the rule then holds (SET_DEPTH is not checked: a higher depth ceiling
    /// cannot worsen the rule). Lowering the line, k or the depth is instant by the governor; if that breaks the rule
    /// nothing is forced, `DepthRuleBroken` is emitted, and no raise applies until the rule holds again. A line below the
    /// type's debt stops new draws and in-cooldown rate changes (the line binds the cooldown premium); repay, redemption
    /// and liquidation carry on. Not checked at genesis (the beta opens the type at line 0). Because depth now MOVES, the rule
    /// also binds live: `risk(depthIlk).line` reads min(stored line, `depthLine()`), the largest line the rule allows at
    /// today's depth, so a fall in depth (or no samples at all: depth 0) stops new debt on the type at once, while repay,
    /// redemption and liquidation (which never check the line) carry on.
    uint8 public constant SET_DEPTH_K = 15;
    uint8 public constant SET_DEPTH = 16;
    /// @notice E2: IMD-collateral lines on OTHER chains (Robinhood's IMD type) sell into the same IMD market, so they
    /// count against this chain's rule: need += otherImdLines x (1 + otherImdChop). A posted number (no cross-chain
    /// messaging): raised only through the timelock (and only if the rule then holds), lowered instantly. Raise it HERE
    /// before raising the other chain's line.
    uint8 public constant SET_OTHER_IMD = 18;
    uint256 public constant MAX_DEPTH_K = 1e18;
    /// @notice Most liquidation grace (`lull`) an NHI-linked type may give, in seconds: the Pricer returns
    /// min(NHI schedule, maxLull). 6h (v1's schedule) unless genesis set less (the beta: 0).
    /// Moved only through the timelock, inside MAX_LULL. It caps a grace once, at the mark: a lowering applied by anyone
    /// reaches only later marks, never a grace already running (goal audit GLP-6; `Liquidator.bite`).
    uint8 public constant SET_MAX_LULL = 20;
    uint256 public constant MAX_LULL = 6 hours;
    /// @notice The edge sleeve's share of each edge type's interest (first loss is paid for). Lowered at once by
    /// the governor (`lowerEdgePremium`); raised through SET_EDGE_PREMIUM (48h), never past MAX_EDGE_PREMIUM.
    uint8 public constant SET_EDGE_PREMIUM = 23;
    uint256 public constant MAX_EDGE_PREMIUM = 0.5e18;
    /// @notice List an IMD exit-pool DepthSampler in ImdDepth (48h; removal is instant, `removeDepthSampler`),
    /// and set or clear the swarm depth leg (48h either way: adding a leg can only lower depth, but a broken one would
    /// read 0 for good, so it waits like a listing).
    uint8 public constant ADD_DEPTH_SAMPLER = 24;
    uint8 public constant SET_DEPTH_LEG = 25;

    /// @notice D1's type (zero: no rule on this chain), k (1e18, <= MAX_DEPTH_K), the posted depth ceiling (USD, 1e18;
    /// 0 = none, or the whole depth on a chain without an ImdDepth) and the measured depth.
    bytes32 public depthIlk;
    uint64 public depthK;
    uint256 public depthCap;
    IImdDepth public imdDepth;
    uint256 public otherImdLines;
    uint64 public otherImdChop;

    mapping(bytes32 ilk => Config) internal _config;
    mapping(bytes32 ilk => Risk) internal _risk;

    /// @notice Keeper profit the peg hook keeps as its below-peg buffer before paying the Treasury. 0 at genesis.
    uint256 public bufferTarget;

    mapping(bytes32 ilk => uint8) public groupOf;
    mapping(uint8 group => uint128) public groupLine;

    /// @notice Cap on the NHI-derived liquidation grace (SET_MAX_LULL, seconds). See MAX_LULL.
    uint64 public maxLull = uint64(MAX_LULL);

    /// @notice The edge Backstop sleeve: it bids on edge types and takes their first loss. Zero = none. Set once, before
    /// the seal (`blueBackstop` is the other sleeve).
    address public edgeBackstop;
    /// @notice Share of an edge type's interest minted to the edge sleeve (SET_EDGE_PREMIUM).
    uint64 public edgePremium;
    /// @notice Types whose standing bid and first loss are the edge sleeve's, and whose SUMMED debt the sleeve bounds.
    mapping(bytes32 ilk => bool) public edgeIlk;
    bytes32[] public edgeIlks;

    error DepthRuleFails(uint256 need, uint256 room);
    event IlkAdded(bytes32 indexed ilk, Config config);
    event RiskSet(bytes32 indexed ilk, Risk risk);
    event BufferTargetSet(uint256 target);
    event SeatLimitsSet(address join, uint256 maxSeats, uint256 perBorrower);
    event SeatClaimRuleSet(address join, address target, bytes4 selector, uint8 rule);
    event GroupSet(bytes32 indexed ilk, uint8 group);
    event GroupLineSet(uint8 indexed group, uint256 line);
    event DepthRuleSet(bytes32 indexed ilk, uint256 k, uint256 depth);
    event DepthKSet(uint256 k);
    event DepthPosted(uint256 depth);
    event ImdDepthSet(address imdDepth);
    event OtherImdSet(uint256 lines, uint256 chop);
    /// @notice The D1 rule no longer holds (after a lowering): ops alert; the Safe lowers the line or waits for depth.
    event DepthRuleBroken(uint256 need, uint256 room);
    event MaxLullSet(uint256 lull);
    event BackstopsSet(address blue, address edge, uint256 premium);
    event EdgeIlkSet(bytes32 indexed ilk);
    event SleeveIlkAdded(bytes32 indexed ilk, bool edge, uint256 genesisLine);
    event SleeveIlkDisabled(bytes32 indexed ilk, bool edge);
    event EdgePremiumSet(uint256 premium);

    constructor(address timelock_, address wirer_) ParametersCommon(timelock_, wirer_) {}

    /// @dev payload (both kinds) = (kind, ilk, group, line). SET_GROUP moves `ilk` into `group` (0 takes it out) and sets that
    /// group's line; SET_GROUP_LINE (ilk ignored, pass 0) only sets the line. A group's line is bounded like the chain line.
    function _checkGroup(bytes32 ilk, uint8 group, uint256 line) internal view {
        if (ilk != bytes32(0) && !exists(ilk)) revert UnknownIlk();
        if (group > MAX_GROUP || line > MAX_CHAIN_LINE || (group == 0 && line != 0)) revert OutOfBounds();
    }
    function _setGroup(bytes32 ilk, uint8 group, uint256 line) internal {
        if (ilk != bytes32(0)) {
            groupOf[ilk] = group;
            emit GroupSet(ilk, group);
        }
        if (group != 0) {
            groupLine[group] = uint128(line);
            emit GroupLineSet(group, line);
        }
    }
    /// @dev A seat knob may only land on a join wired to this system's Ledger.
    function _checkSeatJoin(address join) internal view {
        if (join.code.length == 0 || IJoinView(join).ledger() != ledger) revert BadConfig();
    }
    function _addIlk(bytes32 ilk, Config memory c, Risk memory r) internal {
        _config[ilk] = c;
        _risk[ilk] = r;
        _listed(ilk, _core(r));
        emit IlkAdded(ilk, c);
        emit RiskSet(ilk, r);
    }

    function _checkIlk(bytes32 ilk, Config memory c, Risk memory r) internal view {
        _checkWiring(ilk, c.token, c.join, c.median, c.spot, c.yieldRate, c.pegAggregator);
        if (address(c.nhi) != address(0) && address(c.nhi).code.length == 0) revert BadConfig();
        if (address(c.liveSpot) != address(0) && address(c.liveSpot).code.length == 0) revert BadConfig();
        if (c.redeemable) revert BadConfig(); // HOUSE (B4): never a redeemable type
        _checkRisk(c, r);
    }

    function _checkRisk(Config memory c, Risk memory r) internal pure {
        _checkNumbers(_core(r), c.yieldRate != address(0) || c.auction, address(c.nhi) != address(0));
        // A yield-harvested type is sold by units in the Ledger; the two liquidation paths do not mix.
        if (c.auction && c.yieldRate != address(0)) revert BadConfig();
    }

    /// @notice The rule's two sides now: need = line x (1 + chop) + redeemCap, room = k x depth. Holds iff need <= room.
    function depthRule() public view returns (bool holds, uint256 need, uint256 room) {
        if (depthIlk == bytes32(0)) return (true, 0, 0);
        need = _depthNeed(_risk[depthIlk]);
        room = uint256(depthK) * depthIMD() / 1e18;
        holds = need <= room;
    }
    /// @notice The depth the rule multiplies (USD, 1e18): min(measured, posted ceiling); the posted figure alone where
    /// this chain has no ImdDepth. Never reverts (ImdDepth never does; a failed read counts as 0).
    function depthIMD() public view returns (uint256 d) {
        if (address(imdDepth) == address(0)) return depthCap;
        try imdDepth.depth() returns (uint256 v) {
            d = v;
        } catch {
            return 0;
        }
        if (depthCap != 0 && depthCap < d) d = depthCap;
    }
    /// @notice The largest line the depth-gated type may have at today's depth: line x (1 + chop) + redeemCap + the
    /// other chains' term <= k x depth, solved for line (0 when depth does not even cover the fixed terms).
    function depthLine() public view returns (uint256) {
        if (depthIlk == bytes32(0)) return type(uint256).max;
        Risk memory r = _risk[depthIlk];
        uint256 room = uint256(depthK) * depthIMD() / 1e18;
        uint256 fixed_ = uint256(r.redeemCap) + otherImdLines * (1e18 + otherImdChop) / 1e18;
        if (room <= fixed_) return 0;
        return (room - fixed_) * 1e18 / (1e18 + r.chop);
    }
    function _depthNeed(Risk memory r) internal view returns (uint256) {
        return uint256(r.line) * (1e18 + r.chop) / 1e18 + r.redeemCap + otherImdLines * (1e18 + otherImdChop) / 1e18;
    }
    function _flagDepth() internal {
        (bool holds, uint256 need, uint256 room) = depthRule();
        if (!holds) emit DepthRuleBroken(need, room);
    }
    /// @dev A change that raises the need (or k) applies only if the rule holds after it.
    function _requireDepth() internal view {
        (bool holds, uint256 need, uint256 room) = depthRule();
        if (!holds) revert DepthRuleFails(need, room);
    }

    /// @dev The shared view of a Risk: the same words, no copy (RiskCore is Risk's prefix).
    function _core(Risk memory r) internal pure returns (RiskCore memory c) {
        assembly ("memory-safe") {
            c := r
        }
    }

    function _stored(bytes32 ilk) internal view override returns (RiskCore storage c) {
        Risk storage r = _risk[ilk];
        assembly ("memory-safe") {
            c.slot := r.slot
        }
    }

    function _legs(bytes32 ilk) internal view override returns (IFeed, IFeed) {
        Config storage c = _config[ilk];
        return (c.median, c.spot);
    }

    function exists(bytes32 ilk) public view override returns (bool) {
        return _config[ilk].token != address(0);
    }

    function _liveMat(bytes32 ilk) internal view override returns (bool) {
        return address(_config[ilk].nhi) != address(0);
    }
}
