// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ParametersBase} from "../../src/house/ParametersBase.sol";
import {Parameters} from "../../src/house/Parameters.sol";

/// @notice What a deployment is made of, as data. The script deploys exactly this and nothing else, and
/// the fork test checks the result against the same struct.
///
/// FEEDS are a list of nodes; a node may use earlier nodes by index (a ProductFeed of two, a RateFeed
/// over one), so a price like "sIMD share rate x (v1 IMD/ETH spot x Chainlink ETH/USD)" is three nodes
/// with no special case in the script.
library DeployTypes {
    uint8 internal constant NONE = type(uint8).max;

    /// `source` is an already-deployed IFeed. Stage 2 refuses one that does not PROVE a capped stale allowance
    /// (`MAX_ALLOWANCE_BPS() <= 20,000`: v1's feeds grow to 100x). No mainnet config uses this any more.
    uint8 internal constant EXISTING = 0;
    uint8 internal constant CHAINLINK = 1; // ChainlinkFeed(source, decimals, maxAge)
    uint8 internal constant PRODUCT = 2; // ProductFeed(feeds[a], feeds[b])
    uint8 internal constant RATE = 3; // RateFeed(source, selector, passOneE18, feeds[a], cap)
    uint8 internal constant LIVE_POOL = 4; // LivePoolPrice(source = PoolManager, poolId, passOneE18 = base is token0)
    // Swarm-attested feeds of the MAINNET questions (src/feeds/SwarmFeeds.sol): new SwarmXFeed(maxAge, cap = maxDeviationBps).
    // On mainnet as on a chain with no IMD market. Deployed EMPTY (priced 0 until the first relay).
    uint8 internal constant SWARM_PRICE = 5;
    uint8 internal constant SWARM_SPOT = 6;
    uint8 internal constant SWARM_NHI = 7;
    // The seat type's two attested legs (src/feeds/SwarmFeeds.sol, recipe nft-sale-median): new SwarmSeatXFeed(maxAge, cap).
    // Deployed EMPTY: the first value of each is bought and relayed after the deploy.
    uint8 internal constant SWARM_SEAT_MEDIAN = 8;
    uint8 internal constant SWARM_SEAT_SPOT = 9;
    // ProvenPoolPrice(source = PoolManager, poolId, passOneE18 = base is token0, maxAge): a v4 pool's end-of-block price,
    // proven from state (audit wave 2: the depth samplers' reference).
    uint8 internal constant PROVEN_POOL = 10;

    struct FeedNode {
        uint8 kind;
        address source;
        uint8 decimals;
        uint256 maxAge;
        bytes4 selector;
        bool passOneE18;
        uint256 cap;
        uint8 a;
        uint8 b;
        bytes32 poolId; // LIVE_POOL and PROVEN_POOL only
    }

    struct IlkSpec {
        bytes32 ilk;
        address token;
        uint8 median; // feed node index
        uint8 spot; // feed node index
        uint8 nhi; // feed node index or NONE
        uint8 yieldRate; // feed node index (a RATE node) or NONE
        address pegAggregator;
        uint8 liveSpot; // feed node index or NONE (redemption payout leg only)
        bool redeemable;
        ParametersBase.Risk risk;
    }

    /// @notice One DepthSampler per IMD exit pool (v4 only: the sampler reads a v4 PoolManager). `feed0` /
    /// `feed1` are node indices into `feeds` for the two currencies' USD prices; NO_FEED = a stablecoin at $1. `poolId`
    /// is the expected id of the key (the stage refuses a key that hashes elsewhere).
    struct SamplerSpec {
        address currency0;
        address currency1;
        uint24 fee;
        int24 tickSpacing;
        address hooks;
        bytes32 poolId;
        uint256 feed0;
        uint256 feed1;
        uint256 bandBps;
        uint24 maxDeviationTicks;
        uint256 maxSteps;
        bool soldIsToken0;
    }

    uint256 internal constant NO_FEED = type(uint256).max;

    /// @notice The measured IMD depth (ImdDepth + its samplers), deployed and listed at genesis (stage 4).
    struct DepthSpec {
        bool enabled;
        SamplerSpec[] samplers;
    }

    /// @notice The seat type: SeatJoin + SeatFeed + SeatSpotLeg, registered at genesis as an auction type.
    /// The join can exist without the type, the feed cannot (it anchors on the live median at construction), so the
    /// whole module is one switch.
    struct SeatSpec {
        bool enabled;
        bytes32 ilk;
        address nft; // the identity.md collection
        address adapter; // the plane's Adapter8004
        uint256 maxSeats;
        uint256 perBorrower;
        uint8 median; // feed node: attested 7-day p25 sale median, wei per seat; its figure = distinct seats sold
        uint8 spot; // feed node: attested 1-day spot (median5), wei per seat
        uint8 ethUsd; // feed node: USD per 1e18 wei
        ParametersBase.Risk risk;
    }

    /// @notice What makes a deployment chain-specific. Mainnet: all off.
    struct ChainSpec {
        uint256 chainId; // the script refuses any other chain; 0 = any (offline systems)
        bool pulse; // deploy a Pulse and give it to the Ledger (sequencer-outage grace)
        uint64 pulseGap;
        uint64 pulseGrace;
        bool capped; // set Parameters.chainLine at genesis (never uncapped afterwards)
        uint256 chainLine;
    }

    /// @notice One type a Backstop sleeve bids on. `genesisLine` = the edge bootstrap allowance (ignored on blue).
    /// `saleMax` (collateral raw units) refills over a day: the most of this collateral the allocator may sell per day.
    struct SleeveIlk {
        bytes32 ilk;
        bool edge;
        uint128 genesisLine;
        uint128 saleMax;
    }

    /// @notice The two sleeves (blue, edge), their PricerOracle and the Allocator (their seller). Fungible types only: seat
    /// (auction) and stock types keep their Dutch auctions. `freezer` = the Safe on mainnet;
    /// nothing on chain refuses zero.
    struct BackstopSpec {
        bool enabled;
        SleeveIlk[] ilks;
        uint64 edgePremium;
        uint16 maxSlippageBps;
        address freezer;
    }

    /// @notice The minter hub's constructor numbers (day 1). With no rows they mint nothing: every
    /// spoke arrives by the hub's own 48 h ADD_SPOKE. PLACEHOLDERS until the cap research: settings for governance.
    struct Hub {
        uint128 totalCap;
        uint128 exoticCap; // <= totalCap and <= exoticFloor (the reserve is empty at deploy)
        uint128 exoticFloor;
        uint32 reserveMultiple;
    }

    struct Config {
        address governor; // the governance Safe: proposes and cancels on Parameters and Treasury
        address v1; // imdUSD v1, for the Migrator
        uint256 flashCap;
        Hub hub;
        /// @dev The cap the Safe's hub file proposes for the Migrator's row (SafeBatch file 3), inside the hub's exotic cap.
        /// Day 1: the Migrator is a hub spoke, so it can mint nothing at genesis on any config (no row).
        uint256 migratorLine;
        /// @dev The beta config (the Migrator row is proposed at Season 1's end). Since day 1 every config
        /// deploys with v1 -> v2 conversion closed; the flag still selects the beta's Safe files.
        bool migratorClosed;
        uint64 savingsShare; // savers' share of interest, 1e18
        address poolManager; // Uniswap v4 PoolManager for the imdUSD v2 / USDC peg pool (zero: no peg hook)
        address pegQuote; // USDC
        /// @dev The peg hook's quote gate (Job 2): the quote stablecoin's Chainlink USD aggregator and its max age.
        address pegQuoteFeed;
        uint256 pegQuoteFeedMaxAge;
        /// @dev D1: the depth-gated IMD-collateral type (zero: no rule), k and the first posted depth (USD, 1e18).
        bytes32 depthIlk;
        uint64 depthK;
        uint256 depthIMD;
        /// @dev E2: other chains' IMD-collateral lines counted against this chain's rule, and their chop.
        uint256 otherImdLines;
        uint64 otherImdChop;
        /// @dev true: Parameters.maxLull = 0 at genesis, so NHI-linked types (sIMD) have no liquidation grace (the beta).
        /// false: v1's 6h schedule. Moved later only through the timelock (SET_MAX_LULL).
        bool graceOff;
        FeedNode[] feeds;
        IlkSpec[] ilks;
        // Optional modules (the seat type is on in the beta: plane PR #701 made its recipe live, 2026-10-26).
        SeatSpec seats;
        ChainSpec chain;
        DepthSpec depth; // mainnet only (the k-rule's chain)
        BackstopSpec backstop; // the standing bid
    }
}

