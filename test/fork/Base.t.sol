// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LedgerCommon} from "../../src/common/LedgerCommon.sol";
import {ForkGuard} from "../utils/ForkGuard.sol";

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {Deploy} from "../../script/Deploy.s.sol";
import {DeployChain} from "../../script/DeployChain.s.sol";
import {DeployBase} from "../../script/deploy/DeployBase.sol";
import {DeployTypes, BaseConfig, MainnetConfig} from "../../script/DeployConfig.sol";
import {LzChains, LzPaths} from "../../script/LzPaths.sol";
import {LedgerBase} from "../../src/LedgerBase.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {RateFeed} from "../../src/feeds/RateFeed.sol";
import {Pricer} from "../../src/Pricer.sol";
import {ImdBridge, IMintableBurnable} from "../../src/bridge/ImdBridge.sol";
import {ILayerZeroEndpointV2, MessagingFee, Origin} from "layerzero-v2/protocol/interfaces/ILayerZeroEndpointV2.sol";
import {SendParam} from "layerzero-v2/oft/interfaces/IOFT.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {PegRouter} from "../utils/PegSystem.sol";
import {_pid} from "../utils/Pid.sol";
import {Gov} from "../utils/Gov.sol";

/// @dev Stands in for the Base Safe, which does not exist yet.
contract BaseSafe {}

/// @notice BASE fork rehearsal. REAL: Base's state (WETH, cbBTC, wstETH, USDC, every Chainlink feed, v4 PoolManager, Morpho,
/// LayerZero EndpointV2) and the whole deploy script with BaseConfig. MOCKED: the Safe, and price moves / feed ages where a
/// test needs them (Chainlink answers re-stamped after a warp). Skipped unless BASE_RPC_URL is set:
///   BASE_RPC_URL=https://mainnet.base.org forge test --match-path test/fork/Base.t.sol
abstract contract BaseFork is Test {
    address deployer = makeAddr("deployer");
    address alice = makeAddr("alice");
    address liq = makeAddr("liquidator");
    address safe;
    Deploy.Deployed d;
    bool live;

    function _forkBase() internal returns (uint256 id) {
        string memory rpc = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(ForkGuard.skipOk());
            return 0;
        }
        id = vm.createSelectFork(rpc);
        live = true;
    }

    function _deployBase() internal {
        safe = address(new BaseSafe());
        DeployTypes.Config memory c = BaseConfig.get();
        c.governor = safe;
        d = new DeployChain().deployAs(c, deployer);
        Gov.register(address(d.timelock));
    }

    function _aggs() internal pure returns (address[6] memory) {
        return [
            BaseConfig.CL_ETH_USD, BaseConfig.CL_CBBTC_USD, BaseConfig.CL_BTC_USD, BaseConfig.CL_USDC_USD,
            BaseConfig.CL_WSTETH_ETH, BaseConfig.CL_WSTETH_RATE
        ];
    }

    function _answer(address agg) internal view returns (int256 a) {
        (bool ok, bytes memory r) = agg.staticcall(abi.encodeWithSignature("latestRoundData()"));
        require(ok, "chainlink");
        (, a,,,) = abi.decode(r, (uint80, int256, uint256, uint256, uint80));
    }

    function _mock(address agg, int256 a) internal {
        vm.mockCall(
            agg,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), a, vm.getBlockTimestamp(), vm.getBlockTimestamp(), uint80(1))
        );
    }

    function _fresh() internal {
        address[6] memory a = _aggs();
        for (uint256 i; i < 6; ++i) _mock(a[i], _answer(a[i]));
    }

    /// @dev Warp with the keeper poking the Pulse every 5 minutes, Chainlink kept fresh.
    function _keepAlive(uint256 dt) internal {
        uint256 end = vm.getBlockTimestamp() + dt;
        while (vm.getBlockTimestamp() < end) {
            vm.warp(vm.getBlockTimestamp() + 5 minutes > end ? end : vm.getBlockTimestamp() + 5 minutes);
            d.pulse.poke();
        }
        _fresh();
    }

    function _open(bytes32 ilk, address token, uint256 coll, uint256 debt) internal {
        vm.startPrank(alice);
        IERC20(token).approve(address(d.ledger), type(uint256).max);
        d.ledger.open(ilk, 0, Adjust(int256(coll), int256(debt), 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        vm.stopPrank();
    }

    function _supplyHolds() internal {
        bytes32[3] memory ilks = [bytes32("ETH"), "WSTETH", "CBBTC"];
        uint256 sum = d.ledger.reserveBacked() + d.hub.totalUsed() - d.hub.totalCovered();
        for (uint256 i; i < 3; ++i) {
            d.ledger.accrue(ilks[i]);
            (uint128 debt,,,, uint128 bad) = d.ledger.ilkState(ilks[i]);
            sum += uint256(debt) + bad;
        }
        assertEq(int256(d.usd.totalSupply()), int256(sum) + d.bridge.netMinted(), "Base supply equation");
    }

    function _b32(address a) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(a)));
    }
}

