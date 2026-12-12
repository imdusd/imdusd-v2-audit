// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LedgerCommon} from "../../src/common/LedgerCommon.sol";
import {ParametersCommon} from "../../src/common/ParametersCommon.sol";
import {TreasuryCommon} from "../../src/common/TreasuryCommon.sol";
import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Deploy} from "../../script/Deploy.s.sol";
import {DeployTypes, MainnetConfig} from "../../script/DeployConfig.sol";
import {Mainnet} from "./MainnetAddresses.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {ParametersBase} from "../../src/ParametersBase.sol";
import {Parameters} from "../../src/Parameters.sol";
import {Treasury, ICoverable} from "../../src/Treasury.sol";
import {Ledger} from "../../src/Ledger.sol";
import {LedgerBase} from "../../src/LedgerBase.sol";
import {Governed} from "../../src/Governed.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {Migrator} from "../../src/Migrator.sol";
import {Join} from "../../src/Join.sol";
import {IFeed} from "../../src/interfaces/IFeed.sol";
import {ChainlinkFeed} from "../../src/feeds/ChainlinkFeed.sol";
import {ProductFeed} from "../../src/feeds/ProductFeed.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {RateFeed} from "../../src/feeds/RateFeed.sol";
import {PegHook} from "../../src/peg/PegHook.sol";
import {FeeNotes} from "../../src/peg/FeeNotes.sol";
import {PegRouter} from "../utils/PegSystem.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {_pid} from "../utils/Pid.sol";
import {Gov} from "../utils/Gov.sol";
import {Timelock} from "../../src/gov/Timelock.sol";

interface IAgg {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

/// @notice Fork rehearsal of script/Deploy.s.sol with the real mainnet config: what it deploys, who holds
/// power afterwards (the Safe; the deployer nothing), and one borrow/repay through the result.
/// Run: MAINNET_RPC_URL=<rpc> forge test --match-path test/fork/Deploy.t.sol
interface IUsdcAgg {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

contract DeployForkTest is Test {
    using SafeERC20 for IERC20;

    address deployer = makeAddr("deployer");
    address alice = makeAddr("alice");
    address safe = Mainnet.GOVERNANCE_SAFE;

    DeployTypes.Config cfg;
    Deploy.Deployed d;
    Deploy deployer_;

    function setUp() public virtual {
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("https://ethereum-rpc.publicnode.com")));
        vm.deal(deployer, 10 ether);
        DeployTypes.Config memory c = MainnetConfig.get();
        _store(c);
        deployer_ = new Deploy();
        d = deployer_.deployAs(c, deployer);
        Gov.register(address(d.timelock));
    }

    function _store(DeployTypes.Config memory c) internal {
        cfg.governor = c.governor;
        cfg.v1 = c.v1;
        cfg.flashCap = c.flashCap;
        cfg.migratorLine = c.migratorLine;
        cfg.hub = c.hub;
        cfg.savingsShare = c.savingsShare;
        cfg.poolManager = c.poolManager;
        cfg.pegQuote = c.pegQuote;
        cfg.pegQuoteFeed = c.pegQuoteFeed;
        cfg.pegQuoteFeedMaxAge = c.pegQuoteFeedMaxAge;
        for (uint256 i; i < c.feeds.length; ++i) cfg.feeds.push(c.feeds[i]);
        for (uint256 i; i < c.ilks.length; ++i) cfg.ilks.push(c.ilks[i]);
    }

    // ------------------------------------------------------------ the config is the one in the source

    function test_configUsesTheRecordedAddresses() public view {
        assertEq(cfg.governor, Mainnet.GOVERNANCE_SAFE);
        assertEq(cfg.v1, Mainnet.V1_IMDUSD);
        assertEq(cfg.ilks.length, 6); // day 1: the held USDC / USDT types and sIMD left the core
        assertEq(cfg.feeds.length, 12); // day 1: Chainlink-priced only (+ D4's wstETH second leg, ETH/USD x stEthPerToken)
        for (uint256 i; i < cfg.feeds.length; ++i) {
            uint8 k = cfg.feeds[i].kind;
            assertTrue(k == DeployTypes.CHAINLINK || k == DeployTypes.PRODUCT || k == DeployTypes.RATE, "A2: Chainlink-derived nodes only");
        }
        assertEq(cfg.ilks[1].spot, MainnetConfig.F_WSTETH_ETH, "wstETH spot = ETH/USD x stEthPerToken");
        assertEq(cfg.ilks[2].spot, MainnetConfig.F_BTC, "cbBTC spot = BTC/USD");
        assertEq(cfg.ilks[3].spot, MainnetConfig.F_BTC, "WBTC spot = BTC/USD");
        assertEq(cfg.feeds[MainnetConfig.F_BTC].source, Mainnet.CL_BTC_USD);
        assertEq(cfg.ilks[0].token, Mainnet.WETH);
    }