/// @notice D1/E1: the largest whole-imdUSD line the depth rule admits:
///   line x (1 + chop) + redeemCap + otherLines x (1 + otherChop) <= k x depth   (Parameters.depthRule)
/// capped at `target`. A line in a config is a TARGET; the line set is this, so it grows only as the posted depth does.
library DepthMath {
    function fit(uint256 target, uint256 k, uint256 depth, uint256 chop, uint256 redeemCap, uint256 otherLines, uint256 otherChop)
        internal
        pure
        returns (uint128)
    {
        uint256 room = k * depth / 1e18;
        uint256 used = redeemCap + otherLines * (1e18 + otherChop) / 1e18;
        uint256 l = room > used ? (room - used) * 1e18 / (1e18 + chop) : 0;
        l = l / 1e18 * 1e18;
        return uint128(l < target ? l : target);
    }
}

/// @notice Ethereum mainnet. Addresses from test/fork/MainnetAddresses.sol (each read on chain 2026-10-16).
/// Debt ceilings, the migrator line and the flash cap are PROPOSED values, subject to governance sign-off.
library MainnetConfig {
    // tokens
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant WSTETH = 0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0;
    address internal constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
    address internal constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    address internal constant SUSDS = 0xa3931d71877C0E7a3148CB7Eb4463524FEc27fbD;
    address internal constant METAMORPHO_STEAKHOUSE_USDC = 0xBEEF01735c132Ada46AA9aA4c54623cAA92A64CB;
    address internal constant SIMD = 0x9Efa934D9fAd4AE28c998a40195646b965a97247;
    address internal constant V1_IMDUSD = 0x61aAF8a992A3143e2B0C9cB0030b9fE702854a25;
    // Chainlink
    address internal constant CL_ETH_USD = 0x5f4eC3Df9cbd43714FE2740f5E3616155c5b8419;
    address internal constant CL_STETH_USD = 0xCfE54B5cD566aB89272946F602D76Ea879CAb4a8;
    address internal constant CL_BTC_USD = 0xF4030086522a5bEEa4988F8cA5B36dbC97BeE88c;
    address internal constant CL_WBTC_BTC = 0xfdFD9C85aD200c506Cf9e21F1FD8dd01932FBB23;
    address internal constant CL_CBBTC_USD = 0x2665701293fCbEB223D11A08D826563EDcCE423A;
    address internal constant CL_USDC_USD = 0x8fFfFfd4AfB6115b954Bd326cbe7B4BA576818f6;
    address internal constant CL_USDT_USD = 0x3E7d1eAB13ad0104d2750B8863b489D65364e32D;
    address internal constant CL_USDS_USD = 0xfF30586cD0F29eD462364C7e81375FC0C71219b1;
    // IMD's deepest market: Uniswap v4 native ETH / IMD, fee 10000, tickSpacing 200, no hook (~$1.9M, 2026-10-18).
    // currency0 = native ETH, so IMD is token1.
    address internal constant UNIV4_POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    bytes32 internal constant IMD_ETH_POOL_ID = 0xb07d640fd9e2eb9dc81b953c8e4fd006bdfeaf276010fb5418eb763ca15abfb3;

    address internal constant GOVERNANCE_SAFE = 0xbeFd108085613662356aa26A2466Ad3426DA9C32;

    // identity.md seats (the nft-sale-median recipe is live on the plane since PR #701, 2026-10-26).
    address internal constant IDMD = 0x0000eC93127BAA929E58E97dd0095A2BFb38ec1D;
    address internal constant IMD_AGENT_ADAPTER = 0xde152AfB7db5373F34876E1499fbD893A82dD336; // IMD6900.IMD_AGENT_ADAPTER()

    bytes4 internal constant CONVERT = bytes4(keccak256("convertToAssets(uint256)"));
    uint256 internal constant CAP = uint256(0.001e18) / 1 days; // share-rate growth cap, 0.1%/day

    // feed node indices
    uint8 internal constant F_ETH = 0;
    uint8 internal constant F_STETH = 1;
    uint8 internal constant F_WSTETH = 2;
    uint8 internal constant F_CBBTC = 3;
    uint8 internal constant F_BTC = 4;
    uint8 internal constant F_WBTC_BTC = 5;
    uint8 internal constant F_WBTC = 6;
    uint8 internal constant F_USDS = 7;
    uint8 internal constant F_SUSDS = 8;
    uint8 internal constant F_USDC = 9;
    uint8 internal constant F_SUSDC = 10;
    uint8 internal constant F_USDT = 11;
    /// @dev The sIMD legs and NHI are v2's own SwarmFeed leaves (2x stale cap, question binding), answering the
    /// same swarm questions as v1's feeds, not v1's deployed feeds. Wei of ETH per 1e18 IMD.
    uint8 internal constant F_IMD_MEDIAN = 12;
    /// @dev Pool 0xb07d's END-OF-BLOCK price, proven from Ethereum state (ProvenPoolPrice), and x ETH/USD. Two readers: the
    /// depth samplers' reference (audit wave 2), and since price design C (2026-11-14) sIMD's SPOT leg, in place of the
    /// swarm spot leaf (same pool, one block, no attester: a compromised key or a wrong majority can no longer move it).
    uint8 internal constant F_IMD_PROVEN = 13;
    uint8 internal constant F_IMD_USD_PROVEN = 14;
    /// @dev sIMD's spot leg: the proven product x sIMD's share rate. ProvenPoolPrice reports `proven()`, so the Pricer
    /// gives sIMD the twin rule while the legs disagree (Pricer: the spot, or the median's attested value within one
    /// allowance of the stored median, never below the spot).
    uint8 internal constant F_SIMD_SPOT = 15;
    uint8 internal constant F_NHI = 16;
    uint8 internal constant F_IMD_LIVE = 17; // wei ETH per 1e18 IMD, this block
    uint8 internal constant F_IMD_USD_LIVE = 18;
    uint8 internal constant F_SIMD_LIVE = 19;
    /// @dev D4: wstETH's second leg, ETH/USD x stEthPerToken (the underlying's own feed, not stETH/USD).
    uint8 internal constant F_WSTETH_ETH = 20;
    /// @dev The sIMD median: IMD/ETH median x ETH/USD x sIMD's share rate (what v1's SharePriceFeed computed from v1's legs).
    uint8 internal constant F_IMD_USD_MEDIAN = 21;
    uint8 internal constant F_SIMD_MEDIAN = 22;
    /// @dev A proven price is fresh for 6 hours after its block (gas review; a proof is ~887k gas). A push cannot move a proven
    /// reference whatever its age; age matters only when the market really moved, and each sampler still refuses a live tick more
    /// than 400 ticks (~4%) from it. The keeper re-proves when the pool drifts > 1.5% from it, a sample refuses it, or it nears 6 h.
    /// As sIMD's spot leg (design C) the same 6 h applies: a stale spot stops borrowing (no agreement) and leaves liquidation
    /// on the median; the keeper proves on drift, so in a moving market the spot is never more than ~1.5% from the pool.
    uint256 internal constant PROVEN_MAX_AGE = 6 hours;
    /// @dev v1's lifetimes and caps (1 h and 20% on the prices, 1 day and 20% on NHI).
    uint256 internal constant IMD_LEG_MAX_AGE = 1 hours;
    uint256 internal constant NHI_MAX_AGE = 1 days;
    uint256 internal constant SWARM_CAP_BPS = 2_000;
    /// @dev D1 defaults: k 0.8 on the 7-day minimum of IMD depth to -15%. The depth posted at
    /// genesis is the 7-day low measured 2026-10-29 (block 26295670): $80.1k. Re-measure before posting.
    uint64 internal constant DEPTH_K = 0.8e18;
    uint256 internal constant DEPTH_IMD = 80_100e18;
    /// @dev E1: the full config's sIMD line is a TARGET: the line set is min(100k, what D1 admits at the posted depth).
    /// At $80.1k that is 33,733; 100k needs a posted depth of about $179.5k.
    uint256 internal constant SIMD_LINE_TARGET = 100_000e18;
    uint64 internal constant SIMD_CHOP = 0.2e18;
    /// @dev E2: the Robinhood IMD type's line and chop, from the pre-day-1 Robinhood house (not deployed on day 1). The house
    /// itself sets otherImdLines 0 (HouseConfig) and keeps the chop.
    uint128 internal constant ROBINHOOD_IMD_LINE = 3_000e18;
    uint64 internal constant ROBINHOOD_IMD_CHOP = 0.2e18;
    uint128 internal constant SIMD_REDEEM_CAP = 0; // HOUSE: SIMD is not redeemable, so no window (was 20k / 2 h)

    // IMD's v4 exit pools (measured 2026-10-29: 0xb07d 77% of depth to -15%, POOL4 7%, the v1 imdUSD/IMD pool
    // ~0.5%). The two v3 pools (USDC/IMD ~11%, USDT/IMD ~4%) are left out: DepthSampler reads v4 only, and leaving depth
    // out only lowers the line (conservative).
    address internal constant IMD_TOKEN = 0xD34a99Bc0f67aE1bbd63C660e6d0b0dd03E263B7;
    address internal constant POOL4_HOOK = 0xc6C965Bd164c483e87d0B550671798e9A3602840;
    bytes32 internal constant POOL4_ID = 0x415829f72e9f54531c26eae76f107618540e898a45d6ae35959e143f5faca704;
    /// @dev The Treasury's v1 imdUSD/IMD pool, tickSpacing 10, opened by the Safe 2026-11-09 (block 26,379,044). It replaces the
    /// spacing-60 pool 0x5e0b6d80..6c8e, stranded at IMD 4.17 imdUSD with nothing in range (the sampler refused PoolOffReference).
    bytes32 internal constant IMDUSD_V1_IMD_POOL_ID = 0x617d697bdafcfd21b137e811149af6e13328d644ac18f189ffd54e079aefb472;

    /// @dev Band 1500 = -15%, the analysis' definition. The IMD reference is pool 0xb07d's END-OF-BLOCK price, proven from
    /// Ethereum state (ProvenPoolPrice), x ETH/USD (F_IMD_USD_PROVEN). Audit wave 2: the LIVE price used before could be pushed
    /// with no capital held (push, sample, push back in one transaction or bundle, ~2% of the push; four pushed hours lowered
    /// the sIMD line ~8 days). A proven price cannot move inside the sampling transaction; distorting it needs a push held
    /// across a block's end. It is fresh for PROVEN_MAX_AGE (6 h): the keeper proves the previous block before a sample only when it is due (drift, a refusal, age), in the same bundle;
    /// a stale reference refuses the sample (fail closed). An attested reference was rejected: bought on demand, stale most
    /// hours. Each sampler still refuses a live tick more than `maxDeviationTicks` (400) from the reference.
    function _depthSamplers(DeployTypes.Config memory c) private pure {
        c.depth.enabled = true;
        c.depth.samplers = new DeployTypes.SamplerSpec[](3);
        c.depth.samplers[0] = _sampler(address(0), IMD_TOKEN, 10_000, 200, address(0), IMD_ETH_POOL_ID, F_ETH);
        c.depth.samplers[1] = _sampler(address(0), IMD_TOKEN, 10_000, 60, POOL4_HOOK, POOL4_ID, F_ETH);
        c.depth.samplers[2] =
            _sampler(V1_IMDUSD, IMD_TOKEN, 3_000, 10, address(0), IMDUSD_V1_IMD_POOL_ID, DeployTypes.NO_FEED);
    }

    function _sampler(address c0, address c1, uint24 fee, int24 spacing, address hooks, bytes32 id, uint256 feed0)
        private
        pure
        returns (DeployTypes.SamplerSpec memory)
    {
        return DeployTypes.SamplerSpec({
            currency0: c0,
            currency1: c1,
            fee: fee,
            tickSpacing: spacing,
            hooks: hooks,
            poolId: id,
            feed0: feed0,
            feed1: F_IMD_USD_PROVEN,
            bandBps: 1_500,
            maxDeviationTicks: 400,
            maxSteps: 4_096,
            soldIsToken0: false
        });
    }

    /// @notice The sIMD line D1 admits at `depth` (k 0.8, Robinhood's IMD line counted: E2), capped at `target`.
    function simdLineFor(uint256 target, uint256 depth) internal pure returns (uint128) {
        return DepthMath.fit(
            target, DEPTH_K, depth, SIMD_CHOP, SIMD_REDEEM_CAP, ROBINHOOD_IMD_LINE, ROBINHOOD_IMD_CHOP
        );
    }

    function get() internal pure returns (DeployTypes.Config memory c) {
        c.governor = GOVERNANCE_SAFE;
        c.v1 = V1_IMDUSD;
        c.flashCap = 10_000_000e18;
        // The Migrator row's cap in the Safe's hub file (SafeBatch file 3). v1 supply: 56,631.59 on 2026-10-18, 110,900.44
        // on 2026-10-19. Later raises: the Safe, via the hub's 48h SET_CAP.
        c.migratorLine = 150_000e18;
        // Minter hub constructor numbers: PLACEHOLDERS. The exotic cap
        // sits inside the floor (no reserve yet) and covers the Migrator row above.
        c.hub = DeployTypes.Hub({totalCap: 300_000e18, exoticCap: 150_000e18, exoticFloor: 150_000e18, reserveMultiple: 3});
        // The peg hook at genesis: bufferTarget 0, and (day 1) no mint right at all: the token's keeper slot is
        // the minter hub. Setting the buffer target (5,000 USDC) is a governance act after launch (SafeBatch).
        c.poolManager = UNIV4_POOL_MANAGER;
        c.pegQuote = USDC;
        // USDC/USD: "USDC / USD", 8 decimals, 24h heartbeat (read 2026-10-28: 0.99971556, updated 7.8h before)
        c.pegQuoteFeed = CL_USDC_USD;
        c.pegQuoteFeedMaxAge = 1 days + 1 hours;
        c.savingsShare = 0.35e18; // 35%, governed 0-50%, 10 points per change
        (c.depthIlk, c.depthK, c.depthIMD) = ("SIMD", DEPTH_K, DEPTH_IMD); // depthIMD = the posted CAP on the measured depth
        _depthSamplers(c);
        // E2: Robinhood's IMD type sells into the same IMD market: its line counts against this rule.
        (c.otherImdLines, c.otherImdChop) = (ROBINHOOD_IMD_LINE, ROBINHOOD_IMD_CHOP);

        c.feeds = new DeployTypes.FeedNode[](23);
        c.feeds[F_ETH] = _cl(CL_ETH_USD, 18, 1 hours + 10 minutes);
        c.feeds[F_STETH] = _cl(CL_STETH_USD, 18, 1 hours + 10 minutes);
        c.feeds[F_WSTETH] = _rate(WSTETH, bytes4(keccak256("stEthPerToken()")), false, F_STETH);
        c.feeds[F_CBBTC] = _cl(CL_CBBTC_USD, 8, 1 days + 1 hours);
        c.feeds[F_BTC] = _cl(CL_BTC_USD, 8, 1 hours + 10 minutes);
        c.feeds[F_WBTC_BTC] = _cl(CL_WBTC_BTC, 18, 1 days + 1 hours);
        c.feeds[F_WBTC] = _product(F_BTC, F_WBTC_BTC);
        // 24h heartbeat + 1h, as USDT and the peg quote: at exactly 1 day the USDC/USDS types read stale around every
        // heartbeat update (audit wave 1).
        c.feeds[F_USDS] = _cl(CL_USDS_USD, 18, 1 days + 1 hours);
        c.feeds[F_SUSDS] = _rate(SUSDS, CONVERT, true, F_USDS);
        c.feeds[F_USDC] = _cl(CL_USDC_USD, 6, 1 days + 1 hours);
        c.feeds[F_SUSDC] = _rate(METAMORPHO_STEAKHOUSE_USDC, CONVERT, true, F_USDC);
        c.feeds[F_USDT] = _cl(CL_USDT_USD, 6, 1 days + 1 hours);
        c.feeds[F_IMD_MEDIAN] = _swarm(DeployTypes.SWARM_PRICE, IMD_LEG_MAX_AGE);
        c.feeds[F_IMD_PROVEN] = _proven(UNIV4_POOL_MANAGER, IMD_ETH_POOL_ID, false, PROVEN_MAX_AGE);
        c.feeds[F_IMD_USD_PROVEN] = _product(F_IMD_PROVEN, F_ETH);
        c.feeds[F_SIMD_SPOT] = _rate(SIMD, CONVERT, true, F_IMD_USD_PROVEN);
        c.feeds[F_NHI] = _swarm(DeployTypes.SWARM_NHI, NHI_MAX_AGE);
        c.feeds[F_IMD_LIVE] = _live(UNIV4_POOL_MANAGER, IMD_ETH_POOL_ID, false);
        c.feeds[F_IMD_USD_LIVE] = _product(F_IMD_LIVE, F_ETH);
        c.feeds[F_SIMD_LIVE] = _rate(SIMD, CONVERT, true, F_IMD_USD_LIVE);
        // D4. Read on chain 2026-10-29: ETH/USD 8 dec $2,303.66; BTC/USD 8 dec $79,753.84 (both
        // ~1h heartbeat); wstETH.stEthPerToken() = 1.2474.
        c.feeds[F_WSTETH_ETH] = _rate(WSTETH, bytes4(keccak256("stEthPerToken()")), false, F_ETH);
        c.feeds[F_IMD_USD_MEDIAN] = _product(F_IMD_MEDIAN, F_ETH);
        c.feeds[F_SIMD_MEDIAN] = _rate(SIMD, CONVERT, true, F_IMD_USD_MEDIAN);

        uint8 N = DeployTypes.NONE;
        c.ilks = new DeployTypes.IlkSpec[](9);
        c.ilks[0] = _ilk("ETH", WETH, F_ETH, F_ETH, N, N, address(0), _blue(_r(1.4e18, 0.1e18, 0.01e18, 0, 2_000_000e18)));
        c.ilks[1] = _ilk("WSTETH", WSTETH, F_WSTETH, F_WSTETH_ETH, N, F_WSTETH, address(0), _blue(_r(1.45e18, 0.1e18, 0.01e18, 0.1e18, 2_000_000e18)));
        c.ilks[2] = _ilk("CBBTC", CBBTC, F_CBBTC, F_BTC, N, N, address(0), _blue(_r(1.5e18, 0.12e18, 0.015e18, 0, 1_000_000e18)));
        c.ilks[3] = _ilk("WBTC", WBTC, F_WBTC, F_BTC, N, N, address(0), _blue(_r(1.5e18, 0.12e18, 0.015e18, 0, 1_000_000e18)));
        c.ilks[4] = _ilk("S-USDS", SUSDS, F_SUSDS, F_SUSDS, N, F_SUSDS, CL_USDS_USD, _stable(0.05e18, 0.1e18, 1_000_000e18));
        c.ilks[5] = _ilk("S-USDC-STEAKHOUSE", METAMORPHO_STEAKHOUSE_USDC, F_SUSDC, F_SUSDC, N, F_SUSDC, CL_USDC_USD, _stable(0.05e18, 0.1e18, 1_000_000e18));
        // mat follows NHI; line = E1's rule-admitted line at the genesis depth (target 100k)
        ParametersBase.Risk memory ir = _r(1.7e18, SIMD_CHOP, 0.04e18, 0, simdLineFor(SIMD_LINE_TARGET, DEPTH_IMD));
        ir.skew = 0.05e18; // 5% (was 10% in code)
        // HOUSE: the redemption fields stay in the struct (no payload change), unread; the window is gone (0).
        ir.redeemFloor = 0.005e18;
        ir.redeemDivisor = 2;
        ir.redeemCap = SIMD_REDEEM_CAP;
        c.ilks[6] = _ilk("SIMD", SIMD, F_SIMD_MEDIAN, F_SIMD_SPOT, F_NHI, N, address(0), ir);
        c.ilks[6].liveSpot = F_SIMD_LIVE;
        c.ilks[7] = _ilk("USDC", USDC, F_USDC, F_USDC, N, N, CL_USDC_USD, _held(500_000e18));
        c.ilks[8] = _ilk("USDT", USDT, F_USDT, F_USDT, N, N, CL_USDT_USD, _held(500_000e18));

        // Off in the FULL config until the full launch: the beta registers it (BetaConfig) on its own seat leaves.
        c.seats = seatSpec(false, N, N, F_ETH);
        c.backstop = backstopSpec(SIMD_LINE_TARGET);
        c.chain.chainId = 1; // no Pulse (Chainlink-priced mainnet needs none)
        // The full config is UNCAPPED (explicit; only the beta config is capped): its per-type lines are the limit.
        // A cap set at genesis can never be removed (Parameters), so a full launch that wants one decides it here.
        (c.chain.capped, c.chain.chainLine) = (false, 0);
    }

    /// @notice On mainnet: the blue sleeve bids on ETH, wstETH, cbBTC, WBTC and the two staked stables (six
    /// tokens of the sleeve's MAX_TOKENS 10: four slots stay free for later blue collateral); the edge sleeve on sIMD, with a bootstrap allowance of the sIMD line TARGET (the
    /// genesis line is 0 in the beta: a 0 bootstrap would shut sIMD until the sleeve filled). Held USDC/USDT are not covered
    /// (they are $1 collateral the caller path clears at no loss). Daily sale limits,
    /// roughly $100k-200k of each token at 2026-11 prices.
    function backstopSpec(uint256 simdBootstrap) internal pure returns (DeployTypes.BackstopSpec memory b) {
        b.enabled = true;
        b.edgePremium = 0.2e18; // 20% of edge-type interest to the edge sleeve
        b.maxSlippageBps = 200;
        // The Allocator's freezer from genesis (audit wave 1) is the Safe: there is no separate freezer key.
        // The four discretionary Allocator jobs are rule-driven, so no keeper key routes protocol funds and nothing needs a
        // faster stop than the Safe; each action's daily bucket bounds a loss until it signs. The protocol's watcher alerts.
        b.freezer = GOVERNANCE_SAFE;
        b.ilks = new DeployTypes.SleeveIlk[](7);
        b.ilks[0] = DeployTypes.SleeveIlk("ETH", false, 0, 50e18);
        b.ilks[1] = DeployTypes.SleeveIlk("WSTETH", false, 0, 40e18);
        b.ilks[2] = DeployTypes.SleeveIlk("CBBTC", false, 0, 2e8);
        b.ilks[3] = DeployTypes.SleeveIlk("WBTC", false, 0, 2e8);
        b.ilks[4] = DeployTypes.SleeveIlk("S-USDS", false, 0, 200_000e18);
        b.ilks[5] = DeployTypes.SleeveIlk("S-USDC-STEAKHOUSE", false, 0, 200_000e18);
        // sIMD shares: ~1.25e5 raw shares per IMD (Treasury 114.5M shares ~ 913 IMD, 2026-10): 1e27 ~ 8k IMD a day.
        b.ilks[6] = DeployTypes.SleeveIlk("SIMD", true, uint128(simdBootstrap), 1e27);
    }

    /// @notice SEAT at the launch limits (25 seats, 3 per borrower, mat 250%, rate floor 8%, not redeemable,
    /// skew 25%, 10% fee on rewards). Feed indices are nodes of the same config.
    function seatSpec(bool enabled, uint8 median, uint8 spot, uint8 ethUsd)
        internal
        pure
        returns (DeployTypes.SeatSpec memory s)
    {
        s.enabled = enabled;
        s.ilk = "SEAT";
        s.nft = IDMD;
        s.adapter = IMD_AGENT_ADAPTER;
        s.maxSeats = 25;
        s.perBorrower = 3;
        (s.median, s.spot, s.ethUsd) = (median, spot, ethUsd);
        s.risk = ParametersBase.Risk({
            mat: 2.5e18,
            chop: 0.1e18,
            cut: 0.5e18,
            chip: 0.1e18,
            rateFloor: 0.08e18,
            yieldFee: 0.1e18,
            skew: 0.25e18,
            pegFloor: 0,
            line: 40_000e18, // 25 x $4,000 x 40%; the 25-seat count binds first
            dust: 100e18,
            redeemFloor: 0.005e18,
            redeemDivisor: 4,
            redeemCap: 0
        });
    }

    // ---------------------------------------------------------------- builders

    function _cl(address agg, uint8 dec, uint256 maxAge) private pure returns (DeployTypes.FeedNode memory n) {
        n.kind = DeployTypes.CHAINLINK;
        n.source = agg;
        n.decimals = dec;
        n.maxAge = maxAge;
    }

    function _rate(address src, bytes4 sel, bool one, uint8 underlying) private pure returns (DeployTypes.FeedNode memory n) {
        n.kind = DeployTypes.RATE;
        n.source = src;
        n.selector = sel;
        n.passOneE18 = one;
        n.cap = CAP;
        n.a = underlying;
    }

    function _product(uint8 a, uint8 b) private pure returns (DeployTypes.FeedNode memory n) {
        n.kind = DeployTypes.PRODUCT;
        n.a = a;
        n.b = b;
    }

    function _live(address manager, bytes32 poolId, bool baseIsToken0) private pure returns (DeployTypes.FeedNode memory n) {
        n.kind = DeployTypes.LIVE_POOL;
        n.source = manager;
        n.poolId = poolId;
        n.passOneE18 = baseIsToken0;
    }

    function _proven(address manager, bytes32 poolId, bool baseIsToken0, uint256 maxAge)
        private
        pure
        returns (DeployTypes.FeedNode memory n)
    {
        n.kind = DeployTypes.PROVEN_POOL;
        n.source = manager;
        n.poolId = poolId;
        n.passOneE18 = baseIsToken0;
        n.maxAge = maxAge;
    }

    function _swarm(uint8 kind, uint256 maxAge) private pure returns (DeployTypes.FeedNode memory n) {
        n.kind = kind;
        n.maxAge = maxAge;
        n.cap = SWARM_CAP_BPS;
    }

    function _ilk(
        bytes32 ilk,
        address token,
        uint8 median,
        uint8 spot,
        uint8 nhi,
        uint8 yieldRate,
        address peg,
        ParametersBase.Risk memory risk
    ) private pure returns (DeployTypes.IlkSpec memory s) {
        s = DeployTypes.IlkSpec(ilk, token, median, spot, nhi, yieldRate, peg, DeployTypes.NONE, false, risk); // HOUSE (B4): none redeemable
    }

    function _r(uint64 mat, uint64 chop, uint64 rateFloor, uint64 yieldFee, uint128 line)
        private
        pure
        returns (ParametersBase.Risk memory)
    {
        return ParametersBase.Risk({
            mat: mat,
            chop: chop,
            cut: 0.5e18,
            chip: 0.1e18,
            rateFloor: rateFloor,
            yieldFee: yieldFee,
            skew: 0.05e18,
            pegFloor: 0,
            line: line,
            dust: 100e18,
            redeemFloor: 0.005e18,
            redeemDivisor: 4,
            redeemCap: 0
        });
    }

    /// @dev Chainlink-priced volatile collateral: fee floor 0.5%, divisor 4, uncapped.
    function _blue(ParametersBase.Risk memory r) private pure returns (ParametersBase.Risk memory) {
        r.redeemFloor = 0.005e18;
        r.redeemDivisor = 4;
        return r;
    }

    /// @dev Stablecoin types: fee floor 0.10%, divisor 8, uncapped.
    function _stable(uint64 chop, uint64 yieldFee, uint128 line) private pure returns (ParametersBase.Risk memory r) {
        r = _r(1.08e18, chop, 0.005e18, yieldFee, line);
        r.pegFloor = 0.98e18;
        r.redeemFloor = 0.001e18;
        r.redeemDivisor = 8;
    }

    function _held(uint128 line) private pure returns (ParametersBase.Risk memory r) {
        r = _r(1.05e18, 0.03e18, 0.005e18, 0, line);
        r.pegFloor = 0.98e18;
        r.redeemFloor = 0.001e18;
        r.redeemDivisor = 8;
    }
}