contract BaseForkTest is BaseFork {
    using StateLibrary for IPoolManager;

    function setUp() public {
        _forkBase();
        if (!live) return;
        _deployBase();
        _fresh();
        deal(BaseConfig.WETH, alice, 100e18);
        deal(BaseConfig.WSTETH, alice, 100e18);
        deal(BaseConfig.CBBTC, alice, 2e8);
        deal(BaseConfig.USDC, alice, 200_000e6);
    }

    // ---------------------------------------------------------------- the deployment

    function test_anyDeployPathRefusesTheSafeBeforeItExists() public {
        vm.skip(MainnetConfig.GOVERNANCE_SAFE.code.length != 0);
        DeployChain script = new DeployChain();
        vm.expectRevert(abi.encodeWithSelector(DeployBase.NoSafe.selector, uint256(8453), MainnetConfig.GOVERNANCE_SAFE));
        script.deployAs(BaseConfig.get(), deployer);
    }

    function test_deployedAsConfigured() public view {
        assertEq(block.chainid, 8453);
        assertEq(d.usd.lzEndpoint(), LzChains.base().endpoint);
        assertEq(address(d.bridge.endpoint()), LzChains.base().endpoint);
        assertEq(d.params.governor(), safe);
        assertEq(d.treasury.governor(), safe);
        assertEq(d.hub.governor(), safe);
        assertEq(d.module.governor(), safe);
        assertEq(d.bridge.governor(), safe);
        assertEq(d.params.ilkCount(), 3, "ETH, WSTETH, CBBTC");
        assertEq(d.params.chainLine(), BaseConfig.CHAIN_LINE);
        assertTrue(d.params.chainCapped());
        assertEq(address(d.ledger.pulse()), address(d.pulse));
        assertEq(d.pulse.gap(), 15 minutes);
        assertEq(d.pulse.grace(), 1 hours);
        assertEq(d.hub.spokeCount(), 0);
        assertEq(d.hub.exoticCap(), 0, "no exotic spoke on Base on day 1");
        assertEq(address(d.migrator), address(0));
        assertTrue(d.usd.isMinter(address(d.ledger)) && d.usd.isMinter(address(d.hub)));
        assertFalse(d.usd.isMinter(address(d.bridge)) || d.usd.isMinter(address(d.module)));
        assertEq(address(d.hook.poolManager()), BaseConfig.UNIV4_POOL_MANAGER);
        assertEq(uint160(address(d.hook)) & Hooks.ALL_HOOK_MASK, d.hook.FLAGS());
        assertEq(d.hook.sink(), address(d.module));
        assertEq(d.module.legCount(), 1);
    }

    /// Every feed reads, agrees with its pair, and is the PRIMARY proxy (not behind the SVR one).
    function test_feedsReadAndAgree() public view {
        bytes32[3] memory ilks = [bytes32("ETH"), "WSTETH", "CBBTC"];
        for (uint256 i; i < 3; ++i) {
            Pricer.Quote memory q = d.pricer.quote(ilks[i]);
            assertTrue(q.priced && q.agree && q.borrowable, string(abi.encodePacked(ilks[i])));
        }
        (uint256 eth,) = d.feeds[BaseConfig.F_ETH].latestValue();
        assertGt(eth, 500e18);
        assertLt(eth, 20_000e18);
        (uint256 w,) = d.feeds[BaseConfig.F_WSTETH].latestValue();
        assertGt(w, eth * 120 / 100);
        assertLt(w, eth * 135 / 100);
        uint256 r = RateFeed(address(d.feeds[BaseConfig.F_WSTETH_RATE])).rate();
        assertGt(r, 1.2e18);
        assertLt(r, 1.35e18);
        (uint256 btc,) = d.feeds[BaseConfig.F_CBBTC].latestValue(); // per 1e18 raw of an 8-decimal token
        assertGt(btc / 1e10, 20_000e18);
        assertLt(btc / 1e10, 500_000e18);
    }

    // ---------------------------------------------------------------- round trips

    function test_roundTripEveryType() public {
        uint256 w0 = IERC20(BaseConfig.WSTETH).balanceOf(alice);
        _open("ETH", BaseConfig.WETH, 10e18, 6_000e18);
        _open("WSTETH", BaseConfig.WSTETH, 10e18, 6_000e18);
        _open("CBBTC", BaseConfig.CBBTC, 0.5e8, 6_000e18);
        _supplyHolds();
        bytes32[3] memory ilks = [bytes32("ETH"), "WSTETH", "CBBTC"];
        deal(address(d.usd), alice, 30_000e18, true);
        for (uint256 i; i < 3; ++i) {
            uint256 id = _pid(ilks[i], alice);
            uint256 debt = d.ledger.debtOf(id);
            uint256 coll = d.ledger.position(id).collateral;
            vm.prank(alice);
            d.ledger.open(ilks[i], 0, Adjust(-int256(coll), -int256(debt), 0, 0, 0, false, type(uint256).max, address(0)));
        }
        assertEq(IERC20(BaseConfig.WSTETH).balanceOf(alice), w0);
        assertEq(IERC20(BaseConfig.CBBTC).balanceOf(alice), 2e8);
    }

    /// Since the Base chain line was raised to 50,000 the launch types' own lines (ETH 20,000 +
    /// WSTETH 10,000 + CBBTC 10,000) sum under it: a type's ceiling binds first. Pinned so a later change to either side is
    /// seen; the chain line itself is proven in the unit suite.
    function test_chainLineAcrossTypes() public {
        _open("ETH", BaseConfig.WETH, 50e18, 19_900e18);
        _open("WSTETH", BaseConfig.WSTETH, 50e18, 5_000e18);
        assertGe(BaseConfig.CHAIN_LINE, 40_000e18, "the launch types' lines sum under the chain line");
        vm.startPrank(alice);
        IERC20(BaseConfig.CBBTC).approve(address(d.ledger), type(uint256).max);
        vm.expectRevert(LedgerCommon.CeilingExceeded.selector);
        d.ledger.open("CBBTC", 0, Adjust(2e8, 10_500e18, 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        d.ledger.open("CBBTC", 0, Adjust(2e8, 9_000e18, 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        vm.stopPrank();
        _supplyHolds();
    }

    // ---------------------------------------------------------------- the stable module, the toll pool, redemption

    function _openModule() internal {
        MinterHub.NewSpoke[] memory rows = new MinterHub.NewSpoke[](1);
        rows[0] = MinterHub.NewSpoke(address(d.module), BaseConfig.launch().launch.moduleCap, false, 0);
        vm.prank(safe);
        Gov.tlOf(address(d.hub)).queue(address(d.hub), abi.encode(uint8(0x10), rows));
        _keepAlive(48 hours);
        Gov.exec(address(d.hub), 0x10);
    }

    function test_moduleMintsAndRedeemsRealUsdc() public {
        _openModule();
        vm.startPrank(alice);
        IERC20(BaseConfig.USDC).approve(address(d.module), type(uint256).max);
        d.usd.approve(address(d.module), type(uint256).max);
        uint256 out = d.module.mint(BaseConfig.USDC, 10_000e6, 0, alice);
        assertGt(out, 9_980e18);
        assertLe(out, 10_000e18);
        _supplyHolds();
        uint256 u0 = IERC20(BaseConfig.USDC).balanceOf(alice);
        d.module.redeem(BaseConfig.USDC, out, 0, alice);
        vm.stopPrank();
        assertGt(IERC20(BaseConfig.USDC).balanceOf(alice) - u0, 9_900e6);
        _supplyHolds();
    }

    /// USDC under 0.99 closes minting (band); redemption stays.
    function test_moduleClosesOnDepeg() public {
        _openModule();
        vm.startPrank(alice);
        IERC20(BaseConfig.USDC).approve(address(d.module), type(uint256).max);
        d.usd.approve(address(d.module), type(uint256).max);
        uint256 out = d.module.mint(BaseConfig.USDC, 5_000e6, 0, alice);
        _mock(BaseConfig.CL_USDC_USD, 0.985e8);
        assertFalse(d.module.mintOpen(BaseConfig.USDC));
        vm.expectRevert();
        d.module.mint(BaseConfig.USDC, 1_000e6, 0, alice);
        d.module.redeem(BaseConfig.USDC, out / 2, 0, alice);
        vm.stopPrank();
    }

    function test_tollPoolSwapAndSweep() public {
        _open("ETH", BaseConfig.WETH, 50e18, 15_000e18);
        IPoolManager pm = IPoolManager(BaseConfig.UNIV4_POOL_MANAGER);
        PegRouter router = new PegRouter(pm);
        (uint160 sp,,,) = pm.getSlot0(d.pegKey.toId());
        assertEq(sp, d.hook.pegSqrtPriceX96(), "opened at $1");
        vm.prank(alice);
        d.usd.transfer(address(router), 12_000e18);
        deal(BaseConfig.USDC, address(router), 12_000e6);
        int24 t = d.hook.pegTick();
        router.addLiquidity(d.pegKey, ModifyLiquidityParams(t - 100, t + 100, 2e18, bytes32(0)));
        deal(BaseConfig.USDC, address(router), 6_000e6);
        bool zeroForOne = Currency.unwrap(d.pegKey.currency0) == BaseConfig.USDC;
        router.swap(d.pegKey, SwapParams(zeroForOne, -6_000e6, zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1));
        uint256 u0 = IERC20(BaseConfig.USDC).balanceOf(address(d.module)) * 1e12 + d.usd.balanceOf(address(d.module));
        d.hook.sweep(d.pegKey.currency0);
        d.hook.sweep(d.pegKey.currency1);
        assertGt(IERC20(BaseConfig.USDC).balanceOf(address(d.module)) * 1e12 + d.usd.balanceOf(address(d.module)), u0, "the toll reached the module");
        _supplyHolds();
    }

    // ---------------------------------------------------------------- the sequencer grace

    function test_haltThenLiquidationRedemptionBorrowWaitOutTheGrace() public {
        int256 eth = _answer(BaseConfig.CL_ETH_USD);
        _open("ETH", BaseConfig.WETH, 10e18, uint256(eth) * 1e11 * 80 / 140);
        vm.warp(vm.getBlockTimestamp() + 4_520); // the longest silence measured (2026-06-25)
        _fresh();
        _mock(BaseConfig.CL_ETH_USD, eth * 70 / 100);
        deal(address(d.usd), liq, 30_000e18);
        uint256 id = _pid("ETH", alice);
        vm.prank(liq);
        (uint256 repaid,,) = d.liquidator.liquidate(id);
        assertEq(repaid, 0, "held: this liquidation started the grace");
        vm.prank(liq);
        vm.expectRevert(Redeemer.SequencerGrace.selector);
        d.redeemer.redeem("ETH", 1_000e18, 0.05e18, 10, 0);
        vm.startPrank(liq);
        deal(BaseConfig.CBBTC, liq, 1e8);
        IERC20(BaseConfig.CBBTC).approve(address(d.ledger), type(uint256).max);
        vm.expectRevert();
        d.ledger.open("CBBTC", 0, Adjust(1e8, 1_000e18, 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        vm.stopPrank();
        _keepAlive(1 hours);
        _mock(BaseConfig.CL_ETH_USD, eth * 70 / 100);
        vm.prank(liq);
        (repaid,,) = d.liquidator.bite(id);
        assertGt(repaid, 0, "seized once the grace has run");
    }

    // ---------------------------------------------------------------- wstETH yield on the Chainlink rate

    /// The Chainlink rate growing is harvested against the debt, capped at 0.1% a day whatever the answer.
    function test_wstethYieldHarvestIsCapped() public {
        _open("WSTETH", BaseConfig.WSTETH, 20e18, 8_000e18);
        uint256 id = _pid("WSTETH", alice);
        uint256 coll0 = d.ledger.position(id).collateral;
        _keepAlive(1 days);
        int256 r = _answer(BaseConfig.CL_WSTETH_RATE);
        vm.mockCall(BaseConfig.CL_WSTETH_RATE, abi.encodeWithSignature("latestAnswer()"), abi.encode(r * 103 / 100));
        vm.prank(alice);
        d.ledger.open("WSTETH", 0, Adjust(0, 0, 0, 0, 0, false, type(uint256).max, address(0)));
        uint256 taken = coll0 - d.ledger.position(id).collateral;
        assertGt(taken, 0, "some yield was harvested");
        assertLe(taken, coll0 * 11 / 10_000, "at most a day's 0.1% of the collateral");
    }

    // ---------------------------------------------------------------- bridge: a Base send on the real endpoint

    function test_sendOnTheRealEndpoint() public {
        vm.prank(safe);
        Gov.tlOf(address(d.params)).queue(address(d.params), abi.encode(uint8(4), address(d.bridge)));
        _keepAlive(48 hours);
        Gov.exec(address(d.params));
        bytes memory batch = LzPaths.launchBatch(LzChains.BASE, LzChains.ETHEREUM, _b32(makeAddr("ethereum bridge")));
        vm.prank(safe);
        Gov.tlOf(address(d.bridge)).queue(address(d.bridge), batch);
        _keepAlive(48 hours);
        Gov.exec(address(d.bridge));
        _open("ETH", BaseConfig.WETH, 50e18, 15_000e18);
        vm.deal(alice, 1 ether);
        SendParam memory p = SendParam(LzChains.ETHEREUM_EID, _b32(alice), 10_000e18, 0, "", "", "");
        MessagingFee memory fee = d.bridge.quoteSend(p, false);
        assertGt(fee.nativeFee, 0);
        vm.prank(alice);
        d.bridge.send{value: fee.nativeFee}(p, fee, alice);
        assertEq(d.bridge.sent(), 10_000e18);
        _supplyHolds();
    }
}
