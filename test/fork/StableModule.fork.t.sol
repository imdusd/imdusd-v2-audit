// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ForkGuard} from "../utils/ForkGuard.sol";

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {System} from "../utils/System.sol";
import {MockERC20} from "../utils/Mocks.sol";
import {Mainnet} from "./MainnetAddresses.sol";
import {StableModule} from "../../src/peg/StableModule.sol";
import {IStableModule} from "../../src/peg/IStableModule.sol";
import {ERC4626Adapter} from "../../src/peg/ERC4626Adapter.sol";
import {IMinterHub} from "../../src/hub/IMinterHub.sol";
import {StableViews} from "../utils/StableKit.sol";
import {Gov} from "../utils/Gov.sol";

using StableViews for StableModule;

interface IUsdcAdmin {
    function blacklister() external view returns (address);
    function blacklist(address) external;
    function unBlacklist(address) external;
    function isBlacklisted(address) external view returns (bool);
}

/// @dev The module on a fork, with the spec's launch numbers. The core is the test deployment (System); the stables, the
/// vault and the Chainlink feeds are the chain's own.
abstract contract StableForkBase is System {
    StableModule mod;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function _leg(address stable, address feed, bytes4 freezeSel, address adapter) internal pure returns (IStableModule.LegConfig memory c) {
        (c.stable, c.feed, c.maxAge, c.freezeSelector) = (stable, feed, 25 hours, freezeSel);
        (c.bandBps, c.reopenDelay) = (100, 6 hours);
        (c.cap, c.dailyCap, c.target) = (100_000e18, 100_000e18, 25_000e18);
        (c.feeMin, c.feeMax, c.mintFeeMax) = (0.001e18, 0.005e18, 0.001e18);
        (c.adapter, c.yieldBps) = (adapter, adapter == address(0) ? 0 : 7_500);
        (c.idleBps, c.idleFloor, c.maxYieldBps) = (2_500, 10_000e18, 2_000);
    }

    function _core() internal {
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        params.seal();
    }

    function _approve(address who, address token) internal {
        vm.startPrank(who);
        IERC20(token).approve(address(mod), type(uint256).max);
        usd.approve(address(mod), type(uint256).max);
        vm.stopPrank();
    }

    function _answer(address feed) internal view returns (uint256) {
        (, bytes memory data) = feed.staticcall(abi.encodeWithSignature("latestRoundData()"));
        (, int256 a,,,) = abi.decode(data, (uint80, int256, uint256, uint256, uint80));
        return uint256(a);
    }

    function _setAnswer(address feed, int256 a) internal {
        vm.mockCall(
            feed, abi.encodeWithSignature("latestRoundData()"), abi.encode(uint80(1), a, block.timestamp, block.timestamp, uint80(1))
        );
    }
}