/// @notice The capped live beta: the full mainnet config with only these
/// changes, so every feed, address and risk value other than the ceilings is the confirmed full-launch one.
///   - debt ceilings: ETH/wstETH 50k each, cbBTC/WBTC 25k each, sIMD 50k, sUSDS/Steakhouse USDC 12.5k each,
///     USDC/USDT (held) 25k each, PEG positions 25k: 300k in total (PEG counts in the chain cap, so its line
///     is inside the budget, carved from the two yield-stable lines; the seat type's 40k sits on top, bounded by its
///     25-seat count and by the 300k chain cap);
///   - migrator line 0 (`migratorClosed`): v1 -> v2 opens later, through the timelock;
///   - flash-mint cap 100k;
///   - chain-wide debt cap 300k at genesis (`chain.capped`; full: uncapped);
///   - redemption divisor 16 on ETH/wstETH/cbBTC/WBTC (full: 4);
///   - no liquidation grace on sIMD (`graceOff`: Parameters.maxLull 0; full: v1's 6h NHI schedule);
///   - SEATS ON: two new swarm leaves (seat median + spot,
///     nodes F_SEAT_MEDIAN / F_SEAT_SPOT appended to the feed list), SeatFeed reading the median's figure as sales7d,
///     the launch limits (25 seats, 3 per borrower, mat 250%, line 40k). Deployed with EMPTY legs: the type prices at
///     0 (no borrowing) until the deployment relays the first median + spot;
/// Unchanged from the full config and already the beta values: keeper cap 0 at genesis (the script never sets it),
/// savings share 35%, no fee-note series (FeeNotes is deployed dormant: a series opens only through the timelock),
/// below-peg reserve empty at genesis (any USDC seed is a post-deploy governance act).
library BetaConfig {
    uint256 internal constant TOTAL_LINES = 300_000e18; // incl. the sIMD line opened on day 7 and the PEG line
    uint128 internal constant SIMD_LINE_TARGET = 50_000e18;
    uint64 internal constant BLUE_REDEEM_DIVISOR = 16;

    function get() internal pure returns (DeployTypes.Config memory c) {
        c = MainnetConfig.get();
        c.flashCap = 100_000e18;
        c.migratorClosed = true;
        // A chain-wide debt cap of 300k at genesis (Parameters.setGenesisChainLine; Ledger._checkLines counts
        // Σ debt + bad debt of every type on each borrow). The type lines, PEG included, sum to 250k at genesis
        // and 300k once the day-7 sIMD line reaches its 50k target; 340k with the seat type's 40k, where the chain line binds.
        // Raising it is SET_CHAIN_LINE (48h); it can never be removed.
        (c.chain.capped, c.chain.chainLine) = (true, TOTAL_LINES);
        // The edge bootstrap's genesisLine = the beta's sIMD target. It falls linearly to 0 over 60 days from the genesis
        // listing (Backstop.bootstrap), so on day 7 it is 50k x 53/60 (~44.2k), on day 20 ~33.3k, on day 60 zero.
        c.backstop = MainnetConfig.backstopSpec(SIMD_LINE_TARGET);
        // sIMD is bitten as soon as it is marked in the beta (no 6h grace). Restoring the grace is a
        // SET_MAX_LULL proposal (48h), no redeploy.
        c.graceOff = true;
        _line(c, "ETH", 50_000e18);
        _line(c, "WSTETH", 50_000e18);
        _line(c, "CBBTC", 25_000e18);
        _line(c, "WBTC", 25_000e18);
        _line(c, "S-USDS", 12_500e18);
        _line(c, "S-USDC-STEAKHOUSE", 12_500e18);
        // D2: the sIMD line opens on day 7, in the same Safe batch as the keeper cap, at
        // min(SIMD_LINE_TARGET, what D1 allows on the depth posted that day). 0 at genesis.
        _line(c, "SIMD", 0);
        _line(c, "USDC", 25_000e18);
        _line(c, "USDT", 25_000e18);
        // The blue types' redemption base rate rises 4x slower in the beta (divisor 4 -> 16, the bound in
        // Parameters.MAX_REDEEM_DIVISOR): with small lines, one redemption is a large share of supply and would pin the
        // fee near its 5% cap. Stables stay 8, sIMD 2. The full config keeps 4.
        _divisor(c, "ETH", BLUE_REDEEM_DIVISOR);
        _divisor(c, "WSTETH", BLUE_REDEEM_DIVISOR);
        _divisor(c, "CBBTC", BLUE_REDEEM_DIVISOR);
        _divisor(c, "WBTC", BLUE_REDEEM_DIVISOR);
        _seats(c);
    }

    uint8 internal constant F_SEAT_MEDIAN = 23; // appended after MainnetConfig's 23 nodes
    uint8 internal constant F_SEAT_SPOT = 24;
    /// @dev Both legs are refreshed about daily (2 x 0.5 IMD); a day and two hours of life covers one missed slot.
    uint256 internal constant SEAT_MAX_AGE = 26 hours;
    /// @dev Per-epoch move caps of the leaves (SwarmFeed). The median also has SeatFeed's 20%-per-update fall cap.
    uint256 internal constant SEAT_MEDIAN_CAP_BPS = 3_000;
    uint256 internal constant SEAT_SPOT_CAP_BPS = 5_000;

    function _seats(DeployTypes.Config memory c) private pure {
        DeployTypes.FeedNode[] memory f = new DeployTypes.FeedNode[](c.feeds.length + 2);
        for (uint256 i; i < c.feeds.length; ++i) f[i] = c.feeds[i];
        require(c.feeds.length == F_SEAT_MEDIAN, "beta: seat node index");
        f[F_SEAT_MEDIAN].kind = DeployTypes.SWARM_SEAT_MEDIAN;
        f[F_SEAT_MEDIAN].maxAge = SEAT_MAX_AGE;
        f[F_SEAT_MEDIAN].cap = SEAT_MEDIAN_CAP_BPS;
        f[F_SEAT_SPOT].kind = DeployTypes.SWARM_SEAT_SPOT;
        f[F_SEAT_SPOT].maxAge = SEAT_MAX_AGE;
        f[F_SEAT_SPOT].cap = SEAT_SPOT_CAP_BPS;
        c.feeds = f;
        c.seats = MainnetConfig.seatSpec(true, F_SEAT_MEDIAN, F_SEAT_SPOT, MainnetConfig.F_ETH);
    }

    error UnknownBetaIlk(bytes32 ilk);

    function _line(DeployTypes.Config memory c, bytes32 ilk, uint128 line) private pure {
        c.ilks[_at(c, ilk)].risk.line = line;
    }

    function _divisor(DeployTypes.Config memory c, bytes32 ilk, uint64 divisor) private pure {
        c.ilks[_at(c, ilk)].risk.redeemDivisor = divisor;
    }

    function _at(DeployTypes.Config memory c, bytes32 ilk) private pure returns (uint256) {
        for (uint256 i; i < c.ilks.length; ++i) {
            if (c.ilks[i].ilk == ilk) return i;
        }
        revert UnknownBetaIlk(ilk);
    }
}