    /// Day 1: the Migrator is a hub spoke and the hub deploys with its config numbers and NO rows, so on
    /// every config nothing converts v1 at genesis; the row arrives by the hub's own 48 h ADD_SPOKE (SafeBatch file 3).
    function test_hubDeploysEmptyAndTheMigratorCannotMint() public {
        assertEq(d.hub.spokeCount(), 0, "no rows at genesis");
        assertEq(Gov.kinds(address(d.hub)), 0);
        assertEq(d.hub.totalCap(), cfg.hub.totalCap);
        assertEq(d.hub.exoticCap(), cfg.hub.exoticCap);
        assertEq(d.hub.exoticFloor(), cfg.hub.exoticFloor);
        assertEq(d.hub.reserveMultiple(), cfg.hub.reserveMultiple);
        assertEq(d.hub.unbacked(), 0);
        assertEq(d.hub.room(address(d.migrator)), 0);
        assertEq(address(d.migrator.hub()), address(d.hub));
        vm.expectRevert(Migrator.OverLine.selector);
        d.migrator.toV2(1);
        vm.prank(address(d.migrator));
        vm.expectRevert(MinterHub.NotSpoke.selector);
        d.hub.mint(address(this), 1);
    }

    // ------------------------------------------------------------ authority

    function test_everyAuthorityIsTheSafe() public view {
        assertEq(d.params.governor(), safe, "params governor");
        assertEq(d.treasury.governor(), safe, "treasury governor");
        assertTrue(d.params.sealed_(), "sealed");
        // The broadcast really came from the deployer (its single-use wirer powers are what was spent).
        assertEq(d.usd.wirer(), deployer);
        assertEq(d.params.wirer(), deployer);
        assertEq(d.treasury.wirer(), deployer);
        assertEq(d.ledger.wirer(), deployer);
        // Minters are the system's own contracts; the bridge setter is the timelocked Parameters.
        assertEq(d.usd.ledger(), address(d.ledger));
        assertEq(d.usd.hub(), address(d.hub));
        assertEq(d.hub.governor(), safe, "hub governor");
        assertEq(d.hub.treasury(), address(d.treasury));
        assertFalse(d.usd.isMinter(address(d.migrator)), "the Migrator is a hub spoke, not a minter");
        assertEq(d.usd.bridgeSetter(), address(d.params));
        assertEq(d.usd.bridge(), address(0));
        assertEq(d.ledger.redeemer(), address(d.redeemer));
        assertEq(d.ledger.liquidator(), address(d.liquidator));
        assertEq(d.ledger.treasury(), address(d.treasury));
        assertEq(address(d.treasury.ledger()), address(d.ledger));
        assertEq(d.params.ledger(), address(d.ledger));
        assertEq(d.params.token(), address(d.usd));
        assertEq(d.usd.flashCap(), cfg.flashCap);
        (address sv, uint256 share) = d.params.savingsSplit();
        assertEq(sv, address(d.savings));
        assertEq(share, cfg.savingsShare);
        assertEq(d.savings.asset(), address(d.usd));
        // The peg hook: not a minter (day 1), buffer target 0, its pool open at exactly $1.
        assertFalse(d.usd.isMinter(address(d.hook)), "the hook has no mint right");
        assertEq(d.hook.stable(), address(d.usd));
        assertEq(d.hook.quote(), Mainnet.USDC);
        assertEq(d.hook.sink(), address(d.module), "the toll goes to the stable module");
        assertEq(d.module.legCount(), 2, "USDC and USDS");
        assertEq(d.module.leg(1).adapter, address(0), "day 1 the USDS leg is idle too: no vault is placed");
        assertEq(d.module.leg(1).yieldBps, 0);
        assertEq(d.hub.indexOf(address(d.module)), 0, "no hub row at genesis: it mints nothing");
        assertEq(address(d.hook.poolManager()), cfg.poolManager);
        assertTrue(d.hook.initialized());
        (uint160 sp,,,) = StateLibrary.getSlot0(IPoolManager(cfg.poolManager), d.pegKey.toId());
        assertEq(sp, d.hook.pegSqrtPriceX96(), "pool opened at $1");
        // Fee notes: wired both ways, sold for USDC to the Treasury, no series open at launch.
        assertEq(d.treasury.notes(), address(d.notes), "treasury -> notes");
        assertEq(d.params.notes(), address(d.notes), "params -> notes");
        assertEq(address(d.notes.token()), address(d.usd));
        assertEq(address(d.notes.quote()), Mainnet.USDC);
        assertEq(address(d.notes.treasury()), address(d.treasury));
        assertEq(d.notes.params(), address(d.params));
        assertEq(d.notes.count(), 0, "no series at launch");
        assertEq(d.notes.outstanding(), 0);
        assertEq(d.treasury.trailingRevenue(), 0);
    }