/// @notice Real USDC, USDS, sUSDS and Chainlink USDC/USD + USDS/USD on a mainnet fork.
/// Run: MAINNET_RPC_URL=<rpc> forge test --match-path test/fork/StableModule.fork.t.sol
contract StableModuleMainnetForkTest is StableForkBase {
    address constant USDC_WHALE = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb; // Morpho Blue
    IERC20 constant USDC = IERC20(Mainnet.USDC);
    IERC20 constant USDS = IERC20(Mainnet.USDS);
    IERC4626 constant SUSDS = IERC4626(Mainnet.SUSDS);
    ERC4626Adapter adapter;

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("mainnet"));
        _core();
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        adapter = new ERC4626Adapter(predicted, SUSDS);
        IStableModule.LegConfig[] memory legs = new IStableModule.LegConfig[](2);
        legs[0] = _leg(Mainnet.USDC, Mainnet.CL_USDC_USD, IUsdcAdmin.isBlacklisted.selector, address(0));
        legs[1] = _leg(Mainnet.USDS, Mainnet.CL_USDS_USD, bytes4(0), address(adapter));
        mod = new StableModule(IERC20(address(usd)), IMinterHub(address(hub)), Gov.tl(governor), legs);
        _addSpoke(address(mod), 1_000_000e18, false);
        vm.prank(USDC_WHALE);
        USDC.transfer(alice, 200_000e6);
        deal(Mainnet.USDS, alice, 200_000e18);
        _approve(alice, Mainnet.USDC);
        _approve(alice, Mainnet.USDS);
    }

    function _backed() internal view {
        assertGe(mod.reserve(Mainnet.USDC) * 1e12, mod.mintedOf(Mainnet.USDC), "USDC leg backed in units");
        assertGe(mod.reserve(Mainnet.USDS), mod.mintedOf(Mainnet.USDS), "USDS leg backed in units");
    }

    /// The real feeds are fresh and inside the band today; mint at min(1, feed) less the fee; exit 1:1 less the fee; 6
    /// decimals round for the module (P2, P4, P5, P13).
    function test_fork_usdcMintAndExit() public {
        uint256 p = _answer(Mainnet.CL_USDC_USD);
        assertTrue(mod.mintOpen(Mainnet.USDC), "live USDC/USD is fresh and in band");
        (uint256 quoted,) = mod.quoteMint(Mainnet.USDC, 20_000e6);
        vm.prank(alice);
        uint256 got = mod.mint(Mainnet.USDC, 20_000e6, 0, alice);
        assertEq(got, quoted);
        uint256 par = 20_000e18 * (p < 1e8 ? p : 1e8) / 1e8;
        assertLe(got, par, "never above min(1, feed)");
        assertGe(got, par * 999 / 1000, "at most 0.1% under it");
        _backed();
        (quoted,) = mod.quoteRedeem(Mainnet.USDC, got);
        uint256 had = USDC.balanceOf(alice);
        vm.prank(alice);
        uint256 out = mod.redeem(Mainnet.USDC, got, 0, alice);
        assertEq(out, quoted);
        assertEq(USDC.balanceOf(alice) - had, out);
        assertLt(out, 20_000e6, "a round trip loses");
        assertGt(out, 20_000e6 * 990 / 1000);
        assertEq(mod.mintedOf(Mainnet.USDC), 0);
        assertGt(mod.owned(Mainnet.USDC), 0, "the fees stay as reserve the module owns");
        _backed();
    }

    /// The USDS leg: 75% into the real sUSDS behind the idle buffer; an exit pulls from sUSDS in the same call; real
    /// savings yield is recognised by `harvest` under the rate cap (P1, P10, section 4).
    function test_fork_usdsLegEarnsInSusdsAndExitsInOneCall() public {
        vm.prank(alice);
        mod.mint(Mainnet.USDS, 60_000e18, 0, alice);
        uint256 inVault = mod.rebalance(Mainnet.USDS);
        // An internal review: the suite forks the latest block, and sUSDS's rounding at its live chi is 1 or 2 wei
        // (2 at block 26,547,579): never more than the deposit, within 2 wei of it.
        assertLe(inVault, 45_000e18, "75% in sUSDS, never more");
        assertApproxEqAbs(inVault, 45_000e18, 2, "75% in sUSDS (the vault's rounding costs a wei or two)");
        assertEq(USDS.balanceOf(address(mod)), 15_000e18, "25% idle");
        assertEq(mod.liquid(Mainnet.USDS), mod.reserve(Mainnet.USDS), "sUSDS exits at once: all of it is liquid");
        _backed();
        // A month of the Sky savings rate.
        uint256 r0 = mod.reserve(Mainnet.USDS);
        vm.warp(block.timestamp + 30 days);
        assertLe(mod.reserve(Mainnet.USDS), r0 + 1, "an unrecognised gain is not reserve (only the deposit's rounding wei came back)");
        r0 = mod.reserve(Mainnet.USDS);
        uint256 rec = mod.harvest(Mainnet.USDS);
        assertGt(rec, 45_000e18 * 1 / 1000 / 12, "more than 0.1% a year: sUSDS paid");
        assertLe(rec, 45_000e18 * 20 / 100 / 12 + 1e18, "inside the 20% a year cap");
        assertEq(mod.reserve(Mainnet.USDS), r0 + rec);
        emit log_named_decimal_uint("sUSDS yield recognised on 45,000 in 30 days", rec, 18);
        // Exit 50,000: idle 15,000 + 35,000 pulled from sUSDS inside the call. (No feed is read: they are 30 days stale.)
        assertFalse(mod.mintOpen(Mainnet.USDS), "the feed is stale after the warp: mints are closed");
        uint256 had = USDS.balanceOf(alice);
        vm.prank(alice);
        uint256 out = mod.redeem(Mainnet.USDS, 50_000e18, 0, alice);
        assertEq(USDS.balanceOf(alice) - had, out);
        assertGt(out, 50_000e18 * 995 / 1000);
        _backed();
        // The Safe pulls the rest back to idle at once; a stranger runs it.
        vm.prank(governor);
        mod.lowerYield(1, 0);
        mod.rebalance(Mainnet.USDS);
        assertEq(USDS.balanceOf(address(mod)), mod.reserve(Mainnet.USDS));
        assertLt(adapter.assets(), 1e12, "sUSDS left behind: dust only");
        _backed();
    }

    /// Circle really blacklists the module (its own blacklister role): mints close at once, the balance is not liquid,
    /// the USDS leg is untouched, and after the thaw exits pay again (T4, P9).
    function test_fork_realUsdcBlacklist() public {
        vm.startPrank(alice);
        mod.mint(Mainnet.USDC, 20_000e6, 0, alice);
        mod.mint(Mainnet.USDS, 20_000e18, 0, alice);
        vm.stopPrank();
        IUsdcAdmin u = IUsdcAdmin(Mainnet.USDC);
        vm.prank(u.blacklister());
        u.blacklist(address(mod));
        assertFalse(mod.mintOpen(Mainnet.USDC));
        vm.expectRevert(StableModule.StableFrozen.selector);
        vm.prank(alice);
        mod.mint(Mainnet.USDC, 1_000e6, 0, alice);
        assertEq(mod.liquid(Mainnet.USDC), 0);
        vm.expectRevert(abi.encodeWithSelector(StableModule.ExceedsLiquid.selector, uint256(0)));
        vm.prank(alice);
        mod.redeem(Mainnet.USDC, 1_000e18, 0, alice);
        mod.poke(Mainnet.USDC);
        vm.startPrank(alice);
        assertGt(mod.redeem(Mainnet.USDS, 1_000e18, 0, alice), 0, "the USDS leg never noticed");
        assertGt(mod.mint(Mainnet.USDS, 1_000e18, 0, alice), 0);
        vm.stopPrank();
        vm.prank(u.blacklister());
        u.unBlacklist(address(mod));
        vm.prank(alice);
        assertGt(mod.redeem(Mainnet.USDC, 1_000e18, 0, alice), 0, "thawed: exits pay again");
        assertFalse(mod.mintOpen(Mainnet.USDC), "minting waits for six hours of good pokes");
        mod.poke(Mainnet.USDC);
        vm.warp(block.timestamp + 6 hours);
        _setAnswer(Mainnet.CL_USDC_USD, int256(_answer(Mainnet.CL_USDC_USD))); // the same answer, refreshed (the fork's clock moved)
        mod.poke(Mainnet.USDC);
        assertTrue(mod.mintOpen(Mainnet.USDC));
        _backed();
    }

    /// USDC to $0.88 on the real aggregator's interface and back (T3): no mint below the band, exits open, the USDS leg open.
    function test_fork_usdcDepegOnTheRealFeedShape() public {
        vm.prank(alice);
        mod.mint(Mainnet.USDC, 20_000e6, 0, alice);
        _setAnswer(Mainnet.CL_USDC_USD, 0.88e8);
        vm.expectRevert(StableModule.OutOfBand.selector);
        vm.prank(alice);
        mod.mint(Mainnet.USDC, 1_000e6, 0, alice);
        vm.startPrank(alice);
        assertGt(mod.redeem(Mainnet.USDC, 1_000e18, 0, alice), 0);
        assertGt(mod.mint(Mainnet.USDS, 1_000e18, 0, alice), 0);
        vm.stopPrank();
        _setAnswer(Mainnet.CL_USDC_USD, 0.995e8);
        vm.prank(alice);
        uint256 got = mod.mint(Mainnet.USDC, 1_000e6, 0, alice);
        assertLe(got, 995e18, "a stable at $0.995 mints at most 0.995");
        _backed();
    }

    /// Gas of the two user paths on the real tokens.
    function test_fork_gas() public {
        vm.startPrank(alice);
        mod.mint(Mainnet.USDC, 30_000e6, 0, alice);
        mod.mint(Mainnet.USDS, 60_000e18, 0, alice);
        vm.stopPrank();
        mod.rebalance(Mainnet.USDS);
        vm.startPrank(alice);
        uint256 g = gasleft();
        mod.mint(Mainnet.USDC, 1_000e6, 0, alice);
        emit log_named_uint("gas: mint USDC (idle leg)", g - gasleft());
        g = gasleft();
        mod.redeem(Mainnet.USDC, 1_000e18, 0, alice);
        emit log_named_uint("gas: redeem USDC (idle leg)", g - gasleft());
        g = gasleft();
        mod.mint(Mainnet.USDS, 1_000e18, 0, alice);
        emit log_named_uint("gas: mint USDS (sUSDS leg)", g - gasleft());
        g = gasleft();
        mod.redeem(Mainnet.USDS, 1_000e18, 0, alice);
        emit log_named_uint("gas: redeem USDS from idle (sUSDS leg)", g - gasleft());
        g = gasleft();
        mod.redeem(Mainnet.USDS, 30_000e18, 0, alice);
        emit log_named_uint("gas: redeem USDS pulling from sUSDS", g - gasleft());
        vm.stopPrank();
        _backed();
    }
}

