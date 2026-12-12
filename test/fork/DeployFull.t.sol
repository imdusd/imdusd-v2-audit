// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {PegHook} from "../../src/peg/PegHook.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {Deploy} from "../../script/Deploy.s.sol";
import {DeployTypes, MainnetConfig} from "../../script/DeployConfig.sol";
import {Mainnet} from "./MainnetAddresses.sol";
import {MockFeed} from "../utils/Mocks.sol";
import {PegRouter} from "../utils/PegSystem.sol";
import {IFeed} from "../../src/interfaces/IFeed.sol";
import {Pricer} from "../../src/Pricer.sol";
import {ParametersBase} from "../../src/ParametersBase.sol";
import {Parameters} from "../../src/Parameters.sol";
import {FeeNotes} from "../../src/peg/FeeNotes.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {_pid} from "../utils/Pid.sol";
import {Gov} from "../utils/Gov.sol";

interface IAggF {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

/// @notice A1 rehearsal: the REAL script with EVERY module on, on a mainnet fork (the seat type registered with mock
/// sale feeds IN THIS TEST ONLY: mainnet's config leaves it off), then one cross-module path per pair of modules that
/// share state. After every step: the supply equation over every type and each touched module's solvency check.
/// Run: MAINNET_RPC_URL=<rpc> forge test --match-path test/fork/DeployFull.t.sol
contract DeployFullForkTest is Test {
    using SafeERC20 for IERC20;
    using StateLibrary for IPoolManager;

    address constant USDC_WHALE = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb; // Morpho Blue
    bytes32 constant ETH = "ETH";

    address deployer = makeAddr("deployer");
    address safe = Mainnet.GOVERNANCE_SAFE;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address desk = makeAddr("desk"); // borrows imdUSD against ETH to fund routers: no dealt supply anywhere

    Deploy script;
    Deploy.Deployed d;
    PegRouter pegRouter;
    IPoolManager pm;

    int256 ethAnswer;

    function setUp() public {
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("https://ethereum-rpc.publicnode.com")));
        (, ethAnswer,,,) = IAggF(Mainnet.CL_ETH_USD).latestRoundData();
        _freshen();

        DeployTypes.Config memory c = MainnetConfig.get();

        vm.deal(deployer, 10 ether);
        script = new Deploy();
        // One test call runs all ~76 deployment transactions, which together exceed a mainnet block's gas limit (the
        // real deployment is 76 separate transactions; Deploy.t.sol and the offline full system check each one's gas).
        vm.pauseGasMetering();
        d = script.deployAs(c, deployer);
        Gov.register(address(d.timelock));
        vm.resumeGasMetering();