    function test_noContractHasAnOwner() public view {
        address[11] memory all = [
            address(d.usd),
            address(d.params),
            address(d.pricer),
            address(d.treasury),
            address(d.ledger),
            address(d.redeemer),
            address(d.liquidator),
            address(d.migrator),
            address(d.savings),
            address(d.notes),
            address(d.ledger.sorted())
        ];
        (bool hookOwner,) = address(d.hook).staticcall(abi.encodeWithSignature("owner()"));
        assertFalse(hookOwner, "hook owner() exists");
        for (uint256 i; i < all.length; ++i) {
            (bool ok,) = all[i].staticcall(abi.encodeWithSignature("owner()"));
            assertFalse(ok, "owner() exists");
        }
    }

    function test_deployerHasNoPowerLeft() public {
        ParametersBase.Config memory c0 = d.params.config(cfg.ilks[0].ilk);
        ParametersBase.Risk memory r0 = d.params.storedRisk(cfg.ilks[0].ilk);
        vm.startPrank(deployer);

        vm.expectRevert(ImdUSD.AlreadySet.selector);
        d.usd.wire(address(d.ledger), address(d.hub), address(d.params));
        vm.expectRevert(ImdUSD.Unauthorized.selector);
        d.usd.mint(deployer, 1);
        vm.expectRevert(ImdUSD.Unauthorized.selector);
        d.usd.setBridge(address(d.ledger));

        vm.expectRevert(ParametersCommon.AlreadyWired.selector);
        d.params.wire(address(d.ledger), address(d.usd));
        vm.expectRevert(ParametersCommon.Sealed.selector);
        d.params.addGenesisIlk("NEW", c0, r0);
        vm.expectRevert(ParametersCommon.Sealed.selector);
        d.params.setGenesisSavings(address(d.savings), 0.8e18);
        vm.expectRevert(Governed.NotGovernor.selector); // the hub: no wirer, no genesis path; the deployer is a stranger
        Gov.tlOf(address(d.hub)).queue(address(d.hub), abi.encode(uint8(0), type(uint128).max)); // SET_TOTAL_CAP
        vm.expectRevert(Governed.NotGovernor.selector);
        d.hub.lowerTotalCap(0);
        vm.expectRevert(ParametersCommon.Sealed.selector);
        d.params.setGenesisNotes(address(d.notes));
        vm.expectRevert(ParametersCommon.Sealed.selector);
        d.params.seal(); // a second seal would restart every type's redemption fee at the cap
        bytes memory openSeries = abi.encode(d.params.OPEN_NOTE_SERIES(), uint64(30 days), uint32(300), uint128(1_000e18));
        vm.expectRevert(Governed.NotGovernor.selector);
        Gov.tlOf(address(d.params)).queue(address(d.params), openSeries);
        vm.expectRevert(FeeNotes.Unauthorized.selector);
        d.notes.open(30 days, 300, 1_000e18);
        vm.expectRevert(TreasuryCommon.AlreadyWired.selector);
        d.treasury.wireNotes(address(d.notes));
        vm.expectRevert(TreasuryCommon.Unauthorized.selector);
        d.treasury.payNote(deployer, 1);
        vm.expectRevert(TreasuryCommon.Unauthorized.selector);
        d.treasury.noteRevenue(bytes32("ETH"), 1);
        vm.expectRevert(Governed.NotGovernor.selector);
        Gov.tlOf(address(d.params)).queue(address(d.params), abi.encode(uint8(5), uint64(0)));
        vm.expectRevert(Governed.NotGovernor.selector);
        Gov.cancel(address(d.params));

        vm.expectRevert(TreasuryCommon.AlreadyWired.selector);
        d.treasury.wire(ICoverable(address(d.ledger)));
        vm.expectRevert(Governed.NotGovernor.selector);
        Gov.tlOf(address(d.treasury)).queue(address(d.treasury), abi.encode(address(d.usd), deployer, uint256(1)));

        vm.expectRevert(LedgerCommon.AlreadyWired.selector);
        d.ledger.wire(deployer, deployer);
        for (uint256 i; i < d.joins.length; ++i) {
            vm.expectRevert(Join.AlreadyWired.selector);
            d.joins[i].wire(deployer);
            vm.expectRevert(Join.Unauthorized.selector);
            d.joins[i].exit(deployer, 1);
        }
        vm.stopPrank();

        assertEq(d.usd.balanceOf(deployer), 0);
        assertEq(d.usd.totalSupply(), 0);
    }