/// @notice Real USDG and Chainlink USDG/USD on Robinhood Chain (4663).
/// Run: ROBINHOOD_RPC_URL=https://rpc.mainnet.chain.robinhood.com forge test --match-path test/fork/StableModule.fork.t.sol
contract StableModuleRobinhoodForkTest is StableForkBase {
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant CL_USDG_USD = 0x61B7e5650328764B076A108EFF5fa7282a1B9aD2;
    bool live;

    function setUp() public {
        string memory rpc = vm.envOr("ROBINHOOD_RPC_URL", string(""));
        if (bytes(rpc).length == 0) { ForkGuard.skipOk(); return; }
        vm.createSelectFork(rpc);
        assertEq(block.chainid, 4663);
        live = true;
        _core();
        IStableModule.LegConfig[] memory legs = new IStableModule.LegConfig[](1);
        legs[0] = _leg(USDG, CL_USDG_USD, bytes4(keccak256("isFrozen(address)")), address(0));
        mod = new StableModule(IERC20(address(usd)), IMinterHub(address(hub)), Gov.tl(governor), legs);
        _addSpoke(address(mod), 1_000_000e18, false);
        deal(USDG, alice, 100_000e6);
        _approve(alice, USDG);
    }

    function test_fork_usdgLeg() public {
        if (!live) return;
        uint256 p = _answer(CL_USDG_USD);
        assertTrue(mod.mintOpen(USDG), "live USDG/USD is fresh and in band; the module is not frozen");
        vm.startPrank(alice);
        uint256 got = mod.mint(USDG, 25_000e6, 0, alice);
        uint256 par = 25_000e18 * (p < 1e8 ? p : 1e8) / 1e8;
        assertLe(got, par);
        assertGe(got, par * 999 / 1000);
        uint256 had = IERC20(USDG).balanceOf(alice);
        uint256 out = mod.redeem(USDG, 10_000e18, 0, alice);
        assertEq(IERC20(USDG).balanceOf(alice) - had, out);
        assertLt(out, 10_000e6);
        assertGt(out, 10_000e6 * 995 / 1000);
        vm.stopPrank();
        assertGe(mod.reserve(USDG) * 1e12, mod.mintedOf(USDG), "backed in units");
        // Paxos' freeze view answers on the real token; a frozen module mints nothing (the flag is mocked: no key).
        vm.mockCall(USDG, abi.encodeWithSignature("isFrozen(address)", address(mod)), abi.encode(true));
        assertFalse(mod.mintOpen(USDG));
        vm.expectRevert(StableModule.StableFrozen.selector);
        vm.prank(alice);
        mod.mint(USDG, 1_000e6, 0, alice);
        assertEq(mod.liquid(USDG), 0);
        vm.clearMockedCalls();
        // A USDG depeg passes through on 4663, bounded by the cap: only NEW USDG is stopped.
        _setAnswer(CL_USDG_USD, 0.88e8);
        vm.expectRevert(StableModule.OutOfBand.selector);
        vm.prank(alice);
        mod.mint(USDG, 1_000e6, 0, alice);
        vm.prank(alice);
        assertGt(mod.redeem(USDG, 1_000e18, 0, alice), 0, "exits stay open");
    }
}