        pm = IPoolManager(Mainnet.UNIV4_POOL_MANAGER);
        _attest();
        // The desk: 1,000 ETH of collateral, 1M imdUSD at 3%.
        _borrowEth(desk, 1_000e18, 1_000_000e18, 0.03e18);
    }

    // ------------------------------------------------------------ fork helpers

    function _existing(address f) internal pure returns (DeployTypes.FeedNode memory n) {
        n.kind = DeployTypes.EXISTING;
        n.source = f;
    }

    /// @dev Chainlink ETH/USD at its forked answer stamped now.
    function _freshen() internal {
        vm.mockCall(
            Mainnet.CL_ETH_USD,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), ethAnswer, block.timestamp, block.timestamp, uint80(1))
        );
    }

    /// @dev Chainlink USDC/USD at its forked answer stamped now (the PegHook's quote gate, fix A4).
    function _freshUsdc() internal {
        (, int256 a,,,) = IAggF(Mainnet.CL_USDC_USD).latestRoundData();
        vm.mockCall(
            Mainnet.CL_USDC_USD,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), a, block.timestamp, block.timestamp, uint80(1))
        );
    }

    /// @dev Prices fresh now (day 1: Chainlink only; was the keeper's swarm attestation and proof for sIMD).
    function _attest() internal {
        _freshen();
    }

    function _next() internal {
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + 12);
    }

    function _borrowEth(address who, uint256 weth, uint256 debt, uint64 rate) internal {
        deal(Mainnet.WETH, who, IERC20(Mainnet.WETH).balanceOf(who) + weth);
        vm.startPrank(who);
        IERC20(Mainnet.WETH).forceApprove(address(d.ledger), type(uint256).max);
        (uint256 p, uint256 n) = d.ledger.sorted().findInsertPosition(ETH, rate);
        d.ledger.open(ETH, 0, Adjust(int256(weth), int256(debt), rate, p, n, false, type(uint256).max, address(0)));
        vm.stopPrank();
    }

    function _govern(bytes memory payload) internal {
        vm.prank(safe);
        Gov.tlOf(address(d.params)).queue(address(d.params), payload);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vm.roll(vm.getBlockNumber() + 14_400);
        Gov.exec(address(d.params));
        _attest();
    }

    // ------------------------------------------------------------ the checks after every step

    function _assertSupply() internal {
        uint256 sum;
        for (uint256 i; i < d.params.ilkCount(); ++i) {
            bytes32 ilk = d.params.ilks(i);
            d.ledger.accrue(ilk);
            (uint128 debt,,,, uint128 bad) = d.ledger.ilkState(ilk);
            sum += uint256(debt) + bad;
        }
        sum += d.ledger.reserveBacked() + d.hub.totalUsed() - d.hub.totalCovered();
        assertEq(d.usd.totalSupply(), sum, "supply == debt + bad + reserve + hub use");
    }

    function _assertModules() internal view {
        // sImdUSD
        assertGe(d.usd.balanceOf(address(d.savings)), d.savings.tracked(), "savings balance >= tracked");
        assertGe(d.savings.tracked(), d.savings.totalAssets(), "savings tracked >= counted");
        // the toll hook holds nothing and mints nothing
        assertEq(IERC20(Mainnet.USDC).balanceOf(address(d.hook)), 0, "the hook holds no USDC");
        assertFalse(d.usd.isMinter(address(d.hook)), "day 1: the hook is not a minter");
        // fee notes: every note sold is a claim the Treasury pays from its balance (checked where bought)
    }

    function _check() internal {
        _assertSupply();
        _assertModules();
    }

    // ------------------------------------------------------------ the deployment itself

    function test_rehearsal_everyModuleWiredAndPowerless() public {
        // Every authority: the Safe.
        assertEq(d.params.governor(), safe);
        assertEq(d.treasury.governor(), safe);
        _check();
    }

    // ------------------------------------------------------------ 1. Ledger (ETH) x sImdUSD x Treasury meter

    /// @dev ETH-backed imdUSD saved in sImdUSD: 30 days of interest split 35% to the savers, the rest metered by
    /// the Treasury; the saver leaves with more. (Day 1: was sIMD-backed; the sIMD type left the core.)
    function test_rehearsal_borrowSaveInterestSplit() public {
        _freshen();
        uint256 debt = 10_000e18;
        _borrowEth(alice, 10e18, debt, 0.05e18);
        vm.startPrank(alice);
        d.usd.approve(address(d.savings), debt);
        uint256 sv = d.savings.deposit(debt, alice);
        vm.stopPrank();
        _check();
        uint256 t0 = d.usd.balanceOf(address(d.treasury));
        uint256 s0 = d.usd.balanceOf(address(d.savings));
        uint256 m0 = d.treasury.trailingRevenue(); // already holds the upfront fees
        (uint128 e0,,,,) = d.ledger.ilkState(ETH);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        // C6: each accrual pays savers min(35%, max(5%, saved / supply)), supply read before that accrual's mint.
        uint256 expected = _saversCut(ETH);
        (uint128 e1,,,,) = d.ledger.ilkState(ETH);
        uint256 interest = uint256(e1) - e0;
        uint256 toSavers = d.usd.balanceOf(address(d.savings)) - s0;
        uint256 toTreasury = d.usd.balanceOf(address(d.treasury)) - t0;
        assertApproxEqAbs(toSavers + toTreasury, interest, 10, "all interest minted to the two");
        assertApproxEqAbs(toSavers, expected, 2, "savers get the uptake-scaled share");
        assertLt(toSavers, interest * 35 / 100, "a vault holding a small slice of supply earns less than 35%");
        assertEq(d.treasury.trailingRevenue() - m0, toTreasury, "the Treasury's share is metered");
        d.savings.sync(); // the arrival starts vesting
        vm.warp(vm.getBlockTimestamp() + 7 days);
        vm.prank(alice);
        uint256 got = d.savings.redeem(sv, alice, alice);
        assertGt(got, debt, "saver earned");
        _check();
    }

    /// @dev Accrue `ilk` and return what the savers' share of that accrual should be (C6's uptake rule).
    function _saversCut(bytes32 ilk) internal returns (uint256) {
        uint256 share = d.params.savingsShare();
        uint256 eff = Math.mulDiv(d.savings.totalAssets(), 1e18, d.usd.totalSupply());
        if (eff < 0.05e18) eff = 0.05e18;
        if (eff > share) eff = share;
        (uint128 x0,,,,) = d.ledger.ilkState(ilk);
        d.ledger.accrue(ilk);
        (uint128 x1,,,,) = d.ledger.ilkState(ilk);
        return Math.mulDiv(uint256(x1) - x0, eff, 1e18);
    }

    // ------------------------------------------------------------ 2. PegHook keeper x Treasury

    function test_rehearsal_tollToTheModuleOverExcursions() public {
        // the hook is fee-only. Excursions past +-0.25% pay the toll; a sweep (anyone) sends all of it to the
        // stable module as protocol-owned reserve; the hook keeps nothing, mints nothing, needs no keeper and no TWAP.
        // (Was the keeper round trip with PegLPVault liquidity: the vault needs the hook's TWAP, which this track removed.)
        pegRouter = new PegRouter(pm);
        vm.prank(desk);
        d.usd.transfer(address(pegRouter), 600_000e18);
        vm.prank(USDC_WHALE);
        IERC20(Mainnet.USDC).transfer(address(pegRouter), 1_000_000e6);
        int24 t = d.hook.pegTick();
        pegRouter.addLiquidity(d.pegKey, ModifyLiquidityParams(t - 1000, t + 1000, 1e18, 0));
        _holdPeg(0, 5 minutes);
        Currency cUsdc = Currency.wrap(Mainnet.USDC);
        Currency cUsd = Currency.wrap(address(d.usd));
        assertEq(pm.balanceOf(address(d.hook), cUsdc.toId()) + pm.balanceOf(address(d.hook), cUsd.toId()), 0, "no toll at the peg");

        _holdPeg(60, 31 minutes);
        _check();
        _holdPeg(-60, 31 minutes);
        _check();
        _holdPeg(0, 5 minutes);
        uint256 usdcClaim = pm.balanceOf(address(d.hook), cUsdc.toId());
        uint256 usdClaim = pm.balanceOf(address(d.hook), cUsd.toId());
        assertGt(usdcClaim, 0, "the push above $1 paid toll in USDC");
        assertGt(usdClaim, 0, "the push below $1 paid toll in imdUSD");
        uint256 m0 = IERC20(Mainnet.USDC).balanceOf(address(d.module));
        uint256 u0 = d.usd.balanceOf(address(d.module));
        vm.startPrank(makeAddr("stranger"));
        d.hook.sweep(cUsdc);
        d.hook.sweep(cUsd);
        vm.stopPrank();
        assertEq(IERC20(Mainnet.USDC).balanceOf(address(d.module)), m0 + usdcClaim, "USDC toll -> the module");
        assertEq(d.usd.balanceOf(address(d.module)), u0 + usdClaim, "imdUSD toll -> the module");
        assertEq(pm.balanceOf(address(d.hook), cUsdc.toId()) + pm.balanceOf(address(d.hook), cUsd.toId()), 0, "the hook keeps nothing");
        assertEq(IERC20(Mainnet.USDC).balanceOf(address(d.hook)) + d.usd.balanceOf(address(d.hook)), 0);
        assertFalse(d.usd.isMinter(address(d.hook)));
        _check();
    }

    function _movePeg(int24 ticks) internal {
        int24 t = d.hook.pegTick();
        uint160 limit = TickMath.getSqrtPriceAtTick(d.hook.stableIsToken0() ? t + ticks : t - ticks);
        (uint160 now_,,,) = pm.getSlot0(d.pegKey.toId());
        if (now_ == limit) return;
        pegRouter.swap(d.pegKey, SwapParams(limit < now_, -int256(1e30), limit));
    }

    function _holdPeg(int24 ticks, uint256 secs) internal {
        for (uint256 s; s < secs; s += 60) {
            _movePeg(ticks);
            pegRouter.swap(
                d.pegKey,
                SwapParams(true, -int256(uint256(d.hook.stableIsToken0() ? 1e12 : 1)), TickMath.MIN_SQRT_PRICE + 1)
            );
            vm.warp(vm.getBlockTimestamp() + 60);
            vm.roll(vm.getBlockNumber() + 5);
        }
        _movePeg(ticks);
        _attest();
    }

    // ------------------------------------------------------------ 6. FeeNotes x Treasury revenue meter

    function test_rehearsal_feeNotesAgainstMeteredRevenue() public {
        vm.warp(vm.getBlockTimestamp() + 30 days);
        _attest();
        d.ledger.accrue(ETH); // the desk's 1M at 3% for 30 days, no savers: all to the Treasury, metered
        uint256 revenue = d.treasury.trailingRevenue();
        // The desk's upfront fee (1M x 3% x 7/365 = 575.34) + 30 days of 3% on the debt incl. it.
        assertApproxEqRel(revenue, uint256(575.34e18) + uint256(1_000_575.34e18) * 3 * 30 / 36500, 0.001e18, "upfront fee + 1M x 3% x 30/365");
        _govern(abi.encode(d.params.OPEN_NOTE_SERIES(), uint64(30 days), uint32(300), uint128(50_000e18)));
        assertEq(d.notes.capacity(), 2 * d.treasury.trailingRevenue());
        address buyer = makeAddr("buyer");
        vm.prank(USDC_WHALE);
        IERC20(Mainnet.USDC).transfer(buyer, 10_000e6);
        uint256 face = 2_000e18;
        uint256 price = d.notes.priceOf(1, face);
        uint256 tUsdc = IERC20(Mainnet.USDC).balanceOf(address(d.treasury));
        vm.startPrank(buyer);
        IERC20(Mainnet.USDC).approve(address(d.notes), price);
        d.notes.buy(1, face);
        vm.stopPrank();
        assertEq(IERC20(Mainnet.USDC).balanceOf(address(d.treasury)) - tUsdc, price, "USDC to the Treasury");
        assertEq(d.notes.outstanding(), d.notes.balanceOf(buyer, 1), "notes outstanding == held");
        _check();
        FeeNotes.Series memory s = d.notes.series(1);
        vm.warp(s.maturity);
        _attest();
        d.ledger.accrue(ETH);
        uint256 supply = d.usd.totalSupply();
        vm.prank(buyer);
        d.notes.redeem(1, face);
        assertEq(d.usd.balanceOf(buyer), face, "paid in imdUSD from the Treasury");
        assertEq(d.usd.totalSupply(), supply, "no mint");
        _check();
    }
}