/// @notice THE IMD HOUSE ON ETHEREUM ( stage 5): the house's own Parameters / Pricer / Treasury /
/// Ledger / Liquidator against the CORE token and hub (no ImdUSD, no Redeemer, no Pulse, no savings, no peg, no Allocator, no
/// blue sleeve). Types: SIMD and SEAT, both at line 0 (file HL raises them once their legs are seeded and checked).
/// The sIMD / NHI / seat legs, the proven pool price, ImdDepth + its samplers and the edge sleeve as in the beta config.
/// Only the price nodes these types and samplers read are deployed (the closure of their indices, renumbered).
library HouseConfig {
    function get() internal pure returns (DeployTypes.Config memory c) {
        (c,) = build();
    }

    /// @notice The config and, for each deployed node, its index in BetaConfig's (= MainnetConfig's) feed list: the house
    /// record keeps that index space (the keeper reads `feeds[12]`, `[13]`, `[16]`, `[17]`: FEED_NODE).
    function build() internal pure returns (DeployTypes.Config memory c, uint8[] memory from) {
        DeployTypes.Config memory b = BetaConfig.get();
        c.governor = b.governor;
        (c.depthIlk, c.depthK, c.depthIMD) = (b.depthIlk, b.depthK, b.depthIMD);
        (c.otherImdLines, c.otherImdChop) = (0, b.otherImdChop); // no 4663 IMD market on day 1
        c.graceOff = b.graceOff;
        c.chain.chainId = 1;
        c.poolManager = b.poolManager; // the depth samplers read v4 pools; the house deploys no peg pool (pegQuote stays 0)
        // The nodes the house reads: SIMD's legs, the seat legs, the samplers' legs.
        uint256 simd = _ilkAt(b, "SIMD");
        bool[] memory need = new bool[](b.feeds.length);
        DeployTypes.IlkSpec memory s = b.ilks[simd];
        _mark(b, need, s.median);
        _mark(b, need, s.spot);
        _mark(b, need, s.nhi);
        _mark(b, need, s.liveSpot);
        _mark(b, need, s.yieldRate);
        _mark(b, need, b.seats.median);
        _mark(b, need, b.seats.spot);
        _mark(b, need, b.seats.ethUsd);
        for (uint256 i; i < b.depth.samplers.length; ++i) {
            if (b.depth.samplers[i].feed0 != DeployTypes.NO_FEED) _mark(b, need, uint8(b.depth.samplers[i].feed0));
            if (b.depth.samplers[i].feed1 != DeployTypes.NO_FEED) _mark(b, need, uint8(b.depth.samplers[i].feed1));
        }
        uint8[] memory to = new uint8[](b.feeds.length);
        uint256 n;
        for (uint256 i; i < b.feeds.length; ++i) {
            if (need[i]) to[i] = uint8(n++);
        }
        c.feeds = new DeployTypes.FeedNode[](n);
        from = new uint8[](n);
        for (uint256 i; i < b.feeds.length; ++i) {
            if (!need[i]) continue;
            from[to[i]] = uint8(i);
            DeployTypes.FeedNode memory f = b.feeds[i];
            if (f.kind == DeployTypes.PRODUCT) (f.a, f.b) = (to[f.a], to[f.b]);
            else if (f.kind == DeployTypes.RATE) f.a = to[f.a];
            c.feeds[to[i]] = f;
        }
        c.ilks = new DeployTypes.IlkSpec[](1);
        (s.median, s.spot) = (to[s.median], to[s.spot]);
        s.nhi = _re(to, s.nhi);
        s.liveSpot = _re(to, s.liveSpot);
        s.yieldRate = _re(to, s.yieldRate);
        s.redeemable = false; // the house lists no redeemable type (house B4)
        s.risk.line = 0;
        c.ilks[0] = s;
        c.seats = b.seats;
        (c.seats.median, c.seats.spot, c.seats.ethUsd) = (to[b.seats.median], to[b.seats.spot], to[b.seats.ethUsd]);
        c.seats.risk.line = 0;
        c.depth.enabled = b.depth.enabled;
        c.depth.samplers = b.depth.samplers;
        for (uint256 i; i < c.depth.samplers.length; ++i) {
            DeployTypes.SamplerSpec memory sp = c.depth.samplers[i];
            if (sp.feed0 != DeployTypes.NO_FEED) sp.feed0 = to[sp.feed0];
            if (sp.feed1 != DeployTypes.NO_FEED) sp.feed1 = to[sp.feed1];
        }
        // The edge sleeve only, on SIMD, with the beta's bootstrap line (no Allocator: sale limits unused, saleMax kept).
        c.backstop.enabled = true;
        c.backstop.edgePremium = b.backstop.edgePremium;
        c.backstop.freezer = b.governor;
        c.backstop.ilks = new DeployTypes.SleeveIlk[](1);
        for (uint256 i; i < b.backstop.ilks.length; ++i) {
            if (b.backstop.ilks[i].ilk == "SIMD") c.backstop.ilks[0] = b.backstop.ilks[i];
        }
        require(c.backstop.ilks[0].edge, "house: SIMD must be an edge listing");
    }

    function _mark(DeployTypes.Config memory b, bool[] memory need, uint8 i) private pure {
        if (i == DeployTypes.NONE || need[i]) return;
        need[i] = true;
        DeployTypes.FeedNode memory f = b.feeds[i];
        if (f.kind == DeployTypes.PRODUCT) {
            _mark(b, need, f.a);
            _mark(b, need, f.b);
        } else if (f.kind == DeployTypes.RATE) {
            _mark(b, need, f.a);
        }
    }

    function _re(uint8[] memory to, uint8 i) private pure returns (uint8) {
        return i == DeployTypes.NONE ? i : to[i];
    }

    function _ilkAt(DeployTypes.Config memory c, bytes32 ilk) private pure returns (uint256) {
        for (uint256 i; i < c.ilks.length; ++i) {
            if (c.ilks[i].ilk == ilk) return i;
        }
        revert("house: no such type");
    }
}
