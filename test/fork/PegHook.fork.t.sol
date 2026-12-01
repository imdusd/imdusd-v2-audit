// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PegSystem} from "../utils/PegSystem.sol";
import {Mainnet} from "./MainnetAddresses.sol";

/// @notice Exit criterion: against the REAL mainnet v4 PoolManager and REAL USDC, a peg excursion is
/// closed both ways by strangers' calls, with no keeper key.
/// Run: MAINNET_RPC_URL=<rpc> forge test --match-path test/fork/PegHook.fork.t.sol
contract PegHookForkTest is PegSystem {
    IPoolManager constant PM = IPoolManager(0x000000000004444c5dc75cB358380D2e3dE08A90);
    // Morpho Blue holds hundreds of millions of USDC: the LP's and traders' USDC comes from it (USDC's packed
    // balance slot defeats `deal`).
    address constant USDC_WHALE = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("mainnet"));
        _deployPeg(PM, IERC20(Mainnet.USDC), 500_000e18);
        _hold(0, 31 minutes);
    }

    function _fund(address to, uint256 stableAmt, uint256 quoteAmt) internal override {
        deal(address(usd), to, usd.balanceOf(to) + stableAmt, true);
        baseSupply += stableAmt;
        if (quoteAmt > 10_000_000e6) quoteAmt = 10_000_000e6;
        vm.prank(USDC_WHALE);
        usdc.transfer(to, quoteAmt);
    }

    /// Day 1: the hook is fee-only. Against the real PoolManager and real USDC, excursions on both sides mint nothing and
    /// leave no token in the hook.
    function test_fork_excursionsMintNothing() public {
        uint256 supply = usd.totalSupply();
        _hold(60, 31 minutes);
        assertGt(_spotPrice(), 1.005e18);
        assertEq(usd.totalSupply(), supply, "nothing minted above the peg");
        assertFalse(usd.isMinter(address(hook)));
        _hold(-60, 31 minutes);
        assertLt(_spotPrice(), 0.995e18);
        _assertKeeperSolvent();
    }

    function test_fork_surchargeOnRealPoolManager() public {
        _moveTo(-150);
        uint256 t = usdc.balanceOf(address(treasury)) + usd.balanceOf(address(treasury));
        hook.sweep(key.currency0);
        hook.sweep(key.currency1);
        assertGt(usdc.balanceOf(address(treasury)) + usd.balanceOf(address(treasury)), t);
    }
}
