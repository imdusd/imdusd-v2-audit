// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {FixedLoans} from "../src/spokes/FixedLoans.sol";
import {ParametersBase} from "../src/ParametersBase.sol";
import {Parameters} from "../src/Parameters.sol";
import {LzChains} from "./LzPaths.sol";

/// @notice What a deployment is made of, as data. The script deploys exactly this and nothing else, and
/// the fork test checks the result against the same struct.
///
/// FEEDS are a list of nodes; a node may use earlier nodes by index (a ProductFeed of two, a RateFeed
/// over one), so a price like "wstETH = stEthPerToken x Chainlink ETH/USD" is two nodes
/// with no special case in the script.
library DeployTypes {
    uint8 internal constant NONE = type(uint8).max;

    /// `source` is an already-deployed IFeed. Stage 2 refuses one that does not PROVE a capped stale allowance
    /// (`MAX_ALLOWANCE_BPS() <= 20,000`: v1's feeds grow to 100x). No mainnet config uses this any more.
    uint8 internal constant EXISTING = 0;
    uint8 internal constant CHAINLINK = 1; // ChainlinkFeed(source, decimals, maxAge)
    uint8 internal constant PRODUCT = 2; // ProductFeed(feeds[a], feeds[b])
    uint8 internal constant RATE = 3; // RateFeed(source, selector, passOneE18, feeds[a], cap)
    // Feed kinds 4 (LIVE_POOL), 5-7 (SWARM_PRICE/SPOT/NHI) and 10 (PROVEN_POOL) left with the sIMD / IMD price stack, and 8-9
    // with the seat type (day 1: the core is Chainlink-priced only); the numbers are not reused.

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
        bytes32 poolId; // unused since the pool-price kinds left (kept: the record's node shape)
    }

    struct IlkSpec {
        bytes32 ilk;
        address token;
        uint8 median; // feed node index
        uint8 spot; // feed node index
        uint8 yieldRate; // feed node index (a RATE node) or NONE
        address pegAggregator;
        bool redeemable;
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
        /// Parameters.exoticMargin at genesis: exotic hub losses past the reserve that the core
        /// brake ignores. 0 = none (the brake reads every exotic loss past the reserve).
        uint256 exoticMargin;
    }

    /// @notice imdUSD's LayerZero path (src/bridge/ImdBridge.sol). Deployed by the script; becoming the token's bridge minter
    /// (SET_BRIDGE) and opening each path (peer + limits, ImdBridge.SET_PATH) are the Safe's timelocked acts afterwards.
    /// `endpoint` is also the token's `lzEndpoint` immutable, on every config, whether or not the bridge is `enabled`.
    struct BridgeSpec {
        bool enabled;
        address endpoint; // LayerZero EndpointV2 = LzChains.byId(chainId).endpoint (StageCore checks it on a real chain)
    }

    /// @notice One type the Backstop sleeve bids on.
    struct SleeveIlk {
        bytes32 ilk;
    }

    /// @notice The blue sleeve and its PricerOracle. Fungible types only.
    struct BackstopSpec {
        bool enabled;
        SleeveIlk[] ilks;
    }

    /// @notice The minter hub's constructor numbers (day 1). With no rows they mint nothing: every
    /// spoke arrives by the hub's own 48 h ADD_SPOKE. PLACEHOLDERS until the cap research: settings for governance.
    struct Hub {
        uint128 totalCap;
        uint128 exoticCap; // <= totalCap and <= exoticFloor (the reserve is empty at deploy)
        uint128 exoticFloor;
        uint32 reserveMultiple;
    }

    /// @notice One launch leg of the stable module. The curve, the band and the buffer rule take the
    /// spec's starting numbers (StageGenesis); these are the fields that differ per stable. Caps: settings for governance.
    struct StableLeg {
        address stable;
        address feed; // Chainlink USD aggregator
        uint32 maxAge; // its heartbeat + 1 h
        bytes4 freezeSelector; // the issuer's "is this account frozen" view (0 = none)
        uint128 cap;
        uint128 dailyCap;
        uint128 target;
        address vault; // ERC-4626 for the non-idle part (0 = all idle)
        uint16 yieldBps;
    }

    /// @notice What the Safe's launch files propose after the deploy. Every number here is a SETTING FOR
    /// GOVERNANCE; the values in the configs are PLACEHOLDERS so the files and rehearsals can run.
    struct LaunchSpec {
        /// File C1's gate: core lines are refused until the stable module's liquid reserve (Σ legs) holds at least this.
        uint256 seedMin;
        /// File C1: each core type's first line, in `ilks` order (genesis lines are 0).
        uint128[] lines;
        /// Hub rows (ADD_SPOKE): H1 the stable module, H2 the house, H3 the Morpho lender, H4 the Migrator.
        uint128 moduleCap;
        uint128 houseCap;
        uint16 houseReserveBps;
        uint128 lenderCap;
        uint16 lenderReserveBps;
        uint128 migratorCap;
        /// H2 carries FixedLoans' row beside the house's.
        uint128 fixedCap;
        uint16 fixedReserveBps;
    }

    /// @notice Fixed loans (stage 6, Ethereum only): the constructor's settings. collateral 0 = not deployed.
    struct FixedSpec {
        address collateral;
        uint128 lendPrice; // imdUSD per 1e18 underlying (a constructor argument, +25% a step never leaves 0)
        FixedLoans.Terms terms;
        FixedLoans.Limits limits;
    }

    struct Config {
        /// @dev The Safe's launch files: placeholders until governance decides.
        LaunchSpec launch;
        /// @dev Fixed loans: the launch config of Ethereum alone.
        FixedSpec fixedLoans;
        /// @dev The stable module's launch legs (empty: no module on this config; the toll then goes to the Treasury).
        StableLeg[] stableLegs;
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
        FeedNode[] feeds;
        IlkSpec[] ilks;
        // Optional modules.
        ChainSpec chain;
        BridgeSpec bridge;
        BackstopSpec backstop; // the standing bid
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
    address internal constant SUSDS = 0xa3931d71877C0E7a3148CB7Eb4463524FEc27fbD;
    address internal constant USDS = 0xdC035D45d973E3EC169d2276DDab16f1e407384F;
    address internal constant METAMORPHO_STEAKHOUSE_USDC = 0xBEEF01735c132Ada46AA9aA4c54623cAA92A64CB;
    address internal constant V1_IMDUSD = 0x61aAF8a992A3143e2B0C9cB0030b9fE702854a25;
    // Chainlink
    address internal constant CL_ETH_USD = 0x5f4eC3Df9cbd43714FE2740f5E3616155c5b8419;
    address internal constant CL_STETH_USD = 0xCfE54B5cD566aB89272946F602D76Ea879CAb4a8;
    address internal constant CL_BTC_USD = 0xF4030086522a5bEEa4988F8cA5B36dbC97BeE88c;
    address internal constant CL_WBTC_BTC = 0xfdFD9C85aD200c506Cf9e21F1FD8dd01932FBB23;
    address internal constant CL_CBBTC_USD = 0x2665701293fCbEB223D11A08D826563EDcCE423A;
    address internal constant CL_USDC_USD = 0x8fFfFfd4AfB6115b954Bd326cbe7B4BA576818f6;
    address internal constant CL_USDS_USD = 0xfF30586cD0F29eD462364C7e81375FC0C71219b1;
    address internal constant UNIV4_POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;

    address internal constant GOVERNANCE_SAFE = 0xbeFd108085613662356aa26A2466Ad3426DA9C32;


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
    /// @dev D4: wstETH's second leg, ETH/USD x stEthPerToken (the underlying's own feed, not stETH/USD).
    uint8 internal constant F_WSTETH_ETH = 11;

    function get() internal pure returns (DeployTypes.Config memory c) {
        c.governor = GOVERNANCE_SAFE;
        c.v1 = V1_IMDUSD;
        c.flashCap = 10_000_000e18;
        // The Migrator row's cap in the Safe's hub file (SafeBatch file 3). v1 supply: 56,631.59 on 2026-10-18, 110,900.44
        // on 2026-10-19. Later raises: the Safe, via the hub's 48h SET_CAP.
        c.migratorLine = 150_000e18;
        // Minter hub constructor numbers: PLACEHOLDERS. The exotic cap
        // sits inside the floor (no reserve yet) and covers the Migrator row above.
        c.hub = DeployTypes.Hub({totalCap: 300_000e18, exoticCap: 150_000e18, exoticFloor: 150_000e18, reserveMultiple: 3}); // PLACEHOLDER(eth: hub totalCap 300k / exoticCap 150k / exoticFloor 150k, constructor)
        // The toll hook at genesis: fee-only, no mint right and no buffer (kind 14 SET_BUFFER_TARGET is retired
        // in the core): the token's keeper slot is the minter hub, and the toll is swept to the stable module.
        c.poolManager = UNIV4_POOL_MANAGER;
        c.pegQuote = USDC;
        // USDC/USD: "USDC / USD", 8 decimals, 24h heartbeat (read 2026-10-28: 0.99971556, updated 7.8h before)
        c.pegQuoteFeed = CL_USDC_USD;
        c.pegQuoteFeedMaxAge = 1 days + 1 hours;
        // The stable module's launch legs (caps are PLACEHOLDERS, settings for governance). USDC idle,
        // frozen-account view `isBlacklisted`; USDS no freeze function. DAY 1 EVERY LEG IS IDLE (the structure pass,
        // pass S: no vault is placed at launch; the USDS leg's sUSDS vault at 75% was the earlier plan). A vault is listed
        // later by SET_YIELD (48 h) with an ERC4626Adapter deployed for the module; the vault path stays in the code.
        c.stableLegs = new DeployTypes.StableLeg[](2);
        c.stableLegs[0] = DeployTypes.StableLeg(
            USDC, CL_USDC_USD, 1 days + 1 hours, bytes4(keccak256("isBlacklisted(address)")), 100_000e18, 25_000e18, 25_000e18, address(0), 0
        ); // PLACEHOLDER(eth: USDC leg cap 100k / daily 25k / target 25k, StableModule constructor)
        c.stableLegs[1] =
            DeployTypes.StableLeg(USDS, CL_USDS_USD, 1 days + 1 hours, bytes4(0), 50_000e18, 12_500e18, 25_000e18, address(0), 0); // PLACEHOLDER(eth: USDS leg cap 50k / daily 12.5k / target 25k / idle only, StableModule constructor)
        c.savingsShare = 0.35e18; // 35%, governed 0-50%, 10 points per change

        c.feeds = new DeployTypes.FeedNode[](12);
        c.feeds[F_ETH] = _cl(CL_ETH_USD, 18, 1 hours + 10 minutes);
        c.feeds[F_STETH] = _cl(CL_STETH_USD, 18, 1 hours + 10 minutes);
        c.feeds[F_WSTETH] = _rate(WSTETH, bytes4(keccak256("stEthPerToken()")), false, F_STETH);
        c.feeds[F_CBBTC] = _cl(CL_CBBTC_USD, 8, 1 days + 1 hours);
        c.feeds[F_BTC] = _cl(CL_BTC_USD, 8, 1 hours + 10 minutes);
        c.feeds[F_WBTC_BTC] = _cl(CL_WBTC_BTC, 18, 1 days + 1 hours);
        c.feeds[F_WBTC] = _product(F_BTC, F_WBTC_BTC);
        // 24h heartbeat + 1h, as the peg quote: at exactly 1 day the USDC/USDS types read stale around every
        // heartbeat update (audit wave 1).
        c.feeds[F_USDS] = _cl(CL_USDS_USD, 18, 1 days + 1 hours);
        c.feeds[F_SUSDS] = _rate(SUSDS, CONVERT, true, F_USDS);
        c.feeds[F_USDC] = _cl(CL_USDC_USD, 6, 1 days + 1 hours);
        c.feeds[F_SUSDC] = _rate(METAMORPHO_STEAKHOUSE_USDC, CONVERT, true, F_USDC);
        // D4. Read on chain 2026-10-29: ETH/USD 8 dec $2,303.66; BTC/USD 8 dec $79,753.84 (both
        // ~1h heartbeat); wstETH.stEthPerToken() = 1.2474.
        c.feeds[F_WSTETH_ETH] = _rate(WSTETH, bytes4(keccak256("stEthPerToken()")), false, F_ETH);

        uint8 N = DeployTypes.NONE;
        c.ilks = new DeployTypes.IlkSpec[](6);
        c.ilks[0] = _ilk("ETH", WETH, F_ETH, F_ETH, N, address(0), _blue(_r(1.4e18, 0.1e18, 0.01e18, 0, 2_000_000e18)));
        c.ilks[1] = _ilk("WSTETH", WSTETH, F_WSTETH, F_WSTETH_ETH, F_WSTETH, address(0), _blue(_r(1.45e18, 0.1e18, 0.01e18, 0.1e18, 2_000_000e18)));
        c.ilks[2] = _ilk("CBBTC", CBBTC, F_CBBTC, F_BTC, N, address(0), _blue(_r(1.5e18, 0.12e18, 0.015e18, 0, 1_000_000e18)));
        c.ilks[3] = _ilk("WBTC", WBTC, F_WBTC, F_BTC, N, address(0), _blue(_r(1.5e18, 0.12e18, 0.015e18, 0, 1_000_000e18)));
        c.ilks[4] = _ilk("S-USDS", SUSDS, F_SUSDS, F_SUSDS, F_SUSDS, CL_USDS_USD, _stable(0.05e18, 0.1e18, 1_000_000e18));
        c.ilks[5] = _ilk("S-USDC-STEAKHOUSE", METAMORPHO_STEAKHOUSE_USDC, F_SUSDC, F_SUSDC, F_SUSDC, CL_USDC_USD, _stable(0.05e18, 0.1e18, 1_000_000e18));
        // Day 1: the sIMD type left the core (the IMD house keeps it).
        // Day 1: the raw USDC / USDT held types left the core (the stable module replaces them).

        c.backstop = backstopSpec();
        c.chain.chainId = 1; // no Pulse (Chainlink-priced mainnet needs none)
        // The token is always built with this chain's endpoint (ImdUSD.lzEndpoint); the bridge itself is EthConfig's.
        c.bridge = DeployTypes.BridgeSpec({enabled: false, endpoint: LzChains.ethereum().endpoint});
        // The full config is UNCAPPED (explicit; only the beta config is capped): its per-type lines are the limit.
        // A cap set at genesis can never be removed (Parameters), so a full launch that wants one decides it here.
        (c.chain.capped, c.chain.chainLine) = (false, 0);
        // The mainnet end of the Robinhood path is deployed separately (DeployMainnetBridge), not with this config.
    }

    /// @notice On mainnet: the blue sleeve bids on ETH, wstETH, cbBTC, WBTC and the two staked stables (six
    /// tokens of the sleeve's MAX_TOKENS 10: four slots stay free for later blue collateral).
    function backstopSpec() internal pure returns (DeployTypes.BackstopSpec memory b) {
        b.enabled = true;
        b.ilks = new DeployTypes.SleeveIlk[](6);
        b.ilks[0] = DeployTypes.SleeveIlk("ETH");
        b.ilks[1] = DeployTypes.SleeveIlk("WSTETH");
        b.ilks[2] = DeployTypes.SleeveIlk("CBBTC");
        b.ilks[3] = DeployTypes.SleeveIlk("WBTC");
        b.ilks[4] = DeployTypes.SleeveIlk("S-USDS");
        b.ilks[5] = DeployTypes.SleeveIlk("S-USDC-STEAKHOUSE");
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

    function _ilk(
        bytes32 ilk,
        address token,
        uint8 median,
        uint8 spot,
        uint8 yieldRate,
        address peg,
        ParametersBase.Risk memory risk
    ) private pure returns (DeployTypes.IlkSpec memory s) {
        s = DeployTypes.IlkSpec(ilk, token, median, spot, yieldRate, peg, true, risk);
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
            redeemDivisor: 4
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
        r.redeemFloor = 0.005e18; // at the stable module's top exit fee (0.5%), so a stable type is not redeemed while the module holds reserve
        r.redeemDivisor = 8;
    }
}

/// @notice The capped live beta: the full mainnet config with only these
/// changes, so every feed, address and risk value other than the ceilings is the confirmed full-launch one.
///   - debt ceilings: ETH/wstETH 50k each, cbBTC/WBTC 25k each, sUSDS/Steakhouse USDC 12.5k each,
///     175k in total (the PEG type's 25k, the held USDC/USDT 50k and sIMD's 50k left with the strip, not re-allotted;
///     the 300k chain cap is above it);
///   - migrator line 0 (`migratorClosed`): v1 -> v2 opens later, through the timelock;
///   - flash-mint cap 100k;
///   - chain-wide debt cap 300k at genesis (`chain.capped`; full: uncapped);
///   - redemption divisor 16 on ETH/wstETH/cbBTC/WBTC (full: 4);
/// Unchanged from the full config and already the beta values: keeper cap 0 at genesis (the script never sets it),
/// savings share 35%, no fee-note series (FeeNotes is deployed dormant: a series opens only through the timelock),
/// below-peg reserve empty at genesis (any USDC seed is a post-deploy governance act).
library BetaConfig {
    uint256 internal constant TOTAL_LINES = 300_000e18; // the chain line; the type lines sum to 175k
    uint64 internal constant BLUE_REDEEM_DIVISOR = 16;

    function get() internal pure returns (DeployTypes.Config memory c) {
        c = MainnetConfig.get();
        c.flashCap = 100_000e18;
        c.migratorClosed = true;
        // A chain-wide debt cap of 300k at genesis (Parameters.setGenesisChainLine; Ledger._checkLines counts
        // Σ debt + bad debt of every type on each borrow). The type lines sum to 175k.
        // Raising it is SET_CHAIN_LINE (48h); it can never be removed.
        (c.chain.capped, c.chain.chainLine) = (true, TOTAL_LINES);
        c.backstop = MainnetConfig.backstopSpec();
        _line(c, "ETH", 50_000e18);
        _line(c, "WSTETH", 50_000e18);
        _line(c, "CBBTC", 25_000e18);
        _line(c, "WBTC", 25_000e18);
        _line(c, "S-USDS", 12_500e18);
        _line(c, "S-USDC-STEAKHOUSE", 12_500e18);
        // The blue types' redemption base rate rises 4x slower in the beta (divisor 4 -> 16, the bound in
        // Parameters.MAX_REDEEM_DIVISOR): with small lines, one redemption is a large share of supply and would pin the
        // fee near its 5% cap. Stables stay 8. The full config keeps 4 (not decided for the full launch).
        _divisor(c, "ETH", BLUE_REDEEM_DIVISOR);
        _divisor(c, "WSTETH", BLUE_REDEEM_DIVISOR);
        _divisor(c, "CBBTC", BLUE_REDEEM_DIVISOR);
        _divisor(c, "WBTC", BLUE_REDEEM_DIVISOR);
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

/// @notice THE LAUNCH PEG RULE (no money for a stable-module seed): borrowed imdUSD (every core type's
/// debt + bad debt and every EXOTIC hub row's use: house, fixed loans, Morpho lender, Migrator; all chains) stays within RATIO_BPS /
/// 10,000 x the stable module's stables + BOOTSTRAP (peg-stress replay: with seed 0 the price never fell below ~$0.99; a 30% bank
/// run holds when module stables are >= 30% of supply). NO CONTRACT ENFORCES IT: the launch's borrowed caps total BOOTSTRAP over the
/// three chains (`borrowedCaps`, pinned by test/unit/LaunchConfigs.t.sol), the Safe raises a borrowed cap only within the rule
/// (the operator runbook (not public), 48 h timelock) and the keeper warns past it.
library LaunchPegRule {
    uint256 internal constant RATIO_BPS = 23_000; // 2.3 (decided)
    uint256 internal constant BOOTSTRAP = 50_000e18; // decided

    /// @notice The most borrowed imdUSD the rule allows with `moduleStables` in the stable modules (all chains).
    function maxBorrowed(uint256 moduleStables) internal pure returns (uint256) {
        return moduleStables * RATIO_BPS / 10_000 + BOOTSTRAP;
    }

    /// @notice What a launch config lets be borrowed: its first core lines (file C1) + its exotic hub rows (H2, H3, H4).
    function borrowedCaps(DeployTypes.Config memory c) internal pure returns (uint256 sum) {
        for (uint256 i; i < c.launch.lines.length; ++i) sum += c.launch.lines[i];
        sum += uint256(c.launch.houseCap) + c.launch.fixedCap + c.launch.migratorCap + c.launch.lenderCap;
    }
}

/// @notice ETHEREUM LAUNCH CONFIG (BetaConfig and MainnetConfig collapse into this for the launch; the two older
/// libraries stay for the one-run fork suites). The full mainnet config with: every core line 0 at genesis (file C1
/// raises them once the stable module is seeded), fixed loans (stage 6), the ImdBridge deployed (stage 7: not a minter, no path), the blue
/// redemption divisor of the beta (16; OPEN) and the launch files' numbers. Every cap below is a PLACEHOLDER.
library EthConfig {
    address internal constant SIMD = 0x9Efa934D9fAd4AE28c998a40195646b965a97247; // StakedIMD (renounced, not a proxy)
    /// @notice Ethereum's chain line (an internal review: a line at genesis). Without one Ethereum would be uncapped FOR
    /// GOOD (a chain line can only be set before the seal; SET_CHAIN_LINE moves an existing one, 48 h, <= 50M), and a
    /// compromised Safe's ADD_ILK of a type it controls would mint without a ceiling after 48 h. 300,000 = the beta's.
    uint256 internal constant CHAIN_LINE = 300_000e18; // PLACEHOLDER(eth: Ethereum chain line, 300,000 as the beta)

    function get() internal pure returns (DeployTypes.Config memory c) {
        DeployTypes.Config memory beta = BetaConfig.get();
        c = MainnetConfig.get();
        c.flashCap = beta.flashCap; // PLACEHOLDER(eth: flash mint cap, the beta's)
        c.migratorClosed = true;
        c.bridge.enabled = true;
        (c.chain.capped, c.chain.chainLine) = (true, CHAIN_LINE); // set at genesis (stage 3); raisable by SET_CHAIN_LINE
        // The margin rule (an internal review): sized against the exotic hub rows IN FORCE, not the 150k exotic cap (15k
        // would forgive the loss of the whole launch exotic book): 10% of house 5,000 + fixed loans 3,000 + Migrator 2,000 = 10,000.
        c.chain.exoticMargin = 1_000e18; // PLACEHOLDER(eth: exotic margin 1k = 10% of the 10k exotic rows in force, Parameters genesis)
        c.launch.lines = new uint128[](c.ilks.length);
        for (uint256 i; i < c.ilks.length; ++i) {
            c.launch.lines[i] = _launchLine(c.ilks[i].ilk); // C1's first lines: the launch split (below)
            c.ilks[i].risk.redeemDivisor = beta.ilks[i].risk.redeemDivisor;
            c.ilks[i].risk.line = 0; // nothing borrowable at genesis
        }
        // PLACEHOLDERS: 30k seed minimum (a replay of one v1-size depeg; 25k -> 30k so the
        // bridge's within-delay sum into Ethereum, 2 x 15,000, stays under it); hub rows inside the hub's numbers
        // (total 300k, exotic 150k): module = Σ its leg caps (150k, not exotic), house 50k, Migrator 25k (small, O4).
        c.launch.seedMin = 0; // seed 0: everything opens at launch. PLACEHOLDER(eth: stable module seed minimum, files C1/H2)
        c.launch.moduleCap = 150_000e18; // PLACEHOLDER(eth: module hub row 150k, file H1)
        // THE LAUNCH PEG RULE: the borrowed caps of all three chains total LaunchPegRule.BOOTSTRAP (50,000): Ethereum 36,000 =
        // core lines 26,000 + house 5,000 + fixed loans 3,000 + Migrator 2,000; 4663 9,000; Base 5,000. The split is a PLACEHOLDER.
        (c.launch.houseCap, c.launch.houseReserveBps) = (5_000e18, 2_000); // PLACEHOLDER(eth: house hub row 5k, the launch split / reserve 20%, file H2)
        c.launch.migratorCap = 2_000e18; // PLACEHOLDER(eth: Migrator hub row 2k, the launch split, file H4)
        // Fixed loans (the starting set; SETTINGS FOR GOVERNANCE): cap 3,000 (the launch split; was 10,000), half the fee to the hub's reserve;
        // $0.70 per IMD (0.4 x the 30-day low of 2026-11-21: the Safe lowers it to the day's figure in file FL before it
        // affirms, so a stale number here only means "lower"); 14 days, 24 h grace, 1.0% up front, 3 extensions; sale from
        // 8x halving every 6 h to 0.5x, 72 h; 1,000 a day, 3,000 per affirm, 50 the least, affirm every 7 days.
        (c.launch.fixedCap, c.launch.fixedReserveBps) = (3_000e18, 5_000); // PLACEHOLDER(eth: fixed loans hub row 3k, the launch split / reserve 50%, file H2)
        // PLACEHOLDER(eth: fixed loans starting numbers below: lend price in the constructor, terms, limits)
        c.fixedLoans = DeployTypes.FixedSpec({
            collateral: SIMD,
            lendPrice: 0.7e18,
            terms: FixedLoans.Terms({
                term: 14 days,
                grace: 24 hours,
                feeBps: 100,
                maxExtensions: 3,
                startMultipleBps: 80_000,
                halfLife: 6 hours,
                saleLength: 72 hours,
                floorBps: 5_000
            }),
            limits: FixedLoans.Limits({dailyLimit: 1_000e18, surgeLimit: 3_000e18, minDebt: 50e18, affirmEvery: 7 days})
        });
    }

    /// @dev C1's first core lines on Ethereum (the launch split: 26,000 of the 50,000 bootstrap; was the beta's 175,000).
    function _launchLine(bytes32 ilk) private pure returns (uint128) {
        if (ilk == "ETH") return 8_000e18; // PLACEHOLDER(eth: ETH first line 8k, the launch split, file C1)
        if (ilk == "WSTETH") return 8_000e18; // PLACEHOLDER(eth: WSTETH first line 8k, the launch split, file C1)
        if (ilk == "CBBTC") return 3_000e18; // PLACEHOLDER(eth: CBBTC first line 3k, the launch split, file C1)
        if (ilk == "WBTC") return 3_000e18; // PLACEHOLDER(eth: WBTC first line 3k, the launch split, file C1)
        if (ilk == "S-USDS") return 2_000e18; // PLACEHOLDER(eth: S-USDS first line 2k, the launch split, file C1)
        if (ilk == "S-USDC-STEAKHOUSE") return 2_000e18; // PLACEHOLDER(eth: S-USDC-STEAKHOUSE first line 2k, the launch split, file C1)
        revert("EthConfig: no first line for a type");
    }
}

/// @notice Robinhood Chain (chainId 4663; its LayerZero description and its path to Ethereum: script/LzPaths.sol): the 3a core. Every address was read on chain
/// on 2026-10-21 (block 94,795,954 on two RPCs). Types: ETH, S-USDG (USDG staked on deposit into Steakhouse
/// USDG). Day 1: the IMD type left the core (no 4663 IMD market on day 1).
/// The imdUSD/USDG peg pool + PegHook and FeeNotes for USDG (dormant). No earn vaults
/// or DEX; no v1 to migrate. Ceilings are PROPOSED values, subject to governance sign-off.
library RobinhoodConfig {
    uint256 internal constant CHAIN_ID = 4663;

    // tokens (docs.robinhood.com/chain/contracts + chain)
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168; // Paxos, 6 decimals, can freeze
    address internal constant STEAKHOUSE_USDG = 0xBeEff033F34C046626B8D0A041844C5d1A5409dd; // Morpho VaultV2, 18-dec shares
    address internal constant SPARK_SAVINGS_USDG = 0xde770c84FE66E063336b31737cFE9790f18c4087; // backup only, not registered
    address internal constant IMD = 0x5F7Bb59365ce557C26dbcAa4EE9d39A4b95B7127; // IMD OFT (peer of mainnet 0xd34a…63b7)
    // Chainlink (reference-data-directory feeds-robinhood-mainnet.json): 8 decimals, 24h heartbeat, 0.5% deviation
    address internal constant CL_ETH_USD = 0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9;
    address internal constant CL_USDG_USD = 0x61B7e5650328764B076A108EFF5fa7282a1B9aD2;
    /// @notice Uniswap v4 PoolManager on 4663 (sdk-core ROBINHOOD_ADDRESSES; 24,010 bytes of code, owner 0x2BAD…46CD, read
    /// 2026-10-24). The peg pool imdUSD/USDG lives here with the PegHook (fee 0.01%, tick spacing 1, opened at $1).
    address internal constant UNIV4_POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    /// @notice The plane on 4663 (Identity-md/protocol @ 57d056d3, DEPLOY.md + packages/contracts/deployments/robinhood.json):
    /// Intake v2 and IntakeDelivery. Not used by any contract here: an attestation for a 4663 feed is bought with
    /// `consumer = {chainId: 4663, verifyingContract: feed}` (apps/control-plane/src/intake/orders.ts), paid on mainnet or here.
    address internal constant PLANE_INTAKE = 0xa43e6F75ee006411F79Ac1C84120606C2330DE82;
    address internal constant PLANE_INTAKE_DELIVERY = 0xCE0E6a670AA75E161d02aca3C7F00B94cA428CCb;

    /// @notice The governance Safe on 4663: THE MAINNET SAFE'S ADDRESS, created on 4663 by the same factory, singleton,
    /// initializer and salt (script/launch/SafeEverywhere.s.sol, 1207-LAUNCH: same owners and threshold, 2 of 3). It has NO CODE on
    /// 4663 until its two transactions are sent; every launch path (launch.sh, DeployRobinhood) refuses a governor
    /// with no code, so nothing deploys against it before then, and an EOA can never be the governor.
    address internal constant GOVERNANCE_SAFE = 0xbeFd108085613662356aa26A2466Ad3426DA9C32;

    bytes4 internal constant CONVERT = bytes4(keccak256("convertToAssets(uint256)"));
    uint256 internal constant CAP = uint256(0.001e18) / 1 days; // share-rate growth cap, 0.1%/day
    uint256 internal constant CL_MAX_AGE = 1 days + 1 hours; // the 4663 feeds' heartbeat is 24h (mainnet ETH/USD: 1h)

    // ---- chain-risk caps, PROPOSED
    /// @notice 10% of Ethereum debt, as an absolute number. v2 Ethereum is not live, so 10% of the beta's 300k of
    /// lines (BetaConfig.TOTAL_LINES) was 30,000; RAISED to 50,000 so the bridge's weekend instant forgery
    /// (instant cap 10,000 x 4 = 40,000, test/unit/LzAggregate.t.sol) stays under it. The Safe moves it with Ethereum's debt
    /// through SET_CHAIN_LINE (48h, <= 50M).
    uint256 internal constant CHAIN_LINE = 50_000e18; // PLACEHOLDER(robinhood: 4663 chain line 50k, set at genesis)
    // feed node indices
    uint8 internal constant F_ETH = 0;
    uint8 internal constant F_USDG = 1;
    uint8 internal constant F_SUSDG = 2;

    function get() internal pure returns (DeployTypes.Config memory c) {
        c.governor = GOVERNANCE_SAFE;
        c.v1 = address(0); // no imdUSD v1 on 4663: the migrator is deployed with no hub row and stays inert
        c.migratorClosed = true;
        // Minter hub constructor numbers on 4663: PLACEHOLDERS (settings for governance).
        c.hub = DeployTypes.Hub({totalCap: 30_000e18, exoticCap: 30_000e18, exoticFloor: 30_000e18, reserveMultiple: 3});
        c.flashCap = 100_000e18; // PLACEHOLDER(robinhood: flash mint cap 100k)
        c.savingsShare = 0.35e18;
        // the peg hook on imdUSD/USDG (keeper cap 0 and reserve empty at genesis, as on mainnet) + FeeNotes sold for USDG
        c.poolManager = UNIV4_POOL_MANAGER;
        c.pegQuote = USDG;
        // USDG/USD: "USDG / USD", 8 decimals, 24h heartbeat (read on 4663 2026-10-28: 0.99995, updated 10.8h before)
        c.pegQuoteFeed = CL_USDG_USD;
        c.pegQuoteFeedMaxAge = CL_MAX_AGE;
        // The stable module on 4663: one leg, USDG, idle (the cap is a PLACEHOLDER).
        c.stableLegs = new DeployTypes.StableLeg[](1);
        c.stableLegs[0] = DeployTypes.StableLeg(
            USDG, CL_USDG_USD, uint32(CL_MAX_AGE), bytes4(keccak256("isFrozen(address)")), 50_000e18, 12_500e18, 25_000e18, address(0), 0
        ); // PLACEHOLDER(robinhood: USDG leg cap 50k / daily 12.5k / target 25k, StableModule constructor)

        c.feeds = new DeployTypes.FeedNode[](3);
        c.feeds[F_ETH] = _cl(CL_ETH_USD, 18);
        c.feeds[F_USDG] = _cl(CL_USDG_USD, 6);
        c.feeds[F_SUSDG] = _node(DeployTypes.RATE, STEAKHOUSE_USDG, 0, F_USDG, 0);
        c.feeds[F_SUSDG].selector = CONVERT;
        c.feeds[F_SUSDG].passOneE18 = true;
        c.feeds[F_SUSDG].cap = CAP;

        uint8 N = DeployTypes.NONE;
        c.ilks = new DeployTypes.IlkSpec[](2);
        c.ilks[0] = DeployTypes.IlkSpec("ETH", WETH, F_ETH, F_ETH, N, address(0), true, _r(1.4e18, 0.1e18, 0.01e18, 0, 20_000e18));
        ParametersBase.Risk memory sr = _r(1.08e18, 0.05e18, 0.005e18, 0.1e18, 20_000e18); // stable type; line <= 5% of TVL
        sr.pegFloor = 0.98e18;
        sr.redeemFloor = 0.005e18; // (as `_stable` on Ethereum)
        sr.redeemDivisor = 8;
        c.ilks[1] = DeployTypes.IlkSpec("S-USDG", STEAKHOUSE_USDG, F_SUSDG, F_SUSDG, F_SUSDG, CL_USDG_USD, true, sr);

        c.chain = DeployTypes.ChainSpec({
            chainId: CHAIN_ID, pulse: true, pulseGap: 15 minutes, pulseGrace: 1 hours, capped: true, chainLine: CHAIN_LINE, exoticMargin: 0
        });
        c.bridge = DeployTypes.BridgeSpec({enabled: true, endpoint: LzChains.robinhood().endpoint});
        // the blue sleeve bids on ETH and S-USDG.
        c.backstop.enabled = true;
        c.backstop.ilks = new DeployTypes.SleeveIlk[](2);
        c.backstop.ilks[0] = DeployTypes.SleeveIlk("ETH");
        c.backstop.ilks[1] = DeployTypes.SleeveIlk("S-USDG");
    }

    // ---- stock tokens. Tokens: Robinhood's asset registry (api.robinhood.com/rhj/assets, the source
    // docs.robinhood.com/chain/contracts renders), checked on chain; feeds: Chainlink's feeds-robinhood-mainnet.json. Both
    // 2026-10-22, block ~95.33M. Allowlist = feed AND >= $500k of USDG/WETH bid depth within -5%.
    address internal constant SPY = 0x117cc2133c37B721F49dE2A7a74833232B3B4C0C;
    address internal constant CL_SPY = 0x319724394D3A0e3669269846abE664Cd621f9f6A;
    address internal constant SGOV = 0x92FD66527192E3e61d4DDd13322Aa222DE86F9B5;
    address internal constant CL_SGOV = 0xa0DF4ee0fFf975306345875E3548Fcc519577A11;
    address internal constant USO = 0xa30FA36Db767ad9eD3f7a60fC79526fB4d56D344;
    address internal constant CL_USO = 0x75a9c76Ef439e2C7c2E5a34Ab105EcFe3766431c;
    address internal constant NVDA = 0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC;
    address internal constant CL_NVDA = 0x379EC4f7C378F34a1B47E4F3cbeBCbAC3E8E9F15;
    address internal constant CRCL = 0xdF0992E440dD0be65BD8439b609d6D4366bf1CB5;
    address internal constant CL_CRCL = 0x6652eDf64bA3731C4F2D3ce821A0Fb1f1f6b482a;
    address internal constant MSTR = 0xec262a75e413fAfD0dF80480274532C79D42da09;
    address internal constant CL_MSTR = 0x396118bdFB181e6240E74D243F266B061c0edc3D;
    address internal constant SPCX = 0x4a0E65A3EcceC6dBe60AE065F2e7bb85Fae35eEa;
    address internal constant CL_SPCX = 0xB265810950ba6c5C0Ff821c9963014a56fD8Bffb;
    address internal constant TSLA = 0x322F0929c4625eD5bAd873c95208D54E1c003b2d;
    address internal constant CL_TSLA = 0x4A1166a659A55625345e9515b32adECea5547C38;
    /// @dev AAPL: an exception to the $500k rule: $475k at -5% on 10-22, $433k on 10-24 (block 96,620,003). Same beacon/registry as the others (read 10-24).
    address internal constant AAPL = 0xaF3D76f1834A1d425780943C99Ea8A608f8a93f9;
    address internal constant CL_AAPL = 0x6B22A786bAa607d76728168703a39Ea9C99f2cD0;
    /// @notice The stock-token registry (AccessControlledRegistry + beacon): global pause, blocklist (`isBlocked`).
    address internal constant STOCK_REGISTRY = 0xe10b6f6B275de231345c20D14Ab812db62151b00;

    /// @notice NYSE closures and 13:00 closes from 2026-10-22 to the end of 2028, as UTC day numbers, from nyse.com/markets/
    /// hours-calendars (read 2026-10-22). The Safe extends the calendar each year (MarketCalendar2.SET_DAYS, 48h).
    function nyse2026to2028() internal pure returns (uint32[] memory closed, uint32[] memory early) {
        uint32[21] memory c = [
            uint32(20783), 20812, 20819, 20836, 20864, 20903, 20969, 20987, 21004, 21067, 21147, 21176, 21200, 21235, 21288,
            21333, 21354, 21369, 21431, 21511, 21543
        ];
        uint32[5] memory e = [uint32(20784), 20811, 21148, 21368, 21512];
        closed = new uint32[](21);
        early = new uint32[](5);
        for (uint256 i; i < 21; ++i) closed[i] = c[i];
        for (uint256 i; i < 5; ++i) early[i] = e[i];
    }


    /// @notice THE 4663 LAUNCH CONFIG: `get()` with every core line 0 at genesis (file C1 raises them after the
    /// USDG seed), the hub numbers sized for the module row + the Morpho lender row, and the launch files' numbers.
    /// PLACEHOLDERS throughout: hub total 100k (module 50k + lender row, 5k at launch: the launch split), exotic 30k (= the stock
    /// caps' top of range).
    function launch() internal pure returns (DeployTypes.Config memory c) {
        c = get();
        c.hub = DeployTypes.Hub({totalCap: 100_000e18, exoticCap: 30_000e18, exoticFloor: 30_000e18, reserveMultiple: 3}); // PLACEHOLDER(robinhood: hub totalCap 100k / exoticCap 30k / exoticFloor 30k, constructor)
        // 3k = 10% of the 30k exotic CAP, but 60% of the 5k lender row in force; 10% of the row would be 500. The margin
        // rule resized Ethereum only: left as it was, for the caps round.
        c.chain.exoticMargin = 3_000e18; // PLACEHOLDER(robinhood: exotic margin 3k = 60% of the 5k lender row in force; 10% would be 500, Parameters genesis)
        // THE LAUNCH PEG RULE: 4663's share of the 50,000 borrowed bootstrap is 9,000 = lines 4,000 + lender row 5,000.
        c.launch.lines = new uint128[](c.ilks.length);
        for (uint256 i; i < c.ilks.length; ++i) {
            c.launch.lines[i] = _launchLine(c.ilks[i].ilk);
            c.ilks[i].risk.line = 0;
        }
        c.launch.seedMin = 0; // seed 0. PLACEHOLDER(robinhood: seed minimum)
        c.launch.moduleCap = 50_000e18; // PLACEHOLDER(robinhood: module hub row 50k, file H1)
        (c.launch.lenderCap, c.launch.lenderReserveBps) = (5_000e18, 2_000); // 2,000 (the lender applies 50% itself). PLACEHOLDER(robinhood: lender hub row 5k, the launch split, was 30k, file H3)
    }

    /// @dev C1's first core lines on 4663 (the launch split; were get()'s 20,000 each).
    function _launchLine(bytes32 ilk) private pure returns (uint128) {
        if (ilk == "ETH") return 2_000e18; // PLACEHOLDER(robinhood: ETH first line 2k, the launch split, file C1)
        if (ilk == "S-USDG") return 2_000e18; // PLACEHOLDER(robinhood: S-USDG first line 2k, the launch split, file C1)
        revert("RobinhoodConfig: no first line for a type");
    }

    function _cl(address agg, uint8 dec) private pure returns (DeployTypes.FeedNode memory n) {
        n.kind = DeployTypes.CHAINLINK;
        n.source = agg;
        n.decimals = dec;
        n.maxAge = CL_MAX_AGE;
    }

    function _node(uint8 kind, address src, uint256 maxAge, uint8 a, uint256 cap)
        private
        pure
        returns (DeployTypes.FeedNode memory n)
    {
        n.kind = kind;
        n.source = src;
        n.maxAge = maxAge;
        n.a = a;
        n.cap = cap;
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
            redeemDivisor: 4
        });
    }
}

/// @notice BASE (chainId 8453: a day-1 chain). Token, blue-chip core (ETH, cbBTC, wstETH), hub, USDC stable module,
/// toll pool, savings, blue sleeve, Pulse, bridge, and a blue-chip MorphoLender with no market and no hub row. No house,
/// Migrator, stocks or fixed loans. Every address and heartbeat was read 2026-11-25 on two RPCs and in
/// Chainlink's / LayerZero's directories. Ratios are mainnet's; lines, chain line and caps are PLACEHOLDERS for governance.
library BaseConfig {
    uint256 internal constant CHAIN_ID = 8453;

    // tokens
    address internal constant WETH = 0x4200000000000000000000000000000000000006;
    address internal constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf; // 8 decimals
    address internal constant WSTETH = 0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452; // Lido's bridged token: no rate on this chain
    address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    // Chainlink. ETH/USD and BTC/USD are the PRIMARY proxies. The long-known 0x71041ddd…Bb70 (ETH/USD) and 0x64c91199…848F
    // (BTC/USD) became the SVR SECONDARY proxies of the same aggregators (Chainlink directory, "Shared SVR"): an update can be held
    // back for a backrun auction, so they read behind the primary 12 to 15% of the time, by up to 1,201 s and 48 bps (600
    // samples over ~23 h, 2026-11-25).
    address internal constant CL_ETH_USD = 0x50015f8b17fb2C290Dde41fDc246ed0dcEE93a8b;
    address internal constant CL_BTC_USD = 0xC01502b887D09B0f329981764268fC32a94cB453;
    address internal constant CL_CBBTC_USD = 0x07DA0E54543a844a80ABE69c8A12F22B3aA59f9D;
    address internal constant CL_USDC_USD = 0x7e860098F58bBFC8648a4311b374B1D669a2bc6B;
    address internal constant CL_WSTETH_ETH = 0x43a5C292A453A3bF3606fa856197f09D7B74251a; // the MARKET price of wstETH in ETH, 18 dec
    address internal constant CL_WSTETH_RATE = 0xB88BAc61a4Ca37C43a3725912B1f472c9A5bc061; // stETH per wstETH, 18 dec
    address internal constant UNIV4_POOL_MANAGER = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    address internal constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address internal constant IRM = 0x46415998764C29aB2a25CbeA6254146D50D22687; // AdaptiveCurveIRM (enabled, MORPHO() = the above)
    /// @dev The lender's allocator at deploy: 0 = the Safe alone (as on 4663; SET_ALLOCATOR later, 48 h).
    address internal constant LENDER_ALLOCATOR = address(0);

    uint256 internal constant CAP = uint256(0.001e18) / 1 days; // share-rate growth cap, 0.1%/day
    /// @dev ETH/USD, BTC/USD, cbBTC/USD: heartbeat 20 min (largest gap in the last 800 rounds of each: 1,230 s; a degraded
    /// sequencer was seen to land an answer up to 435 s late). 30 min.
    uint256 internal constant MAX_AGE_FAST = 30 minutes;
    /// @dev The 24 h feeds (largest gap seen 86,490 s).
    uint256 internal constant MAX_AGE_DAY = 1 days + 1 hours;
    /// @dev 4663's number.
    uint256 internal constant CHAIN_LINE = 50_000e18; // PLACEHOLDER(base: Base chain line 50k, set at genesis)

    // feed node indices
    uint8 internal constant F_ETH = 0;
    uint8 internal constant F_CBBTC = 1;
    uint8 internal constant F_BTC = 2;
    uint8 internal constant F_WSTETH_ETH = 3;
    uint8 internal constant F_WSTETH = 4;
    uint8 internal constant F_WSTETH_RATE = 5;

    function get() internal pure returns (DeployTypes.Config memory c) {
        c.governor = MainnetConfig.GOVERNANCE_SAFE; // the same Safe address, created on Base by script/launch/SafeEverywhere.s.sol
        c.migratorClosed = true; // no v1 here: no Migrator (v1 = 0)
        // No exotic spoke on Base on day 1, so the exotic cap is 0; the total covers the module's row. PLACEHOLDERS.
        c.hub = DeployTypes.Hub({totalCap: 50_000e18, exoticCap: 0, exoticFloor: 0, reserveMultiple: 3}); // PLACEHOLDER(base: hub totalCap 50k, constructor)
        c.flashCap = 100_000e18; // PLACEHOLDER(base: flash mint cap 100k)
        c.savingsShare = 0.35e18;
        c.poolManager = UNIV4_POOL_MANAGER;
        c.pegQuote = USDC;
        c.pegQuoteFeed = CL_USDC_USD;
        c.pegQuoteFeedMaxAge = MAX_AGE_DAY;
        // One USDC leg, idle reserves (caps PLACEHOLDERS, 4663's numbers).
        c.stableLegs = new DeployTypes.StableLeg[](1);
        c.stableLegs[0] = DeployTypes.StableLeg(
            USDC, CL_USDC_USD, uint32(MAX_AGE_DAY), bytes4(keccak256("isBlacklisted(address)")), 50_000e18, 12_500e18, 25_000e18, address(0), 0
        ); // PLACEHOLDER(base: USDC leg cap 50k / daily 12.5k / target 25k, StableModule constructor)

        c.feeds = new DeployTypes.FeedNode[](6);
        c.feeds[F_ETH] = _cl(CL_ETH_USD, 18, MAX_AGE_FAST);
        c.feeds[F_CBBTC] = _cl(CL_CBBTC_USD, 8, MAX_AGE_FAST);
        c.feeds[F_BTC] = _cl(CL_BTC_USD, 8, MAX_AGE_FAST);
        // wstETH. Base's token has no exchange rate, only two Chainlink feeds: the market price of wstETH in ETH, and the rate.
        // Median = market x ETH/USD (both legs' staleness). Spot = RateFeed over the Chainlink rate (growth-capped, a fall in
        // full) x ETH/USD; it is also the yield rate. PROPERTY (test/unit/BaseWsteth.t.sol): no answer of the rate feed
        // (any value, any age, none at all) can raise what wstETH borrows above the capped rate x ETH/USD, nor liquidate
        // a position the market leg holds more than `skew` away; a market above the capped rate by any amount borrows
        // nothing extra; a dead or wrong rate only closes borrowing (liquidation goes on at the market leg).
        c.feeds[F_WSTETH_ETH] = _cl(CL_WSTETH_ETH, 18, MAX_AGE_DAY);
        c.feeds[F_WSTETH].kind = DeployTypes.PRODUCT;
        (c.feeds[F_WSTETH].a, c.feeds[F_WSTETH].b) = (F_WSTETH_ETH, F_ETH);
        c.feeds[F_WSTETH_RATE].kind = DeployTypes.RATE;
        c.feeds[F_WSTETH_RATE].source = CL_WSTETH_RATE;
        c.feeds[F_WSTETH_RATE].selector = bytes4(keccak256("latestAnswer()"));
        c.feeds[F_WSTETH_RATE].cap = CAP;
        c.feeds[F_WSTETH_RATE].a = F_ETH;

        // Ratios, penalties, rate floors, yield fee and divisors: the Ethereum launch config's for the same types (EthConfig).
        DeployTypes.Config memory m = EthConfig.get();
        uint8 N = DeployTypes.NONE;
        c.ilks = new DeployTypes.IlkSpec[](3);
        c.ilks[0] = DeployTypes.IlkSpec("ETH", WETH, F_ETH, F_ETH, N, address(0), true, _risk(m, "ETH", 20_000e18));
        c.ilks[1] = DeployTypes.IlkSpec("WSTETH", WSTETH, F_WSTETH, F_WSTETH_RATE, F_WSTETH_RATE, address(0), true, _risk(m, "WSTETH", 10_000e18));
        c.ilks[2] = DeployTypes.IlkSpec("CBBTC", CBBTC, F_CBBTC, F_BTC, N, address(0), true, _risk(m, "CBBTC", 10_000e18));

        // Pulse: 4663's numbers (they fit Base's measured halts: test/unit/BasePulse.t.sol).
        c.chain = DeployTypes.ChainSpec({
            chainId: CHAIN_ID, pulse: true, pulseGap: 15 minutes, pulseGrace: 1 hours, capped: true, chainLine: CHAIN_LINE, exoticMargin: 0
        });
        c.bridge = DeployTypes.BridgeSpec({enabled: true, endpoint: LzChains.base().endpoint});
        c.backstop.enabled = true;
        c.backstop.ilks = new DeployTypes.SleeveIlk[](3);
        c.backstop.ilks[0] = DeployTypes.SleeveIlk("ETH");
        c.backstop.ilks[1] = DeployTypes.SleeveIlk("WSTETH");
        c.backstop.ilks[2] = DeployTypes.SleeveIlk("CBBTC");
    }

    /// @notice THE BASE LAUNCH CONFIG: `get()` with every core line 0 at genesis and the launch files' numbers.
    function launch() internal pure returns (DeployTypes.Config memory c) {
        c = get();
        // THE LAUNCH PEG RULE: Base's share of the 50,000 borrowed bootstrap is 5,000, all core lines (no exotic row on day 1).
        c.launch.lines = new uint128[](c.ilks.length);
        for (uint256 i; i < c.ilks.length; ++i) {
            c.launch.lines[i] = _launchLine(c.ilks[i].ilk);
            c.ilks[i].risk.line = 0;
        }
        c.launch.seedMin = 0; // seed 0. PLACEHOLDER(base: seed minimum)
        c.launch.moduleCap = 50_000e18; // PLACEHOLDER(base: module hub row 50k, file H1)
        // lenderCap stays 0: the blue-chip lender gets no hub row on day 1 (file H3 is refused).
    }

    /// @dev C1's first core lines on Base (the launch split; were get()'s 20,000 / 10,000 / 10,000).
    function _launchLine(bytes32 ilk) private pure returns (uint128) {
        if (ilk == "ETH") return 2_000e18; // PLACEHOLDER(base: ETH first line 2k, the launch split, file C1)
        if (ilk == "WSTETH") return 1_500e18; // PLACEHOLDER(base: WSTETH first line 1.5k, the launch split, file C1)
        if (ilk == "CBBTC") return 1_500e18; // PLACEHOLDER(base: CBBTC first line 1.5k, the launch split, file C1)
        revert("BaseConfig: no first line for a type");
    }

    function _risk(DeployTypes.Config memory m, bytes32 ilk, uint128 line) private pure returns (ParametersBase.Risk memory r) {
        for (uint256 i; i < m.ilks.length; ++i) {
            if (m.ilks[i].ilk == ilk) {
                r = m.ilks[i].risk;
                r.line = line; // PLACEHOLDER(base: the type lines of get, set 0 by launch; file C1 takes BaseConfig._launchLine)
                return r;
            }
        }
        revert("BaseConfig: type not on Ethereum");
    }

    function _cl(address agg, uint8 dec, uint256 maxAge) private pure returns (DeployTypes.FeedNode memory n) {
        n.kind = DeployTypes.CHAINLINK;
        n.source = agg;
        n.decimals = dec;
        n.maxAge = maxAge;
    }
}

/// @notice Robinhood Chain stage 6: MarketCalendar2 (seeded 2026-2028), one StockOracle per ticker, the
/// MorphoLender (hub spoke), the StockMarketSeeder and the StockLiquidator. Oracle constants are design S's
/// (the design report). LLTV and caps per ticker are GOVERNANCE'S: the values below
/// are the researched CANDIDATES and placeholder caps, used only by the Safe's ML files and the rehearsals. A market's
/// LLTV is immutable once created: decide it before file ML / the market's creation.
library StocksConfig {
    address internal constant MORPHO = 0x9D53d5E3bd5E8d4Cbfa6DB1ca238AEA02E651010; // Morpho Blue on 4663
    address internal constant IRM = 0x2BD3d5965B26B51814AC95127B2b80dD6CcC0fa1; // AdaptiveCurveIRM
    uint256 internal constant SMALL_STEP = 0.01e18;
    uint256 internal constant MAX_ANSWER = 1e13;
    /// @dev OPEN: the lender's allocator at deploy. 0 = the Safe alone supplies (SET_ALLOCATOR later, 48 h).
    address internal constant ALLOCATOR = address(0); // PLACEHOLDER(robinhood: lender allocator at deploy, 0 = the Safe)
    /// @dev The StockLiquidator's operator is IMMUTABLE (the operator rule): the stocks keeper's LIQUIDATION KEY (the key the
    /// keeper sends `StockLiquidator.liquidate` from), not the Safe, so our backstop never waits on a 2-of-3 signing. It gates
    /// only the protocol's float: Morpho Blue's own `liquidate` stays permissionless on every stock market, and
    /// `lender.settle` is anyone's. Until the key exists this is an address nobody holds (no liquidation from the float
    /// could run), and the marker makes launch.sh refuse a real-chain launch.
    address internal constant OPERATOR = address(uint160(uint256(keccak256("imdusd.placeholder.robinhood.stocks-keeper-liquidation-key")))); // PLACEHOLDER(robinhood: StockLiquidator operator = the stocks keeper's liquidation key, IMMUTABLE)
    /// @dev The seeder's dead supply and dead borrow per market (the collateral, 10 imdUSD of stock).
    uint256 internal constant DEAD_SUPPLY = 1e18;
    uint256 internal constant DEAD_BORROW = 1e18;

    struct Ticker {
        bytes32 name;
        address token;
        address feed;
        bool sessionRounds; // both rounds printed in this regular session (feeds that print often in session: CRCL, MSTR)
        uint256 jump; // bps: the largest move between the last two rounds that prices (design S)
        uint256 lltv; // OPEN: the researched candidate
        uint128 cap; // OPEN: placeholder
        /// @dev StockOracle.MIN_ANSWER (feed units, 8 decimals), immutable: below it the market is unpriced as a dead feed
        /// (F7; the answer floor). A tenth of the level at deploy; the recorded 2026-06..11 answers never come near it
        /// (lowest honest answer / MIN_ANSWER >= 7.8x on every ticker, USO the closest: StockOracleReplay asserts it).
        uint256 minAnswer;
    }

    function tickers() internal pure returns (Ticker[] memory t) {
        // PLACEHOLDER(robinhood: per-ticker LLTV and cap below, files ML; a market's LLTV is immutable)
        // PLACEHOLDER(robinhood: per-ticker SESSION_ROUNDS and JUMP, immutable in each StockOracle; design S)
        // Design S (the design report): regular session only; the price is
        // min(latest, previous round), unpriced when they differ by more than JUMP. SESSION_ROUNDS on where the feed prints
        // often in session (CRCL, MSTR: ~2.5-3 min to two in-session rounds); off elsewhere (SPY priced only 19.9% of the
        // session with it on, SGOV 0%). JUMP 5%, SGOV 2%. The config rule (StocksConfigRules.t.sol):
        // LLTV x (1 + JUMP) x LIF < 1 per market: 77% 0.868; 62.5% 0.740; 38.5% 0.465; SGOV 86% 0.916.
        // PLACEHOLDER(robinhood: per-ticker MIN_ANSWER below, a tenth of the level at deploy, immutable in each StockOracle; the answer floor)
        // MIN_ANSWER = a tenth of the last recorded answer (2026-11, data-stock-oracle), rounded down: SPY 699 -> 69, AAPL 344
        // -> 34, NVDA 130 -> 13, TSLA 350 -> 35, USO 139 -> 13, SPCX 129 -> 12, CRCL 48.8 -> 4.8, MSTR 79.4 -> 7.9, SGOV 101.6 -> 10.
        t = new Ticker[](9);
        t[0] = Ticker("SPY", RobinhoodConfig.SPY, RobinhoodConfig.CL_SPY, false, 500, 0.77e18, 5_000e18, 69e8);
        t[1] = Ticker("AAPL", RobinhoodConfig.AAPL, RobinhoodConfig.CL_AAPL, false, 500, 0.625e18, 3_000e18, 34e8);
        t[2] = Ticker("NVDA", RobinhoodConfig.NVDA, RobinhoodConfig.CL_NVDA, false, 500, 0.625e18, 5_000e18, 13e8);
        t[3] = Ticker("TSLA", RobinhoodConfig.TSLA, RobinhoodConfig.CL_TSLA, false, 500, 0.625e18, 3_000e18, 35e8);
        t[4] = Ticker("USO", RobinhoodConfig.USO, RobinhoodConfig.CL_USO, false, 500, 0.625e18, 2_000e18, 13e8);
        t[5] = Ticker("SPCX", RobinhoodConfig.SPCX, RobinhoodConfig.CL_SPCX, false, 500, 0.625e18, 2_000e18, 12e8);
        t[6] = Ticker("CRCL", RobinhoodConfig.CRCL, RobinhoodConfig.CL_CRCL, true, 500, 0.385e18, 1_500e18, 4.8e8);
        t[7] = Ticker("MSTR", RobinhoodConfig.MSTR, RobinhoodConfig.CL_MSTR, true, 500, 0.385e18, 1_500e18, 7.9e8);
        t[8] = Ticker("SGOV", RobinhoodConfig.SGOV, RobinhoodConfig.CL_SGOV, false, 200, 0.86e18, 7_000e18, 10e8);
    }
}
