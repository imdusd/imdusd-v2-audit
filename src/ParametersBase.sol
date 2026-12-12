// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "./common/ParametersCommon.sol";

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

/// @notice The core's Parameters storage (ParametersCommon) with its own type records and kinds, shared by Parameters (the public
/// surface) and ParametersRules (the per-kind validate/apply, run ONLY by delegatecall from Parameters on Parameters' storage).
abstract contract ParametersBase is ParametersCommon {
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

    // RETIRED kinds (a payload of one is refused at propose, `UnknownKind`), beside 3, 6 and 7:
    // Kind 3 (SET_MIGRATOR_LINE) is RETIRED (day 1): the Migrator is a spoke of the minter hub, its cap is the hub's.
    // Kind 9 (SET_SEAT_LIMITS) is RETIRED (day 1): the seat type left the core. Never reused.
    // Kind 10 (SET_SEAT_CLAIM) is RETIRED (day 1): the seat type left the core. Never reused.
    // Kind 12 (SET_GROUP) is RETIRED (day 1): debt-cap groups left with the stock types. Never reused.
    // Kind 13 (SET_GROUP_LINE) is RETIRED (day 1): debt-cap groups left with the stock types. Never reused.
    // Kind 14 (SET_BUFFER_TARGET) is RETIRED (day 1): the toll hook is fee-only and reads no buffer. Never reused.
    // Kind 15 (SET_DEPTH_K) is RETIRED (day 1): the depth rule left the core with the sIMD type. Never reused.
    // Kind 16 (SET_DEPTH) is RETIRED (day 1): the depth rule left the core with the sIMD type. Never reused.
    // Kind 18 (SET_OTHER_IMD) is RETIRED (day 1): the depth rule left the core with the sIMD type. Never reused.
    // Kind 20 (SET_MAX_LULL) is RETIRED (day 1): the NHI-linked mat and lull left the core. Never reused.
    // Kind 23 (SET_EDGE_PREMIUM) is RETIRED (day 1): the edge sleeve left the core. Never reused.
    // Kind 24 (ADD_DEPTH_SAMPLER) is RETIRED (day 1): the depth rule left the core with the sIMD type. Never reused.
    // Kind 25 (SET_DEPTH_LEG) is RETIRED (day 1): the depth rule left the core with the sIMD type. Never reused.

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

    mapping(bytes32 ilk => Config) internal _config;
    mapping(bytes32 ilk => Risk) internal _risk;

    /// @notice The exotic margin in force (SET_EXOTIC_MARGIN), imdUSD.
    uint256 public exoticMargin;

    event IlkAdded(bytes32 indexed ilk, Config config);
    event RiskSet(bytes32 indexed ilk, Risk risk);
    event ExoticMarginSet(uint256 margin);
    event BackstopsSet(address blue);
    event SleeveIlkAdded(bytes32 indexed ilk);
    event SleeveIlkDisabled(bytes32 indexed ilk);

    constructor(address timelock_, address wirer_) ParametersCommon(timelock_, wirer_) {}

    function _addIlk(bytes32 ilk, Config memory c, Risk memory r) internal {
        _config[ilk] = c;
        _risk[ilk] = r;
        _listed(ilk, _core(r));
        emit IlkAdded(ilk, c);
        emit RiskSet(ilk, r);
    }

    function _checkIlk(bytes32 ilk, Config memory c, Risk memory r) internal view {
        _checkWiring(ilk, c.token, c.join, c.median, c.spot, c.yieldRate, c.pegAggregator);
        _checkRisk(c, r);
    }

    function _checkRisk(Config memory c, Risk memory r) internal pure {
        _checkNumbers(_core(r), c.yieldRate != address(0), false);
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

    function _liveMat(bytes32) internal pure override returns (bool) {
        return false;
    }
}