    function test_safeGovernsThroughTheTimelock() public {
        vm.prank(safe);
        Gov.tlOf(address(d.params)).queue(address(d.params), abi.encode(uint8(5), uint64(0.3e18)));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(d.params));
        assertEq(d.params.savingsShare(), 0.3e18);
    }

    /// @dev Fee notes on the deployed system: a borrower's 30 days of interest meters revenue; the Safe opens a
    /// 30-day series through the timelock (the deployer cannot: above); a buyer pays USDC to the Treasury under
    /// the 2x cap; at maturity the Treasury pays the face from interest it already holds, minting nothing.
    function test_safeOpensNoteSeriesThroughTheTimelock() public {
        _freshEth();
        bytes32 ilk = cfg.ilks[0].ilk;
        deal(Mainnet.WETH, alice, 100e18);
        vm.startPrank(alice);
        IERC20(Mainnet.WETH).forceApprove(address(d.ledger), 100e18);
        (uint256 p, uint256 n) = d.ledger.sorted().findInsertPosition(ilk, 0.05e18);
        d.ledger.open(ilk, 0, Adjust(100e18, 100_000e18, 0.05e18, p, n, false, type(uint256).max, address(0)));
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 30 days);
        d.ledger.accrue(ilk);
        uint256 revenue = d.treasury.trailingRevenue();
        // The upfront fee (100k x 5% x 7/365 = 95.89) + 30 days of 5% on the debt incl. it: all to the Treasury (no savers).
        assertApproxEqRel(revenue, uint256(95.89e18) + uint256(100_095.89e18) * 5 * 30 / 36500, 0.001e18, "upfront fee + 30 days of interest");
        assertEq(d.usd.balanceOf(address(d.treasury)), revenue);

        bytes memory open = abi.encode(d.params.OPEN_NOTE_SERIES(), uint64(30 days), uint32(300), uint128(50_000e18));
        vm.prank(safe);
        Gov.tlOf(address(d.params)).queue(address(d.params), open);
        vm.expectRevert(abi.encodeWithSelector(Timelock.TooEarly.selector, vm.getBlockTimestamp() + 48 hours));
        Gov.exec(address(d.params));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(d.params));
        assertEq(d.notes.count(), 1, "series opened by the timelock");
        FeeNotes.Series memory s = d.notes.series(1);
        assertEq(s.discountBps, 300);
        assertEq(s.maturity, vm.getBlockTimestamp() + 7 days + 30 days);
        assertEq(d.notes.capacity(), 2 * revenue, "cap = 2x trailing revenue");

        address buyer = makeAddr("buyer");
        vm.prank(USDC_WHALE);
        IERC20(Mainnet.USDC).transfer(buyer, 10_000e6);
        uint256 face = 800e18;
        uint256 price = d.notes.priceOf(1, face);
        assertEq(price, 776e6, "800 at 3% off");
        uint256 tUsdc = IERC20(Mainnet.USDC).balanceOf(address(d.treasury));
        vm.startPrank(buyer);
        IERC20(Mainnet.USDC).approve(address(d.notes), price);
        vm.expectRevert(abi.encodeWithSelector(FeeNotes.CapExceeded.selector, 2 * revenue));
        d.notes.buy(1, 2 * revenue + 1);
        d.notes.buy(1, face);
        vm.stopPrank();
        assertEq(IERC20(Mainnet.USDC).balanceOf(address(d.treasury)) - tUsdc, price, "USDC to the Treasury");
        assertEq(d.notes.balanceOf(buyer, 1), face);

        vm.warp(s.maturity - 1);
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(FeeNotes.NotMatured.selector, s.maturity));
        d.notes.redeem(1, face);
        vm.warp(s.maturity);
        d.ledger.accrue(ilk); // interest since the last settlement funds the Treasury
        uint256 supply = d.usd.totalSupply();
        vm.prank(buyer);
        d.notes.redeem(1, face);
        assertEq(d.usd.balanceOf(buyer), face, "paid in imdUSD");
        assertEq(d.usd.totalSupply(), supply, "nothing minted");
        assertEq(d.notes.outstanding(), 0);
        (uint128 debt,,,, uint128 bad) = d.ledger.ilkState(ilk);
        assertEq(
            d.usd.totalSupply(),
            uint256(debt) + bad + d.ledger.reserveBacked() + d.hub.totalUsed() - d.hub.totalCovered(),
            "supply equation"
        );
    }

    function _freshEth() internal {
        (uint80 id, int256 answer,,, uint80 ans) = IAgg(Mainnet.CL_ETH_USD).latestRoundData();
        vm.mockCall(
            Mainnet.CL_ETH_USD,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(id, answer, block.timestamp, block.timestamp, ans)
        );
    }

    // ------------------------------------------------------------ the optional modules (mainnet: all but SEAT)

    /// @dev Only the beta is capped: the full config is uncapped.
    function test_fullIsUncapped() public view {
        (bool capped, uint256 line) = d.params.chainCap();
        assertFalse(capped, "full: no chain line");
        assertEq(line, 0);
    }

    function test_mainnetModules() public view {
        assertFalse(d.params.exists("SEAT"), "no SEAT type");
        assertFalse(d.params.exists("SIMD"), "day 1: no sIMD type in the core");
        assertFalse(d.params.exists("USDC") || d.params.exists("USDT"), "day 1: no held stablecoin types");
    }

    /// @dev EIP-7825 caps a transaction at 2^24 gas. v1's vault went over it with forge's default 1.3x gas margin, so
    /// every estimated transaction must fit with that margin.
    /// @dev The script's own per-transaction estimates.
    function _gasRows() internal view virtual returns (Deploy.GasRow[] memory) {
        return deployer_.gasLog();
    }

    function test_everyDeployTxFitsTheEip7825Cap() public {
        Deploy.GasRow[] memory rows = _gasRows();
        uint256 total;
        uint256 largest;
        string memory largestLabel;
        for (uint256 i; i < rows.length; ++i) {
            total += rows[i].gas;
            if (rows[i].gas > largest) (largest, largestLabel) = (rows[i].gas, rows[i].label);
            assertLe(rows[i].gas * 13 / 10, 16_777_216, rows[i].label);
        }
        emit log_named_uint("transactions", rows.length);
        emit log_named_uint("total gas", total);
        emit log_named_uint("largest gas", largest);
        emit log_string(largestLabel);
    }

    /// @dev the standing bid's deploy transactions (PricerOracle, both sleeves, their wiring).
    function test_printBackstopDeployGas() public {
        Deploy.GasRow[] memory rows = _gasRows();
        uint256 n;
        for (uint256 i; i < rows.length; ++i) {
            bytes memory l = bytes(rows[i].label);
            if (_has(l, "ackstop") || _has(l, "PricerOracle") || _has(l, "backstopOracle")) {
                emit log_named_uint(rows[i].label, rows[i].gas);
                ++n;
            }
        }
        assertGt(n, 0, "the backstop is deployed");
    }

    function _has(bytes memory s, string memory sub) internal pure returns (bool) {
        bytes memory t = bytes(sub);
        if (t.length > s.length) return false;
        for (uint256 i; i + t.length <= s.length; ++i) {
            bool m = true;
            for (uint256 j; j < t.length && m; ++j) m = s[i + j] == t[j];
            if (m) return true;
        }
        return false;
    }

    // ------------------------------------------------------------ every type is what the config says

    function test_everyIlkMatchesTheConfig() public view {
        assertEq(d.params.ilkCount(), cfg.ilks.length);
        for (uint256 i; i < cfg.ilks.length; ++i) {
            DeployTypes.IlkSpec memory s = cfg.ilks[i];
            assertEq(d.params.ilks(i), s.ilk, "order");
            ParametersBase.Config memory c = d.params.config(s.ilk);
            assertEq(c.token, s.token, "token");
            assertEq(c.join, address(d.joins[i]), "join");
            assertEq(d.joins[i].token(), s.token, "join token");
            assertEq(d.joins[i].ledger(), address(d.ledger), "join ledger");
            assertEq(address(c.median), address(d.feeds[s.median]), "median");
            assertEq(address(c.spot), address(d.feeds[s.spot]), "spot");
            assertEq(c.yieldRate, s.yieldRate == DeployTypes.NONE ? address(0) : address(d.feeds[s.yieldRate]), "yield");
            assertEq(c.pegAggregator, s.pegAggregator, "peg");
            assertEq(c.redeemable, s.redeemable, "redeemable");
            assertEq(abi.encode(d.params.storedRisk(s.ilk)), abi.encode(s.risk), "risk");
        }
    }

    function test_everyFeedMatchesItsNode() public view {
        for (uint256 i; i < cfg.feeds.length; ++i) {
            DeployTypes.FeedNode memory n = cfg.feeds[i];
            address f = address(d.feeds[i]);
            if (n.kind == DeployTypes.EXISTING) {
                assertEq(f, n.source, "existing");
            } else if (n.kind == DeployTypes.CHAINLINK) {
                assertEq(ChainlinkFeed(f).aggregator(), n.source, "aggregator");
                assertEq(ChainlinkFeed(f).tokenDecimals(), n.decimals, "decimals");
                assertEq(ChainlinkFeed(f).maxAge(), n.maxAge, "maxAge");
            } else if (n.kind == DeployTypes.PRODUCT) {
                assertEq(address(ProductFeed(f).a()), address(d.feeds[n.a]), "a");
                assertEq(address(ProductFeed(f).b()), address(d.feeds[n.b]), "b");
            } else {
                assertEq(RateFeed(f).rateSource(), n.source, "rate source");
                assertEq(RateFeed(f).selector(), n.selector, "selector");
                assertEq(RateFeed(f).passOneE18(), n.passOneE18, "passOne");
                assertEq(address(RateFeed(f).underlying()), address(d.feeds[n.a]), "underlying");
                assertEq(RateFeed(f).maxGrowthPerSecond(), n.cap, "cap");
            }
            // Every feed answers something on mainnet (staleness aside).
            (uint256 v,) = IFeed(f).latestValue();
            assertGt(v, 0, "feed reads zero");
        }
    }

    // ------------------------------------------------------------ the deployed system works

    function test_borrowAndRepayEth() public {
        (uint80 id, int256 answer,,, uint80 ans) = IAgg(Mainnet.CL_ETH_USD).latestRoundData();
        vm.mockCall(
            Mainnet.CL_ETH_USD,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(id, answer, block.timestamp, block.timestamp, ans)
        );
        bytes32 ilk = cfg.ilks[0].ilk;
        deal(Mainnet.WETH, alice, 10e18);
        vm.startPrank(alice);
        IERC20(Mainnet.WETH).forceApprove(address(d.ledger), 10e18);
        (uint256 p, uint256 n) = d.ledger.sorted().findInsertPosition(ilk, 0.03e18);
        d.ledger.open(ilk, 0, Adjust(10e18, 5_000e18, 0.03e18, p, n, false, type(uint256).max, address(0)));
        assertEq(d.usd.balanceOf(alice), 5_000e18);
        assertEq(IERC20(Mainnet.WETH).balanceOf(address(d.joins[0])), 10e18);
        vm.stopPrank();
        // The upfront fee was minted to the Treasury; it comes back to repay in full.
        uint256 owed = d.ledger.debtOf(_pid(ilk, alice));
        assertApproxEqRel(owed - 5_000e18, uint256(5_000e18) * 0.03e18 * 7 days / (365 days * 1e18), 0.001e18, "7 days at 3%");
        vm.prank(address(d.treasury));
        d.usd.transfer(alice, owed - 5_000e18);
        vm.prank(alice);
        d.ledger.open(ilk, 0, Adjust(-10e18, -int256(owed), 0, 0, 0, false, type(uint256).max, address(0)));
        assertEq(IERC20(Mainnet.WETH).balanceOf(alice), 10e18, "collateral back");
        assertEq(d.ledger.debtOf(_pid(ilk, alice)), 0);
        assertEq(d.usd.totalSupply(), 0);
    }

    // ------------------------------------------------------------ the deployed peg hook works

    address constant USDC_WHALE = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb; // Morpho Blue
    PegRouter router;

    /// @notice D4: the second legs are live at the fork block. cbBTC/WBTC/wstETH quote both legs, agree within skew, and
    /// pay at the higher one (the redemption payout) while borrowing uses the lower.
    function test_secondLegsPriceAtTheForkBlock() public view {
        bytes32[3] memory ks = [bytes32("WSTETH"), bytes32("CBBTC"), bytes32("WBTC")];
        for (uint256 i; i < 3; ++i) {
            ParametersBase.Config memory c = d.params.config(ks[i]);
            assertTrue(address(c.spot) != address(c.median), "a second leg");
            (uint256 m,) = c.median.latestValue();
            (uint256 sp,) = c.spot.latestValue();
            assertGt(m, 0);
            assertGt(sp, 0);
            (uint256 low, uint256 high, uint256 payout,,, bool borrowable) = _q(ks[i]);
            assertTrue(borrowable, "legs agree within skew");
            assertEq(low, m < sp ? m : sp);
            assertEq(high, m > sp ? m : sp);
            assertEq(payout, high);
        }
    }

    function _q(bytes32 ilk) internal view returns (uint256, uint256, uint256, uint256, bool, bool) {
        (bool ok, bytes memory ret) = address(d.pricer).staticcall(abi.encodeWithSignature("quote(bytes32)", ilk));
        require(ok, "quote");
        return abi.decode(ret, (uint256, uint256, uint256, uint256, bool, bool));
    }

    /// @dev The live Chainlink USDC/USD answer restamped now: the suite warps through timelocks, and the hook's quote gate
    /// (fix A4) refuses a USDC price older than its max age.
    function _freshUsdc() internal {
        (, int256 a,,,) = IUsdcAgg(Mainnet.CL_USDC_USD).latestRoundData();
        vm.mockCall(
            Mainnet.CL_USDC_USD,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), a, block.timestamp, block.timestamp, uint80(1))
        );
    }

    function _moveTo(int24 ticks) internal {
        int24 t = d.hook.pegTick();
        uint160 limit = TickMath.getSqrtPriceAtTick(d.hook.stableIsToken0() ? t + ticks : t - ticks);
        (uint160 now_,,,) = StateLibrary.getSlot0(IPoolManager(cfg.poolManager), d.pegKey.toId());
        if (now_ == limit) return;
        router.swap(d.pegKey, SwapParams(limit < now_, -int256(1e30), limit));
    }

    function _hold(int24 ticks, uint256 secs) internal {
        for (uint256 s; s < secs; s += 60) {
            _moveTo(ticks);
            router.swap(d.pegKey, SwapParams(true, -int256(uint256(d.hook.stableIsToken0() ? 1e12 : 1)), TickMath.MIN_SQRT_PRICE + 1));
            vm.warp(vm.getBlockTimestamp() + 60);
            vm.roll(vm.getBlockNumber() + 5);
        }
        _moveTo(ticks);
    }
}
